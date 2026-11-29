// dsh-emacs-bridge — integration spec: the cold (persisted-only) session roster.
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
// The shared fixture never sees a cold session (it boots one fresh DSH_HOME),
// so this spec boots its own pair of hosts against one caller-supplied home:
// the first creates and persists a session, the second starts with no live
// agent for it and must still enumerate it through `sessionPersistence.list()`
// with its durable title folded back. Three regression modes are guarded:
//   - a title-fold fault that rejected the whole persisted batch, silently
//     reducing `/sessions` to the live rows only;
//   - trusting a projection-cache null title, when the write-behind checkpoint
//     lagged the log past a rename (the cache row is written before shutdown),
//     which made the title vanish whenever the checkpoint happened to be stale;
//   - ignoring the predecessor-generation title face after a harness Session
//     format bump, which rejected every pre-bump cache record and made a
//     listing fold each cold log for a title the zero-I/O cache already held.
// The rename-then-kill sequence below is what makes the second case likely.
// The second half drives the documented cold WRITE paths: naming a persisted-
// only id in POST /dsh-bridge/send resumes the session on demand and lands the
// prompt, and POST /dsh-bridge/sessions/resume brings a cold id live directly.
// The cold outbox case instead requires a detached surface replay with no resume.

import { describe, it, expect } from 'vitest'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { launch } from '../host/launch.mjs'
import { get, post, scriptMock, mockRequests, createSession, openSse, poll, REPO_ROOT } from './util.mjs'

describe('cold (persisted-only) session listing', () => {
  it('lists a session persisted by a previous host boot', async () => {
    const dshHome = mkdtempSync(join(tmpdir(), 'dsh-bridge-cold-'))
    let first
    let second
    try {
      first = await launch({ dshHome, timeoutMs: 120000 })

      const id = await createSession(first)

      // A durable title gives the cold fold something identifiable to recover.
      const title = `Cold session ${process.pid}-${Date.now()}`
      const renamed = await post(first, '/dsh-bridge/sessions/rename', { sessionId: id, title })
      expect(renamed.status).toBe(200)

      await first.kill()
      first = undefined

      second = await launch({ dshHome, timeoutMs: 120000 })
      const sessions = await get(second, '/dsh-bridge/sessions')
      expect(sessions.status).toBe(200)

      const row = sessions.body.sessions.find((session) => session.id === id)
      expect(row).toBeDefined()
      // No live agent survives the restart: the row is cold.
      expect(row.live).toBe(false)
      expect(row.running).toBe(false)
      expect(row.title).toBe(title)
      expect(row.cwd).toBe(REPO_ROOT)

      // The read-only report's cold arm observes the stored log without
      // resuming it, so the session is still cold after the read.
      const report = await get(second, `/dsh-bridge/session?sessionId=${id}`)
      expect(report.status).toBe(200)
      expect(report.body.sessionId).toBe(id)
      expect(report.body.live).toBe(false)
      expect(report.body.title).toBe(title)
    } finally {
      if (first !== undefined) await first.kill()
      if (second !== undefined) await second.kill()
      rmSync(dshHome, { recursive: true, force: true })
    }
  }, 240000)

  it('resumes a persisted-only session on demand when a prompt names it', async () => {
    const dshHome = mkdtempSync(join(tmpdir(), 'dsh-bridge-cold-send-'))
    let first
    let second
    try {
      first = await launch({ dshHome, timeoutMs: 120000 })
      // One session per arm: `send` resumes the first on demand, the explicit
      // resume route takes the second.
      const sendId = await createSession(first)
      const resumeId = await createSession(first)
      await first.kill()
      first = undefined

      second = await launch({ dshHome, timeoutMs: 120000 })

      // Sanity: both rows start cold on the fresh host.
      const coldRows = (await get(second, '/dsh-bridge/sessions')).body.sessions
      expect(coldRows.find((s) => s.id === sendId)?.live).toBe(false)
      expect(coldRows.find((s) => s.id === resumeId)?.live).toBe(false)

      // Naming the cold id in /send routes through the on-demand resume: the
      // call returns 200 only after the agent exists, and the scripted turn
      // then runs on the resumed session.
      await scriptMock(second, [{ kind: 'text', text: 'Resumed reply.' }])
      const sse = openSse(second, { timeoutMs: 20000 })
      try {
        const sent = await post(second, '/dsh-bridge/send', {
          text: 'Still there?', sessionId: sendId,
        })
        expect(sent.status, JSON.stringify(sent.body)).toBe(200)
        expect(sent.body.ok).toBe(true)
        expect(sent.body.sessionId).toBe(sendId)
        const started = await sse.waitFor('turn-start')
        expect(started.sessionId).toBe(sendId)
        await sse.waitFor('turn-complete')
      } finally {
        sse.close()
      }

      // The prompt landed: the mock's main-turn call carried it.
      const requests = await mockRequests(second)
      const main = requests.filter((r) => r.purpose === undefined)
      expect(main.length).toBeGreaterThanOrEqual(1)
      const promptTexts = main.flatMap((r) => (r.messages ?? [])
        .filter((m) => m.role === 'user' && m.source?.kind === 'user')
        .flatMap((m) => m.content ?? [])
        .filter((b) => b.type === 'text')
        .map((b) => b.text))
      expect(promptTexts).toContain('Still there?')

      // The explicit resume route brings the second cold id live directly.
      const resumed = await post(second, '/dsh-bridge/sessions/resume', { sessionId: resumeId })
      expect(resumed.status, JSON.stringify(resumed.body)).toBe(200)
      expect(resumed.body.ok).toBe(true)
      expect(resumed.body.sessionId).toBe(resumeId)

      // Both sessions are live rows now.
      await poll(async () => {
        const rows = (await get(second, '/dsh-bridge/sessions')).body.sessions
        const sendRow = rows.find((s) => s.id === sendId)
        const resumeRow = rows.find((s) => s.id === resumeId)
        return sendRow?.live === true && resumeRow?.live === true
      })
    } finally {
      if (first !== undefined) await first.kill()
      if (second !== undefined) await second.kill()
      rmSync(dshHome, { recursive: true, force: true })
    }
  }, 240000)

  it('serves a predecessor-generation cache title without folding the log', async () => {
    const dshHome = mkdtempSync(join(tmpdir(), 'dsh-bridge-cold-cache-'))
    let first
    let second
    try {
      first = await launch({ dshHome, timeoutMs: 120000 })
      const id = await createSession(first)
      const durable = `Durable title ${process.pid}-${Date.now()}`
      const renamed = await post(first, '/dsh-bridge/sessions/rename', { sessionId: id, title: durable })
      expect(renamed.status, JSON.stringify(renamed.body)).toBe(200)

      // The write-behind checkpoint is asynchronous (an interval/count trigger,
      // or the creation flush racing the rename). Wait for the renamed title to
      // land while the session is still live; the shutdown disposer drops
      // pending timers, so a record still in flight at kill time never lands.
      const recordPath = join(dshHome, 'storages', 'session_projcache', 'sessions', `${id}.json`)
      await poll(() => {
        if (!existsSync(recordPath)) return false
        const stored = JSON.parse(readFileSync(recordPath, 'utf8'))
        return stored.record?.rows?.title?.val === durable
      }, 30000)
      await first.kill()
      first = undefined

      // Age the stored checkpoint by one Session format generation and plant a
      // title only that face can serve. The log still carries `durable`, so a
      // bridge that folds the log instead of consulting the predecessor cache
      // is caught: it would report `durable`, not the sentinel. Writing after
      // the kill keeps any detach flush from clobbering the override.
      const stored = JSON.parse(readFileSync(recordPath, 'utf8'))
      const generation = stored.record.identity.formatVersion
      expect(typeof generation, 'the stored checkpoint must carry a numeric format generation').toBe('number')
      const sentinel = `Predecessor title ${process.pid}-${Date.now()}`
      stored.record.identity.formatVersion = generation - 1
      stored.record.rows.title.val = sentinel
      writeFileSync(recordPath, JSON.stringify(stored))

      second = await launch({ dshHome, timeoutMs: 120000 })
      // The projection-cache storage table loads lazily on the first cold
      // read, so a roster request that arrives before it is ready falls back
      // to the log (the durable title). Poll until the cache face answers: a
      // bridge that never consults the predecessor block still times out and
      // fails, while this removes a boot-time race from the assertion.
      const row = await poll(async () => {
        const sessions = await get(second, '/dsh-bridge/sessions')
        if (sessions.status !== 200) return undefined
        const found = sessions.body.sessions.find((session) => session.id === id)
        return found?.title === sentinel ? found : undefined
      }, 30000)
      expect(row.live).toBe(false)
      expect(row.title).toBe(sentinel)
    } finally {
      if (first !== undefined) await first.kill()
      if (second !== undefined) await second.kill()
      rmSync(dshHome, { recursive: true, force: true })
    }
  }, 240000)

  it('resolves a cold session\'s outbox turn without resuming it', async () => {
    const dshHome = mkdtempSync(join(tmpdir(), 'dsh-bridge-cold-outbox-'))
    let first
    let second
    try {
      first = await launch({ dshHome, timeoutMs: 120000 })
      await scriptMock(first, [
        { kind: 'text', text: 'Cold first reply.' },
        { kind: 'text', text: 'Cold second reply.' },
      ])
      const sessionId = await createSession(first)
      const sse = openSse(first, { timeoutMs: 20000 })
      try {
        await post(first, '/dsh-bridge/send', { text: 'one', sessionId })
        await sse.waitFor('turn-complete')
        await post(first, '/dsh-bridge/send', { text: 'two', sessionId })
        await poll(() => sse.frames.filter((f) => f.kind === 'turn-complete').length >= 2)
      } finally {
        sse.close()
      }

      const requests = await mockRequests(first)
      const main = requests.filter((r) => r.purpose === undefined)
      expect(main.length).toBe(2)
      const replayed = (main[1].messages ?? [])
        .filter((m) => m.role === 'assistant')
        .find((m) => (m.content ?? [])
          .some((b) => b.type === 'text' && b.text === 'Cold first reply.'))
      expect(replayed?.id).toBeDefined()
      await first.kill()
      first = undefined

      second = await launch({ dshHome, timeoutMs: 120000 })
      const before = await get(second, '/dsh-bridge/sessions')
      expect(before.body.sessions.find((s) => s.id === sessionId)?.live).toBe(false)
      const deposit = await post(second, '/dsh-bridge/outbox', {
        sessionId, messageId: replayed.id,
      })
      expect(deposit.status, JSON.stringify(deposit.body)).toBe(200)
      const collected = await get(second, '/dsh-bridge/outbox')
      const entry = collected.body.entries.find((e) => e.sessionId === sessionId)
      expect(entry?.turn).toBe(1)
      expect(entry?.text).toBeUndefined()
      const after = await get(second, '/dsh-bridge/sessions')
      expect(after.body.sessions.find((s) => s.id === sessionId)?.live).toBe(false)
    } finally {
      if (first !== undefined) await first.kill()
      if (second !== undefined) await second.kill()
      rmSync(dshHome, { recursive: true, force: true })
    }
  }, 240000)
})


describe('cold (persisted-only) item detail', () => {
  it('serves direct numeric-turn items and continuations without resuming', async () => {
    const dshHome = mkdtempSync(join(tmpdir(), 'dsh-bridge-cold-details-'))
    const workspace = mkdtempSync(join(tmpdir(), 'dsh-bridge-cold-details-work-'))
    let first
    let second
    try {
      first = await launch({ dshHome, timeoutMs: 120000 })
      const marker = `COLD-DETAIL-${process.pid}-${Date.now()}`
      await scriptMock(first, [{
        kind: 'reasoning',
        text: `Cold reasoning.\n\n${marker}: complete committed text.`,
        toolCall: {
          name: 'write',
          arguments: { file_path: 'cold-detail.txt', content: 'cold\n' },
        },
      }, { kind: 'text', text: 'Cold turn done.' }])
      const sessionId = await createSession(first, workspace)
      const sse = openSse(first, { timeoutMs: 20000 })
      try {
        const sent = await post(first, '/dsh-bridge/send', { text: 'Write it.', sessionId })
        expect(sent.status, JSON.stringify(sent.body)).toBe(200)
        await sse.waitFor('turn-complete', 30000, frame => frame.sessionId === sessionId)
      } finally {
        sse.close()
      }
      // Capture concrete item identities from the baseline activity summary;
      // there is deliberately no latest-turn detail discovery route.
      const turns = await get(first, `/dsh-bridge/turns?sessionId=${sessionId}`)
      const current = turns.body.turns[0]
      const { turn } = current
      const thinking = current.activity.find(entry => entry.kind === 'thinking')
      const call = current.activity.find(entry => entry.kind === 'tool-call')
      expect(thinking).toBeDefined()
      expect(call).toBeDefined()

      // Archived state persists with the workspace registry; a cold archived
      // session is still a read target for the item route.
      const archived = await post(first, '/dsh-bridge/sessions/archive', { sessionId })
      expect(archived.status, JSON.stringify(archived.body)).toBe(200)
      await first.kill()
      first = undefined

      second = await launch({ dshHome, timeoutMs: 120000 })
      const selector = `sessionId=${sessionId}&turn=${turn}`
      const thinkingItem = await get(second,
        `/dsh-bridge/details/item?${selector}&kind=thinking&seq=${thinking.seq}&ord=${thinking.ord}`)
      expect(thinkingItem.status, JSON.stringify(thinkingItem.body)).toBe(200)
      expect(thinkingItem.body.turn).toBe(turn)
      expect(thinkingItem.body.parts.reasoning.text).toContain(marker)
      const toolItem = await get(second,
        `/dsh-bridge/details/item?${selector}&kind=tool&callId=${call.callId}`)
      expect(toolItem.status, JSON.stringify(toolItem.body)).toBe(200)
      expect(JSON.parse(toolItem.body.parts.arguments.text)).toMatchObject({ file_path: 'cold-detail.txt' })
      expect(toolItem.body.files[0].status).toBe('create')

      // The read-only detail path must not have resumed the session, and the
      // archived cold row stays archived after both item reads.
      const rows = (await get(second, '/dsh-bridge/sessions')).body.sessions
      expect(rows.find(row => row.id === sessionId)?.live).toBe(false)
      expect(rows.find(row => row.id === sessionId)?.archived).toBe(true)
    } finally {
      if (first !== undefined) await first.kill()
      if (second !== undefined) await second.kill()
      rmSync(dshHome, { recursive: true, force: true })
      rmSync(workspace, { recursive: true, force: true })
    }
  }, 240000)
})
