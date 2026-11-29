// POST /api/translate — a post's or comment's text in the reader's language (Hebrew ↔ English).
//
// The client sends only WHAT to translate ({kind, id}), never text: the item is read with the
// member's own client and the same visibility rule as GET /posts/:id (a recruiter never gets a
// community-only post or comment), so the endpoint can't be used as a free translation service
// and can't reveal anything she couldn't already read.
//
// Each translation is made once and shared (content_translations). The cache key includes a hash
// of the source text, so an edited post simply misses the old row and is translated again.
// The shared rows are written with the service role — the one approved exception here: if members
// could insert rows themselves, one could plant a fake "translation" that everyone else would see.
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import OpenAI from 'https://esm.sh/openai@4'
import { CHAT_PARAMS } from '../lib/openaiModels.ts'
import { supabaseAdmin } from '../middleware.ts'

const app = new Hono()

type Kind = 'post' | 'comment'
type Lang = 'en' | 'he'
type Source = { kind: Kind; id: string; title: string; body: string }
type Translation = { title: string | null; body: string; source_lang: Lang }

const MAX_ITEMS = 10
const MAX_CHARS = 8000
// New translations per member per day (cache hits are free). Per instance, like the other
// in-memory limits in the API — enough to stop a runaway client, not a hard quota.
const DAILY_LIMIT = 150
const usage = new Map<string, { day: string; count: number }>()

const LANG_NAME: Record<Lang, string> = { en: 'English', he: 'Hebrew' }

const isRecruiterViewer = (user: any) =>
  String(user?.app_metadata?.role ?? '').toLowerCase().trim() === 'recruiters'

async function hashOf(text: string): Promise<string> {
  const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))
  return Array.from(new Uint8Array(bytes)).map((b) => b.toString(16).padStart(2, '0')).join('')
}

// Links and addresses are Latin letters nobody needs translated, so they never count.
const NOT_TEXT = /(?:https?:\/\/|www\.)\S+|\S+@\S+\.\S+/g
const MIN_LETTERS = 15

/**
 * The language to translate FROM for a reader of `target`, or null when she can read it as it is.
 * A reader of English needs any real amount of Hebrew translated, even in a mostly English post;
 * a reader of Hebrew only a mostly English text. Same rule as the client (translationService.ts).
 */
function translationSource(text: string, target: Lang): Lang | null {
  const plain = text.replace(/<[^>]+>/g, ' ').replace(/&[a-z#0-9]+;/gi, ' ').replace(NOT_TEXT, ' ')
  const he = (plain.match(/[֐-׿]/g) || []).length
  const latin = (plain.match(/[A-Za-z]/g) || []).length
  if (target === 'en') return he >= MIN_LETTERS ? 'he' : null
  return latin >= MIN_LETTERS && latin > he ? 'en' : null
}

function takeQuota(userId: string, n: number): number {
  const day = new Date().toISOString().slice(0, 10)
  const u = usage.get(userId)
  const used = u && u.day === day ? u.count : 0
  const allowed = Math.max(0, Math.min(n, DAILY_LIMIT - used))
  usage.set(userId, { day, count: used + allowed })
  return allowed
}

async function translateOne(src: Source, target: Lang, sourceLang: Lang): Promise<Translation | null> {
  try {
    const openai = new OpenAI({ apiKey: Deno.env.get('TEST_OPENAI_API_KEY') })
    const res = await openai.chat.completions.create({
      ...CHAT_PARAMS,
      messages: [
        {
          role: 'system',
          content:
            `Translate a post from a professional community into natural ${LANG_NAME[target]}. ` +
            'The body is HTML: keep every tag and attribute exactly as it is (links, mentions, line breaks) and translate only the text between them. ' +
            'Do not translate people\'s names, company names, technology names or URLs. Keep emoji. Do not add anything. ' +
            `Posts often mix both languages: any part already in ${LANG_NAME[target]} stays word for word — do not rephrase or correct it; translate only the other parts. ` +
            'Return JSON: {"title": string, "body": string}. "title" is "" when the input title is empty.',
        },
        { role: 'user', content: JSON.stringify({ title: src.title.slice(0, 500), body: src.body.slice(0, MAX_CHARS) }) },
      ],
      response_format: { type: 'json_object' },
      temperature: 0,
    })
    const out = JSON.parse(res.choices[0].message.content || '{}')
    const body = typeof out.body === 'string' ? out.body.trim() : ''
    if (!body) return null
    const title = typeof out.title === 'string' && out.title.trim() ? out.title.trim() : null
    return { title, body, source_lang: sourceLang }
  } catch (e) {
    console.error('[translate]', (e as Error)?.message)
    return null
  }
}

/** The items the member may read, with their text. Anything else is left out. */
async function loadSources(supabase: any, user: any, items: { kind: Kind; id: string }[]): Promise<Source[]> {
  const recruiter = isRecruiterViewer(user)
  const postIds = items.filter((i) => i.kind === 'post').map((i) => i.id)
  const commentIds = items.filter((i) => i.kind === 'comment').map((i) => i.id).filter((id) => /^\d+$/.test(id))
  const out: Source[] = []

  if (postIds.length) {
    const { data } = await supabase
      .from('posts').select('id, subject, message, community_members_only').in('id', postIds)
    for (const p of data || []) {
      if (recruiter && p.community_members_only === true) continue
      out.push({ kind: 'post', id: String(p.id), title: p.subject || '', body: p.message || '' })
    }
  }

  if (commentIds.length) {
    const { data } = await supabase
      .from('comments').select('id, post_id, message, community_members_only').in('id', commentIds)
    let hiddenPosts = new Set<string>()
    if (recruiter && data?.length) {
      const { data: parents } = await supabase
        .from('posts').select('id').in('id', [...new Set(data.map((c: any) => c.post_id))]).eq('community_members_only', true)
      hiddenPosts = new Set((parents || []).map((p: any) => String(p.id)))
    }
    for (const cm of data || []) {
      if (recruiter && (cm.community_members_only === true || hiddenPosts.has(String(cm.post_id)))) continue
      out.push({ kind: 'comment', id: String(cm.id), title: '', body: cm.message || '' })
    }
  }
  return out
}

app.post('/', async (c) => {
  try {
    const supabase = c.get('supabase')
    const user = c.get('user')
    const body = await c.req.json().catch(() => ({}))
    const target: Lang = body?.target === 'he' ? 'he' : body?.target === 'en' ? 'en' : (null as any)
    if (!target) return c.json({ error: 'target must be en or he' }, 400)

    const seen = new Set<string>()
    const items = (Array.isArray(body?.items) ? body.items : [])
      .filter((i: any) => (i?.kind === 'post' || i?.kind === 'comment') && i?.id != null && String(i.id).length <= 64)
      .map((i: any) => ({ kind: i.kind as Kind, id: String(i.id) }))
      .filter((i: any) => !seen.has(`${i.kind}:${i.id}`) && seen.add(`${i.kind}:${i.id}`))
      .slice(0, MAX_ITEMS)
    if (!items.length) return c.json({ translations: {} })

    const sources = await loadSources(supabase, user, items)
    const translations: Record<string, Translation> = {}

    // Nothing she can't read: nothing to translate (the client shouldn't ask, but may).
    const needed = sources
      .map((s) => ({ ...s, from: translationSource(s.title + ' ' + s.body, target) }))
      .filter((s): s is Source & { from: Lang } => s.from !== null)
    if (!needed.length) return c.json({ translations })

    const hashes = await Promise.all(needed.map((s) => hashOf(`${s.title}\n${s.body}`)))
    const { data: cachedRows } = await supabaseAdmin
      .from('content_translations')
      .select('kind, source_id, content_hash, title, body, source_lang')
      .eq('target_lang', target)
      .in('content_hash', hashes)
    const cached = new Map((cachedRows || []).map((r: any) => [`${r.kind}:${r.source_id}:${r.content_hash}`, r]))

    const misses: { src: Source & { from: Lang }; hash: string }[] = []
    needed.forEach((s, i) => {
      const hit = cached.get(`${s.kind}:${s.id}:${hashes[i]}`)
      if (hit) translations[`${s.kind}:${s.id}`] = { title: hit.title, body: hit.body, source_lang: hit.source_lang }
      else misses.push({ src: s, hash: hashes[i] })
    })

    const allowed = misses.slice(0, takeQuota(user.id, misses.length))
    const made = await Promise.all(allowed.map((m) => translateOne(m.src, target, m.src.from)))
    const rows: any[] = []
    made.forEach((t, i) => {
      if (!t) return
      const { src, hash } = allowed[i]
      translations[`${src.kind}:${src.id}`] = t
      rows.push({ kind: src.kind, source_id: src.id, target_lang: target, content_hash: hash, ...t })
    })
    if (rows.length) {
      const { error } = await supabaseAdmin
        .from('content_translations')
        .upsert(rows, { onConflict: 'kind,source_id,target_lang,content_hash', ignoreDuplicates: true })
      if (error) console.error('[translate] cache write', error.message)
    }

    return c.json({ translations, limited: allowed.length < misses.length })
  } catch (e) {
    console.error('[translate]', (e as Error)?.message)
    return c.json({ error: 'Translation failed' }, 500)
  }
})

export default app
