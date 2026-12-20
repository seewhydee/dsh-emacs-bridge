# AGENTS.md

`dsh-emacs-bridge` is a two-way bridge between GNU Emacs and a running DeepSeek Harness (DSH) session, over loopback HTTP + SSE. Key design principles: (i) let DSH shoulder onerous model-wrangling like streaming chain-of-thought; (ii) offer a DSH controller that fits Emacs UX conventions, not just remaking the DSH web interface inside Emacs.

## Repository layout

- `dsh-plugin/` — the DSH plugin (npm package `dsh-emacs-bridge`, Cordis id `dsh-bridge`).
  - `src/index.ts` — host plugin: thin route wiring only.
  - `src/logic.ts`, `src/outbox.ts`, `src/session-report.ts`, `src/detail-query.ts`, `src/emacs-logic.ts` — pure, dependency-free logic (no Cordis/dsh runtime imports).
  - `src/http.ts`, `src/attachments.ts`, `src/emacs.ts`, `src/errors.ts` — host runtime adapters and errors.
  - `src/detail.ts` — bounded display diffing for the optional detail inspector; it carries the `diff` runtime dependency and is imported by `index.ts`, never by `logic.ts`.
  - `src/latex-protocol.ts` — shared LaTeX wire types, `MAX_LATEX_*` bounds, and the serialized-response bound both the worker and the host apply.
  - `src/latex-render.ts` — worker-only MathJax conversion and SVG sanitizer; bundled separately as `lib/latex-render.cjs`, never imported by the host entry.
  - `src/latex.ts` — host-side lazy worker adapter: one active batch plus two waiters, deadline/crash restart, and effect disposal.
  - `src/client/` — browser client half ("Send to Emacs" action, draft push, SSE-driven panel dismissal, Plugins-page Emacs-install card).
  - `tests/` — Vitest specs for the pure modules.
  - `scripts/stage-emacs.mjs` — stages the versioned multi-file Emacs package leaf for both `pnpm build` and `prepack`; `scripts/prepack.mjs` owns the release assertions.
  - `scripts/build-latex-render.mjs` — esbuild-bundles `src/latex-render.ts` (MathJax inlined) to CJS `lib/latex-render.cjs`; it must run after both tsdown passes because tsdown cleans `lib/`, and `pretest` runs it for artifact tests.
  - `tsdown.config.ts` / `tsdown.client.config.ts` — host build → ESM `lib/index.js`; browser build → CJS `lib/client.js`.
- `emacs/`
  - `dsh-bridge.el` — the baseline Emacs library (feature `dsh-bridge`, prefix `dsh-bridge-`, internal `dsh-bridge--`), self-contained over the loopback interface.
  - `dsh-bridge-extras.el` — the optional companion inspector and LaTeX span annotator (feature `dsh-bridge-extras`; its symbols share the baseline's `dsh-bridge-` / `dsh-bridge--` prefixes, with `inspector-` and `latex-` subsystem tags); it requires the baseline, and the baseline requires it only lazily, at the first LaTeX span.
  - `dsh-bridge-pkg.el.template` — the one package descriptor template; both the Node-free Makefile and the staging helper substitute the core header's version.
  - `dsh-bridge-tests.el`, `dsh-bridge-extras-tests.el` — ERT tests.
- `integration/` — seam harness: boots the real plugin against a live DSH host with a mock LLM.
- `Makefile`, `README.md` (user-facing install/usage/permissions), `PLAN.md` (design notes), `COPYING` (GPL-3.0).

Documentation pointers, kept current by policy:

- The `/dsh-bridge/*` route inventory lives in the header comment of `dsh-plugin/src/index.ts` — update it when routes change.
- SSE frame payloads are documented in doc comments on their constructors in `dsh-plugin/src/logic.ts` — update them when a frame shape changes.

## Maintaining this file

Update AGENTS.md sparingly. A new entry must pass one of these tests:

- It is a **policy or invariant** a code reader cannot easily discover (locked names, the version-bump rule, fence/auth policy, testing gates, licensing).
- It is a **cross-cutting constraint** that binds changes beyond the one at hand ("no route binds beyond loopback", "`logic.ts` imports no runtime", "every contribution is an effect").
- It is a **pointer** to where a contract is authoritatively documented (the route inventory in `index.ts`, the SSE frames in `logic.ts`).

Do not add an entry merely to document some change you just made. Behavior descriptions and implementation details belong in the code and its comments, in README.md (high-profile user-facing behavior), or in PLAN.md (design rationale), not here. A useful gut check: would an agent working on an *unrelated* part of the project go wrong without knowing this? If not, omit it.

## Names

| Layer | Name |
|---|---|
| npm package | `dsh-emacs-bridge` (unscoped) |
| Cordis id (plugin row / HMR target) | `dsh-bridge` |
| Emacs feature / file | `dsh-bridge` / `dsh-bridge.el`; prefix `dsh-bridge-` (optional companion: `dsh-bridge-extras` / `dsh-bridge-extras.el`; same `dsh-bridge-` / `dsh-bridge--` prefixes, with `inspector-` and `latex-` subsystem tags) |

These names appear across README, Makefile, `package.json`, `cordis.patch.yml`, both source trees, and the `/status` identity route. Renaming one means updating every reference together.

The Cordis id is never an install name: every install surface (the CLI and the Plugins-page dialog) reads a bare token as an npm package name, and `dsh-bridge` on npm is an unrelated third-party plugin. `dsh-emacs-bridge` is the only bare-name install spec.

## Commands

```sh
make build     # build the plugin → dsh-plugin/lib/index.js + lib/client.js + lib/latex-render.cjs
make package   # stage dsh-bridge-<version>.tar (pure-elisp Emacs package; no Node toolchain needed)
make release   # build, then pack + stage both release artifacts in .release/ (publish per "Release procedure")
make publish   # upload the staged plugin tarball to npm (refuses unless HEAD is the release tag)
make test      # strict TypeScript check; pnpm test; ERT; descriptor/no-eager-load/autoload checks
make integration-test   # seam harness in integration/
make clean     # remove .package/, .release/, dsh-bridge-*.tar, and the packed .tgz
```

Inside `dsh-plugin/`: `pnpm install`, `pnpm build`, `pnpm typecheck`, `pnpm test`. `make build` falls back to invoking `tsdown` directly when `pnpm build` refuses a symlinked `node_modules`; preserve that fallback.

Do not do `git commit` or `git push` unless the user explicitly instructs.  In the usual workflow, after a change is made, the user and/or other agents will review before a commit is made.

## Version single source of truth

The `;; Version:` header of `emacs/dsh-bridge.el` is the source of truth. The `dsh-bridge-version` defconst in the same file and the `version` field of `dsh-plugin/package.json` must agree with it, and both `make package` and the package's `prepack` hook / staging helper (which run on every `pnpm pack` / `pnpm publish` / `npm publish` of `dsh-plugin/`, including ones that never touch the Makefile) refuse on drift. `emacs/dsh-bridge-extras.el` deliberately has no Version header: one package, one version source. Bump all three at once, in the post-release bump below — the only commit that edits the version.

The default branch carries the version of the **next** release, never the last one, so a published version appears in exactly one tree: the tagged commit's. A build from HEAD is a development build, not a release; never distribute or upload one.

A version is a plain `X.Y.Z` literal in all three places: `package.el` cannot parse a `-dev` suffix (`version-to-list` returns nil), and build-time generation would put stamping back into the shipped elisp. `README.md` names no version, so no release step edits it.

## Release procedure

Two artifacts are attached to a GitHub release — `dsh-emacs-bridge-<version>.tgz` (the plugin, via `pnpm pack`) and `dsh-bridge-<version>.tar` (the pure-elisp package) — and `make publish` uploads that same plugin tarball, byte for byte, to npm, so both channels hold one build. Both artifacts carry the same multi-file Emacs package leaf (`dsh-bridge.el`, `dsh-bridge-extras.el`, generated `dsh-bridge-pkg.el`); the plugin tarball's copy is staged by the `prepack` hook at pack time, so the artifacts cannot drift within a release; because the halves verify each other by exact version, a release always ships both. `make release` is local-only — build, pack, and stage both under `.release/` — and safe to re-run. Publishing is a separate, deliberate step:

1. Gate on `make build && make test` green, plus `make integration-test` for host-plane changes. The version already in the tree is the version being released; do not edit it.
2. `make release`.
3. `git tag v<version>` at that commit; push branch and tag. The `v<version>` convention is user-visible contract: release asset URLs embed it.
4. Publish the plugin to npm with `make publish` (refuses unless HEAD is exactly `v<version>` and the tree is clean; uploads `.release/dsh-emacs-bridge-<version>.tgz` and prints its sha256; answer the 2FA prompt). The first publish of a new package additionally preflights `npm publish --dry-run .release/dsh-emacs-bridge-<version>.tgz` and checks the file listing. The package carries no `private: true` — the tag check replaces it, and adding that field makes every publish impossible.
5. Preflight `gh auth status`, then `gh release create v<version> .release/dsh-emacs-bridge-<version>.tgz .release/dsh-bridge-<version>.tar --title "v<version>"` — the same plugin tarball the registry now holds.
6. Acceptance walk: on a clean profile, follow README's Installation end-to-end on both channels (a first install hot-applies — no `dsh web` restart): `dsh plugin --profile web add dsh-emacs-bridge@<version>`, naming the exact version because pnpm ≥ 11 holds back releases younger than a day, and the tarball URL. Then the upgrade path (a later `dsh plugin add` replaces the installed plugin; restart `dsh web`) and the Plugins-page Emacs-package card.
7. Only once the release is published and the walk passes, bump the three version copies (above) to the next patch (e.g. `0.17.0` → `0.17.1`), commit, and push — bump last.

A release carrying a breaking install or protocol change renumbers to the next minor in one ordinary commit before step 1; the minor is reserved for that meaning, and a version skipped by such a renumber is never released. Additive changes take a patch.

Releases are linear and forward-only: a fix ships as the next version from the default branch, never as a re-cut of a published release and never from a release branch.

Published releases are immutable on both channels: never edit or re-upload assets on an existing release, never re-publish an npm version — downstream installs pin the URL or the registry integrity hash — and never treat `npm unpublish` as a fix, since it burns the version number and breaks anyone who already installed it. Fixes ship as a new patch version. `.release/` is staging, not an archive: every `make release` replaces it, so reproducing a published version means checking out its tag.

## Architecture policy

### README.md

README.md is a short introduction and quickstart, not an exhaustive user manual, and never a place to document minor tweaks. Keep it factually correct. If you make an important user-facing change, consider documenting it there, but the bar for inclusion is high; if in doubt, suggest the change to the user as an optional follow-up.

### Host plugin (`dsh-plugin/src/`)

- `index.ts` is thin wiring. Keep every decision that can be pure in the pure modules listed above; they must never import the Cordis/dsh runtime, so Vitest can exercise them without booting a host.
- Required services are in the `inject` list; optional services are read with `ctx.get(...)` and must tolerate `undefined` — a profile lacking one must still boot a degraded-but-working bridge. Follow the existing pattern (minimal structural interface, cast, documented fallback). Keep the lists in sync with `src/index.ts`.
- All routes live under `/dsh-bridge`, registered once inside `ctx.effect(...)`; every contribution is an effect (`ctx.effect` / `ctx.on` / `ctx.inject`), never a bare registration.
- Bearer auth is required on every route except `/token` and `/status` (loopback peer + origin fences) and `/events` (EventSource token query parameter). Never add or loosen a fence without updating README.md's "Security Matters" section.
- The plugin's `Config` fields (`emacsCommand`, `emacsInstallTimeoutMs`) must stay `.volatile()`: the settings forms projection carries only volatile Config fields (an ordinary field never reaches the Plugins-page configure page, so the row would silently lose its form), and volatile writes apply live with no `dsh web` restart.
- Workspace display titles are unique for this bridge: both title writers (`/workspaces/rename`, `POST /sessions/create`) reject collisions with 409 and run inside `KeyedSerial.runExclusive('workspace-titles', ...)`. Do not add a workspace-title writer outside that section.
- Target resolution is host-side, last-active-by-default, with on-demand resume of cold sessions. Hidden children — subagent sessions (`origin: 'subagent'`) and side conversations (`origin: 'side'`, a newer host's `/side` fork) — stay out of the roster and the last-active/cold fallbacks, as in the host's sidebar; an explicit id still resolves, and only the subagent case is refused. Preserve the failure semantics: 404 unknown id, 409 subagent-owned / no-active-session / archived (an archived session is readable through the read-only routes but is never a run target until `POST /sessions/unarchive` restores it), 413 oversize body.
- Cold session reads use the `sessionPersistence` snapshot/handle API; cold presets and titles are folded in-repo in `logic.ts` (a cached null title is not authoritative — fall through to the log fold).
- Model catalog/selection are proxied through the host's own Typert Remote endpoints so parity with the web UI is exact.
- Fork goes through the optional `sessionController` service, deliberately not the `session/fork` Remote; `RemoteError` is duck-typed via its `isDSHRemoteError` marker, never `instanceof` (bundle boundaries).
- The changed-files fold walks the **raw log**, not the session surface (`tool/call` is log-only). `/turns` carries only `{path, op}`. Bounds live in `logic.ts` (`MAX_CHANGED_*`) and are user-visible in README.
- A session's **effective working directory** is read from the host's own `workingDirectory` session projection wherever the bridge holds a live Session (`sessionProjections.snapshot`, via `sessionCwd` in `index.ts`) or an observation (`sessionReport`); that value applies whichever directory event the running host records, so the release and master agree without version guessing. The raw-log fold `effectiveCwd` in `logic.ts` is the fallback and reads `workspace-root/change` alone, the one event every supported host applies; a present-but-null projection is authoritative and does not fall back. Every route that reports a session directory (`/turns`, `/session`, `/sessions`, mutation responses) must serve it, and the changed-files/detail folds resolve each recorded call against the directory in effect at that call, honoring both spellings (stored logs from a 0.2.2 host can still carry the deprecated `working-directory/change`). A cold roster row carries only a header, so it still serves the original project.
- Turn activity (`/turns` `activity`) carries a one-line summary per reasoning block, never the full reasoning text. An open turn's active assistant attempt contributes summary-only transient thinking entries (`inFlight`, bridge-minted `inFlightId`, `attemptId`, `revision`, no `seq`); the host accumulates them from `agent/assistant-stream` in the pure `InFlightActivityRegistry`, accepts a start only from the session's currently registered agent, and drops the active text on end/gap/turn-end/agent disposal. Per-turn `activityEpoch`/`activityRevision` pairs order these snapshots so an out-of-order response cannot restore a stale live entry. The optional detail inspector's `/details/item` route is the deliberate, explicit exception: it is read-only, bearer-authenticated, fetched only for an activity item at point, an inspector refresh, or the confirmed full-load request, and never puts detail on SSE. Changing which route serves raw reasoning, arguments, or diff text is a cross-cutting privacy decision: update README.md's "Security Matters" section and the route inventory together. Bounds live in `logic.ts` (`MAX_ACTIVITY_*`, `MAX_DETAIL_*`, `DETAIL_FULL_LOAD_BYTES`, `MAX_INFLIGHT_*`) and `detail.ts` (`MAX_DIFF_*`).
- Ask-user and approval are answered through the `user-questions/request` / `approval/request` scoped waterfalls, registered with `{ prepend: true }`; their type packages are **type-only imports, never runtime dependencies**. Emacs races the web UI and stays the deciding answerer. SSE clients are split by identity: the browser draft-push stream (`?purpose=draft`) never counts as Emacs; `?answer=0` is a notify-only Emacs that cannot settle approvals. Cancelling semantics differ per waterfall (ask-user cancel rejects the wait; approval cancel settles `'cancelled'`) — do not change either without a deliberate UX decision.
- Attachments in `POST /send` are path-based (absolute host-local paths; no bytes cross the body cap) and content-sniffed (signature, never extension). The seam is the attachments store, not the browser `fileUploads` receipt flow. Caps live in `logic.ts` (`MAX_ATTACHMENTS`, `MAX_ATTACHMENT_FILE_BYTES`) and are user-visible in README.
- LaTeX spans render through `POST /dsh-bridge/latex/render`, a session-free bearer route: `latex-protocol.ts` validates the exact request shape and `MAX_LATEX_*` caps before the lazy worker in `latex.ts` sees them; one batch runs with two allowed waiters (429 beyond), the worker is disposed by its `ctx.effect` and recreated after a timeout, crash, or protocol fault; and the 4 MiB response bound counts the serialized JSON reply (escaping, ids, geometry, failures, envelope), never raw SVG bytes. The host entry must never import `latex-render.ts`, which is bundled separately as the worker.
- The optional inspector's `/details/item` route is read-only and non-resuming: it takes an explicit session id and concrete shown turn, never `resolveTarget()`, and reads cold/archived sessions through `sessionPersistence` (cached by its opaque revision). Initial reads select one reasoning block, logical tool invocation, or current orphan result; a large item's first response carries sizes only (`deferred: true`), and `full=1` returns the complete item after the inspector's confirmation. Per-item visibility is decided in `logic.ts`, never by a turn-level shortcut: compaction can split a turn, so every reasoning block, result, and call is classified against the current surface seq set. Malformed queries are 400, unknown selectors 404, and shadowed items or subagent-owned sessions 409. A live `inFlightId` read returns only that block's retained prefix (per-block truncation reported); after settlement it resolves to the canonical committed item, translating the ordinal through the interrupted-message non-whitespace-survivor rule; abandoned and log-only attempts are 409, never a partial item. All folds, selection, visibility, size probing, and truncation decisions stay pure in `logic.ts`; query validation lives in `detail-query.ts`, and `detail.ts` only renders bounded display diffs. Detail text never travels over SSE.
- Client-side (Emacs), attachments are in-buffer `<#attachment …>` tags, recognized textually and font-locked — never via text properties.

### Client plugin (`dsh-plugin/src/client/`)

- The locale namespace is `dsh-emacs-bridge`; `zh` is the key-set source of truth and `en` must remain a complete mirror.
- The Plugins-page presence (the install card at `plugins.bundle.config` keyed `dsh-emacs-bridge`, the config field at `plugins.row.config` keyed `dsh-emacs-bridge#dsh-bridge`) calls the bearer routes through the shared token machinery in `bridge.ts`; `@deepseek-ai/dsh-client-ui-plugin-manager` is a **type-only import, never a runtime dependency**.
- The browser plugin dismisses its own ask/approval panels on the host's `*-resolved` SSE frames (pure matchers in `question-dismiss.ts` / `approval-dismiss.ts`); the `uiSession.sessionStatus` service is an optional collaborator.
- `tsdown.client.config.ts` replicates the harness's client-artifact contract (which is repo-locked and cannot run out-of-tree). Keep it in sync with the harness preset on any DSH version bump.

### Build and restart discipline

- `cordis.patch.yml` edits and client-bundle changes hot-reload; host plugin code and `package.json` changes require a `dsh web` restart.
- The harness is pre-release with no compatibility promise (pinned range in `dsh-plugin/package.json` `peerDependencies`). On any version bump, re-verify the seams listed in the integration harness (`make integration-test` is the gate).

### Compatibility target

- The development branch supports exactly two host generations: the **latest published DSH release** and the current `master`. The release tag, its commit, and every temporary accommodation made for it are recorded in PLAN.md's "Compatibility target" section; that list is authoritative.
- When the target moves, audit every entry against the new release before adding any: delete what the new target makes unnecessary, and keep a legacy arm only while stored data can still contain it. Prefer a version-agnostic host read (the host's own projection or service) over inferring a release from a log.
- A newer host enforces the plugin's declared DSH requirements at install/activation. The plugin declares `engines.dsh` (`^0.2.3-alpha.4 || ^0.3.0-rc.4`), so that range alone is the install floor and the peer ranges are not checked; keep it broad enough for both supported generations — one caret cannot span a minor line, so a master-generation bump widens it to a union and the `@deepseek-ai/dsh-*` peers carry the same two lines. `@deepseek-ai/dsh-session-store` is an ordinary peer and a static import: both supported generations ship it, since the Session split landed in the 0.2.3 release (see PLAN.md's "Compatibility target").
- The integration suite must pass against **both** the target checkout and `master` (`make integration-test` with `DSH_BRIDGE_DSH_COMMAND` and `DSH_BRIDGE_FIXTURE_CWD` pointing at each tree).

### Emacs package (`emacs/`)

- Each library is `lexical-binding: t` and self-contained over the loopback interface: no Emacs code path runs the `dsh` CLI or downloads anything. Installing the plugin is DSH's job (`dsh plugin add`), never Emacs's; Emacs only diagnoses availability — `dsh-bridge--plugin-install-state` reads the profile manifest to split "installed but not loaded" from "not installed" — and warns under the `dsh-bridge` custom group. Conversely, installing the Emacs package is the plugin's job (the Plugins-page card runs the configured `emacsCommand` in batch), and no elisp ever drives an install.
- Docstrings state the function's intention, its arguments and return value, and notable gotchas — nothing more. The code, not the docstring, is the contract: never use the docstring to narrate the implementation step by step. Tricky implementation details (why a splice is sound, why a race is safe) belong in code comments next to the code they describe.
- A session command resolves its target through the menu focus first: whenever the `dsh-bridge` dispatcher is open, its recorded focus (`dsh-bridge--focus`) wins for the session verbs, whether they are invoked through the menu or directly. Reads consult it through `dsh-bridge--focus-session` (commands that also take an optional session id read their interactive choice through `dsh-bridge--session-for-command`, which adds the prefix-argument override); mutation verbs use `dsh-bridge--confirmed-session`, which refuses the `advisory` last-active guess and a menu that names no session, so the menu cannot mutate a session the user has not confirmed by cycling or pinning. With no menu open the focus is nil and both fall back on `dsh-bridge--effective-session`: the buffer's own binding, then the pinned target, refusing with a `user-error` when neither names one. A refusal that stops a command before it acts — including declining a confirmation — is a `user-error`; a host response or a no-op is reported with `message`. Never teach `dsh-bridge--effective-session` about the focus: helpers use it directly, and any caller that can run with a menu open passes an explicit session id. `dsh-bridge-answer` deliberately adds NODEFAULT: it acts only on the buffer's own binding and refuses from a buffer that names no session, so answering always carries the context of the session that asked and a sole pending session elsewhere is never an implicit target.
- DSH-View bodies are filled incrementally by `dsh-bridge--view-fill` under a recorded provenance; any mismatch falls back to a full re-render. Do not add a splice path that cannot prove those checks, and keep terminal furniture (answer/approval notes, changed-files footer) out of the body. LaTeX spans are tagged synchronously inside `dsh-bridge--view-insert-segment`, before the segment and link properties are recorded; the source text is never changed, and all presentation lives on per-span overlays because `gfm-view-mode`'s font-lock removes `display`, `keymap`, `help-echo`, and `mouse-face` text properties on refontification. Every full re-render or buffer kill must reap the buffer's overlays and registry entries; source-only spans are tagged but never registered. Rendered images are built only from the host's sanitized SVG, sized/coloured from the buffer's effective face, and attached only through the overlay's `display`; a display that cannot show SVG keeps the source and makes no render request.
- DSH-View buffers are acquired only through `dsh-bridge--view-buffer`, so `dsh-bridge-view-buffer-policy` and its protection of visible, following, waiting, and question/approval-blocked views are never bypassed. DSH-Prompt buffer selection is by binding and draft state — modified text or a non-empty stashed draft, never by buffer name — and opening a session never discards another buffer's draft; only the sender's walk and stash are reset after a successful send. Buffer names are assigned on creation or when a buffer is retargeted to another session, not on background title updates.
- A DSH-Prompt history walk is one buffer-local record whose session is the buffer's explicit binding; a hidden shadow session id must not exist. An unbound prompt resolves the pin for a command, and starts a walk only after adopting the host-resolved session as its binding; passive refreshes never write a session into a buffer. A target-less send adopts the host-reported session as the sender's binding. The pin never retargets a bound prompt or its walk.
- DSH-Question buffer edits go through `dsh-bridge--question-edit` (read-only, undo suppressed, modified flag cleared). A state change patches the affected region, found by text property, instead of re-rendering, so a question's `detail` and any markers or overlays inside it survive; `dsh-bridge--question-render` stays the initial paint and the fallback only. A patch must re-apply the buffer's own question-id string, never the caller's — `next-single-property-change` compares with `eq`, so an equal-but-distinct string splits a block in two.
- Only the user's entry points carry `;;;###autoload` cookies: `dsh-bridge`, `dsh-bridge-list-sessions`, every `dsh-bridge-` command README tells the user to run with `M-x` (attachments, plan mode, goals, `dsh-bridge-receive`), and the companion's one `dsh-bridge-inspect-item` command. A command reached only through a DSH buffer's keymap or menu, or the Tools menu loads with the library and gets no cookie; a cookie on a private or non-command helper is a bug. Autoloading is globally visible and cannot be undone compatibly, so the set stays small.
- The baseline library never eagerly loads `dsh-bridge-extras`; otherwise the reverse dependency is the only allowed direction. Extras is loaded by its one autoloaded entry point (`dsh-bridge-inspect-item`), explicitly, or by the baseline's guarded on-demand require at the first LaTeX span; a missing or failing companion leaves the reply source unchanged. DSH-View invokes that autoload only when RET names an activity item; there is no session-only dispatcher or DSH-Sessions inspector entry point.
- The Emacs half is one package at one version, staged as a versioned multi-file leaf (`dsh-bridge.el`, `dsh-bridge-extras.el`, generated `dsh-bridge-pkg.el`). `make package` (Node-free, descriptor via `sed`) and `dsh-plugin/scripts/stage-emacs.mjs` (the plugin build/prepack path) both render the descriptor from `emacs/dsh-bridge-pkg.el.template`; `make test` compares them byte for byte. The install route consumes only an already-staged versioned leaf, never the raw source directory, and passes that leaf directory (not a file) to `package-install-file`.
- DSH-View is the turn overview; the extras inspector shows only the activity item at point in a separate read-only buffer, never a turn roster or inline detail. It never participates in `dsh-bridge--view-fill`'s provenance/splice rules, and checks every asynchronous response against the captured session, turn, item selector, observation, and request generation before rendering. Only presentation properties (`face`, `font-lock-face`) are transferred from a temporary Markdown fontification buffer.
- Requires Emacs 29.1+.

## Testing

- Pure plugin logic: Vitest (`dsh-plugin/tests/*.spec.ts`); spec `logic.ts`, `outbox.ts`, and the detail/diff folds' behavior, not `index.ts` wiring. The packaging spec exercises the staging helper in a temp tree.
- TypeScript: `pnpm typecheck` runs strict host and client programs separately because their Cordis `Context` service merges conflict; it is part of `make test`.
- Elisp: ERT (`emacs/dsh-bridge-tests.el`, `emacs/dsh-bridge-extras-tests.el`), run headless via `make test`. The fresh-process no-eager-load and generated-autoload checks are Makefile targets, deliberately separate from the ERT suites.
- The unit tests describe behavior: when you alter observable behavior, update its test in the same change.
- A change is complete when `make build && make test` passes.

There is also an integration test suite, deliberately not part of `make test`. It targets harness seams: run it (and possibly update it) alongside any host-plane change or version bump. Read `integration/README.md` for how to run it, including what to do if `dsh` is not on PATH.

## Security and failure bounds

- Loopback only: no route may bind beyond loopback, and no third-party service is contacted. Keep the peer-address + origin fences on `/token` and `/status`.
- The host runs the configured `emacsCommand` once, in batch with fixed arguments, only on an explicit user action (`POST /dsh-bridge/emacs/install`); nothing from the request body reaches the command line or the evaluated form, output capture is bounded, probe and install are serialized under one `KeyedSerial` key, and the only write outside `$DSH_HOME` is the user's Emacs package directory. The form installs the staged versioned package directory, never a request-supplied or raw source path. Nothing else in the plugin may run Emacs.
- Shared bearer token at `$DSH_HOME/dsh-bridge-token` (default `~/.dsh/dsh-bridge-token`), generated on first use with mode 0600, compared constant-time.
- HTTP request bodies are capped (currently 1 MiB, 413 on oversize).
- The DSH→Emacs outbox is bounded (`OUTBOX_DEFAULT_CAP` in `outbox.ts`), evicts the oldest, and reports overflow.

These are user-visible invariants; any change must update README.md's "Security Matters" section alongside the code.

## Licensing and hygiene

- Every source file carries the GPL-3.0-or-later header (see `COPYING`); add it to new files. `dsh-plugin/package.json` declares the same SPDX identifier, and `dsh-plugin/LICENSE` is a copy of `COPYING` because npm packs a package-local license file but never the repository root's — keep the copy in step if the license text ever changes.
- Build outputs and dependencies are gitignored (`node_modules`, `lib/`, `.package/`, `.release/`, `dsh-bridge-*.tar`, `dsh-emacs-bridge-*.tgz`, elisp artifacts, `pnpm-lock.yaml`). Keep source committed and artifacts ignored.
- The packed plugin must carry `lib/latex-render.cjs` and `THIRD_PARTY_NOTICES`, and must declare no MathJax runtime dependency (it is bundled, not installed). `prepack` and the `make release` assertions refuse a package missing either file, containing `node_modules`, or declaring `mathjax-full` under `dependencies`.

## Adjacent reference trees (not assumed)

The DSH sources may be present in a sibling directory (`../deepseek-harness/`) and Emacs sources in `../emacs-*/`; treat them as reference-only. The project must build and test standalone.
