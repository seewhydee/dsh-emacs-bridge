# dsh-emacs-bridge integration testing

This folder contains the integration tests for the dsh-emacs-bridge
project.  These tests are developer-only, and do not get staged into
the Emacs package tarball.

The integration tests aim to provide broad coverage of user-visible
features, including session creation, workspace management, ask-user
interactions, file and image attachments, etc.  The intention is to
detect problems that cannot be easily caught by the unit test suite
(Vitest for DSH-side plugin logic, ERT for Elisp).

The integration test suite boots a live DSH `web` profile with a
freshly built bridge plugin (`make build`) and mock LLM, mounted by
absolute `--patch` path in a fresh temp `DSH_HOME` (no install).  Each
session is routed via `agent-default-model`, so no real LLM call
happens, and the plugin is driven over HTTP/SSE.

## Prerequisites

- A `dsh` on PATH *or* appropriately-set `DSH_BRIDGE_DSH_COMMAND` and
  `DSH_BRIDGE_FIXTURE_CWD` envvars.  For a development environment
  using deepseek-harness sources in another directory, the latter can
  be set like this:
  ```sh
  export DSH_BRIDGE_DSH_COMMAND='node --import /path/to/node_modules/tsx/dist/esm/index.mjs /path/to/apps/cli/src/bin.ts'
  export DSH_BRIDGE_FIXTURE_CWD=/path/to/deepseek-harness
  ```
  Note that the deepseek-harness must be already built.  The launcher
  runs `<dsh> --profile web --patch <overlay> --no-open`, so the harness
  must carry the web bundle set and the fixture never opens a browser.
- In the dsh-emacs-bridge sources, `make build` must have produced
  `dsh-plugin/lib/index.js` (the launcher mounts it by absolute path).
- Emacs 29.1+.

## Run

```sh
make integration-test   # build + vitest seam specs + batch ERT
```

Run a single suite with `node dsh-plugin/node_modules/vitest/vitest.mjs run --config integration/vitest.config.ts`.

Agents are instructed by AGENTS.md to run this automated integration
test suite before committing changes to the DSH plugin, and/or changes
warranting a version-bump. Host-plane changes must pass against both the
compatibility target recorded in PLAN.md and master: point
`DSH_BRIDGE_DSH_COMMAND` and `DSH_BRIDGE_FIXTURE_CWD` at each checkout in turn.

An ordinary `make test` only runs the fast unit tests, omitting these
integration tests.

## Layout

```
integration/
  Makefile (target lives in ../Makefile)
  package.json            type:module, vitest + typescript devDeps (self-contained)
  mock-llm/               plain-ESM mock adapter; no harness imports, so the dsh
                          Loader imports it directly (no node_modules of its own)
  mock-host/              plain-ESM plugin exposing one Host directory move
                          (ctx.workingDirectory.set) for the cwd spec
  host/launch.mjs         fixture launcher CLI + library
  host/overlay.template.yml
  scenarios/*.json        scenario data (mock script + human step script)
  tests/                  vitest specs (+ global-setup.mjs + util.mjs)
  dsh-bridge-it.el        batch ERT end-to-end layer
  dsh-bridge-scenario.el  interactive UX runner (emacs -Q -l ...)
```

## Coverage

| Spec | Covers |
|---|---|
| `tests/turns.spec.ts` | turn fold into `/turns`, auxiliary title/compaction calls, model catalog + selection parity, 404/413 (oversize body) bounds, degraded-profile boot |
| `tests/auth.spec.ts` | the fences: 401 missing/wrong bearer on representative routes, 401 wrong SSE query token, `/token` vend happy path, 403 hostile Origin on `/token` + `/status` |
| `tests/latex.spec.ts` | the session-free LaTeX render route over a live host: bearer fence, a real batch through the bundled MathJax worker with exact geometry and sanitized output, worker reuse across requests, per-item `\tag`/unknown-macro failures, malformed bodies, and the item-count and oversize-body caps |
| `tests/ask-user.spec.ts` | the ask-user waterfall end to end (SSE frame, `/answer` settlement, pending-question replay), cancel/late/malformed settlements, and the browser-draft stream never owning a question |
| `tests/approval.spec.ts` | the approval waterfall end to end: a scripted `danger-full-access` bash escalation surfaces an `approval` frame (with host-folded tool-call detail), replays on reconnect, and settles from `/approval` — `allowed-once` runs the command, `rejected`/`cancelled` do not; the exclusive claim (a `purpose=draft`-only stream never claims) and the `answer=0` notify-only posture (notified, but not settleable) |
| `tests/sessions.spec.ts` | create by `path` (new and already-known workspace), create by `workspaceId`, create-argument bounds, workspace rename/conflict/blank/unknown, session rename/archive/unknown, the archived run refusal (409 on `/send` + `/sessions/resume`, read-only `/turns` still serves) and unarchive |
| `tests/session.spec.ts` | the read-only session report over the `sessionQuery` seam: live stats/token usage/model selection, 404 unknown (never created or resumed), 400 repeated `sessionId`, default target |
| `tests/cold-sessions.spec.ts` | the persisted-only roster: a session from a previous boot (two hosts sharing one `dshHome`) is listed cold with its durable title and observed by the report's cold arm; the cold write paths: `/send` naming a cold id resumes it on demand and lands the prompt, `/sessions/resume` brings a cold id live; cold outbox `messageId` resolution replays the detached surface without resuming; direct numeric-turn item reads on a cold session still report `live: false` afterward |
| `tests/details.spec.ts` | the optional single-item inspector's read side: baseline `/turns` remains summary-only while `/details/item` serves one reasoning block, logical tool invocation, or orphan result with exact arguments, result content, durable `write`/`edit` applied fragments, and complete parts; malformed/repeated queries, unknown turns/items, retired pagination parameters/routes, and missing auth |
| `tests/fork.spec.ts` | branching a completed-turn prefix through the `sessionController` seam: the `/turns` `endSeq` anchor, the route's parent identity and the child's inherited prefix, the omitted-`atSeq` fallback, and the failure taxonomy (unknown source, bad argument, open-turn anchor) |
| `tests/attachments.spec.ts` | the path-based attachment seam through the real `ctx.attachments` store: image sniffing reaching the provider as an image block, a generic file projected to handle text, an attachment-only prompt, and the validation/count/byte-cap statuses |
| `tests/routes.spec.ts` | the composer-draft push (frame to the `purpose=draft` stream, 409 with only an Emacs client), the outbox `messageId` deposit (host-side current-surface turn resolution, 404 unknown), `/context` (204 before any sample, 200 after a turn, SSE `context` frame), and target-less `/send` resolution (409 with no session anywhere; an archived session is skipped even while its agent is still live) |
| `tests/queue.spec.ts` | the `/send` `mode` field (400 for an unknown value, so a typo never degrades a steer into a queued send; `steer` accepted); `GET /sessions/queue` counts off a live agent (a follow-up parked in `next-turn`, a steer in `next-step`), zeros for an unknown or absent id; `GET /prompts` pending items in action order with durable ids, `position`, `textOnly`, and no attachment bytes; `POST /sessions/queue` steering/removing one exact occurrence (two identical texts are separately addressable) with 400/409 for malformed and stale requests; the `queue-changed` frame carrying counts only |
| `tests/models.spec.ts` | mock-LLM fidelity: advertised modalities behind the image-support precheck (text-only model → 400 `MODEL_DOES_NOT_SUPPORT_IMAGES`; the default stays image-capable), fragmented `tool-call-delta` argument assembly, and a model error ending the turn with reason `error` |
| `tests/turns-incremental.spec.ts` | the `/turns` epoch contract incremental DSH-View filling relies on: a running turn grows segment by segment under a stable epoch, the inclusive `since` fetch re-sends the boundary turn in full, and a stale epoch forces the full-list fallback |
| `tests/turn-activity.spec.ts` | the turn-activity fold behind DSH-View process lines: `tool/call` → `tool/result` pairing plus a one-line summary per reasoning block (summary-only — the later reasoning paragraphs stay host-side), the debounced `activity-changed` frame, and the live activity-only record (`segments: []`) for a first step with no text, with or without reasoning |
| `tests/live-reasoning.spec.ts` | the process-local in-flight reasoning path: `/turns` carries one summary-only transient thinking entry (opaque `inFlightId`, no `seq`, later reasoning paragraphs absent), `/details/item?inFlightId=&ord=` serves the retained prefix on explicit bearer-authenticated request and grows it after a test-released batch, and settlement replaces the transient entry with exactly one committed summary while the old transient selector resolves to the canonical committed item; unknown/wrong-turn/empty-ordinal/combined-selector statuses |
| `tests/plan-goal.spec.ts` | plan mode and the goal lifecycle over the mutation seams: POST `/plan-mode` through the preset's entry-local `planMode` controller (the report's live `plan` section follows), the `/goal/*` lifecycle (create, edit with the round cap, pause, resume, clear) with its CAS and `GOAL_NOT_FOUND` failure semantics, and the 400 validation of the set body and the `active` flag |
| `tests/changes.spec.ts` | the changed-files fold behind the DSH-View footer on a scratch workspace: a real `write` + `edit` turn is attributed to its turn in `GET /turns`, deduped by path with the first operation preserved, and the incremental suffix carries the same attribution |
| `tests/compact.spec.ts` | user-triggered compaction through the live slash-command registry (`ctx.commands.execute(agent, '/compact', …)`): the empty-session no-op (200 carrying the harness's own text, with no `compaction` frame), a real compaction's 200 text plus `compaction` SSE frames carrying `sourceCommandId` and the summary's reclaimed token count, the end frame observed before the 200 resolves, and the summarizer's auxiliary `purpose: 'compaction'` call |
| `tests/working-directory.spec.ts` | the effective working directory behind every reported session directory: the fixture's mock-host plugin calls the harness's `ctx.workingDirectory.set` Host operation (the plain web profile mounts no model tool that moves the directory), and the committed directory-move event — `working-directory/change` on the compatibility target, `workspace-root/change` on master — reaches `GET /turns` (which attributes no file to the move), the `/session` report, and the `/sessions` roster — the header keeps only the original project |
| `dsh-bridge-it.el` | the live-Emacs seats of the ask-user path (submit and decline), `C-c C-a` attachment staging plus send-time tag stripping, DSH-Describe rendering live host statistics, turn branching, incremental DSH-View filling (in-place segment append with a surviving marker, first-reply tailing, and the newer-turn rebuild), live turn-activity streaming plus the buffer-local toggle, the in-progress reasoning line and its snapshot inspector (RET sees only the retained prefix, `g` grows it, settlement promotes the selector), stopping a hung turn through `/sessions/stop` (the turn closes `aborted` and a second stop is a no-op), SSE reconnect resilience across a same-port fixture restart, the DSH-Sessions list over live data, outbox receive + ack draining, cold-session resume driven from Emacs, the plan/goal commands driven from a live DSH-Prompt buffer (create on a goal-less session, edit with the round cap, pause, resume, toggle, clear, and the no-goal refusal, with the host report, the header cell, the menu item, and the command's message checked at each step), the plan-mode toggle, an out-of-band goal mutation reaching the caches over the SSE frames alone, and the live prompt-history queue (`M-p` from the draft reaches the steering-first prelude, `C-c C-w` withdraws one exact item and keeps its text as the draft, `C-c C-t` steers the next, and the host's `/prompts` pending list proves both mutations) |

`tests/cold-sessions.spec.ts` boots a second host against a persisted
`dshHome` (the launcher's `dshHome` option) to cover the cold roster; the
describe route's cold arm is exercised there too.

## Mock Host operation

`integration/mock-host/index.js` plays the Host for the one directory operation
the plain web profile no longer reaches from a model turn: `POST
/mock-host/working-directory` (`{sessionId, path}`) calls the harness's own
`ctx.workingDirectory.set(agent, path)` — the SDK `setWorkingDirectory` seam —
so the session log gains the real directory-move event that host generation
records (`working-directory/change` on the compatibility release,
`workspace-root/change` on master). It is bearer-guarded like the mock-LLM
routes and answers 404 when the session is not live and 501 when the harness
exposes no `workingDirectory` service.

## Mock LLM

`integration/mock-llm/index.js` plugs a scripted adapter into `ctx.llm` for the
`mock` provider. It advertises `mock-model` / `mock-model-pro` (image-capable)
and `mock-model-text` (text-only) with real `inputModalities` metadata and a
128k context window, so the bridge's image-support precheck and the
context-occupancy projection have genuine values to read. It keeps a script
queue consumed one entry per **main-turn** call (a `GenerateOptions` with no
`purpose`), and answers auxiliary calls (`session-title`, `compaction`) with a
canned reply without touching the queue. Control routes on the same loopback
webserver are guarded by the **same bearer token** as the bridge routes (read
lazily per request from `$DSH_HOME/dsh-bridge-token`):

- `POST /mock-llm/script` — replace the queue (`{script: [...]}`).
- `POST /mock-llm/push` — append entries.
- `GET  /mock-llm/requests` — every `GenerateOptions` recorded (with `purpose`).
- `POST /mock-llm/reset` — clear queue, recording, and pause gates.
- `POST /mock-llm/release` — release one named pause gate (`{key}`), even
  if no stream is waiting on it yet.

Entry kinds: `{kind:'text', text, delayMs?}`, `{kind:'tool-call', name,
arguments, text?, fragmentArgs?}` (`fragmentArgs: true` splits the arguments
JSON across several `tool-call-delta` chunks, the way real providers fragment
them), `{kind:'reasoning', text, toolCall?:{name, arguments}, pauses?}` (a reasoning
block, optionally followed by one tool call; this is what the bridge folds into
a one-line thinking summary).  `pauses: [{after: CHARACTER-COUNT, key}]` holds
the stream after that many characters until `POST /mock-llm/release` names the
key, so tests can inspect an attempt at a deterministic mid-stream prefix
without a wall-clock race; the wait aborts with the attempt.  The remaining
kinds are `{kind:'hang'}` and `{kind:'error', message}` (the adapter throws;
the turn ends with reason `error`).

## Failure bounds

Loopback only; no third-party service. The mock's bearer-gated control routes
mean nothing else on loopback can rewrite the mock mid-test. The residual
exposure is any process that can read `$DSH_HOME/dsh-bridge-token` on the same
host — the same trust boundary the bridge itself documents. Temp `DSH_HOME`
directories go to the OS temp dir and are removed when the fixture exits —
but only when the launcher created them: a caller-supplied home (the launch
library's `dshHome` option, the cold-resume reuse case) belongs to the caller.

## Adding a scenario

Add a `scenarios/<name>.json` with `mockScript` (the model's reply queue) and
`steps` (the human flow). Only the interactive runner consumes these files:
it pushes `mockScript` to the mock and drives `steps`, recording annotations.
The automated vitest suites do not read `scenarios/`; they script the mock
inline over `POST /mock-llm/script`.
