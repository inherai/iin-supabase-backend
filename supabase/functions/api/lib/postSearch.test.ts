import { assertEquals } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import { ilikeValue, queryTerms, rankPosts } from './postSearch.ts'

const NOW = Date.parse('2026-12-27T12:00:00Z')
const post = (id: string, subject: string, message: string, similarity: number, sent_at = '2026-12-01T00:00:00Z') =>
  ({ id, subject, message, similarity, sent_at, community_members_only: false })

Deno.test('query terms drop stop words and add the word without its Hebrew prefix', () => {
  assertEquals(queryTerms('מה עם המבחן במטריקס'), [['מבחן', 'המבחן'], ['מטריקס', 'במטריקס']])
  // short words keep their letters: "שכר" is not "כר"
  assertEquals(queryTerms('שכר'), [['שכר']])
  assertEquals(queryTerms('Claude, Code!'), [['claude'], ['code']])
})

Deno.test('ilike values cannot break the PostgREST or() filter', () => {
  assertEquals(ilikeValue('a,b(c)'), '"%a,b(c)%"')
  assertEquals(ilikeValue('50%_"x"\\'), '"%50x%"')
})

Deno.test('an exact word match beats a slightly closer vector', () => {
  const ids = rankPosts({
    query: 'NGSoft',
    terms: queryTerms('NGSoft'),
    semanticRows: [post('a', 'משרה חדשה', 'דרושה מפתחת', 0.31), post('b', 'עובדת בNGSoft?', 'אשמח לקשר', 0.29)],
    termResults: [{ count: 1, rows: [] }],
    totalPosts: 1000,
    now: NOW,
  })
  assertEquals(ids[0], 'b')
})

Deno.test('a rare word brings posts the vector search missed', () => {
  const ids = rankPosts({
    query: 'worktree',
    terms: queryTerms('worktree'),
    semanticRows: [post('a', 'git', 'branches', 0.4), post('b', 'x', 'y', 0.3)],
    termResults: [{ count: 1, rows: [post('c', 'משימות במקביל', 'עבודה עם worktree', 0)] }],
    totalPosts: 1000,
    now: NOW,
  })
  assertEquals(ids[0], 'c')
})

Deno.test('recency does not lift an unrelated new post over a relevant old one', () => {
  const ids = rankPosts({
    query: 'החזר מס',
    terms: queryTerms('החזר מס'),
    semanticRows: [
      post('old', 'החזר מס', 'איך מבקשים', 0.55, '2026-01-01T00:00:00Z'),
      post('new', 'שבוע טוב', 'פוסט אחר', 0.45, '2026-12-27T00:00:00Z'),
    ],
    termResults: [{ count: 5, rows: [] }, { count: 20, rows: [] }],
    totalPosts: 1000,
    now: NOW,
  })
  assertEquals(ids[0], 'old')
})

Deno.test('only results close to the best one are returned, at least three', () => {
  const rows = [0.6, 0.55, 0.3, 0.29, 0.28, 0.27].map((s, i) => post(String(i), 's', 'm', s))
  const ids = rankPosts({ query: 'xyz', terms: [], semanticRows: rows, termResults: [], totalPosts: 1000, now: NOW })
  assertEquals(ids, ['0', '1', '2'])
})

Deno.test('hidden posts are left out before choosing', () => {
  const ids = rankPosts({
    query: 'xyz', terms: [], termResults: [], totalPosts: 1000, now: NOW,
    semanticRows: [{ ...post('a', 's', 'm', 0.6), community_members_only: true }, post('b', 's', 'm', 0.5)],
    hide: (p) => p.community_members_only === true,
  })
  assertEquals(ids, ['b'])
})
