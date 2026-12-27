// Post search ranking (POST /api/search-ai): pure functions, no I/O, so the ranking can be
// tested and evaluated offline against real posts.

// מועמדים מהחיפוש הסמנטי (ממוינים לפי דמיון)
export const SEMANTIC_K = 100;
// מועמדים לכל מילה מהחיפוש הטקסטואלי
export const KEYWORD_K_PER_TERM = 60;
// מילה שמופיעה ביותר מחלק זה מהפוסטים לא מביאה מועמדים בעצמה (רק משפיעה על הציון)
const COMMON_TERM_RATIO = 0.1;
const MAX_TERMS = 8;

// משקלות הציון: דמיון סמנטי + כיסוי מילים (משוקלל לפי נדירות) + בונוסים.
// כוילו על 60 חיפושים מול פוסטים אמיתיים (דצמבר 2026)
const W_COVERAGE = 0.25;
const W_SUBJECT = 0.05;
const W_PHRASE = 0.05;
// חדשוּת רק כשובר שוויון בין תוצאות קרובות
const W_RECENCY = 0.03;
const RECENCY_HALF_DAYS = 180;

// סינון: רק מה שקרוב לתוצאה הטובה ביותר, או שמכיל את כל מילות החיפוש.
// הדמיון לבדו לא מבדיל בין חיפוש בלי תשובה לחיפוש אמיתי, לכן אין סף מוחלט
const SCORE_MARGIN = 0.1;
const MIN_RESULTS = 3;
const FULL_COVERAGE = 0.99;
const MAX_RESULTS = 30;

function stripHtml(html: string): string {
  return html
    .replace(/<[^>]*>/g, ' ')
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/\s{2,}/g, ' ')
    .trim();
}

// אותיות שימוש בעברית (ו/ה/ב/ל/מ/כ/ש) בתחילת מילה
const HEBREW_PREFIX = /^(וכש|וש|וה|וב|ול|ומ|וכ|כש|מה|שה|שב|של|שמ|לה|בה|ה|ו|ב|ל|מ|כ|ש)/;
const STOP_WORDS = new Set([
  'של', 'את', 'על', 'עם', 'או', 'גם', 'אם', 'מה', 'איך', 'יש', 'אין', 'זה', 'זו', 'לא', 'כן', 'מי',
  'אני', 'הוא', 'היא', 'אפשר', 'בין', 'כל', 'רק', 'עוד', 'אחרי', 'לפני', 'מישהי', 'מישהו', 'האם',
  'the', 'and', 'for', 'with', 'how', 'what',
]);

// כל מילה בשאילתה → הגרסאות שלה (עם ובלי אותיות שימוש). הקצרה ביותר משמשת ל-ilike.
export function queryTerms(query: string): string[][] {
  const terms: string[][] = [];
  for (const raw of query.toLowerCase().split(/[\s,.;:!?()"'״׳/\\[\]{}]+/)) {
    const word = raw.replace(/^[-_*%]+|[-_*%]+$/g, '');
    if (word.length < 2 || STOP_WORDS.has(word)) continue;
    const variants = new Set([word]);
    if (/^[\u0590-\u05ff]/.test(word) && word.length >= 4) {
      const stripped = word.replace(HEBREW_PREFIX, '');
      if (stripped.length >= 3) variants.add(stripped);
    }
    terms.push([...variants].sort((a, b) => a.length - b.length));
    if (terms.length === MAX_TERMS) break;
  }
  return terms;
}

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

// התאמה של מילה שלמה, כולל אותיות שימוש לפניה בטקסט (״בגוגל״ מתאים ל״גוגל״)
function termMatcher(variants: string[]): RegExp {
  const alts = variants.map(escapeRegExp).join('|');
  return new RegExp(`(?:^|[^\\p{L}\\p{N}])[והבלמכש]{0,3}(?:${alts})(?=$|[^\\p{L}\\p{N}])`, 'u');
}

// ערך בטוח לתוך or() של PostgREST: בתוך מרכאות, בלי תווים שמשנים את התבנית
export function ilikeValue(term: string): string {
  return `"%${term.replace(/["\\%_*]/g, '')}%"`;
}

export interface TermResult {
  // posts that contain the term (ilike on subject or message)
  count: number | null;
  // the newest of them, up to KEYWORD_K_PER_TERM
  rows: any[] | null;
}

export interface RankInput {
  query: string;
  terms: string[][];
  // match_posts rows, best similarity first, with `similarity`
  semanticRows: any[];
  // one per term, same order; null when that keyword query failed
  termResults: (TermResult | null)[];
  totalPosts: number;
  now: number;
  // rows to leave out before choosing (recruiters do not see community-only posts)
  hide?: (post: any) => boolean;
}

// Returns the ids to show, best first
export function rankPosts({ query, terms, semanticRows, termResults, totalPosts, now, hide }: RankInput): string[] {
  const candidates = new Map<string, any>();
  for (const row of semanticRows) candidates.set(String(row.id), row);
  // מי שלא נכנס ל-SEMANTIC_K נמוך מהדמיון האחרון ברשימה
  const similarityFloor = semanticRows.length ? Number(semanticRows[semanticRows.length - 1].similarity) : 0;
  const total = Math.max(totalPosts, 1);

  const termWeights = terms.map((_, i) => {
    const res = termResults[i];
    const df = res?.count ?? 0;
    if (res && df > 0 && df <= total * COMMON_TERM_RATIO) {
      for (const row of res.rows || []) {
        const id = String(row.id);
        if (!candidates.has(id)) candidates.set(id, { ...row, similarity: similarityFloor });
      }
    }
    // נדירות (IDF): מילה נדירה שווה יותר ממילה שמופיעה בכל פוסט
    return Math.log(1 + total / (1 + df));
  });
  const totalWeight = termWeights.reduce((a, b) => a + b, 0) || 1;
  const matchers = terms.map(termMatcher);
  const phrase = terms.length > 1 ? query.trim().toLowerCase() : null;

  const scored = [...candidates.values()]
    .filter((post) => !hide?.(post))
    .map((post: any) => {
      const subject = String(post.subject || '').toLowerCase();
      const text = `${subject}\n${stripHtml(String(post.message || '')).toLowerCase()}`;
      let coverage = 0;
      let subjectCoverage = 0;
      matchers.forEach((re, i) => {
        if (re.test(text)) coverage += termWeights[i];
        if (re.test(subject)) subjectCoverage += termWeights[i];
      });
      coverage /= totalWeight;
      subjectCoverage /= totalWeight;

      const daysOld = post.sent_at ? Math.max(0, (now - new Date(post.sent_at).getTime()) / 86400000) : 730;
      const score = (Number(post.similarity) || 0)
        + W_COVERAGE * coverage
        + W_SUBJECT * subjectCoverage
        + (phrase && text.includes(phrase) ? W_PHRASE : 0)
        + W_RECENCY / (1 + daysOld / RECENCY_HALF_DAYS);
      return { id: String(post.id), coverage, score };
    })
    .sort((a, b) => b.score - a.score);

  const bestScore = scored.length ? scored[0].score : 0;
  return scored
    .filter((p, i) => i < MIN_RESULTS || p.coverage >= FULL_COVERAGE || p.score >= bestScore - SCORE_MARGIN)
    .slice(0, MAX_RESULTS)
    .map((p) => p.id);
}
