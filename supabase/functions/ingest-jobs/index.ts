// ── Job ingestion endpoint for an outside collecting agent ──────────────────
// POST /functions/v1/ingest-jobs   Authorization: Bearer <agent token>
// Body: { source, run_id, jobs: Job[≤100], completed_boards?: string[] }  (spec v2.1)
//
// This function only checks the request's outer shape and forwards it. Everything that
// matters — the token, every field, the shown HTML, closing jobs — is decided by the
// ingest_jobs() database function, called with the public anon key: the agent never gets
// a key with more rights than its own token, and no service role is used here.
// Deploy with --no-verify-jwt (the agent's token is not a Supabase JWT).

const MAX_BODY_BYTES = 2_000_000
const MAX_JOBS = 100

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  const token = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '').trim()
  if (!token) return json({ error: 'unauthorized' }, 401)

  const raw = await req.text()
  if (new TextEncoder().encode(raw).length > MAX_BODY_BYTES) {
    return json({ error: `request body is larger than ${MAX_BODY_BYTES} bytes; send smaller batches` }, 413)
  }

  let body: any
  try {
    body = JSON.parse(raw)
  } catch {
    return json({ error: 'invalid_request: the body is not valid JSON' }, 400)
  }
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return json({ error: 'invalid_request: the body must be a JSON object' }, 400)
  }
  if (typeof body.source !== 'string' || typeof body.run_id !== 'string') {
    return json({ error: 'invalid_request: source and run_id are required strings' }, 400)
  }
  if (body.jobs !== undefined && (!Array.isArray(body.jobs) || body.jobs.length > MAX_JOBS)) {
    return json({ error: `invalid_request: jobs must be an array of up to ${MAX_JOBS}` }, 400)
  }
  if (body.completed_boards !== undefined && !Array.isArray(body.completed_boards)) {
    return json({ error: 'invalid_request: completed_boards must be an array' }, 400)
  }

  const url = Deno.env.get('SUPABASE_URL')
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY')
  if (!url || !anonKey) {
    console.error('ingest-jobs: SUPABASE_URL / SUPABASE_ANON_KEY missing')
    return json({ error: 'server misconfigured' }, 500)
  }

  let res: Response
  try {
    res = await fetch(`${url}/rest/v1/rpc/ingest_jobs`, {
      method: 'POST',
      headers: { apikey: anonKey, Authorization: `Bearer ${anonKey}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ p_token: token, p_request: body }),
    })
  } catch (err) {
    console.error('ingest-jobs: database unreachable', err)
    return json({ error: 'temporarily unavailable, retry later' }, 503)
  }

  const result = await res.json().catch(() => null)
  if (res.ok) {
    console.log(`ingest-jobs: ${body.source} run ${body.run_id}: +${result?.inserted} ~${result?.updated} ` +
      `rejected ${result?.rejected?.length ?? 0} skipped ${result?.skipped?.length ?? 0}`)
    return json(result)
  }

  // PostgREST passes the SQLSTATE raised by ingest_jobs() through as `code`
  const code = result?.code
  if (code === '28000') return json({ error: 'unauthorized' }, 401)
  if (code === '22023') return json({ error: result?.message ?? 'invalid_request' }, 400)
  console.error('ingest-jobs: rpc failed', res.status, result)
  return json({ error: 'temporarily unavailable, retry later' }, res.status === 429 ? 429 : 503)
})
