// Reads a CV with the model into the raw shape of cvImport.ts: the text when the file has text,
// page images for a scan (the model then also returns what it read, which cvImport checks against).
import OpenAI from 'https://esm.sh/openai@4'
import { CHAT_MODEL } from './openaiModels.ts'
import { buildCvSchema, CV_SYSTEM_PROMPT, type CvRaw } from './cvImport.ts'

export const CV_MAX_TEXT = 30_000 // characters — about eight pages, more than any CV
export const CV_MAX_IMAGES = 5 // pages of a scan

export interface CvInput {
  text?: string
  /** data URLs of page images (image/png, image/jpeg, image/webp) */
  images?: string[]
}

export async function readCv(
  openai: OpenAI,
  input: CvInput,
  dictionaries: { degrees: string[]; fields: string[] },
  effort: 'none' | 'low' = 'none',
): Promise<CvRaw> {
  const images = (input.images ?? []).slice(0, CV_MAX_IMAGES)
  const user = images.length
    ? [
      { type: 'text', text: 'The CV, page by page:' },
      ...images.map((url) => ({ type: 'image_url', image_url: { url, detail: 'high' } })),
    ]
    : `The CV text:\n\n${(input.text ?? '').slice(0, CV_MAX_TEXT)}`
  const res = await openai.chat.completions.create({
    model: CHAT_MODEL,
    reasoning_effort: effort as any, // openai@4's types predate 'none'
    messages: [
      { role: 'system', content: CV_SYSTEM_PROMPT },
      { role: 'user', content: user as any },
    ],
    response_format: { type: 'json_schema', json_schema: buildCvSchema(dictionaries.degrees, dictionaries.fields) as any },
    max_completion_tokens: 16_000,
  })
  const choice = res.choices[0]
  if (choice?.message?.refusal) throw new Error('cv_refused')
  if (choice?.finish_reason === 'length') throw new Error('cv_too_long')
  return JSON.parse(choice?.message?.content ?? '{}') as CvRaw
}
