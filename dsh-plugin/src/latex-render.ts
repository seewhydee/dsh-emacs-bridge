// dsh-emacs-bridge — MathJax renderer for DSH-View LaTeX spans.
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
// This module is bundled on its own by `scripts/build-latex-render.mjs` into
// `lib/latex-render.cjs`, a standalone CommonJS file with MathJax and its font
// data inlined.  When that file is the entry point of a `worker_threads`
// Worker it serves render requests over `parentPort`; `require()`ing it from
// an ordinary process only exposes the functions below.  Nothing in the host
// plugin imports this module, so MathJax never loads unless the worker runs.
//
// MathJax output is parsed and sanitized as SVG text before it leaves the
// worker: the conversion tree is serialized, then re-parsed and rebuilt
// against a narrow element/attribute allowlist.  The re-parse is what makes
// the sanitizer testable with crafted SVG, and it keeps the worker's reply
// exactly the string Emacs will consume.

import { parentPort } from 'node:worker_threads'

import { mathjax } from 'mathjax-full/js/mathjax.js'
import { liteAdaptor } from 'mathjax-full/js/adaptors/liteAdaptor.js'
import type { LiteElement } from 'mathjax-full/js/adaptors/lite/Element.js'
import type { LiteDocument } from 'mathjax-full/js/adaptors/lite/Document.js'
import { RegisterHTMLHandler } from 'mathjax-full/js/handlers/html.js'
import { TeX } from 'mathjax-full/js/input/tex.js'
import { SVG } from 'mathjax-full/js/output/svg.js'

// These imports register the AMS, \newcommand, and \color packages with the
// TeX input jax.  Naming the packages without importing their configuration
// modules silently leaves those commands undefined, so they are load-bearing.
import 'mathjax-full/js/input/tex/ams/AmsConfiguration.js'
import 'mathjax-full/js/input/tex/newcommand/NewcommandConfiguration.js'
import 'mathjax-full/js/input/tex/color/ColorConfiguration.js'

import {
  boundLatexResponse,
  MAX_LATEX_GEOMETRY,
  MAX_LATEX_ITEMS,
  MAX_LATEX_MACROS,
  MAX_LATEX_SVG_BYTES,
  MAX_LATEX_TEX_CHARS,
  type LatexFailure,
  type LatexItemRequest,
  type LatexItemResult,
  type LatexWorkerRequest,
  type LatexWorkerResponse,
} from './latex-protocol.ts'

// Re-exported so the bundled worker keeps one public surface (and so the host
// adapter can import the same bound from `latex-protocol.ts`).
export { boundLatexResponse } from './latex-protocol.ts'

const SVG_NS = 'http://www.w3.org/2000/svg'
const XLINK_NS = 'http://www.w3.org/1999/xlink'

/** TeX input buffer handed to MathJax.  It bounds the parser's own string
 * concatenation; the authoritative input cap is `MAX_LATEX_TEX_CHARS`, checked
 * before any conversion because MathJax's buffer limit does not cover every
 * way an input can grow. */
const TEX_BUFFER_LIMIT = 2 * MAX_LATEX_TEX_CHARS

/** Input dimensions fixed for every conversion: the SVG coordinates MathJax
 * emits are in 1/1000 em, so `em`/`ex` only select that unit system and
 * `containerWidth` only bounds full-width layouts (`multline`, `flalign`).
 * `containerWidth` is 80ex in pixels, the Phase 0 measurement behind the
 * recorded fixtures; Emacs computes the display size from the returned
 * geometry. */
const CONVERSION_OPTIONS = { em: 16, ex: 8, containerWidth: 80 * 8 } as const

const adaptor = liteAdaptor()
RegisterHTMLHandler(adaptor)

/** Shared output jax.  `fontCache: 'local'` puts each equation's glyph
 * definitions inside its own SVG, so a result never references another
 * equation's `<defs>`; the input jax is what must be fresh per item. */
const outputJax = new SVG({ fontCache: 'local' })

/** A renderer failure that is complete in itself: its reason is the stable
 * string the route and Emacs see. */
class LatexError extends Error {
  constructor(readonly reason: LatexFailure) {
    super(reason)
    this.name = 'LatexError'
  }
}

function fail(reason: LatexFailure): never {
  throw new LatexError(reason)
}

// ---------------------------------------------------------------------------
// TeX to SVG

/** Whether `tex` contains a `\tag` control sequence.  A backslash preceded by
 * an even number of backslashes starts a control sequence, so `\\tag` (a line
 * break followed by the letters "tag") is not one; a following letter makes
 * the control word longer (`\tagged`), which is not `\tag` either.  The
 * scanner already keeps tagged spans source-only; this repeats the rule in
 * the worker because MathJax silently drops an inline tag, and because the
 * worker trusts nothing. */
function hasTagCommand(tex: string): boolean {
  let index = tex.indexOf('tag')
  while (index !== -1) {
    let backslashes = 0
    for (let i = index - 1; i >= 0 && tex[i] === '\\'; i -= 1) backslashes += 1
    const next = tex[index + 3]
    const wordContinues = next !== undefined && /[A-Za-z]/.test(next)
    if (backslashes % 2 === 1 && !wordContinues) return true
    index = tex.indexOf('tag', index + 3)
  }
  return false
}

/** Convert one equation and return its serialized SVG root.  A fresh TeX jax
 * and document per item keeps `\newcommand`/`\def` definitions from leaking
 * between equations.  Throws `LatexError` for malformed TeX and for output
 * that is not a single SVG root. */
function convert(tex: string, display: boolean): string {
  const inputJax = new TeX({
    packages: ['base', 'ams', 'newcommand', 'color'],
    maxBuffer: TEX_BUFFER_LIMIT,
    maxMacros: MAX_LATEX_MACROS,
  })
  const doc = mathjax.document('', { InputJax: inputJax, OutputJax: outputJax })
  let container: LiteElement
  try {
    container = doc.convert(tex, { display, ...CONVERSION_OPTIONS })
  } catch {
    return fail('parse')
  }
  const children = adaptor
    .childNodes(container)
    .filter(node => adaptor.kind(node) !== '#text' && adaptor.kind(node) !== '#comment')
  if (children.length !== 1 || adaptor.kind(children[0]) !== 'svg') return fail('unsupported-layout')
  return adaptor.outerHTML(children[0] as LiteElement)
}

// ---------------------------------------------------------------------------
// Sanitizer

/** Elements a sanitized equation may contain.  `<svg>` is handled separately:
 * the root carries the document geometry and namespaces, while a nested one
 * positions one of MathJax's stretchy glyphs. */
const SVG_ELEMENTS = new Set(['defs', 'g', 'path', 'rect', 'use', 'text'])

/** Attributes kept on a nested `<svg>`.  Unlike the root's, its numeric
 * width and height are part of the layout and stay; x and y position the
 * viewport. */
const NESTED_SVG_ATTRIBUTES: ReadonlySet<string> =
  new Set(['viewBox', 'x', 'y', 'width', 'height'])

/** Attributes kept per element, after the globally ignored ones are dropped.
 * This is the complete vocabulary the accepted MathJax output uses. */
const ALLOWED_ATTRIBUTES: Readonly<Record<string, ReadonlySet<string>>> = {
  svg: new Set(['xmlns', 'xmlns:xlink', 'viewBox']),
  defs: new Set(),
  g: new Set([
    'fill',
    'stroke',
    'stroke-width',
    'transform',
    'fill-rule',
    'clip-rule',
    'fill-opacity',
    'stroke-opacity',
    'stroke-linecap',
    'stroke-linejoin',
    'stroke-miterlimit',
  ]),
  path: new Set([
    'id',
    'd',
    'fill',
    'stroke',
    'stroke-width',
    'transform',
    'fill-rule',
    'clip-rule',
    'fill-opacity',
    'stroke-opacity',
    'stroke-linecap',
    'stroke-linejoin',
    'stroke-miterlimit',
  ]),
  rect: new Set(['x', 'y', 'width', 'height', 'fill', 'stroke', 'stroke-width']),
  use: new Set(['href', 'xlink:href', 'x', 'y', 'transform']),
  text: new Set(['font-family', 'font-size', 'font-style', 'font-weight', 'transform', 'x', 'y', 'fill', 'stroke']),
}

/** Attributes that only carry Markdown/MathJax bookkeeping.  They are removed
 * rather than rejected so accepted output never depends on their exact set. */
function isIgnoredAttribute(name: string): boolean {
  return (
    name.startsWith('data-') ||
    name === 'class' ||
    name === 'style' ||
    name === 'role' ||
    name === 'focusable' ||
    name === 'tabindex' ||
    name === 'aria-hidden'
  )
}

const NUMBER = /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/

function isFiniteNumber(value: string): boolean {
  return NUMBER.test(value) && Number.isFinite(Number(value))
}

const HEX_COLOR = /^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/

const NAMED_COLORS = new Set(
  `aliceblue antiquewhite aqua aquamarine azure beige bisque black blanchedalmond blue
  blueviolet brown burlywood cadetblue chartreuse chocolate coral cornflowerblue cornsilk
  crimson cyan darkblue darkcyan darkgoldenrod darkgray darkgreen darkgrey darkkhaki
  darkmagenta darkolivegreen darkorange darkorchid darkred darksalmon darkseagreen
  darkslateblue darkslategray darkslategrey darkturquoise darkviolet deeppink deepskyblue
  dimgray dimgrey dodgerblue firebrick floralwhite forestgreen fuchsia gainsboro ghostwhite
  gold goldenrod gray green greenyellow grey honeydew hotpink indianred indigo ivory khaki
  lavender lavenderblush lawngreen lemonchiffon lightblue lightcoral lightcyan
  lightgoldenrodyellow lightgray lightgreen lightgrey lightpink lightsalmon lightseagreen
  lightskyblue lightslategray lightslategrey lightsteelblue lightyellow lime limegreen linen
  magenta maroon mediumaquamarine mediumblue mediumorchid mediumpurple mediumseagreen
  mediumslateblue mediumspringgreen mediumturquoise mediumvioletred midnightblue mintcream
  mistyrose moccasin navajowhite navy oldlace olive olivedrab orange orangered orchid
  palegoldenrod palegreen paleturquoise palevioletred papayawhip peachpuff peru pink plum
  powderblue purple rebeccapurple red rosybrown royalblue saddlebrown salmon sandybrown
  seagreen seashell sienna silver skyblue slateblue slategray slategrey snow springgreen
  steelblue tan teal thistle tomato turquoise violet wheat white whitesmoke yellow
  yellowgreen`.split(/\s+/),
)

/** Paint values the sanitizer accepts.  MathJax's `\color` package passes an
 * unknown name through to `fill`/`stroke` verbatim, so `url(...)` and every
 * other function form must be rejected here rather than trusted downstream. */
function isPaint(value: string): boolean {
  if (value === 'currentColor' || value === 'currentcolor') return true
  if (value === 'none' || value === 'transparent') return true
  if (HEX_COLOR.test(value)) return true
  return NAMED_COLORS.has(value.toLowerCase())
}

/** SVG transform lists MathJax emits: `matrix`, `translate`, and `scale`. */
const TRANSFORM = /^(?:(?:matrix|translate|scale)\(\s*[-+0-9.eE]+(?:[,\s]+[-+0-9.eE]+)*\s*\)\s*)+$/

const PATH_DATA = /^[MmLlHhVvCcSsQqTtAaZz][MmLlHhVvCcSsQqTtAaZz0-9eE+.,\s-]*$/

const DOM_ID = /^[A-Za-z_][A-Za-z0-9_.:-]*$/

/** `<text>` runs use the viewer's system font, so only generic families are
 * allowed; glyph absence in that font is not a render failure. */
const GENERIC_FAMILIES = new Set(['serif', 'sans-serif', 'monospace', 'cursive', 'fantasy', 'system-ui'])

const FONT_SIZE = /^(?:\d+(?:\.\d+)?|\.\d+)(?:px|pt|em|ex|%)?$/

/** Deepest element nesting and node count accepted.  Both are far above real
 * output and keep a crafted response from recursing or parsing without bound. */
const MAX_SVG_DEPTH = 64
const MAX_SVG_NODES = 100_000

/** Failure carrying a sanitizer reason; kept separate from render errors so a
 * conversion error is never mistaken for a rejection. */
class SvgError extends Error {
  constructor(readonly reason: LatexFailure) {
    super(reason)
    this.name = 'SvgError'
  }
}

function reject(reason: LatexFailure): never {
  throw new SvgError(reason)
}

interface WalkState {
  readonly ids: Set<string>
  nodes: number
  usesXlink: boolean
}

/** Whether MathJax marked any node as a TeX error.  v3 usually reports parse
 * failures in the tree (as `data-mjx-error`) instead of throwing. */
function hasErrorMarker(root: LiteElement): boolean {
  const stack: LiteElement[] = [root]
  while (stack.length > 0) {
    const node = stack.pop() as LiteElement
    if (node.attributes['data-mjx-error'] != null) return true
    if (node.attributes['data-mml-node'] === 'merror') return true
    for (const child of adaptor.childNodes(node)) {
      if (adaptor.kind(child) !== '#text' && adaptor.kind(child) !== '#comment') stack.push(child as LiteElement)
    }
  }
  return false
}

/** Validate the root viewBox and return it as numbers.  MathJax's tag layout
 * has no root viewBox (its width is `100%`), which is an unsupported layout. */
function readViewBox(root: LiteElement): [number, number, number, number] {
  const raw = adaptor.getAttribute(root, 'viewBox')
  if (typeof raw !== 'string') reject('unsupported-layout')
  const viewBox = viewBoxNumbers(raw)
  if (viewBox === null) reject('unsupported-layout')
  if (!validViewBox(viewBox)) reject('invalid')
  return viewBox
}

/** Read a viewBox value as four numbers, or nil when it is malformed. */
function viewBoxNumbers(raw: string): [number, number, number, number] | null {
  const parts = raw.trim().split(/[\s,]+/)
  if (parts.length !== 4 || parts.some(part => !isFiniteNumber(part))) return null
  return parts.map(Number) as [number, number, number, number]
}

/** Whether a viewBox has positive extents within the accepted range. */
function validViewBox(viewBox: [number, number, number, number]): boolean {
  const [minX, minY, width, height] = viewBox
  if (width <= 0 || height <= 0) return false
  return [minX, minY, width, height]
    .every(value => Math.abs(value) <= MAX_LATEX_GEOMETRY)
}

/** Collect the ids internal `<use>` references may target. */
function collectIds(node: LiteElement, depth: number, state: WalkState): void {
  state.nodes += 1
  if (state.nodes > MAX_SVG_NODES || depth > MAX_SVG_DEPTH) reject('invalid')
  const id = adaptor.getAttribute(node, 'id')
  if (typeof id === 'string') {
    if (!DOM_ID.test(id)) reject('invalid')
    state.ids.add(id)
  }
  for (const child of adaptor.childNodes(node)) {
    if (adaptor.kind(child) !== '#text' && adaptor.kind(child) !== '#comment') {
      collectIds(child as LiteElement, depth + 1, state)
    }
  }
}

/** Validate one kept attribute's value. */
function validateAttribute(name: string, value: string, state: WalkState): void {
  switch (name) {
    case 'viewBox': {
      const viewBox = viewBoxNumbers(value)
      if (viewBox === null || !validViewBox(viewBox)) reject('invalid')
      return
    }
    case 'xmlns':
      if (value !== SVG_NS) reject('invalid')
      return
    case 'xmlns:xlink':
      if (value !== XLINK_NS) reject('invalid')
      return
    case 'transform':
      if (!TRANSFORM.test(value)) reject('invalid')
      return
    case 'fill':
    case 'stroke':
      if (!isPaint(value)) reject('invalid')
      return
    case 'd':
      // MathJax emits `d=""` for the space glyph; an empty path draws nothing.
      if (value !== '' && !PATH_DATA.test(value)) reject('invalid')
      return
    case 'id':
      if (!DOM_ID.test(value)) reject('invalid')
      return
    case 'href':
    case 'xlink:href': {
      const target = /^#([A-Za-z_][A-Za-z0-9_.:-]*)$/.exec(value)
      if (target === null || !state.ids.has(target[1])) reject('invalid')
      if (name === 'xlink:href') state.usesXlink = true
      return
    }
    case 'x':
    case 'y':
      if (!isFiniteNumber(value) || Math.abs(Number(value)) > MAX_LATEX_GEOMETRY) reject('invalid')
      return
    case 'width':
    case 'height':
      if (!isFiniteNumber(value) || Number(value) < 0) reject('invalid')
      if (Number(value) > MAX_LATEX_GEOMETRY) reject('invalid')
      return
    case 'font-family':
      if (!GENERIC_FAMILIES.has(value)) reject('invalid')
      return
    case 'font-size':
      if (!FONT_SIZE.test(value)) reject('invalid')
      return
    case 'font-style':
      if (value !== 'normal' && value !== 'italic' && value !== 'oblique') reject('invalid')
      return
    case 'font-weight':
      if (!/^(?:normal|bold|bolder|lighter|[1-9]00)$/.test(value)) reject('invalid')
      return
    case 'stroke-width':
      if (!isFiniteNumber(value) || Number(value) < 0) reject('invalid')
      return
    case 'fill-opacity':
    case 'stroke-opacity': {
      if (!isFiniteNumber(value)) reject('invalid')
      const opacity = Number(value)
      if (opacity < 0 || opacity > 1) reject('invalid')
      return
    }
    case 'fill-rule':
    case 'clip-rule':
      if (value !== 'nonzero' && value !== 'evenodd') reject('invalid')
      return
    case 'stroke-linecap':
      if (value !== 'butt' && value !== 'round' && value !== 'square') reject('invalid')
      return
    case 'stroke-linejoin':
      if (value !== 'miter' && value !== 'round' && value !== 'bevel') reject('invalid')
      return
    case 'stroke-miterlimit':
      if (!isFiniteNumber(value) || Number(value) < 0) reject('invalid')
      return
    default:
      reject('invalid')
  }
}

/** Rebuild `node` and its descendants against the allowlist, in place. */
function cleanElement(node: LiteElement, root: boolean, depth: number, state: WalkState): void {
  state.nodes += 1
  if (state.nodes > MAX_SVG_NODES || depth > MAX_SVG_DEPTH) reject('invalid')
  const kind = adaptor.kind(node)
  if (kind !== 'svg' && !SVG_ELEMENTS.has(kind)) reject('invalid')
  const allowed = kind === 'svg' && !root
    ? NESTED_SVG_ATTRIBUTES
    : ALLOWED_ATTRIBUTES[kind]
  for (const { name, value } of adaptor.allAttributes(node)) {
    if (isIgnoredAttribute(name)) {
      adaptor.removeAttribute(node, name)
      continue
    }
    if (root && kind === 'svg' && (name === 'width' || name === 'height')) {
      // Emacs owns the final pixel size; a percentage here marked tag output.
      if (String(value) === '100%') reject('unsupported-layout')
      adaptor.removeAttribute(node, name)
      continue
    }
    if (!allowed.has(name)) reject('invalid')
    validateAttribute(name, String(value), state)
  }
  if (kind === 'svg' && !root &&
      (adaptor.getAttribute(node, 'viewBox') == null ||
       adaptor.getAttribute(node, 'width') == null ||
       adaptor.getAttribute(node, 'height') == null)) {
    reject('unsupported-layout')
  }
  for (const child of adaptor.childNodes(node)) {
    const childKind = adaptor.kind(child)
    if (childKind === '#comment') {
      adaptor.remove(child)
      continue
    }
    if (childKind === '#text') {
      if (kind === 'text') continue
      if (adaptor.value(child).trim() === '') {
        adaptor.remove(child)
        continue
      }
      reject('invalid')
    }
    if (kind === 'text') reject('invalid')
    cleanElement(child as LiteElement, false, depth + 1, state)
  }
}

/** Raw SVG text checks applied before parsing.  The parser is deliberately
 * tolerant, so declarations that could carry markup or entities are refused
 * outright instead of being normalized into something harmless-looking. */
function checkSvgText(raw: unknown): void {
  if (typeof raw !== 'string' || raw.length === 0) reject('invalid')
  if (Buffer.byteLength(raw, 'utf8') > MAX_LATEX_SVG_BYTES) reject('too-large')
  if (/<!DOCTYPE|<!ENTITY|<\?/i.test(raw)) reject('invalid')
}

function parseSvg(raw: string): LiteDocument {
  try {
    return adaptor.parse(raw, 'xml')
  } catch {
    return reject('invalid')
  }
}

function sanitize(raw: string): { svg: string, viewBox: [number, number, number, number] } {
  checkSvgText(raw)
  const body = adaptor.body(parseSvg(raw))
  const roots = adaptor
    .childNodes(body)
    .filter(node => adaptor.kind(node) !== '#text' && adaptor.kind(node) !== '#comment')
  if (roots.length !== 1 || adaptor.kind(roots[0]) !== 'svg') reject('unsupported-layout')
  const root = roots[0] as LiteElement
  const viewBox = readViewBox(root)
  if (hasErrorMarker(root)) reject('parse')
  const state: WalkState = { ids: new Set<string>(), nodes: 0, usesXlink: false }
  collectIds(root, 0, state)
  cleanElement(root, true, 0, state)
  if (adaptor.getAttribute(root, 'xmlns') == null) adaptor.setAttribute(root, 'xmlns', SVG_NS)
  if (state.usesXlink && adaptor.getAttribute(root, 'xmlns:xlink') == null) {
    adaptor.setAttribute(root, 'xmlns:xlink', XLINK_NS)
  }
  const svg = adaptor.outerHTML(root)
  if (Buffer.byteLength(svg, 'utf8') > MAX_LATEX_SVG_BYTES) reject('too-large')
  return { svg, viewBox }
}

export type SanitizedSvg =
  | { ok: true, svg: string, viewBox: [number, number, number, number] }
  | { ok: false, error: LatexFailure }

/** Sanitize a serialized SVG root.  Exported so the sanitizer can be tested
 * with crafted SVG, not only with what MathJax happens to emit; the worker
 * itself calls it on every conversion result. */
export function sanitizeLatexSvg(raw: string): SanitizedSvg {
  try {
    return { ok: true, ...sanitize(raw) }
  } catch (error) {
    if (error instanceof SvgError) return { ok: false, error: error.reason }
    return { ok: false, error: 'invalid' }
  }
}

// ---------------------------------------------------------------------------
// Item and batch rendering

/** Render one equation.  Rendering never needs to be repeated for the same
 * `(tex, display)` pair: the result is deterministic and self-contained. */
export function renderLatexItem(item: LatexItemRequest): LatexItemResult {
  const { id } = item
  if (typeof item.tex !== 'string' || typeof item.display !== 'boolean') {
    return { id, ok: false, error: 'invalid' }
  }
  if (item.tex.length > MAX_LATEX_TEX_CHARS) return { id, ok: false, error: 'too-large' }
  if (item.tex.trim() === '') return { id, ok: false, error: 'invalid' }
  if (hasTagCommand(item.tex)) return { id, ok: false, error: 'unsupported-layout' }
  let raw: string
  try {
    raw = convert(item.tex, item.display)
  } catch (error) {
    return { id, ok: false, error: error instanceof LatexError ? error.reason : 'parse' }
  }
  const sanitized = sanitizeLatexSvg(raw)
  if (!sanitized.ok) return { id, ok: false, error: sanitized.error }
  return { id, ok: true, svg: sanitized.svg, viewBox: sanitized.viewBox }
}

/** Render a batch in request order and bound its serialized size. */
export function renderLatexBatch(items: readonly LatexItemRequest[]): LatexItemResult[] {
  return boundLatexResponse(items.map(renderLatexItem))
}

// ---------------------------------------------------------------------------
// Worker entry

function isRenderRequest(message: unknown): message is LatexWorkerRequest {
  if (typeof message !== 'object' || message === null) return false
  const candidate = message as { type?: unknown, items?: unknown }
  if (candidate.type !== 'render' || !Array.isArray(candidate.items)) return false
  return candidate.items.every((item: unknown) => {
    if (typeof item !== 'object' || item === null) return false
    const { id, tex, display } = item as { id?: unknown, tex?: unknown, display?: unknown }
    return typeof id === 'number' && Number.isSafeInteger(id) && typeof tex === 'string' && typeof display === 'boolean'
  })
}

/** Serve render messages on a worker port.  The host adapter creates the
 * worker, enforces the wall-clock deadline, and terminates it after a fault;
 * this side only converts. */
function serveWorker(port: NonNullable<typeof parentPort>): void {
  port.on('message', (message: unknown) => {
    const reply = (response: LatexWorkerResponse): void => port.postMessage(response)
    if (!isRenderRequest(message)) return reply({ type: 'fault', error: 'invalid' })
    if (message.items.length > MAX_LATEX_ITEMS) return reply({ type: 'fault', error: 'too-large' })
    reply({ type: 'results', items: renderLatexBatch(message.items) })
  })
}

if (parentPort !== null) serveWorker(parentPort)
