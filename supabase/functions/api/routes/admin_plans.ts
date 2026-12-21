// supabase/functions/api/routes/admin_plans.ts — mounted under /admin (its guard applies).
// Plans and what a page may do: the catalogue (plans × features), a page's plan, its
// exceptions, what it used this period and its credits. All in the admin's own session — the
// database lets only Duallin admins change these tables, and records every change of a page's
// plan, exceptions and credits in its history (migrations/add_entitlements_safe.sql).
// Nothing is charged: there is no payment provider; a plan is set here by hand.
import { Hono } from 'https://deno.land/x/hono/mod.ts'

const app = new Hono()

const companyIdOf = (raw: string): string | null => (/^\d{1,10}$/.test(raw) ? raw : null)
const fail = (c: any, error: { message: string; code?: string }) =>
  c.json({ error: error.message }, error.code === '42501' ? 403 : 400)

// GET /admin/plans — the catalogue: every feature, every plan, and each plan's value per feature.
app.get('/', async (c) => {
  const supabase = c.get('supabase')
  const [features, plans, values, subscriptions] = await Promise.all([
    supabase.from('features').select('key, kind, period, unit, description').order('key'),
    supabase.from('plans').select('key, name, subject_type, is_default, active, sort_order').order('sort_order'),
    supabase.from('plan_features').select('plan_key, feature_key, enabled, limit_value'),
    supabase.from('subscriptions').select('plan_key').eq('subject_type', 'company').in('status', ['trialing', 'active', 'past_due']),
  ])
  const failed = [features, plans, values, subscriptions].find((r) => r.error)
  if (failed) return fail(c, failed.error)
  const pages = new Map<string, number>()
  for (const s of subscriptions.data || []) pages.set(s.plan_key, (pages.get(s.plan_key) ?? 0) + 1)
  return c.json({
    features: features.data,
    plans: (plans.data || []).map((p: any) => ({ ...p, pages: pages.get(p.key) ?? 0 })),
    values: values.data,
  })
})

// POST /admin/plans { key, name } — a new plan for pages, starting with every feature off.
app.post('/', async (c) => {
  const body = await c.req.json().catch(() => ({}))
  const key = typeof body.key === 'string' ? body.key.trim().toLowerCase() : ''
  const name = typeof body.name === 'string' ? body.name.trim() : ''
  if (!/^[a-z0-9_]{2,40}$/.test(key) || !name) return c.json({ error: 'A key (a-z, 0-9, _) and a name are required' }, 400)
  const supabase = c.get('supabase')
  const { data: last } = await supabase.from('plans').select('sort_order').order('sort_order', { ascending: false }).limit(1).maybeSingle()
  const { data, error } = await supabase.from('plans')
    .insert({ key, name, subject_type: 'company', sort_order: (last?.sort_order ?? 0) + 1 })
    .select('key, name, subject_type, is_default, active, sort_order').single()
  if (error) return fail(c, error)
  return c.json({ ...data, pages: 0 }, 201)
})

// PATCH /admin/plans/:key { name?, active? } — the default plan can't be switched off.
app.patch('/:key', async (c) => {
  const body = await c.req.json().catch(() => ({}))
  const updates: Record<string, unknown> = {}
  if (typeof body.name === 'string' && body.name.trim()) updates.name = body.name.trim()
  if (typeof body.active === 'boolean') updates.active = body.active
  if (!Object.keys(updates).length) return c.json({ error: 'Nothing to change' }, 400)
  const supabase = c.get('supabase')
  if (updates.active === false) {
    const { data: plan } = await supabase.from('plans').select('is_default').eq('key', c.req.param('key')).maybeSingle()
    if (plan?.is_default) return c.json({ error: 'The default plan stays active' }, 409)
  }
  const { data, error } = await supabase.from('plans').update(updates).eq('key', c.req.param('key'))
    .select('key, name, subject_type, is_default, active, sort_order').maybeSingle()
  if (error) return fail(c, error)
  if (!data) return c.json({ error: 'Not found' }, 404)
  return c.json(data)
})

// PUT /admin/plans/:key/features/:feature { enabled, limit_value } — one cell of the catalogue.
app.put('/:key/features/:feature', async (c) => {
  const body = await c.req.json().catch(() => ({}))
  if (typeof body.enabled !== 'boolean') return c.json({ error: 'enabled must be true or false' }, 400)
  const limit = body.limit_value === null || body.limit_value === undefined || body.limit_value === '' ? null : Number(body.limit_value)
  if (limit !== null && (!Number.isInteger(limit) || limit < 0)) return c.json({ error: 'limit_value must be a whole number' }, 400)
  const { data, error } = await c.get('supabase').from('plan_features')
    .upsert({ plan_key: c.req.param('key'), feature_key: c.req.param('feature'), enabled: body.enabled, limit_value: limit },
      { onConflict: 'plan_key,feature_key' })
    .select('plan_key, feature_key, enabled, limit_value').single()
  if (error) return fail(c, error)
  return c.json(data)
})

// GET /admin/plans/companies/:id — one page: its plan, every feature's value for it (and where
// the value comes from), its exceptions, what it used this period, its credits.
app.get('/companies/:id', async (c) => {
  const id = companyIdOf(c.req.param('id'))
  if (!id) return c.json({ error: 'Invalid company id' }, 400)
  const supabase = c.get('supabase')
  const subject = { subject_type: 'company', subject_id: id }
  const [company, entitlements, subscriptions, overrides, credits] = await Promise.all([
    supabase.from('companies').select('id, name, slug, logo, page_status').eq('id', Number(id)).maybeSingle(),
    supabase.rpc('entitlements_for', { p_subject_type: 'company', p_subject_id: id }),
    supabase.from('subscriptions').select('id, plan_key, status, current_period_start, current_period_end, source, note, created_at')
      .match(subject).order('created_at', { ascending: false }).limit(20),
    supabase.from('entitlement_overrides').select('id, feature_key, enabled, limit_value, reason, expires_at, created_at')
      .match(subject).order('created_at', { ascending: false }),
    supabase.from('credit_ledger').select('id, delta, reason, ref_type, ref_id, created_at')
      .match(subject).order('created_at', { ascending: false }).limit(50),
  ])
  const failed = [company, entitlements, subscriptions, overrides, credits].find((r) => r.error)
  if (failed) return fail(c, failed.error)
  if (!company.data) return c.json({ error: 'Not found' }, 404)
  const now = Date.now()
  const current = (subscriptions.data || []).find((s: any) =>
    ['trialing', 'active', 'past_due'].includes(s.status) && (!s.current_period_end || new Date(s.current_period_end).getTime() > now))
  return c.json({
    company: company.data,
    subscription: current ?? null,
    subscriptions: subscriptions.data,
    entitlements: entitlements.data,
    overrides: overrides.data,
    credits: {
      balance: (credits.data || []).reduce((sum: number, r: any) => sum + r.delta, 0),
      ledger: credits.data,
    },
  })
})

// PUT /admin/plans/companies/:id/subscription { plan_key | null, current_period_end?, note? }
// Puts the page on a plan (until a date, or open-ended); null takes it back to the default plan.
app.put('/companies/:id/subscription', async (c) => {
  const id = companyIdOf(c.req.param('id'))
  if (!id) return c.json({ error: 'Invalid company id' }, 400)
  const body = await c.req.json().catch(() => ({}))
  const supabase = c.get('supabase')
  const subject = { subject_type: 'company', subject_id: id }

  const { error: endError } = await supabase.from('subscriptions').update({ status: 'canceled', updated_at: new Date().toISOString() })
    .match(subject).in('status', ['trialing', 'active', 'past_due'])
  if (endError) return fail(c, endError)
  if (!body.plan_key) return c.json({ subscription: null })

  const { data, error } = await supabase.from('subscriptions').insert({
    ...subject,
    plan_key: String(body.plan_key),
    status: 'active',
    current_period_end: body.current_period_end || null,
    source: 'manual',
    note: typeof body.note === 'string' && body.note.trim() ? body.note.trim().slice(0, 500) : null,
  }).select('id, plan_key, status, current_period_start, current_period_end, source, note, created_at').single()
  if (error) return fail(c, error)
  return c.json({ subscription: data })
})

// POST /admin/plans/companies/:id/overrides { feature_key, enabled, limit_value?, expires_at?, reason }
// An exception for one page: a benefit, a trial, a block — until a date or until removed.
app.post('/companies/:id/overrides', async (c) => {
  const id = companyIdOf(c.req.param('id'))
  if (!id) return c.json({ error: 'Invalid company id' }, 400)
  const body = await c.req.json().catch(() => ({}))
  if (typeof body.feature_key !== 'string' || typeof body.enabled !== 'boolean') return c.json({ error: 'feature_key and enabled are required' }, 400)
  const reason = typeof body.reason === 'string' ? body.reason.trim() : ''
  if (!reason) return c.json({ error: 'A reason is required' }, 400)
  const limit = body.limit_value === null || body.limit_value === undefined || body.limit_value === '' ? null : Number(body.limit_value)
  if (limit !== null && (!Number.isInteger(limit) || limit < 0)) return c.json({ error: 'limit_value must be a whole number' }, 400)
  const { data, error } = await c.get('supabase').from('entitlement_overrides').insert({
    subject_type: 'company', subject_id: id,
    feature_key: body.feature_key, enabled: body.enabled, limit_value: limit,
    expires_at: body.expires_at || null, reason: reason.slice(0, 500),
  }).select('id, feature_key, enabled, limit_value, reason, expires_at, created_at').single()
  if (error) return fail(c, error)
  return c.json(data, 201)
})

// DELETE /admin/plans/overrides/:overrideId
app.delete('/overrides/:overrideId', async (c) => {
  const overrideId = Number(c.req.param('overrideId'))
  if (!Number.isInteger(overrideId)) return c.json({ error: 'Invalid id' }, 400)
  const { data, error } = await c.get('supabase').from('entitlement_overrides').delete().eq('id', overrideId).select('id').maybeSingle()
  if (error) return fail(c, error)
  if (!data) return c.json({ error: 'Not found' }, 404)
  return c.json({ success: true })
})

// POST /admin/plans/companies/:id/credits { amount, reason } — grant (or, negative, take back) credits.
app.post('/companies/:id/credits', async (c) => {
  const id = companyIdOf(c.req.param('id'))
  if (!id) return c.json({ error: 'Invalid company id' }, 400)
  const body = await c.req.json().catch(() => ({}))
  const amount = Number(body.amount)
  const reason = typeof body.reason === 'string' ? body.reason.trim() : ''
  if (!Number.isInteger(amount) || amount === 0 || Math.abs(amount) > 100000) return c.json({ error: 'A whole, non-zero amount is required' }, 400)
  if (!reason) return c.json({ error: 'A reason is required' }, 400)
  const { data, error } = await c.get('supabase').from('credit_ledger')
    .insert({ subject_type: 'company', subject_id: id, delta: amount, reason: reason.slice(0, 500) })
    .select('id, delta, reason, ref_type, ref_id, created_at').single()
  if (error) return fail(c, error)
  return c.json(data, 201)
})

export default app
