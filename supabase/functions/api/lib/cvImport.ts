// A member's CV → her profile. The model copies the CV into the schema below exactly as written
// (her own language, dates raw); this module turns that into the profile's own shapes — years,
// Hebrew-calendar years, our dictionaries — and checks every value against the CV text, so a
// company, school or skill the model made up is shown to her as unverified instead of saved quietly.
// Pure: no network, no database; the route passes the dictionaries in. Tests: cvImport.test.ts.
import { gematriyaStrToNum } from 'npm:@hebcal/core@5'
import { normalizeSkill } from '../routes/_matchHelpers.ts'

export const OTHER = 'Other'
// The levels the languages editor offers (EditLanguagesDialog)
export const LANGUAGE_LEVELS = ['Native', 'Fluent', 'Professional', 'Intermediate', 'Basic', 'Conversational']

// Profile limits: "about" is capped by its editor; the rest keep a stray value from flooding a profile.
const LIMITS = { name: 60, title: 150, place: 120, about: 500, description: 3000, skill: 60, skills: 100, url: 300 }

// ── What the model returns ────────────────────────────────────────────────────
type Str = string | null
export interface CvRaw {
  transcript: Str
  first_name: Str
  last_name: Str
  headline: Str
  about: Str
  location: Str
  github_url: Str
  website_url: Str
  experience: { title: string; company: string; location: Str; start: Str; end: Str; is_current: boolean; description: Str }[]
  education: {
    institution: string; degree_as_written: Str; degree: string; field_as_written: Str; field: string
    start: Str; end: Str; is_current: boolean
  }[]
  certifications: { name: string; issuer: Str; issued: Str; expires: Str; url: Str }[]
  projects: { name: string; description: Str; start: Str; end: Str; is_current: boolean; url: Str; technologies: string[] }[]
  skills: string[]
  languages: { name_as_written: string; name: string; level: string }[]
}

/** Structured-outputs schema; degrees and fields come from our dictionaries, so the model picks ours. */
export function buildCvSchema(degrees: string[], fields: string[]) {
  const text = { type: 'string' }
  const maybe = { type: ['string', 'null'] }
  const flag = { type: 'boolean' }
  const object = (properties: Record<string, unknown>) =>
    ({ type: 'object', additionalProperties: false, required: Object.keys(properties), properties })
  const list = (items: unknown) => ({ type: 'array', items })
  return {
    name: 'cv_extraction',
    strict: true,
    schema: object({
      transcript: maybe,
      first_name: maybe,
      last_name: maybe,
      headline: maybe,
      about: maybe,
      location: maybe,
      github_url: maybe,
      website_url: maybe,
      experience: list(object({
        title: text, company: text, location: maybe, start: maybe, end: maybe, is_current: flag, description: maybe,
      })),
      education: list(object({
        institution: text,
        degree_as_written: maybe,
        degree: { type: 'string', enum: [...new Set([...degrees, OTHER])] },
        field_as_written: maybe,
        field: { type: 'string', enum: [...new Set([...fields, OTHER])] },
        start: maybe, end: maybe, is_current: flag,
      })),
      certifications: list(object({ name: text, issuer: maybe, issued: maybe, expires: maybe, url: maybe })),
      projects: list(object({
        name: text, description: maybe, start: maybe, end: maybe, is_current: flag, url: maybe, technologies: list(text),
      })),
      skills: list(text),
      languages: list(object({
        name_as_written: text, name: text, level: { type: 'string', enum: [...LANGUAGE_LEVELS, OTHER] },
      })),
    }),
  }
}

export const CV_SYSTEM_PROMPT = `You read a CV (résumé) and copy it into JSON for a professional community of Haredi (ultra-Orthodox) women in Israeli high-tech.

Copy, don't write:
- Copy every value exactly as it appears in the CV, in the CV's own language (Hebrew stays Hebrew). Do not translate, correct, summarise or improve.
- Never invent. Anything the CV does not state is null, or an empty list.
- Dates: copy them exactly as written ("2019", "05/2018", "תשע״ט", "היום", "Present"). is_current is true only when the CV says the role or the studies continue now.

Never copy personal identifiers: ID number (תעודת זהות), phone, email, street address, date of birth or age, marital status, children, photo.

Sections:
- experience: every job, internship, national service (שירות לאומי) or volunteer role with a title. company is the employer as written. description is that role's own text (bullets joined with new lines), or null.
- education: seminaries (סמינר), colleges, universities, practical-engineering programs (הנדסאית), bootcamps and long courses. Copy institution, degree_as_written and field_as_written as written, then set degree and field to the closest value of their lists, or "Other" when none fits. A seminary software track that grants a practical-engineer diploma is "Practical Engineer".
- certifications: certificates, exams and short courses that grant a certificate.
- projects: named projects (a final project / פרויקט גמר, GitHub projects).
- skills: tools, technologies and professional skills, each as a short name as written.
- languages: name is the language in English ("Hebrew", "Yiddish"), name_as_written as in the CV, level the closest value of its list.
- headline: the CV's title line (for example "QA Engineer | Automation"), else null. about: the CV's summary paragraph as written, else null.
- location: the city as written. github_url and website_url: only links the CV shows (not LinkedIn).
- first_name and last_name: the CV owner's name as written.
- transcript: null when you are given text. When you are given images of a CV, the full text exactly as you read it, line by line.`

// ── Dates ─────────────────────────────────────────────────────────────────────
const PRESENT = /(^|[^\p{L}])(present|current|now|today|ongoing|היום|כיום|עכשיו|בהווה)([^\p{L}]|$)/iu

/** Hebrew-calendar years in a date ("תשע״ט", "ה'תשפ\"א") → the Hebrew year (5779). */
function hebrewYears(raw: string): number[] {
  const years: number[] = []
  for (const token of raw.match(/[א-ת'"׳״]{3,8}/g) ?? []) {
    let letters = token.replace(/['"׳״]/g, '')
    if (/^ה['׳]/.test(token)) letters = letters.slice(1) // ה' marks the 5000s
    // 5700–5800 are written תש…/תת…; a plain word (תשובה) is not a year unless it is short or carries a gershayim
    if (!/^ת[שת]/.test(letters) || (letters.length > 4 && !/['"׳״]/.test(token))) continue
    const n = gematriyaStrToNum(letters)
    if (n >= 700 && n <= 800) years.push(5000 + n)
  }
  return years
}

/**
 * A raw CV date → a Gregorian year, or "current". A Hebrew year runs from autumn to autumn, so it
 * starts in its first Gregorian year and ends in its second (תשע״ט: 2018 → 2019).
 */
export function parseYear(raw: Str | undefined, kind: 'start' | 'end', thisYear = new Date().getFullYear()) {
  const s = (raw ?? '').trim()
  if (!s) return { year: null as number | null, current: false }
  if (PRESENT.test(s)) return { year: null as number | null, current: true }
  const years = (s.match(/(?:19|20)\d{2}/g) ?? []).map(Number)
  for (const hebrew of hebrewYears(s)) years.push(hebrew - (kind === 'start' ? 3761 : 3760))
  const short = years.length ? null : s.match(/\b\d{1,2}[./-](\d{2})\b/) // 05/18
  if (short) {
    const y = 2000 + Number(short[1])
    years.push(y <= thisYear + 1 ? y : y - 100)
  }
  const valid = years.filter((y) => y >= 1950 && y <= thisYear + 6)
  if (!valid.length) return { year: null as number | null, current: false }
  return { year: kind === 'start' ? Math.min(...valid) : Math.max(...valid), current: false }
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
const HEBREW_MONTHS = [['ינואר'], ['פברואר'], ['מרץ', 'מרס'], ['אפריל'], ['מאי'], ['יוני'], ['יולי'], ['אוגוסט'], ['ספטמבר'], ['אוקטובר'], ['נובמבר'], ['דצמבר']]

/** A raw certificate date → the editor's "Mon YYYY", or "YYYY" when the CV gives no month, or "". */
export function monthYear(raw: Str | undefined, thisYear = new Date().getFullYear()): string {
  const s = (raw ?? '').trim()
  const { year } = parseYear(s, 'start', thisYear)
  if (!year) return ''
  const lower = s.toLowerCase()
  let month = MONTHS.findIndex((m, i) => lower.includes(m.toLowerCase()) || HEBREW_MONTHS[i].some((h) => s.includes(h)))
  if (month < 0) {
    const numeric = s.match(/\b(\d{1,2})[./-](?:19|20)\d{2}\b/) ?? s.match(/\b(?:19|20)\d{2}[./-](\d{1,2})\b/)
    if (numeric && Number(numeric[1]) >= 1 && Number(numeric[1]) <= 12) month = Number(numeric[1]) - 1
  }
  return month >= 0 ? `${MONTHS[month]} ${year}` : String(year)
}

// ── Checking values against the CV ────────────────────────────────────────────
/** Lower-case letters and digits only: niqqud, quotes and punctuation go, words split by single spaces. */
export function fold(s: string): string {
  return s.normalize('NFKC').toLowerCase()
    .replace(/[֑-ׇ]/g, '')
    .replace(/['"`׳״]/g, '')
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim()
}

export function cvSource(text: string) {
  const folded = ` ${fold(text)} `
  const words = new Set(folded.split(' ').filter(Boolean))
  return {
    /** A name or a short phrase, as one run (a Hebrew prefix letter is fine: "בגוגל" has "גוגל"). */
    has(value: Str | undefined): boolean {
      const v = value ? fold(value) : ''
      return !v || folded.includes(v)
    },
    /** Running text: most of its words appear in the CV (PDF line breaks split sentences anywhere). */
    covers(value: Str | undefined, share = 0.8): boolean {
      const ws = (value ? fold(value) : '').split(' ').filter((w) => w.length > 1)
      return !ws.length || ws.filter((w) => words.has(w)).length / ws.length >= share
    },
  }
}

// ── Dictionaries ──────────────────────────────────────────────────────────────
export interface CvDictionaries {
  institutions: string[]
  skills: string[]
}

/** Same company written differently: "Wix.com Ltd" = "wix", "אינטל ישראל בע״מ" = "אינטל". */
export function companyKey(name: string): string {
  return name.toLowerCase()
    .replace(/\b(inc|ltd|llc|co|corp|gmbh|bv|sa|plc|israel)\b/g, '')
    .replace(/בע["״']?מ|ישראל/g, '')
    .replace(/[^a-z0-9֐-׿]/g, '')
}

/** Our dictionary's name for an institution, when the CV names exactly one of them; else as written. */
export function matchInstitution(value: string, institutions: string[]): string {
  const v = fold(value)
  if (!v) return value
  const exact = institutions.find((name) => fold(name) === v)
  if (exact) return exact
  // The dictionary name inside the CV's longer wording ("סמינר בית יעקב החדש, בני ברק" ⊃ "בית יעקב החדש").
  const inside = institutions.filter((name) => fold(name).length >= 6 && v.includes(fold(name)))
  if (inside.length) return inside.sort((a, b) => b.length - a.length)[0]
  return value
}

// ── The profile draft ─────────────────────────────────────────────────────────
export interface CvDraft {
  first_name: Str
  last_name: Str
  headline: Str
  about: Str
  location: Str
  github_url: Str
  website_url: Str
  experience: { id: string; title: string; company: string; location: string; startDate: string; endDate: string | null; current: boolean; description: string }[]
  education: { id: string; institution: string; degree: string; field: string; startYear: number | null; endYear: number | null; current: boolean }[]
  certifications: { id: string; name: string; issuer: string; issueDate: string; expiryDate: string; credentialUrl: string }[]
  projects: { id: string; name: string; description: string; startDate: string; endDate: string | null; current: boolean; url: string; technologies: string[] }[]
  skills: string[]
  languages: { name: string; level: string }[]
  /** Values not found in the CV text ("experience.1.company") — shown to her to check, unchecked. */
  unverified: string[]
  /** Values cut to the profile's limit ("about"). */
  trimmed: string[]
  /** False when there was no text to check against (an image the model returned no transcript for). */
  checked: boolean
}

function clean(value: Str | undefined, max: number): string {
  const lines = (value ?? '').split('\n').map((line) => line.replace(/\s+/g, ' ').trim())
  return lines.join('\n').replace(/\n{3,}/g, '\n\n').trim().slice(0, max)
}

function httpsUrl(value: Str | undefined): string {
  const s = (value ?? '').trim()
  if (!s || /\s/.test(s) || s.length > LIMITS.url) return ''
  const url = /^https?:\/\//i.test(s) ? s.replace(/^http:/i, 'https:') : `https://${s}`
  try {
    const { hostname } = new URL(url)
    return hostname.includes('.') ? url : ''
  } catch {
    return ''
  }
}

/** Cut at the last sentence end before the limit, so a trimmed summary still reads whole. */
function fitAbout(text: string): { text: string; trimmed: boolean } {
  if (text.length <= LIMITS.about) return { text, trimmed: false }
  const cut = text.slice(0, LIMITS.about)
  const end = Math.max(cut.lastIndexOf('. '), cut.lastIndexOf('.\n'), cut.lastIndexOf('\n'))
  return { text: (end > LIMITS.about / 2 ? cut.slice(0, end + 1) : cut).trim(), trimmed: true }
}

/** Our dictionary's spelling of each skill ("reactjs" → "React"), duplicates dropped; raw kept for checking. */
function snapSkills(values: string[], dictionary: Map<string, string>) {
  const seen = new Set<string>()
  const out: { name: string; raw: string }[] = []
  for (const value of values) {
    const raw = clean(value, LIMITS.skill)
    const key = raw ? normalizeSkill(raw) : ''
    if (!key || seen.has(key)) continue
    seen.add(key)
    out.push({ name: dictionary.get(key) ?? raw, raw })
  }
  return out.slice(0, LIMITS.skills)
}

const titleCase = (s: string) => s.replace(/(^|\s)(\p{Ll})/gu, (_, space, letter) => space + letter.toUpperCase())

export function normalizeCv(raw: CvRaw, sourceText: string, dict: CvDictionaries, thisYear = new Date().getFullYear()): CvDraft {
  const text = sourceText.trim() || (raw.transcript ?? '').trim()
  const source = cvSource(text)
  const checked = text.length > 0
  const unverified: string[] = []
  const trimmed: string[] = []
  const verify = (ok: boolean, path: string) => { if (checked && !ok) unverified.push(path) }
  const skillNames = new Map(dict.skills.map((name) => [normalizeSkill(name), name]))

  const name = (value: Str, path: string) => {
    const s = clean(value, LIMITS.name)
    verify(source.has(s), path)
    return s || null
  }

  const headline = clean(raw.headline, LIMITS.title)
  verify(source.has(headline), 'headline')
  const about = fitAbout(clean(raw.about, 4000))
  verify(source.covers(about.text), 'about')
  if (about.trimmed) trimmed.push('about')
  const location = clean(raw.location, LIMITS.place)
  verify(source.has(location), 'location')

  const experience = (raw.experience ?? [])
    .filter((e) => clean(e.title, LIMITS.title) || clean(e.company, LIMITS.title))
    .map((e, i) => {
      const start = parseYear(e.start, 'start', thisYear)
      const end = parseYear(e.end, 'end', thisYear)
      const current = Boolean(e.is_current || end.current)
      const item = {
        id: `cv-exp-${i}`,
        title: clean(e.title, LIMITS.title),
        company: clean(e.company, LIMITS.title),
        location: clean(e.location, LIMITS.place),
        startDate: start.year ? String(start.year) : '',
        endDate: current || !end.year ? null : String(end.year),
        current,
        description: clean(e.description, LIMITS.description),
      }
      verify(source.has(item.title), `experience.${i}.title`)
      verify(source.has(item.company), `experience.${i}.company`)
      verify(source.covers(item.description), `experience.${i}.description`)
      return item
    })

  const education = (raw.education ?? [])
    .filter((e) => clean(e.institution, LIMITS.title))
    .map((e, i) => {
      const start = parseYear(e.start, 'start', thisYear)
      const end = parseYear(e.end, 'end', thisYear)
      const current = Boolean(e.is_current || end.current)
      const asWritten = clean(e.institution, LIMITS.title)
      const degreeAsWritten = clean(e.degree_as_written, LIMITS.title)
      const fieldAsWritten = clean(e.field_as_written, LIMITS.title)
      verify(source.has(asWritten), `education.${i}.institution`)
      verify(source.has(degreeAsWritten), `education.${i}.degree`)
      verify(source.has(fieldAsWritten), `education.${i}.field`)
      return {
        id: `cv-edu-${i}`,
        institution: matchInstitution(asWritten, dict.institutions),
        degree: e.degree && e.degree !== OTHER ? e.degree : degreeAsWritten,
        field: e.field && e.field !== OTHER ? e.field : fieldAsWritten,
        startYear: start.year ?? null,
        endYear: current ? null : end.year ?? null,
        current,
      }
    })

  const certifications = (raw.certifications ?? [])
    .filter((c) => clean(c.name, LIMITS.title))
    .map((c, i) => {
      const item = {
        id: `cv-cert-${i}`,
        name: clean(c.name, LIMITS.title),
        issuer: clean(c.issuer, LIMITS.title),
        issueDate: monthYear(c.issued, thisYear),
        expiryDate: monthYear(c.expires, thisYear),
        credentialUrl: httpsUrl(c.url),
      }
      verify(source.has(item.name), `certifications.${i}.name`)
      verify(source.has(item.issuer), `certifications.${i}.issuer`)
      return item
    })

  const projects = (raw.projects ?? [])
    .filter((p) => clean(p.name, LIMITS.title))
    .map((p, i) => {
      const start = parseYear(p.start, 'start', thisYear)
      const end = parseYear(p.end, 'end', thisYear)
      const current = Boolean(p.is_current || end.current)
      const item = {
        id: `cv-proj-${i}`,
        name: clean(p.name, LIMITS.title),
        description: clean(p.description, LIMITS.description),
        startDate: start.year ? String(start.year) : '',
        endDate: current || !end.year ? null : String(end.year),
        current,
        url: httpsUrl(p.url),
        technologies: snapSkills(p.technologies ?? [], skillNames).map((s) => s.name),
      }
      verify(source.has(item.name), `projects.${i}.name`)
      verify(source.covers(item.description), `projects.${i}.description`)
      return item
    })

  const skills = snapSkills(raw.skills ?? [], skillNames)
  skills.forEach((skill, i) => verify(source.has(skill.raw), `skills.${i}`))

  const languages = (raw.languages ?? [])
    .filter((l) => clean(l.name, LIMITS.name))
    .map((l, i) => {
      verify(source.has(l.name_as_written), `languages.${i}.name`)
      return { name: titleCase(clean(l.name, LIMITS.name)), level: LANGUAGE_LEVELS.includes(l.level) ? l.level : '' }
    })

  const github = httpsUrl(raw.github_url)
  const website = httpsUrl(raw.website_url)

  return {
    first_name: name(raw.first_name, 'first_name'),
    last_name: name(raw.last_name, 'last_name'),
    headline: headline || null,
    about: about.text || null,
    location: location || null,
    github_url: /(^|\.)github\.com$/i.test(github ? new URL(github).hostname : '') ? github : null,
    website_url: website && !/linkedin\.com/i.test(website) && !/github\.com/i.test(website) ? website : null,
    experience,
    education,
    certifications,
    projects,
    skills: skills.map((s) => s.name),
    languages,
    unverified,
    trimmed,
    checked,
  }
}
