// supabase/functions/api/routes/me.ts
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import OpenAI from "https://esm.sh/openai@4";
import { calculateProfileStrength, calculateActivityScore } from './_scoreHelpers.ts'
import { sendWelcomeEmail } from '../lib/emails/welcome.ts'
import { adminClient } from '../lib/emailPrefs.ts'
import { CONTENT_ROLES, hasCompanyRole } from '../lib/companyAccess.ts'

const app = new Hono()

export async function updateUserVector(userId: string) {
  try {
    const openai = new OpenAI({ apiKey: Deno.env.get("TEST_OPENAI_API_KEY") });
    const supabaseAdmin = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!
    );

    const { data: user, error } = await supabaseAdmin
      .from("users")
      .select("headline, about, skills, interests, languages, work_preferences, experience, education, certifications, projects, location, role")
      .eq("uuid", userId)
      .single();

    if (error || !user) return;

    const experienceText = (user.experience ?? [])
      .map((e: any) => [e.title, typeof e.company === 'object' ? e.company?.name : e.company].filter(Boolean).join(" at "))
      .join(", ");

    const educationText = (user.education ?? [])
      .map((e: any) => [e.degree, e.institution].filter(Boolean).join(" from "))
      .join(", ");

    const certificationsText = (user.certifications ?? [])
      .map((c: any) => c.name || c.title || c).filter(Boolean)
      .join(", ");

    const projectsText = (user.projects ?? [])
      .map((p: any) => [p.name, (p.technologies ?? []).join(" "), p.description?.slice(0, 200)]
        .filter(Boolean).join(" — "))
      .join(", ");

    const languagesText = (user.languages ?? [])
      .map((l: any) => typeof l === 'object' ? (l.language || l.name) : l).filter(Boolean)
      .join(", ");

    const parts = [
      user.role && `Role: ${user.role}`,
      user.location && `Location: ${user.location}`,
      user.headline && `Headline: ${user.headline}`,
      user.about && `About: ${user.about}`,
      user.skills?.length && `Skills: ${user.skills.join(", ")}`,
      user.interests?.length && `Interests: ${user.interests.join(", ")}`,
      languagesText && `Languages: ${languagesText}`,
      user.work_preferences?.length && `Work Preferences: ${user.work_preferences.join(", ")}`,
      experienceText && `Experience: ${experienceText}`,
      educationText && `Education: ${educationText}`,
      certificationsText && `Certifications: ${certificationsText}`,
      projectsText && `Projects: ${projectsText}`,
    ].filter(Boolean).join("\n");

    if (!parts.trim()) return;

    const embRes = await openai.embeddings.create({
      model: "text-embedding-3-small",
      input: parts.slice(0, 8000),
    });

    await supabaseAdmin.from("users_vectors").upsert({
      user_id: userId,
      vector: embRes.data[0].embedding,
      updated_at: new Date().toISOString(),
    }, { onConflict: "user_id" });

    console.log(`Vector updated for user: ${userId}`);
  } catch (err) {
    console.error("Error updating user vector:", err);
  }
}

// "Open to work" lives in member_job_seeking (only she reads her row), not on users:
// added to her profile as job_seeking_status / job_seeking_visibility, as before.
export async function withJobSeeking(supabase: any, userId: string, row: any) {
  const { data, error } = await supabase
    .from('member_job_seeking')
    .select('status, visibility')
    .eq('user_uuid', userId)
    .maybeSingle()
  if (error) {
    console.error('member_job_seeking read failed:', error.message)
    return row
  }
  row.job_seeking_status = data?.status ?? null
  row.job_seeking_visibility = data?.visibility ?? 'recruiters'
  return row
}

// --------------------------------------------------------------------
// GET /api/me
// שליפת פרופיל המשתמש המחובר
// --------------------------------------------------------------------
app.get('/', async (c) => {
  const user = c.get('user')

  if (!user) {
    return c.json({ error: 'Unauthorized: You must be logged in to view profile' }, 401)
  }

  const supabase = c.get('supabase')

  const { data: userData, error } = await supabase
    .from('users')
    .select('*')
    .eq('uuid', user.id)
    .single()

  if (error) {
    return c.json({ error: error.message }, 400)
  }

  // שליפת נתוני חברות עבור ה-experiences וה-projects
  const experienceList = Array.isArray(userData.experience) ? userData.experience : []
  const projectsList = Array.isArray(userData.projects) ? userData.projects : []
  const companyIds = [...experienceList, ...projectsList]
    .map((item: any) => item.company)
    .filter((id: any) => typeof id === 'number')

  if (companyIds.length > 0) {
    const { data: companies } = await supabase
      .from('companies')
      .select('id, name, logo')
      .in('id', companyIds)

    if (companies) {
      const enrich = (item: any) => ({
        ...item,
        company: companies.find((comp: any) => comp.id === item.company) || item.company
      })
      if (experienceList.length > 0) userData.experience = experienceList.map(enrich)
      if (projectsList.length > 0) userData.projects = projectsList.map(enrich)
    }
  }

  // שליפת החברה הנוכחית לתצוגה מהירה
  const currentExp = userData.experience?.find((exp: any) => exp.current === true)
  if (currentExp?.company && typeof currentExp.company === 'object') {
    userData.company = currentExp.company
  }

  // --- לוגיקת IMAGE החדשה (כמו ב-PROFILE) ---
  // מחזיר true אם יש ערך ב-image, אחרת null
  userData.image = !!userData.image ? true : null;

  await withJobSeeking(supabase, user.id, userData)

  return c.json(userData)
})

// --------------------------------------------------------------------
// PUT /api/me
// עדכון פרופיל (ללא תמונת פרופיל)
// --------------------------------------------------------------------
app.put('/', async (c) => {
  const user = c.get('user')

  if (!user) {
    return c.json({ error: 'Unauthorized' }, 401)
  }

  const supabase = c.get('supabase')
  const payload = await c.req.json()
  const profileData = payload.profile || payload

  const EMBEDDING_FIELDS = ['headline', 'about', 'skills', 'interests', 'languages', 'work_preferences', 'experience', 'education', 'certifications', 'projects', 'location', 'role'];

  // שלוף מצב נוכחי לפני העדכון - להשוואה
  const { data: currentUser } = await supabase
    .from('users')
    .select(EMBEDDING_FIELDS.join(', ') + ', values_agreed')
    .eq('uuid', user.id)
    .single()

  const updateData: any = {
    first_name: profileData.first_name,
    last_name: profileData.last_name,
    phone: profileData.phone,
    headline: profileData.headline,
    location: profileData.location,
    about: profileData.about,
    interests: profileData.interests,
    languages: profileData.languages,
    work_preferences: profileData.work_preferences,
    experience: profileData.experience,
    education: profileData.education,
    certifications: profileData.certifications,
    projects: profileData.projects,
    skills: profileData.skills,
    github_url: profileData.github_url ?? null,
    website_url: profileData.website_url ?? null,
    cover_image_url: profileData.cover_image_url ?? null,
    values_agreed: profileData.values_agreed
  };

  if (profileData.values_agreed === true && !currentUser?.values_agreed) {
    updateData.values_agreed_at = new Date().toISOString();
  }

  const { data, error } = await supabase
    .from('users')
    .update(updateData)
    .eq('uuid', user.id)
    .select()
    .single()

  if (error) {
    return c.json({ error: error.message }, 400)
  }

  // עדכון ה-vector רק אם שדה משמעותי באמת השתנה
  const hasEmbeddingChange = currentUser && EMBEDDING_FIELDS.some(
    field => JSON.stringify(profileData[field]) !== JSON.stringify(currentUser[field])
  );
  if (hasEmbeddingChange) {
     updateUserVector(user.id);
  }

  // מחזירים לקליינט תשובה עם ה-Mapping החדש
  // ה-select() למעלה שלף גם את התמונה הקיימת ב-DB, אז נוכל להחזיר אותה נכון לקליינט
  const responseData = {
    ...data,
    image: !!data.image ? true : null
  };
  await withJobSeeking(supabase, user.id, responseData)

  return c.json(responseData)
})

// --------------------------------------------------------------------
// PUT /api/me/image
// עדכון תמונת פרופיל בלבד (עם ואלידציה של הקישור)
// --------------------------------------------------------------------
app.put('/image', async (c) => {
  const user = c.get('user')

  if (!user) {
    return c.json({ error: 'Unauthorized' }, 401)
  }

  const supabase = c.get('supabase')
  const payload = await c.req.json()
  const newImageUrl = payload.image

  // בדיקת תקינות הקישור
  const SUPABASE_URL_PREFIX = 'https://csfyofqntrfxsystdzca.supabase.co/storage/v1/object/public/profile-images/profile-images-folder/';  
  if (newImageUrl !== null && (typeof newImageUrl !== 'string' || !newImageUrl.startsWith(SUPABASE_URL_PREFIX))) {
    return c.json({ error: 'Invalid image URL format or missing image' }, 400)
  }

  // ביצוע העדכון - רק לשדה image
  const { data, error } = await supabase
    .from('users')
    .update({ image: newImageUrl ?? null })
    .eq('uuid', user.id)
    .select('image') 
    .single()

  if (error) {
    return c.json({ error: error.message }, 400)
  }

  // מחזירים תשובה באותו מבנה מיפוי כמו בראוט הראשי
  const responseData = {
    image: !!data.image ? true : null
  }

  return c.json(responseData)
})


// --------------------------------------------------------------------
// PUT /api/me/status
// עדכון סטטוס משתמש (מותר רק onboarding -> active)
// Body נתמך: { status: "active" }  
// --------------------------------------------------------------------
app.put('/status', async (c) => {
  try {
    const user = c.get('user')
    const supabase = c.get('supabase')

    if (!user) {
      return c.json({ error: 'Unauthorized' }, 401)
    }

    // קרא body בצורה בטוחה
    const payload = await c.req.json().catch(() => ({} as any))

    // 1) { status: "active" }
    const requestedStatus = typeof payload?.status === 'string' ? payload.status.trim().toLowerCase() : null

    const wantsActive = requestedStatus === 'active' 
    // אם לא ביקשו Active — לא משנים כלום
    if (!wantsActive) {
      return c.json({
        updated: false,
        reason: 'No change: only "active" is allowed',
      })
    }

    // שלוף מצב נוכחי לפני העדכון - להשוואה
    const { data: currentUser, error: currentErr } = await supabase
      .from('users')
      .select('status')
      .eq('uuid', user.id)
      .single()

    if (currentErr) {
      return c.json({ error: currentErr.message }, 500)
    }

    // רק אם כרגע onboarding מאפשרים מעבר ל-active
    if (currentUser?.status !== 'onboarding') {
      return c.json({
        updated: false,
        reason: `No change: status must be "onboarding" to update (current: ${currentUser?.status ?? 'null'})`,
      }, 400)
    }

    // עדכון בפועל
    const { error: updateErr } = await supabase
      .from('users')
      .update({ status: 'Active' })
      .eq('uuid', user.id)

    if (updateErr) {
      return c.json({ error: updateErr.message }, 500)
    }

    // A held invitation (add_held_invites_safe.sql): the DB put her on 'pending_review' instead.
    // No activated_at / welcome yet — both happen when an admin approves her.
    const { data: after } = await supabase.from('users').select('status').eq('uuid', user.id).single()
    if (after?.status === 'pending_review') {
      return c.json({ updated: true, status: 'pending_review' })
    }

    // Welcome email (email plan B4). Separate from the status update so that neither a missing
    // activated_at column nor a mail problem can ever block finishing onboarding.
    // A reply to her own action → sent now, at any hour. If it fails, the hourly job retries.
    const welcome = (async () => {
      const { error } = await adminClient().from('users').update({ activated_at: new Date().toISOString() }).eq('uuid', user.id)
      if (error) console.error('activated_at not saved:', error.message)
      await sendWelcomeEmail(user.id, { immediate: true })
    })().catch((err) => console.error('welcome email failed:', err))
    // @ts-ignore EdgeRuntime exists on Supabase Edge Functions
    if (typeof EdgeRuntime !== 'undefined') EdgeRuntime.waitUntil(welcome)

    return c.json({ updated: true, status: 'active' })
  } catch (e: any) {
    return c.json({ error: e?.message ?? 'Unknown error' }, 500)
  }
})

// --------------------------------------------------------------------
// GET /api/me/strength
// --------------------------------------------------------------------
// PUT /api/me/job-seeking — "open to work": whether she is looking for work now, open to offers,
// or not looking. Recruiters see it in the talent search (badge, filter); other members do not
// see it anywhere in the site. In her own session, her own row only.
app.put('/job-seeking', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)
  const payload = await c.req.json().catch(() => ({} as any))
  const status = payload?.status
  if (!['active', 'open', 'not_looking', null].includes(status)) {
    return c.json({ error: 'status must be active, open, not_looking or null' }, 400)
  }
  // 'recruiters': a badge on her card in the talent search, and the availability filter finds her.
  // 'quiet': no badge, not in the filter — she only ranks higher in recruiters' results.
  const visibility = payload?.visibility === 'quiet' ? 'quiet' : 'recruiters'
  const { error } = await c.get('supabase')
    .from('member_job_seeking')
    .upsert({ user_uuid: user.id, status, visibility, updated_at: new Date().toISOString() }, { onConflict: 'user_uuid' })
  if (error) return c.json({ error: error.message }, 400)
  return c.json({ job_seeking_status: status, job_seeking_visibility: visibility })
})

app.get('/strength', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized: You must be logged in' }, 401)

  const supabase = c.get('supabase')
  try {
    const result = await calculateProfileStrength(supabase, user.id)

    // update cache (fire-and-forget)
    supabase.from('users').update({
      profile_strength_cache: result.percentage,
      scores_cached_at: new Date().toISOString(),
    }).eq('uuid', user.id).then(() => {})

    return c.json(result)
  } catch (err: any) {
    return c.json({ error: err.message }, 500)
  }
})

// --------------------------------------------------------------------
// GET /api/me/activity
// --------------------------------------------------------------------
app.get('/activity', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized: You must be logged in' }, 401)

  const supabase = c.get('supabase')
  try {
    const { data: userData, error: userError } = await supabase
      .from('users')
      .select('created_at')
      .eq('uuid', user.id)
      .single()

    if (userError) return c.json({ error: userError.message }, 400)

    const joinedAt = new Date(userData.created_at)
    const actualDays = Math.floor((Date.now() - joinedAt.getTime()) / (1000 * 60 * 60 * 24))

    const result = await calculateActivityScore(supabase, user.id, user.email, actualDays)

    // update cache (fire-and-forget)
    supabase.from('users').update({
      activity_score_cache: result.score,
      scores_cached_at: new Date().toISOString(),
    }).eq('uuid', user.id).then(() => {})

    return c.json(result)
  } catch (err: any) {
    return c.json({ error: err.message }, 500)
  }
})

// --------------------------------------------------------------------
// PATCH /api/me/companies/:id/bio — update tagline for an owned company
// --------------------------------------------------------------------
app.patch('/companies/:id/bio', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)

  const companyId = parseInt(c.req.param('id'), 10)
  if (isNaN(companyId)) return c.json({ error: 'Invalid company id' }, 400)

  const { bio } = await c.req.json()
  if (typeof bio !== 'string') return c.json({ error: 'bio must be a string' }, 400)

  const supabase = c.get('supabase')

  // She must manage the page (owner / content); row-level security enforces the same on the update
  if (!await hasCompanyRole(supabase, user.id, companyId, CONTENT_ROLES)) {
    return c.json({ error: 'Not found or not authorized' }, 403)
  }

  const { error } = await supabase
    .from('companies')
    .update({ tagline: bio.trim() || null })
    .eq('id', companyId)

  if (error) return c.json({ error: error.message }, 500)
  return c.json({ success: true })
})

// GET /api/me/companies
// Pages the current user may publish as — she manages them as owner or content manager
// (for the compose-dialog identity switcher). With ?all=1: every page she manages, in any
// role (for "My pages").
// --------------------------------------------------------------------
app.get('/companies', async (c) => {
  const user = c.get('user')
  if (!user) return c.json({ error: 'Unauthorized' }, 401)

  const supabase = c.get('supabase')
  const { data, error } = await supabase
    .from('company_admins')
    .select('role, companies(id, name, logo, slug)')
    .eq('user_id', user.id)
    .in('role', c.req.query('all') === '1' ? ['owner', 'content', 'recruiter', 'analyst'] : CONTENT_ROLES)

  if (error) return c.json({ error: error.message }, 500)
  return c.json((data || []).filter((row: any) => row.companies).map((row: any) => ({ ...row.companies, role: row.role })))
})

export default app