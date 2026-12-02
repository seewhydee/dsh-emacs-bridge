// dsh-emacs-bridge — Vitest specs for LaTeX render-request validation.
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

import { describe, expect, it } from 'vitest'

import {
  MAX_LATEX_ITEMS,
  MAX_LATEX_TEX_CHARS,
  validateLatexRequest,
} from '../src/latex-protocol.ts'

describe('validateLatexRequest', () => {
  it('accepts an empty batch and a normal batch', () => {
    expect(validateLatexRequest({ items: [] })).toEqual({ ok: true, items: [] })
    expect(validateLatexRequest({ items: [{ id: 3, tex: 'x', display: false }] }))
      .toEqual({ ok: true, items: [{ id: 3, tex: 'x', display: false }] })
  })

  it('refuses a body that is not exactly one items array', () => {
    for (const body of [undefined, null, 'x', [], {}, { items: [], extra: 1 }, { items: 'x' }]) {
      const result = validateLatexRequest(body)
      expect(result.ok).toBe(false)
      if (!result.ok) expect(result.status).toBe(400)
    }
  })

  it('refuses item objects with the wrong fields or types', () => {
    const bad = [
      [{ id: 1, tex: 'x' }],
      [{ id: 1, tex: 'x', display: false, extra: true }],
      [{ id: '1', tex: 'x', display: false }],
      [{ id: 1.5, tex: 'x', display: false }],
      [{ id: -1, tex: 'x', display: false }],
      [{ id: 1, tex: 2, display: false }],
      [{ id: 1, tex: 'x', display: 'no' }],
      [null],
    ]
    for (const items of bad) {
      const result = validateLatexRequest({ items })
      expect(result.ok).toBe(false)
      if (!result.ok) expect(result.status).toBe(400)
    }
  })

  it('refuses duplicate ids', () => {
    const result = validateLatexRequest({
      items: [
        { id: 1, tex: 'x', display: false },
        { id: 1, tex: 'y', display: true },
      ],
    })
    expect(result).toEqual({ ok: false, status: 400, error: 'item 1 repeats id 1' })
  })

  it('treats the item count and source length as input caps', () => {
    const tooMany = Array.from({ length: MAX_LATEX_ITEMS + 1 }, (_, index) => ({
      id: index,
      tex: 'x',
      display: false,
    }))
    expect(validateLatexRequest({ items: tooMany })).toMatchObject({ ok: false, status: 413 })

    const long = validateLatexRequest({
      items: [{ id: 1, tex: 'x'.repeat(MAX_LATEX_TEX_CHARS + 1), display: false }],
    })
    expect(long).toMatchObject({ ok: false, status: 413 })
  })
})
