// dsh-emacs-bridge — Vitest specs for the bundled LaTeX renderer worker.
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
// These tests load the real `lib/latex-render.cjs` built by
// `scripts/build-latex-render.mjs` (the package's `pretest` hook runs it).
// Importing `src/latex-render.ts` would test a different artifact: the worker
// ships as a self-contained CommonJS bundle with MathJax inlined.

import { execFileSync } from 'node:child_process'
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Worker } from 'node:worker_threads'
import { describe, expect, it } from 'vitest'

import {
  MAX_LATEX_ITEMS,
  MAX_LATEX_RESPONSE_BYTES,
  MAX_LATEX_SVG_BYTES,
  MAX_LATEX_TEX_CHARS,
  type LatexFailure,
  type LatexItemRequest,
  type LatexItemResult,
} from '../src/latex-protocol.ts'

interface Renderer {
  renderLatexItem: (item: LatexItemRequest) => LatexItemResult
  renderLatexBatch: (items: readonly LatexItemRequest[]) => LatexItemResult[]
  boundLatexResponse: (results: readonly LatexItemResult[]) => LatexItemResult[]
  sanitizeLatexSvg: (raw: string) => { ok: true, svg: string, viewBox: [number, number, number, number] } | { ok: false, error: LatexFailure }
}

const requireArtifact = createRequire(import.meta.url)
const renderer = requireArtifact('../lib/latex-render.cjs') as Renderer
const artifactPath = requireArtifact.resolve('../lib/latex-render.cjs')

const fixture = JSON.parse(readFileSync(new URL('./fixtures/latex-phase0.json', import.meta.url), 'utf8')) as Phase0Fixture

interface Phase0Case {
  name: string
  tex: string
  display: boolean
  expect: {
    rootViewBox?: string
    merror: boolean
    text?: number
    reject?: LatexFailure
    note?: string
  }
}

interface Phase0Fixture {
  cases: Phase0Case[]
  macroIsolation: { first: { tex: string }, second: { tex: string } }[]
  environmentViewBox: Record<string, string | null>
}

/** Fixtures whose raw MathJax result is deliberately not the renderer's: the
 * scanner skips empty bodies, and any `\tag` source is rejected before
 * conversion because MathJax silently drops an inline tag. */
const FIXTURE_EXPECTATIONS: Record<string, LatexFailure> = {
  'tag-inline-edge': 'unsupported-layout',
  empty: 'invalid',
}

/** Split a `viewBox` attribute into the numeric tuple the renderer returns. */
function viewBoxOf(attribute: string): number[] {
  return attribute.trim().split(/\s+/).map(Number)
}

function expectSuccess(result: LatexItemResult): asserts result is Extract<LatexItemResult, { ok: true }> {
  if (!result.ok) throw new Error(`expected a rendered equation, got ${result.error}`)
}

/** Bytes the route writes for a finished batch, envelope included. */
function serializedBytes(results: readonly LatexItemResult[]): number {
  return Buffer.byteLength(JSON.stringify({ items: results }), 'utf8')
}

describe('LaTeX renderer artifact', () => {
  it('exports the render, response-bound, and sanitizer entry points', () => {
    expect(Object.keys(renderer).sort()).toEqual(['boundLatexResponse', 'renderLatexBatch', 'renderLatexItem', 'sanitizeLatexSvg'])
  })

  describe('Phase 0 corpus', () => {
    for (const testCase of fixture.cases) {
      it(testCase.name, () => {
        const result = renderer.renderLatexItem({ id: 1, tex: testCase.tex, display: testCase.display })
        const expectedFailure = FIXTURE_EXPECTATIONS[testCase.name] ?? testCase.expect.reject
        if (expectedFailure !== undefined) {
          expect(result.ok).toBe(false)
          if (!result.ok) expect(result.error).toBe(expectedFailure)
          return
        }
        expectSuccess(result)
        expect(result.viewBox).toEqual(viewBoxOf(testCase.expect.rootViewBox as string))
        expect(result.svg).toMatch(/^<svg /)
        expect(result.svg.endsWith('</svg>')).toBe(true)
        expect(result.svg).not.toMatch(/^<svg[^>]*\b(width|height|style|role|focusable)="/)
        expect(result.svg).not.toMatch(/ class="| style="| data-/)
        const ids = new Set([...result.svg.matchAll(/ id="([^"]+)"/g)].map(match => match[1]))
        for (const match of result.svg.matchAll(/xlink:href="#([^"]+)"/g)) expect(ids.has(match[1])).toBe(true)
        expect(result.svg.match(/<text\b/g)?.length ?? 0).toBe(testCase.expect.text ?? 0)
      })
    }
  })

  it('renders every documented display environment and starred form', () => {
    const sources: Record<string, string> = {
      equation: '\\begin{equation}x=1\\end{equation}',
      'equation*': '\\begin{equation*}x=1\\end{equation*}',
      align: '\\begin{align}x&=1\\\\y&=2\\end{align}',
      'align*': '\\begin{align*}x&=1\\\\y&=2\\end{align*}',
      gather: '\\begin{gather}x=1\\\\y=2\\end{gather}',
      'gather*': '\\begin{gather*}x=1\\\\y=2\\end{gather*}',
      multline: '\\begin{multline}x=1\\\\y=2\\end{multline}',
      'multline*': '\\begin{multline*}x=1\\\\y=2\\end{multline*}',
      flalign: '\\begin{flalign}x&=1&y&=2\\end{flalign}',
      'flalign*': '\\begin{flalign*}x&=1\\end{flalign*}',
      alignat: '\\begin{alignat}{2}x&=1&y&=2\\end{alignat}',
      'alignat*': '\\begin{alignat*}{2}x&=1&y&=2\\end{alignat*}',
      eqnarray: '\\begin{eqnarray}x&=&1\\\\y&=&2\\end{eqnarray}',
      'eqnarray*': '\\begin{eqnarray*}x&=&1\\\\y&=&2\\end{eqnarray*}',
    }
    for (const [name, tex] of Object.entries(sources)) {
      const result = renderer.renderLatexItem({ id: 1, tex, display: true })
      expectSuccess(result)
      const expected = fixture.environmentViewBox[name as keyof typeof fixture.environmentViewBox]
      if (expected !== undefined && expected !== null) expect(result.viewBox).toEqual(viewBoxOf(expected))
    }
  })

  it('keeps each item on a fresh TeX jax, so macros never leak', () => {
    for (const pair of fixture.macroIsolation) {
      const [first, second] = renderer.renderLatexBatch([
        { id: 1, tex: pair.first.tex, display: false },
        { id: 2, tex: pair.second.tex, display: false },
      ])
      expectSuccess(first)
      expect(second.ok).toBe(false)
      if (!second.ok) expect(second.error).toBe('parse')
    }
  })

  it('rejects a tag control sequence before conversion', () => {
    for (const tex of ['\\tag{1} x=y', 'x\\tag{1}', '\\tag*{1}x', '\\text{\\tag}']) {
      for (const display of [false, true]) {
        const result = renderer.renderLatexItem({ id: 1, tex, display })
        expect(result.ok).toBe(false)
        if (!result.ok) expect(result.error).toBe('unsupported-layout')
      }
    }
    // `\\` is a line break followed by the letters "tag", not the macro.
    expectSuccess(renderer.renderLatexItem({ id: 1, tex: 'x \\\\tag y', display: false }))
    // A longer control word is not `\tag`; MathJax reports it as unknown.
    expect(renderer.renderLatexItem({ id: 1, tex: '\\tagged{x}', display: false }))
      .toEqual({ id: 1, ok: false, error: 'parse' })
  })

  it('renders stretchy constructs whose glyphs use nested SVG', () => {
    for (const tex of ['\\overline{AB}', '\\underline{x}', '\\overrightarrow{AB}', '\\overbrace{x+y}^{n}', '\\big|x\\big|']) {
      const result = renderer.renderLatexItem({ id: 1, tex, display: false })
      expectSuccess(result)
      expect(result.svg.match(/<svg\b/g)?.length ?? 0).toBeGreaterThan(1)
    }
    const big = renderer.renderLatexItem({
      id: 1,
      tex: '\\big|\\langle n|\\psi(t)\\rangle\\big|^2\n\\propto\n'
        + '\\exp\\!\\left[-\\frac{(na-v_g(k_0)t)^2}{2\\sigma^2(t)}\\right],\n'
        + '\\qquad\n'
        + '\\sigma^2(t)=\\gamma+\\frac{\\hbar^2t^2}{4m^2\\gamma},',
      display: true,
    })
    expectSuccess(big)
  })

  it('keeps unsupported output layouts source-only', () => {
    expect(renderer.renderLatexItem({ id: 1, tex: '\\begin{displaymath}x=1\\end{displaymath}', display: true }))
      .toEqual({ id: 1, ok: false, error: 'parse' })
  })

  it('bounds macro expansion and refuses package loading', () => {
    expect(renderer.renderLatexItem({ id: 1, tex: '\\def\\x{\\x\\x}\\x', display: false }))
      .toEqual({ id: 1, ok: false, error: 'parse' })
    for (const tex of ['\\require{html}', '\\require{ams}', '\\includegraphics{x}']) {
      const result = renderer.renderLatexItem({ id: 1, tex, display: false })
      expect(result.ok).toBe(false)
      if (!result.ok) expect(result.error).toBe('parse')
    }
    // The failed conversion leaves no state behind for the next equation.
    expectSuccess(renderer.renderLatexItem({ id: 2, tex: 'x', display: false }))
  })

  it('rejects colour values that are not plain paint', () => {
    for (const tex of ['\\color{url(http://evil)}{x}', '\\color{notacolor}{x}', '\\color{rgb(1,2,3)}{x}']) {
      const result = renderer.renderLatexItem({ id: 1, tex, display: false })
      expect(result.ok).toBe(false)
      if (!result.ok) expect(result.error).toBe('invalid')
    }
    for (const tex of ['\\color{red}{x}', '\\color{#ff0000}{x}', '\\color{transparent}{x}']) {
      expectSuccess(renderer.renderLatexItem({ id: 1, tex, display: false }))
    }
  })

  it('keeps non-ASCII text with generic weight and style', () => {
    for (const tex of ['\\text{中文}', '\\textbf{中文}', '\\textit{中文}', '\\textsf{中文}', '\\text{😀}']) {
      expectSuccess(renderer.renderLatexItem({ id: 1, tex, display: false }))
    }
  })

  it('bounds input length and empties before conversion', () => {
    expect(renderer.renderLatexItem({ id: 1, tex: 'x'.repeat(MAX_LATEX_TEX_CHARS + 1), display: false }))
      .toEqual({ id: 1, ok: false, error: 'too-large' })
    expect(renderer.renderLatexItem({ id: 1, tex: '', display: false })).toEqual({ id: 1, ok: false, error: 'invalid' })
    expect(renderer.renderLatexItem({ id: 1, tex: '  \n ', display: false })).toEqual({ id: 1, ok: false, error: 'invalid' })
  })

  it('bounds one sanitized SVG by bytes', () => {
    expect(renderer.sanitizeLatexSvg('x'.repeat(MAX_LATEX_SVG_BYTES + 1)))
      .toEqual({ ok: false, error: 'too-large' })
  })

  it('bounds the serialized reply, counting JSON escaping', () => {
    // Two MiB of quotes and backslashes become over four MiB once JSON
    // escapes them, though their raw byte count alone would fit the cap.
    const svg = '"\\'.repeat(MAX_LATEX_RESPONSE_BYTES / 4 + 1024)
    const bounded = renderer.boundLatexResponse([{ id: 1, ok: true, svg, viewBox: [0, 0, 10, 10] }])
    expect(bounded).toEqual([{ id: 1, ok: false, error: 'too-large' }])
    expect(serializedBytes(bounded)).toBeLessThanOrEqual(MAX_LATEX_RESPONSE_BYTES)
  })

  it('keeps the longest prefix of sound items under the serialized cap', () => {
    const chunk = 'x'.repeat(MAX_LATEX_RESPONSE_BYTES / 2 - 4096)
    const results: LatexItemResult[] = [
      { id: 1, ok: true, svg: chunk, viewBox: [0, 0, 10, 10] },
      { id: 2, ok: false, error: 'parse' },
      { id: 3, ok: true, svg: chunk, viewBox: [0, 0, 10, 10] },
      { id: 4, ok: true, svg: chunk, viewBox: [0, 0, 10, 10] },
    ]
    const bounded = renderer.boundLatexResponse(results)
    expect(bounded.map(result => result.ok)).toEqual([true, false, true, false])
    expect(bounded[1]).toEqual({ id: 2, ok: false, error: 'parse' })
    expect(bounded[3]).toEqual({ id: 4, ok: false, error: 'too-large' })
    expect(serializedBytes(bounded)).toBeLessThanOrEqual(MAX_LATEX_RESPONSE_BYTES)
  })

  it('preserves request order and ids across successes and failures', () => {
    const results = renderer.renderLatexBatch([
      { id: 7, tex: 'E=mc^2', display: false },
      { id: 8, tex: '\\unknownmacro{x}', display: false },
      { id: 9, tex: '\\frac{1}{2}', display: true },
    ])
    expect(results.map(result => result.id)).toEqual([7, 8, 9])
    expect(results.map(result => result.ok)).toEqual([true, false, true])
  })

  describe('worker protocol', () => {
    function ask(message: unknown): Promise<unknown> {
      return new Promise((resolve, reject) => {
        const worker = new Worker(artifactPath)
        worker.once('error', reject)
        worker.once('message', reply => {
          void worker.terminate()
          resolve(reply)
        })
        worker.postMessage(message)
      })
    }

    it('answers a render batch with per-item results', async () => {
      const reply = await ask({
        type: 'render',
        items: [
          { id: 3, tex: 'E=mc^2', display: false },
          { id: 4, tex: '\\unknownmacro{x}', display: false },
        ],
      }) as { type: string, items: LatexItemResult[] }
      expect(reply.type).toBe('results')
      expect(reply.items.map(result => [result.id, result.ok])).toEqual([[3, true], [4, false]])
    })

    it('faults on an oversized batch', async () => {
      const items = Array.from({ length: MAX_LATEX_ITEMS + 1 }, (_, index) => ({ id: index, tex: 'x', display: false }))
      expect(await ask({ type: 'render', items })).toEqual({ type: 'fault', error: 'too-large' })
    })

    it('faults on a malformed message or item', async () => {
      expect(await ask({ type: 'nope' })).toEqual({ type: 'fault', error: 'invalid' })
      expect(await ask({ type: 'render', items: [{ id: 'one', tex: 'x', display: false }] }))
        .toEqual({ type: 'fault', error: 'invalid' })
    })
  })

  it('runs from a directory with no node_modules and no NODE_PATH', () => {
    const directory = mkdtempSync(join(tmpdir(), 'latex-render-'))
    try {
      copyFileSync(artifactPath, join(directory, 'latex-render.cjs'))
      writeFileSync(
        join(directory, 'run.cjs'),
        [
          "let selfContained = false",
          "try { require.resolve('mathjax-full') } catch { selfContained = true }",
          "const renderer = require('./latex-render.cjs')",
          "const result = renderer.renderLatexItem({ id: 1, tex: 'E=mc^2', display: false })",
          'process.stdout.write(JSON.stringify({ selfContained, result }))',
        ].join('\n'),
      )
      const environment = { ...process.env }
      delete environment.NODE_PATH
      delete environment.NODE_OPTIONS
      const stdout = execFileSync(process.execPath, ['run.cjs'], { cwd: directory, env: environment, encoding: 'utf8', timeout: 30_000 })
      const { selfContained, result } = JSON.parse(stdout) as { selfContained: boolean, result: LatexItemResult }
      expect(selfContained).toBe(true)
      expectSuccess(result)
      expect(result.viewBox).toEqual([0, -833.9, 3845.1, 915.9])
    } finally {
      rmSync(directory, { recursive: true, force: true })
    }
  })
})
