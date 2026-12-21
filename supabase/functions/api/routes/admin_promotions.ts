// supabase/functions/api/routes/admin_promotions.ts — mounted under /admin (its guard applies).
// Duallin decides every campaign, and holds the switches. All in the admin's own session: the
// database lets only an admin approve / pause / resume and change the settings
// (migrations/add_company_promotions_safe.sql).
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import { promotionsWithStats } from './promotions.ts'

const app = new Hono()

const STATUSES = ['pending', 'active', 'paused', 'rejected', 'ended']
const PROMOTION_COLUMNS =
  'id, company_id, target_type, post_id, job_id, status, reach_goal, starts_at, ends_at, reminder_after_days, ' +
  'note, review_note, requested_by, reviewed_by, reviewed_at, created_at, company:companies(id, name, slug, logo, page_status)'

// GET /admin/promotions?status=pending|active|paused|rejected|ended|all
app.get('/', async (c) => {
  const supabase = c.get('supabase')
  const status = c.req.query('status') || 'pending'
  if (status !== 'all' && !STATUSES.includes(status)) return c.json({ error: 'Invalid status' }, 400)

  let query = supabase.from('promotions').select(PROMOTION_COLUMNS).order('created_at', { ascending: false }).limit(200)
  if (status !== 'all') query = query.eq('status', status)
  const { data, error } = await query
  if (error) return c.json({ error: error.message }, 400)

  const rows = data || []
  const requesterIds = [...new Set(rows.map((r: any) => r.requested_by).filter(Boolean))]
  const { data: people } = requesterIds.length
    ? await supabase.from('users').select('uuid, first_name, last_name').in('uuid', requesterIds)
    : { data: [] }
  const nameOf = new Map((people || []).map((p: any) => [p.uuid, [p.first_name, p.last_name].filter(Boolean).join(' ')]))

  const promotions = (await promotionsWithStats(supabase, rows, null))
    .map((r: any) => ({ ...r, requester_name: nameOf.get(r.requested_by) ?? null }))
  return c.json({ promotions })
})

// PATCH /admin/promotions/:id { status?, review_note?, reach_goal?, ends_at?, reminder_after_days? }
// Approve (pending → active), reject, pause, resume, end; or adjust a campaign.
app.patch('/:id', async (c) => {
  const id = Number(c.req.param('id'))
  if (!Number.isInteger(id)) return c.json({ error: 'Invalid promotion id' }, 400)
  const body = await c.req.json().catch(() => ({}))
  const updates: Record<string, unknown> = {}
  if (body.status !== undefined) {
    if (!STATUSES.includes(body.status) || body.status === 'pending') return c.json({ error: 'Invalid status' }, 400)
    updates.status = body.status
  }
  if (body.review_note !== undefined) updates.review_note = typeof body.review_note === 'string' && body.review_note.trim() ? body.review_note.trim().slice(0, 1000) : null
  if (body.reach_goal !== undefined) updates.reach_goal = Number(body.reach_goal)
  if (body.ends_at !== undefined) updates.ends_at = body.ends_at
  if (body.reminder_after_days !== undefined) updates.reminder_after_days = body.reminder_after_days === null ? null : Number(body.reminder_after_days)
  if (!Object.keys(updates).length) return c.json({ error: 'Nothing to change' }, 400)

  const supabase = c.get('supabase')
  const { data, error } = await supabase.from('promotions').update(updates).eq('id', id).select(PROMOTION_COLUMNS).maybeSingle()
  if (error) return c.json({ error: error.message }, error.code === '42501' ? 403 : 400)
  if (!data) return c.json({ error: 'Not found' }, 404)
  const [withStats] = await promotionsWithStats(supabase, [data], null)
  return c.json(withStats)
})

// GET / PUT /admin/promotions/settings — the switches and where the feed places a sponsored post.
app.get('/settings', async (c) => {
  const { data, error } = await c.get('supabase').from('promotion_settings').select('*').maybeSingle()
  if (error) return c.json({ error: error.message }, 400)
  return c.json(data)
})

app.put('/settings', async (c) => {
  const body = await c.req.json().catch(() => ({}))
  const updates: Record<string, unknown> = {}
  for (const key of ['enabled', 'feed_enabled', 'board_enabled']) {
    if (typeof body[key] === 'boolean') updates[key] = body[key]
  }
  if (body.feed_position !== undefined) {
    const position = Number(body.feed_position)
    if (!Number.isInteger(position) || position < 4 || position > 20) return c.json({ error: 'feed_position must be 4–20' }, 400)
    updates.feed_position = position
  }
  if (!Object.keys(updates).length) return c.json({ error: 'Nothing to change' }, 400)
  const { data, error } = await c.get('supabase').from('promotion_settings').update(updates).eq('id', true).select('*').maybeSingle()
  if (error) return c.json({ error: error.message }, 400)
  return c.json(data)
})

export default app
