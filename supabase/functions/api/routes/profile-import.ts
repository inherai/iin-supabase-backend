// Importing a member's CV into her profile (add_cv_import_safe.sql).
//
// POST /api/profile-import/read  { text } | { images: dataUrl[] }
//   The browser sends the CV's text (ID, phones and e-mails already removed there) or, for a
//   scan, its page images. The model copies it into our profile shapes (lib/cvImport.ts) and
//   the draft goes back to her. Nothing is saved but a counts-only row in profile_imports,
//   which is also the daily limit.
// POST /api/profile-import/apply { updates, counts }
//   The profile fields she approved, already merged with her profile in the browser. Only these
//   fields can change here — unlike PUT /api/me, a field that isn't sent stays as it is.
//
// Both run in her own session: nothing here uses the service role.
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import OpenAI from 'https://esm.sh/openai@4'
import { readCv, CV_MAX_IMAGES, CV_MAX_TEXT } from '../lib/cvExtract.ts'
import { companyKey, normalizeCv, type CvDraft } from '../lib/cvImport.ts'
import { updateUserVector, withJobSeeking } from './me.ts'

const app = new Hono()

const DAILY_LIMIT = 5
const MAX_IMAGE_CHARS = 4_000_000 // one page image as a data URL (~3 MB)
const IMAGE_URL = /^data:image\/(png|jpeg|webp);base64,[A-Za-z0-9+/=]+$/

// ── Dictionaries: read once per instance, refreshed every 10 minutes ──────────
type Dictionaries = { degrees: string[]; fields: string[]; institutions: string[]; skills: string[] }
let dictionaries: { at: number; value: Dictionaries } | null = null

async function loadDictionaries(supabase: any): Promise<Dictionaries> {
  if (dictionaries && Date.now() - dictionaries.at < 10 * 60_000) return dictionaries.value
  const names = async (table: string) => {
    const { data, error } = await supabase.from(table).select('name').limit(5000)
    if (error) throw new Error(`${table}: ${error.message}`)
    return (data || []).map((row: { name: string }) => row.name).filter(Boolean)
  }
  const [degrees, fields, institutions, skills] = await Promise.all([
    names('academic_degrees'), names('fields_of_study'), names('educational_institutions'), names('skills'),
  ])
  dictionaries = { at: Date.now(), value: { degrees, fields, institutions, skills } }
  return dictionaries.value
}

// ── Companies: the CV's employer → our company, when exactly one has that name ─
async function matchCompanies(supabase: any, draft: CvDraft) {
  const names = [...new Set(draft.experience.map((e) => e.company).filter(Boolean))].slice(0, 20)
  const matches: Record<string, { id: number; name: string; logo: string | null }> = {}
  await Promise.all(names.map(async (name) => {
    const key = companyKey(name)
    if (key.length < 2) return
    const pattern = name.replace(/[\\%_]/g, (ch) => `\\${ch}`)
    const { data } = await supabase.from('companies').select('id, name, logo').ilike('name', `${pattern}%`).limit(10)
    const same = (data || []).filter((company: any) => companyKey(company.name ?? '') === key)
    if (same.length === 1) matches[name] = same[0]
  }))
  return matches
}

app.post('/read', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)
  const supabase = c.get('supabase')

  const body = await c.req.json().catch(() => ({}))
  const text = typeof body.text === 'string' ? body.text.trim() : ''
  const images: string[] = Array.isArray(body.images) ? body.images : []
  if (!text && !images.length) return c.json({ error: 'empty' }, 400)
  if (text.length > CV_MAX_TEXT * 2) return c.json({ error: 'too_long' }, 400)
  if (images.length > CV_MAX_IMAGES || images.some((url) => typeof url !== 'string' || url.length > MAX_IMAGE_CHARS || !IMAGE_URL.test(url))) {
    return c.json({ error: 'bad_images' }, 400)
  }

  const since = new Date(Date.now() - 24 * 3600_000).toISOString()
  const { count } = await supabase.from('profile_imports')
    .select('id', { count: 'exact', head: true })
    .eq('user_id', user.id).eq('stage', 'read').gte('created_at', since)
  if ((count ?? 0) >= DAILY_LIMIT) return c.json({ error: 'daily_limit' }, 429)

  const source = text ? 'text' : 'images'
  const { error: logError } = await supabase.from('profile_imports').insert({ stage: 'read', source })
  if (logError) {
    console.error('profile import log:', logError.message)
    return c.json({ error: 'failed' }, 500)
  }

  try {
    const dict = await loadDictionaries(supabase)
    const openai = new OpenAI({ apiKey: Deno.env.get('TEST_OPENAI_API_KEY') })
    const raw = await readCv(openai, text ? { text } : { images }, dict)
    const draft = normalizeCv(raw, text, dict)
    const found = draft.experience.length + draft.education.length + draft.skills.length +
      draft.certifications.length + draft.projects.length
    const companies = await matchCompanies(supabase, draft)
    return c.json({ draft, companies, not_cv: found === 0 })
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err)
    console.error('profile import read:', message)
    return c.json({ error: message === 'cv_too_long' ? 'too_long' : 'failed' }, 502)
  }
})

// The fields an import may change, and how each is checked.
const LIST_FIELDS = ['experience', 'education', 'certifications', 'projects', 'languages'] as const
const TEXT_FIELDS = { headline: 150, about: 500, location: 120, github_url: 300, website_url: 300 } as const
const COUNT_KEYS = ['experience', 'education', 'certifications', 'projects', 'skills', 'languages', 'fields', 'merged']

app.post('/apply', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)
  const supabase = c.get('supabase')

  const body = await c.req.json().catch(() => ({}))
  const input = body.updates && typeof body.updates === 'object' ? body.updates : {}
  const updates: Record<string, unknown> = {}

  for (const [field, max] of Object.entries(TEXT_FIELDS)) {
    if (!(field in input)) continue
    const value = input[field]
    if (value !== null && (typeof value !== 'string' || value.length > max)) return c.json({ error: `invalid ${field}` }, 400)
    updates[field] = value === null ? null : value.trim() || null
  }
  for (const field of LIST_FIELDS) {
    if (!(field in input)) continue
    const value = input[field]
    if (!Array.isArray(value) || value.length > 100 || value.some((item) => !item || typeof item !== 'object')) {
      return c.json({ error: `invalid ${field}` }, 400)
    }
    updates[field] = value
  }
  if ('skills' in input) {
    const skills = input.skills
    if (!Array.isArray(skills) || skills.length > 150 || skills.some((s) => typeof s !== 'string' || !s.trim() || s.length > 60)) {
      return c.json({ error: 'invalid skills' }, 400)
    }
    updates.skills = [...new Set(skills.map((s: string) => s.trim()))]
  }
  if (!Object.keys(updates).length) return c.json({ error: 'Nothing to change' }, 400)
  if (JSON.stringify(updates).length > 200_000) return c.json({ error: 'too_large' }, 400)

  const { data, error } = await supabase.from('users').update(updates).eq('uuid', user.id).select().single()
  if (error) return c.json({ error: error.message }, 400)

  const counts: Record<string, number> = {}
  for (const key of COUNT_KEYS) {
    const n = Number(body.counts?.[key])
    if (Number.isInteger(n) && n >= 0 && n <= 1000) counts[key] = n
  }
  const { error: logError } = await supabase.from('profile_imports').insert({ stage: 'applied', counts })
  if (logError) console.error('profile import log:', logError.message)

  updateUserVector(user.id)

  const profile = { ...data, image: data.image ? true : null }
  await withJobSeeking(supabase, user.id, profile)
  return c.json(profile)
})

export default app
