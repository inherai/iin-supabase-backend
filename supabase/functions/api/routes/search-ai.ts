// supabase/functions/api/routes/search-ai.ts
import { Hono } from 'https://deno.land/x/hono/mod.ts'
import OpenAI from "https://esm.sh/openai@4";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { POST_EMBEDDING_PARAMS } from '../lib/openaiModels.ts';
import { KEYWORD_K_PER_TERM, SEMANTIC_K, ilikeValue, queryTerms, rankPosts } from '../lib/postSearch.ts';

const app = new Hono()

const RECRUITER_ROLE = 'recruiters';

function isRecruiterViewer(user: any): boolean {
  const role = String(user?.app_metadata?.role ?? '').toLowerCase().trim();
  return role === RECRUITER_ROLE;
}

// POST /api/search-ai
app.post('/', async (c) => {
  try {
    const openai = new OpenAI({ apiKey: Deno.env.get("TEST_OPENAI_API_KEY") });

    const supabaseAdmin = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!
    );

    const currentUser = c.get('user');
    const viewerIsRecruiter = isRecruiterViewer(currentUser);

    const body = await c.req.json().catch(() => ({}));
    const rawUserQuery = typeof body?.query === 'string' ? body.query.trim().slice(0, 500) : '';
    if (!rawUserQuery) {
      return c.json({ items: [], all_sources: [], used_sources: [], answer: '', optimized_query: '' });
    }

    const terms = queryTerms(rawUserQuery);
    const POST_FIELDS = 'id, subject, message, sent_at, community_members_only';

    // =================================================================
    // שלב 1: חיפוש סמנטי + חיפוש מילים (לכל מילה: מספר הפוסטים שמכילים אותה + מועמדים)
    // =================================================================
    const semanticPromise = openai.embeddings.create({
      ...POST_EMBEDDING_PARAMS,
      input: rawUserQuery,
    }).then((emb) => supabaseAdmin.rpc('match_posts', {
      query_embedding: emb.data[0].embedding,
      similarity_threshold: -1,
      match_limit: SEMANTIC_K,
    }).select(POST_FIELDS + ', similarity'));

    const totalPromise = supabaseAdmin
      .from('posts')
      .select('id', { count: 'exact', head: true })
      .not('post_type', 'is', null)
      .neq('post_type', 'email');

    const termPromises = terms.map((variants) => {
      const v = ilikeValue(variants[0]);
      return supabaseAdmin
        .from('posts')
        .select(POST_FIELDS, { count: 'exact' })
        .or(`subject.ilike.${v},message.ilike.${v}`)
        .not('post_type', 'is', null)
        .neq('post_type', 'email')
        .order('sent_at', { ascending: false })
        .limit(KEYWORD_K_PER_TERM);
    });

    const [semanticRes, totalRes, ...termResults] = await Promise.all([semanticPromise, totalPromise, ...termPromises]);
    if (semanticRes.error) throw semanticRes.error;

    termResults.forEach((res) => {
      if (res.error) console.error('[search-ai] keyword query failed:', res.error.message);
    });

    // =================================================================
    // שלב 2: איחוד מועמדים, ציון וסינון
    // =================================================================
    const rankedIds = rankPosts({
      query: rawUserQuery,
      terms,
      semanticRows: (semanticRes.data || []) as any[],
      termResults: termResults.map((res) => res.error ? null : { count: res.count, rows: res.data }),
      totalPosts: totalRes.count || 0,
      now: Date.now(),
      hide: viewerIsRecruiter ? (post) => post.community_members_only === true : undefined,
    });

    // =================================================================
    // שלב 3: העשרה דרך צינור הפיד הרגיל (GET /api/posts?ids=...)
    // אותם מחברים, פרטיות, אנונימיות, ריאקציות, תגובות ו-saved —
    // אחד לאחד עם הפיד. exclude_email שומר על הסינון הקיים של החיפוש.
    // =================================================================
    let enrichedItems: any[] = [];

    if (rankedIds.length > 0) {
      const PROJECT_URL = Deno.env.get('SUPABASE_URL');
      const postsRes = await fetch(
        `${PROJECT_URL}/functions/v1/api/posts?ids=${encodeURIComponent(rankedIds.join(','))}&exclude_email=true`,
        {
          headers: {
            'Authorization': c.req.header('Authorization') || '',
            'Content-Type': 'application/json'
          }
        }
      );
      if (!postsRes.ok) {
        console.error('[search-ai] Failed to enrich via feed pipeline:', await postsRes.text());
        return c.json({ error: 'Failed to enrich search results' }, 500);
      }
      const postsJson = await postsRes.json();
      enrichedItems = postsJson.data || [];
    }

    return c.json({
      items: enrichedItems,
      // backward compat — old frontend reads these fields
      all_sources: enrichedItems,
      used_sources: enrichedItems,
      answer: '',
      optimized_query: rawUserQuery,
    });

  } catch (err: any) {
    console.error("Error in SearchAI:", err);
    return c.json({ error: err.message }, 500);
  }
})

export default app
