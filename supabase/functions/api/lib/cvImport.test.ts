// deno test supabase/functions/api/lib/cvImport.test.ts
import { assert, assertEquals } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import { companyKey, cvSource, type CvRaw, matchInstitution, monthYear, normalizeCv, OTHER, parseYear } from './cvImport.ts'

const YEAR = 2026

Deno.test('parseYear: Gregorian, ranges, short and present', () => {
  assertEquals(parseYear('2019', 'start', YEAR), { year: 2019, current: false })
  assertEquals(parseYear('מאי 2018 - יולי 2020', 'start', YEAR).year, 2018)
  assertEquals(parseYear('מאי 2018 - יולי 2020', 'end', YEAR).year, 2020)
  assertEquals(parseYear('05/2018', 'start', YEAR).year, 2018)
  assertEquals(parseYear('05/18', 'start', YEAR).year, 2018)
  assertEquals(parseYear('עד היום', 'end', YEAR), { year: null, current: true })
  assertEquals(parseYear('Present', 'end', YEAR), { year: null, current: true })
  assertEquals(parseYear('', 'start', YEAR), { year: null, current: false })
  assertEquals(parseYear('1890', 'start', YEAR).year, null)
  assertEquals(parseYear('2040', 'end', YEAR).year, null)
})

Deno.test('parseYear: Hebrew-calendar years start in their first Gregorian year and end in their second', () => {
  assertEquals(parseYear('תשע״ט', 'start', YEAR).year, 2018)
  assertEquals(parseYear('תשע״ט', 'end', YEAR).year, 2019)
  assertEquals(parseYear('תשע"ט', 'start', YEAR).year, 2018)
  assertEquals(parseYear("ה'תשפ\"א", 'start', YEAR).year, 2020)
  assertEquals(parseYear('תשפ״א – תשפ״ב', 'end', YEAR).year, 2022)
  assertEquals(parseYear('תשעט', 'start', YEAR).year, 2018)
  // ordinary words that happen to start like a year are not years
  assertEquals(parseYear('תשובה', 'start', YEAR).year, null)
  assertEquals(parseYear('תוכנה', 'start', YEAR).year, null)
})

Deno.test('monthYear: the certificate editor\'s "Mon YYYY"', () => {
  assertEquals(monthYear('מרץ 2021', YEAR), 'Mar 2021')
  assertEquals(monthYear('03/2021', YEAR), 'Mar 2021')
  assertEquals(monthYear('2021-11', YEAR), 'Nov 2021')
  assertEquals(monthYear('September 2020', YEAR), 'Sep 2020')
  assertEquals(monthYear('2021', YEAR), '2021')
  assertEquals(monthYear('', YEAR), '')
  assertEquals(monthYear(null, YEAR), '')
})

Deno.test('cvSource: names as one run (prefix letters allowed), running text by its words', () => {
  const source = cvSource('ניסיון: עבדתי בגוגל כמפתחת.\nפיתוח שירותי Node.js ו-React,\nבדיקות אוטומטיות.')
  assert(source.has('גוגל'))
  assert(source.has('Node.js'))
  assert(source.has('react'))
  assert(!source.has('Microsoft'))
  assert(source.covers('פיתוח שירותי Node.js ו-React, בדיקות אוטומטיות'))
  assert(!source.covers('הובלת צוות של עשרים מפתחים בפרויקט ענן גדול'))
  assert(source.has(null) && source.covers(''))
})

Deno.test('companyKey: legal endings, ".com" and "Israel" do not split a company', () => {
  assertEquals(companyKey('Wix.com Ltd'), companyKey('wix.com'))
  assertEquals(companyKey('אינטל ישראל בע״מ'), companyKey('אינטל'))
  assertEquals(companyKey('Check Point Software Technologies Ltd.'), companyKey('check point software technologies'))
})

Deno.test('matchInstitution: our spelling when the CV names exactly one, else as written', () => {
  const list = ['בית יעקב החדש', 'אוהל רחל בני ברק', 'אוהל רחל ירושלים']
  assertEquals(matchInstitution('בית יעקב החדש', list), 'בית יעקב החדש')
  assertEquals(matchInstitution('סמינר "בית יעקב החדש" - בני ברק', list), 'בית יעקב החדש')
  assertEquals(matchInstitution('אוהל רחל', list), 'אוהל רחל') // ambiguous: two of ours contain it
  assertEquals(matchInstitution('Hebrew University', list), 'Hebrew University')
})

const CV_TEXT = `שרה כהן
QA Automation Engineer
בני ברק
סיכום: בודקת תוכנה עם ניסיון באוטומציה ובדיקות API.
ניסיון
2021 – היום | בודקת אוטומציה, Wix
כתיבת בדיקות אוטומטיות ב-Selenium ו-Python.
2019 – 2021 | בודקת ידנית, Matrix
השכלה
סמינר בית יעקב החדש, תשע״ט – תשפ״א, הנדסאית תוכנה
כישורים: Selenium, Python, reactjs, React, SQL
שפות: עברית – שפת אם, אנגלית – טובה מאוד
https://github.com/sara-qa`

const RAW: CvRaw = {
  transcript: null,
  first_name: 'שרה',
  last_name: 'כהן',
  headline: 'QA Automation Engineer',
  about: 'בודקת תוכנה עם ניסיון באוטומציה ובדיקות API.',
  location: 'בני ברק',
  github_url: 'github.com/sara-qa',
  website_url: 'https://www.linkedin.com/in/sara',
  experience: [
    { title: 'בודקת אוטומציה', company: 'Wix', location: null, start: '2021', end: 'היום', is_current: false, description: 'כתיבת בדיקות אוטומטיות ב-Selenium ו-Python.' },
    { title: 'בודקת ידנית', company: 'Matrix', location: null, start: '2019', end: '2021', is_current: false, description: null },
    { title: 'מפתחת', company: 'Google', location: null, start: '2017', end: '2018', is_current: false, description: null },
  ],
  education: [{
    institution: 'סמינר בית יעקב החדש', degree_as_written: 'הנדסאית תוכנה', degree: 'Practical Engineer',
    field_as_written: null, field: OTHER, start: 'תשע״ט', end: 'תשפ״א', is_current: false,
  }],
  certifications: [],
  projects: [],
  skills: ['Selenium', 'Python', 'reactjs', 'React', 'SQL', 'Kubernetes'],
  languages: [
    { name_as_written: 'עברית', name: 'hebrew', level: 'Native' },
    { name_as_written: 'אנגלית', name: 'English', level: OTHER },
  ],
}

const DICT = { institutions: ['בית יעקב החדש'], skills: ['React', 'Python', 'SQL', 'Selenium'] }

Deno.test('normalizeCv: profile shapes, dictionaries, and values the CV never said', () => {
  const draft = normalizeCv(RAW, CV_TEXT, DICT, YEAR)
  assertEquals(draft.experience[0], {
    id: 'cv-exp-0', title: 'בודקת אוטומציה', company: 'Wix', location: '', startDate: '2021', endDate: null,
    current: true, description: 'כתיבת בדיקות אוטומטיות ב-Selenium ו-Python.',
  })
  assertEquals(draft.experience[1].endDate, '2021')
  assertEquals(draft.education[0], {
    id: 'cv-edu-0', institution: 'בית יעקב החדש', degree: 'Practical Engineer', field: '', startYear: 2018, endYear: 2021, current: false,
  })
  // reactjs and React are one skill, in our spelling; Kubernetes is not in the CV
  assertEquals(draft.skills, ['Selenium', 'Python', 'React', 'SQL', 'Kubernetes'])
  assertEquals(draft.languages, [{ name: 'Hebrew', level: 'Native' }, { name: 'English', level: '' }])
  assertEquals(draft.github_url, 'https://github.com/sara-qa')
  assertEquals(draft.website_url, null) // LinkedIn is not a personal website
  assertEquals(draft.unverified.sort(), ['experience.2.company', 'experience.2.title', 'skills.4'].sort())
  assertEquals(draft.checked, true)
})

Deno.test('normalizeCv: a long summary is cut at a sentence end, and says so', () => {
  const sentence = 'מפתחת עם ניסיון רב בפיתוח מערכות. '
  const about = sentence.repeat(30).trim()
  const draft = normalizeCv({ ...RAW, about }, `${CV_TEXT}\n${about}`, DICT, YEAR)
  assert(draft.about!.length <= 500)
  assert(draft.about!.endsWith('.'))
  assertEquals(draft.trimmed, ['about'])
})

Deno.test('normalizeCv: an image with no transcript cannot be checked, so nothing is marked', () => {
  const draft = normalizeCv(RAW, '', DICT, YEAR)
  assertEquals(draft.checked, false)
  assertEquals(draft.unverified, [])
  // with a transcript the model read from the image, it is checked against that
  const read = normalizeCv({ ...RAW, transcript: CV_TEXT }, '', DICT, YEAR)
  assertEquals(read.checked, true)
  assert(read.unverified.includes('experience.2.company'))
})
