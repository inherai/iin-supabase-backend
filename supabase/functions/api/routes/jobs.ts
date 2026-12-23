import { Hono } from 'https://deno.land/x/hono/mod.ts'
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import OpenAI from 'https://esm.sh/openai@4'
import { CHAT_PARAMS } from '../lib/openaiModels.ts'
import {
  getEmbedding,
  extractSkillsFromJd,
  stripHtml,
  computeMatchScore,
} from './_matchHelpers.ts'

const app = new Hono()
const allowedCategories = new Set(['Development', 'DevOps', 'QA', 'Data', 'Cyber', 'IT', 'Hardware', 'UX/UI', 'Product', 'Management'])
// Always hide LinkedIn-apply jobs that are not associated with a company.
// Keep jobs with a missing apply link: only URLs matching isLinkedInUrl semantics are excluded.
const VISIBLE_JOBS_FILTER =
  'company_id.not.is.null,apply_link.is.null,apply_link.not.ilike.%linkedin.com%'

// A suspended page's jobs leave the board (and can't be opened) until Duallin brings it back.
// Returns the extra or-filter, or null when no page is suspended (the usual case).
async function notSuspendedFilter(client: any): Promise<string | null> {
  const { data } = await client.from('companies').select('id').eq('page_status', 'suspended')
  const ids = (data || []).map((row: { id: number }) => row.id)
  return ids.length ? `company_id.is.null,company_id.not.in.(${ids.join(',')})` : null
}
const ALLOWED_LOCATION_REGIONS = new Set([
  'center',
  'sharon',
  'north',
  'jerusalem',
  'south',
  'nationwide',
])

const numericStrings = (from: number, to: number): string[] =>
  Array.from({ length: to - from + 1 }, (_, i) => String(from + i))

export const SENIORITY_LEVEL_MAP: Record<string, string[]> = {
  Internship: ['Internship', '0'],
  Junior: ['Junior', 'Entry level', 'Associate', ...numericStrings(0, 2)],
  Mid: ['Mid', 'Associate', 'Mid-Senior level', ...numericStrings(2, 4)],
  Senior: ['Senior', 'Mid-Senior level', ...numericStrings(5, 30)],
  Management: ['Management', 'Director', 'Executive'],
}

// `open_position.seniority_level` is free text from the source feed — either a
// raw year count ("5") or a label ("Mid-Senior level"). Map it down to a single
// minimum-years number for display, using the same label vocabulary and ranges
// as SENIORITY_LEVEL_MAP (the lower bound of each category's numeric range).
const SENIORITY_TEXT_TO_MIN_YEARS: Record<string, number> = {
  internship: 0,
  'entry level': 0,
  junior: 0,
  associate: 2, // overlap point of Junior's (0-2) and Mid's (2-4) ranges
  mid: 2,
  'mid-senior level': 4, // top of Mid's range, just below Senior's floor
  senior: 5,
  management: 8,
  director: 8,
  executive: 8,
}

function seniorityLevelToMinYears(raw: string | null | undefined): number | null {
  if (!raw) return null
  const trimmed = raw.trim()
  if (/^\d+$/.test(trimmed)) return parseInt(trimmed, 10)
  return SENIORITY_TEXT_TO_MIN_YEARS[trimmed.toLowerCase()] ?? null
}

app.get('/', async (c) => {
  try {
    const supabaseUrl = Deno.env.get('SUPABASE_URL');
    const supabaseKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
    
    // קבלת המשתמש המחובר (בהנחה שיש auth middleware)
    const currentUser = c.get('user');
    const userId = currentUser?.id;

    if (!supabaseUrl || !supabaseKey) {
      throw new Error('Missing Secrets')
    }

    const supabaseClient = createClient(supabaseUrl, supabaseKey)

    const rawTextSearch = (c.req.query('query') ?? c.req.query('search') ?? '').trim()
    const rawCategory = (c.req.query('category') ?? c.req.query('categories') ?? '').trim()
    const rawSeniorityLevels = (c.req.query('seniority_levels') ?? '').split(',').map((s: string) => s.trim()).filter(Boolean)
    const rawLocationRegions = (
      c.req.query('location_regions') ?? ''
    )
      .split(',')
      .map((value: string) => value.trim().toLowerCase())
      .filter(Boolean)
    const id = c.req.query('id')
    const companyId = c.req.query('company_id')
    const sortByMatch = c.req.query('sort') === 'match'

    const page = parseInt(c.req.query('page') || '1')
    const limit = parseInt(c.req.query('limit') || '25')
    const from = (page - 1) * limit

    // fire-and-forget activity tracking: single job = view, filtered list = search,
    // plain board load = board_visit. Pagination and company-page listings are not counted.
    if (userId && (id || (page === 1 && !companyId))) {
      const hasSearchFilters =
        !!rawTextSearch || !!rawCategory || rawSeniorityLevels.length > 0 || rawLocationRegions.length > 0
      const kind = id ? 'view' : hasSearchFilters ? 'search' : 'board_visit'
      supabaseClient.rpc('record_job_activity', { p_user_id: userId, p_kind: kind })
    }

    let result
    let totalCount = 0
    const notSuspended = await notSuspendedFilter(supabaseClient)

    if (id) {
        // --- תרחיש א': שליפת משרה בודדת ---
        let single = supabaseClient
            .from('open_position')
            .select('*, companies:company_id(id, name, logo, website, linkedin_url)')
            .eq('job_id', id)
            .eq('status', 'open')
            .or(VISIBLE_JOBS_FILTER)
        if (notSuspended) single = single.or(notSuspended)
        const { data, error } = await single.maybeSingle();
        
        if (error) throw error;

        // fire-and-forget: per-job view counter for admin analytics
        if (data?.job_id) {
          supabaseClient.rpc('increment_job_views', { p_job_id: data.job_id })
        }

        // בדיקה אם המשרה הבודדת שמורה + סטטוס הגשת מועמדות
        let isSaved = false;
        let applicationStatus: string | null = null;
        let hasApplied = false;
        let appliedAt: string | null = null;

        if (userId && data) {
            const [saveResult, appResult] = await Promise.all([
                supabaseClient
                    .from('saved_resources')
                    .select('id')
                    .eq('user_id', userId)
                    .eq('saved_resource_id', data.job_id)
                    .eq('saved_resource_type', 'position')
                    .maybeSingle(),
                supabaseClient
                    .from('job_applications')
                    .select('status, applied_at')
                    .eq('user_id', userId)
                    .eq('job_id', data.id)
                    .maybeSingle(),
            ]);
            isSaved = !!saveResult.data;
            applicationStatus = appResult.data?.status ?? null;
            hasApplied = appResult.data?.status === 'applied';
            appliedAt = appResult.data?.applied_at ?? null;
        }

        result = data ? {
            ...data,
            min_experience_years: seniorityLevelToMinYears(data.seniority_level),
            is_saved: isSaved,
            application_status: applicationStatus,
            has_applied: hasApplied,
            applied_at: appliedAt,
        } : null;
        totalCount = data ? 1 : 0;
    } else {
      const to = from + limit - 1
      const textSearch = rawTextSearch.replace(/[%_(),]/g, ' ').trim()
      const category = rawCategory.trim()

      const invalidSeniorityLevels = rawSeniorityLevels.filter(
        (level: string) => !SENIORITY_LEVEL_MAP[level],
      )
      if (invalidSeniorityLevels.length) {
        return c.json(
          {
            error: `Invalid seniority_levels: ${invalidSeniorityLevels.join(',')}`,
            allowed_values: Object.keys(SENIORITY_LEVEL_MAP),
            success: false,
          },
          400,
        )
      }

      const invalidLocationRegions = rawLocationRegions.filter(
        (region: string) => !ALLOWED_LOCATION_REGIONS.has(region),
      )
      if (invalidLocationRegions.length) {
        return c.json(
          {
            error: `Invalid location_regions: ${invalidLocationRegions.join(',')}`,
            allowed_values: [...ALLOWED_LOCATION_REGIONS],
            success: false,
          },
          400,
        )
      }

      let query = supabaseClient
        .from('open_position')
        .select('id, job_id, job_title, company_name, company_id, location, location_region, time_posted, created_at, employment_type, seniority_level, source, apply_method, companies(id, name, logo)', { count: 'exact' })
        .not('job_description_html', 'is', null)
        .eq('status', 'open')
        .or(VISIBLE_JOBS_FILTER)
        .order('created_at', { ascending: false })
      if (notSuspended) query = query.or(notSuspended)

      if (textSearch) {
        query = query.textSearch('fts_tokens', textSearch, {
          config: 'simple',
          type: 'websearch'
        })
      }

      if (category) {
        if (!allowedCategories.has(category)) {
          return c.json(
            {
              error: `Invalid category. Allowed values: ${Array.from(allowedCategories).join(', ')}`,
              success: false,
            },
            400,
          )
        }

        query = query.contains('categories', [category])
      }

      if (rawSeniorityLevels.length) {
        const dbValues = rawSeniorityLevels.flatMap((level: string) => {
          return SENIORITY_LEVEL_MAP[level]
        })
        query = query.in('seniority_level', [...new Set(dbValues)])
      }

      if (rawLocationRegions.length) {
        query = query.in(
          'location_region',
          [...new Set(rawLocationRegions)],
        )
      }

      if (companyId) {
        query = query.eq('company_id', parseInt(companyId))
      }

        const { data, count, error } = await query.range(from, to);

        if (error) throw error;
        
        result = data;

        // --- העשרה: שמירות + סטטוס הגשת מועמדות (Batch, parallel) ---
        if (userId && data && data.length > 0) {
            const jobIds = data.map((j: any) => j.job_id);
            const positionIds = data.map((j: { id: number }) => j.id);

            const [savesResult, applicationsResult] = await Promise.all([
                supabaseClient
                    .from('saved_resources')
                    .select('saved_resource_id')
                    .eq('user_id', userId)
                    .eq('saved_resource_type', 'position')
                    .in('saved_resource_id', jobIds),
                supabaseClient
                    .from('job_applications')
                    .select('job_id, status, applied_at')
                    .eq('user_id', userId)
                    .in('job_id', positionIds),
            ]);

            const savedSet = new Set(savesResult.data?.map((s: any) => s.saved_resource_id));
            // job_applications.job_id = open_position.id (PK), so key by open_position.id
            const applicationMap = new Map(
                applicationsResult.data?.map((a: any) => [String(a.job_id), a]) ?? []
            );

            result = data.map((job: any) => {
                const app = applicationMap.get(String(job.id));
                return {
                    ...job,
                    min_experience_years: seniorityLevelToMinYears(job.seniority_level),
                    is_saved: savedSet.has(job.job_id),
                    application_status: app?.status ?? null,
                    has_applied: app?.status === 'applied',
                    applied_at: app?.applied_at ?? null,
                };
            });
        } else {
            result = data?.map((job: any) => ({
                ...job,
                min_experience_years: seniorityLevelToMinYears(job.seniority_level),
                is_saved: false,
                application_status: null,
                has_applied: false,
                applied_at: null,
            }));
        }

        totalCount = count || 0;

        // --- מיון לפי התאמה לפרופיל ---
        if (sortByMatch && userId && Array.isArray(result) && result.length > 0) {
          try {
            const { data: userVectorRow } = await supabaseClient
              .from('users_vectors')
              .select('vector')
              .eq('user_id', userId)
              .maybeSingle()

            if (userVectorRow?.vector) {
              const openai = new OpenAI({ apiKey: Deno.env.get('TEST_OPENAI_API_KEY') })
              const titles = result.map((j: any) => (j.job_title || '').slice(0, 200))
              const embResult = await openai.embeddings.create({
                model: 'text-embedding-3-small',
                input: titles,
              })
              const userVec: number[] = userVectorRow.vector
              result = result
                .map((job: any, i: number) => ({
                  ...job,
                  _score: cosineSimilarity(userVec, embResult.data[i].embedding),
                }))
                .sort((a: any, b: any) => b._score - a._score)
                .map(({ _score, ...job }: any) => job)
            }
          } catch {
            // fallback: שמור על סדר created_at המקורי
          }
        }
    }

    c.header('Cache-Control', 'private, max-age=300');
    return c.json({
        data: result,
        meta: {
            page: page,
            limit: limit,
            total: totalCount,
            has_more: id ? false : (result.length === limit && (from + result.length) < totalCount)
        },
        success: true
    });

  } catch (error: any) {
    return c.json({ error: error.message, success: false }, 500);
  }
})

// ====================================================================
// GET /api/jobs/:jobId/match-profile — candidate self-match against a job
// ====================================================================
function cosineSimilarity(a: number[], b: number[]): number {
  let dot = 0, normA = 0, normB = 0
  for (let i = 0; i < a.length; i++) {
    dot += a[i] * b[i]; normA += a[i] ** 2; normB += b[i] ** 2
  }
  return normA && normB ? dot / (Math.sqrt(normA) * Math.sqrt(normB)) : 0
}

app.get('/:jobId/match-profile', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)
  if (user.app_metadata?.role === 'recruiters') return c.json({ error: 'Forbidden' }, 403)

  const jobId = c.req.param('jobId')
  const refresh = c.req.query('refresh') === 'true'

  const supabaseAdmin = createClient(
    Deno.env.get('SUPABASE_URL')!,
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  )

  // DB cache check — skip only when user explicitly requests a fresh computation
  if (!refresh) {
    const { data: saved } = await supabaseAdmin
      .from('job_match_results')
      .select('match_score, required, preferred, nice_to_have, experience_years_candidate, experience_years_required, explanation, checked_at, check_count')
      .eq('user_id', user.id)
      .eq('job_id', jobId)
      .maybeSingle()

    if (saved) {
      return c.json({
        match_score: saved.match_score,
        required: saved.required ?? [],
        preferred: saved.preferred ?? [],
        nice_to_have: saved.nice_to_have ?? [],
        experience_years_candidate: saved.experience_years_candidate,
        experience_years_required: saved.experience_years_required,
        explanation: saved.explanation ?? null,
        checked_at: saved.checked_at,
        check_count: saved.check_count,
        source: 'cache',
      })
    }
  }

  // 1. Fetch user vector + job + job cache all in parallel (all only need IDs we already have)
  const [userVectorResult, jobResult, cacheResult] = await Promise.all([
    supabaseAdmin.from('users_vectors').select('vector').eq('user_id', user.id).maybeSingle(),
    supabaseAdmin.from('open_position').select('job_id, job_description_html, job_title').eq('job_id', jobId).single(),
    supabaseAdmin.from('job_embeddings').select('embedding, skills_json').eq('job_id', jobId).single(),
  ])

  if (!userVectorResult.data?.vector) {
    return c.json({ match_score: null, reason: 'no_profile_embedding' })
  }
  const job = jobResult.data
  if (!job) return c.json({ error: 'Job not found' }, 404)

  const jdText = stripHtml(job.job_description_html ?? '') + ' ' + job.job_title
  const needsEmbedding = !cacheResult.data?.embedding
  const needsSkills = !cacheResult.data?.skills_json

  let jobEmbedding: number[]
  let jdSkills: CategorizedSkills

  if (!needsEmbedding && !needsSkills) {
    // 2a. Full cache hit — no OpenAI calls
    jobEmbedding = cacheResult.data.embedding
    jdSkills = cacheResult.data.skills_json as CategorizedSkills
  } else {
    // 2b. Compute whatever is missing, in parallel
    const [embResult, skillsResult] = await Promise.all([
      needsEmbedding ? getEmbedding(jdText).catch(() => null) : Promise.resolve(cacheResult.data?.embedding ?? null),
      needsSkills    ? extractSkillsFromJd(jdText)            : Promise.resolve(cacheResult.data!.skills_json as CategorizedSkills),
    ])
    if (!embResult) return c.json({ error: 'Embedding service unavailable' }, 503)
    jobEmbedding = embResult
    jdSkills = skillsResult

    // Persist only the columns that were missing (upsert touches only provided columns)
    const toSave: Record<string, any> = { job_id: jobId }
    if (needsEmbedding) toSave.embedding = jobEmbedding
    if (needsSkills)    toSave.skills_json = jdSkills
    await supabaseAdmin.from('job_embeddings').upsert(toSave)
  }

  // 3. Cosine similarity + user skills (parallel)
  const [rawSimilarity, userRow] = await Promise.all([
    Promise.resolve(cosineSimilarity(userVectorResult.data.vector, jobEmbedding)),
    supabaseAdmin.from('talent_search_view').select('skills, experience_years').eq('uuid', user.id).single(),
  ])

  const userSkills: string[] = userRow.data?.skills ?? []
  const experienceYears: number = userRow.data?.experience_years ?? 0

  const result = computeMatchScore(rawSimilarity, userSkills, jdSkills, experienceYears)

  // Persist result — increment check_count on re-check
  let checkCount = 1
  if (refresh) {
    const { data: existing } = await supabaseAdmin
      .from('job_match_results')
      .select('check_count')
      .eq('user_id', user.id)
      .eq('job_id', jobId)
      .maybeSingle()
    checkCount = (existing?.check_count ?? 0) + 1
  }
  const checkedAt = new Date().toISOString()
  await supabaseAdmin.from('job_match_results').upsert({
    user_id: user.id,
    job_id: jobId,
    match_score: result.match_score,
    required: result.required,
    preferred: result.preferred,
    nice_to_have: result.nice_to_have,
    experience_years_candidate: result.experience_years_candidate,
    experience_years_required: result.experience_years_required,
    checked_at: checkedAt,
    check_count: checkCount,
  }, { onConflict: 'user_id,job_id' })

  return c.json({ ...result, checked_at: checkedAt, check_count: checkCount, source: 'computed' })
})

// ====================================================================
// POST /api/jobs/:jobId/match-explanation — LLM narrative on match result
// Client sends the already-computed match result; we generate an expert explanation.
// ====================================================================
app.post('/:jobId/match-explanation', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)
  if (user.app_metadata?.role === 'recruiters') return c.json({ error: 'Forbidden' }, 403)

  const jobId = c.req.param('jobId')

  let body: any
  try { body = await c.req.json() } catch { return c.json({ error: 'Invalid body' }, 400) }

  const {
    match_score,
    required = [],
    preferred = [],
    nice_to_have = [],
    experience_years_candidate,
    experience_years_required,
    lang = 'en',
  } = body

  const supabaseAdmin = createClient(
    Deno.env.get('SUPABASE_URL')!,
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  )

  // Fetch job + candidate profile in parallel
  const [jobResult, profileResult] = await Promise.all([
    supabaseAdmin
      .from('open_position')
      .select('job_title, job_description_html')
      .eq('job_id', jobId)
      .single(),
    supabaseAdmin
      .from('talent_search_view')
      .select('headline, about, skills, experience, education, certifications, languages, experience_years')
      .eq('uuid', user.id)
      .single(),
  ])

  const job = jobResult.data
  if (!job) return c.json({ error: 'Job not found' }, 404)

  const profile = profileResult.data
  const profileSkills: string[] = profile?.skills ?? []
  const profileExp: any[] = profile?.experience ?? []
  const profileEdu: any[] = profile?.education ?? []
  const profileCerts: any[] = profile?.certifications ?? []
  const profileLangs: any[] = profile?.languages ?? []

  // Build a concrete profile snapshot for the AI
  const profileSnapshot = [
    `Headline: ${profile?.headline || '(empty)'}`,
    `Bio (About): ${profile?.about ? `"${String(profile.about).slice(0, 250)}"` : '(empty — not filled in)'}`,
    `Skills section (${profileSkills.length}/100 slots used): ${profileSkills.join(', ') || '(none)'}`,
    `Experience (${profileExp.length} roles):\n${
      profileExp.map((e: any) => {
        const co = typeof e.company === 'object' ? e.company?.name ?? '' : (e.company ?? '')
        const desc = e.description ? String(e.description).trim() : ''
        const descLine = desc
          ? `  description: "${desc.slice(0, 200)}${desc.length > 200 ? '...' : ''}"`
          : `  description: [MISSING]`
        return `  - "${e.title}" at ${co}\n${descLine}`
      }).join('\n') || '  (none)'
    }`,
    `Education: ${profileEdu.map((e: any) => `${e.degree} in ${e.field}, ${e.institution}`).join('; ') || '(none)'}`,
    `Certifications: ${profileCerts.length > 0 ? profileCerts.map((c: any) => c.name).join(', ') : '(none)'}`,
    `Languages: ${profileLangs.map((l: any) => `${l.name} (${l.level})`).join(', ') || '(none)'}`,
  ].join('\n')

  const isHebrew = lang === 'he'
  const jdSnippet = stripHtml(job.job_description_html ?? '').slice(0, 500)

  const skillLines = (skills: { skill: string; has: boolean }[], label: string) =>
    skills.length
      ? `${label}:\n${skills.map(s => `  ${s.has ? '✓' : '✗'} ${s.skill}`).join('\n')}`
      : ''

  const expLine = experience_years_required != null
    ? (isHebrew
        ? `ניסיון: יש לך ${experience_years_candidate ?? 0} שנים, נדרש ${experience_years_required}+`
        : `Experience: you have ${experience_years_candidate ?? 0} years, role requires ${experience_years_required}+`)
    : ''

  const systemPrompt = isHebrew
    ? `את מנהלת בכירה בתחום משאבי אנוש ומיועצת קריירה ותיקה עם ניסיון של מעל 20 שנה בגיוס טכנולוגי, ניהול ארגוני ופיתוח הון אנושי בחברות טכנולוגיה. את משלבת אינטואיציה חדה של HR עם הבנה טכנית עמוקה. דברי ישירות, מקצועית ובצורה בונה — כמו יועצת מהימנה, לא כמי שמייצרת דו"חות. פני למועמדת בגוף נקבה ובלשון נוכח: "יש לך", "את מביאה", "כדאי לך", "הפרופיל שלך".`
    : `You are a veteran talent executive and career strategist with over 20 years spanning technical recruiting, people operations, and organizational leadership at high-growth technology companies. You combine razor-sharp HR instincts with deep technical fluency across software engineering, product, and management. Speak directly, professionally, and constructively — like a trusted advisor, not a report generator. Address the candidate in second person: "you have", "your profile", "your experience".`

  const userPrompt = isHebrew
    ? `נתחי את התאמת המועמדת למשרה בהתאם לפרופיל האמיתי שלה. כתבי הערכה מקצועית. החזירי JSON בלבד (ללא markdown). פני למועמדת בגוף נקבה ובלשון נוכח.

=== פרטי המשרה ===
משרה: ${job.job_title}
ציון: ${match_score}/98
${expLine}

${skillLines(required, 'כישורים חובה')}
${skillLines(preferred, 'כישורים יתרון')}
${skillLines(nice_to_have, 'נחמד שיש')}

תיאור המשרה: "${jdSnippet}..."

=== הפרופיל האמיתי של המועמדת ===
${profileSnapshot}

=== כללים לצעדים ===
לפחות 2 מתוך 3 הצעדים חייבים להיות המלצות ספציפיות לשיפור הפרופיל — עם ציון שם הסקשיין בפרופיל (Skills, Bio, Experience, Education, Certifications).
לדוגמה: "הוסיפי Docker לסקשיין Skills — יש לך עוד ${100 - profileSkills.length} מקומות פנויים"
לדוגמה: "הביוגרפיה שלך ריקה — הוסיפי פסקה שמציינת ניסיון ב-X שמופיע כדרישת חובה"
לדוגמה: "לתפקיד ב-${job.job_title} אין תיאור — הוסיפי נקודות בולט שמציגות ניסיון רלוונטי"
צעד אחד לפיתוח מקצועי חיצוני (קורס, סרטיפיקציה, פרויקט).
אל תמציאי — התבססי אך ורק על נתוני הפרופיל שניתנו.

{
  "summary": "2-3 משפטים: הערכה מקצועית של רמת ההתאמה והתמונה הכוללת, בלשון נוכח ונקבה",
  "strengths": "1-2 משפטים: מה ספציפית חיזק את הציון — מדויק לגבי כישורים וניסיון",
  "gaps": "1-2 משפטים: מה ספציפית הוריד את הציון — בונה ומדויק",
  "steps": ["שיפור פרופיל 1 ספציפי (ציון שם הסקשיין)", "שיפור פרופיל 2 ספציפי (ציון שם הסקשיין)", "פיתוח מקצועי חיצוני"]
}`
    : `Analyze this candidate's job match using their REAL profile data. Write a professional assessment. Return ONLY valid JSON (no markdown). Address the candidate in second person.

=== Job Details ===
Role: ${job.job_title}
Score: ${match_score}/98
${expLine}

${skillLines(required, 'Required Skills')}
${skillLines(preferred, 'Preferred Skills')}
${skillLines(nice_to_have, 'Nice-to-have')}

Job context: "${jdSnippet}..."

=== Candidate's Real Profile ===
${profileSnapshot}

=== Steps Rules ===
At least 2 of 3 steps must be specific profile improvement tips — naming the exact profile section (Skills, Bio/About, Experience, Education, Certifications).
Example: "Add Docker to your Skills section — you have ${100 - profileSkills.length} slots remaining"
Example: "Your Bio is empty — add a paragraph highlighting your X experience, which appears as a required skill"
Example: "Your ${job.job_title} role has no description — add bullet points showcasing relevant work"
One step for external professional development (course, certification, side project).
Do NOT invent anything — base all advice strictly on the profile data provided above.

{
  "summary": "2-3 sentences: professional assessment of fit quality and the overall picture",
  "strengths": "1-2 sentences: what specifically elevated the score — precise about skills and experience",
  "gaps": "1-2 sentences: what specifically reduced the score — constructive, specific, no filler",
  "steps": ["Specific profile improvement 1 (name the section)", "Specific profile improvement 2 (name the section)", "External professional development"]
}`

  try {
    const openai = new OpenAI({ apiKey: Deno.env.get('TEST_OPENAI_API_KEY') })

    const completion = await openai.chat.completions.create({
      ...CHAT_PARAMS,
      messages: [
        { role: 'system', content: systemPrompt },
        { role: 'user', content: userPrompt },
      ],
      response_format: { type: 'json_object' },
      temperature: 0.35,
      max_completion_tokens: 700,   // max_tokens is deprecated for the newer models
    })

    const raw = completion.choices[0].message.content || '{}'
    const explanation = JSON.parse(raw)

    // Save explanation alongside the match result (best-effort, don't fail if row missing)
    await supabaseAdmin.from('job_match_results')
      .update({ explanation })
      .eq('user_id', user.id)
      .eq('job_id', jobId)

    return c.json(explanation)
  } catch (e) {
    console.error('match-explanation error:', e)
    return c.json({ error: 'Explanation service unavailable' }, 503)
  }
})

export default app
