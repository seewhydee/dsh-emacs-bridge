# dsh-emacs — project plan

A two-way bridge between an Emacs session and a running DeepSeek Harness (`dsh
web`) session. The DSH text window is small and typing-poor; Emacs is a full
editor but lacks DSH's live agent. The bridge moves text in both directions
over loopback HTTP without window-switching and copy-paste.

Usage is documented in [README.md](README.md); the architecture rules and the
harness seams the plugin depends on are in [AGENTS.md](AGENTS.md). This file
is forward-looking: settled decisions, candidates, and non-goals. The harness
is pre-release with no compatibility promise; the current compatibility target
and its temporary accommodations are recorded below, and AGENTS.md owns the
re-verification protocol.

## Names

| Layer | Name |
|---|---|
| Repo / working tree | `dsh-emacs-bridge` |
| DSH plugin (npm package) | `dsh-emacs-bridge` (unscoped — `@deepseek-ai/` is reserved) |
| DSH plugin (Cordis id) | `dsh-bridge` |
| Emacs feature / file | `dsh-bridge.el` → feature `dsh-bridge`; prefix `dsh-bridge-` |

## Distribution

The DSH plugin ships through two channels from one build: the GitHub release
asset and the npm registry (`make publish` uploads the tarball `make release`
staged, so both hold the same bytes). The Emacs package is not published
separately — it rides inside the plugin tarball and is installed from the
Plugins-page card. MELPA/ELPA publication is a non-goal: their date-based
versions fight the exact-version lockstep the two halves verify. Release steps
live in AGENTS.md.

## Compatibility target

The bridge supports exactly two DSH generations: the **latest published
release** and the **current `master`**. The release is a compatibility floor,
so an accommodation made for it is temporary by construction; every entry
below names the condition that retires it. When the target moves, audit this
list against the new release before adding anything (AGENTS.md records the
protocol).

**Target:** `dsh-v0.3.0-rc.4` (`22a53e17f6b4c38096bfa655da76c46f2f9887b3`,
released 2026-12-17), checked out and built in `../deepseek-harness-release`.
`master` is verified alongside it at version `0.4.0-alpha.1`
(`c6539ebc8944965a06ebcc78df817f79feaea9fb`, 2026-12-23; not yet tagged).

| Accommodation | Why it exists | Retire when |
|---|---|---|
| The browser half injects and reads `uiSession.sessionStatus` (the dotted associated-service key). | `0.3.0-rc.4` registers the dotted key; `0.4.0-alpha.1` renames associated keys to `uiSession:sessionStatus` but still normalizes dotted keys on `ctx.get` / `ctx.inject` through a temporary compatibility layer. | The target release registers `uiSession:sessionStatus`. Then switch to the colon spelling and delete the dotted-key note in `src/client/index.ts`. |

Retired when the floor moved from `dsh-v0.2.3-alpha.4` to `dsh-v0.3.0-rc.4`
(the old row's "Retire when" condition was met; the release generation now
serves what the previous master did):

- The cold-session title read (`coldSessionTitle` in `index.ts`) asks only
  `sessionProjections.getProjectionsFromCache`: the exact-generation block,
  then the same face with `acceptLowerFormatVersion: true`. The
  `sessionProjectionCache` service read and its optional `cachedSnapshot` /
  `cachedPredecessorTitle` faces are gone; both supported hosts serve the
  registry face.
- The model-selection install passes only the agent context to
  `installModelSelection`. The pre-0.2.2 selection-ref shim, its
  `ModelSelectionRefLike` interface, and its cast are gone: both supported
  hosts own the selection on the Agent. The setup callbacks now pass
  `agentCtx` (the scoped setup context) as the harness itself does.
- Live projection reads use `sessionProjections.getProjections`; the
  deprecated `snapshot` alias is no longer read.
- `engines.dsh` and the `@deepseek-ai/dsh-*` peers drop the 0.2 line, the
  cordis / schemastery peers cover only the two supported host generations'
  versions, and the dev dependencies move from the 0.2.2 line to the
  published `0.3.0-rc.4` packages (cordis 4.2.1, schemastery 3.20.1).

Retired when the floor moved from `dsh-v0.2.2-rc.5` to `dsh-v0.2.3-alpha.4`
(each old row's "Retire when" condition was met; the release generation now
carries what the previous master did):

- `effectiveCwd` (the raw-log fallback) reads `workspace-root/change` alone.
  Both supported hosts apply that one event for the current directory, so a
  stored log whose only moves are legacy now reads as its header project —
  the answer the host's own projection gives. The historical folds
  (`changedFiles`, `foldTurnDetail`) keep the deprecated
  `working-directory/change` arm: stored logs can still contain it, and they
  resolve recorded calls against the directory in effect at each call.
- The browser half reads the pending-interaction table from the
  `uiSession.sessionStatus` service alone; the `uiSession` field fallback and
  its injection are gone.
- The cold-session surface fold imports `foldSurface` from
  `@deepseek-ai/dsh-session-store` directly (an ordinary peer); the namespace
  probe, the dynamic import, and the optional-peer meta are gone.
- The model catalog RPC calls `models/catalog` alone; the
  `session/modelCatalog` fallback and its cached method name are gone.

No other release-specific accommodations are in the tree. The
connection-auth route field, in-process RPC, client slot shape, settings op
type, and client module-table wrapper were re-audited against
`0.3.0-rc.4` and `0.4.0-alpha.1`: they use APIs both generations have, or
fields they ignore. The master delta spans the harness's
`docs/upgrade-guide/` directories `v0.2.3-alpha.4/` through
`v0.4.0-alpha.1/`, and each item was checked against the surfaces the bridge
uses. The `v0.2.3-alpha.4/` items were checked when the floor moved there:

- `session-state-map` and `projection-cache-cached-snapshot-options` — the
  cold-title read's cache-face accommodation, retired with the floor move
  above; both supported hosts now serve `getProjectionsFromCache`.
- `session-projection-publication` — the `onChanged` feed now publishes once
  per driven event and once for a unit's first comparison; the bridge's frames
  are idempotent or deduped (plan by serialized value), so it needs no arm.
- `session-projection-stopped-units` — `ProjectionSnapshot` gained `meta` and
  `error`, and a stopped unit no longer throws; the bridge reads `values` only.
- `exec-host-rename` — `workspace-root/change`'s `data.environment` became
  `data.host` and the `workingDirectoryEnvironment` / `toolEnvironment`
  projections were renamed; the bridge reads neither (only
  `workingDirectory`).
- `working-directory-context-plugin` — the `Current working directory` line
  moved to a new plugin the shipped bundles mount; the bridge reads the
  projection, never the prompt.
- `unrecorded-session-preset` — a session without a recorded preset records
  one at its first Web turn; the bridge composes through
  `agentPresets.resolve` / `mount` and never calls `agentPresets/select`.
- `agent-creation-registry` and `declarative-agent-config` — the bridge
  already creates and resumes through `ctx.agents`, and the integration
  overlay declares no `agents:` row.

Skipped because the bridge uses none of their surfaces:
`session-data-service-binding`, `session-panel-activities-api`,
`subagent-continuable-provider`, `forge-tool-missing-failure`,
`forge-viewer-list-queries`, `pi-ai-1-9-model-catalog` (model ids only; the
catalog is proxied verbatim), `deepseek-chat-import-bundle-retired`,
`exec-host-ssh-bootstrap-settings`, `exec-host-ssh-node-runtime`,
`ptc-bootstrap-protocol`, `app-cast-frame-rate`, `cua-macos-window-watches`,
`cua-windows-user-active`.

The `v0.3.0-alpha.1/` through `v0.3.0-rc.3/` items checked against the
bridge's surfaces:

- `agent-testing-register`, `chat-session-stats`, `chat-tools`,
  `computer-use-skill`, `cua-default-enabled`, `cua-native-cleanup`,
  `pi-ai-1-10-model-catalog`, `pi-image-dimensions`,
  `session-persistence-fork-continuation`, `client-ui-rewind-removed`,
  `cua-bundle-retired`, `workflow-ralph-removal` — skipped: the bridge uses
  none of those surfaces. The browser half imports Chat for its slot types
  only and reads `uiSession.sessionStatus`, never `ChatSnapshot.legacy`; the
  model catalog is proxied verbatim; and the bridge never calls
  `SessionPersistence.create` with `parentSource`.
- `session-fork-origin-removed`, `session-fork-stored-cut` — used through
  `sessionController.fork`: the route sends only `{ sessionId, atSeq }`,
  never `origin`, and already maps `session/fork-unavailable` to 409. Its
  completed-turn anchor check reads the stored log for a cold source, so a
  stored crash closer is not inherited and an in-memory closer is not an
  anchor; the route's contract is an existing `turn/end`.
- `session-history-events` — skipped: the bridge reads stored logs through
  `sessionPersistence` handles, never the removed `session/page` Remote.
- `exec-host-allowed-hosts`, `exec-host-policy-rename`, `exec-host-workspaces`
  — skipped: the bridge reads only the `workingDirectory` projection and
  `workspace-root/change`'s directory; it calls no execution-host service, and
  the rc.3 optional host argument to `workingDirectory.set` plus the event's
  `host` field are ignored. The integration working-directory and workspace
  specs pass.

The `v0.3.0-rc.4/` and `v0.4.0-alpha.1/` items checked against the bridge's
surfaces:

- `agent-factory-start` — the bridge creates only empty sessions
  (`ctx.agents.create` with `sessionId` and header metadata; no seed,
  inherited history, or `parentSource`) and resumes persisted ones through
  `ctx.agents.resume({ resumeSessionId, ... })`; both registry methods remain,
  and the bridge registers no factory.
- `agent-request-finish-event` — skipped: the bridge reads
  `agent/assistant-stream` for live activity, never `agent/request-error`.
- `compaction-basic-retain-keys`, `compaction-summary-output-room` — skipped:
  the bridge configures no compaction and reads only compaction/summary
  events and surface structure, never the checkpoint text or the retired keys.
- `session-persistence-deletion-members` — skipped: the bridge consumes
  `SessionPersistence` reads and never subclasses the backend.
- `credentials-required-at-startup`, `ssh-connect-timeout`, `cua-*`,
  `forge-worktree-split`, `subagent-results`, `tool-registry-selector` —
  skipped: none of their surfaces is used.
- `session-directory-readers` — skipped by the client code; its removed
  `@deepseek-ai/dsh-api-session-controller/client/directories` entry was
  dropped from the replicated `INLINE_SAFE` preset. The bridge never imported
  that module, so the replica also remains valid for `0.3.0-rc.4`.
- `auxiliary-models` — skipped: the bridge reads titles from the persisted
  projection/log fold and renames through `sessionTitle.rename`, consumes no
  title-model provider hooks, and proxies the model catalog verbatim.
- `cordis-associate-colon` — the client half's dotted
  `uiSession.sessionStatus` key is the release floor's spelling (see the
  accommodation table); the newer runtime normalizes it, and the bridge uses
  no other associated service key. Its `remote.*` and
  `connection.authentication` forms do not appear in the bridge.
- `new-file-preview-removal`, `pi-ai-1-11-model-catalog` — skipped: the
  browser half has no sidebar preview configuration, and model ids are
  proxied verbatim.

The client half tracks the harness's browser generation: the shell and its
bundles run on React 19, so the client dev dependencies are React 19 and
`@types/react` 19 (host code does not import React), and both supported
generations' client declarations compile against those types. `ui-slots`,
`ui-primitives`, and `ui-dockkit` are dynamic plugin packages whose `/client`
subpath is the repository's recommended spelling, but the published root keeps
the same declarations and the module-table entry, so the bridge keeps its
package-root imports. The replicated client build preset follows the harness
preset (a `<row>/client` import leaves the module table rather than being
inlined); `0.3.0-alpha.1` added
`@deepseek-ai/dsh-session-reference/grammar` to `INLINE_SAFE` and the replica
carries it. The replica matches `0.4.0-alpha.1`, which removed the
`@deepseek-ai/dsh-api-session-controller/client/directories` entry from
`INLINE_SAFE`; the bridge imports none of that dropped module.
The `side` session origin is filtered from the roster and the
default-target fallback like a subagent child, while an explicit id still
resolves (a side conversation has no parent ownership). The host's
plugin-compatibility gate reads `engines.dsh`, else the `@deepseek-ai/dsh-*`
peers, with prereleases participating; the declared
`^0.3.0-rc.4 || ^0.4.0-alpha.1` accepts both supported lines, where the
previous `^0.2.3-alpha.4 || ^0.3.0-rc.4` range refused master's 0.4 line.

The `engines.dsh` range is the declared install floor, not a tested matrix;
the peer ranges declare module-resolution needs and carry the same two lines.
This section is what has been verified.

**Verification** for the target and for master: `make build && make test`, then
the integration suite against each checkout (`make integration-test` with
`DSH_BRIDGE_DSH_COMMAND` and `DSH_BRIDGE_FIXTURE_CWD` pointing at it; see
`integration/README.md`).

Last verified 2026-12-23: `0.3.0-rc.4` and `0.4.0-alpha.1` both green —
integration Vitest 87/87 and the batch ERT 22/22 against each, `make build &&
make test` (Vitest 510/510, ERT 761/761), and a host/client typecheck against
both trees' declarations. The packed-tarball profile install was not re-run in
that pass (the `dsh-session-store` peer is now required and statically
imported, so the acceptance walk's `dsh plugin add` on a clean profile is the
check that still owes a run before publishing).

## Multi-buffer DSH-View and DSH-Prompt buffers (implemented)

DSH-View acquisition follows `dsh-bridge-view-buffer-policy`: an existing view
of the target session is always reused.  `single` retargets the shared
`*dsh-bridge-output*` buffer, `per-session` retains one session-named view per
session, and `reuse-idle` (the default) reuses a parked view only — hidden on
every frame, not following, not waiting, and showing a session with no pending
question or approval — creating a session-named view when none is parked.
Active or visible views are never retargeted.  A prefix argument on fetch
prompts for a session (defaulting to the current session's title) and acquires
a dedicated view for it: an existing target view is reused, a shared view is
promoted, and a parked view is not reused.  In DSH-Sessions, `C-u f` acts on
the row under point without another prompt.  Session-named buffers take their
label when created or retargeted; under a non-`single` policy a reused view
still carrying the shared default name is renamed to its session label, while
a user-chosen name is kept.  Later title changes never rename an existing
buffer (Message mode renames only on explicit identity changes, and ERC/rcirc
rename when the target changes).  A `sessions-changed` nudge refreshes the
roster when any view or prompt buffer is open, so their displayed session
labels stay current even with no sessions buffer.

DSH-Prompt keeps only unsent drafts precious; sent history is authoritative on
the host.  Buffer selection is by explicit binding and draft state, never by
name: a buffer already bound to the target is reused (restoring a stashed
draft before resetting the walk), otherwise any unmodified buffer with no
draft is reused, otherwise a new buffer is created and the existing draft is
left in its session-named buffer.  A draft is `buffer-modified-p` or a
non-empty stashed draft, regardless of the history index.  A prompt buffer is
either explicitly bound or unbound; an unbound buffer resolves the pinned
target only for the command being invoked.  The pin never retargets a bound
buffer, and it does not create a stored follow-pin binding.  A history walk is
one buffer-local record holding its concrete session, position, frozen
pending prelude, and stashed draft.  `M-p` fetches the history, adopts the
host-resolved session as the buffer's binding when there is something to
walk, and only then creates the walk; a walk therefore never carries a
session identity separate from the binding.  Passive pending refreshes update
caches and headers but never write a session into a buffer.  An explicitly
bound prompt buffer is named from its session label when created or
retargeted; a user-chosen name is kept.  The canonical
`*dsh-bridge-prompt*` name belongs to an unbound buffer, so a new explicit
buffer does not need to vacate it.  Only the sending buffer is reset after a
send; a target-less send always binds the sender to the host-reported
session.  Sending commands follow Message mode: `C-c C-c` sends and exits to
the view, while `C-c C-s` sends and stays in the prompt buffer.  `C-c C-b`
switches to another session's prompt buffer through the same selection path
as opening a prompt, so unsent drafts are kept.  `dsh-bridge-prompt` accepts a
prefix argument to choose a session for one call (current title as default).
Pending-queue invalidation ends walks and restores their stashed drafts.

The pre-existing two-unsent-texts case — an edited history entry while a
draft is stashed behind it — remains out of scope: the visible edit is the
active draft, and the older stash is not preserved across a destructive
reset.

## Single-item detail inspector (implemented, optional)

The optional `dsh-bridge-extras` companion adds a separate read-only inspector
rather than expandable regions in DSH-View. The baseline's provenance/splice
contract is one reason: full reasoning, arguments, result bodies, and diff text
arrive at arbitrary sizes, so putting them in the view body would turn one splice
rule into a variable-shape body the view cannot prove. Just as importantly,
DSH-View already supplies the turn's bird's-eye view. RET on an activity line
therefore inspects only that reasoning block, logical tool invocation, or orphan
result; a second turn-wide roster would duplicate the view rather than complement
it. A tool invocation is one logical item, so its arguments, visible result, and
owned file changes belong together.

The host side keeps the same split. `/turns` stays summary-only (its newest-40
turn/newest-500 entry activity window is a view stream, not an archive).
`/details/item` takes an explicit session id, concrete shown turn, and item
selector: `seq + ord` for reasoning, or a validated per-turn `callId` for a tool
or orphan result. The response carries the item's complete reasoning,
arguments, result text, and each file diff. An item whose text exceeds
`DETAIL_FULL_LOAD_BYTES` withholds every text field on the first read and
reports `totalBytes` plus `deferred: true`; the inspector asks once and either
fetches the complete item with `full=1` or leaves it unloaded. Reads never call
`resolveTarget()`, so cold and archived sessions are not resumed.

Compaction makes turn-level visibility wrong: it can shadow one assistant
message while leaving another event in the same turn current. The fold therefore
classifies the selected reasoning block, result, and call against the current
surface seq set. Log-only tool calls have their own rule: a call is visible when
a current result settles it, or while it is unsettled in an open turn. Calls
whose only results were shadowed stay hidden rather than being resurrected from
the log.

An item response carries an observation identity: the numeric surface
`replaceGeneration` and terminal log cursor. Manual refresh deliberately
re-resolves the same item at a fresh observation and never substitutes a newest
turn or a different entry.

Per-call file changes are honest about provenance. `write` and `edit` results
carry durable `meta.diffs` fragments (and `write` a recorded `operation` and
canonical `path`); `str_replace_editor` has only a call-time presentation, so it
is `none`, not an inferred applied diff. The display diff module (`detail.ts`,
the only place that imports `diff`) renders bounded, fragment-relative text;
it never fabricates absolute hunk positions or final-newline markers, and the
inspector never offers patch application from it. The baseline changed-files
footer still just visits files: its `{path, op}` identity cannot distinguish two
calls that changed the same path, so per-call diffs are reached through their
owning tool item, whose `File:` lines are themselves file buttons. Whole-turn
workspace review (`workspaceChanges`) remains a
possible separate review UI because its recorders are live-only and cannot be
replayed cold; it is not part of the item inspector.

## Inline LaTeX in DSH-View (Phases 1–6 complete)

DSH replies containing LaTeX should render as images in DSH-View without
breaking the view's incremental fill, provenance checks, or Markdown
fontification. The working proposal is `math-view-plan.md` (a local plan
file, not committed); Phase 0 selected the renderer against measured output,
not a visual smoke test.

**Selected renderer:** `mathjax-full@3.2.2` with a narrow
`base,ams,newcommand,color` package list and explicit `*Configuration.js`
imports; bundled with esbuild into a standalone CJS worker. The clean
artifact is 1,658,612 bytes (574,843 gzipped), sha256
`f5bdcd33b6343421dfadee8b1416fdd3ee0457ea61426f7d9ff9bae22f58bfd8`, and
renders in a directory with no `node_modules` and `NODE_PATH` unset. First
equation ~10 ms; 20 equations add ~36 ms; RSS ~77 MB. Its `mathjax-full`
LICENSE is Apache-2.0 and present in the package.

**Why not MathJax v4.** The `@mathjax/src@4.1.3` direct API works once inline
linebreaking is disabled, but `@mathjax/mathjax-newcm-font@4.1.3` contains no
license text and its New Computer Modern glyph data is GUST-derived while the
package claims Apache-2.0; that is an unresolved redistribution gate for a
GPL-3.0-or-later plugin. Covering the same math alphabets also costs 4.7 MB
(16 dynamic ranges) or 11.7 MB (all ranges) against v3's 1.66 MB. The v4
measurements and the exact environments it supports are recorded in the
proposal.

**Measured environment limit.** Every default display environment except
`displaymath`/`displaymath*` produces one SVG root with a numeric `viewBox`;
those two produce `merror` and are removed from the default list. Tagged
equations are full-width (root `width="100%"`, no `viewBox`, nested `<svg>`)
and are rejected to source. Per-item `TeX` and document construction isolates
macro definitions; `\tag`, `merror`, non-ASCII `\text`, and the clean-directory
fixtures were all exercised.

The Phase 1 baseline scanner and defcustoms are in place. Phase 2 adds the
source-visible span annotator in `dsh-bridge-extras`: DSH-View lazily requires
the companion at the first equation, then leaves the reply text untouched and
tags each scanned span with a `dsh-bridge-latex` property (ID, TeX, source,
display flag, renderability) and one overlay carrying the tooltip, mouse face,
and `C-c C-w` copy-source key. Pending and failed math shows its source, region
copy and search still see it, and completion later sets only the overlay's
`display`. The overlay is deliberate: `gfm-view-mode`'s font-lock treats
`display`, `keymap`, `help-echo`, and `mouse-face` as managed text properties
and strips them on refontification, so a text-property image would vanish;
overlays survive. A full re-render or buffer kill reaps the buffer's overlays
and registry entries, and source-only spans (`\tag`, over-cap) are never
registered. The earlier U+FFFC replacement was dropped for this reason and
because it lost equations from copies and raw Markdown.

**Worker and sanitizer (Phase 3).** `src/latex-render.ts` is bundled by
`scripts/build-latex-render.mjs` into the standalone CommonJS
`lib/latex-render.cjs` (about 1.67 MB; 234 bundled inputs, all of MathJax's 232
files plus the worker and protocol modules). The build runs after both tsdown
passes, from the Makefile fallback, and from `pretest`, so `make test` always
grades the real artifact. The file also serves `parentPort` when started as a
worker. Every item gets a fresh `TeX` jax and document, so macros cannot leak
between equations; `\tag` sources and empty bodies are rejected before
conversion. MathJax's SVG is re-parsed and rebuilt against a narrow allowlist
(`svg`, `defs`, `g`, `path`, `rect`, `use`, narrow `text`) with internal-only
references and validated paint, then returned with numeric root `viewBox`
geometry or a stable failure reason. Fraction and root rules (`rect`), the
empty space-glyph path, and bold/italic system-font runs are part of that
accepted vocabulary. Stretchy bars, braces, arrows, and delimiters emit a
nested `<svg>` viewport; its numeric width, height, and `viewBox` are
validated and kept while the root's size is stripped for Emacs. Request bounds
live in `src/latex-protocol.ts`, as does the response bound, which measures the
serialized JSON body (JSON escaping, ids, geometry, failures, envelope) rather
than raw SVG lengths. The build refuses a bundle that would carry another
library's license.

**Route and client (Phase 4).** `POST /dsh-bridge/latex/render` is a
session-free bearer route: pure validation in `latex-protocol.ts` refuses extra
fields, duplicate ids, more than 50 items, and over-long sources before
`latex.ts` queues anything. The adapter creates the worker on first use, runs
one batch at a time with two allowed waiters (429 beyond), applies a five-second
deadline and Node resource limits, and terminates and recreates the worker after
a timeout, crash, or malformed/oversized reply; its `ctx.effect` disposes it on
reload, and the host re-bounds the serialized reply before writing it.

The companion batches Emacs renders with a 50 ms debounce, keeps one request in
flight, deduplicates by `(tex display)` and fans out to every span that wants the
result, caps the pending queue, retries 429 within the client's eight-second
deadline, and warns once per session when the route or worker is unavailable.
Its dedicated `url-retrieve` wrapper cancels the process on timeout and settles
each batch exactly once; a 404 for the route does not mark the whole bridge
unreachable. Replies are bounded before parsing (body bytes, then per-item SVG
bytes, with duplicate result ids ignored), and successes are cached under count
and byte bounds.

**Overlay images (Phase 5).** The companion only renders when the display can
actually show SVG images; a terminal or SVG-less build keeps the source and
sends nothing. A reply is re-validated (a root SVG, the sanitized
element/attribute vocabulary, internal hrefs, no declarations, numeric
viewBox), sized from the buffer's effective default-face pixel height and the
user scale, and given an inline ascent from the viewBox geometry (display math
is centred). `currentColor` paint is replaced with the effective foreground
(buffer remapping, else the window frame's default, else black) while explicit
colours and literal text survive; `create-image` is called once and the result
is attached through the span overlay's `display`. Image specs are cached by
`(tex display em fg)` under the same count/byte bounds, and annotation and
render completion both attach a cached or fresh image. `g` rebuilds the view,
so a theme or text-scale change is picked up on the next refresh. Interactive
GUI checks for themes, scale, wide/multiline math, and non-ASCII fonts remain.

**Release verification (Phase 6).** The plugin tarball carries
`lib/latex-render.cjs` and `THIRD_PARTY_NOTICES`; `prepack` refuses a tree
without either, and `make release` additionally refuses a tarball containing
`node_modules` or declaring `mathjax-full` under `dependencies` (it is
bundled, not installed). README documents the feature, delimiters, cache and
scale settings, the source-preserving fallback, and the constructs that stay
source. The worker is still the standalone 1.67 MB bundle, so a clean profile
needs no MathJax, TeX distribution, or Node helper, and a missing or corrupt
worker yields the host's 503 and leaves the source visible with one warning.
`make build && make test` passes, and the seam suite (Vitest plus the batch
Emacs layer) passes against both the release target and master. Interactive
GUI theme/scale checks remain the only unverified item.

## Why not ACP

This project does not use ACP because the ACP unit in DSH is a
separate bridge-owned agent, whereas the aim of this bridge is to
drive the same agent the web UI is showing, in the same process.

One alternative is for Emacs to spawn `dsh --profile acp` (as
`agent-shell` already does). This is viable but gives something
different: a separate harness with its own settings, unable to resume
a session living in the web host (the JSONL store takes a cross
process write lease, and ACP rejects ids active in its own process).

Another alternative would be an ACP transport inside `dsh web`. This
would need significant and ongoing effort: the ACP would have to
attach to live sessions and serve two controllers, and the server
would need titles, plans, commands, elicitation, and queue/steer, etc.
A private `_meta` or custom-method dialect would restore it only by
forfeiting the interoperability that motivates ACP. The update
disciplines also differ: ACP pushes committed text (full reasoning
included) to its one client, while DSH-View pulls bounded snapshots
and keeps reasoning off SSE.

## New Feature Candidates

Ordered by recommended sequence, but out-of-sequence implementation is
acceptable based on user needs. Harness seams (including the
`agent/assistant-stream` publication) are verified against the compatibility
target and master (see above); the peer floor is `^0.3.0-rc.4`, widened to a
union with `^0.4.0-alpha.1` for the master generation, while the dev
dependencies are pinned to the published `0.3.0-rc.4` packages and the
matching vendor set (cordis 4.2.1, schemastery 3.20.1). The two ranges are
deliberately not in lockstep — the peers are the compatibility floor, the dev
dependencies the verified build target.
The model-selection install calls `installModelSelection(agentCtx)` alone;
the Agent owns the selection in both supported generations. Subagent
targetability is classified only by the Session header's
`origin: 'subagent'`; the host no longer exposes runtime parent
ownership, and a historical fork's `parentSession` is not a subagent
relation.

Note: a caret locks the minor, so `^0.3.0-rc.4` alone is
`>=0.3.0-rc.4 <0.4.0` and admits every 0.3 prerelease while refusing the next
minor line — which is why the master-generation bump adds `|| ^0.4.0-alpha.1`
to the DSH peers and to `engines.dsh`. The harness does not warn about a
mismatch: `evaluatePluginCompatibility` reads `engines.dsh` alone when the
manifest declares it (the DSH peers are then ignored), and otherwise makes
every `@deepseek-ai/dsh-*` peer a hard `incompatible-version` refusal at
install or enable, exemptible only per exact version.

### 1. In-flight reasoning visibility (implemented)

- **Problem** — DSH-View activity lines and the item inspector only saw
  reasoning after the step's `assistant/message` committed, so a long
  reasoning block was invisible in Emacs until it finished.
- **Shape** — the host accumulates the process-local
  `agent/assistant-stream` frames in a bounded registry (`logic.ts`), and
  an open turn's active attempt contributes summary-only thinking entries
  to `/turns` with an opaque `inFlightId` and no `seq`. RET opens the
  retained prefix through the existing `/details/item` route with
  `inFlightId + ord`; `g` and `revert-buffer` fetch a fresh snapshot, never
  a continuation. At settlement the transient entry is removed, the
  committed message's entry appears, and the old transient selector
  resolves to the canonical committed item (an interrupted message uses
  the non-whitespace-survivor ordinal mapping). Per-turn
  `activityEpoch`/`activityRevision` pairs reject out-of-order live
  snapshots, including removal when an abandoned attempt commits nothing.
  Abandoned and log-only attempts report 409, never a partial item.
- **Deliberate limits** — reasoning only: streaming tool-call proposals and
  assistant text stay out. No text on SSE; no streaming renderer, inspector
  timer, or incremental inspector insertion. DSH-View updates at most twice
  per block (first summary, first-line completion) and otherwise on manual
  refresh. The host retains 1 MiB per active attempt, one active attempt per
  session, 8 session records (LRU), 8 metadata-only handoffs per session,
  and reports per-block truncation.
- **Acceptance** — the integration suites hold a mock attempt mid-stream:
  a followed DSH-View shows the in-progress line, RET loads only the current
  snapshot, further output does not mutate the inspector until `g`, and
  settlement leaves exactly one committed line and promotes the inspector.
- **Out of scope** — raw `assistant/attempt` history, live non-reasoning
  chunks, and live state for cold/archived sessions (they stay
  committed-only and non-resuming).

### 2. Permission mode (display only, implemented)

Show the effective sandbox mode (`read-only` / `workspace-write` /
`danger-full-access`) and approval policy (`ask` / `never` — note `never`
auto-*rejects*; it is not auto-approve) in the header and `describe-session`.
Read the `permissions` projection, which is wire-visible and display-ready
(a select control, `{options, currentValue}`), so it works live *and* cold.
The `sandboxMode` projection is host-only: it never appears in observation
snapshots, and `sessionProjections.stateOf` needs a live Session — treat it
as a live-only refinement, not the primary source.

Mutation from Emacs is deferred: it is a privilege-escalation surface behind
the same local token file, and the web UI gates full access behind an explicit
risk acknowledgement. See [Deferred](#deferred).  Answering an on-demand
`approval/request` (a one-shot sandbox escalation or hook-gated tool ask) is
a separate, implemented feature.

### 3. Queue visibility and queued-item management (implemented)

- **Problem** — a prompt sent from Emacs while a turn runs is queued
  host-side and invisible in Emacs; there is no way to retract, edit, or
  steer it.
- **Shape** — the prompt history is the queue surface, not a new buffer.
  `GET /prompt` resolves one prompt by durable message id (or its neighbour)
  against the live agent's pending items (action order: steering first, then
  queued FIFO) plus committed prompts, returning only that prompt's text and
  metadata. Emacs stores no prompt list or text cache: a walk holds its
  selected id, and navigation fetches the next view. The header marks a
  pending entry `queued`/`steering` and shows the session's cached totals.
  `C-c C-t` steers the shown queued item; `C-c C-w` withdraws a pending
  item and keeps its text as a draft, so withdraw → edit → send is the
  editing path. `C-c C-c` refuses to send a second copy while a pending
  entry is shown.
- **Host** — `POST /sessions/queue` proxies `sessionController.updateQueue`
  for exact-item `steer`/`remove` (the web QueueDock seam; no `edit` action),
  and an `inbox` projection listener emits a counts-only `queue-changed`
  frame. Prompt text and attachment details never travel on SSE. The DSH-View
  and DSH-Sessions headers are deliberately unchanged.
- **Deliberate limits** — no ordered queue list, no atomic in-place edit, no
  attachment names or thumbnails (an attachment-only pending prompt appears
  as an empty history entry, with no special header marker), and the counts
  are advisory while a frozen walk is showing an entry that may have changed
  elsewhere (a mutation resolves it through the host's 409).
- **Interaction to settle** — after a stop, a previously queued prompt starts
  a new turn immediately (`cancel` uses `keepInbox: true`), which can make a
  stop look ineffective; the stop confirmation now warns when that is about
  to happen. That behavior is unchanged.

### 4. Ratings/Feedback

- **Seam** — `ctx.messageFeedback` (`list`/`put`/`delete`; also the Remotes
  `messageFeedback/list|put|delete`). Log-only, cold-readable, optimistic
  concurrency via `ifVersion` (`null` = require-absent); the target must be a
  finalized assistant `messageId`. Ratings are `positive`/`negative` plus an
  optional note.
- **Target** — one rating per turn, addressed to the turn's closing
  assistant `messageId`; rendered in DSH-View and the transcript.
- **Web parity** — the web UI renders the action strip on *every* turn's
  closing message (always visible on the latest turn, hover-revealed
  otherwise); only *branch* is disabled for non-latest turns. Emacs has no
  hover, so rating the shown turn is the faithful equivalent; narrowing to the
  latest turn would make ratings unavailable while browsing.

### 5. `/emacs edit` flow

Open a file (and line) from DSH in Emacs. The harness `open-in-app` catalog
ships VS Code, Zed, Sublime, Xcode… but **no Emacs target**, and the flow is
plain HTTP routes (`GET /open-in-app/apps`, `POST /open-in-app/open {app,
path}`), so either add an Emacs entry there/upstream or implement the
bridge-side route (`POST /dsh-bridge/open`, spawning `emacsclient` with
`server-name` respected).

Registering `/emacs` itself goes through `ctx.get('commands')` (optional —
tolerate `undefined`): `register({name, description, input?, recordInput?,
handler})`, where `name` carries **no slash** and must match
`/^[a-z][a-z0-9_-]*$/`; the handler receives `{commandId, agent, rawInput,
attachments, signal}` and returns `{kind:'success', text?} |
{kind:'error', text}`. Convenience, not core; keep it parked behind the
candidates above.

### 6. Cross-session search

- **Route** — `GET /dsh-bridge/search?q=`: full-text over live sessions plus
  cold logs read via `sessionPersistence.open(id, 'read')` (never resuming).
  Cold logs are read whole, so bound the cost: a `sessionId` scope parameter
  or a most-recent-N cap, with truncation reported.
- **UX** — an occur/grep-style results buffer; `RET` jumps to that session's
  transcript at the matching turn.

### 7. Transcript buffer

A continuous, read-only rendering of a whole session (`/prompt` + `/turns`
already carry the data), with turn separators and the existing follow/refresh
machinery. This is the natural home for the turn actions below; no new host
seam required.

### 8. Deadline-aware ask-user questions

- **Seam** — 0.2.0-rc.2 lets `tool-ask-user` run in `mode: 'timed'`: the ask
  carries `wait: {callId, timed: true}`, the client's countdown decides the
  first settlement, and the deadline continues the turn with
  `{pending: true, callId}`. A late answer arrives as a steered
  `user-question-reply` message that closes the question and records its
  answers, and the `userQuestions` projection exposes the still-answerable
  (`open`) and settled calls to every client.
- **What works today** — the bridge's answerer settles from the request
  signal, so the turn is released on time, and the default profile never
  enters this path (`mode` defaults to `legacy`).
- **Gap to settle** — the bridge answers from its own pending entry and
  banners the question resolved on abort, so after a deadline it neither
  shows the remaining wait nor offers the still-`open` call that the
  projection now reports. Decide whether Emacs surfaces the countdown, or
  re-derives answerable questions from `userQuestions` so a late answer can
  still come from Emacs. Opt-in and rare, so lowest priority.
