// dsh-emacs-bridge — lazy LaTeX renderer worker adapter.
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
// One worker thread, created on the first render request and destroyed with
// the plugin effect. TeX conversion is synchronous and CPU-bound, so the
// worker keeps it off the host's event loop; a missed deadline, crash, or
// malformed reply discards the thread and the next request starts a fresh one.
// At most one batch runs and two may wait; the queue is deliberately shallow
// so a rebuilding Emacs cannot pile work up behind a slow equation.

import { Worker } from 'node:worker_threads'

import { BridgeError } from './errors.ts'
import {
  boundLatexResponse,
  MAX_LATEX_SVG_BYTES,
  type LatexFailure,
  type LatexItemRequest,
  type LatexItemResult,
} from './latex-protocol.ts'

/** Wall-clock deadline for one batch. The Emacs client uses a longer 8 s
 * deadline so a host 504 can arrive first. */
export const LATEX_RENDER_TIMEOUT_MS = 5_000

/** Batches that may wait behind the active one. A fourth concurrent request
 * is 429 rather than queued. */
export const LATEX_MAX_WAITING = 2

/** MathJax peaks around 80 MB after a 20-equation batch; leave headroom for
 * the bundled font data and one large output. */
const WORKER_RESOURCE_LIMITS = {
  maxOldGenerationSizeMb: 256,
  maxYoungGenerationSizeMb: 32,
  stackSizeMb: 4,
} as const

type LatexResourceLimits = typeof WORKER_RESOURCE_LIMITS

/** The worker calls the adapter needs; tests supply a fake with the same
 * surface. */
export interface LatexWorkerLike {
  on(event: 'message', listener: (message: unknown) => void): unknown
  on(event: 'error', listener: (error: Error) => void): unknown
  on(event: 'exit', listener: (code: number) => void): unknown
  postMessage(message: unknown): void
  terminate(): unknown
}

/** Create a worker for `entry`; injectable so tests avoid a real thread. */
export type LatexWorkerFactory = (
  entry: string | URL,
  resourceLimits: LatexResourceLimits,
) => LatexWorkerLike

export interface LatexRendererOptions {
  /** Worker entry, default `lib/latex-render.cjs` beside the host bundle. */
  entry?: string | URL
  /** Per-batch deadline, default `LATEX_RENDER_TIMEOUT_MS`. */
  timeoutMs?: number
  /** Batches allowed to wait, default `LATEX_MAX_WAITING`. */
  maxWaiting?: number
  /** Worker factory, default a real `worker_threads` Worker. */
  createWorker?: LatexWorkerFactory
}

interface PendingBatch {
  readonly items: LatexItemRequest[]
  readonly resolve: (results: LatexItemResult[]) => void
  readonly reject: (error: unknown) => void
  timer: ReturnType<typeof setTimeout> | null
}

/** The failure reasons a worker may return. */
const LATEX_FAILURES = new Set<LatexFailure>(['parse', 'too-large', 'invalid', 'unsupported-layout', 'timeout'])

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

/** Check a worker reply down to the item shape the route forwards. A malformed
 * reply means the worker is no longer running the code it should be, so the
 * caller terminates it rather than guessing which items are sound. */
function parseWorkerReply(message: unknown): LatexItemResult[] | null {
  if (!isRecord(message) || message.type !== 'results' || !Array.isArray(message.items)) return null
  const results: LatexItemResult[] = []
  for (const raw of message.items) {
    if (!isRecord(raw) || typeof raw.id !== 'number' || !Number.isSafeInteger(raw.id)
      || typeof raw.ok !== 'boolean') return null
    if (raw.ok) {
      const viewBox = raw.viewBox
      if (typeof raw.svg !== 'string' || !Array.isArray(viewBox) || viewBox.length !== 4) return null
      if (viewBox.some(value => typeof value !== 'number' || !Number.isFinite(value))) return null
      if (Buffer.byteLength(raw.svg, 'utf8') > MAX_LATEX_SVG_BYTES) return null
      results.push({
        id: raw.id,
        ok: true,
        svg: raw.svg,
        viewBox: [viewBox[0], viewBox[1], viewBox[2], viewBox[3]],
      })
    } else {
      if (typeof raw.error !== 'string' || !LATEX_FAILURES.has(raw.error as LatexFailure)) return null
      results.push({ id: raw.id, ok: false, error: raw.error as LatexFailure })
    }
  }
  return results
}

function createNodeWorker(entry: string | URL, resourceLimits: LatexResourceLimits): LatexWorkerLike {
  return new Worker(entry, { resourceLimits: { ...resourceLimits } }) as unknown as LatexWorkerLike
}

/** Owns the lazy MathJax worker and serializes batches through it. */
export class LatexRenderer {
  private readonly entry: string | URL
  private readonly timeoutMs: number
  private readonly maxWaiting: number
  private readonly createWorker: LatexWorkerFactory
  private worker: LatexWorkerLike | null = null
  private active: PendingBatch | null = null
  private readonly waiting: PendingBatch[] = []
  private disposed = false

  constructor(options: LatexRendererOptions = {}) {
    this.entry = options.entry ?? new URL('./latex-render.cjs', import.meta.url)
    this.timeoutMs = options.timeoutMs ?? LATEX_RENDER_TIMEOUT_MS
    this.maxWaiting = options.maxWaiting ?? LATEX_MAX_WAITING
    this.createWorker = options.createWorker ?? createNodeWorker
  }

  /** Render one batch. Rejects with 429 when two batches already wait, 503
   * when the worker cannot be started or fails, and 504 on the deadline. */
  render(items: readonly LatexItemRequest[]): Promise<LatexItemResult[]> {
    if (this.disposed) return Promise.reject(new BridgeError(503, 'LaTeX renderer is shutting down'))
    if (this.waiting.length >= this.maxWaiting) {
      return Promise.reject(new BridgeError(429, 'too many waiting LaTeX render requests'))
    }
    return new Promise((resolve, reject) => {
      const batch: PendingBatch = { items: [...items], resolve, reject, timer: null }
      if (this.active === null && this.waiting.length === 0) this.start(batch)
      else this.waiting.push(batch)
    })
  }

  /** Stop the worker and fail everything in flight or waiting. */
  dispose(): void {
    if (this.disposed) return
    this.disposed = true
    const error = new BridgeError(503, 'LaTeX renderer is shutting down')
    const active = this.active
    this.active = null
    if (active !== null) this.rejectBatch(active, error)
    for (const batch of this.waiting.splice(0)) this.rejectBatch(batch, error)
    this.discardWorker()
  }

  private start(batch: PendingBatch): void {
    const worker = this.ensureWorker()
    if (worker === null) {
      this.rejectBatch(batch, new BridgeError(503, 'LaTeX renderer is unavailable'))
      this.pump()
      return
    }
    this.active = batch
    batch.timer = setTimeout(() => {
      this.failActive(new BridgeError(504, 'LaTeX render timed out'), true)
    }, this.timeoutMs)
    try {
      worker.postMessage({ type: 'render', items: batch.items })
    } catch {
      this.failActive(new BridgeError(503, 'LaTeX renderer is unavailable'), true)
    }
  }

  private ensureWorker(): LatexWorkerLike | null {
    if (this.worker !== null) return this.worker
    let worker: LatexWorkerLike
    try {
      worker = this.createWorker(this.entry, WORKER_RESOURCE_LIMITS)
    } catch {
      return null
    }
    this.worker = worker
    worker.on('message', message => this.onMessage(worker, message))
    worker.on('error', () => this.onWorkerFailure(worker, new BridgeError(503, 'LaTeX worker crashed')))
    worker.on('exit', code => this.onWorkerFailure(worker, new BridgeError(503, `LaTeX worker exited (${code})`)))
    return worker
  }

  private onMessage(worker: LatexWorkerLike, message: unknown): void {
    if (worker !== this.worker || this.active === null) return
    const results = parseWorkerReply(message)
    if (results === null) {
      this.failActive(new BridgeError(503, 'LaTeX worker protocol violation'), true)
      return
    }
    const batch = this.active
    this.active = null
    if (batch.timer !== null) clearTimeout(batch.timer)
    // The worker already bounds this; re-measure on the host side so a bug in
    // the worker cannot turn into an unbounded HTTP response.
    batch.resolve(boundLatexResponse(results))
    this.pump()
  }

  private onWorkerFailure(worker: LatexWorkerLike, error: BridgeError): void {
    if (worker !== this.worker) return
    this.worker = null
    this.failActive(error, false)
  }

  private failActive(error: BridgeError, terminateWorker: boolean): void {
    const batch = this.active
    this.active = null
    if (batch !== null) this.rejectBatch(batch, error)
    if (terminateWorker) this.discardWorker()
    this.pump()
  }

  private rejectBatch(batch: PendingBatch, error: BridgeError): void {
    if (batch.timer !== null) {
      clearTimeout(batch.timer)
      batch.timer = null
    }
    batch.reject(error)
  }

  private discardWorker(): void {
    const worker = this.worker
    this.worker = null
    if (worker !== null) {
      try {
        void worker.terminate()
      } catch {
        // A worker that already exited has nothing left to stop.
      }
    }
  }

  private pump(): void {
    while (!this.disposed && this.active === null && this.waiting.length > 0) {
      this.start(this.waiting.shift() as PendingBatch)
    }
  }
}
