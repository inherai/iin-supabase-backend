// supabase/functions/api/routes/promotions.ts
// Sponsored promotion: a page's post in the feed, a page's job at the top of the jobs board.
//
// Everything here runs in the member's own session — no service role. The database decides
// (migrations/add_company_promotions_safe.sql):
//   * who may ask (the page's owner / content managers for a post, owner / recruiters for a job),
//     that a request always waits for Duallin, and that a manager may only end her campaign
//   * who is shown what — promotion_slot is the one place: each member sees a campaign once
//     (a reminder only if the approved campaign allows it), never a post she already saw,
//     never after she hid it, never her own page's, only on a managed page, only while the
//     switches are on and the campaign is in its dates and under its goal
//   * what a page learns: totals only, never who (promotion_stats)
// The feed places the sponsored post itself: one per visit, never at the top.
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import { getCompanyRole } from '../lib/companyAccess.ts'
import { sendNewPromotionAlert } from '../lib/emails/companyPages.ts'
import { SENIORITY_LEVEL_MAP } from './jobs.ts'

const app = new Hono()

const parseId = (raw: string | undefined): number | null => (raw && /^\d{1,15}$/.test(raw) ? parseInt(raw, 10) : null)

// The same columns the jobs board lists, so the client shows a promoted job like any other.
const BOARD_JOB_COLUMNS =
  'id, job_id, job_title, company_name, company_id, location, location_region, time_posted, created_at, ' +
  'employment_type, seniority_level, source, apply_method, companies(id, name, logo, slug)'

const PROMOTION_COLUMNS =
  'id, company_id, target_type, post_id, job_id, status, reach_goal, starts_at, ends_at, reminder_after_days, ' +
  'note, review_note, requested_by, reviewed_at, created_at'

export const REACH_GOALS = [50, 100, 250, 500, 1000]
export const DURATIONS = [7, 14, 30]
export const REMINDER_DAYS = 7

const REFUSALS: Record<string, { status: 403 | 409; message: string }> = {
  not_a_manager: { status: 403, message: 'Only the page\'s managers may promote it' },
  page_not_active: { status: 409, message: 'The page is not active' },
  plan_does_not_include: { status: 403, message: 'The page\'s plan does not include promotion' },
  not_the_pages_post: { status: 409, message: 'Only the page\'s own posts can be promoted' },
  not_the_pages_job: { status: 409, message: 'Only the page\'s own open jobs can be promoted' },
  already_promoted: { status: 409, message: 'This is already being promoted' },
  not_allowed: { status: 403, message: 'Not allowed' },
}
function dbErrorResponse(c: any, error: { message: string; code?: string }) {
  const key = Object.keys(REFUSALS).find((k) => error.message?.startsWith(k))
  if (key) return c.json({ error: REFUSALS[key].message, code: key }, REFUSALS[key].status)
  if (error.code === '42501') return c.json({ error: 'Not allowed' }, 403)
  if (error.code === '23505') return c.json({ error: REFUSALS.already_promoted.message, code: 'already_promoted' }, 409)
  if (error.code === '23514') return c.json({ error: 'Invalid values' }, 400)
  return c.json({ error: error.message }, 400)
}

// ─────────────────────────────────────────────────────────── what a member is shown

// GET /api/promotions/slot/post?exclude=id,id — the sponsored post for this feed visit, or null.
// `exclude`: posts already on her screen (a post is never shown twice).
app.get('/slot/post', async (c) => {
  const supabase = c.get('supabase')
  const exclude = (c.req.query('exclude') ?? '').split(',').map((s: string) => s.trim()).filter(Boolean).slice(0, 200)
  const [{ data, error }, { data: settings }] = await Promise.all([
    supabase.rpc('promotion_slot', { p_kind: 'post', p_exclude_post_ids: exclude }),
    supabase.from('promotion_settings').select('feed_position').maybeSingle(),
  ])
  if (error) {
    console.error('promotion slot (post):', error.message)
    return c.json({ promotion: null })
  }
  const row = data?.[0]
  return c.json({
    promotion: row
      ? { id: row.promotion_id, company_id: row.company_id, post_id: row.post_id, position: settings?.feed_position ?? 5 }
      : null,
  })
})

// GET /api/promotions/slot/job?category=&locations=a,b&seniority_levels=Junior,Mid — the promoted
// job for the top of the board, when it fits the filters she chose; or null.
app.get('/slot/job', async (c) => {
  const supabase = c.get('supabase')
  const category = (c.req.query('category') ?? '').trim()
  const regions = (c.req.query('locations') ?? '').split(',').map((s: string) => s.trim().toLowerCase()).filter(Boolean)
  const seniority = (c.req.query('seniority_levels') ?? '').split(',').map((s: string) => s.trim()).filter(Boolean)
    .flatMap((level: string) => SENIORITY_LEVEL_MAP[level] ?? [])

  const { data, error } = await supabase.rpc('promotion_slot', {
    p_kind: 'job',
    p_category: category && category !== 'All' ? category : null,
    p_regions: regions.length ? regions : null,
    p_seniority: seniority.length ? [...new Set(seniority)] : null,
  })
  if (error) {
    console.error('promotion slot (job):', error.message)
    return c.json({ promotion: null })
  }
  const row = data?.[0]
  if (!row) return c.json({ promotion: null })
  const { data: job } = await supabase.from('open_position').select(BOARD_JOB_COLUMNS).eq('id', row.job_id).maybeSingle()
  if (!job) return c.json({ promotion: null })
  return c.json({ promotion: { id: row.promotion_id, company_id: row.company_id, job } })
})

// POST /api/promotions/:id/seen — it was on her screen long enough.
// POST /api/promotions/:id/clicked — she opened it / reacted / commented: never shown again.
// POST /api/promotions/:id/hide { whole_page?: boolean } — "hide" / "nothing from this page".
for (const action of ['seen', 'clicked', 'hide'] as const) {
  app.post(`/:id/${action}`, async (c) => {
    const id = parseId(c.req.param('id'))
    if (id === null) return c.json({ error: 'Invalid promotion id' }, 400)
    const supabase = c.get('supabase')
    const body = action === 'hide' ? await c.req.json().catch(() => ({})) : {}
    const { error } = action === 'hide'
      ? await supabase.rpc('promotion_hide', { p_promotion: id, p_whole_page: body.whole_page === true })
      : await supabase.rpc(action === 'seen' ? 'promotion_seen' : 'promotion_clicked', { p_promotion: id })
    if (error) console.error(`promotion ${action}:`, error.message)
    return c.json({ ok: !error })
  })
}

// ─────────────────────────────────────────────────────────── the page's managers

// What was promoted, in the words the managers recognize: the post's first words / the job's title.
async function withTargets(supabase: any, rows: any[]) {
  const postIds = rows.filter((r) => r.post_id).map((r) => r.post_id)
  const jobIds = rows.filter((r) => r.job_id).map((r) => r.job_id)
  const [{ data: posts }, { data: jobs }] = await Promise.all([
    postIds.length ? supabase.from('posts').select('id, message, sent_at').in('id', postIds) : { data: [] },
    jobIds.length ? supabase.from('open_position').select('id, job_id, job_title, status').in('id', jobIds) : { data: [] },
  ])
  const postById = new Map((posts || []).map((p: any) => [p.id, p]))
  const jobById = new Map((jobs || []).map((j: any) => [j.id, j]))
  const snippet = (html: string | null) =>
    (html ?? '').replace(/<[^>]*>/g, ' ').replace(/&nbsp;/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 140)
  return rows.map((r) => {
    const post: any = r.post_id ? postById.get(r.post_id) : null
    const job: any = r.job_id ? jobById.get(r.job_id) : null
    return {
      ...r,
      target: post
        ? { kind: 'post', id: post.id, label: snippet(post.message), date: post.sent_at }
        : job
          ? { kind: 'job', id: job.job_id, label: job.job_title, open: job.status === 'open' }
          : null,
    }
  })
}

export async function promotionsWithStats(supabase: any, rows: any[], companyId: number | null) {
  const { data: stats, error } = await supabase.rpc('promotion_stats', { p_company: companyId })
  if (error) console.error('promotion stats:', error.message)
  const byId = new Map((stats || []).map((s: any) => [s.promotion_id, s]))
  const now = Date.now()
  return (await withTargets(supabase, rows)).map((r: any) => {
    const s: any = byId.get(r.id) ?? {}
    const reached = Number(s.reached ?? 0)
    // "running" campaigns that are past their dates or their goal show as finished
    const finished = r.status === 'active' && (new Date(r.ends_at).getTime() <= now || reached >= r.reach_goal)
    return {
      ...r,
      display_status: finished ? 'completed' : r.status,
      stats: { reached, views: Number(s.views ?? 0), clicks: Number(s.clicks ?? 0), hides: Number(s.hides ?? 0), page_hides: Number(s.page_hides ?? 0) },
    }
  })
}

// GET /api/promotions/company/:companyId — the page's campaigns with their totals.
app.get('/company/:companyId', async (c) => {
  const companyId = parseId(c.req.param('companyId'))
  if (companyId === null) return c.json({ error: 'Invalid company id' }, 400)
  const supabase = c.get('supabase')
  const user = c.get('user')
  const role = await getCompanyRole(supabase, user.id, companyId)
  if (!role && user.app_metadata?.is_admin !== true) return c.json({ error: 'Not allowed' }, 403)

  const { data, error } = await supabase.from('promotions').select(PROMOTION_COLUMNS)
    .eq('company_id', companyId).order('created_at', { ascending: false }).limit(100)
  if (error) return dbErrorResponse(c, error)
  return c.json({
    promotions: await promotionsWithStats(supabase, data || [], companyId),
    options: { reach_goals: REACH_GOALS, durations: DURATIONS, reminder_days: REMINDER_DAYS },
  })
})

// POST /api/promotions/company/:companyId
//   { target_type: 'post'|'job', post_id? | job_id? (the board's job id), reach_goal, days, reminder: boolean, note? }
// Asks Duallin to promote; nothing is shown before an admin approves it.
app.post('/company/:companyId', async (c) => {
  const companyId = parseId(c.req.param('companyId'))
  if (companyId === null) return c.json({ error: 'Invalid company id' }, 400)
  const supabase = c.get('supabase')
  const user = c.get('user')
  const body = await c.req.json().catch(() => ({}))

  const targetType = body.target_type
  if (targetType !== 'post' && targetType !== 'job') return c.json({ error: 'target_type must be post or job' }, 400)
  const reachGoal = Number(body.reach_goal)
  const days = Number(body.days)
  if (!REACH_GOALS.includes(reachGoal)) return c.json({ error: 'Invalid reach goal' }, 400)
  if (!DURATIONS.includes(days)) return c.json({ error: 'Invalid duration' }, 400)
  const note = typeof body.note === 'string' && body.note.trim() ? body.note.trim().slice(0, 500) : null

  let postId: string | null = null
  let jobRowId: number | null = null
  let targetLabel = ''
  if (targetType === 'post') {
    postId = typeof body.post_id === 'string' ? body.post_id.trim() : null
    if (!postId) return c.json({ error: 'post_id is required' }, 400)
    const { data: post } = await supabase.from('posts').select('id, message').eq('id', postId).maybeSingle()
    if (!post) return c.json({ error: 'Post not found' }, 404)
    targetLabel = (post.message ?? '').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 120)
  } else {
    const jobId = typeof body.job_id === 'string' || typeof body.job_id === 'number' ? String(body.job_id) : ''
    if (!/^\d{1,20}$/.test(jobId)) return c.json({ error: 'job_id is required' }, 400)
    const { data: job } = await supabase.from('open_position').select('id, job_title').eq('job_id', jobId).maybeSingle()
    if (!job) return c.json({ error: 'Job not found' }, 404)
    jobRowId = job.id
    targetLabel = job.job_title ?? ''
  }

  const now = new Date()
  const { data, error } = await supabase.from('promotions').insert({
    company_id: companyId,
    target_type: targetType,
    post_id: postId,
    job_id: jobRowId,
    reach_goal: reachGoal,
    starts_at: now.toISOString(),
    ends_at: new Date(now.getTime() + days * 24 * 3600 * 1000).toISOString(),
    reminder_after_days: body.reminder === true ? REMINDER_DAYS : null,
    note,
  }).select(PROMOTION_COLUMNS).single()
  if (error) return dbErrorResponse(c, error)

  try {
    const [{ data: me }, { data: company }] = await Promise.all([
      supabase.from('users').select('first_name, last_name').eq('uuid', user.id).maybeSingle(),
      supabase.from('companies').select('name').eq('id', companyId).maybeSingle(),
    ])
    await sendNewPromotionAlert({
      promotionId: data.id,
      companyName: company?.name ?? '',
      requesterName: [me?.first_name, me?.last_name].filter(Boolean).join(' '),
      targetType,
      targetLabel,
      reachGoal,
      days,
      reminderAfterDays: data.reminder_after_days,
      note,
    })
  } catch (err) {
    console.error('new promotion alert:', (err as Error).message)
  }

  const [withStats] = await promotionsWithStats(supabase, [data], companyId)
  return c.json(withStats, 201)
})

// POST /api/promotions/:id/end — the page's manager ends her campaign (or withdraws a request).
app.post('/:id/end', async (c) => {
  const id = parseId(c.req.param('id'))
  if (id === null) return c.json({ error: 'Invalid promotion id' }, 400)
  const supabase = c.get('supabase')
  const { data, error } = await supabase.from('promotions').update({ status: 'ended' }).eq('id', id)
    .select(PROMOTION_COLUMNS).maybeSingle()
  if (error) return dbErrorResponse(c, error)
  if (!data) return c.json({ error: 'Not found' }, 404)
  const [withStats] = await promotionsWithStats(supabase, [data], data.company_id)
  return c.json(withStats)
})

export default app
