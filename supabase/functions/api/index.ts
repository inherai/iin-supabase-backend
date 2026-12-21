// supabase/functions/api/index.ts
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import { cors } from 'https://deno.land/x/hono/middleware.ts'
import { authMiddleware } from './middleware.ts' // <--- הייבוא החדש

// ייבוא הראוטים
import meRoute from './routes/me.ts'
import postsRoute from './routes/posts.ts'
import summaryRoute from './routes/summary.ts'
import searchAiRoute from './routes/search-ai.ts'
import jobsRoute from './routes/jobs.ts'
import profileRoute from './routes/profile.ts'
import publicProfileRoute from './routes/public-profile.ts'
import likeRoute from './routes/like.ts'
import connectionsRoute from './routes/connections.ts'
import companiesRoute from './routes/companies.ts'
import chatRoute from './routes/chat.ts'
import interestsRoute from './routes/interests.ts'
import workPreferencesRoute from './routes/work-preferences.ts'
import languagesRoute from './routes/languages.ts'
import locationsRoute from './routes/locations.ts'
import educationalInstitutionsRoute from './routes/educational-institutions.ts'
import skillsRoute from './routes/skills.ts'
import degreesRoute from './routes/degrees.ts'
import fieldsOfStudyRoute from './routes/fields-of-study.ts'
import activityRoute from './routes/activity.ts'
import savedResourcesRoute from './routes/saved_resources.ts'
import avatarRoute from './routes/avatar.ts'
import inviteRoute from './routes/invite.ts'
import adminRoute from './routes/admin.ts'
import companyInsightsRoute from './routes/company-insights.ts'
import companyJobsRoute from './routes/company_jobs.ts'
import promotionsRoute from './routes/promotions.ts'
import profileImportRoute from './routes/profile-import.ts'
import talentRoute from './routes/talent.ts'
import profileAccessRequestRoute from './routes/profile-access-request.ts'
import linkPreviewRoute from './routes/link-preview.ts'
import platformJoinRequestRoute from './routes/platform-join-request.ts'
import statusRoute from './routes/status.ts'
import articlesRoute from './routes/articles.ts'
import notificationsRoute from './routes/notifications.ts'
import marketStatsRoute from './routes/market-stats.ts'
import jobApplicationsRoute from './routes/job_applications.ts'
import emailPreferencesRoute from './routes/email-preferences.ts'
import emailUnsubscribeRoute from './routes/email-unsubscribe.ts'
import emailWebhookRoute from './routes/email-webhook.ts'
import lifecycleEmailsRoute from './routes/lifecycle-emails.ts'
import translateRoute from './routes/translate.ts'

//const app = new Hono()
// מגדירים שהכל יושב תחת /api
const app = new Hono().basePath('/api')

// 1. לוג לכל בקשה (כדי שנראה ב-Dashboard מה נכנס)
app.use('*', async (c, next) => {
  console.log(`➡️ Incoming request: ${c.req.method} ${c.req.path}`);
  await next();
})

// 1. הגדרת CORS
app.use('/*', cors({
    origin: '*',
    allowHeaders: ['authorization', 'x-client-info', 'content-type'],
    allowMethods: ['POST', 'GET', 'OPTIONS', 'PUT', 'DELETE', 'PATCH'],
    exposeHeaders: ['Content-Length', 'X-Kuma-Revision'],
    maxAge: 600,
    credentials: true,
}))

// 2. הפעלת ה-Middleware שיצרנו בנפרד
app.use('*', authMiddleware)

// 3. הגדרת הנתיבים
app.route('/me', meRoute)
app.route('/posts', postsRoute)
app.route('/summary', summaryRoute)
app.route('/search-ai', searchAiRoute)
app.route('/jobs', jobsRoute)
app.route('/profile', profileRoute)
app.route('/public-profile', publicProfileRoute)
app.route('/like', likeRoute)
app.route('/connections', connectionsRoute)
app.route('/companies', companiesRoute)
app.route('/chat', chatRoute)
app.route('/interests', interestsRoute)
app.route('/work-preferences', workPreferencesRoute)
app.route('/languages', languagesRoute)
app.route('/locations', locationsRoute)
app.route('/educational-institutions', educationalInstitutionsRoute)
app.route('/skills', skillsRoute)
app.route('/degrees', degreesRoute)
app.route('/fields-of-study', fieldsOfStudyRoute)
app.route('/activity', activityRoute)
app.route('/avatar', avatarRoute)
app.route('/saved-resources', savedResourcesRoute)
app.route('/invite', inviteRoute)
app.route('/admin', adminRoute)
app.route('/company-insights', companyInsightsRoute)
app.route('/company-jobs', companyJobsRoute)
app.route('/promotions', promotionsRoute)
app.route('/profile-import', profileImportRoute)
app.route('/talent', talentRoute)
app.route('/profile-access-request', profileAccessRequestRoute)
app.route('/link-preview', linkPreviewRoute)
app.route('/platform-join-request', platformJoinRequestRoute)
app.route('/status', statusRoute)
app.route('/articles', articlesRoute)
app.route('/notifications', notificationsRoute)
app.route('/market-stats', marketStatsRoute)
app.route('/job-applications', jobApplicationsRoute)
app.route('/email-preferences', emailPreferencesRoute)
app.route('/email-unsubscribe', emailUnsubscribeRoute)
app.route('/email-webhook', emailWebhookRoute)
app.route('/lifecycle-emails', lifecycleEmailsRoute)
app.route('/translate', translateRoute)
// בדיקה שהכל חי
app.get('/', (c) => c.text('Inerai API is running 🚀'))

Deno.serve(app.fetch)












