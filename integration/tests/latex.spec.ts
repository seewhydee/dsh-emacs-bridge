// dsh-emacs-bridge — integration spec: the LaTeX render route.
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
// Exercises the seam the Emacs client uses: the bearer fence, the body cap,
// a real batch through the bundled MathJax worker, and the per-item failure
// taxonomy. The route is deliberately session-free, so no mock-LLM turn is
// involved.

import { describe, expect, it, inject } from 'vitest'
import { post, raw } from './util.mjs'

const PATH = '/dsh-bridge/latex/render'

describe('LaTeX render route', () => {
  it('requires the bearer token', async () => {
    const fixture = inject('fixture')
    const missing = await raw(fixture, 'POST', PATH, { body: { items: [] } })
    expect(missing.status).toBe(401)
    expect(missing.body.error).toBe('unauthorized')

    const wrong = await raw(fixture, 'POST', PATH, { token: 'wrong-token', body: { items: [] } })
    expect(wrong.status).toBe(401)
  }, 30000)

  it('renders a real batch without resolving a session', async () => {
    const fixture = inject('fixture')
    const response = await post(fixture, PATH, {
      items: [
        { id: 1, tex: 'E=mc^2', display: false },
        { id: 2, tex: '\\frac{1}{x^2-1}', display: true },
      ],
    })
    expect(response.status).toBe(200)
    const items = response.body.items as Array<Record<string, unknown>>
    expect(items).toHaveLength(2)
    expect(items[0]).toMatchObject({ id: 1, ok: true })
    expect(items[0].viewBox).toEqual([0, -833.9, 3845.1, 915.9])
    // The reply is the sanitized, size-independent root: no host metadata,
    // no inline size, internal references only.
    expect(items[0].svg).toMatch(/^<svg /)
    expect(items[0].svg).not.toMatch(/ class="| style="| data-/)
    expect(items[1]).toMatchObject({ id: 2, ok: true })
    expect(items[1].viewBox).toEqual([0, -1342, 3171, 2143.9])
  }, 60000)

  it('reuses the worker across requests', async () => {
    const fixture = inject('fixture')
    const first = await post(fixture, PATH, { items: [{ id: 1, tex: 'x', display: false }] })
    const second = await post(fixture, PATH, { items: [{ id: 2, tex: 'y', display: false }] })
    expect(first.status).toBe(200)
    expect(second.status).toBe(200)
    expect(second.body.items[0]).toMatchObject({ id: 2, ok: true })
  }, 60000)

  it('reports per-item failures instead of dropping the batch', async () => {
    const fixture = inject('fixture')
    const response = await post(fixture, PATH, {
      items: [
        { id: 1, tex: '\\tag{1} x=y', display: false },
        { id: 2, tex: '\\unknownmacro{x}', display: false },
        { id: 3, tex: 'x', display: false },
      ],
    })
    expect(response.status).toBe(200)
    expect(response.body.items).toMatchObject([
      { id: 1, ok: false, error: 'unsupported-layout' },
      { id: 2, ok: false, error: 'parse' },
      { id: 3, ok: true },
    ])
  }, 60000)

  it('refuses malformed bodies and input caps', async () => {
    const fixture = inject('fixture')
    const malformed = await post(fixture, PATH, { items: 'nope' })
    expect(malformed.status).toBe(400)

    const extraField = await post(fixture, PATH, {
      items: [{ id: 1, tex: 'x', display: false }], config: 'evil',
    })
    expect(extraField.status).toBe(400)

    const tooMany = await post(fixture, PATH, {
      items: Array.from({ length: 51 }, (_, index) => ({ id: index, tex: 'x', display: false })),
    })
    expect(tooMany.status).toBe(413)

    const oversize = await post(fixture, PATH, {
      items: [{ id: 1, tex: 'x'.repeat(1200 * 1024), display: false }],
    })
    expect(oversize.status).toBe(413)
  }, 60000)
})
