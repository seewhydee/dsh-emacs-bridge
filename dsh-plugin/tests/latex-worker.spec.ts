// dsh-emacs-bridge — Vitest specs for the lazy LaTeX worker adapter.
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
// The adapter is exercised with a fake worker for lifecycle rules (lazy
// start, one active batch, timeouts, crash/restart, protocol violations,
// disposal) and with the real bundled worker for a normal batch, so the seam
// between them is not taken on trust.

import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

import {
  LatexRenderer,
  LATEX_MAX_WAITING,
  type LatexWorkerLike,
} from '../src/latex.ts'
import { MAX_LATEX_RESPONSE_BYTES, MAX_LATEX_SVG_BYTES } from '../src/latex-protocol.ts'

type Listener = (value: never) => void

class FakeWorker implements LatexWorkerLike {
  readonly posted: unknown[] = []
  readonly listeners = new Map<string, Listener[]>()
  terminated = false

  on(event: 'message' | 'error' | 'exit', listener: Listener): this {
    const listeners = this.listeners.get(event) ?? []
    listeners.push(listener)
    this.listeners.set(event, listeners)
    return this
  }

  postMessage(message: unknown): void {
    this.posted.push(message)
  }

  terminate(): Promise<number> {
    this.terminated = true
    return Promise.resolve(0)
  }

  emit(event: 'message' | 'error' | 'exit', value?: unknown): void {
    for (const listener of this.listeners.get(event) ?? []) (listener as (v: unknown) => void)(value)
  }
}

function item(id: number) {
  return { id, tex: 'x', display: false }
}

function resultsFor(ids: number[]): unknown {
  return {
    type: 'results',
    items: ids.map(id => ({ id, ok: true, svg: '<svg/>', viewBox: [0, 0, 10, 10] })),
  }
}

/** A renderer over fake workers, exposing the current one for driving it. */
function fakeRenderer(options: { timeoutMs?: number } = {}): {
  renderer: LatexRenderer
  readonly worker: FakeWorker
  readonly created: FakeWorker[]
} {
  const created: FakeWorker[] = []
  const renderer = new LatexRenderer({
    entry: '/unused/latex-render.cjs',
    timeoutMs: options.timeoutMs,
    createWorker: () => {
      const worker = new FakeWorker()
      created.push(worker)
      return worker
    },
  })
  return {
    renderer,
    created,
    get worker() {
      return created[created.length - 1] as FakeWorker
    },
  }
}

describe('LatexRenderer', () => {
  it('starts its worker lazily on the first batch', async () => {
    let created = 0
    const workers: FakeWorker[] = []
    const renderer = new LatexRenderer({
      entry: '/unused/latex-render.cjs',
      createWorker: () => {
        created += 1
        const worker = new FakeWorker()
        workers.push(worker)
        return worker
      },
    })
    expect(created).toBe(0)
    const pending = renderer.render([item(1)])
    expect(created).toBe(1)
    expect(workers[0].posted).toEqual([{ type: 'render', items: [item(1)] }])
    workers[0].emit('message', resultsFor([1]))
    await expect(pending).resolves.toEqual([{ id: 1, ok: true, svg: '<svg/>', viewBox: [0, 0, 10, 10] }])
    renderer.dispose()
  })

  it('runs one batch at a time and keeps waiting requests in order', async () => {
    const state = fakeRenderer()
    const first = state.renderer.render([item(1)])
    const second = state.renderer.render([item(2)])
    expect(state.worker.posted).toHaveLength(1)
    state.worker.emit('message', resultsFor([1]))
    await first
    expect(state.worker.posted).toHaveLength(2)
    state.worker.emit('message', resultsFor([2]))
    await expect(second).resolves.toMatchObject([{ id: 2, ok: true }])
    state.renderer.dispose()
  })

  it('rejects a request beyond the waiting cap with 429', async () => {
    const state = fakeRenderer()
    const accepted = [state.renderer.render([item(1)]), state.renderer.render([item(2)]),
      state.renderer.render([item(3)])]
    await expect(state.renderer.render([item(4)])).rejects.toMatchObject({ status: 429 })
    expect(state.worker.posted).toHaveLength(1)
    state.worker.emit('message', resultsFor([1]))
    state.worker.emit('message', resultsFor([2]))
    state.worker.emit('message', resultsFor([3]))
    await Promise.all(accepted)
    expect(LATEX_MAX_WAITING).toBe(2)
    state.renderer.dispose()
  })

  it('rejects a timed-out batch with 504 and replaces the worker', async () => {
    const state = fakeRenderer({ timeoutMs: 5 })
    await expect(state.renderer.render([item(1)])).rejects.toMatchObject({ status: 504 })
    expect(state.worker.terminated).toBe(true)
    const retry = state.renderer.render([item(2)])
    expect(state.created).toHaveLength(2)
    state.created[1].emit('message', resultsFor([2]))
    await expect(retry).resolves.toMatchObject([{ id: 2, ok: true }])
    state.renderer.dispose()
  })

  it('rejects a crashed batch with 503 and restarts on the next request', async () => {
    const state = fakeRenderer()
    const pending = state.renderer.render([item(1)])
    state.worker.emit('error', new Error('boom'))
    await expect(pending).rejects.toMatchObject({ status: 503 })
    const retry = state.renderer.render([item(2)])
    expect(state.created).toHaveLength(2)
    state.created[1].emit('message', resultsFor([2]))
    await retry
    state.renderer.dispose()
  })

  it('treats a malformed or oversized reply as a protocol violation', async () => {
    for (const reply of [
      { type: 'results', items: [{ id: 1, ok: true }] },
      { type: 'results', items: [{ id: 1, ok: true, svg: 'x'.repeat(MAX_LATEX_SVG_BYTES + 1), viewBox: [0, 0, 1, 1] }] },
      { type: 'nope' },
    ]) {
      const state = fakeRenderer()
      const pending = state.renderer.render([item(1)])
      state.worker.emit('message', reply)
      await expect(pending).rejects.toMatchObject({ status: 503 })
      expect(state.worker.terminated).toBe(true)
      state.renderer.dispose()
    }
  })

  it('disposal fails active and waiting batches and stops the worker', async () => {
    const state = fakeRenderer()
    const first = state.renderer.render([item(1)])
    const second = state.renderer.render([item(2)])
    state.renderer.dispose()
    await expect(first).rejects.toMatchObject({ status: 503 })
    await expect(second).rejects.toMatchObject({ status: 503 })
    expect(state.worker.terminated).toBe(true)
    await expect(state.renderer.render([item(3)])).rejects.toMatchObject({ status: 503 })
  })

  it('fails cleanly when the worker entry is missing or corrupt', async () => {
    const missing = new LatexRenderer({ entry: new URL('./no-such-worker.cjs', import.meta.url) })
    try {
      await expect(missing.render([item(1)])).rejects.toMatchObject({ status: 503 })
    } finally {
      missing.dispose()
    }

    const directory = mkdtempSync(join(tmpdir(), 'latex-broken-'))
    try {
      const entry = join(directory, 'broken.cjs')
      writeFileSync(entry, 'throw new Error("broken worker")\n')
      const broken = new LatexRenderer({ entry })
      try {
        await expect(broken.render([item(2)])).rejects.toMatchObject({ status: 503 })
      } finally {
        broken.dispose()
      }
    } finally {
      rmSync(directory, { recursive: true, force: true })
    }
  }, 30000)

  it('renders 20 equations through the real bundled worker under the cap', async () => {
    const renderer = new LatexRenderer({ entry: new URL('../lib/latex-render.cjs', import.meta.url) })
    try {
      const items = Array.from({ length: 20 }, (_, index) => ({
        id: index + 1,
        tex: index === 0 ? 'E=mc^2' : `x^{${index}}`,
        display: index % 2 === 0,
      }))
      const results = await renderer.render(items)
      expect(results).toHaveLength(20)
      expect(results.every(result => result.ok)).toBe(true)
      expect(results.map(result => result.id)).toEqual(items.map(request => request.id))
      expect(Buffer.byteLength(JSON.stringify({ items: results }), 'utf8'))
        .toBeLessThanOrEqual(MAX_LATEX_RESPONSE_BYTES)
    } finally {
      renderer.dispose()
    }
  }, 30000)
})
