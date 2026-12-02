// dsh-emacs-bridge — LaTeX renderer protocol and bounds.
// Copyright (C) 2026  Chong Yidong <cyd@stupidchicken.com>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.
//
// This module is shared by the standalone MathJax worker (`latex-render.ts`,
// bundled as `lib/latex-render.cjs`), the route's request validation, and the
// host-side worker adapter.  It has no package dependency (only Node's
// `Buffer`), so importing it never pulls MathJax into the host bundle.

/** Most equations a single render request may carry. */
export const MAX_LATEX_ITEMS = 50

/** Longest TeX source for one equation, in UTF-16 code units.  The Emacs
 * scanner caps a span at 4,000 characters; counting UTF-16 units here is
 * never more permissive, so only astral-plane-heavy input can be scanned as
 * renderable and still fall back to source at this cap. */
export const MAX_LATEX_TEX_CHARS = 4000

/** Largest sanitized SVG for one equation, in UTF-8 bytes. */
export const MAX_LATEX_SVG_BYTES = 1024 * 1024

/** Largest serialized JSON response body, in UTF-8 bytes.  The bound covers
 * the whole `{"items":[...]}` payload — JSON escaping, ids, geometry, failure
 * fields, the envelope, and item separators — not just the SVG strings.  A
 * batch that would exceed it fails the offending items instead. */
export const MAX_LATEX_RESPONSE_BYTES = 4 * 1024 * 1024

/** Largest accepted absolute SVG geometry value, in MathJax units (1/1000 em).
 * The widest valid display box is about 35,000 units, so this is far above
 * sound output while still bounding what Emacs has to size. */
export const MAX_LATEX_GEOMETRY = 1_000_000

/** Macro substitutions allowed while converting one equation. */
export const MAX_LATEX_MACROS = 1000

/** Stable per-item failure reasons.  The worker never emits `timeout`; the
 * host adapter uses it when its own wall-clock deadline expires. */
export type LatexFailure = 'parse' | 'too-large' | 'invalid' | 'unsupported-layout' | 'timeout'

/** One equation to render.  `id` is chosen by the host and echoed unchanged. */
export interface LatexItemRequest {
  id: number
  tex: string
  display: boolean
}

/** A rendered equation.  `svg` is the sanitized, size-independent SVG root:
 * it carries `viewBox` but no width/height, and every reference is internal.
 * `viewBox` is `[minX, minY, width, height]`. */
export interface LatexItemSuccess {
  id: number
  ok: true
  svg: string
  viewBox: [number, number, number, number]
}

/** An equation that stays source text in Emacs. */
export interface LatexItemFailure {
  id: number
  ok: false
  error: LatexFailure
}

export type LatexItemResult = LatexItemSuccess | LatexItemFailure

/** Message sent to the bundled worker. */
export interface LatexWorkerRequest {
  type: 'render'
  items: LatexItemRequest[]
}

/** Worker reply: one result per requested item, in request order.  `fault`
 * means the message itself was malformed, so no results can be trusted. */
export type LatexWorkerResponse =
  | { type: 'results', items: LatexItemResult[] }
  | { type: 'fault', error: 'invalid' | 'too-large' }

/** A validated `/latex/render` body, or the status and message to refuse it.
 * 400 is a malformed request; 413 is an input cap (too many items or a too
 * long source). */
export type LatexRequestValidation =
  | { ok: true, items: LatexItemRequest[] }
  | { ok: false, status: 400 | 413, error: string }

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

/** Validate one `/latex/render` request body: exactly one `items` array of
 * exactly `{id, tex, display}` objects with unique non-negative safe-integer
 * ids. Extra fields are refused rather than ignored, because they could only
 * be an attempt to configure the renderer through the request. */
export function validateLatexRequest(body: unknown): LatexRequestValidation {
  if (!isRecord(body)) return { ok: false, status: 400, error: 'body must be a JSON object' }
  const keys = Object.keys(body)
  if (keys.length !== 1 || keys[0] !== 'items') {
    return { ok: false, status: 400, error: 'body must carry exactly one "items" array' }
  }
  const rawItems = body.items
  if (!Array.isArray(rawItems)) return { ok: false, status: 400, error: '"items" must be an array' }
  if (rawItems.length > MAX_LATEX_ITEMS) {
    return { ok: false, status: 413, error: `at most ${MAX_LATEX_ITEMS} items per request` }
  }
  const ids = new Set<number>()
  const items: LatexItemRequest[] = []
  for (const [index, raw] of rawItems.entries()) {
    if (!isRecord(raw)) return { ok: false, status: 400, error: `item ${index} must be an object` }
    const fields = Object.keys(raw)
    if (fields.length !== 3 || fields.some(field => field !== 'id' && field !== 'tex' && field !== 'display')) {
      return { ok: false, status: 400, error: `item ${index} must carry exactly id, tex, and display` }
    }
    const { id, tex, display } = raw
    if (typeof id !== 'number' || !Number.isSafeInteger(id) || id < 0) {
      return { ok: false, status: 400, error: `item ${index} id must be a non-negative safe integer` }
    }
    if (ids.has(id)) return { ok: false, status: 400, error: `item ${index} repeats id ${id}` }
    if (typeof tex !== 'string') return { ok: false, status: 400, error: `item ${index} tex must be a string` }
    if (typeof display !== 'boolean') return { ok: false, status: 400, error: `item ${index} display must be a boolean` }
    if (tex.length > MAX_LATEX_TEX_CHARS) {
      return { ok: false, status: 413, error: `item ${index} TeX exceeds ${MAX_LATEX_TEX_CHARS} characters` }
    }
    ids.add(id)
    items.push({ id, tex, display })
  }
  return { ok: true, items }
}

/** Bytes the route's JSON envelope (without items) contributes. */
const RESPONSE_ENVELOPE_BYTES = Buffer.byteLength('{"items":[]}', 'utf8')

/** Bound a batch of finished results so the route's serialized JSON body fits
 * in `MAX_LATEX_RESPONSE_BYTES`.  Each result is measured as it will actually
 * be sent: `JSON.stringify` covers escaped quotes and backslashes in attribute
 * data as well as ids, geometry, failures, and the envelope, none of which the
 * raw SVG byte count sees.  If the batch is too large, successes are refused
 * from the end (the same prefix-keeps-its-results rule as before) and replaced
 * with `too-large` failures; failure items themselves are kept, since the
 * client matches results by id and at most `MAX_LATEX_ITEMS` of them are tiny. */
export function boundLatexResponse(results: readonly LatexItemResult[]): LatexItemResult[] {
  const sizes = results.map(result => Buffer.byteLength(JSON.stringify(result), 'utf8'))
  const separators = Math.max(0, results.length - 1)
  let bytes = RESPONSE_ENVELOPE_BYTES + separators + sizes.reduce((total, size) => total + size, 0)
  if (bytes <= MAX_LATEX_RESPONSE_BYTES) return [...results]
  const bounded = [...results]
  for (let index = results.length - 1; index >= 0 && bytes > MAX_LATEX_RESPONSE_BYTES; index -= 1) {
    const result = results[index]
    if (!result.ok) continue
    const failure: LatexItemResult = { id: result.id, ok: false, error: 'too-large' }
    const failureSize = Buffer.byteLength(JSON.stringify(failure), 'utf8')
    bytes -= sizes[index] - failureSize
    sizes[index] = failureSize
    bounded[index] = failure
  }
  return bounded
}
