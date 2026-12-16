// dsh-emacs-bridge — Vitest specs for the LaTeX SVG sanitizer.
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
// The sanitizer is exercised with crafted SVG as well as with real MathJax
// output: the allowlist, not the TeX front end, is what a hostile equation
// would have to get past.  These tests load the bundled worker, which is the
// exact code the route runs.

import { createRequire } from 'node:module'
import { describe, expect, it } from 'vitest'

import { MAX_LATEX_GEOMETRY } from '../src/latex-protocol.ts'

interface SanitizedSvg {
  ok: true
  svg: string
  viewBox: [number, number, number, number]
}

type SanitizeResult = SanitizedSvg | { ok: false, error: string }

const requireArtifact = createRequire(import.meta.url)
const { sanitizeLatexSvg } = requireArtifact('../lib/latex-render.cjs') as {
  sanitizeLatexSvg: (raw: string) => SanitizeResult
}

const NAMESPACE = 'xmlns="http://www.w3.org/2000/svg"'
const XLINK = 'xmlns:xlink="http://www.w3.org/1999/xlink"'
const VIEWBOX = 'viewBox="0 0 20 10"'

/** Wrap `inner` in a root SVG carrying the attributes MathJax itself emits. */
function svg(inner: string, attributes = `${NAMESPACE} ${XLINK} ${VIEWBOX}`): string {
  return `<svg ${attributes}>${inner}</svg>`
}

function expectAccepted(raw: string): SanitizedSvg {
  const result = sanitizeLatexSvg(raw)
  if (!result.ok) throw new Error(`expected acceptance, got ${result.error}`)
  return result
}

function expectRejected(raw: string, error: string): void {
  expect(sanitizeLatexSvg(raw)).toEqual({ ok: false, error })
}

describe('LaTeX SVG sanitizer', () => {
  it('keeps a size-independent root with numeric geometry', () => {
    const result = expectAccepted(svg('<defs><path id="MJX-1" d="M0 0"/></defs><use xlink:href="#MJX-1"/>'))
    expect(result.viewBox).toEqual([0, 0, 20, 10])
    expect(result.svg).toMatch(/^<svg /)
    expect(result.svg).toContain(VIEWBOX)
    expect(result.svg).toContain(NAMESPACE)
    expect(result.svg).toContain(XLINK)
    expect(result.svg).not.toMatch(/\b(width|height|style|role|focusable)="/)
  })

  it('resolves internal references and rejects dangling or external ones', () => {
    expectAccepted(svg('<defs><path id="MJX-1" d="M0 0"/></defs><use href="#MJX-1" x="1" y="2"/>'))
    expectRejected(svg('<use href="#missing"/>'), 'invalid')
    expectRejected(svg('<use xlink:href="https://example.invalid/glyph"/>'), 'invalid')
    expectRejected(svg('<use xlink:href="#a"/><path id="b" d="M0 0"/>'), 'invalid')
  })

  it('rejects markup that can load resources or run code', () => {
    for (const inner of [
      '<script>alert(1)</script>',
      '<foreignObject><div/></foreignObject>',
      '<image href="http://example.invalid/x.png"/>',
      '<a xlink:href="javascript:alert(1)"><text>x</text></a>',
      '<animate attributeName="href" values="x"/>',
      '<rect width="1" height="1" onload="alert(1)"/>',
    ]) {
      expectRejected(svg(inner), 'invalid')
    }
    expectRejected(svg('<g fill="url(#paint)"><path d="M0 0"/></g>'), 'invalid')
    expectRejected(svg('<g stroke="javascript:alert(1)"><path d="M0 0"/></g>'), 'invalid')
    expectRejected(svg('<g fill="rgb(1,2,3)"><path d="M0 0"/></g>'), 'invalid')
    expectRejected(`<svg ${NAMESPACE} ${VIEWBOX} onload="alert(1)"><g/></svg>`, 'invalid')
  })

  it('refuses declarations and processing instructions before parsing', () => {
    expectRejected(`<!DOCTYPE svg>${svg('<g/>')}`, 'invalid')
    // `&` is deliberately written literally: the check runs on the raw text.
    expectRejected(`<!ENTITY x "y">${svg('<g/>')}`, 'invalid')
    expectRejected(`<?xml-stylesheet href="http://example.invalid/x"?>${svg('<g/>')}`, 'invalid')
  })

  it('drops bookkeeping attributes and keeps the presentational ones', () => {
    const result = expectAccepted(
      svg('<g class="MathJax" style="fill: red" data-mml-node="mi" fill="#ff0000"><path id="a" d="M0 0" data-c="1"/></g>'),
    )
    expect(result.svg).toContain('fill="#ff0000"')
    expect(result.svg).not.toMatch(/ class=| style=| data-/)
  })

  it('accepts the paint vocabulary and nothing else', () => {
    for (const paint of ['currentColor', 'currentcolor', '#abc', '#aabbcc', '#11223344', 'red', 'rebeccapurple', 'none', 'transparent']) {
      expectAccepted(svg(`<g fill="${paint}"><path d="M0 0"/></g>`))
    }
    for (const paint of ['url(#x)', 'inherit', 'notacolor', 'expression(alert(1))']) {
      expectRejected(svg(`<g fill="${paint}"><path d="M0 0"/></g>`), 'invalid')
    }
  })

  it('allows the narrow <text> vocabulary', () => {
    const result = expectAccepted(
      svg('<text transform="translate(0,0) scale(1,-1)" font-size="884px" font-family="serif" fill="currentColor">中文</text>'),
    )
    expect(result.svg).toContain('中文')
    expectAccepted(svg('<text font-family="serif" font-weight="bold" font-style="italic">x</text>'))
    expectAccepted(svg('<text font-family="sans-serif" font-weight="700" font-style="oblique">x</text>'))
    expectRejected(svg('<text font-family="Comic Sans">x</text>'), 'invalid')
    expectRejected(svg('<text font-size="884em2">x</text>'), 'invalid')
    expectRejected(svg('<text font-weight="heavy">x</text>'), 'invalid')
    expectRejected(svg('<text><g/></text>'), 'invalid')
  })

  it('allows fraction rules and other numeric rectangles', () => {
    expectAccepted(svg('<rect width="100" height="4" x="0" y="0" fill="none" stroke-width="2"/>'))
    expectRejected(svg('<rect width="100" height="4" stroke="url(#p)"/>'), 'invalid')
  })

  it('requires a numeric root geometry', () => {
    expectRejected(`<svg ${NAMESPACE}><g/></svg>`, 'unsupported-layout')
    expectRejected(`<svg ${NAMESPACE} viewBox="0 0 ten 20"><g/></svg>`, 'unsupported-layout')
    expectRejected(`<svg ${NAMESPACE} viewBox="0 0 20"><g/></svg>`, 'unsupported-layout')
    expectRejected(`<svg ${NAMESPACE} viewBox="0 0 0 10"><g/></svg>`, 'invalid')
    expectRejected(`<svg ${NAMESPACE} viewBox="0 0 20 -1"><g/></svg>`, 'invalid')
    expectRejected(`<svg ${NAMESPACE} viewBox="0 0 ${MAX_LATEX_GEOMETRY + 1} 10"><g/></svg>`, 'invalid')
    // Tag output is full-width: no root viewBox, root width 100%.
    expectRejected(`<svg ${NAMESPACE} viewBox="0 0 20 10" width="100%"><g/></svg>`, 'unsupported-layout')
  })

  it('accepts nested SVG viewports with validated geometry', () => {
    const result = expectAccepted(svg(
      '<g><svg width="278" height="1200" x="27.5" y="-350"'
      + ' viewBox="0 -148.6 278 1200"><path d="M0 0"/></svg></g>',
    ))
    // The nested geometry stays; the root's width and height still go.
    expect(result.svg).toContain('width="278"')
    expect(result.svg).toContain('height="1200"')
    expect(result.svg).toContain('viewBox="0 -148.6 278 1200"')
    expect(result.svg).not.toMatch(/^<svg[^>]*\b(width|height)="/)
    expectRejected(svg('<svg width="1" height="1"><path d="M0 0"/></svg>'), 'unsupported-layout')
    expectRejected(svg('<svg width="1" viewBox="0 0 1 1"><path d="M0 0"/></svg>'), 'unsupported-layout')
    expectRejected(svg('<svg height="1" viewBox="0 0 1 1"><path d="M0 0"/></svg>'), 'unsupported-layout')
    expectRejected(svg('<svg width="100%" height="1" viewBox="0 0 1 1"><path d="M0 0"/></svg>'), 'invalid')
    expectRejected(svg('<svg width="1" height="1" viewBox="0 0 ten 1"><path d="M0 0"/></svg>'), 'invalid')
    expectRejected(svg('<svg width="1" height="1" viewBox="0 0 0 1"><path d="M0 0"/></svg>'), 'invalid')
    expectRejected(svg('<svg width="1" height="1" viewBox="0 0 1 1" onload="x"><path d="M0 0"/></svg>'), 'invalid')
  })

  it('requires exactly one root element', () => {
    expectRejected(`${svg('<g/>')}${svg('<g/>')}`, 'unsupported-layout')
    expectRejected('<div>not svg</div>', 'unsupported-layout')
    expectRejected('', 'invalid')
  })

  it('keeps text only inside <text> and drops comments and blank text', () => {
    expectAccepted(svg('<!-- comment --><g>\n  <path d="M0 0"/>\n</g>'))
    expectRejected(svg('<g>stray text</g>'), 'invalid')
  })

  it('bounds nesting depth', () => {
    const depth = 80
    const inner = '<g>'.repeat(depth) + '<path d="M0 0"/>' + '</g>'.repeat(depth)
    expectRejected(svg(inner), 'invalid')
  })

  it('adds the namespace declarations it relies on', () => {
    const result = expectAccepted(`<svg ${VIEWBOX}><defs><path id="a" d="M0 0"/></defs><use xlink:href="#a"/></svg>`)
    expect(result.svg).toContain(NAMESPACE)
    expect(result.svg).toContain(XLINK)
  })

  it('is idempotent over its own output', () => {
    const once = expectAccepted(svg(
      '<defs><path id="a" d="M0 0"/></defs><use xlink:href="#a"/><g fill="red"><path d="M1 1"/>'
      + '<svg width="10" height="20" x="1" y="2" viewBox="0 0 10 20"><path d="M0 0"/></svg></g>',
    ))
    const twice = expectAccepted(once.svg)
    expect(twice.svg).toBe(once.svg)
    expect(twice.viewBox).toEqual(once.viewBox)
  })
})
