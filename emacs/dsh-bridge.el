;;; dsh-bridge.el --- Emacs <-> DeepSeek Harness bridge -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Chong Yidong <cyd@stupidchicken.com>
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.	 See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;; Author: Chong Yidong <cyd@stupidchicken.com>
;; Version: 0.22.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, convenience

;;; Commentary:

;; This package bridges Emacs and a running DeepSeek Harness (DSH)
;; session, moving text from Emacs to DSH and back over loopback HTTP.
;; This lets you compose prompts and read DSH's replies within Emacs.

;; It requires the `dsh-emacs-bridge' plugin to be installed in your
;; DSH profile, and the versions of the plugin and this package must
;; match.  See the project's Installation instructions:
;; https://github.com/seewhydee/dsh-emacs-bridge#installation

;; The interactive entry points for the DSH-Emacs bridge are:
;;
;; `dsh-bridge' - transient dispatcher
;; `dsh-bridge-list-sessions' - browse DSH sessions
;; Consider giving one or both of these a global keybinding.
;;
;; M-x dsh-bridge opens a transient menu that prompts for the next
;; command, with the top line showing the session your next command
;; will act on.  From here, you can open a prompt buffer for the
;; session, fetch output from it, etc.
;;
;; M-x dsh-bridge-list-sessions opens a buffer with a tabulated list
;; of DSH sessions.  You can type RET to act on the session at point
;; (a dwim action that fetches, replies, etc.), f to fetch output, r
;; to compose a reply, etc.
;;
;; The DSH-View buffer shows LLM-generated text fetched from DSH.
;; From here, type r to compose a reply for the session, M-p/M-n to
;; cycle through the turn history, etc.
;;
;; From the DSH-Prompt buffer, you can type out prompts for DSH and
;; send them with C-c C-c.  Type C-c C-f to open the corresponding
;; DSH-View buffer, and M-p/M-n to cycle through the prompt history.
;;
;; For other keybindings, refer to the menu bar or elisp docs.
;; Suggestions for user interface improvements are welcome.

;;; Code:

(require 'url)
(require 'url-util)
(require 'url-parse)
(require 'subr-x)
(require 'seq)
(require 'text-property-search)
(require 'json)
(require 'transient)
(require 'button)
(require 'help-mode)

;; Loopback requests do not need keep-alive, and Emacs 31.1's
;; `url-http-find-free-connection' calls `url-http-idle-sentinel' with a nil
;; event when it reaps a closed pooled socket; the sentinel's `string-trim'
;; then signals inside a process handler (fatal in batch). Declared here so
;; the request helpers can bind it before `url-http' is loaded.
(defvar url-http-attempt-keepalives)

;;; Common utility functions/variables

(defconst dsh-bridge-version "0.22.0"
  "Version string for the DSH-Bridge package.
This should match the version reported by the running DSH plugin.")

(defun dsh-bridge--normalized-string (str)
  "Return STR if it is a non-empty string, else nil."
  (and (stringp str) (not (string-empty-p str)) str))

(defun dsh-bridge--insert (string face &optional append-newline)
  "Insert STRING carrying FACE as the `face' property.
If APPEND-NEWLINE is non-nil, append an unpropertized newline."
  (insert (propertize string 'face face))
  (if append-newline (insert "\n")))

(defun dsh-bridge--dsh-home ()
  "Return the DeepSeek Harness (DSH) home directory.
This is the directory where DSH stores all user data, and is specified
by the environment variable $DSH_HOME, falling back on ~/.dsh."
  (string-trim (or (dsh-bridge--normalized-string (getenv "DSH_HOME"))
				   "~/.dsh")))

(defun dsh-bridge--read-nonempty (prompt &optional initial)
  "Read a non-empty string, prompting with PROMPT.
This function continues prompting until a non-blank result is entered.
INITIAL, if non-nil, is the initial input."
  (let (str)
    (while (string-empty-p
	    (setq str (string-trim
		       (read-string (concat prompt ": ") initial))))
      (message "A non-empty input is required."))
    str))

(defun dsh-bridge--find-by-id (id alists)
  "Return the first alist in ALISTS with `id' equal to ID."
  (seq-find (lambda (s) (equal (alist-get 'id s) id)) alists))

(defun dsh-bridge--get-buffers (mode)
  "Return a list of buffers with major mode derived from MODE."
  (seq-filter (lambda (buffer)
		(with-current-buffer buffer (derived-mode-p mode)))
	      (buffer-list)))

;;; Customize options

(defgroup dsh-bridge nil
  "Connect Emacs to a DeepSeek Harness session."
  :group 'tools)

(defcustom dsh-bridge-url "http://127.0.0.1:3080/dsh-bridge"
  "Base URL for the HTTP route to communicate with the DeepSeek Harness (DSH)."
  :type 'string
  :group 'dsh-bridge)

(defcustom dsh-bridge-token-file
  (expand-file-name "dsh-bridge-token" (dsh-bridge--dsh-home))
  "Shared bearer token filename for the DeepSeek Harness (DSH) bridge.
The token is generated by the DSH plugin, and is required for accessing
every \"/dsh-bridge\" route on the DSH loopback interface."
  :type 'file
  :group 'dsh-bridge)

(defcustom dsh-bridge-timeout 8
  "Timeout in seconds for synchronous requests to the DeepSeek Harness (DSH)."
  :type 'number
  :group 'dsh-bridge)

(defcustom dsh-bridge-profile "web"
  "DSH profile whose manifest the plugin availability check inspects.
This should name the profile that runs \"dsh web\"."
  :type 'string
  :group 'dsh-bridge)

(defcustom dsh-bridge-prompt-markdown t
  "Whether to try using Markdown mode in DSH-Prompt buffers.
If non-nil and Markdown mode is installed, `dsh-bridge-prompt-mode'
derives from `markdown-mode'.  Otherwise, it derives from `text-mode'.

This option is used at load time, so any change to it only takes effect
after reloading the `dsh-bridge' library."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-gfm t
  "Whether DSH-View buffers are font-locked as GitHub-Flavored Markdown.
If non-nil and Markdown mode is installed, `dsh-bridge-view-mode'
derives from `gfm-view-mode' (a major mode for viewing GitHub-Flavored
Markdown documents).  Otherwise, it derives from `special-mode'.

This option is used at load time, so any change to it only takes effect
after reloading the `dsh-bridge' library."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-latex t
  "Whether LaTeX equations in DSH-View buffers are rendered as images.
If non-nil, equations are converted into rendered images."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-latex-delimiters
  '(inline-paren display-bracket display-dollar)
  "Equation delimiters recognized in DSH-View reply text.
The value is a list of symbols representing delimiter types:

- `inline-paren': \\(...\\)
- `inline-dollar': $...$ (single dollars only)
- `display-bracket': \\\\=[ ... \\\\=]
- `display-dollar': $$...$$ (display at a line start, inline elsewhere)

The default omits `inline-dollar'.  If included, this matches unescaped
$...$ pairs, so discussions of currency may be mistaken for math.

A display equation is rendered standalone on screen line, separated from
preceding or following text.  A `display-bracket' equation must occupy a
standalone line -- i.e., starting at the beginning of a line, preceded
by at most three spaces and any block quote markers, and followed only by
optional whitespace at the end of a line.  If a `display-dollar' equation
occupies a standalone line, it is rendered similarly; otherwise, it is
rendered inline."
  :type '(set (const :tag "Inline parentheses" inline-paren)
              (const :tag "Inline dollars" inline-dollar)
              (const :tag "Display brackets" display-bracket)
              (const :tag "Display dollars" display-dollar))
  :group 'dsh-bridge)

(defcustom dsh-bridge-receive-pop t
  "If non-nil, \"Send to Emacs\" from DSH pops to the buffer.
When the user clicks a \"Send to Emacs\" button in DSH, the specified
turn is pushed to a DSH-View buffer in Emacs.  If this option is
non-nil, that buffer is then selected and displayed.  If nil, the buffer
is filled but not selected."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-show-session-ids nil
  "If non-nil, show raw session IDs in the DSH-Sessions buffer.
If nil (the default), sessions are only identified by their title and
workspace, without showing their session IDs."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-sessions-show-archived nil
  "Whether the DSH-Sessions buffer shows archived sessions by default.
The default is to hide them, similar to the DSH web interface.	The user
can also toggle visibility via `dsh-bridge-toggle-archived-sessions'."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-session-default-visit-action 'both
  "What \"visiting\" a session does by default in a DSH-Sessions buffer.
When the user invokes `\\[dsh-bridge-visit-session]' to visit a session
that is idle and has a non-empty reply history, this option determines
what buffers are displayed.

- `both' (the default) opens a DSH-Prompt buffer and DSH-View buffer in
  separate windows, with the former selected, using the display actions
  specified in `dsh-bridge-visit-both-display-action'.
- `view' only shows the view (like `\\[dsh-bridge-peek-session]').
- `prompt' only opens the prompt (like `\\[dsh-bridge-open-session]').

This behavior is overridden if the session is currently running, waiting
on a user query, or has no output yet; see `dsh-bridge-visit-session'."
  :type '(choice (const :tag "Both view and prompt" both)
		 (const :tag "Show the view only" view)
		 (const :tag "Open the prompt only" prompt))
  :group 'dsh-bridge)

(defcustom dsh-bridge-visit-both-display-action
  ;; A `display-buffer' action takes its car as the function list, so the
  ;; action functions must be wrapped in an inner list.
  '((prompt (display-buffer-reuse-window display-buffer-same-window))
    (view (display-buffer-reuse-window display-buffer-use-some-window
				       display-buffer-below-selected)
	  ;; `inhibit-same-window' keeps it out of the prompt window.
	  (inhibit-same-window . t)))
  "How to place windows when visiting a session in the DSH-Sessions buffer.
This option is used when the user invokes `\\[dsh-bridge-visit-session]'
to visit an idle session, with `dsh-bridge-session-default-visit-action'
set to `both'.	The value specifies how to display the prompt and view
windows, and should be an alist with two entries:

- `prompt' is the `display-buffer' action for the DSH-Prompt buffer,
  given the selected window (the one the DSH-Sessions buffer occupied).

- `view' is the action for the DSH-View buffer, which must go elsewhere.

See Info node `(elisp)Window Choice' for the action form."
  ;; The action type must be spliced in by value: a bare symbol in
  ;; `:value-type' does not resolve (cf. `display-buffer-alist').
  :type `(alist :key-type (choice (const :tag "Prompt buffer" prompt)
				  (const :tag "View buffer" view))
		:value-type ,display-buffer--action-custom-type)
  :group 'dsh-bridge)

(defcustom dsh-bridge-prompt-display-action
  ;; A `display-buffer' action takes its car as the function list, so two
  ;; functions must be wrapped in an inner list.
  '((display-buffer-reuse-window display-buffer-pop-up-window))
  "Display action for opening a DSH-Prompt buffer.
This is used whenever a DSH-Prompt buffer is opened directly by a user
command (e.g. `dsh-bridge-reply').

See Info node `(elisp)Window Choice' for the action form."
  ;; Spliced in by value: a bare symbol type does not resolve (cf.
  ;; `display-buffer-alist').
  :type `(choice ,display-buffer--action-custom-type)
  :group 'dsh-bridge)

(defcustom dsh-bridge-status-indicator 'emoji
  "How the session status appears in header lines and the sessions list.
The value should be one of the following:

- `emoji': 💬/🟢/🟡/?/⭕ for asking/idle/running/unknown/archived.
- `geometric': ▲/●/■/?/◎ for asking/idle/running/unknown/archived.
- `text': A/I/R/?/Z for asking/idle/running/unknown/archived.
- `none': hide the indicator entirely."
  :type '(choice (const :tag "Emojis" emoji)
		 (const :tag "Geometric glyphs" geometric)
		 (const :tag "Text" text)
		 (const :tag "None" none))
  :set (lambda (sym val)
	 (set-default sym val)
	 ;; Re-render open bridge buffers so the new style takes effect
	 ;; immediately; guarded because this runs at load time, before the
	 ;; refresh helper below is defined.
	 (when (fboundp 'dsh-bridge--refresh-status-display)
	   (dsh-bridge--refresh-status-display)))
  :group 'dsh-bridge)

(defcustom dsh-bridge-turn-complete 'refetch
  "What to do when a session's turn completes on the host.
A value of `refetch' (the default) means to refill any DSH-View buffer
showing the completing session, and refresh both the status glyph and
turn-position count in the header line.	 A value of nil means to leave
the DSH-View buffer untouched, apart from updating the status glyph."
  :type '(choice (const :tag "Refill the shown turn" refetch)
		 (const :tag "Status glyph only" nil))
  :group 'dsh-bridge)

(defcustom dsh-bridge-turn-complete-functions nil
  "Abnormal hook run after a turn completes on the DeepSeek Harness.
Each function is called with three arguments:

- SESSION-ID (a string): the id of the DSH session whose turn ended.
  This is the same identifier accepted by commands such as
  `dsh-bridge-fetch' and `dsh-bridge-describe-session'.

- REASON (a string): how the turn ended (nil if unavailable), e.g.,
  \"completed\", \"aborted\", \"blocked\", \"error\", or \"max-tokens\".
  Other values may also be possible, depending on the harness.

- MESSAGE (a string): a brief outcome message, e.g., a statement that
  the session finished, or a failure message.

The hook runs asynchronously, after the `turn-complete' notification and
outside the notification listener's process filter."
  :type 'hook
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-elapsed-ticker t
  "Whether the DSH-View header shows a live elapsed time for a running turn.
If non-nil, the run duration of the turn a DSH-View buffer displays is
shown and refreshed by a short repeating timer; if nil, the header omits
the elapsed time for a running turn."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-follow-at-newest t
  "Whether reaching the newest turn in a DSH-View buffer resumes following.
If non-nil (the default), the DSH-View buffer automatically enters
turn-following state if it shows the session's latest turn.  If nil, you
must do an additional M-n (`dsh-bridge-prompt-next-history') from
turn (1/X) to enable turn-following state."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-changed-files t
  "Whether DSH-View turns end with a changed-files footer.
When non-nil, a turn whose tool calls changed files shows a plain list under
its replies: one entry per changed file, each a button that visits it.	The
host supplies the attribution (`GET /turns' `files'); a turn that changed
nothing has no footer."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-activity nil
  "Whether DSH-View buffers show turn activity by default.
If non-nil, a DSH-View buffer shows additional activity (tool calls and
one-line thinking summaries), not just assistant replies, by default.
To toggle the activity view, call \\[dsh-bridge-view-toggle-activity]."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-buffer-policy 'reuse-idle
  "How DSH-View buffers are acquired for sessions.
When commands such as `dsh-bridge-fetch' summon a DSH-View buffer, any
existing DSH-View buffer showing the target session is automatically
reused; if no such buffer exists, this option decides what to do.
Possible values are:

- `single': use a buffer named by `dsh-bridge-view-buffer-name'; create
  one if it does not exist.
- `per-session': create one DSH-View buffer per session.
- `reuse-idle': reuse any DSH-View buffer that appears idle (i.e., not
  being displayed in a window, following an active turn, or waiting for
  a query or approval).  If none exists, make a new buffer."
  :type '(choice (const :tag "Single shared view" single)
		 (const :tag "One view per session" per-session)
		 (const :tag "Reuse idle views" reuse-idle))
  :group 'dsh-bridge)

(defcustom dsh-bridge-turn-boundary-echo t
  "Whether turn boundaries are announced in the echo area.
If non-nil, each \"turn-start\" and \"turn-complete\" event produces a
brief echo area message if there is no DSH-View showing that session."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-view-answer-echo t
  "Whether answering a query leaves a note in the DSH-View buffer.
If non-nil, answering or declining a query leaves a short note in the
corresponding DSH-View buffer.  This note is overwritten when the turn
commits its next reply segment, or when the turn ends."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-prompt-resend-confirm t
  "Whether to guard against duplicate prompting in the DSH-Prompt buffer.
If non-nil, when the user tries to send a prompt that exactly matches
the last prompt sent to the same session, ask for confirmation first."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-send-while-running 'ask
  "How prompt-sending commands send to a running DSH session.
This option specifies what happens if the user tries to send a prompt
while the session is currently running.  Possible values are:

- `ask': offer to queue the prompt, steer the turn, or cancel the send.
- `queue': unconditionally send the prompt as an ordinary follow-up
  turn, which will run after the current one.
- `steer': unconditionally steer the running turn.

Note that steering is best-effort: the host consumes it at the next step
boundary when one is open, and otherwise parks or discards it.

A prefix argument for `dsh-bridge-send' or `dsh-bridge-send-and-exit'
always steers, regardless of the value of this option."
  :type '(choice (const :tag "Ask" ask)
		 (const :tag "Queue" queue)
		 (const :tag "Steer" steer))
  :group 'dsh-bridge)

(defcustom dsh-bridge-prompt-send-hook nil
  "Normal hook run in a DSH-Prompt buffer before sending a prompt.
When this hook runs, the DSH-Prompt buffer is current, and the prompt
text and attachment tags are processed only after the hook returns.
Any function that signals an error (e.g., `user-error') aborts the send,
leaving the buffer intact."
  :type 'hook
  :group 'dsh-bridge)

(defcustom dsh-bridge-prompt-sent-hook nil
  "Normal hook run in a DSH-Prompt buffer after sending a prompt.
When this hook runs, the DSH-Prompt buffer is current, and any
attachment tag will have already been processed and removed, but the
prompt buffer has not yet been buried."
  :type 'hook
  :group 'dsh-bridge)

(defcustom dsh-bridge-describe-timeout 15
  "Timeout for a DSH Bridge session report request.
Session reports use this instead of `dsh-bridge-timeout' because they
may take significantly longer (particularly for cold sessions)."
  :type 'number
  :group 'dsh-bridge)

(defcustom dsh-bridge-roster-timeout 1.5
  "Timeout for the DSH Bridge dispatcher to fetch the session roster.
This is used only when the dispatcher seeds the session roster before
rendering.  It should be well below `dsh-bridge-timeout', since we only
need a guess for redisplay."
  :type 'number
  :group 'dsh-bridge)

(defcustom dsh-bridge-describe-auto-refresh t
  "Whether a visible session report refreshes when its turn completes.
The refresh re-fetches the report and preserves point."
  :type 'boolean
  :group 'dsh-bridge)

(defcustom dsh-bridge-question-markdown t
  "Whether to fontify question details in DSH-Question buffers as Markdown.
If this is non-nil and `markdown-mode' is installed, a plan-review
question's plan is font-locked as GitHub-Flavored Markdown in the
question buffer.  See also `dsh-bridge-view-gfm'."
  :type 'boolean
  :group 'dsh-bridge)

;; Forward declaration: the setter below consults
;; `dsh-bridge--notifications-process', which is documented further down.
;; It is bound (not merely declared) because `custom-declare-variable' runs
;; the `:set' function at definition time, before the real `defvar' below.
(defvar dsh-bridge--notifications-process nil)

(defun dsh-bridge--approval-answer-set (symbol value)
  "Set SYMBOL to VALUE, reconnecting the notification listener when it is on.
The SSE connection declares this Emacs's approval-answering posture
(`answer=0' when the value is `notify-only'), so the host only learns of a
change when the stream is re-established.  A paused listener is left alone."
  (set-default symbol value)
  ;; `dsh-bridge-notifications-start' is defined further down; on this
  ;; function's first call, from `custom-declare-variable' at load time, it
  ;; does not exist yet.
  (when (fboundp 'dsh-bridge-notifications-start)
    (unless (eq dsh-bridge--notifications-process 'paused)
      (dsh-bridge-notifications-stop)
      (dsh-bridge-notifications-start))))

(defcustom dsh-bridge-approval-answer 'all
  "How Emacs answers DSH approval requests.
The value `all' lets `dsh-bridge-answer' submit every outcome the web UI
offers, including a one-shot `danger-full-access' sandbox escalation: a
token holder can already mutate sessions and run tools, so this grants
no authority the web UI did not already have.

The value `notify-only' shows the request, but never submits a decision.
In that case, the approval must be handled via the DSH web interface."
  :type '(choice (const :tag "Answer all requests" all)
		 (const :tag "Notify only; never submit" notify-only))
  :set #'dsh-bridge--approval-answer-set
  :group 'dsh-bridge)

;;; Faces

(defface dsh-bridge-status-running-face
  '((t :foreground "goldenrod3"))
  "Face for the status glyph of a running DSH session."
  :group 'dsh-bridge)

(defface dsh-bridge-status-idle-face
  '((t :foreground "ForestGreen"))
  "Face for the status glyph of an idle DSH session."
  :group 'dsh-bridge)

(defface dsh-bridge-status-unknown-face
  '((t :inherit shadow))
  "Face for the status glyph of an unknown DSH session."
  :group 'dsh-bridge)

(defface dsh-bridge-session-default-face
  '((t :inherit font-lock-function-name-face))
  "Default face for a session title."
  :group 'dsh-bridge)

(defface dsh-bridge-session-pinned-face
  '((t :inherit (bold font-lock-function-name-face)))
  "Face for the pinned session title."
  :group 'dsh-bridge)

(defface dsh-bridge-session-untitled-face
  '((t :inherit font-lock-comment-face))
  "Face for an untitled session's placeholder title."
  :group 'dsh-bridge)

(defface dsh-bridge-archived-face
  '((t :inherit shadow))
  "Face for an archived session's row and status glyph."
  :group 'dsh-bridge)

(defface dsh-bridge-describe-heading-face
  '((t :inherit bold))
  "Face for section headings in the DSH-Describe buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-describe-label-face
  '((t :inherit font-lock-function-name-face))
  "Face for field labels in the DSH-Describe buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-view-marker-face
  '((t :inherit font-lock-builtin-face))
  "Face for the turn-running markers in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-view-awaiting-face
  '((t :inherit warning))
  "Face for \"Awaiting response\" notes in DSH-View buffers.
Such a note is shown whenever the session is waiting for your answers(s)
to its queries before proceeding."
  :group 'dsh-bridge)

(defface dsh-bridge-view-answered-face
  '((t :inherit success))
  "Face for \"You answered\" notes in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-view-changed-label-face
  '((t :inherit shadow))
  "Face for the changed-files label in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-view-activity-face
  '((t :inherit shadow))
  "Face for turn-activity indicators in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-view-tool-call-face
  '((t :inherit font-lock-doc-face))
  "Face for the contents of turn-activity lines in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-view-thinking-face
  '((t :inherit font-lock-comment-face))
  "Face for thinking-summary lines in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-view-activity-error-face
  '((t :inherit error))
  "Face for failed tool-result lines in DSH-View buffers."
  :group 'dsh-bridge)

(defface dsh-bridge-attachment-face
  '((t :inherit font-lock-keyword-face))
  "Face for file/image attachment tags in the DSH-Prompt buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-plan-face
  '((t :inherit font-lock-keyword-face))
  "Face for plan-mode indicators.
Used by the plan cell in DSH-View and DSH-Prompt header lines and by
the `Plan mode' row of the DSH-Describe report."
  :group 'dsh-bridge)

(defface dsh-bridge-queue-face
  '((t :inherit font-lock-keyword-face))
  "Face for pending-prompt indicators.
Used by the queued/steering cells and the per-entry state badge in the
DSH-Prompt header line."
  :group 'dsh-bridge)

(defface dsh-bridge-goal-face
  '((t :inherit font-lock-constant-face))
  "Face for goal indicators.
Used by the goal cell in DSH-View and DSH-Prompt header lines and by
the Objective row of the DSH-Describe report's Goal section."
  :group 'dsh-bridge)

(defface dsh-bridge-compacting-face
  '((t :inherit warning))
  "Face for the context-compaction indicator.
Used in DSH-View and DSH-Prompt header lines to indicate that a
session's context is being compacted."
  :group 'dsh-bridge)

(defface dsh-bridge-question-heading-face
  '((t :inherit bold))
  "Face for the headings in the DSH-Question buffer.
The waiting header line and each question's short `header' label."
  :group 'dsh-bridge)

(defface dsh-bridge-question-banner-face
  '((t :inherit success))
  "Face for the status banner in the DSH-Question buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-question-furniture-face
  '((t :inherit shadow))
  "Face for miscellaneous UI elements in the DSH-Question buffer's.
This face is applied to help prose, question numbering, option numbers,
option descriptions, and the custom-row hint."
  :group 'dsh-bridge)

(defface dsh-bridge-question-text-face
  '((t :inherit default))
  "Face for a question's own text in the DSH-Question buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-question-option-face
  '((t :inherit font-lock-keyword-face))
  "Face for an unmarked option label in the DSH-Question buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-question-selected-face
  '((t :inherit font-lock-constant-face))
  "Face for a selected option in the DSH-Questions buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-question-custom-value-face
  '((t :inherit font-lock-string-face))
  "Face for a typed custom answer in the DSH-Question buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-question-detail-face
  '((t :inherit font-lock-doc-face))
  "Face for a detail block in the DSH-Question buffer."
  :group 'dsh-bridge)

(defface dsh-bridge-question-skip-face
  '((t :inherit warning))
  "Face for the \"skipped\" marker in the DSH-Question buffer."
  :group 'dsh-bridge)

;;; Session tracking

(defvar dsh-bridge-pinned-target nil
  "The DSH bridge's pinned target session ID, if any.
This session is targeted by context-free DSH commands; if nil, those
commands try to target the last-active session instead.
Set with the command `\\[dsh-bridge-pin-target]'.")

(defvar-local dsh-bridge--prompt-session nil
  "Session id of the DSH-Prompt buffer, or nil if unbound.")

(defvar dsh-bridge--last-resolved-active nil
  "Cons (ID . LABEL) of the session the host last resolved for us, or nil.
This is an advisory display cache.  ID is the session id the host
resolved as last-active for a request without an explicit session.
LABEL is the session display label.

This record goes stale and is dropped when another session starts a
turn, when an explicitly targeted prompt send names a different session,
or when the session leaves the roster or is reported archived; however,
it deliberately outlives a newer live session appearing in the roster.")

(defvar dsh-bridge--focus nil
  "Focus record of the open `dsh-bridge' dispatcher, or nil.
This is a cons cell (ID . PROVENANCE), where ID is the session the menu
should act on, and PROVENANCE is `pinned', `buffer', `cycled', or
`advisory'.  Its value is set when the dispatcher menu opens, and
cleared when it exits.")

(defvar dsh-bridge--focus-cycle nil
  "Session ids the DSH Bridge dispatcher can cycle through, newest first.
This is set once when the menu opens, so the cycling order does not
change if the host updates mid-cycle.  Archived sessions are excluded.")

(defvar dsh-bridge--dispatcher-roster nil
  "Outcome of the DSH Bridge dispatcher's session roster initialization.
The value is `ok' if the session data was successfully fetched,
`unreachable' if the bridge could not be reached, `empty' if the host
answered with no sessions, or nil if the seeding was not done yet.")

(defvar dsh-bridge--view-content-session) ; forward declaration

(defvar dsh-bridge--describe-session) ; forward declaration

(defconst dsh-bridge-describe-buffer-name "*dsh-bridge-describe*"
  "Buffer name for the DSH-Describe buffer.")

(defconst dsh-bridge-prompt-buffer-name "*dsh-bridge-prompt*"
  "Buffer name for the DSH-Prompt buffer.")

(defconst dsh-bridge-view-buffer-name "*dsh-bridge-output*"
  "Default buffer name for the DSH-View buffer.")

(defvar-local dsh-bridge--auto-name nil
  "Last automatic buffer name assigned to a session-named DSH buffer.
If the value is non-nil, that implies the buffer name was automatically
chosen from its session.")

(defconst dsh-bridge-approval-buffer-name "*dsh-bridge-approval*"
  "Buffer name for the buffer showing DSH approval requests.")

(defconst dsh-bridge-sessions-buffer-name "*dsh-bridge-sessions*"
  "Buffer name for the DSH-Sessions buffer.")

(defvar dsh-bridge--sessions-cache nil
  "Cache of DSH session data.
The value is a list where each item corresponds to one DSH session,
formatted as an alist with these keys:

- `id' (session id string)
- `title' (string or nil)
- `cwd' (string or nil)
- `live' (boolean: whether live agent exists)
- `running' (boolean: whether live agent is mid-turn)
- `lastActive' and `createdAt' (ms-epoch numbers)
- `workspace' and `workspaceId' (string or nil)
- `archived' (boolean)")

(defvar-local dsh-bridge--sessions-archived-p nil
  "Whether the DSH-Sessions buffer shows archived sessions.
This is initialized by the option `dsh-bridge-sessions-show-archived',
and toggled by `\\[dsh-bridge-toggle-archived-sessions]'.")

(defvar dsh-bridge--session-status nil
  "Alist of (SESSION-ID STATE . START-MS) live session status, or nil.
STATE is `running' or `idle'.  START-MS is the ms-epoch time of the
session's turn start; it is present only while STATE is `running' and a
start time was recorded.

This variable is seeded from the host's sessions list, and updated based
on turn-start/turn-complete frames in the notification stream.")

(defvar dsh-bridge--status-revision nil
  "Alist of (SESSION-ID . REVISION), bumped on every status write for it.
Capture it before a request whose response seeds a status, and pass the
capture to `dsh-bridge--status-set-if-unmoved'.")

(defvar dsh-bridge--session-models nil
  "Alist of (SESSION-ID . MODEL-DATA) for the DSH model catalog.
This variable is set during `dsh-bridge-select-model', and used as a
display cache to show the active model in DSH-prompt buffers.")

;; The harness allows at most one query per session; a second request
;; cannot arrive before the first is resolved.
(defvar dsh-bridge--pending-questions nil
  "Alist of \"ask-user\" queries pending in DSH sessions.
Each entry has the form (SESSION-ID . (REQUEST-ID . QUESTIONS)).")

;; For approvals, however, DSH internals retains the possibility of
;; multiple approvals per session.  Each approval request mints its
;; own approval id, and dispatches independently.
(defvar dsh-bridge--pending-approvals nil
  "Alist of DSH approval requests pending in sessions.
Each entry has the form (SESSION-ID . ((APPROVAL-ID . PLIST) ...)).  PLIST
is keyed by `:tool-name', `:call-id', `:reason', and `:detail' (the last is
the host-folded `(name . arguments)' tool-call alist, or nil).")

(defvar dsh-bridge--view-answer-notes nil
  "Alist of (SESSION-ID . PLIST) notes for answers to user queries.
These notes are placed in the DSH-View buffer's turn display to indicate
what the user answered.	 PLIST is keyed by:
- `:text': the note in the form of a string
- `:baseline', the `(STEP . TIME)' identity of the turn's last segment
  at answer time (or the symbol `:unknown' if uncached).")

(defvar dsh-bridge--session-context nil
  "Alist storing the token and context window usage in DSH sessions.
Each entry has the form (SESSION-ID . (USED-TOKENS . CONTEXT-WINDOW)).")

(defun dsh-bridge--session-context-store (session-id used window)
  "Cache SESSION-ID's context occupancy as USED tokens of WINDOW.
Return non-nil when the pair was valid and stored.  USED and WINDOW must
be numbers, and WINDOW must be positive."
  (when (and session-id (numberp used) (numberp window) (> window 0))
    (setq dsh-bridge--session-context
	  (assoc-delete-all session-id dsh-bridge--session-context))
    (push (cons session-id (cons used window)) dsh-bridge--session-context)
    t))

(defun dsh-bridge--context-label (session-id)
  "The cached context-occupancy label for SESSION-ID, or nil.
Return the `N%' form (clamped to 100) shared by the prompt and view
headers.  A caller inserting it into a header line must escape the
percent sign with `dsh-bridge--header-text'."
  (when-let* ((entry (and session-id
			  (assoc session-id dsh-bridge--session-context))))
    (let ((used (cadr entry))
	  (window (cddr entry)))
      (when (and (numberp used) (numberp window) (> window 0))
	;; Same formula as DSH's web UI.
	(format "%d%%"
		(min 100 (round (* 100.0 (/ used (float window))))))))))

(defvar dsh-bridge--sessions-compacting nil
  "List of session ids currently being compacted.")

(defvar dsh-bridge--session-queue-counts nil
  "Alist of (SESSION-ID . (QUEUED . STEERING)) pending-prompt counts.
Seeded by `GET /sessions/queue' when a DSH-Prompt buffer opens, updated
by `queue-changed' frames, and read only by the header lines, which do
no HTTP of their own.")

(defvar dsh-bridge--session-plan nil
  "Alist of (SESSION-ID . PLAN) entries caching session plans.
Each SESSION-ID is a session id string, and PLAN is the session report's
plan alist, keyed by `active' and (optionally) `pending' or `queued'.
An entry whose PLAN is nil is a known-absent section; an absent entry
means the session has not been seeded.")

(defvar dsh-bridge--session-goal nil
  "Alist of (SESSION-ID . GOAL) entries caching session goals.
Each SESSION-ID is a session id string, and GOAL is the session report's
goal alist.  An entry whose GOAL is nil is a known-absent section; an
absent entry means the session has not been seeded.")

;;; Synchronous HTTP

(defun dsh-bridge--url-retrieve-synchronously (url)
  "Retrieve URL synchronously and return its parsed (STATUS . BODY).
This is `url-retrieve-synchronously' with `dsh-bridge-timeout', except
that the response is parsed and its buffer killed here.  That matters
because url.el queues a 204 No Content response buffer for collection via
`url-mark-buffer-as-dead', and the `url-gc-dead-buffers' call at the start
of any nested request can collect it before the caller gets to parse it; a
timer-driven request may start while this one waits.  Dead-buffer
collection is suppressed for the wait, so the response survives to be
parsed."
  (require 'url)
  (let ((buf nil)
	(response nil)
	(gc-dead-buffers (symbol-function 'url-gc-dead-buffers))
	(url-http-attempt-keepalives nil))
    ;; The function cell is bound, not the dead-buffer list: the response is
    ;; pushed onto that list after the request starts, so clearing the list
    ;; would not protect it.
    (unwind-protect
	(progn
	  (fset 'url-gc-dead-buffers #'ignore)
	  (setq buf (url-retrieve-synchronously url t nil dsh-bridge-timeout)))
      (fset 'url-gc-dead-buffers gc-dead-buffers))
    (when (and buf (buffer-live-p buf))
      (setq response (dsh-bridge--parse-response buf))
      (kill-buffer buf))
    response))

;;; DSH bridge status and plugin diagnosis

(defvar dsh-bridge--bridge-status-cache nil
  "Cached DSH bridge interface state, or nil if not yet probed.
Possible values are nil, `running', `incompatible', `not-running',
`unreachable', and `forbidden'.  The cache is set per-session, and reset
when a real request contradicts it.")

(defvar dsh-bridge--plugin-reported-version nil
  "Version string from the DSH plugin's latest `/status' probe.
Kept so the version-mismatch warning can name both versions, including
when the plugin reports no version of its own (nil is then rendered as
\"unknown\").  Cleared with the status cache when a request contradicts
it.")

(defun dsh-bridge--bridge-status ()
  "Probe the status of the DSH bridge interface.
Possible values are `running', `not-running', `incompatible',
`unreachable', and `forbidden'.

This function works by requesting \"GET /dsh-bridge/status\" (which is
auth-free and loopback-fenced).	 If the bridge is running, the plugin
version is checked against `dsh-bridge-version'; the return value is
`running' if the version matches, `incompatible' otherwise.  Any other
response means the route (and hence the plugin) is absent."
  (let* ((url-request-method "GET")
	 (url-request-data nil)
	 (url-request-extra-headers nil)
	 (response (ignore-errors
		     (dsh-bridge--url-retrieve-synchronously
		      (concat dsh-bridge-url "/status")))))
    (if (null response)
	'unreachable
      (let* ((status (car response))
	     (alist (dsh-bridge--parse-json-body (cdr response))))
	(cond
	 ((eq status 403) 'forbidden)
	 ((and (eq status 200)
	       (equal (alist-get 'name alist) "dsh-emacs-bridge"))
	  (let ((version (alist-get 'version alist)))
	    (setq dsh-bridge--plugin-reported-version
		  (and (stringp version) version))
	    (if (and (stringp version)
		     (equal version dsh-bridge-version))
		'running
	      'incompatible)))
	 (t 'not-running))))))

(defun dsh-bridge--note-request-failure ()
  "Clear the DSH bridge status cache when a real request contradicts it.
Callers invoke this on a transport failure or a 401/404."
  (if (memq dsh-bridge--bridge-status-cache '(running unreachable))
      (setq dsh-bridge--bridge-status-cache nil
	    dsh-bridge--plugin-reported-version nil)))

(defvar dsh-bridge--plugin-diagnosed nil
  "Non-nil once the DSH plugin's problem has been diagnosed this session.")

(defun dsh-bridge--plugin-install-state ()
  "Return the DSH bridge plugin's installation state.
One of `installed', `not-installed' (profile exists but plugin not in
manifest), or `no-profile' (no profile directory exists).

This function works by reading the package.json manifest in DSH's
profile directory; the plugin counts as installed if it appears in
`dependencies' or in `dsh.profile.bundles'."
  (let* ((dir (expand-file-name (format "profiles/%s" dsh-bridge-profile)
				(dsh-bridge--dsh-home)))
	 manifest data)
    (cond
     ((not (file-directory-p dir)) 'no-profile)
     ((and (file-readable-p
	    (setq manifest (expand-file-name "package.json" dir)))
	   (setq data (with-temp-buffer
			(insert-file-contents manifest)
			(dsh-bridge--parse-json-body (buffer-string))))
	   (or (assq 'dsh-emacs-bridge (alist-get 'dependencies data))
	       (member "dsh-emacs-bridge"
		       (alist-get 'bundles
				  (alist-get 'profile
					     (alist-get 'dsh data))))))
      'installed)
     (t 'not-installed))))

(defun dsh-bridge--warn-plugin-unavailable (state)
  "Warn that the DSH bridge plugin is missing or not loaded, from STATE.
STATE is the `dsh-bridge--bridge-status' result."
  (let ((installed (eq (dsh-bridge--plugin-install-state) 'installed)))
    (display-warning
     'dsh-bridge
     (cond
      ((eq state 'incompatible)
       (format "DSH plugin version %s does not match Emacs package %s"
	       (or dsh-bridge--plugin-reported-version "unknown")
	       dsh-bridge-version))
      ((eq state 'forbidden)
       "connection route forbidden; check `dsh-bridge-url'")
      ((eq state 'unreachable)
       (if installed
	   (format "plugin installed, but no bridge running at %s"
		   dsh-bridge-url)
	 (format "no bridge running at %s"
		 dsh-bridge-url)))
      (installed
       "plugin installed but not loaded; restart DSH")
      (t
       "DSH plugin not installed")))))

;; To help guide the user, `dsh-bridge--ensure-plugin' is called on
;; common entry-points; when the plugin is unreachable, absent, or
;; version-mismatched, it warns once per session with the diagnosis.

(defun dsh-bridge--ensure-plugin ()
  "Check for DSH bridge plugin availability, warning once if unavailable.
This function is called at the top of every bridge request.  The
diagnosis runs only once per session; later commands proceed and surface
an ordinary request error if the bridge is unavailable or incompatible."
  (let ((state (or dsh-bridge--bridge-status-cache ; use cache or do a probe
		   (setq dsh-bridge--bridge-status-cache
			 (dsh-bridge--bridge-status)))))
    (cond
     ((eq state 'running))
     (dsh-bridge--plugin-diagnosed nil)
     (t
      (setq dsh-bridge--plugin-diagnosed t) ; bug user only once
      (dsh-bridge--warn-plugin-unavailable state)))))

;;; Low-level HTTP plumbing

(defun dsh-bridge--parse-response (buffer)
  "Return (STATUS . BODY) for BUFFER.
STATUS is the HTTP response status code or nil; BODY is the UTF-8 text
after the response headers (\"\" when no header terminator is present)."
  (with-current-buffer buffer
    (let ((status (bound-and-true-p url-http-response-status)))
      (goto-char (point-min))
      (cons status
	    (if (re-search-forward "\r?\n\r?\n" nil t)
		(decode-coding-string
		 (buffer-substring-no-properties (point) (point-max)) 'utf-8)
	      "")))))

(defun dsh-bridge--token ()
  "Return the bridge bearer token as a unibyte string, or nil if none."
  (let ((token (and (file-readable-p dsh-bridge-token-file)
		    (with-temp-buffer
		      (insert-file-contents dsh-bridge-token-file)
		      (string-trim (buffer-string))))))
    ;; `insert-file-contents' yields a multibyte string, which is not
    ;; accepted by `url-http'.  Multibyteness can even be induced by
    ;; the authorization header, so watch out.
    (and token (string-to-unibyte token))))

;;; Session status

(defun dsh-bridge--status-set (id state &optional start-ms)
  "Record the status for session ID as STATE (`running' or `idle').
START-MS, if non-nil, specifies the ms-epoch turn-start time kept for
the elapsed ticker; it is dropped when the session goes idle."
  (when id
    (let* ((entry (assoc id dsh-bridge--status-revision))
	   (revision (1+ (or (cdr entry) 0))))
      (setq dsh-bridge--status-revision
	    (cons (cons id revision)
		  (assoc-delete-all id dsh-bridge--status-revision))))
    (setq dsh-bridge--session-status
	  (assoc-delete-all id dsh-bridge--session-status))
    (when (memq state '(running idle))
      (let ((epoch (and (eq state 'running) (numberp start-ms) start-ms)))
	(push (cons id (cons state epoch)) dsh-bridge--session-status)))))

;; A request's snapshot can be older than a frame handled while it was in
;; flight: `dsh-bridge--http' waits with `accept-process-output' on a nil
;; PROCESS, so the notification filter runs before the response is applied.
;; A snapshot write therefore yields to a write for the same session.

(defun dsh-bridge--status-moved-p (revisions session-id)
  "Whether SESSION-ID's revision moved since REVISIONS was captured.
REVISIONS is a `dsh-bridge--status-revision' snapshot; a session it does
not name counts as revision 0."
  (/= (or (cdr (assoc session-id revisions)) 0)
      (or (cdr (assoc session-id dsh-bridge--status-revision)) 0)))

(defun dsh-bridge--status-set-if-unmoved (revisions session-id state
						    &optional start-ms)
  "Record SESSION-ID's status as STATE unless a live frame moved it.
REVISIONS is the `dsh-bridge--status-revision' snapshot taken before the
request whose snapshot produced STATE."
  (unless (dsh-bridge--status-moved-p revisions session-id)
    (dsh-bridge--status-set session-id state start-ms)))

(defun dsh-bridge--status-turn-start (session-id)
  "Return the ms-epoch turn-start time for SESSION-ID, or nil.
The start time is set while the session's status is `running' and
cleared when it goes idle.  The value can also be nil if no
\"turn-start\" frame was emitted for the session."
  (let ((entry (and session-id
		    (assoc session-id dsh-bridge--session-status))))
    (cdr-safe (cdr-safe entry))))

(defun dsh-bridge--status-state (session-id)
  "Return SESSION-ID's display status: `running', `idle', or `unknown'.
Saved (cold) sessions are `unknown', except that a tracked `running'
outranks a roster row calling the session not live.  Otherwise the result
is obtained by trying the cache `dsh-bridge--session-status', then the
cached session data's `running' flag, and finally falling back on
`unknown'.  No retrieval is done.  See `dsh-bridge--session-status'."
  (if (null session-id)
      'unknown
    (let* ((row (dsh-bridge--session-for-id session-id))
	   (entry (cdr (assoc session-id dsh-bridge--session-status)))
	   (traced (and (consp entry) (car entry))))
      (cond
       ;; Only a live agent emits `turn-start', so a tracked `running'
       ;; beats a roster row that still calls the session cold.
       ((eq traced 'running) 'running)
       ((and row (not (alist-get 'live row))) 'unknown)
       (traced traced)
       (row (if (alist-get 'running row) 'running 'idle))
       (t 'unknown)))))

(defun dsh-bridge--status-glyph (session-id)
  "Return a status indicator for SESSION-ID as a propertized string.
An archived session shows the archived glyph; a pending ask or approval
for it still shows the asking glyph, which outranks it."
  (if (eq dsh-bridge-status-indicator 'none)
      ""
    (let* ((state (cond
		   ((null session-id) 'unknown)
		   ((or (assoc session-id dsh-bridge--pending-questions)
			(assoc session-id dsh-bridge--pending-approvals))
		    'asking)
		   ((eq (alist-get 'archived
				   (dsh-bridge--session-for-id session-id))
			t)
		    'archived)
		   (t (dsh-bridge--status-state session-id))))
	   (char
	    (pcase dsh-bridge-status-indicator
	      ('emoji
	       (pcase state
		 ('asking "💬") ('idle "🟢") ('running "🟡")
		 ('archived "⭕") (_ "⚪")))
	      ('geometric
	       (pcase state
		 ('asking "▲") ('idle "●")  ('running "■")
		 ('archived "◎") (_ "○")))
	      (_
	       (pcase state
		 ('asking "A") ('idle "I")  ('running "R")
		 ('archived "Z") (_ "?")))))
	   (face
	    (pcase state
	      ('asking  'dsh-bridge-status-running-face)
	      ('idle    'dsh-bridge-status-idle-face)
	      ('running 'dsh-bridge-status-running-face)
	      ('archived 'dsh-bridge-archived-face)
	      (_	    'dsh-bridge-status-unknown-face))))
      (propertize char 'face face))))

;;; Push notifications

;; The DSH plugin implements a push channel, which updates Emacs on
;; happenings in the harness (turn lifecycle, per-session context
;; usage, session-inventory changes, the composer-draft push, and the
;; "Send to Emacs" outbox notice).

;; Emacs subscribes to this via a long-lived loopback connection to
;; `GET /dsh-bridge/events'.  As this is an in-principle infinite
;; stream, we operate it raw (with low-level code to handle HTTP/1.1,
;; chunking, etc.), rather than using `url-retrieve' or `url-http'
;; helpers.  Only the notification stream is handled like this; other
;; parts of the bridge use `url-http'.

(defvar dsh-bridge--notifications-process nil
  "The DSH bridge's live SSE notification process, if any.
This is set to `paused' if the user pauses the notification listener.")

(defvar dsh-bridge--notifications-timer nil
  "Reconnect timer for the DSH notification listener, or nil.")

(defvar dsh-bridge--notifications-raw ""
  "Raw bytes from the DSH bridge's notification process.
This variable is managed solely by `dsh-bridge--notifications-connect'
and `dsh-bridge--notification-filter'.")

(defvar dsh-bridge--notifications-headers-done nil
  "Non-nil once the HTTP response headers have been consumed.")

(defvar dsh-bridge--notifications-sse ""
  "Raw bytes from the DSH bridge's notification process.
The \"data:\" payloads are decoded to UTF-8 only at the point of
consumption, in `dsh-bridge--sse-parse'.  This variable is managed by
`dsh-bridge--notifications-connect' and `dsh-bridge--notification-filter'.")

(defvar dsh-bridge--notifications-receive-pending nil
  "Non-nil while a receive is scheduled for a push notification.")

(defun dsh-bridge--chunked-decode (text)
  "Decode HTTP/1.1 chunked-transfer-encoded TEXT (a unibyte string).
Return (DECODED . REST), where DECODED is the decoded body prefix, and
REST is the raw trailing text of an incomplete chunk."
  (let ((chunks nil)
	(rest text))
    (catch 'done
      (while t
	(unless (string-match "\\`\\([0-9A-Fa-f]+\\)\r?\n" rest)
	  (throw 'done nil))
	(let* ((hex (match-string 1 rest))
	       (size (string-to-number hex 16))
	       (size-end (match-end 0)))
	  (if (= size 0)
	      (if (>= (length rest) (+ size-end 2))
		  (progn (setq rest (substring rest (+ size-end 2)))
			 (throw 'done nil))
		(throw 'done nil))
	    (let ((data-end (+ size-end size)))
	      (if (>= (length rest) (+ data-end 2))
		  (progn (push (substring rest size-end data-end) chunks)
			 (setq rest (substring rest (+ data-end 2))))
		(throw 'done nil)))))))
    (cons (apply #'concat (nreverse chunks)) rest)))

(defun dsh-bridge--sse-parse (text)
  "Parse the accumulated bytes TEXT into (EVENTS . REST).
TEXT is a unibyte string containing the accumulated raw bytes from the
DSH bridge's notification process.

In the return value, EVENTS is a list of \"data:\" payloads (alists),
decoded from UTF-8, and REST stores the trailing bytes."
  (let ((events nil)
	(rest text))
    (while (string-match "\\(?:\r?\n\\)\\{2\\}" rest)
      (let ((chunk (substring rest 0 (match-beginning 0))))
	(setq rest (substring rest (match-end 0)))
	(dolist (line (split-string chunk "\r?\n"))
	  (when (string-prefix-p "data:" line)
	    ;; Payload is decoded at the point of consumption, so a
	    ;; multibyte character split across chunk boundaries is
	    ;; never decoded prematurely.
	    (let* ((payload (decode-coding-string
			     (string-trim (substring line 5)) 'utf-8))
		   (json (ignore-errors
			   (json-parse-string payload
					      :object-type 'alist
					      :array-type 'list))))
	      (when json (push json events)))))))
    (cons (nreverse events) rest)))

(defun dsh-bridge--describe-maybe-refresh (session-id)
  "Re-fetch the visible session report when it describes SESSION-ID.
Deferred: the report fetch is synchronous, so it must not run inside the
SSE process filter."
  (when (and dsh-bridge-describe-auto-refresh session-id)
    (let ((buffer (get-buffer dsh-bridge-describe-buffer-name)))
      (when (and (buffer-live-p buffer)
		 (get-buffer-window buffer 'visible)
		 (with-current-buffer buffer
		   (equal dsh-bridge--describe-session session-id)))
	(run-at-time
	 0 nil
	 (lambda (buf)
	   (when (buffer-live-p buf)
	     (with-current-buffer buf
	       (when (equal dsh-bridge--describe-session session-id)
		 (revert-buffer)))))
	 buffer)))))

(defun dsh-bridge--notification-handle-events (events)
  "Dispatch decoded notification EVENTS received over the DSH bridge.
Currently supported events are:
- `turn-start': update status tracker, re-render, refresh DSH-View caches,
  and drop a superseded resolved-last-active display cache.
- `turn-complete': same as (i), and update session cache's `lastActive' slot.
- `replies-changed': refresh the turn cache (a text-bearing assistant message
  was committed mid-turn; the frame's `turn' names the turn that grew).
- `activity-changed': refresh the turn cache and refill following views when
  any live view of the session renders activity (a tool call, a tool result,
  a committed thinking summary, or a still-running thinking summary that
  appeared, was replaced, or disappeared); ignored otherwise, since the
  frames are only a nudge and activity is not displayed in that case.
- `context': update `dsh-bridge--session-context' and re-render header
  lines reporting that data.
- `plan': replace `dsh-bridge--session-plan' and re-render the headers and
  any visible report.
- `goal': replace `dsh-bridge--session-goal' (a null clears it), preserving
  a known activation for the same goal, and re-render.
- `goal-activation': update the cached goal's `activation' slot when the
  frame names the cached goal, and re-render.
- `ask-user': record a pending ask-user query and surface it.
- `ask-user-resolved': retire a pending query (answered or cancelled).
- `approval': record a pending approval request and surface it.
- `approval-resolved': retire a pending approval (allowed, rejected, or
  cancelled).
- `compaction': observe a compaction lifecycle edge.
- `queue-changed': update the cached pending-prompt counts, redraw the
  headers, and schedule a pending-history refetch for a prompt buffer at a
  draft.  A walking buffer's text is never touched.
- `sessions-changed': refresh the roster and refill any DSH-Sessions
  buffer and/or header labels."
  (when (seq-some (lambda (e) (equal (alist-get 'kind e) "sessions-changed"))
		  events)
    (dsh-bridge--notification-sessions-changed))
  (dolist (event events)
    (let ((kind (alist-get 'kind event))
	  (id	(alist-get 'sessionId event)))
      (cond
       ;; All notification types require an id to be specified.
       ((null id))
       ((equal kind "turn-start")
	;; A new turn retires any answered note left by the last one.
	(dsh-bridge--view-answer-note-clear id)
	;; Clear any recorded last-active resolution, since this
	;; session is the host's newest activity.
	(unless (equal (car-safe dsh-bridge--last-resolved-active) id)
	  (setq dsh-bridge--last-resolved-active nil))
	(dsh-bridge--status-set id 'running (alist-get 'time event))
	(dsh-bridge--status-event-render id)
	(dsh-bridge--models-event-refresh id)
	(when (and dsh-bridge-turn-boundary-echo
		   (not (dsh-bridge--view-displayed-p id)))
	  (message "dsh-bridge: session \"%s\" is running..."
		   (dsh-bridge--session-label id nil nil t)))
	;; A turn boundary also grows the turn list, so refresh the
	;; cache now so the header-line is immediately up to date.
	(run-at-time 0 nil #'dsh-bridge--view-turns-cache-refresh id))
       ((equal kind "turn-complete")
	(dsh-bridge--view-answer-note-clear id)
	(dsh-bridge--status-set id 'idle)
	;; Fold the turn's timestamp into the session cache.
	(dsh-bridge--session-update-last-active id (alist-get 'time event))
	;; If host says the turn is complete, take their word for it,
	;; and clear out any pending questions and approval requests.
	(when-let* ((query (assoc id dsh-bridge--pending-questions)))
	  (dsh-bridge--question-mark-resolved (cadr query) 'stale))
	(setq dsh-bridge--pending-questions
	      (assoc-delete-all id dsh-bridge--pending-questions))
	(setq dsh-bridge--pending-approvals
	      (assoc-delete-all id dsh-bridge--pending-approvals))
	;; Avoid the header line showing the stale `awaiting' state.
	(dsh-bridge--status-event-render id)
	(dsh-bridge--models-event-refresh id)
	(dsh-bridge--describe-maybe-refresh id)
	(dsh-bridge--turn-complete-act id (alist-get 'reason event)
				       (alist-get 'turn event)
				       (alist-get 'failure event)))
       ((equal kind "replies-changed")
	;; The first text segment after an answer retires its note;
	;; the refill below splices the segment in.  The note's
	;; segment baseline does the same check, so a missed frame
	;; only delays the refresh, never strands the note.
	(dsh-bridge--view-answer-note-clear id)
	(dsh-bridge--turns-changed-schedule id))
       ((equal kind "activity-changed")
	;; A nudge, like `replies-changed', but one nobody asked for while the
	;; session's views render no activity: skip the refetch entirely then,
	;; rather than paying for a fetch whose result nothing displays.
	(when (dsh-bridge--session-activity-shown-p id)
	  (dsh-bridge--turns-changed-schedule id)))
       ((equal kind "compaction")
	(dsh-bridge--compaction-notify id event))
       ((equal kind "queue-changed")
	(when (dsh-bridge--queue-counts-store id event)
	  (dsh-bridge--prompt-walk-schedule id)))
       ((equal kind "context")
	(let ((used (alist-get 'usedTokens event))
	      (window (alist-get 'contextWindow event)))
	  (when (dsh-bridge--session-context-store id used window)
	    ;; Redraw the prompt and view headers in the same tick.
	    (force-mode-line-update t))))
       ((equal kind "plan")
	(setq dsh-bridge--session-plan
	      (assoc-delete-all id dsh-bridge--session-plan))
	(push (cons id (alist-get 'plan event)) dsh-bridge--session-plan)
	(force-mode-line-update t)
	(dsh-bridge--describe-maybe-refresh id))
       ((equal kind "goal")
	(dsh-bridge--goal-replace id (alist-get 'goal event))
	(force-mode-line-update t)
	(dsh-bridge--describe-maybe-refresh id))
       ((equal kind "goal-activation")
	(let ((activation (alist-get 'activation event)))
	  (when (member activation '("armed" "disarmed"))
	    (dsh-bridge--goal-activation-update
	     id activation (alist-get 'goalId event) (alist-get 'revision event))
	    (force-mode-line-update t)
	    (dsh-bridge--describe-maybe-refresh id))))
       ((equal kind "ask-user")
	(when-let* ((request-id (alist-get 'questionId event))
		    (questions (alist-get 'questions event)))
	  ;; A fresh question owns the terminal slot; drop any answered
	  ;; note so it cannot resurface behind the awaiting note.
	  (dsh-bridge--view-answer-note-clear id)
	  (dsh-bridge--ask-user-arrive id request-id questions)))
       ((equal kind "ask-user-resolved")
	(when (alist-get 'questionId event)
	  (dsh-bridge--ask-user-resolved id (alist-get 'questionId event)
					 (alist-get 'outcome event))))
       ((equal kind "approval")
	(when-let* ((approval-id (alist-get 'approvalId event))
		    (tool-name (alist-get 'toolName event)))
	  ;; A fresh approval owns the terminal slot; drop any answered
	  ;; note so it cannot resurface behind the awaiting note.
	  (dsh-bridge--view-answer-note-clear id)
	  (dsh-bridge--approval-arrive
	   id approval-id
	   (list :tool-name tool-name
		 :call-id (alist-get 'callId event)
		 :reason (alist-get 'reason event)
		 :detail (alist-get 'detail event)))))
       ((equal kind "approval-resolved")
	(when (alist-get 'approvalId event)
	  (dsh-bridge--approval-resolved id (alist-get 'approvalId event)
					 (alist-get 'outcome event))))))))

(defun dsh-bridge--compaction-notify (id event)
  "Handle a `compaction' SSE frame for session ID.
EVENT is the decoded frame, carrying `phase' (`start' or `end'),
`sourceCommandId' (present exactly for a manual `/compact' compaction), and
optionally `error' and `tokensReclaimed'.  Report the frame on the fitting
feedback channel, drive the header-line compaction indicator, and schedule
the refetches an `end' frame implies."
  (let* ((phase (alist-get 'phase event))
	 (manual (alist-get 'sourceCommandId event))
	 (err (alist-get 'error event))
	 (tokens (alist-get 'tokensReclaimed event)))
    ;; Header-line indicator: `start' marks the session as compacting (a
    ;; `compacting' cell appears), `end' clears the mark.
    (cond
     ((null id))
     ((equal phase "start")
      (unless (member id dsh-bridge--sessions-compacting)
	(push id dsh-bridge--sessions-compacting))
      (dsh-bridge--header-refresh))
     ((equal phase "end")
      (setq dsh-bridge--sessions-compacting
	    (delete id dsh-bridge--sessions-compacting))
      ;; The deferred `/turns' refetch runs for every `end' frame,
      ;; even a `persistence' failure.
      (dsh-bridge--turns-changed-schedule id)
      ;; Context re-seed is a forced refetch (a `context' SSE frame is
      ;; not emitted on every host), and feeds the header line.
      (run-at-time 0 nil
	(lambda (sid)
	  (dsh-bridge--fetch-context sid t)
	  (dsh-bridge--header-refresh))
	id)))
    ;; A manual compaction's `start' message is the in-flight feedback
    ;; the user asked for, and always appears; its `end' message is
    ;; suppressed (the POST 200/409 echo is the outcome channel, and
    ;; an unsuppressed end would double-report).  For automatic
    ;; compaction, `start' is silent, and `end' reports only while a
    ;; view shows the session.
    (cond
     ((equal phase "start")
      (and manual (message "dsh-bridge: compacting session context...")))
     ((or (not (equal phase "end"))
	  manual
	  (not (dsh-bridge--view-displayed-p id))))
     (err
      (message "dsh-bridge: session compaction failed: %s" err))
     ((numberp tokens)
      (message "dsh-bridge: session compacted (%s tokens reclaimed)" tokens))
     (t
      (message "dsh-bridge: session compacted")))))

(defvar dsh-bridge--sessions-changed-timer nil
  "Pending timer for a coalesced sessions-list refetch, or nil.")

(defun dsh-bridge--notification-sessions-changed ()
  "Coalesce a burst of sessions-changed frames into one roster refetch.
This works by calling `dsh-bridge--refresh-sessions' on a timer.
Frames that arrive while the timer is pending are handled together."
  (unless dsh-bridge--sessions-changed-timer
    (setq dsh-bridge--sessions-changed-timer
	  (run-at-time 0.5 nil #'dsh-bridge--refresh-sessions))))

(defun dsh-bridge--notification-receive ()
  "Receive a pending DSH push notification."
  (setq dsh-bridge--notifications-receive-pending nil)
  (funcall 'dsh-bridge-receive)) ; defined below

(defun dsh-bridge--notification-filter (_proc string)
  "Process filter for the DSH push notification network connection."
  (setq dsh-bridge--notifications-raw
	(concat dsh-bridge--notifications-raw string))
  (unless dsh-bridge--notifications-headers-done
    (when-let* ((pos (string-match "\r\n\r\n"
				   dsh-bridge--notifications-raw)))
      (setq dsh-bridge--notifications-raw
	    (substring dsh-bridge--notifications-raw (+ pos 4)))
      (setq dsh-bridge--notifications-headers-done t)))
  (when dsh-bridge--notifications-headers-done
    (let* ((decoded (dsh-bridge--chunked-decode dsh-bridge--notifications-raw))
	   (body (car decoded)))
      (setq dsh-bridge--notifications-raw (cdr decoded))
      (unless (string-empty-p body)
	(let* ((sse-str (concat dsh-bridge--notifications-sse body))
	       (parsed (dsh-bridge--sse-parse sse-str))
	       (events (car parsed)))
	  (setq dsh-bridge--notifications-sse (cdr parsed))
	  (when events
	    ;; Turn lifecycle: update the status tracker and re-render the
	    ;; matching buffers/list row.  Runs for any event batch, before the
	    ;; outbox handling below.
	    (dsh-bridge--notification-handle-events events)
	    (when (and (seq-some
			(lambda (e) (equal (alist-get 'kind e) "outbox"))
			events)
		       (not dsh-bridge--notifications-receive-pending))
	      (setq dsh-bridge--notifications-receive-pending t)
	      ;; Defer: `dsh-bridge-receive' does a synchronous pull that must
	      ;; not re-enter this filter via `accept-process-output'.
	      (run-at-time 0 nil #'dsh-bridge--notification-receive))))))))

(defun dsh-bridge--notifications-retry ()
  "Schedule a reconnect attempt for the notification listener."
  (unless (or (process-live-p dsh-bridge--notifications-process)
	      (timerp dsh-bridge--notifications-timer))
    (setq dsh-bridge--notifications-timer
	  (run-at-time 5 nil #'dsh-bridge-notifications-start))))

(defun dsh-bridge--notification-sentinel (_proc event)
  "Sentinel for the SSE notification process: reconnect on close/error."
  (unless (string-prefix-p "open" event)
    (unless (eq dsh-bridge--notifications-process 'paused)
      (dsh-bridge--notifications-retry))))

(defun dsh-bridge--notifications-connect (token)
  "Open the SSE connection and send the subscribe request."
  (let* ((parsed (url-generic-parse-url (concat dsh-bridge-url "/events")))
	 (host (url-host parsed))
	 (port (url-port parsed)))
    (setq dsh-bridge--notifications-raw "")
    (setq dsh-bridge--notifications-headers-done nil)
    (setq dsh-bridge--notifications-sse "")
    (setq dsh-bridge--notifications-process
	  (make-network-process
	   :name "dsh-bridge-notifications"
	   :host host
	   :service port
	   :family 'ipv4
	   :coding 'binary
	   :noquery t
	   :filter #'dsh-bridge--notification-filter
	   :sentinel #'dsh-bridge--notification-sentinel))
    (process-send-string
     dsh-bridge--notifications-process
     (format "GET %s?token=%s%s HTTP/1.1\r\nHost: %s:%d\r\nAccept: text/event-stream\r\n\r\n"
	     (url-filename parsed) (url-hexify-string token)
	     ;; Declare a non-answering posture so the host delegates an
	     ;; approval to the web UI instead of claiming it for a client
	     ;; that has opted out of deciding (`answer=0').
	     (if (eq dsh-bridge-approval-answer 'notify-only) "&answer=0" "")
	     host port))))

(defun dsh-bridge-notifications-start (&optional respect-pause)
  "Enable the DSH bridge notification listener.
If called non-interactively with RESPECT-PAUSE non-nil, do nothing if
the listener was paused by the user (i.e., do not resume it)."
  (interactive)
  (unless (and respect-pause
	       (eq dsh-bridge--notifications-process 'paused))
    (when (timerp dsh-bridge--notifications-timer)
      (cancel-timer dsh-bridge--notifications-timer)
      (setq dsh-bridge--notifications-timer nil))
    (unless (process-live-p dsh-bridge--notifications-process)
      (let ((token (dsh-bridge--token)))
	(if (null token)
	    (dsh-bridge--notifications-retry)
	  (condition-case nil
	      (dsh-bridge--notifications-connect token)
	    (error (dsh-bridge--notifications-retry))))))))

(defun dsh-bridge-notifications-stop ()
  "Pause the DSH bridge notification listener.
To restart it, call `dsh-bridge-notifications-start'."
  (interactive)
  (let ((proc dsh-bridge--notifications-process))
    ;; Latch the pause before `delete-process': it runs the sentinel
    ;; synchronously, and the sentinel must not re-arm a reconnect for a
    ;; listener the user just paused.
    (setq dsh-bridge--notifications-process 'paused)
    (when (timerp dsh-bridge--notifications-timer)
      (cancel-timer dsh-bridge--notifications-timer)
      (setq dsh-bridge--notifications-timer nil))
    (when (process-live-p proc)
      (delete-process proc))))

;;; Bridge requests

(defun dsh-bridge--extra-headers (payload)
  "Return HTTP header alist for request with PAYLOAD (nil for no body).
Include the Authorization header if a bearer token is known."
  (let ((token (dsh-bridge--token)))
    (append (and payload '(("Content-Type" . "application/json")))
	    (and token `(("Authorization" . ,(concat "Bearer " token)))))))

(defun dsh-bridge--path (path session-id)
  "Return PATH with an optional ?sessionId= query parameter."
  (if session-id
      (format "%s?sessionId=%s" path (url-hexify-string session-id))
    path))

(defun dsh-bridge--error-message (status http-status alist)
  "Return an error message for a failed request, or nil on success.
STATUS is the url-retrieve status plist, HTTP-STATUS is the HTTP status
code or nil, and ALIST is the decoded JSON body or nil."
  (let ((transport-error (plist-get status :error)))
    (cond
     (transport-error (format "request failed: %s" transport-error))
     ((and http-status (>= http-status 400))
      (format "HTTP %s: %s" http-status
	      (or (alist-get 'error alist) "error")))
     ((and alist (assq 'error alist)) (alist-get 'error alist))
     (t nil))))

;; `dsh-bridge--parse-json-body' maps JSON false to nil, while the SSE
;; decoder leaves it as `:false`.  Callers that must distinguish a
;; present false from an absent key test key presence separately.
(defun dsh-bridge--json-false-p (value)
  "Whether VALUE is either nil or `:false'."
  (or (null value) (eq value :false)))

(defun dsh-bridge--parse-json-body (body)
  "Decode JSON BODY as an alist, or nil when it is not a JSON object.
Arrays decode as lists, and JSON null/false become nil."
  (ignore-errors
    (json-parse-string body :object-type 'alist :array-type 'list
		       :null-object nil :false-object nil)))

(defun dsh-bridge--http (method path payload)
  "Send a METHOD request to PATH via synchronous HTTP.
PAYLOAD is an alist encoded as JSON (for POST) or nil (for GET).

The return value is a list (URL-STATUS BODY HTTP-STATUS), where:
- URL-STATUS is nil on a completed request (whatever the HTTP status) or
  an `:error' plist on a transport failure/timeout.
- BODY is the raw UTF-8 response body (\"\" if the response has none).
- HTTP-STATUS is the response status code, or nil if none was received."
  ;; Start the notification listener before the plugin check:
  ;; `dsh-bridge--ensure-plugin' can diagnose or error, and the status
  ;; tracker must hear `turn-start'/'turn-complete' regardless.
  (dsh-bridge-notifications-start t)
  (dsh-bridge--ensure-plugin)
  (let ((url-request-method method)
	(url-request-data
	 (and payload (encode-coding-string (json-encode payload) 'utf-8)))
	(url-request-extra-headers (dsh-bridge--extra-headers payload)))
    (let (response err)
      (condition-case e
	  (setq response (dsh-bridge--url-retrieve-synchronously
			  (concat dsh-bridge-url path)))
	(error (setq err e)))
      (cond
       (err
	(dsh-bridge--note-request-failure)
	`((:error ,(error-message-string err)) nil nil))
       ((null response)
	(dsh-bridge--note-request-failure)
	'((:error "request timed out") nil nil))
       (t
	(let ((http-status (car response))
	      (body (cdr response)))
	  (when (memq http-status '(401 404))
	    (dsh-bridge--note-request-failure))
	  (list nil body http-status)))))))

(defun dsh-bridge--request (method path payload)
  "Send a synchronous METHOD request to PATH, and return (STATUS . ALIST).
STATUS is the HTTP status code, or nil on transport failure.
ALIST is the decoded JSON object (with JSON null/false turned into nil,
and arrays into lists), or nil if the body is not a JSON object.  Any
transport failure is reported as (nil . nil)."
  (pcase-let ((`(,url-status ,body ,http-status)
	       (dsh-bridge--http method path payload)))
    (if url-status
	(cons nil nil)
      (cons http-status (dsh-bridge--parse-json-body body)))))

(defun dsh-bridge--http-async (method path payload callback)
  "Send a METHOD request to PATH via asynchronous HTTP.
PAYLOAD is an alist encoded as JSON (for POST) or nil (for GET).

CALLBACK is called with (URL-STATUS BODY HTTP-STATUS), the same triple
`dsh-bridge--http' returns, once the response has been read; this
function returns as soon as the request is on the wire.  The callback
runs with the response buffer current, and that buffer is killed
afterwards.  A request that draws no response at all leaves CALLBACK
uncalled; there is no client-side deadline."
  (dsh-bridge-notifications-start t)
  (dsh-bridge--ensure-plugin)
  (let ((url-request-method method)
	(url-request-data
	 (and payload (encode-coding-string (json-encode payload) 'utf-8)))
	(url-request-extra-headers (dsh-bridge--extra-headers payload))
	(url-http-attempt-keepalives nil))
    (let ((started
	   (condition-case e
	       (url-retrieve
		(concat dsh-bridge-url path)
		;; Decide the outcome from the response buffer, not the
		;; callback's status plist, exactly as on the synchronous
		;; path: an HTTP error such as a 409 arrives with an
		;; `:error' plist yet a perfectly readable body.
		(lambda (_status)
		  (let ((buffer (current-buffer)))
		    (unwind-protect
			(let* ((response (dsh-bridge--parse-response buffer))
			       (http-status (car response))
			       (body (cdr response)))
			  (when (memq http-status '(401 404))
			    (dsh-bridge--note-request-failure))
			  (funcall callback nil body http-status))
		      (kill-buffer buffer))))
		nil t)
	     (error
	      ;; A synchronous failure to even start the request, most often
	      ;; a refused connection.
	      (dsh-bridge--note-request-failure)
	      (funcall callback `(:error ,(error-message-string e)) nil nil)
	      'reported))))
      ;; `url-retrieve' answers nil for a URL no loader handles; the
      ;; callback would otherwise never run and the failure go unsaid.
      (when (null started)
	(dsh-bridge--note-request-failure)
	(funcall callback '(:error "request not handled") nil nil)))))

(defun dsh-bridge--request-async (method path payload callback)
  "Send an asynchronous METHOD request to PATH, reporting to CALLBACK.
CALLBACK is called with (STATUS . ALIST), matching `dsh-bridge--request',
once the response has been read; this function returns first.  Any
transport failure is reported as (nil . nil)."
  (dsh-bridge--http-async
   method path payload
   (lambda (_url-status body http-status)
     (funcall callback
	      (cons http-status (dsh-bridge--parse-json-body body))))))

(defun dsh-bridge--fetch-sessions ()
  "Fetch the DSH session roster and return (STATUS . SESSIONS).
STATUS is the HTTP status, or nil on a transport failure.  SESSIONS is
the decoded session data, in the format of `dsh-bridge--sessions-cache'.
Also, update `dsh-bridge--sessions-cache' with the results.

SESSIONS may be nil if the roster is empty, or when the response has no
`sessions' key; callers can distinguish between the two cases by
checking STATUS for a failed request."
  (let* ((revisions dsh-bridge--status-revision)
	 (result (dsh-bridge--request "GET" "/sessions" nil))
	 (status (car result))
	 (sessions (and (eq status 200)
			(cdr (assq 'sessions (cdr result))))))
    (when (eq status 200)
      (setq dsh-bridge--sessions-cache sessions)
      ;; Update session status trackers.  Each session's `running' flag
      ;; becomes its live status; unlisted sessions are dropped.  A frame
      ;; handled during the request outranks this snapshot, so a session
      ;; whose revision moved keeps the frame's status, and one the roster
      ;; omits is pruned only if no frame has touched it since.
      (let ((seen '()) id)
	(dolist (session sessions)
	  (when (setq id (alist-get 'id session))
	    (push id seen)
	    (dsh-bridge--status-set-if-unmoved
	     revisions id
	     (if (alist-get 'running session) 'running 'idle))))
	(setq dsh-bridge--session-status
	      (seq-filter (lambda (entry)
			    (or (member (car entry) seen)
				(dsh-bridge--status-moved-p revisions (car entry))))
			  dsh-bridge--session-status))
	;; A recorded resolution absent from the roster names a
	;; deleted session, and a recorded resolution the roster
	;; reports archived names one that is no longer a run target.
	;; Either way, the record must not keep shadowing the replica.
	(let ((resolved (car-safe dsh-bridge--last-resolved-active)))
	  (when (or (not (member resolved seen))
		    (eq t (alist-get 'archived
				     (dsh-bridge--session-for-id resolved))))
	    (setq dsh-bridge--last-resolved-active nil)))
	;; Drop the pinned target when the roster reports it archived.
	(and dsh-bridge-pinned-target
	     (eq t (alist-get 'archived (dsh-bridge--session-for-id
					 dsh-bridge-pinned-target)))
	     (dsh-bridge--set-pinned-target nil))))
    (cons status sessions)))

(defun dsh-bridge--refresh-sessions ()
  "Fetch the sessions roster, if needed.
This function is called, on a timer, after a sessions-changed frame
arrives from the host.  If there exists a live DSH-Sessions buffer,
DSH-View or DSH-Prompt buffer, fetch the roster again.  After a
successful fetch, refill any existing DSH-Sessions buffer."
  (setq dsh-bridge--sessions-changed-timer nil) ; reset refresh timer
  (when (or (dsh-bridge--sessions-buffer)
	    (seq-some (lambda (buffer)
			(with-current-buffer buffer
			  (or (derived-mode-p 'dsh-bridge-view-mode)
			      (derived-mode-p 'dsh-bridge-prompt-mode))))
		      (buffer-list)))
    (let ((fetch (dsh-bridge--fetch-sessions)))
      (when (eq (car fetch) 200)
	(when-let* ((buffer (dsh-bridge--sessions-buffer)))
	  (with-current-buffer buffer
	    (dsh-bridge--sessions-fill (cdr fetch))))))))

;;; Session cache

(defun dsh-bridge--session-for-id (id)
  "Return the session data for session ID, or nil.
This is the `dsh-bridge--sessions-cache' entry with `id' matching ID.
See `dsh-bridge--sessions-cache' for the session data format."
  (dsh-bridge--find-by-id id dsh-bridge--sessions-cache))

(defun dsh-bridge--cache-last-active ()
  "Return the cached id of the most recently active live session, or nil.
This replicates DSH's last-active algorithm: newest event time, falling
back to creation time among live sessions.  Archived sessions are
skipped even if still live."
  (let ((best nil) (best-time -1.0))
    (dolist (s dsh-bridge--sessions-cache best)
      (when (and (alist-get 'live s)
		 (not (eq t (alist-get 'archived s))))
	(let ((t0 (or (alist-get 'lastActive s) (alist-get 'createdAt s) 0)))
	  (when (> t0 best-time)
	    (setq best-time t0)
	    (setq best (alist-get 'id s))))))))

(defun dsh-bridge--session-update-last-active (session-id time)
  "Update SESSION-ID's `lastActive' in the sessions cache to TIME.
TIME is a ms-epoch for the turn frame's `time' field, or nil to leave
the value unchanged.  If SESSION-ID is not in the cache, do nothing."
  (when time
    (when-let* ((session (dsh-bridge--session-for-id session-id)))
      (setf (alist-get 'lastActive session) time))))

(defun dsh-bridge--record-last-resolved (alist)
  "Record the session ALIST the host resolved for a nil-target request.
Advisory display cache only (see `dsh-bridge--last-resolved-active')."
  (when-let* ((id (alist-get 'sessionId alist)))
    (setq dsh-bridge--last-resolved-active
	  (cons id (or (alist-get 'title alist)
		       (dsh-bridge--session-label id))))))

(defun dsh-bridge--apply-session-directory (session-id cwd &optional buffer)
  "Set BUFFER's `default-directory' to SESSION-ID's workspace.
If BUFFER is nil, act on the current buffer.  CWD, if non-nil, overrides
the working directory stored in the sessions cache.  If there is no
appropriate directory, do nothing."
  (let* ((buf (or buffer (current-buffer)))
	 (dir cwd))
    ;; If CWD is not supplied, try filling it from session data.
    (and (null dir) session-id
	 (setq dir (alist-get 'cwd (dsh-bridge--session-for-id session-id))))
    (and dir (buffer-live-p (get-buffer buf))
	 (with-current-buffer buf
	   (setq default-directory (file-name-as-directory dir))))))

;;; Session labels

(defconst dsh-bridge--label-display-cap 40
  "Maximum display width, in columns, of a DSH session label.
Echo-area and error messages cap a label here, and the DSH-Sessions
buffer uses it as the width of its Session column.")

(defun dsh-bridge--session-label (session &optional no-default add-face trim)
  "Return the display label for SESSION.
SESSION should be a string (a session ID), or a session data alist in
the format described in `dsh-bridge--sessions-cache'.

The label is the session's title, else \"[Untitled Session]\".  A bare
id with no cached row labels as the id itself, since that is the only
name there is.  If NO-DEFAULT is non-nil, an untitled session labels as
nil instead of the placeholder.

If ADD-FACE is non-nil, add a `face' text property corresponding to the
session's display role: `dsh-bridge-session-untitled-face' for a
placeholder, `dsh-bridge-session-pinned-face' for a pinned session, and
`dsh-bridge-session-default-face' otherwise.

If TRIM is non-nil, trim the label to `dsh-bridge--label-display-cap'
display columns."
  (let (alist id title)
    (if (stringp session)
	(setq alist (dsh-bridge--session-for-id session) id session)
      (setq alist session id (alist-get 'id session)))
    (setq title (dsh-bridge--normalized-string (alist-get 'title alist)))
    ;; With no cached row at all, the id string is the only name there is.
    (unless (or title alist)
      (setq title (dsh-bridge--normalized-string id)))
    (cond
     (title
      (when trim
	(setq title (truncate-string-to-width
		     title dsh-bridge--label-display-cap nil nil t)))
      (if add-face
	  (propertize title 'face
		      (if (and id (equal id dsh-bridge-pinned-target))
			  'dsh-bridge-session-pinned-face
			'dsh-bridge-session-default-face))
	title))
     (no-default nil)
     (add-face
      (propertize "[Untitled Session]"
		  'face 'dsh-bridge-session-untitled-face))
     (t "[Untitled Session]"))))

(defvar-keymap dsh-bridge--session-link-map
  :doc "Local keymap for clickable session labels in header lines."
  "<header-line> <mouse-1>" #'dsh-bridge-describe-session-at-mouse)

(defun dsh-bridge--session-link (string session-id)
  "Return STRING propertized as a clickable describe link for SESSION-ID.
A nil or empty STRING, or a nil SESSION-ID, is returned unchanged."
  (if (and session-id (dsh-bridge--normalized-string string))
      (propertize string
		  'mouse-face 'highlight
		  'help-echo "mouse-1: describe this session"
		  'dsh-bridge-session-id session-id
		  'keymap dsh-bridge--session-link-map)
    string))

(defun dsh-bridge--relative-age (ts &optional now)
  "Return a compact relative age string for ms-epoch timestamp TS.
Matches DSH conventions (\"now\", \"5min\", \"3h\", \"2d\", \"4mo\", \"1y\").
NOW is the reference time in seconds, defaulting to the current time."
  (let* ((now (or now (float-time)))
	 (secs (max 0 (- now (/ ts 1000.0)))))
    (cond
     ((< secs 60) "now")
     ((< secs 3600) (format "%dmin" (floor (/ secs 60))))
     ((< secs 86400) (format "%dh" (floor (/ secs 3600))))
     ((< secs (* 30 86400)) (format "%dd" (floor (/ secs 86400))))
     ((< secs (* 365 86400)) (format "%dmo" (floor (/ secs (* 30 86400)))))
     (t (format "%dy" (floor (/ secs (* 365 86400))))))))

(defun dsh-bridge--format-clock (ms &optional now)
  "Format ms-epoch MS as a compact wall clock, e.g. \"9/14 21:44\".
A year prefix is added when MS does not fall in NOW's calendar year;
NOW defaults to the current time."
  (let* ((then (decode-time (seconds-to-time (/ ms 1000.0))))
	 (now (decode-time (or now (current-time))))
	 (year (nth 5 then)))
    (format "%s%d/%d %02d:%02d"
	    (if (= year (nth 5 now)) "" (format "%d-" year))
	    (nth 4 then) (nth 3 then) (nth 2 then) (nth 1 then))))

(defun dsh-bridge--workspace-label (session)
  "Return a string labeling the workspace for SESSION.
SESSION should be an alist; see `dsh-bridge--sessions-cache'.  The
workspace label is, in order of availability, the title, cwd basename,
raw cwd, or an empty string."
  (or (dsh-bridge--normalized-string (alist-get 'workspace session))
      (let ((cwd (alist-get 'cwd session)))
	(and (stringp cwd) (not (string-empty-p cwd))
	     (let ((base (file-name-nondirectory (directory-file-name cwd))))
	       (and (not (string-empty-p base)) base))))
      (or (alist-get 'cwd session) "")))

;;; Buffer naming

(defun dsh-bridge--session-buffer-base-name (kind session-id)
  "Return a candidate name for a session-specific DSH buffer.
KIND should be \"View\" or \"Prompt\", corresponding to a DSH-View or
DSH-Prompt buffer respectively.  SESSION-ID is the target session id.
The name is derived from KIND and the session's display label."
  (let ((label (dsh-bridge--session-label session-id nil nil t)))
    (if (dsh-bridge--normalized-string label)
	(setq label (replace-regexp-in-string "[\n\r\t]" " " label))
      (setq label "[Untitled Session]"))
    (format "*DSH-%s: %s*" kind label)))

(defun dsh-bridge--name-buffer-for-session (buffer session-id)
  "Rename BUFFER automatically for DSH session SESSION-ID.
The buffer should already be a DSH-View or DSH-Prompt buffer.
Its name is changed to account for SESSION-ID's display label."
  (with-current-buffer buffer
    (when-let* ((kind (cond
		       ((derived-mode-p 'dsh-bridge-view-mode)
			"View")
		       ((derived-mode-p 'dsh-bridge-prompt-mode)
			"Prompt"))))
      (let ((name (dsh-bridge--session-buffer-base-name kind session-id)))
	(unless (equal name (buffer-name))
	  (setq name (generate-new-buffer-name name))
	  (rename-buffer name t))
	(setq-local dsh-bridge--auto-name name)))))

(defun dsh-bridge--buffer-auto-named-p ()
  "Whether the current buffer still has its last automatic name."
  (and dsh-bridge--auto-name
       (equal (buffer-name) dsh-bridge--auto-name)))

;;; Session targeting

(defun dsh-bridge--effective-session (&optional buffer nodefault require)
  "The session id BUFFER acts on, or nil for last-active.
If BUFFER is nil, it defaults to the current buffer.

For a DSH-View, DSH-Describe buffer, or DSH-Inspector, this is the bound
session from which the buffer was derived.  For a DSH-Prompt buffer,
this is the bound session, falling back on the pinned target if unbound.
For a DSH-Sessions buffer, this is the session at point, if any.

If NODEFAULT is non-nil, skip the pinned-target fallback.
If REQUIRE is non-nil, signal a `user-error' instead of returning nil.

This function serves as the resolution path for helpers and internal
callers.  User-facing session verbs consult the menu focus first, and
fall back here if no menu is open."
  (with-current-buffer (or buffer (current-buffer))
    (let ((session (cond
		    ((derived-mode-p 'dsh-bridge-prompt-mode)
		     dsh-bridge--prompt-session)
		    ((derived-mode-p 'dsh-bridge-view-mode)
		     dsh-bridge--view-content-session)
		    ((derived-mode-p 'dsh-bridge-describe-mode)
		     dsh-bridge--describe-session)
		    ((derived-mode-p 'dsh-bridge-inspector-mode)
		     (dsh-bridge-inspector-session))
		    ((derived-mode-p 'dsh-bridge-sessions-mode)
		     (tabulated-list-get-id)))))
      (unless (or session nodefault)
	(setq session dsh-bridge-pinned-target))
      (if (and require (null session))
	  (user-error "dsh-bridge: no session to act on")
	session))))

;; The focus is the session presented by the open `dsh-bridge' menu as
;; the target.  Session mutators use `dsh-bridge--confirmed-session'
;; to avoid targeting a session that is just an advisory guess.
;; Helpers and internal callers use `dsh-bridge--effective-session',
;; which ignores the focus.

(defun dsh-bridge--focus-session ()
  "Return the DSH session for a command to act on, or nil.
This is the open dispatcher's focus, if any, else the current buffer's
effective session.  Unlike `dsh-bridge--confirmed-session', advisory
sessions (guesses based on which session was last active) are allowed."
  (or (car dsh-bridge--focus)
      (dsh-bridge--effective-session)))

(defun dsh-bridge--confirmed-session (&optional noerror)
  "Return the session a session-mutating command may act on.
This is the open dispatcher's focus when its provenance is `pinned',
`buffer', or `cycled'.  A focus that is only an `advisory' last-active
guess, or a menu whose focus is nil (naming no session at all), signals
a `user-error'.  With no menu open, fall back on the REQUIRE form of
`dsh-bridge--effective-session'.

If NOERROR is non-nil, return nil instead of signaling."
  (let ((focus (car-safe dsh-bridge--focus)))
    (cond
     ((null focus)
      (if dsh-bridge--dispatcher-roster
	  (unless noerror
	    (user-error "dsh-bridge: no sessions available"))
	(dsh-bridge--effective-session nil nil (not noerror))))
     ((eq (cdr dsh-bridge--focus) 'advisory)
      (unless noerror
	(user-error "dsh-bridge: target session is an unconfirmed guess; \
confirm or pin it first")))
     (t focus))))

(defun dsh-bridge--session-for-command (prompt)
  "Return the session an interactive session command should act on.
With no prefix argument, this is `dsh-bridge--focus-session': the open
dispatcher's focus, else the current buffer's effective session.

With a prefix argument, the user chooses explicitly: a DSH-Sessions row
at point wins without prompting, and otherwise the session id is read
with PROMPT."
  (cond
   ((not current-prefix-arg)
    (dsh-bridge--focus-session))
   ((derived-mode-p 'dsh-bridge-sessions-mode)
    (or (tabulated-list-get-id)
	(dsh-bridge--read-session-id prompt)))
   (t
    (dsh-bridge--read-session-id prompt))))

(defun dsh-bridge--dispatcher-init (force-fetch)
  "Initialize the state for the DSH bridge transient dispatcher.
Seed the session roster first; a warm `dsh-bridge--sessions-cache' is
taken on faith unless FORCE-FETCH is non-nil.  Otherwise fetch it.
Update `dsh-bridge--dispatcher-roster' with `ok', `empty', or
`unreachable'.

Next, snapshot the cycling order and set `dsh-bridge--focus' to the
pinned target, the invoking buffer's own binding, or the advisory
last-active guess, in that order of precedence."
  ;; Try to ensure the sessions cache is seeded:
  (if (and dsh-bridge--sessions-cache (not force-fetch))
      (setq dsh-bridge--dispatcher-roster 'ok)
    ;; Sessions cache is empty, so fetching.  Suppress the plugin
    ;; diagnosis: a menu open should not warn.
    (let ((dsh-bridge--plugin-diagnosed t)
	  (dsh-bridge-timeout dsh-bridge-roster-timeout))
      (setq dsh-bridge--dispatcher-roster
	    (condition-case nil
		(progn
		  (dsh-bridge--ensure-plugin)
		  (let ((fetch (dsh-bridge--fetch-sessions)))
		    (if (eq (car fetch) 200)
			(if (cdr fetch) 'ok 'empty)
		      'unreachable)))
	      (error 'unreachable)))))
  ;; Snapshot the cycle order before resolving the focus: the advisory
  ;; guess is the newest session of that snapshot.
  (dsh-bridge--dispatcher-cycle-init)
  (let ((buffer (or (bound-and-true-p transient--original-buffer)
		    (current-buffer)))
	session)
    (cond
     ((setq session dsh-bridge-pinned-target)
      (setq dsh-bridge--focus (cons session 'pinned)))
     ((setq session (dsh-bridge--effective-session buffer t))
      (setq dsh-bridge--focus (cons session 'buffer)))
     (t
      (setq session (or (car-safe dsh-bridge--last-resolved-active)
			(dsh-bridge--cache-last-active)
			(car dsh-bridge--focus-cycle)))
      ;; A nil guess must still store: otherwise an init that names no
      ;; session would leave the previous init's focus in place.
      (setq dsh-bridge--focus (and session (cons session 'advisory)))))))

(defun dsh-bridge--dispatcher-cycle-init ()
  "Snapshot the cycle set for the open dispatcher.
The set is every non-archived roster session, live or cold, newest
first; it excludes a row with no id.  The activity time is folded here,
once per session, rather than re-scanned inside the sort predicate.
Returns the snapshot of session ids."
  (let* ((pair-fun (lambda (session)
		     ;; Return (id . date) for sorting by date
		     (unless (alist-get 'archived session)
		       (let ((id (alist-get 'id session)))
			 (when (stringp id)
			   (cons id (or (alist-get 'lastActive session)
					(alist-get 'createdAt session)
					0)))))))
	 (pairs (delq nil (mapcar pair-fun dsh-bridge--sessions-cache)))
	 (sorter (lambda (a b)
		   (if (= (cdr a) (cdr b))
		       (string-lessp (car a) (car b))
		     (> (cdr a) (cdr b))))))
    (setq dsh-bridge--focus-cycle (mapcar #'car (sort pairs sorter)))))

(defun dsh-bridge--cycle-index (&optional session)
  "Return the 0-based position of SESSION in the cycle set, or nil.
SESSION defaults to the focus's session.  A session outside the
snapshot (newly created, or pinned from outside the roster) has no
position."
  (let ((id (or session (car dsh-bridge--focus))))
    (and id (seq-position dsh-bridge--focus-cycle id #'equal))))

;;; Reading sessions from the minibuffer

(defun dsh-bridge--session-annotation (session &optional no-workspace)
  "One-line completion annotation for SESSION: workspace, running, age.
With NO-WORKSPACE, omit the workspace label, for a candidate that is
already the workspace."
  (let* ((ts (or (alist-get 'lastActive session)
		 (alist-get 'createdAt session) 0))
	 (parts (seq-filter
		 (lambda (part) (and part (not (string-empty-p part))))
		 (list (unless no-workspace
			 (dsh-bridge--workspace-label session))
		       (and (alist-get 'running session) "running")
		       (dsh-bridge--relative-age ts)))))
    (format "\t %s" (string-join parts " · "))))

(defun dsh-bridge--completion-table (choices annotate)
  "Return a completion table over CHOICES: an alist of (STRING . VALUE).
ANNOTATE is called with a candidate's VALUE and returns its annotation
string, or nil when it has none."
  (lambda (string pred action)
    (if (eq action 'metadata)
	`(metadata
	  (annotation-function
	   . ,(lambda (choice)
		(let ((c (assoc choice choices)))
		  (and c (funcall annotate (cdr c)))))))
      (complete-with-action action choices string pred))))

(defun dsh-bridge--group-annotation (sessions)
  "Annotation for a title shared by several SESSIONS.
Names the suffixes the follow-up prompt will offer, so the degeneracy is
visible before the user commits to it."
  (let* ((suffixes (cdr (dsh-bridge--disambiguation-suffixes sessions)))
	 (shown (if (> (length suffixes) 4)
		    (append (seq-take suffixes 4) (list "…"))
		  suffixes)))
    (format "\t %d sessions — choose: %s"
	    (length sessions) (string-join shown ", "))))

(defun dsh-bridge--id-tail (id &optional length)
  "A stable suffix of session id ID, for display disambiguation.
DSH ids are \"session-<uuid>\", so the leading characters are identical.
LENGTH defaults to 6; a longer tail is used when 6 would collide."
  (let ((n (min (or length 6) (length id))))
    (substring id (- (length id) n))))

(defun dsh-bridge--distinct-id-tails (sessions)
  "Shortest id tails for SESSIONS that are pairwise distinct.
SESSIONS are assumed to have distinct ids, so the full id always works."
  (let* ((ids (mapcar (lambda (s) (alist-get 'id s)) sessions))
	 (maxlen (apply #'max 1 (mapcar #'length ids)))
	 (len 1)
	 tails)
    (while (and (<= len maxlen)
		(progn
		  (setq tails (mapcar (lambda (id) (dsh-bridge--id-tail id len)) ids))
		  (/= (length tails) (length (seq-uniq tails)))))
      (setq len (1+ len)))
    tails))

(defun dsh-bridge--disambiguation-suffixes (sessions)
  "Distinct display suffixes for SESSIONS (which share a title).
Return (KIND . SUFFIXES).  KIND is `workspace' when the sessions'
workspace labels are all distinct and non-empty, and SUFFIXES are those
labels; otherwise KIND is `id' and SUFFIXES are the shortest id tails
that stay pairwise distinct."
  (let ((labels (mapcar #'dsh-bridge--workspace-label sessions)))
    (if (and (= (length labels) (length (seq-uniq labels)))
	     (not (seq-some #'string-empty-p labels)))
	(cons 'workspace labels)
      (cons 'id (dsh-bridge--distinct-id-tails sessions)))))

(defun dsh-bridge--show-choices-later ()
  "Arrange for the active minibuffer's completions to appear immediately."
  (let ((window (active-minibuffer-window)))
    (and window
	 (with-current-buffer (window-buffer window) completion-auto-help)
	 (with-selected-window window (minibuffer-completion-help)))))

(defun dsh-bridge--read-ambiguous-session (title sessions)
  "Read one of SESSIONS (which share TITLE) via a second completing-read.
The candidates are built from the sessions' distinguishing suffixes:
workspace labels, else id tails.  Return the chosen session id."
  (let* ((disamb (dsh-bridge--disambiguation-suffixes sessions))
	 (is-workspace (eq (car disamb) 'workspace))
	 (suffixes (cdr disamb))
	 (choices (seq-mapn (lambda (s suffix) (cons suffix s))
			    sessions suffixes))
	 (prompt (if is-workspace
		     (format "Which workspace for %S? " title)
		   (format "Which session named %S? " title)))
	 (table (dsh-bridge--completion-table
		 choices
		 (lambda (session)
		   (dsh-bridge--session-annotation session is-workspace))))
	 (chosen (minibuffer-with-setup-hook
		     #'dsh-bridge--show-choices-later
		   (completing-read prompt table nil t))))
    (alist-get 'id (cdr (assoc chosen choices)))))

(defun dsh-bridge--session-groups (sessions)
  "Group SESSIONS into an alist (TITLE . SESSIONS), one entry per title.
Untitled sessions are dropped.	Titles and the sessions within each group
keep the roster's order."
  (let (groups title cell)
    (dolist (session sessions)
      (when (setq title (dsh-bridge--session-label session t))
	(if (setq cell (assoc title groups))
	    (setcdr cell (append (cdr cell) (list session)))
	  (push (cons title (list session)) groups))))
    (nreverse groups)))

(defun dsh-bridge--read-session-id (prompt &optional default-session-id)
  "Read a session id via completing-read, disambiguating duplicate titles.
Any session title that is shared by multiple sessions is offered once
during the initial completing-read, and choosing it prompts again to
disambiguate.  Untitled sessions are not offered for completion.

PROMPT should not include the final colon and space; it is passed to
`format-prompt' together with the default title.

If DEFAULT-SESSION-ID is non-nil, offer that session's title as the
default.  If the accepted default is not unique, that still goes through
the disambiguation prompt."
  (let* ((sessions (cdr (dsh-bridge--fetch-sessions)))
	 (groups (or (dsh-bridge--session-groups sessions)
		     (user-error "dsh-bridge: no sessions available")))
	 (table (dsh-bridge--completion-table
		 groups
		 (lambda (g)
		   (cond ((null g) nil) ; ignore untitled sessions
			 ((cdr g) (dsh-bridge--group-annotation g))
			 (t (dsh-bridge--session-annotation (car g)))))))
	 (default-session (when default-session-id
			    (dsh-bridge--find-by-id default-session-id
						    sessions)))
	 (default-title (when default-session
			  (dsh-bridge--normalized-string
			   (alist-get 'title default-session))))
	 (title (completing-read (format-prompt prompt default-title)
				 table nil t nil nil default-title))
	 (group (cdr (assoc title groups))))
    (cond
     ((null group) nil)
     ((null (cdr group)) (alist-get 'id (car group)))
     (t (dsh-bridge--read-ambiguous-session title group)))))

;;; Workspace selection

(defun dsh-bridge--read-ambiguous-workspace (label workspaces)
  "Read one of WORKSPACES (which share display LABEL) via a second prompt.
Each candidate is annotated with its path, and the chosen workspace's id is
returned.  This is reachable only if the roster already holds duplicate
titles; create and rename both refuse to add one."
  (let* ((choices (mapcar (lambda (w)
			    (cons (format "%s — %s" label (alist-get 'path w)) w))
			  workspaces))
	 (answer (completing-read (format "Which %S? " label) choices nil t)))
    (alist-get 'id (cdr (assoc answer choices)))))

(defun dsh-bridge--get-workspaces ()
  "Fetch and return the DSH workspace roster.
Signal an error if the retrieval fails."
  (let* ((result (dsh-bridge--request "GET" "/workspaces" nil))
	 (status (car-safe result)))
    (unless (eq status 200)
      (error "dsh-bridge: %s"
	     (or (dsh-bridge--error-message nil status (cdr-safe result))
		 "failed to list workspaces")))
    (alist-get 'workspaces (cdr result))))

(defun dsh-bridge--read-workspace (prompt session-id)
  "Read a DSH workspace from the minibuffer, prompting with PROMPT.
This function fetches a fresh copy of the workspace roster from the DSH
bridge.  The PROMPT string should not include the final colon and space.
SESSION-ID is the id for a reference session whose workspace is offered
as the default, or nil to offer none.  Return the id of an existing
workspace, or (PATH . TITLE) if the user specifies a new workspace.

Completion candidates are the names of existing workspaces, falling back
on their paths.  An empty or whitespace-only answer accepts the default
when one is available, and is rejected otherwise.  If the user enters a
workspace name shared by more than one existing workspace, prompt again
to disambiguate (see `dsh-bridge--read-ambiguous-workspace').  If the
user enters a non-existing workspace name, prompt again for a directory
for the new workspace."
  (let* ((workspaces (dsh-bridge--get-workspaces))
	 (choices (mapcar (lambda (w)
			    (cons (or (alist-get 'title w)
				      (alist-get 'path w))
				  w))
			  workspaces))
	 ;; Try offering a default: the workspace for the dispatcher's
	 ;; focus, or the session at point in a DSH-Sessions buffer.
	 (row (and session-id (dsh-bridge--session-for-id session-id)))
	 (ref-id (and row (alist-get 'workspaceId row)))
	 (default (and ref-id (dsh-bridge--find-by-id ref-id workspaces)))
	 (label (or (alist-get 'title default)
		    (alist-get 'path default)))
	 (def-label (and label
			 (truncate-string-to-width label 40 nil nil "...")))
	 (answer (completing-read (format-prompt prompt def-label)
				  choices))
	 (trimmed (string-trim answer))
	 (matches (and (not (string-empty-p trimmed))
		       (seq-filter (lambda (w)
				     (or (equal (alist-get 'title w) trimmed)
					 (equal (alist-get 'path w) trimmed)))
				   workspaces))))
    ;; As workspace labels can be ambiguous, we use `completing-read'
    ;; in a non-standard way: omit its DEF argument, and if the user
    ;; submits empty input, map that to the default workspace ID.
    (cond
     ((string-empty-p trimmed)
      (unless default
	(user-error "A workspace name is required"))
      ref-id)
     ;; If there's one exact match, return it.
     ((= (length matches) 1) (alist-get 'id (car matches)))
     ;; If there are multiple matches, disambiguate.
     ((> (length matches) 1)
      (dsh-bridge--read-ambiguous-workspace trimmed matches))
     ;; If the user supplied a non-empty but non-existent workspace
     ;; name, that's a new workspace: read the directory for it.
     (t
      (let* ((dir (read-directory-name "Directory for new workspace: "
				       default-directory))
	     (path (expand-file-name dir)))
	(unless (file-directory-p path)
	  (user-error "Directory does not exist"))
	(cons path trimmed))))))

;;; Prompt history

;; In a DSH-Prompt buffer, M-n/M-p walks through the prompt history of
;; the bound buffer.  We track historical prompts by id; the text is
;; stored on the host and fetched on demand.  Any unsent draft prompt
;; in each DSH-Prompt buffer is stashed when the user starts walking,
;; and restored upon walking back to the front.

(defvar dsh-bridge--prompt-walk-timers nil
  "Alist of (SESSION-ID . TIMER) for deferred prompt-walk refreshes.")

(defvar dsh-bridge--last-sent nil
  "Alist of (SESSION-ID . (TEXT . TS)) for the most recent prompt sent.
TEXT is the sent prompt; TS is the float-time it was sent.  This
variable is updated by `dsh-bridge--prompt-record-sent'.")

;; The buffer-local variable `dsh-bridge--prompt-walk' is initialized
;; only after the buffer has adopted a session.  Watch out: there may
;; be multiple DSH-Prompt buffers, each with its own stashed draft,
;; bound to the same session!  When the history walk ends (by the walk
;; returning to the draft, the user sending a historical prompt, or
;; the buffer being retargeted), reset this to nil.

(defvar-local dsh-bridge--prompt-walk nil
  "Prompt history-walking data for the current DSH-Prompt buffer.
This is nil if the buffer holds a draft, rather than showing history.
Otherwise, it is a plist with keys `:session' (the resolved session ID),
`:id' (the durable id of the prompt being shown), `:draft' (the draft
stashed when the walk began), and the following host-reported
metadata (as display snapshots only): `:position', `:total', `:queued',
`:placement', `:queue-position', and `:attachment-count'.")

(defun dsh-bridge--prompt-display-target ()
  "Return (SESSION . KIND) naming the current DSH-Prompt buffer's target.
KIND is `bound', `pin', `predicted', or nil if no session can be named."
  (cond
   (dsh-bridge--prompt-session
    (cons dsh-bridge--prompt-session 'bound))
   (dsh-bridge-pinned-target
    (cons dsh-bridge-pinned-target 'pin))
   ((car-safe dsh-bridge--last-resolved-active)
    (cons (car dsh-bridge--last-resolved-active) 'predicted))
   ((let ((id (dsh-bridge--cache-last-active)))
      (and id (cons id 'predicted))))))

(defun dsh-bridge--prompt-draft-p ()
  "Whether the current DSH-Prompt buffer holds unsent text.
This returns non-nil if the buffer is modified (by the user composing a
draft or editing a historical prompt), or if a non-empty draft is
stashed while walking the prompt history."
  (or (buffer-modified-p)
      (dsh-bridge--normalized-string
       (plist-get dsh-bridge--prompt-walk :draft))))

(defun dsh-bridge--prompt-restore-draft ()
  "End the current DSH-Prompt history walk.
If the DSH-Prompt buffer is not showing history, do nothing.  If it
contains a historical prompt the user has modified, end the walk without
altering the buffer contents.  Otherwise, restore any stashed draft."
  (when dsh-bridge--prompt-walk
    (unless (buffer-modified-p)
      (let ((inhibit-read-only t))
	(erase-buffer)
	(let ((text (dsh-bridge--normalized-string
		     (plist-get dsh-bridge--prompt-walk :draft))))
	  (if (null text)
	      (set-buffer-modified-p nil)
	    (insert text)
	    (goto-char (point-max))
	    (set-buffer-modified-p t)))))
    (setq-local dsh-bridge--prompt-walk nil)))

(defun dsh-bridge--get-prompt-buffer (session-id)
  "Return an existing DSH-Prompt buffer usable for SESSION-ID.
SESSION-ID is a session id, or nil for an unbound prompt buffer.

If there exists a DSH-Prompt buffer matching SESSION-ID, return that.
Otherwise, try other DSH-Prompt buffers, looking for one not holding an
unsent draft.  If no qualifying DSH-Prompt buffer is found, return nil."
  (let ((buffers (dsh-bridge--get-buffers 'dsh-bridge-prompt-mode)))
    (or (seq-find (lambda (buffer)
		    (with-current-buffer buffer
		      (equal dsh-bridge--prompt-session session-id)))
		  buffers)
	(seq-find (lambda (buffer)
		    (with-current-buffer buffer
		      (not (dsh-bridge--prompt-draft-p))))
		  buffers))))

(defun dsh-bridge--prompt-lookup (session-id prompt-id direction
					     &optional quiet)
  "Look up a historical prompt for SESSION-ID, and return its data.
SESSION-ID may be nil to let the host resolve its active session.

PROMPT-ID is an id string for an historical prompt, and DIRECTION is a
string specifying which prompt, relative to PROMPT-ID, to look up: it
can be \"older\" or \"newer\" to look up an adjacent prompt in that
chronological direction, or \"self\" to look up PROMPT-ID itself.
PROMPT-ID may be nil only with \"older\", which means to start at the
newest prompt.

If QUIET is non-nil, suppress the failure message if the lookup fails.

The host determines which prompt to return; the order consists of
pending prompts (steering first, then queued FIFO), followed by
committed prompts (newest first).  A pending prompt shadows its
committed copy.

The return value is an alist, or nil if the lookup failed.  The alist
carries the following:
- `sessionId': the resolved session.
- `total': the number of prompts in the history.
- `queued': the number of pending prompts queued for a later turn;
  this does not include pending steering prompts.
- `result': `found' if a prompt was located, `at-start'/`at-end' if
  PROMPT-ID is already at the start/end, `gone' if PROMPT-ID is absent
  from the host, and `empty' if starting with no id found no prompts.
- `index': the located prompt's zero-based position; omitted if `result'
  is `gone' or `empty'.
- `prompt': an alist with the prompt's `id', `text', and, for a pending
  prompt, `placement', `position', and `attachments' display metadata.

Attachment-only prompts are included while pending, with empty `text';
once committed, they are omitted from the history."
  (let* ((path (concat "/prompt?direction=" direction
		       (if session-id
			   (concat "&sessionId="
				   (url-hexify-string session-id))
			 "")
		       (if prompt-id
			   (concat "&id=" (url-hexify-string prompt-id))
			 "")))
	 (response (dsh-bridge--request "GET" path nil))
	 (status (car response))
	 (alist (cdr response)))
    (cond
     ((and (eq status 200) alist) alist)
     ((not quiet)
      (message "dsh-bridge: %s"
	       (if (null status)
		   "prompt lookup failed"
		 (or (and (listp alist) (alist-get 'error alist))
		     (format "prompt lookup failed (HTTP %s)" status))))
      nil))))

(defun dsh-bridge--queue-counts-store (session-id alist)
  "Cache SESSION-ID's pending prompt counts and redraw the headers.
ALIST should be an alist with both `queued' and `steering'; if both
values are numbers, set `dsh-bridge--session-queue-counts' and refresh
headers, and return t.  Otherwise, do nothing and return nil."
  (let ((queued (alist-get 'queued alist))
	(steering (alist-get 'steering alist)))
    (when (and (numberp queued) (numberp steering))
      (setq dsh-bridge--session-queue-counts
	    (cons (cons session-id (cons queued steering))
		  (assoc-delete-all session-id
				    dsh-bridge--session-queue-counts)))
      (dsh-bridge--header-refresh)
      t)))

(defun dsh-bridge--prompt-current-pending ()
  "Return the pending metadata of the prompt shown by the current walk.
This is an entry-shaped alist for the header and menu, assembled from the
host's last lookup of the selected prompt; nil for a draft or a committed
prompt."
  (when-let* ((walk dsh-bridge--prompt-walk)
	      (placement (plist-get walk :placement)))
    (append
     (list (cons 'id (plist-get walk :id))
	   (cons 'placement placement)
	   (cons 'attachments
		 (make-list (or (plist-get walk :attachment-count) 0) nil)))
     (when-let* ((position (plist-get walk :queue-position)))
       (list (cons 'position position))))))

(defun dsh-bridge--prompt-pending-label ()
  "Return the pending entry label for the DSH-Prompt header-line."
  (when-let* ((walk dsh-bridge--prompt-walk)
	      (placement (plist-get walk :placement)))
    (let* ((queued (or (plist-get walk :queued) 0))
	   (position (plist-get walk :queue-position))
	   (name (if (equal placement "steering") "steering" "queued")))
      (propertize
       (concat name
	       (if (and (equal placement "queued")
			(integerp position)
			(> queued 1)
			(> position 0))
		   (format " %d/%d" position queued)
		 ""))
       'face 'dsh-bridge-queue-face))))

(defun dsh-bridge--prompt-history-position ()
  "Return a history indicator string for a DSH-Prompt buffer.
If the current DSH-Prompt buffer contains a historical prompt, this
string has the form \" (k/n)\", 1-indexed, with 1 being the most recent
entry in the history.  If the DSH-Prompt buffer contains an unsent
prompt (i.e., one still being composed), return an empty string.

This function uses the display metadata from the last host lookup, and does
not contact the host."
  (let ((walk dsh-bridge--prompt-walk))
    (if (and walk
	     (integerp (plist-get walk :position))
	     (integerp (plist-get walk :total))
	     (> (plist-get walk :total) 0))
	(let ((label (dsh-bridge--prompt-pending-label)))
	  (format " (%d/%d%s)"
		  (1+ (plist-get walk :position))
		  (plist-get walk :total)
		  (if label (concat " · " label) "")))
      "")))

(defun dsh-bridge--prompt-display-text (text)
  "Replace the current prompt buffer text with TEXT and mark it unmodified."
  (let ((inhibit-read-only t))
    (erase-buffer))
  (insert (or text ""))
  (set-buffer-modified-p nil)
  (goto-char (point-max)))

(defun dsh-bridge--prompt-walk-set-display (lookup)
  "Update the current walk's display metadata from host LOOKUP.
Do not change the buffer text or its draft."
  (let* ((prompt (alist-get 'prompt lookup))
	 (walk dsh-bridge--prompt-walk)
	 (attachments (and prompt (alist-get 'attachments prompt))))
    (setq-local dsh-bridge--prompt-walk
		(list :session (plist-get walk :session)
		      :id (or (and prompt (alist-get 'id prompt))
			      (plist-get walk :id))
		      :draft (plist-get walk :draft)
		      :position (alist-get 'index lookup)
		      :total (alist-get 'total lookup)
		      :queued (alist-get 'queued lookup)
		      :placement (and prompt (alist-get 'placement prompt))
		      :queue-position (and prompt (alist-get 'position prompt))
		      :attachment-count
		      (if (listp attachments) (length attachments) 0)))))

(defun dsh-bridge--prompt-walk-gone ()
  "End the current walk because its prompt left the host's history.
Keep the visible text as an unsent draft rather than jumping to another
prompt; an already-modified buffer stays modified."
  (setq-local dsh-bridge--prompt-walk nil)
  (unless (buffer-modified-p)
    (set-buffer-modified-p (not (string-empty-p (buffer-string))))))

(defun dsh-bridge--prompt-walk-show-target (lookup)
  "Show LOOKUP's target prompt and update the walk's display metadata.
LOOKUP must have a non-nil `prompt'."
  (let ((prompt (alist-get 'prompt lookup)))
    (unless prompt
      (error "The host returned no prompt"))
    (dsh-bridge--prompt-walk-set-display lookup)
    (dsh-bridge--prompt-display-text (alist-get 'text prompt))))

(defun dsh-bridge-prompt-previous-history ()
  "Move backward through the DSH prompt history.
Replace the prompt in the buffer with the previous one for this session.
If the buffer contains a draft prompt (not history), stash it so that
`dsh-bridge-prompt-next-history' can restore later.  If the DSH-Prompt
buffer is not yet bound to a session, bind it before the walk starts."
  (interactive)
  (cond
   ((not (derived-mode-p 'dsh-bridge-prompt-mode))
    (user-error "Not in a DSH-Prompt buffer"))
   ((null dsh-bridge--prompt-walk)
    ;; Resolve the newest prompt and adopt the host-reported session.
    (when-let* ((lookup (dsh-bridge--prompt-lookup
			 (dsh-bridge--effective-session) nil "older")))
      (if (equal (alist-get 'result lookup) "found")
	  (let ((session (alist-get 'sessionId lookup)))
	    (unless (equal session dsh-bridge--prompt-session)
	      (dsh-bridge--prompt-bind-session session))
	    (setq-local dsh-bridge--prompt-walk
			(list :session session :id nil
			      :draft (buffer-string)))
	    (dsh-bridge--prompt-walk-show-target lookup))
	(message "No earlier prompts."))))
   ;; A walk is already active.  If we edited a historical prompt,
   ;; disallow walking to avoid losing data.
   ((buffer-modified-p)
    (user-error "Prompt modified; send it or revert buffer first"))
   (t
    (when-let* ((lookup (dsh-bridge--prompt-lookup
			 (plist-get dsh-bridge--prompt-walk :session)
			 (plist-get dsh-bridge--prompt-walk :id)
			 "older")))
      (pcase (alist-get 'result lookup)
	("found" (dsh-bridge--prompt-walk-show-target lookup))
	("at-start"
	 (dsh-bridge--prompt-walk-set-display lookup)
	 (message "No earlier prompts."))
	("gone"
	 (dsh-bridge--prompt-walk-gone)
	 (message "dsh-bridge: prompt is no longer in the history; \
text kept as draft"))
	(_ (message "No earlier prompts.")))))))

(defun dsh-bridge-prompt-next-history ()
  "Move forward through the DSH prompt history.
After crossing the most recent historical prompt, restore the draft
stashed in `dsh-bridge-prompt-previous-history'."
  (interactive)
  (cond
   ((not (derived-mode-p 'dsh-bridge-prompt-mode))
    (user-error "Not in a DSH-Prompt buffer"))
   ((null dsh-bridge--prompt-walk)
    (message "No newer prompts."))
   ;; If we edited a history prompt, disallow walking.
   ((buffer-modified-p)
    (user-error "Prompt modified; send it or revert buffer first"))
   (t
    (let* ((walk dsh-bridge--prompt-walk)
	   (lookup (dsh-bridge--prompt-lookup
		    (plist-get walk :session) (plist-get walk :id) "newer")))
      (when lookup
	(pcase (alist-get 'result lookup)
	  ("found" (dsh-bridge--prompt-walk-show-target lookup))
	  ("at-end" (dsh-bridge--prompt-restore-draft))
	  ("gone"
	   (dsh-bridge--prompt-walk-gone)
	   (message "dsh-bridge: prompt is no longer in the history; text kept as draft"))
	  (_ (message "No newer prompts."))))))))

(defun dsh-bridge--prompt-queue-mutate (session-id item-id action)
  "Post ACTION (\"steer\" or \"remove\") for ITEM-ID in SESSION-ID.
Return the host's response alist on a 200, else report its error and
return nil.  The item id is the durable message id, so the exact
occurrence is addressed even when another prompt has identical text."
  (let* ((result (dsh-bridge--request
		  "POST" "/sessions/queue"
		  `((sessionId . ,session-id)
		    (itemId . ,item-id)
		    (action . ,action))))
	 (status (car result))
	 (alist (cdr result)))
    (cond
     ((eq status 200) alist)
     ((null status)
      (message "dsh-bridge: queue request failed")
      nil)
     (t
      (message "dsh-bridge: %s"
	       (or (and (listp alist) (alist-get 'error alist))
		   (format "queue action failed (HTTP %s)" status)))
      nil))))

(defun dsh-bridge--prompt-walk-refresh-current (&optional quiet)
  "Refresh the current walk from the host without changing buffer text.
On a gone prompt, preserve the visible text as a draft and end the walk.
QUIET suppresses lookup failure messages."
  (when-let* ((walk dsh-bridge--prompt-walk)
	      (id (plist-get walk :id)))
    (when-let* ((lookup (dsh-bridge--prompt-lookup
			 (plist-get walk :session) id "self" quiet)))
      (pcase (alist-get 'result lookup)
	("found" (dsh-bridge--prompt-walk-set-display lookup))
	("gone" (dsh-bridge--prompt-walk-gone))))))

(defun dsh-bridge--prompt-walking-buffers-for (session-id)
  "Return every live DSH-Prompt buffer walking a prompt in SESSION-ID."
  (seq-filter (lambda (buffer)
		(with-current-buffer buffer
		  (and dsh-bridge--prompt-walk
		       (equal session-id
			      (plist-get dsh-bridge--prompt-walk :session)))))
	      (dsh-bridge--get-buffers 'dsh-bridge-prompt-mode)))

(defun dsh-bridge--prompt-walk-refresh-session (session-id &optional quiet)
  "Refresh every walk in SESSION-ID against the host.
This never rewrites a buffer's text; it only updates destination metadata
or preserves the text as a draft when the selected prompt is gone."
  (dolist (buffer (dsh-bridge--prompt-walking-buffers-for session-id))
    (with-current-buffer buffer
      (ignore-errors (dsh-bridge--prompt-walk-refresh-current quiet))))
  (dsh-bridge--header-refresh))

(defun dsh-bridge--prompt-walk-refresh (session-id)
  "Timer callback: refresh SESSION-ID's prompt walks."
  (setq dsh-bridge--prompt-walk-timers
	(assoc-delete-all session-id dsh-bridge--prompt-walk-timers))
  (dsh-bridge--prompt-walk-refresh-session session-id t))

(defun dsh-bridge--prompt-walk-schedule (session-id)
  "Schedule a debounced metadata refresh for SESSION-ID's prompt walks.
A walking buffer holds only its selected id and draft, so a queue change
can be reflected without invalidating the walk or rewriting its text."
  (let ((cell (assoc session-id dsh-bridge--prompt-walk-timers)))
    (when (timerp (cdr-safe cell))
      (cancel-timer (cdr cell))))
  (setq dsh-bridge--prompt-walk-timers
	(assoc-delete-all session-id dsh-bridge--prompt-walk-timers))
  (when (dsh-bridge--prompt-walking-buffers-for session-id)
    (push (cons session-id
		(run-at-time 0.3 nil #'dsh-bridge--prompt-walk-refresh
			     session-id))
	  dsh-bridge--prompt-walk-timers)))

(defun dsh-bridge-prompt-steer ()
  "Steer the queued prompt shown in the prompt history.
Only a queued (not already steering) entry can be steered; the host
decides whether the running turn still accepts steering.  A refused or
stale item leaves the buffer and its text untouched."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (let* ((walk dsh-bridge--prompt-walk)
	 (session (plist-get walk :session))
	 (item-id (plist-get walk :id))
	 (placement (plist-get walk :placement)))
    (unless placement
      (user-error "This prompt is not waiting in the queue"))
    (unless (equal placement "queued")
      (user-error "This prompt is already steering"))
    (unless (stringp item-id)
      (user-error "Queued prompt has no message id"))
    (when-let* ((response
		 (dsh-bridge--prompt-queue-mutate session item-id "steer")))
      (dsh-bridge--queue-counts-store session response)
      (dsh-bridge--prompt-walk-refresh-session session t)
      (message "dsh-bridge: steering requested"))))

(defun dsh-bridge-prompt-withdraw ()
  "Withdraw the pending prompt shown in the prompt history.
Any prompt text is kept in the buffer as an unsent draft, ready to edit
and send again.  An attachment-bearing prompt loses its attachments; the
confirmation warns that they will be discarded.  A stale item leaves the
buffer and its text untouched."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (let* ((walk dsh-bridge--prompt-walk)
	 (session (plist-get walk :session))
	 (item-id (plist-get walk :id))
	 (placement (plist-get walk :placement))
	 (count (or (plist-get walk :attachment-count) 0)))
    (unless placement
      (user-error "This prompt is not waiting in the queue"))
    (unless (stringp item-id)
      (user-error "Queued prompt has no message id"))
    (when (yes-or-no-p
	   (format "Withdraw this %s prompt%s? %s%s"
		   (if (equal placement "steering") "steering" "queued")
		   (if (> count 0)
		       (format " with %d attachment%s"
			       count (if (= count 1) "" "s"))
		     "")
		   (if (string-empty-p (buffer-string))
		       "There is no prompt text to keep. "
		     "The buffer text stays as a draft. ")
		   (cond
		    ((= count 0) "")
		    ((= count 1) "The attachment will be discarded. ")
		    (t "The attachments will be discarded. "))))
      (when-let* ((response
		   (dsh-bridge--prompt-queue-mutate session item-id "remove")))
	(dsh-bridge--queue-counts-store session response)
	;; The host now reports the id gone; the walk ends and keeps the
	;; visible text as the draft without erasing or re-showing it.
	(dsh-bridge--prompt-walk-refresh-session session t)
	(when (equal (car-safe (cdr-safe (assoc session dsh-bridge--last-sent)))
		     (buffer-string))
	  (setq dsh-bridge--last-sent
		(assoc-delete-all session dsh-bridge--last-sent)))
	(dsh-bridge--header-refresh)
	(message (if (string-empty-p (buffer-string))
		     "dsh-bridge: prompt withdrawn"
		   "dsh-bridge: prompt withdrawn; text kept as draft"))))))

(defun dsh-bridge--prompt-record-sent (session-id text &optional sender)
  "Record TEXT as sent to SESSION-ID and reset SENDER's walk.
Last-sent state is local; prompt history text lives on the host and is
fetched on demand.  SENDER, when non-nil, is the DSH-Prompt buffer that
sent the text; only its walk is reset.  Peer prompt buffers resolving to
the same session keep their drafts and walks."
  (when session-id
    (setq dsh-bridge--last-sent
	  (cons `(,session-id . (,text . ,(float-time)))
		(assoc-delete-all session-id dsh-bridge--last-sent)))
    (when (buffer-live-p sender)
      (with-current-buffer sender
	(when (derived-mode-p 'dsh-bridge-prompt-mode)
	  (setq-local dsh-bridge--prompt-walk nil))))
    (dsh-bridge--prompt-walk-refresh-session session-id t)))

(defun dsh-bridge--revert-prompt-buffer (_ignore-auto _noconfirm)
  "Function to perform `revert-buffer' for DSH-Prompt buffers.
If walking through the prompt history, then:
- revert to the original form of the prompt if it has been edited;
- otherwise, return to the latest draft."
  (cond
   ((null dsh-bridge--prompt-walk)
    (message "Nothing to revert."))
   ((buffer-modified-p)
    ;; Restore the host's current text for this history entry.
    (let* ((walk dsh-bridge--prompt-walk)
	   (lookup (dsh-bridge--prompt-lookup
		    (plist-get walk :session) (plist-get walk :id) "self")))
      (when lookup
	(pcase (alist-get 'result lookup)
	  ("found" (dsh-bridge--prompt-walk-show-target lookup))
	  ("gone"
	   (dsh-bridge--prompt-walk-gone)
	   (message "dsh-bridge: prompt is no longer in the history; text kept as draft"))
	  (_ (message "dsh-bridge: prompt is no longer in the history"))))))
   (t
    ;; Return to the draft.
    (dsh-bridge--prompt-restore-draft))))

;;; Text senders (internal)

(defun dsh-bridge-send-text (text &optional on-success attachments mode)
  "Send TEXT to the DSH session as a prompt.
The destination session is the one the current buffer is bound to, if
any, or else the pinned target session.

If ON-SUCCESS is a function, it is called with SENT-SESSION-ID once the
send succeeds, after the send bookkeeping has completed.  The callback
runs in the same buffer that was current when this function is called.

ATTACHMENTS, if non-nil, should be a list of plists (:path PATH ...) to
upload with the prompt.  Each PATH must be absolute.

MODE selects how the prompt should be treated, and should be nil for an
ordinary follow-up turn, `queue' to queue the prompt for after a running
turn (this has the same effect as nil, except for a message saying the
prompt is queued), or `steer' to steer a running turn (it is up to the
host to decide when to inject the steering prompt)."
  (let* ((target (dsh-bridge--effective-session))
	 (sender (and (derived-mode-p 'dsh-bridge-prompt-mode)
		      (current-buffer)))
	 (revisions dsh-bridge--status-revision)
	 (payload `((text . ,text))))
    (when target
      (push `(sessionId . ,target) payload))
    (when attachments
      (push `(attachments . ,(dsh-bridge--attachment-payload attachments))
	    payload))
    (when (eq mode 'steer)
      (push '(mode . "steer") payload))
    (pcase-let ((`(,status ,body ,http-status)
		 (dsh-bridge--http "POST" "/send" payload)))
      (let* ((alist (dsh-bridge--parse-json-body body))
	     (err (dsh-bridge--error-message status http-status alist)))
	(cond
	 (err (message "dsh-bridge: %s" err))
	 ((null alist)
	  (message "dsh-bridge: unreadable response: %s" body))
	 (t
	  ;; Use the session id in the response, falling back to the
	  ;; requested target.	If neither exists, report the prompt
	  ;; as sent but don't update session state.
	  (let ((sent-id (or (alist-get 'sessionId alist) target)))
	    (if (null sent-id)
		(message "dsh-bridge: prompt sent, but host reported no session")
	      ;; Mark the session as running, so status indicators are
	      ;; updated immediately without waiting for the notifier.
	      ;; A failed turn-start is corrected later.  Skip the
	      ;; guess when the tracker moved while the request was in
	      ;; flight: a fast turn can start and finish before the
	      ;; response lands, and its `turn-complete' is the truth.
	      (dsh-bridge--status-set-if-unmoved revisions sent-id 'running)
	      (dsh-bridge--status-event-render sent-id)
	      (message "dsh-bridge: %s"
		       (pcase mode
			 ('steer "steering requested")
			 ('queue "prompt queued for after the running turn")
			 (_ "prompt sent")))
	      (cond
	       ((null target)
		;; The host resolved last-active itself: record it.
		(dsh-bridge--record-last-resolved alist))
	       ((not (equal target
			    (car-safe dsh-bridge--last-resolved-active)))
		;; The user's activity moved elsewhere: the recorded
		;; resolution no longer describes it.
		(setq dsh-bridge--last-resolved-active nil)))
	      ;; An attachment-only send is not a recallable
	      ;; history entry.
	      (unless (string-blank-p text)
		(dsh-bridge--prompt-record-sent sent-id text sender)))
	    (when (functionp on-success)
	      (funcall on-success sent-id)))))))))

;;; Attachments

;; DSH attachments are placed in the prompt buffer as MML-like tag
;; lines, similar to Message mode.  Unlike `mml-attach-file', however,
;; DSH attachments have no MIME type, description or disposition: the
;; host handles its own type detection.

(defconst dsh-bridge--attachment-line-regexp
  "^[ \t]*\\(<#attachment\\([^\n]*\\)>\\)[ \t]*\n?"
  "Regexp matching one whole DSH attachment tag line.
The first group captures the tag text and the second its attribute text.
The optional trailing newline makes the match a whole line, for stripping
and counting.")

(defun dsh-bridge--attachment-attribute (attributes key)
  "Return KEY's unescaped value in ATTRIBUTES, or nil.
ATTRIBUTES is the text inside one attachment tag; KEY is an attribute
name such as \"filename\"."
  (when (string-match (concat "\\(?:^\\|[ \t]\\)" (regexp-quote key)
			      "=\"\\(\\(?:[^\"\\\\]\\|\\\\.\\)*\\)\"")
		      attributes)
    (replace-regexp-in-string "\\\\\\(.\\)" "\\1"
			      (match-string 1 attributes))))

(defun dsh-bridge--parse-attachments (text)
  "Return (CLEAN-TEXT . ATTACHMENTS) parsed from TEXT.
ATTACHMENTS lists the tag lines with an absolute `filename' in order, as
plists (:path PATH).  Those lines are removed from CLEAN-TEXT; every
other character of TEXT is preserved.  A tag-shaped line with no
absolute `filename' is malformed and stays in CLEAN-TEXT."
  (let ((position 0) (clean "") (attachments '()))
    (while (string-match dsh-bridge--attachment-line-regexp text position)
      ;; Capture the outer match before `dsh-bridge--attachment-attribute'
      ;; runs its own `string-match' and clobbers the match data.
      (let* ((whole (match-string 0 text))
	     (attributes (or (match-string 2 text) ""))
	     (start (match-beginning 0))
	     (end (match-end 0))
	     (path (dsh-bridge--attachment-attribute attributes "filename")))
	(setq clean (concat clean (substring text position start)))
	(if (and (stringp path) (file-name-absolute-p path))
	    (push (list :path path) attachments)
	  (setq clean (concat clean whole)))
	(setq position end)))
    (cons (concat clean (substring text position)) (nreverse attachments))))

(defun dsh-bridge--attachment-tag-search (limit)
  "Font-lock matcher for the next recognized attachment tag before LIMIT.
A tag is recognized exactly when `dsh-bridge--parse-attachments' would
extract it: a line beginning (after indentation) with
`<#attachment ...>' whose `filename' attribute is an absolute path.  Set
the match data so group 1 spans the tag text, and leave point after the
line.  Return non-nil when a tag was found."
  (let (found)
    (while (and (not found)
		(re-search-forward dsh-bridge--attachment-line-regexp limit t))
      ;; `dsh-bridge--attachment-attribute' clobbers the match data, so
      ;; reinstate the line match once the tag is known to be well formed.
      (let ((data (match-data)))
	(let ((path (dsh-bridge--attachment-attribute
		     (or (match-string 2) "") "filename")))
	  (when (and (stringp path) (file-name-absolute-p path))
	    (set-match-data data)
	    (setq found t)))))
    found))

(defun dsh-bridge--attachment-payload (attachments)
  "Return a vector of JSON alist entries from ATTACHMENTS, in order.
ATTACHMENTS is a list of plists (:path PATH).  The vector makes
`json-encode' serialize it directly as an array."
  (vconcat
   (mapcar (lambda (entry)
	     `((path . ,(plist-get entry :path))))
	   attachments)))

(defun dsh-bridge--insert-attachment-tag (path)
  "Insert an attachment tag for PATH at point.
This tag has the form <#attachment filename=\"...\">."
  (insert (concat "<#attachment filename=\""
		  (replace-regexp-in-string "[\"\\\\]" "\\\\\\&" path)
		  "\">\n")))

(defun dsh-bridge--remove-attachment-tags ()
  "Remove every attachment tag line from the current buffer."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward dsh-bridge--attachment-line-regexp nil t)
	(replace-match "")))))

(defun dsh-bridge--attachment-count ()
  "Return the number of attachment tag lines in the current buffer."
  (count-matches dsh-bridge--attachment-line-regexp (point-min) (point-max)))

(defun dsh-bridge--attach-paths (files)
  "Validate and expand FILES; return the absolute paths, in order.
Signal a `user-error' for anything that is not a regular file."
  (mapcar (lambda (file)
	    (let ((expanded (expand-file-name file)))
	      (unless (file-regular-p expanded)
		(user-error "Could not attach %s (not a regular file)" file))
	      expanded))
	  files))

(declare-function dired-get-marked-files "dired")

;;;###autoload
(defun dsh-bridge-attach-file (&optional files)
  "Attach FILES to the DSH prompt, prompting when FILES is nil.
Interactively, read one file; in Dired, attach the marked files (or the
file at point) instead.	 The prompt buffer is opened and one tag line per
file is inserted, as `mml-attach-file' does in Message mode; delete a tag
line to detach its file.  DSH detects an image's type from its bytes and
has no MIME type, description or disposition field, so those Message
prompts are deliberately absent."
  (interactive
   (list (if (derived-mode-p 'dired-mode)
	     (dired-get-marked-files)
	   (list (read-file-name "Attach file: " nil nil t)))))
  (let* ((paths (dsh-bridge--attach-paths files))
	 ;; In a DSH-Prompt buffer, attach to that buffer; otherwise,
	 ;; use the effective session's prompt buffer.
	 (prompt (or (and (derived-mode-p 'dsh-bridge-prompt-mode)
			  (current-buffer))
		     (dsh-bridge--prompt-buffer
		      (dsh-bridge--effective-session))))
	 ;; In the prompt buffer, insert at point; from anywhere else,
	 ;; append at the end.
	 (at-point (eq (current-buffer) prompt)))
    (with-current-buffer prompt
      (unless at-point (goto-char (point-max)))
      (unless (or (bobp) (bolp)) (insert "\n"))
      (dolist (path paths)
	(dsh-bridge--insert-attachment-tag path)))
    (pop-to-buffer prompt)))

;;;###autoload
(defun dsh-bridge-attach-buffer-file ()
  "Attach the file visited by the current buffer to the DSH prompt.
The DSH analogue of Message mode's attach-buffer: DSH carries files, so
the visited file (not the buffer text) is attached."
  (interactive)
  (let ((file buffer-file-name))
    (unless file (user-error "No file to attach"))
    (dsh-bridge-attach-file (list file))))

(defun dsh-bridge-clear-attachments ()
  "Remove every attachment tag line from this DSH-Prompt buffer."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (let ((count (dsh-bridge--attachment-count)))
    (dsh-bridge--remove-attachment-tags)
    (message "Removed %d attachment%s"
	     count (if (= count 1) "" "s"))))

;;; The DSH-View buffer

;; The DSH-View buffer shows one turn, consisting of sequential
;; messages ("segments") separated by horizontal-rule dividers.
;;
;; If `dsh-bridge--view-follow' is non-nil (the default), and the
;; DSH-View buffer is showing the latest turn of a non-idle session,
;; then arriving segments are inserted automatically.  We also put a
;; run-status line at the end of the buffer: "(running...)"  if the
;; turn is awaiting its first segment; "(continuing...)" if waiting
;; for more segments; and an ask-user query if the turn is parked on a
;; query. In a completed (idle) turn, the final segment ends without
;; any run-status line.
;;
;; A turn whose tool calls changed files ends with a changed-files
;; footer (see "Changed files" below) just above that run-status line:
;; a button per file that visits it.  It is part of the terminal
;; suffix, so an incremental splice replaces it with the grown turn's
;; fresh list.
;;
;; Arriving segments are spliced in place.  If point is placed on the
;; run-status line, it tails the buffer contents; if it is placed
;; anywhere else, it is left in place.  The same behavior is applied
;; to every non-selected window displaying the buffer.

(defvar-local dsh-bridge--view-content-session nil
  "Session the DSH-View buffer's content came from, or nil.")

(defvar dsh-bridge--turns-cache nil
  "Alist of cached DSH-View turns, in the form (SESSION-ID EPOCH . TURNS).
For each turn, SESSION-ID is a session id string, EPOCH is its history
epoch, and TURNS is a list of turn records, newest first.  Each turn
record is an alist:

  (turn . NUMBER)
  (startedAt . MS-EPOCH)
  (endedAt . MS-EPOCH)		; absent while the turn is open
  (reason . KIND-STRING)	; absent while the turn is open
  (endSeq . SEQ)		; absent while the turn is open; the fork anchor
  (activityEpoch . STRING)	; identifies the bridge instance
  (activityRevision . NUMBER)	; orders activity snapshots within it
  (segments . ((text . STRING) (time . MS-EPOCH) (step . NUMBER)) ...)
  (files . ((path . STRING) (op . STRING)) ...)	; absent when none
  (activity . ((kind . STRING)			; absent when none
	       (seq . NUMBER) (ord . NUMBER)
	       (time . MS-EPOCH) (turn . NUMBER) (step . NUMBER)
	       (callId . STRING) (name . STRING) (summary . STRING)
	       (isError . BOOLEAN)
	       (inFlight . BOOLEAN)		; transient thinking only
	       (inFlightId . STRING)		; transient thinking only
	       (attemptId . STRING)		; transient thinking only
	       (revision . NUMBER)) ...)	; transient thinking only

Each activity entry is one tool call, one tool result, or one reasoning
block's one-line summary (kind \"tool-call\", \"tool-result\", or \"thinking\");
the full reasoning text is never part of the record.  A thinking entry for
the turn's still-running assistant attempt carries `inFlight' t, an opaque
`inFlightId', the harness `attemptId' and the stream `revision', and has no
`seq'; it is only ever present for an open turn, and settlement replaces it
with the committed entry.

An entry may have TURNS nil, which refers to a session folded to no
turns, e.g. after a compaction.")

(defvar-local dsh-bridge--view-turn nil
  "The turn number this DSH-View buffer is anchored to, or nil.
Normally this is the turn being displayed.  If the buffer is being
prepared for a turn with no content yet (so `dsh-bridge--view-waiting'
is non-nil), it is the turn number for the awaited turn, which is not in
the turns cache yet.

A nil value corresponds to a running placeholder or an empty view.")

(defvar-local dsh-bridge--view-browsing nil
  "Non-nil while this DSH-View buffer is mid M-p/M-n turn browsing.
A nil value means the view is \"at rest\", showing the content it was
last filled with (a fetch, \"Send to Emacs\" push, or follow refill).
The index can be obtained via `dsh-bridge--view-turn-index'.")

(defvar-local dsh-bridge--view-follow nil
  "Whether the DSH-View buffer is in turn-following state.
If non-nil, the buffer tracks the session's newest turn, auto-refilling
as its segments are committed (appending each new segment plus a
divider) and flipping to a newer turn when one appears.

This is set to nil by `\\[dsh-bridge-view-previous-reply]', which goes
to an older prompt.  The option `dsh-bridge-view-follow-at-newest'
controls whether to re-enter it automatically whenever the DSH-View
buffer is showing a session's latest turn.")

(defvar-local dsh-bridge--view-waiting nil
  "Non-nil if the DSH-View buffer awaits the sent turn's first content.
In this state, the DSH-View buffer shows a placeholder to indicate that
the turn is running, but has nothing to show yet.  The wait ends at the
first committed reply segment, or (when `dsh-bridge--view-activity' is
non-nil) at the turn's first tool call or thinking summary.")

(defvar-local dsh-bridge--view-activity nil
  "Whether this DSH-View buffer interleaves turn activity with replies.
Initialized from `dsh-bridge-view-activity' when the buffer enters
`dsh-bridge-view-mode', and reset to it when the buffer is retargeted to
another session.  Toggled by `\\[dsh-bridge-view-toggle-activity]'.")

(defvar-local dsh-bridge--view-provenance nil
  "How this DSH-View buffer was last rendered, or nil if unknown.
The value, if non-nil, should be a plist keyed with:

- `:session': the session id.
- `:epoch': the turns-cache history epoch, a number or nil.
- `:turn': the turn number.
- `:activity': the `dsh-bridge--view-activity' state at render time.
- `:length': the number of items already rendered.
- `:first', `:last': the identities of the first and last rendered
  items, used to detect a displaced window cheaply.

The `dsh-bridge--view-fill' function uses this record to splice new
content into the DSH-View buffer.")

(defvar dsh-bridge--view-ticker-timer nil
  "Repeating timer to repaint the DSH-View header, or nil.")

(defconst dsh-bridge--view-header-line-format
  '(:eval (dsh-bridge--view-header-line (dsh-bridge--header-window-width)))
  "Value of `header-line-format' in DSH-View buffers.")

(defvar dsh-bridge--view-segment-divider "---\n"
  "Text between two segments of the same turn in DSH-View buffers.
In `gfm-view-mode', the Markdown divider \"---\" is rendered as a
full-width line followed by a newline.")

(defun dsh-bridge--view-turn-open-p (turn)
  "Whether TURN describes an open (running) turn.
Return non-nil if TURN is a turn-record alist without `endedAt' or
`reason' cells."
  (and (consp turn)
       (not (or (alist-get 'endedAt turn)
		(alist-get 'reason turn)))))

;; Indicator text inserted into DSH-View buffers is given both `face'
;; and `font-lock-face' text properties.  The former works when Font
;; Lock mode is inactive (e.g., Markdown mode not installed), and the
;; latter overrides standard fontification when Font lock mode is on.

(defun dsh-bridge--fontify (str face)
  "Return STR with `face' and `font-lock-face' properties set to FACE."
  (propertize str 'face face 'font-lock-face face))

(defconst dsh-bridge--view-running-marker
  (dsh-bridge--fontify "(continuing...)" 'dsh-bridge-view-marker-face)
  "Terminal marker for a running turn in the DSH-View buffer.
This string is displayed at the end of the DSH-View buffer if the turn
is still running.")

(defconst dsh-bridge--view-running-placeholder
  (dsh-bridge--fontify "(running...)" 'dsh-bridge-view-marker-face)
  "Placeholder line for a DSH-View buffer that just started running.
This is used in place of `dsh-bridge--view-running-marker' when a new
turn has just been started, but the first reply has not yet arrived.")

(defun dsh-bridge--view-awaiting-note (session-id)
  "DSH-View marker line for a pending query for SESSION-ID, or nil.
This is the string to show at the end of the DSH-View buffer for a turn
parked on a user query.  If SESSION-ID is nil, or there is no pending
query, return nil."
  (when-let* ((entry (and session-id
			  (assoc session-id dsh-bridge--pending-questions))))
    (let* ((questions (cddr entry))
	   (count (length questions))
	   (key (substitute-command-keys "\\[dsh-bridge-answer]"))
	   (body (if (> count 1)
		     (format "(Awaiting response [%d questions]: \
press %s to view and answer" count key)
		   (format "(Awaiting response: press %s to view and answer)"
			   key))))
      (propertize (dsh-bridge--fontify body 'dsh-bridge-view-awaiting-face)
		  'dsh-bridge-view-answer t))))

(defun dsh-bridge--view-approval-note (session-id)
  "DSH-View marker line for a pending approval for SESSION-ID, or nil.
This is the string to show at the end of the DSH-View buffer for a turn
parked on an approval request.  If SESSION-ID is nil, or there is no
pending approval, return nil."
  (let ((plist (and session-id
		    (cdadr (assoc session-id dsh-bridge--pending-approvals)))))
    (when (consp plist)
      (let* ((tool (or (plist-get plist :tool-name) "a tool"))
	     (key (substitute-command-keys "\\[dsh-bridge-answer]"))
	     (body (format "(Awaiting approval for %s: press %s to review)"
			   tool key)))
	(propertize (dsh-bridge--fontify body 'dsh-bridge-view-awaiting-face)
			 'dsh-bridge-view-answer t)))))

(defun dsh-bridge--view-answer-note-clear (session-id)
  "Retire SESSION-ID's answered note, if one is recorded."
  (when (assoc session-id dsh-bridge--view-answer-notes)
    (setq dsh-bridge--view-answer-notes
	  (assoc-delete-all session-id dsh-bridge--view-answer-notes))))

(defun dsh-bridge--view-answer-note (session-id turn)
  "DSH-View marker line for a user-supplied answer, or nil.
After a query is answered for SESSION-ID, the note is shown temporarily,
until the next turn segment arrives.  TURN should be the rendered turn
record or `new'.  A baseline of `:unknown' (the turn list was not cached
when the question was answered) matches any open turn and relies on the
notification handlers to retire it.

If SESSION-ID is nil, or no answer note is recorded for it, return nil."
  (when-let* ((note (and dsh-bridge-view-answer-echo session-id
			 (cdr (assoc session-id
				     dsh-bridge--view-answer-notes)))))
    (let ((baseline (plist-get note :baseline))
	  text)
      (cond
       ;; If waiting for the first committed reply: only a note
       ;; recorded before any segment existed can still be current.
       ((eq turn 'new)
	(if (eq baseline :unknown)
	    (setq text (plist-get note :text))))
       ;; Otherwise, check the turn identity.
       ((dsh-bridge--view-turn-open-p turn)
	(when (or (eq baseline :unknown)
		  (let* ((segments (alist-get 'segments turn))
			 (last (car (last segments))))
		    (and last
			 (equal baseline
				(dsh-bridge--view-segment-key last)))))
	  (setq text (plist-get note :text)))))
      (when text
	(dsh-bridge--fontify (concat "(" text " \u2014 continuing\u2026)")
			     'dsh-bridge-view-answered-face)))))

(defun dsh-bridge--view-fill-suffix-only (session-id turn &optional cwd)
  "Reset the current view to an empty body plus TURN's terminal suffix.
TURN is `new' or `blocked'.  The buffer's mode, session directory, and
header are initialized as by `dsh-bridge--view-fill', but no provenance
is recorded: there is no turn record to reconcile the content against."
  (dsh-bridge--view-fill session-id nil cwd t)
  (let ((inhibit-read-only t))
    (dsh-bridge--view-insert-suffix turn session-id))
  (goto-char (point-min))
  (setq-local dsh-bridge--view-provenance nil))

(defun dsh-bridge--view-waiting-fill (session-id base &optional cwd)
  "Put the current DSH-View for SESSION-ID into the waiting state.
BASE is the turn number *before* the send, or nil if there is no
preceding turn.	 CWD, if non-nil, is the working directory.

This erases the buffer, inserts a \"(running...)\" placeholder (or an
awaiting note if a question is already pending), and then turns on
turn-following state for the new turn."
  ;; The fill clears the waiting state and `dsh-bridge--view-turn';
  ;; reset both afterwards.
  (dsh-bridge--view-fill-suffix-only session-id 'new cwd)
  (setq-local dsh-bridge--view-turn (1+ (or base 0)))
  (setq-local dsh-bridge--view-waiting t)
  (setq-local dsh-bridge--view-follow t)
  ;; `view-fill' ensured the ticker before the waiting anchor existed; ask
  ;; again now that the header's elapsed clock has something to time.
  (dsh-bridge--view-ticker-ensure))

;;; Changed files (the DSH-View footer)

;; The footer under a turn names the files the turn's tool calls successfully
;; changed.  The host's raw-log fold supplies the attribution with the turn
;; record (`GET /turns' `files', a list of `(path . op)' alists).  The footer
;; is composed as a string in a temp buffer because the suffix inserter adds
;; it as text; text properties (including the button objects) survive
;; `buffer-string'.

(defvar-keymap dsh-bridge--view-file-button-map
  :doc "Keymap for the changed-files footer buttons."
  :parent button-map
  "TAB" #'dsh-bridge-view-next-tag
  "<backtab>" #'dsh-bridge-view-previous-tag)

(defun dsh-bridge--button-visit (button)
  "Visit the filename specified by BUTTON's `path' property."
  (when-let* ((path (button-get button 'path)))
    (find-file (expand-file-name path))))

(defun dsh-bridge--view-changed-files (turn)
  "The changed-files footer string for TURN, or nil when it changed nothing.
TURN is a turn record carrying the host fold's `files' field (a list of
`(path . op)' alists).	Each file name in the result is a text button that
visits the file."
  (when (and dsh-bridge-view-changed-files (consp turn))
    (when-let* ((files (alist-get 'files turn)))
      (with-temp-buffer
	(insert (dsh-bridge--fontify "Changed files:"
				     'dsh-bridge-view-changed-label-face))
	(dolist (file files)
	  (let ((path (alist-get 'path file)))
	    (insert " ")
	    (insert-text-button (file-name-nondirectory path)
				'path path
				'action #'dsh-bridge--button-visit
				'follow-link t
				'keymap dsh-bridge--view-file-button-map)))
	(buffer-string)))))

;;; Turn activity (the DSH-View process stream)

;; If `dsh-bridge--view-activity' is non-nil, the DSH-View buffer
;; interleaves reply segments with activity lines: tool-calls, their
;; results, and thinking summaries.  To update it incrementally, we
;; build an ordered list of items (`dsh-bridge--view-turn-items') and
;; iterate through it, adding lines (reply segments, thinking
;; summaries, new tool-calls) or settling an earlier call line in
;; place (tool-call result).

;; Each item (reply segment or activity) is printed into the buffer
;; starting from the beginning of a line, trimmed of starting/ending
;; whitespace.  A reply segment is followed by a blank line (\n\n),
;; and an activity line is followed by one \n -- this ensures that the
;; next item (if any) is ready to be printed at point-max.  Before
;; printing a segment, we insert an additional newline (if preceded by
;; an activity line) or `dsh-bridge--view-segment-divider' (if
;; preceded by another segment).  Each activity line is assigned a
;; `dsh-bridge-activity' property, up to and including its terminal
;; newline; its value is the thinking summary's (SEQ . ORD) identity, a
;; transient thinking summary's (inflight-thinking INFLIGHT-ID . ORD)
;; identity, a call's callId string, or a `(tool-result . CALLID)' marker
;; on an unpaired tool-call result.

(defconst dsh-bridge--view-thinking-prefix
  (dsh-bridge--fontify "\u22ef thinking: " 'dsh-bridge-view-activity-face)
  "Prefix of a thinking-summary activity line.")

(defconst dsh-bridge--view-inflight-thinking-prefix
  (dsh-bridge--fontify "\u22ef thinking (in progress): "
		       'dsh-bridge-view-activity-face)
  "Prefix of a still-running thinking summary's activity line.")

(defconst dsh-bridge--view-tool-call-prefix
  (dsh-bridge--fontify "\u2192 " 'dsh-bridge-view-activity-face)
  "Prefix on a tool-call activity line.")

(defconst dsh-bridge--view-tool-ok-prefix
  (dsh-bridge--fontify "\u2713 " 'dsh-bridge-view-activity-face)
  "Prefix on a successful tool-result activity line.")

(defconst dsh-bridge--view-tool-error-prefix
  (dsh-bridge--fontify "\u2717 "
				'dsh-bridge-view-activity-error-face)
  "Prefix on a failed tool-result activity line.")

(defconst dsh-bridge--view-tool-prefix-regexp
  (concat "^\\(" (regexp-quote dsh-bridge--view-tool-call-prefix)
	  "\\|"  (regexp-quote dsh-bridge--view-tool-ok-prefix)
	  "\\|"  (regexp-quote dsh-bridge--view-tool-error-prefix)
	  "\\)")
  "Regexp matching the prefix of a tool activity line.")

(defun dsh-bridge--longest-backtick-run (text)
  "The length of the longest run of backticks in TEXT."
  (let ((longest 0)
	(run 0))
    (dotimes (index (length text))
      (if (eq (aref text index) ?`)
	  (setq run (1+ run)
		longest (max longest run))
	(setq run 0)))
    longest))

(defun dsh-bridge--view-literal (text)
  "Return a form of TEXT displaying as literal text in a DSH-View buffer.
If TEXT is not a string, it is replaced by an empty string.  Then, it is
first passed through `string-trim'.  Finally, if the current buffer is
in `gfm-view-mode', the text is expressed as a CommonMark code span to
protect it from further Markdown interpretation."
  (setq text (if (stringp text) (string-trim text) ""))
  (if (or (not (derived-mode-p 'gfm-view-mode))
	  (string-empty-p text))
      text
    (let* ((nbackticks (dsh-bridge--longest-backtick-run text))
	   (fence (make-string (1+ nbackticks) ?`))
	   (pad (if (or (string-prefix-p "`" text)
			(string-suffix-p "`" text))
		    " " "")))
      (concat fence pad text pad fence))))

(defconst dsh-bridge--view-fence-open-re
  "^[ \t]\\{0,3\\}\\(```+\\|~~~+\\).*"
  "Regexp matching the start of a fenced Markdown code block.
The first subexpression matches the fence characters (e.g. ```).")

(defun dsh-bridge--view-insert-segment (segment)
  "Insert the text for reply SEGMENT.
The text offered by the model is trimmed of trailing/leading whitespace,
including blank lines.  If there is nothing left, do nothing; otherwise,
proceed to insert an optional separator (if there is preceding content),
then the trimmed text, followed by two newlines (i.e., a blank line)."
  (let ((text (string-trim (or (alist-get 'text segment) ""))))
    (unless (string-empty-p text)
      ;; No separator at point-min, else form a blank line after
      ;; previous activity line, else the inter-segment divider.
      (cond ((= (point) (point-min)))
	    ((get-text-property (1- (point)) 'dsh-bridge-activity)
	     (insert "\n"))
	    (t
	     (insert dsh-bridge--view-segment-divider)))
      (let* ((start (prog1 (point)
		      (insert text "\n\n")))
	     (end (+ start (length text)))
	     part-next part-end)
	;; The `dsh-bridge-view-segment' property is put over the
	;; whole segment, holding its (STEP . TIME) key.  Currently
	;; only used for tag navigation (tabbing between segments).
	(add-text-properties start end
			     (list 'dsh-bridge-view-segment
				   (dsh-bridge--view-segment-key segment)))
	(save-excursion
	  ;; Next, locate fenced code blocks and iterate over parts
	  ;; *outside* those blocks, tagging equations and links.
	  ;; Inside the loop, PART-END is the end of an unfenced part,
	  ;; and PART-NEXT is the start of the *next* part or nil.
	  (setq part-next start)
	  (while (and part-next (> end part-next))
	    (goto-char part-next)
	    ;; Scan for the next fenced block.  It must start with a
	    ;; run of ` or ~, and close with a run of the same
	    ;; character, at least as long as the opener.
	    (save-excursion
	      (cond
	       ((null (re-search-forward dsh-bridge--view-fence-open-re end t))
		(setq part-next nil part-end end))
	       ((progn
		  (setq part-end (match-beginning 0))
		  (re-search-forward (concat "^[ \t]\\{0,3\\}"
					     (regexp-quote (match-string 1))
					     ".*\n?")
				     end t))
		(setq part-next (match-end 0)))
	       (t ; closer failed -- fence extends to the end.
		(setq part-next nil))))
	    (dsh-bridge--latex-tag-equations part-end)
	    (dsh-bridge--view-tag-links part-end)))))))

(defun dsh-bridge--view-insert-thinking (activity)
  "Insert thinking ACTIVITY in the DSH-View buffer.
Its `dsh-bridge-activity' property identifies either the committed block
or the transient in-progress block."
  (let* ((start (point))
	 (in-flight (eq (alist-get 'inFlight activity) t))
	 (text (dsh-bridge--view-literal (alist-get 'summary activity)))
	 (key (if in-flight
		  (cons 'inflight-thinking
			(cons (alist-get 'inFlightId activity)
			      (alist-get 'ord activity)))
		(cons (alist-get 'seq activity) (alist-get 'ord activity)))))
    (insert (if in-flight
		dsh-bridge--view-inflight-thinking-prefix
	      dsh-bridge--view-thinking-prefix)
	    (dsh-bridge--fontify text 'dsh-bridge-view-thinking-face)
	    "\n")
    (add-text-properties start (point) `(dsh-bridge-activity ,key))))

(defun dsh-bridge--view-insert-tool-line (activity &optional unpaired)
  "Insert the line for the tool-call or tool-result ACTIVITY.
UNPAIRED non-nil means ACTIVITY is a result whose call line is absent:
insert it as a settled line of its own, using the result's name and no
summary.

The prefix and name use `dsh-bridge-view-activity-error-face' if
ACTIVITY records an error, else `dsh-bridge-view-activity-face'; the
summary uses `dsh-bridge-view-tool-call-face'.  A call line's
`dsh-bridge-activity' property is its `callId', so a later result can
find and settle it; an unpaired result stores `(tool-result . CALLID)'
instead, which no callId search matches.  The property spans the line's
terminal newline."
  (let* ((err (eq (alist-get 'isError activity) t))
	 (face (if err
		   'dsh-bridge-view-activity-error-face
		 'dsh-bridge-view-activity-face))
	 (name (let ((name (alist-get 'name activity)))
		 (if (or (not (stringp name)) (string-empty-p name))
		     "tool"
		   name)))
	 (body (if unpaired
		   ""
		 (dsh-bridge--view-literal (alist-get 'summary activity))))
	 (id (alist-get 'callId activity))
	 (key (cond (unpaired (cons 'tool-result id))
		    ((stringp id) id)
		    (t (cons 'tool-call id))))
	 (start (point)))
    (insert (cond (err dsh-bridge--view-tool-error-prefix)
		  (unpaired dsh-bridge--view-tool-ok-prefix)
		  (t dsh-bridge--view-tool-call-prefix))
	    (dsh-bridge--fontify name face))
    (unless (or (string-empty-p body) (equal body name))
      (insert " "
	      (dsh-bridge--fontify body 'dsh-bridge-view-tool-call-face)))
    (insert "\n")
    (add-text-properties start (point) `(dsh-bridge-activity ,key))))

(defun dsh-bridge--view-result-spliceable-p (item prefix)
  "Whether result ITEM can be applied with PREFIX already rendered.
A result whose call item is in PREFIX must find its call line in the
buffer; otherwise the body has diverged from the recorded prefix and
the fill must rebuild.  Results whose call is new (or absent) may settle
during the render or stand alone."
  (or (not (eq (car item) 'tool-result))
      (let* ((id (alist-get 'callId (cdr item)))
	     (call-in-prefix
	      (seq-find (lambda (candidate)
			  (and (eq (car candidate) 'tool-call)
			       (equal (alist-get 'callId (cdr candidate))
				      id)))
			prefix)))
	(or (not call-in-prefix)
	    (and (stringp id)
		 (not (string-empty-p id))
		 (save-excursion
		   (goto-char (point-min))
		   (and (text-property-search-forward
			 'dsh-bridge-activity id #'equal)
			t)))))))

(defun dsh-bridge--view-splice-settleable-p (items nold)
  "Whether the splice's new suffix can be applied to the current body.
A result whose call item is in the already-rendered prefix must have a
call line in the buffer; otherwise the buffer has diverged from ITEMS
and the fill must rebuild.  Results whose call is new (or absent) are
allowed to settle during the render or stand alone."
  (let ((prefix (seq-take items nold)))
    (seq-every-p (lambda (item)
		   (dsh-bridge--view-result-spliceable-p item prefix))
		 (nthcdr nold items))))

(defun dsh-bridge--view-handle-tool-result (activity)
  "Handle the tool-call result described by ACTIVITY.
Settle the matching call line when one is already rendered; otherwise
insert the result as a standalone line rather than dropping it.  The
line keeps its own name and summary; only its prefix glyph and face
change, so a second result can settle it again."
  (let* ((id (alist-get 'callId activity))
	 (err (eq (alist-get 'isError activity) t))
	 (match (and (stringp id)
		     (not (string-empty-p id))
		     (save-excursion
		       (goto-char (point-min))
		       (text-property-search-forward
			'dsh-bridge-activity id #'equal))))
	 (start (and match (prop-match-beginning match))))
    (if (and start
	     (save-excursion
	       (goto-char start)
	       (looking-at dsh-bridge--view-tool-prefix-regexp)))
	(let ((key (get-text-property start 'dsh-bridge-activity))
	      (inhibit-read-only t))
	  (save-excursion
	    (goto-char start)
	    (replace-match (if err
			       dsh-bridge--view-tool-error-prefix
			     dsh-bridge--view-tool-ok-prefix))
	    (add-text-properties start (point)
				 (list 'dsh-bridge-activity key)))
	  t)
      ;; If we couldn't update, draw a standalone activity line.
      (dsh-bridge--view-insert-tool-line activity t))))

(defun dsh-bridge--view-render (items)
  "Render ITEMS into the current DSH-View buffer.
Each entry in ITEMS must have the form (KIND . CONTENT), describing a
reply segment or turn activity (see `dsh-bridge--view-turn-items').
New content is inserted at the end of the buffer, and this function
leaves point there."
  (goto-char (point-max))
  (let ((handlers '((segment . dsh-bridge--view-insert-segment)
		    (thinking . dsh-bridge--view-insert-thinking)
		    (tool-call . dsh-bridge--view-insert-tool-line)
		    (tool-result . dsh-bridge--view-handle-tool-result))))
    (dolist (item items)
      (let ((fun (cdr (assq (car item) handlers))))
	(if fun (funcall fun (cdr item))))
      ;; Settling an earlier line restores point there; the next item's
      ;; separator must still be chosen at the body's end.
      (goto-char (point-max)))))

(defun dsh-bridge--view-turn-items (turn)
  "Ordered list of items to show for turn record TURN.
Each entry in the list describes a reply segment or activity (thinking
summary, tool-call, or tool-call result).  Its form is (KIND . CONTENT),
where KIND is `segment', `thinking', `tool-call', or `tool-result', and
CONTENT is the alist from the turn record.  Within a step, thinking
summaries come first, then reply segments, then the remaining activity,
each group in host order.  Activity is omitted when
`dsh-bridge--view-activity' is nil.  TURN must be a turn record; any
other value is a caller error."
  (unless (consp turn)
    (error "dsh-bridge: --view-turn-items called with a non-record TURN"))
  (let ((items nil))
    (dolist (segment (alist-get 'segments turn))
      (let ((step (alist-get 'step segment)))
	(when (numberp step)
	  (push (list step 1 (cons 'segment segment)) items))))
    (when dsh-bridge--view-activity
      (dolist (entry (alist-get 'activity turn))
	(let* ((step (alist-get 'step entry))
	       (kind (let ((kind (alist-get 'kind entry)))
		       (if (symbolp kind) kind (and kind (intern kind)))))
	       (rank (if (eq kind 'thinking) 0 2)))
	  (when (and (numberp step)
		     (memq kind '(thinking tool-call tool-result)))
	    (push (list step rank (cons kind entry)) items)))))
    ;; `push' reversed the host order of each group; restore it, then
    ;; use the stable sort for step and group rank.
    (mapcar #'caddr
	    (sort (nreverse items)
		  (lambda (a b)
		    (or (< (car a) (car b))
			(and (= (car a) (car b))
			     (< (nth 1 a) (nth 1 b)))))))))

(defun dsh-bridge--failure-text (failure)
  "Return the display text for FAILURE.
FAILURE should be an alist of (code . message) entries.  A known code
maps to a fixed display string; anything else falls back to the
host-provided message, else a generic message."
  (let ((code (alist-get 'code failure))
	(message (or (alist-get 'message failure) "")))
    (cond
     ((equal code "AUTH") "API key is invalid")
     ((equal code "QUOTA") "Request quota exhausted.")
     ((equal code "ACCOUNT_QUOTA") "Request quota exhausted.")
     ((equal code "ACCOUNT_SIGNED_OUT") "Stopped because you signed out of DeepSeek.")
     ((equal code "ACCOUNT_SIGN_IN_REQUIRED")
      "Sign in to DeepSeek and ensure the request destination supports account authentication.")
     ((not (string-empty-p message)) message)
     (t "the turn failed"))))

(defun dsh-bridge--view-failure-note (turn)
  "The terminal DSH-View furniture line for TURN's failure, or nil.
TURN is a turn record carrying a `failure' alist entry (code . message).
A known code maps to a display string (see `dsh-bridge--failure-text');
the note is parenthesized and propertized as furniture, so it is never
mistaken for model text and satisfies the terminal-marker conventions."
  (when-let* ((failure (and (consp turn) (alist-get 'failure turn))))
    (dsh-bridge--fontify (format "(failed \u2014 %s)"
				 (dsh-bridge--failure-text failure))
			 'dsh-bridge-view-marker-face)))

(defun dsh-bridge--view-blocked-note (session-id)
  "The terminal DSH-View furniture line for a rejected (`blocked') turn.
Names the archived cause when SESSION-ID is archived, else the generic
rejection text.  Like `dsh-bridge--view-failure-note', the note is
propertized as furniture, so it is never mistaken for model text."
  (let* ((session (dsh-bridge--session-for-id session-id))
	 (text (if (eq (alist-get 'archived session) t)
		   "(blocked: session is archived; unarchive it first)"
		 "(blocked: host rejected and produced no reply)")))
    (dsh-bridge--fontify text 'dsh-bridge-view-marker-face)))

(defun dsh-bridge--view-body-suffix-separator ()
  "Newlines needed between the rendered body and a terminal suffix.
The item protocol leaves a single newline after an activity line and a
blank line after a reply segment, so add only the newlines that the
protocol did not already provide."
  (cond
   ((= (point) (point-min)) "")
   ((not (eq (char-before) ?\n)) "\n\n")
   ((get-text-property (1- (point)) 'dsh-bridge-activity) "\n")
   ((and (> (point) (1+ (point-min)))
	 (eq (char-before (1- (point))) ?\n))
    "")
   (t "\n")))

(defun dsh-bridge--view-insert-suffix (turn session-id)
  "Insert the terminal suffix of TURN for SESSION-ID's view.
TURN should be either a turn record, `new' if the turn is awaiting its
first reply, or `blocked' if the turn was rejected.

The suffix may include a changed-files footer, and/or a message about a
failure, rejection, pending query/approval, answer acknowledgment, new
turn, and/or running turn.  The `dsh-bridge-turn-marker' text property
is applied to any inserted text.  The function may also insert nothing,
if there is nothing additional to report."
  (unless (or (consp turn) (memq turn '(new blocked)))
    (error "dsh-bridge: --view-insert-suffix called with a non-record TURN"))
  (let* ((completed (and (consp turn)
			 (not (dsh-bridge--view-turn-open-p turn))))
	 (files (dsh-bridge--view-changed-files turn))
	 (furniture (if (eq turn 'blocked)
			(dsh-bridge--view-blocked-note session-id)
		      (dsh-bridge--view-failure-note turn))))
    ;; Show a failure or rejection note regardless of the turn
    ;; completion status.  Otherwise, check if the turn is parked on an
    ;; awaiting or answered note, else the continuation marker.
    (unless (or completed furniture)
      (setq furniture
	    (or (dsh-bridge--view-awaiting-note session-id)
		(dsh-bridge--view-approval-note session-id)
		(dsh-bridge--view-answer-note session-id turn)
		(and (eq turn 'new)
		     dsh-bridge--view-running-placeholder)
		(and (consp turn)
		     dsh-bridge--view-running-marker))))
    (when (or files furniture)
      ;; The body already ends at the start of a line under the item
      ;; protocol; add only the extra newlines the suffix needs.
      (let ((old-point (point)))
	(insert (dsh-bridge--view-body-suffix-separator))
	(when files
	  (insert files)
	  (if furniture (insert "\n\n")))
	(if furniture (insert furniture))
	;; Bound the whole suffix, not just the furniture: the leading
	;; separator and the changed-files footer are replaced with it.
	(when (> (point) old-point)
	  (put-text-property old-point (point)
			     'dsh-bridge-turn-marker t))))))

(defun dsh-bridge--view-turn-renders-empty-p (turn)
  "Whether TURN would render an empty DSH-View body and suffix.
A turn may have nothing to render, e.g. if it only has activity
data (but activity rendering is disabled) and no changed files.

Note that this does not include an open turn, which contains a
\"running...\" message at the end."
  ;; Test the slots the rendering is built from instead of building it.
  (and (consp turn)
       (null (alist-get 'segments turn))
       (not (and dsh-bridge--view-activity (alist-get 'activity turn)))
       (null (alist-get 'failure turn))
       (null (and dsh-bridge-view-changed-files (alist-get 'files turn)))
       (not (dsh-bridge--view-turn-open-p turn))))

(defun dsh-bridge--view-segment-key (segment)
  "The identity of SEGMENT: its `(STEP . TIME)' pair."
  (cons (alist-get 'step segment) (alist-get 'time segment)))

(defun dsh-bridge--view-item-key (item)
  "The identity of render ITEM `(KIND . CONTENT)'.
Transient thinking includes its revision and summary so a coarse refresh
invalidates the recorded provenance.  Only boundary keys are compared."
  (let ((kind (car item))
	(entry (cdr item)))
    (cond ((eq kind 'segment)
	   (dsh-bridge--view-segment-key entry))
	  ((eq kind 'thinking)
	   (if (eq (alist-get 'inFlight entry) t)
	       (list 'inflight-thinking
		     (alist-get 'inFlightId entry)
		     (alist-get 'ord entry)
		     (alist-get 'revision entry)
		     (alist-get 'summary entry))
	     (list 'thinking
		   (alist-get 'seq entry)
		   (alist-get 'ord entry))))
	  (t
	   (cons kind (alist-get 'callId entry))))))

(defun dsh-bridge--view-provenance-make (session-id epoch turn items)
  "A provenance plist for the body just rendered from ITEMS at TURN.
ITEMS is the rendered item list.  The current
`dsh-bridge--view-activity' is recorded so a toggle flip invalidates a
recorded splice."
  (list :session session-id
	:epoch epoch
	:turn (and turn (alist-get 'turn turn))
	:activity dsh-bridge--view-activity
	:length (length items)
	:first (and items (dsh-bridge--view-item-key (car items)))
	:last (and items (dsh-bridge--view-item-key (car (last items))))))

(defun dsh-bridge--view-turn-index (turns &optional turn)
  "Index of TURN (a number) in TURNS (newest first), or nil when absent.
If TURN is omitted or nil, default to `dsh-bridge--view-turn'."
  (seq-position turns (or turn dsh-bridge--view-turn)
		(lambda (record number)
		  (equal (alist-get 'turn record) number))))

(defun dsh-bridge--view-turn-position ()
  "Return the position segment for a DSH-View buffer.
This is a string of the form \"(k/n)\" (newest-first, 1-indexed), or nil
if there is no valid positioning.  If the DSH-View buffer is at rest or
mid-browse, k is the index of the shown turn in the session's turn
list (a fetched turn is normally 1).  In turn-following state, the
segment is \"(latest/n)\" instead.

This function uses the turns cache only, and does no synchronous I/O."
  (let ((session dsh-bridge--view-content-session))
    (when-let* ((turns (dsh-bridge--turns-cache-turns session)))
      (let ((total (length turns)))
	(cond (dsh-bridge--view-follow (format " (latest/%d)" total))
	      (dsh-bridge--view-turn
	       (let ((k (dsh-bridge--view-turn-index turns)))
		 (if k (format " (%d/%d)" (1+ k) total)))))))))

(defun dsh-bridge--view-turn-record (&optional session-id)
  "The turn record the current DSH-View buffer displays, or nil.
SESSION-ID defaults to the buffer's content session.  The record is
looked up in the turns cache, so a view still waiting for its first reply
or an empty view yields nil."
  (let ((id (or session-id dsh-bridge--view-content-session))
	(turn dsh-bridge--view-turn))
    (and id (numberp turn)
	 (seq-find (lambda (record)
		     (equal (alist-get 'turn record) turn))
		   (dsh-bridge--turns-cache-turns id)))))

(defun dsh-bridge--view-turn-end-time (record)
  "The ms-epoch time RECORD's turn finished, or nil.
Prefers the `turn/end' `endedAt'; falls back on the time of the turn's
last committed segment."
  (or (alist-get 'endedAt record)
      (alist-get 'time (car (last (alist-get 'segments record))))))

(defun dsh-bridge--view-turn-time-label (session-id)
  "The DSH-View header's turn-time segment for SESSION-ID, or nil.
If the displayed turn has finished and its end time is known, return a
string of the form \"done END-TIME\".  If it is still running and
`dsh-bridge-view-elapsed-ticker' is non-nil, and a start time is
available, return its elapsed run time.

In all other circumstances, return nil.  This function only reads the
turns cache and status tracker, and does no I/O."
  (let* ((record (dsh-bridge--view-turn-record session-id))
	 (turn-open (dsh-bridge--view-turn-open-p record)))
    (cond
     ((and record (not turn-open))
      (let ((end (dsh-bridge--view-turn-end-time record)))
	(when (numberp end)
	  (format "done %s" (dsh-bridge--format-clock end)))))
     ((null dsh-bridge-view-elapsed-ticker) nil)
     (t
      (let ((start (cond (turn-open
			  (alist-get 'startedAt record))
			 ((and (null record) dsh-bridge--view-waiting)
			  (dsh-bridge--status-turn-start session-id)))))
	(when (numberp start)
	  (dsh-bridge--format-duration (- (* 1000 (float-time)) start)
				       'compact)))))))

(defun dsh-bridge--session-views (session-id)
  "Return all live DSH-View buffers showing SESSION-ID.
A nil SESSION-ID matches view buffers not bound to a session."
  (seq-filter (lambda (buf)
		(with-current-buffer buf
		  (equal dsh-bridge--view-content-session session-id)))
	      (dsh-bridge--get-buffers 'dsh-bridge-view-mode)))

(defun dsh-bridge--session-view (session-id)
  "Return a DSH-View buffer showing SESSION-ID, or nil."
  (seq-find (lambda (buf)
	      (with-current-buffer buf
		(equal dsh-bridge--view-content-session session-id)))
	    (dsh-bridge--get-buffers 'dsh-bridge-view-mode)))

(defun dsh-bridge--parked-view ()
  "Return a parked DSH-View buffer, or nil.
This is any DSH-View buffer that is not shown in any window, following a
running turn, or waiting for a reply to a query/approval."
  (seq-find (lambda (buffer)
	      (with-current-buffer buffer
		(and dsh-bridge--view-content-session
		     (not dsh-bridge--view-follow)
		     (not dsh-bridge--view-waiting)
		     (not (get-buffer-window buffer t))
		     (not (assoc dsh-bridge--view-content-session
				 dsh-bridge--pending-questions))
		     (not (assoc dsh-bridge--view-content-session
				 dsh-bridge--pending-approvals)))))
	    (dsh-bridge--get-buffers 'dsh-bridge-view-mode)))

(defun dsh-bridge--view-new (session-id)
  "Create and return a DSH-View buffer for SESSION-ID.
The buffer name is prepared using the display name of SESSION-ID, and
the buffer is put in `dsh-bridge-view-mode' and initialized."
  (let ((name (generate-new-buffer-name
	       (dsh-bridge--session-buffer-base-name "View" session-id))))
    (with-current-buffer (get-buffer-create name)
      (unless (derived-mode-p 'dsh-bridge-view-mode)
	(dsh-bridge-view-mode))
      (setq-local dsh-bridge--view-content-session session-id)
      (setq-local dsh-bridge--auto-name name)
      (current-buffer))))

(defun dsh-bridge--view-rename (buffer session-id)
  "Rename BUFFER for SESSION-ID unless the user chose its name.
A buffer that is automatically named or still carries
`dsh-bridge-view-buffer-name' is renamed; a user-chosen name is kept."
  (with-current-buffer buffer
    (when (or (dsh-bridge--buffer-auto-named-p)
	      (equal (buffer-name) dsh-bridge-view-buffer-name))
      (dsh-bridge--name-buffer-for-session buffer session-id))))

(defun dsh-bridge--view-buffer (session-id &optional dedicated)
  "Return a DSH-View buffer for SESSION-ID, creating one if necessary.
If a live DSH-View buffer is showing SESSION-ID, reuse it.  If DEDICATED
is non-nil or `dsh-bridge-view-buffer-policy' is not `single', rename
the buffer based on the session's display name (unless the user has
explicitly assigned it a name).  If no reusable buffer is available,
create one.  The buffer is returned unfilled and undisplayed."
  (let ((policy (if dedicated 'per-session dsh-bridge-view-buffer-policy))
	(existing (dsh-bridge--session-view session-id)))
    (cond
     (existing
      (unless (eq policy 'single)
	(dsh-bridge--view-rename existing session-id))
      existing)
     ((eq policy 'per-session)
      (dsh-bridge--view-new session-id))
     ((eq policy 'single)
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
	(setq-local dsh-bridge--auto-name nil)
	(current-buffer)))
     (t
      ;; `reuse-idle' means never retarget an active or visible view;
      ;; reuse a parked one when there is one.
      (if-let* ((parked (dsh-bridge--parked-view)))
	  (progn
	    (dsh-bridge--view-rename parked session-id)
	    parked)
	(dsh-bridge--view-new session-id))))))

(defun dsh-bridge--session-activity-shown-p (session-id)
  "Whether any live DSH-View buffer showing SESSION-ID renders activity.
Used to gate the `activity-changed' refetch: a session whose views all have
the toggle off has nothing to redraw for those frames."
  (seq-some (lambda (buf)
	      (with-current-buffer buf
		dsh-bridge--view-activity))
	    (dsh-bridge--session-views session-id)))

(defun dsh-bridge--view-displayed-p (session-id)
  "Whether SESSION-ID is being shown in a visible DSH-View buffer.
A hidden view does not count as \"the user is looking\"."
  (seq-some (lambda (buf) (get-buffer-window buf 'visible))
	    (dsh-bridge--session-views session-id)))

(defun dsh-bridge--view-follow-enter ()
  "Put the current DSH-View buffer into turn-following state.
In this state, the DSH-View buffer tracks the session's newest turn,
filling it automatically and flipping to a newer turn if one starts."
  (let* ((session dsh-bridge--view-content-session)
	 (turns (dsh-bridge--view-turns-refresh t))
	 (newest (car-safe turns))
	 ;; A turn that we are waiting on has no `/turns' record if
	 ;; the session is running but its newest cached turn is
	 ;; already closed.  Handle this specially.
	 (awaited (and newest
		       (numberp (alist-get 'turn newest))
		       (not (dsh-bridge--view-turn-open-p newest))
		       (eq (dsh-bridge--status-state session) 'running))))
    (if awaited
	(dsh-bridge--view-waiting-fill session (alist-get 'turn newest))
      ;; Entering turn-following state by hand ends any waiting state.
      (setq-local dsh-bridge--view-waiting nil)
      (setq-local dsh-bridge--view-turn nil)
      (setq-local dsh-bridge--view-follow t)
      (setq-local dsh-bridge--view-browsing nil)
      (when turns
	(dsh-bridge--view-fill session (car turns) nil t)))
    (setq header-line-format dsh-bridge--view-header-line-format)
    (dsh-bridge--view-ticker-ensure)))

(defun dsh-bridge--view-open (session-alist revisions
					    &optional same-window dedicated)
  "Pop to a DSH-View buffer showing the session described by SESSION-ALIST.
SESSION-ALIST is the body of a successful \"GET /dsh-bridge/turns\"
response, and has a different format from the session alists stored in
`dsh-bridge--sessions-cache':

- `sessionId' (string, required): the session the response describes.
- `turns' (list, optional): the turn records, newest first, each having
  the form of an alist.
- `epoch' (number, optional): the surface's replacement-generation count.
- `running' (boolean, optional): whether the agent is mid-turn.	 Its
  presence (not truthiness) seeds the status tracker.
- `title' (string, optional) and `cwd' (string, optional): display title
  and workspace directory (used for our display cache).

REVISIONS is the `dsh-bridge--status-revision' snapshot taken before the
request that produced SESSION-ALIST.

If SAME-WINDOW is non-nil, try popping to the buffer in the same window.
Return the buffer."
  (let ((id (alist-get 'sessionId session-alist)))
    (unless id
      (error "dsh-bridge: /turns response has no sessionId"))
    (let* ((running-pair (assq 'running session-alist))
	   (running (eq (cdr-safe running-pair) t))
	   (turns-pair (assq 'turns session-alist))
	   (turns (cdr-safe turns-pair))
	   (follow (or (dsh-bridge--view-turn-open-p (car-safe turns))
		       running))
	   (cwd (alist-get 'cwd session-alist))
	   (buffer (dsh-bridge--view-buffer id dedicated)))
      ;; Seed the status tracker when the field is present.
      ;; JSON `false' decodes to nil, so compare value against t.
      (when running-pair
	(dsh-bridge--status-set-if-unmoved revisions id
					   (if running 'running 'idle)))
      ;; Cache the whole turns array: an explicit empty list is a
      ;; known-empty entry that replaces a stale one.
      (when turns-pair
	(dsh-bridge--turns-cache-store id turns
				       (alist-get 'epoch session-alist)))
      ;; Seed the plan/goal header cells on view-open (read-through, so a
      ;; refill of a seeded session never re-fetches).
      (dsh-bridge--plan-goal-refresh id t)
      (with-current-buffer buffer
	(dsh-bridge--view-fill id (car-safe turns) cwd t)
	(when follow
	  (setq-local dsh-bridge--view-follow t))
	(setq header-line-format dsh-bridge--view-header-line-format)
	(dsh-bridge--view-ticker-ensure))
      (funcall (if same-window
		   #'pop-to-buffer-same-window
		 #'pop-to-buffer)
	       buffer)
      buffer)))

(defun dsh-bridge--exit-to-view (buffer &optional invoked-window)
  "Select DSH-View BUFFER after an explicit user action.
If BUFFER is already current, leave the window configuration and point
untouched (this happens after handling an approval request, which uses
the minibuffer without leaving the DSH-View).  Otherwise, reuse a window
already displaying BUFFER, or display it in the selected window.

If INVOKED-WINDOW is non-nil, it specifies the window the action came
from; if this window is displaying the buffer that was current when this
function was invoked, quit it."
  ;; If the user action triggering this function call ran in the
  ;; DSH-View buffer itself, do nothing extra.
  (unless (eq (current-buffer) buffer)
    (let* ((old (current-buffer))
	   (old-window (or (and (window-live-p invoked-window)
				(eq (window-buffer invoked-window) old)
				invoked-window)
			   (get-buffer-window old))))
      ;; A `display-buffer' action list of two functions needs the inner
      ;; list: `(FUNCTIONS . ALIST)' takes its car as the function list.
      (pop-to-buffer buffer '((display-buffer-reuse-window display-buffer-same-window)))
      (if (and old-window (window-live-p old-window)
	       (eq (window-buffer old-window) old))
	  ;; BUFFER kept its own window: dismiss the old buffer's window.
	  (quit-window nil old-window)
	;; The selected window now shows BUFFER; bury the old buffer.
	(bury-buffer old))
      (with-current-buffer buffer
	(goto-char (point-max))))))

(defun dsh-bridge--session-turns (session-id)
  "Return SESSION-ID's parsed \"GET /turns\" response, or nil.
Echoes the host's error and returns nil when the request fails.	 The
response carries the live `running' flag and the folded `turns' list; the
host resumes a cold session as part of resolving the target."
  (let* ((result (dsh-bridge--request
		  "GET" (dsh-bridge--path "/turns" session-id) nil))
	 (status (car result))
	 (alist (cdr result)))
    (cond
     ((null status)
      (message "dsh-bridge: failed to fetch turns")
      nil)
     ((>= status 400)
      (message "dsh-bridge: %s"
	       (or (alist-get 'error alist) (format "HTTP %s" status)))
      nil)
     (t alist))))

(defun dsh-bridge--view-for-session (session-id &optional alist)
  "Return SESSION-ID's DSH-View buffer, refreshed from its turn list.
This function is called when an explicit user action resumes a session.
Fill the DSH-View buffer with the latest turn, and enter turn-following
state if that turn is active.

ALIST, if non-nil, should be an already-fetched \"GET /turns\" response
to consult; otherwise, one is fetched."
  (let* ((alist (or alist (dsh-bridge--session-turns session-id)))
	 (turns-pair (assq 'turns alist))
	 (turns (cdr-safe turns-pair))
	 (running (eq (alist-get 'running alist) t))
	 (buf (dsh-bridge--view-buffer session-id)))
    (when turns-pair
      (dsh-bridge--turns-cache-store session-id turns (alist-get 'epoch alist)))
    (with-current-buffer buf
      (if (and running (null turns))
	  ;; The turn has started but committed nothing: show the same
	  ;; placeholder the prompt flow uses, and follow.
	  (dsh-bridge--view-waiting-fill session-id nil (alist-get 'cwd alist))
	(dsh-bridge--view-fill session-id (car-safe turns)
			       (alist-get 'cwd alist) t t)
	(when (or running (dsh-bridge--view-turn-open-p (car-safe turns)))
	  (setq-local dsh-bridge--view-follow t))
	(setq header-line-format dsh-bridge--view-header-line-format)
	(dsh-bridge--view-ticker-ensure)))
    buf))

(defun dsh-bridge--show-session-view (buffer)
  "Show DSH-View BUFFER, reusing its window else replacing this one.
Unlike `dsh-bridge--exit-to-view', the current buffer's window is left
alone when BUFFER is already displayed: the DSH-Sessions launcher stays on
screen, and `q' from the view restores it when this window was reused.
Point is left at BUFFER's end for tail-following."
  (pop-to-buffer buffer '((display-buffer-reuse-window display-buffer-same-window)))
  (with-current-buffer buffer
    (goto-char (point-max)))
  buffer)

(defun dsh-bridge--view-follow-refill (session-id)
  "Refill every DSH-View buffer following SESSION-ID with its newest turn.
This function is called (via `dsh-bridge--turns-changed') right after a
`replies-changed', `activity-changed', or compaction-end notification
event arrives.  It updates using the cached turn data only, without
performing any further network request."
  (let* ((turns (dsh-bridge--turns-cache-turns session-id))
	 (newest (car-safe turns))
	 (turn (alist-get 'turn newest)))
    (dolist (buf (dsh-bridge--session-views session-id))
      (with-current-buffer buf
	(and newest
	     dsh-bridge--view-follow
	     ;; If the buffer is being prepped for a new turn, drop any
	     ;; update arriving (somehow) for an earlier turn; the awaited
	     ;; turn number is in `dsh-bridge--view-turn'.
	     (or (not dsh-bridge--view-waiting)
		 (and (numberp turn)
		      (numberp dsh-bridge--view-turn)
		      (>= turn dsh-bridge--view-turn)))
	     ;; A record that renders nothing must not replace the view's content.
	     (not (dsh-bridge--view-turn-renders-empty-p newest))
	     (dsh-bridge--view-fill session-id newest nil t t))))))

(defconst dsh-bridge--turns-changed-delay 0.2
  "Seconds to coalesce turn-change nudges for each session.
A multi-step turn emits one `replies-changed' frame per committed
assistant message.  This avoids running a synchronous `/turns' fetch and
refill on every frame, which leads to lag in Emacs.")

(defvar dsh-bridge--turns-changed-timers nil
  "Alist of (SESSION-ID . TIMER) for pending turn refreshes.")

(defun dsh-bridge--turns-changed-schedule (session-id)
  "Schedule a turn refresh for SESSION-ID.
The refresh is throttled by `dsh-bridge--turns-changed-delay'."
  (let ((cell (assoc session-id dsh-bridge--turns-changed-timers)))
    ;; A live timer is the pending refresh; anything else is a stale
    ;; placeholder (a caller that stubbed `run-at-time' in a test).
    (unless (timerp (cdr-safe cell))
      (setq dsh-bridge--turns-changed-timers
	    (assoc-delete-all session-id dsh-bridge--turns-changed-timers))
      (push (cons session-id
		  (run-at-time dsh-bridge--turns-changed-delay nil
			       #'dsh-bridge--turns-changed session-id))
	    dsh-bridge--turns-changed-timers))))

(defun dsh-bridge--turns-changed (session-id)
  "Handle a turn change for SESSION-ID.
This is called from the notifications handler when it receives
`replies-changed', `activity-changed', or a compaction-end frame.
Refresh the turn list, updating turn indicators in the header line, then
refill every turn-following view."
  (setq dsh-bridge--turns-changed-timers
	(assoc-delete-all session-id dsh-bridge--turns-changed-timers))
  (dsh-bridge--view-turns-cache-refresh session-id)
  (dsh-bridge--view-follow-refill session-id))

(defun dsh-bridge--view-ticker-maybe-cancel ()
  "Cancel the view header elapsed ticker, if running."
  (when (timerp dsh-bridge--view-ticker-timer)
    (cancel-timer dsh-bridge--view-ticker-timer)
    (setq dsh-bridge--view-ticker-timer nil)))

(defun dsh-bridge--view-turn-running-p (&optional session-id)
  "Whether the turn displayed by the current DSH-View buffer is running.
SESSION-ID defaults to the buffer's content session.  An open turn record
counts, as does a waiting view that has no cached record yet (a new turn
whose first reply has not arrived)."
  (let ((record (dsh-bridge--view-turn-record session-id)))
    (or (dsh-bridge--view-turn-open-p record)
	(and dsh-bridge--view-waiting (null record)))))

(defun dsh-bridge--view-running-duration-p (&optional buffer)
  "Whether BUFFER's DSH-View header shows a running elapsed duration.
This is non-nil if `dsh-bridge-view-elapsed-ticker' is non-nil, the
displayed turn is running (or the view is waiting for a new turn's first
reply), and a numeric start time is available, so the ticker should be
ticking."
  (with-current-buffer (or buffer (current-buffer))
    (and dsh-bridge-view-elapsed-ticker
	 (dsh-bridge--view-turn-running-p)
	 (let ((record (dsh-bridge--view-turn-record)))
	   (numberp (if record
			(alist-get 'startedAt record)
		      (dsh-bridge--status-turn-start
		       dsh-bridge--view-content-session)))))))

(defun dsh-bridge--view-ticking-buffers ()
  "Live DSH-View buffers showing a running elapsed clock in a visible window."
  (seq-filter (lambda (buf)
		(and (get-buffer-window buf 'visible)
		     (dsh-bridge--view-running-duration-p buf)))
	      (dsh-bridge--get-buffers 'dsh-bridge-view-mode)))

(defun dsh-bridge--view-ticker-ensure ()
  "Start or retain the DSH-View header's elapsed ticker, as needed."
  (if (or (not dsh-bridge-view-elapsed-ticker)
	  (null (dsh-bridge--view-ticking-buffers)))
      (dsh-bridge--view-ticker-maybe-cancel)
    (unless dsh-bridge--view-ticker-timer
      (setq dsh-bridge--view-ticker-timer
	    (run-at-time 1 nil #'dsh-bridge--view-ticker-tick)))))

(defun dsh-bridge--view-ticker-tick ()
  "Ticker body: repaint each ticking view's header, or cancel the timer.
The header is a `:eval' form, so repainting only needs to ask for a
redisplay of the line; the form recomputes the elapsed time itself."
  (setq dsh-bridge--view-ticker-timer nil)
  (let ((bufs (and dsh-bridge-view-elapsed-ticker
		   (dsh-bridge--view-ticking-buffers))))
    (if (null bufs)
	(dsh-bridge--view-ticker-maybe-cancel)
      (dolist (buf bufs)
	(with-current-buffer buf
	  (force-mode-line-update)))
      (setq dsh-bridge--view-ticker-timer
	    (run-at-time 1 nil #'dsh-bridge--view-ticker-tick)))))

(defun dsh-bridge--header-window-width ()
  "The display columns available for the current header line, or nil.
Called from a `header-line-format' `:eval' form, `selected-window' is the
window whose header line is being redisplayed, so the result is that
window's width — the same buffer shown in two windows of different widths
gets two different answers.  One column is subtracted to stay clear of a
right window divider.  Nil when there is no live selected window (a
header builder called outside redisplay)."
  (let ((window (selected-window)))
    (and (windowp window)
	 (window-live-p window)
	 (max 1 (1- (window-total-width window 'floor))))))

(defun dsh-bridge--header-text (string)
  "Return STRING, altered if necessary for use in a header line.
Line breaks are collapsed to spaces, and % is replaced with %%.
If STRING is not a string, return nil."
  (when (stringp string)
    (string-replace "%" "%%"
		    (replace-regexp-in-string "[\n\r\t]+" " " string))))

(defun dsh-bridge--header-text-width (string)
  "Display width of header-line STRING.
STRING is expected to be `header-line'-escaped (see
`dsh-bridge--header-text'), where a literal `%' is written `%%' and so
occupies one column, not two."
  (string-width (string-replace "%%" "%" string)))

(defun dsh-bridge--truncate-to-width (string width)
  "Truncate STRING to WIDTH display columns, ending with an ellipsis.
STRING is expected to be `header-line'-escaped (see
`dsh-bridge--header-text').  The cut is measured and made on the
unescaped text, so a `%%' pair is never split into a lone `%' for the
display engine to consume, then the escaping is restored.  Text
properties on the kept characters are preserved."
  (if (< width 1)
      ""
    (string-replace
     "%" "%%"
     (truncate-string-to-width (string-replace "%%" "%" string)
			       width nil nil t))))

(defconst dsh-bridge--header-flex-floor 8
  "Columns held back for a flexible header segment that follows another.
A greedy leading segment (typically a long session title) must not push a
later flexible segment (the workspace) off the line entirely.")

(defun dsh-bridge--header-line-join (cells width)
  "Join CELLS to make a header-line fitting WIDTH display columns.
The resulting header-line might still exceed WIDTH, in which case the
display engine clips it.  A nil WIDTH disables truncation.

Each cell in CELLS is (TEXT FLEX SUFFIX), where TEXT is a string (the
header-line segment) or nil, FLEX is non-nil if the segment is
variable-length, and SUFFIX (optional) is a string that is appended to
the segment without truncation.  Segments are separated by \" · \".
Cells with empty TEXT are dropped.

Flexible cells occurring earlier in CELLS have priority for using column
space, but the variable `dsh-bridge--header-flex-floor' reserves some
space for subsequent flexible cells."
  (let* ((cells (seq-filter (lambda (cell)
			      (dsh-bridge--normalized-string (car cell)))
			    cells))
	 (sep " · ")
	 (sep-width (string-width sep))
	 (reserves '())
	 left)
    ;; Calculate space left after separators + suffixes + fixed cells:
    (when width
      (setq left (- width (* sep-width (max 0 (1- (length cells))))))
      (dolist (cell cells)
	(setq left (- left (dsh-bridge--header-text-width (or (nth 2 cell) ""))))
	(unless (nth 1 cell) ; fixed-width cell:
	  (setq left (- left (dsh-bridge--header-text-width (car cell)))))))
    ;; RESERVES[N] is the floor total of the flexible cells after N.
    (let ((acc 0))
      (dolist (cell (reverse cells))
	(push acc reserves)
	(when (and (nth 1 cell)
		   (dsh-bridge--normalized-string (car cell)))
	  (setq acc (+ acc (min dsh-bridge--header-flex-floor
				(dsh-bridge--header-text-width (car cell))))))))
    (let ((rest reserves)
	  (pieces '()))
      (dolist (cell cells)
	(let* ((reserve (car rest))
	       (text (car cell))
	       (suffix (or (nth 2 cell) ""))
	       (text-width (dsh-bridge--header-text-width text))
	       ;; Hold the floor back only when that still leaves this
	       ;; cell a usable stub; otherwise it has priority over
	       ;; the cells after it.
	       (allow (cond ((null left) nil)
			    ((> (- left reserve) 3) (- left reserve))
			    (t left))))
	  ;; Accumulate substrings into PIECES, in reverse order.
	  (cond
	   ((or (not (nth 1 cell)) (null left))
	    (push (concat text suffix) pieces))
	   ((<= text-width allow)
	    (setq left (- left text-width))
	    (push (concat text suffix) pieces))
	   ((> allow 3)
	    (setq left (- left allow))
	    (push (concat (dsh-bridge--truncate-to-width text allow) suffix)
		  pieces)))
	  (setq rest (cdr rest))))
      (mapconcat #'identity (nreverse pieces) sep))))

(defvar-keymap dsh-bridge--header-plan-map
  :doc "Local keymap for the clickable plan cell in header lines."
  "<header-line> <mouse-1>" #'dsh-bridge--header-plan-at-mouse)

(defvar-keymap dsh-bridge--header-goal-map
  :doc "Local keymap for the clickable goal cell in header lines."
  "<header-line> <mouse-1>" #'dsh-bridge--header-goal-at-mouse)

(defun dsh-bridge--header-indicator-string (string face keymap help session-id)
  "Return STRING as a clickable header-line indicator for SESSION-ID.
Applies FACE for color, HELP as the hover `help-echo', and KEYMAP so
mouse-1 runs the indicator's command.  The session id travels on the
string: a header-line click names no buffer point, and the click
handler checks the id against the clicked window's session."
  (propertize string
	      'face face
	      'mouse-face 'highlight
	      'help-echo help
	      'keymap keymap
	      'dsh-bridge-session-id session-id))

(defun dsh-bridge--header-compacting-cell (session-id)
  "The header compaction cell for SESSION-ID, or nil.
Shows \"compacting\" in `dsh-bridge-compacting-face' while SESSION-ID has a
context compaction in flight, so a manual or automatic compaction is
visible in the header line rather than only in the echo area."
  (and session-id
       (member session-id dsh-bridge--sessions-compacting)
       (list (propertize "compacting" 'face 'dsh-bridge-compacting-face))))

(defun dsh-bridge--view-progress-cell (session-id)
  "The DSH-View header's shared compaction/context cell for SESSION-ID.
While a compaction is in flight the cell shows \"compacting\";
otherwise, while the displayed turn is running, it shows the cached
context occupancy as `ctx N%'.  Return nil when neither applies."
  (and session-id
       (or (dsh-bridge--header-compacting-cell session-id)
	   (when (dsh-bridge--view-turn-running-p session-id)
	     (when-let* ((label (dsh-bridge--context-label session-id)))
	       (list (dsh-bridge--header-text (concat "ctx " label))))))))

(defun dsh-bridge--header-refresh ()
  "Force the DSH bridge header lines to recompute.
The prompt and view header lines are shared `(:eval)' forms; a bare
`force-mode-line-update' does not always rebuild them, so also re-set
`header-line-format' on every live DSH-Prompt and DSH-View buffer (this
is how `dsh-bridge--status-event-render' refreshes the view headers)."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
	(cond
	 ((derived-mode-p 'dsh-bridge-prompt-mode)
	  (setq header-line-format dsh-bridge--prompt-header-line-format))
	 ((derived-mode-p 'dsh-bridge-view-mode)
	  (setq header-line-format dsh-bridge--view-header-line-format))))))
  (force-mode-line-update t))

(defun dsh-bridge--header-plan-cell (session-id)
  "The header plan-mode cell for SESSION-ID, or nil.
Renders `plan' when active; `plan (queued on)'/`plan (queued off)'
when the live read names the wanted direction; `plan (change queued)'
when only a direction-less pending change is known.  The cell is a
clickable `dsh-bridge-plan-face' indicator: mouse-1 turns plan mode
off (see `dsh-bridge--header-plan-at-mouse')."
  (when-let* ((plan (cdr (assoc session-id dsh-bridge--session-plan))))
    (let* ((pending-pair (assq 'pending plan))
	   (queued (eq (alist-get 'queued plan) t))
	   (active (eq (alist-get 'active plan) t))
	   (text (cond
		  ((and pending-pair
			(not (dsh-bridge--json-false-p (cdr pending-pair))))
		   "plan (queued on)")
		  (pending-pair "plan (queued off)")
		  (queued "plan (change queued)")
		  (active "plan"))))
      (when text
	(list (dsh-bridge--header-indicator-string
	       text 'dsh-bridge-plan-face dsh-bridge--header-plan-map
	       "mouse-1: turn plan mode off" session-id))))))

(defun dsh-bridge--header-goal-cell (session-id)
  "The header goal cell for SESSION-ID, or nil.
`<phase>: <objective>' for an active/paused/blocked goal, with a
` (disarmed)' untruncatable suffix on an active disarmed goal; hidden
when there is no goal or the goal is complete.	The cell is a
clickable `dsh-bridge-goal-face' indicator: mouse-1 pauses an armed
goal, or resumes and rearms a stopped one (see
`dsh-bridge--header-goal-at-mouse')."
  (when-let* ((goal (cdr (assoc session-id dsh-bridge--session-goal))))
    (let* ((snapshot (alist-get 'goal goal))
	   (phase (alist-get 'phase snapshot))
	   (objective (alist-get 'objective snapshot)))
      (when (and (member phase '("active" "paused" "blocked"))
		 (stringp objective))
	(let* ((activation (alist-get 'activation goal))
	       (disarmed (equal activation "disarmed"))
	       ;; The hover text names the direction toggle-goal will
	       ;; take, so a click never acts opposite to its label.
	       (help (if (and (equal phase "active") (equal activation "armed"))
			 "mouse-1: pause the goal"
		       "mouse-1: resume and rearm the goal"))
	       (text (dsh-bridge--header-indicator-string
		      (concat phase ": " (dsh-bridge--header-text objective))
		      'dsh-bridge-goal-face dsh-bridge--header-goal-map
		      help session-id)))
	  (if (and disarmed (equal phase "active"))
	      (list text t
		    (dsh-bridge--header-indicator-string
		     " (disarmed)" 'dsh-bridge-goal-face
		     dsh-bridge--header-goal-map help session-id))
	    (list text t)))))))

(defun dsh-bridge--header-queue-cell (text)
  "Return the pending-prompt count cell TEXT.
The cell is a plain indicator, not a button; `M-p' walks the prompt
history into the pending prelude."
  (list (propertize text
		    'face 'dsh-bridge-queue-face
		    'help-echo "pending prompts; M-p walks the prompt history")))

(defun dsh-bridge--header-queue-cells (session-id)
  "The header queued/steering count cells for SESSION-ID, or nil.
Zero counts are omitted; the header join supplies the separators."
  (let ((counts (cdr (assoc session-id dsh-bridge--session-queue-counts))))
    (when (consp counts)
      (let ((queued (car counts))
	    (steering (cdr counts)))
	(delq nil
	      (list
	       (and (numberp queued) (> queued 0)
		    (dsh-bridge--header-queue-cell
		     (format "%d queued" queued)))
	       (and (numberp steering) (> steering 0)
		    (dsh-bridge--header-queue-cell
		     (format "%d steering" steering)))))))))

(defun dsh-bridge--view-header-line (&optional width)
  "Return the header line for a DSH-View buffer.
This is a string, %-escaped for `header-line-format', in this format:

 <status> <session-pos> <label> · <workspace>
	 [ · plan][ · goal][ · <context>][ · <time>][ · <await>]

WIDTH, if non-nil, is the display columns available; the session label
and workspace label are shortened to fit it.

The session-pos segment is the position in the session's turn
history (see `dsh-bridge--view-turn-position').  The time segment
describes the displayed turn (see `dsh-bridge--view-turn-time-label').
The plan and goal segments report the cached plan and goal state (see
`dsh-bridge--header-plan-cell' and `dsh-bridge--header-goal-cell').
The context segment shows \"compacting\" if the session is being
compacted, otherwise the cached context occupancy if running.
The await segment appears while a question or approval is pending."
  (let* ((id dsh-bridge--view-content-session)
	 (status (dsh-bridge--status-glyph id))
	 (pos (string-trim (or (dsh-bridge--view-turn-position) "")))
	 (label-base (dsh-bridge--header-text
		      (dsh-bridge--session-label id nil t)))
	 (label (dsh-bridge--session-link label-base id))
	 (session (and id (dsh-bridge--session-for-id id)))
	 (workspace (and session
			 (dsh-bridge--header-text
			  (dsh-bridge--workspace-label session))))
	 (archived (and (eq (alist-get 'archived session) t) "archived"))
	 (time (and id (dsh-bridge--view-turn-time-label id)))
	 (plan (and id (dsh-bridge--header-plan-cell id)))
	 (goal (and id (dsh-bridge--header-goal-cell id)))
	 (progress (and id (dsh-bridge--view-progress-cell id)))
	 (await (and id
		     (cond ((assoc id dsh-bridge--pending-questions)
			    "awaiting answer")
			   ((assoc id dsh-bridge--pending-approvals)
			    "awaiting approval"))))
	 (identity (string-join (seq-remove #'string-empty-p (list status pos))
				" "))
	 (prefix (if (string-empty-p identity) " " (concat " " identity " "))))
    (concat prefix
	    (dsh-bridge--header-line-join
	     (list (list label t)
		   (list workspace t)
		   (list archived)
		   plan
		   goal
		   progress
		   (list time nil)
		   (list await nil))
	     (and width (max 1 (- width (string-width prefix))))))))

;;; LaTeX in DSH-View buffers

;; We scan for equations in DSH-View reply segments, to be replaced
;; with rendered images.  A cheap check for any supported delimiter,
;; using `dsh-bridge--latex-delimiter-re', gates a more careful scan.
;; That scan first locates display equations (line-anchored block
;; constructs, which may sit after block quote markers), then looks for
;; inline equations in the gaps between them.  It skips indented code
;; lines and code spans, while fenced code is excluded by
;; `dsh-bridge--view-insert-segment' beforehand.  The annotated TeX
;; drops the block quote markers on continuation lines.  This is not a
;; strict parser, but one favoring speed and simplicity.

(defconst dsh-bridge--latex-max-span 4000
  "Maximum distance to scan for an equation's closer.")

(defconst dsh-bridge--latex-delimiter-re
  (regexp-opt '("$" "\\(" "\\["))
  "Regexp matching the start of a possible LaTeX equation.
This is used by `dsh-bridge--latex-tag-equations' to quickly check if a
reply may contain equations, prior to a more careful scan.")

(defun dsh-bridge--latex-escaped-at-p (position)
  "Return non-nil if the character at POSITION is backslash-escaped.
A character is escaped when an odd number of consecutive backslashes
immediately precede it."
  (save-excursion
    (goto-char position)
    (= (mod (skip-chars-backward "\\\\") 2) 1)))

(defun dsh-bridge--latex-search-unescaped (marker pos limit)
  "Starting from POS, find the first unescaped MARKER before LIMIT.
Return the starting position of that marker, or nil if none is found.
In either case, leave point unchanged.

MARKER is matched literally.  LIMIT bounds where a match may start (the
rest of the match may extend past it)."
  (save-excursion
    (goto-char pos)
    (let ((bound (min (point-max) (+ limit (1- (length marker)))))
          position found)
      (while (and (not found) (search-forward marker bound t))
        (setq position (match-beginning 0))
	(if (dsh-bridge--latex-escaped-at-p position)
	    (goto-char (1+ position))
	  (setq found position)))
      found)))

(defun dsh-bridge--latex-skip-code-span (end)
  "Skip past the Markdown code span at point, up to END.
Point must be at the start of a run of backtick characters.  The code
span must be closed by a later run of exactly the same length.  If no
closer is found, move point past the opening run."
  (let ((run (skip-chars-forward "`" end)))
    (when (> run 0)
      (let ((opener-end (point))
            close)
        (while (and (not close) (re-search-forward "`+" end t))
          ;; No escape-check: backslash is literal in a code span.
          (when (= (- (point) (match-beginning 0)) run)
            (setq close (point))))
        (goto-char (or close opener-end))))))

(defconst dsh-bridge--latex-quote-prefix-re
  "[ ]\\{0,3\\}\\(?:>[ \t]\\{0,4\\}\\)+"
  "Regexp matching block quote markers at the start of a line.
The leading spaces are indentation outside the marker, and each \">\"
may be followed by up to four spaces or tabs.")

(defun dsh-bridge--latex-quote-prefix-end ()
  "Return the end of the block quote prefix at the current line start.
Return nil if no block quote is found."
  (save-excursion
    (beginning-of-line)
    (when (looking-at dsh-bridge--latex-quote-prefix-re)
      (match-end 0))))

(defun dsh-bridge--latex-display-opener-p (position)
  "Whether a display equation opens at POSITION.
POSITION must be where a line's content starts.  The opener must be
either \"\\\\=[\" or \"$$\" (with no third \"$\"), depending on the
styles enabled in `dsh-bridge-view-latex-delimiters'."
  (let* ((styles dsh-bridge-view-latex-delimiters)
	 (bracket (memq 'display-bracket styles))
	 (dollar (memq 'display-dollar styles)))
    (when (or bracket dollar)
      (save-match-data
	(save-excursion
	  (goto-char position)
	  (and (looking-at "\\(\\\\\\[\\|\\$\\$\\(?:[^$]\\|\\'\\)\\)")
	       (if (eq (char-after position) ?\\) bracket dollar)))))))

(defun dsh-bridge--latex-next-display (from end)
  "Search FROM to END for the next display equation.
Return (BLOCK-BEG EQN-BEG EQN-END BLOCK-END DISPLAY) if a valid display
equation was found, or nil otherwise.  DISPLAY, if non-nil, means the
equation ends on its own line (i.e., with nothing, or only whitespace,
from the closer to the line end).  In each case, leave point unchanged.

A display equation must start where a line's content starts, after at
most three spaces and any block quote markers.  Any opening delimiter
not satisfying this is skipped.  A bracket-style equation must end on
its own line.  A dollar-style equation, however, may be followed by
text, in which case it is rendered as an inline equation.  Any equation
that is unclosed, or has zero length, is ignored."
  (save-excursion
    (goto-char from)
    (unless (bolp) (forward-line 1))
    (let (found)
      (while (and (not found) (< (point) end))
	;; Find where a display equation may open on the current line.
	;; This is after the line's block quote markers, if any, and
	;; after up to three spaces of indentation.
	(let (line-start)
	  (save-excursion
	    (let ((prefix-end (dsh-bridge--latex-quote-prefix-end)))
	      (cond
	       ((null prefix-end)
		(beginning-of-line)
		(skip-chars-forward " " (min (line-end-position)
					     (+ (point) 3)))
		(unless (memq (char-after) '(?\s ?\t))
		  (setq line-start (point))))
	       ((not (memq (char-after prefix-end) '(?\s ?\t)))
		(setq line-start prefix-end)))))
          (when (and line-start (< line-start end)
		     (dsh-bridge--latex-display-opener-p line-start))
            (let* ((dollar (eq (char-after line-start) ?$))
		   (beg line-start)
		   (content-start (+ line-start 2))
		   (limit (min end (+ beg dsh-bridge--latex-max-span)))
		   (pos (dsh-bridge--latex-search-unescaped
			 (if dollar "$$" "\\]") content-start limit)))
	      ;; Span must be non-empty (whitespace-only is fine).
	      (when (and pos (< content-start pos))
		(let* ((block-end (+ pos 2))
		       (line-end (save-excursion
				   (goto-char block-end)
				   (skip-chars-forward " \t" end)
				   (or (>= (point) end) (eolp)))))
		  (when (or line-end dollar)
		    (setq found (list beg content-start pos
				      block-end line-end))))))))
        (unless found (forward-line 1)))
      found)))

(defun dsh-bridge--latex-inline-span (start content-start content-end
                                            close-length)
  "Return the inline span at START whose body ends at CONTENT-END, or nil.
CONTENT-START is the first position after the opener, and CLOSE-LENGTH
is the length of the closing delimiter following CONTENT-END.  A span is
valid when its body is non-empty (whitespace-only is OK) and contains no
blank line.  Return (BLOCK-BEG EQN-BEG EQN-END BLOCK-END nil)."
  (and content-end
       (< content-start content-end) ; non-empty body
       (not (save-excursion          ; no blank lines in span
              (goto-char content-start)
              (re-search-forward "\n[ \t]*\\(?:>[ \t]*\\)*\n"
                                 content-end t)))
       (list start content-start content-end
	     (+ content-end close-length) nil)))

(defun dsh-bridge--latex-inline-paren (start end)
  "Match an inline \\(...\\) opened at START, searching before END.
Return (BLOCK-BEG EQN-BEG EQN-END BLOCK-END nil) if the match succeeds.
On failure, move point past the opening delimiter and return nil."
  (let* ((content-start (+ start 2))
         (limit (min end (+ start dsh-bridge--latex-max-span)))
         (found-end (dsh-bridge--latex-search-unescaped
		     "\\)" content-start limit)))
    (or (dsh-bridge--latex-inline-span start content-start found-end 2)
	(progn (goto-char content-start) nil))))

(defun dsh-bridge--latex-inline-dollars (start run end)
  "Match an inline equation opened at START by RUN dollars, up to END.
The equation must be closed with an unescaped run of RUN dollars.
Return (BLOCK-BEG EQN-BEG EQN-END BLOCK-END nil) if the match succeeds;
otherwise, move point past the opening run and return nil."
  (let* ((content-start (+ start run))
         (limit (min end (+ start dsh-bridge--latex-max-span)))
	 found-end done)
    (save-excursion
      (goto-char content-start)
      (while (and (not found-end) (not done))
        (if (not (re-search-forward "\\$+" limit t))
            (setq done t)
          (let ((start (match-beginning 0)))
            (if (and (= (- (match-end 0) start) run)
                     (not (dsh-bridge--latex-escaped-at-p start)))
                (setq found-end start)
	      (goto-char (match-end 0)))))))
    (or (dsh-bridge--latex-inline-span start content-start found-end run)
	(progn (goto-char content-start) nil))))

(defun dsh-bridge--latex-next-inline (from limit)
  "Search FROM to LIMIT for the next inline equation.
Return (BLOCK-BEG EQN-BEG EQN-END BLOCK-END nil), or nil if there is no
inline equation.  Both the opener and its closer lie before LIMIT, so an
inline equation never crosses a display equation.

Inline equations may cross line endings but not blank lines, including a
line with only block quote markers.  Indented code lines and code spans
are not scanned for openers.  Any equation that is unclosed, or has zero
length, is ignored."
  (save-excursion
    (goto-char from)
    (let* ((styles dsh-bridge-view-latex-delimiters)
           ;; Find the next construct to act on: a code span,
           ;; recognized opener, or indented-code line start.
           (search-re (concat "\\(?:`"
                              (if (memq 'inline-paren styles) "\\|\\\\(" "")
                              (if (or (memq 'inline-dollar styles)
                                      (memq 'display-dollar styles))
                                  "\\|\\$+" "")
                              "\\)"
                              "\\|^    \\|^\t"))
           found)
      (while (and (not found) (< (point) limit))
        (if (not (re-search-forward search-re limit t))
            (goto-char limit)
          (let ((beg (match-beginning 0)))
            (cond
             ;; Bypass an indented code line.
             ((memq (char-after beg) '(?\s ?\t))
              (goto-char beg)
              (forward-line 1))
             ;; An escaped delimiter is literal; resume after it.
             ;; This precedes the code span check, so that an escaped
             ;; backtick does not swallow the rest.
             ((dsh-bridge--latex-escaped-at-p beg)
              (goto-char (match-end 0)))
             ;; Bypass a backtick code span.
             ((eq (char-after beg) ?`)
              (goto-char beg)
              (dsh-bridge--latex-skip-code-span limit))
             ((eq (char-after beg) ?\\)
              (setq found (dsh-bridge--latex-inline-paren beg limit)))
             ((eq (char-after beg) ?$)
              (let ((run (- (match-end 0) beg)))
                (cond
                 ;; A single dollar is the opt-in inline-dollar form;
                 ;; a longer run is the multi-dollar inline form.
                 ((and (= run 1) (memq 'inline-dollar styles))
                  (setq found (dsh-bridge--latex-inline-dollars beg 1 limit)))
                 ((and (> run 1) (memq 'display-dollar styles))
                  (setq found (dsh-bridge--latex-inline-dollars beg run limit)))
                 (t
                  (goto-char (match-end 0))))))
             (t
              (goto-char (match-end 0)))))))
      found)))

(defun dsh-bridge--latex-tag-equations (end)
  "Search for LaTeX equations from point to END, and process them.
If an equation is found, call `dsh-bridge-latex-annotate' in the
`dsh-bridge-extras' library to annotate it.  The caller should ensure
that the search region is free of fenced code blocks.

The search proceeds by using `dsh-bridge--latex-next-display' to find
display equations, then `dsh-bridge--latex-next-inline' to find inline
equations in the gaps between them.  Thus, display equations win out
over inline equations that would otherwise enclose them, which roughly
replicates the behavior of the DSH web UI."
  (and dsh-bridge-view-latex
       dsh-bridge-view-latex-delimiters
       (< (point) end)
       ;; Most replies don't contain anything looking like a LaTeX
       ;; delimiter.  Do a quick check and fail fast.
       (save-excursion
         (re-search-forward dsh-bridge--latex-delimiter-re end t))
       (save-excursion
         (let ((pos (point))
               (enabled t)
               span display)
           ;; The code below loads `dsh-bridge-extras' when needed.
           ;; If not installed, stop but don't signal an error.
           (while (and enabled (< pos end))
             (setq display (dsh-bridge--latex-next-display pos end))
             (let ((gap-end (if display (nth 0 display) end)))
               (while (and enabled
                           (setq span (dsh-bridge--latex-next-inline
                                       pos gap-end)))
                 (if (require 'dsh-bridge-extras nil t)
                     (apply 'dsh-bridge-latex-annotate span)
                   (setq enabled nil))
                 (setq pos (nth 3 span))))
             (cond
              ((not enabled))
              (display
               (if (require 'dsh-bridge-extras nil t)
                   (apply 'dsh-bridge-latex-annotate display)
                 (setq enabled nil))
               (setq pos (nth 3 display)))
              (t
               (setq pos end))))))))

;;; Links in reply bodies

;; A reply is Markdown, and file references are links in the form
;; [dsh-bridge.el:4289](emacs/dsh-bridge.el#L4289).  The functions
;; below let mouse-1 and RET follow such a link via Markdown mode's
;; `markdown-follow-link-functions' hook.

(defconst dsh-bridge--view-link-fragment-re
  "\\`[Ll]?\\([0-9]+\\)\\(?:-[Ll]?[0-9]+\\)?\\'"
  "A link fragment naming a line or line range, as in `#L24-L30'.")

(defun dsh-bridge--view-link-target (url)
  "The (FILE . LINE) named by a local file link URL, or nil.
URL is a Markdown link's target.  A `#Lnnn' or `#Lnnn-Lmmm' fragment names
LINE (the range's start); a `:nnn' path suffix names it too.  Returns nil for
everything else — a `scheme://' URL, a plain file link with no line, or an
unrecognized fragment like `#section' — so the caller leaves the URL to
markdown-mode's own handling."
  (when (and (stringp url)
             (not (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" url)))
    (let (path line)
      (if (string-match "\\`\\([^#]*\\)#\\(.*\\)\\'" url)
          (let ((fragment (match-string 2 url)))
            (setq path (match-string 1 url))
            (when (string-match dsh-bridge--view-link-fragment-re fragment)
              (setq line (string-to-number (match-string 1 fragment)))))
        (if (string-match "\\`\\(.+\\):\\([0-9]+\\)\\'" url)
            (setq path (match-string 1 url)
                  line (string-to-number (match-string 2 url)))
          (setq path url)))
      (when (and path (not (string-empty-p path)) line (> line 0))
        (cons path line)))))

(defun dsh-bridge--view-follow-file-link (url)
  "Follow URL as a local file link with a line anchor, or return nil.
Registered buffer-locally in `markdown-follow-link-functions', so it runs
before markdown-mode strips the anchor and visits the file's top; returns nil
for any URL it does not claim."
  (when-let* ((target (dsh-bridge--view-link-target url)))
    (find-file (car target))
    (goto-line (cdr target))
    t))

(defun dsh-bridge--view-property-at-line (property)
  "Return text PROPERTY at point or at the start of the current line."
  (or (get-text-property (point) property)
      (save-excursion
	(beginning-of-line)
	(get-text-property (point) property))))

(defun dsh-bridge-view-enter ()
  "Perform RET's context-sensitive action in a DSH-View buffer.
Visit a changed-file button, answer a live query or approval, follow a
Markdown link, navigate a Markdown table, or inspect the activity item at
point.  Ordinary reply text has no inspector fallback."
  (interactive)
  (cond
   ((not (derived-mode-p 'dsh-bridge-view-mode))
    (user-error "Not in a DSH-View buffer"))
   ((and (button-at (point)) (button-get (button-at (point)) 'path))
    (push-button (point)))
   ((dsh-bridge--view-property-at-line 'dsh-bridge-view-answer)
    (dsh-bridge-answer))
   ;; Try using Markdown mode's link-follower.  But beware: its
   ;; inline-link regexp lets the link text span line breaks, so
   ;; restrict to the current line first.
   ((when (fboundp 'markdown-follow-thing-at-point)
      ;; Markdown mode consults `syntax-ppss', so propertize up to the
      ;; line before restricting.
      (when (fboundp 'syntax-propertize)
	(syntax-propertize (line-end-position)))
      (save-restriction
	(narrow-to-region (line-beginning-position) (line-end-position))
	(or (and (fboundp 'markdown-link-p) (markdown-link-p))
	    (and (fboundp 'markdown-wiki-link-p) (markdown-wiki-link-p))
	    (and (fboundp 'markdown-link-at-pos)
		 (nth 3 (markdown-link-at-pos (point)))))))
    (save-restriction
      (narrow-to-region (line-beginning-position) (point-max))
      (markdown-follow-thing-at-point nil)))
   ((and (fboundp 'markdown-table-at-point-p)
	 (markdown-table-at-point-p)
	 (fboundp 'markdown-enter-key))
    (markdown-enter-key))
   ((dsh-bridge--view-property-at-line 'dsh-bridge-activity)
    (dsh-bridge-inspect-item))
   (t
    (user-error "No RET action at point"))))

;;; Tag navigation in DSH-View buffers

;; A tag is the first visible character of a reply segment, of link
;; text, or of a changed-file button in the footer.  Activity lines are
;; not tags.  Reply segments are identified via the
;; `dsh-bridge-view-segment' property applied during insertion.  Links
;; are identified via the faces applied by GFM View mode's font-lock
;; (if using GFM View mode), or our own scan (if not using GFM View
;; mode).  The footer's file buttons carry a `path' property.

(defconst dsh-bridge--view-link-faces
  '(markdown-link-face markdown-plain-url-face markdown-missing-link-face)
  "Faces applied by Markdown mode to link text.")

(defun dsh-bridge--view-link-face-value-p (value)
  "Whether face property VALUE names one of the Markdown link faces."
  (if (listp value)
      (seq-some (lambda (face) (memq face dsh-bridge--view-link-faces))
		value)
    (memq value dsh-bridge--view-link-faces)))

(defun dsh-bridge--view-link-face-p (position)
  "Whether POSITION carries a Markdown link face.
Check `font-lock-face' as well as `face': wiki-link highlighting sets
the former."
  (or (dsh-bridge--view-link-face-value-p
       (get-text-property position 'face))
      (dsh-bridge--view-link-face-value-p
       (get-text-property position 'font-lock-face))))

(defun dsh-bridge--view-first-visible (beg end)
  "Return the first visible non-whitespace position between BEG and END.
If the range contains no such position, return nil."
  (while (and (< beg end)
	      (or (invisible-p beg)
		  (memq (char-after beg) '(?\s ?\t ?\n ?\r))))
    (setq beg (1+ beg)))
  (and (< beg end) beg))

(defconst dsh-bridge--view-link-tag-re
  (concat
   ;; Inline link or image: the label is the tag.
   "!?\\[\\(?1:[^][\n]+\\)\\]([^()\n]*)"
   ;; Reference link or image: the label is the tag.
   "\\|!?\\[\\(?2:[^][\n]+\\)\\]\\[[^][\n]*\\]"
   ;; Angle-bracketed URL: the URL is the tag.
   "\\|<\\(?3:[a-zA-Z][a-zA-Z0-9+.-]+:[^][ \t\n\r<>,;()]+\\)>"
   ;; E-mail address in angle brackets.
   "\\|<\\(?4:[^][ \t\n\r<>]+@[^][ \t\n\r<>]+\\)>"
   ;; Bare URL with an authority.
   "\\|\\(?5:[a-zA-Z][a-zA-Z0-9+.-]+://[^][ \t\n\r<>;]+\\)"
   ;; Bare mailto: URL.
   "\\|\\(?6:mailto:[^][ \t\n\r<>;]+\\)")
  "Regexp matching link, URL, and e-mail text in a Markdown reply.
Group 1 is an inline link's (or image's) label, group 2 a reference
link's label, group 3 an angle-bracketed URL, group 4 an e-mail
address, and groups 5 and 6 a bare URL.  The first non-nil group
starts at the construct's visible text.")

;; The `dsh-bridge-view-link' property marks links for navigation.  If
;; using GFM View mode (the default), we use link fontification faces
;; for navigation instead.  But we apply the property nonetheless, so
;; that tag navigation still works if GFM View is disabled on the fly.

(defun dsh-bridge--view-tag-links (end)
  "Annotate links in the DSH-View buffer from point to END.
The specified region may be assumed to be free of fenced code blocks.
Scan for links using `dsh-bridge--view-link-tag-re', and apply a
`dsh-bridge-view-link' text property with the value t at the start of
each link.  This property is used for tag navigation in the DSH-View
buffer if link faces applied by GFM View mode are unavailable.
Reference definitions and tagged LaTeX spans are left untagged."
  (save-excursion
    (while (re-search-forward dsh-bridge--view-link-tag-re end t)
      (let ((pos (seq-some (lambda (group) (match-beginning group))
			   '(1 2 3 4 5 6))))
	(and pos
	     (not (get-text-property pos 'dsh-bridge-latex))
	     ;; A URL in a reference definition is not treated as a
	     ;; link (similar to Markdown mode).
	     (not (save-excursion
		    (beginning-of-line)
		    (looking-at "^ \\{0,3\\}\\[[^]\n]+\\]:")))
	     (put-text-property pos (1+ pos)
				'dsh-bridge-view-link t))))))

(defun dsh-bridge--view-link-run-at (position)
  "Return the (BEG . END) range of the link-face run containing POSITION.
Return nil when POSITION does not carry a link face.  A link can change
face values inside its label (bold or inline code), so the run is the
maximal stretch where a link face is present, not one face-value region."
  (when (dsh-bridge--view-link-face-p position)
    (let ((beg position)
	  (end position))
      (while (and (> beg (point-min))
		  (dsh-bridge--view-link-face-p (1- beg)))
	(setq beg (1- beg)))
      (while (and (< end (point-max))
		  (dsh-bridge--view-link-face-p end))
	(setq end (1+ end)))
      (cons beg end))))

(defun dsh-bridge--view-next-gfm-link-tag (position)
  "Return the next GFM-highlighted link tag after POSITION, or nil.
Only links inside a reply segment count; activity and terminal links
are skipped."
  (let ((pos position)
	tag)
    (while (and (not tag) (< pos (point-max)))
      (if (dsh-bridge--view-link-face-p pos)
	  (let* ((run (dsh-bridge--view-link-run-at pos))
		 (candidate (dsh-bridge--view-first-visible
			     (car run) (cdr run))))
	    (if (and candidate
		     (> candidate position)
		     (not (get-text-property position 'dsh-bridge-latex))
		     (get-text-property candidate 'dsh-bridge-view-segment))
		(setq tag candidate)
	      (setq pos (cdr run))))
	(setq pos (min (next-single-property-change
			pos 'face nil (point-max))
		       (next-single-property-change
			pos 'font-lock-face nil (point-max))))))
    tag))

(defun dsh-bridge--view-previous-gfm-link-tag (position)
  "Return the previous GFM-highlighted link tag before POSITION, or nil.
Only links inside a reply segment count; activity and terminal links
are skipped."
  (let ((pos position)
	tag)
    (while (and (not tag) (> pos (point-min)))
      (let ((before (1- pos)))
	(if (dsh-bridge--view-link-face-p before)
	    (let* ((run (dsh-bridge--view-link-run-at before))
		   (candidate (dsh-bridge--view-first-visible
			       (car run) (cdr run))))
	      (if (and candidate
		       (< candidate position)
		       (not (get-text-property candidate 'dsh-bridge-latex))
		       (get-text-property candidate 'dsh-bridge-view-segment))
		  (setq tag candidate)
		(setq pos (car run))))
	  (setq pos (max (previous-single-property-change
			  pos 'face nil (point-min))
			 (previous-single-property-change
			  pos 'font-lock-face nil (point-min)))))))
    tag))

(defun dsh-bridge--view-next-link-tag (position)
  "Return the next textually recognized link tag after POSITION, or nil."
  (save-excursion
    (goto-char position)
    (let (match tag)
      (while (and (not tag)
		  (setq match (text-property-search-forward
			       'dsh-bridge-view-link)))
	(let ((candidate (prop-match-beginning match)))
	  (when (> candidate position)
	    (setq tag candidate))))
      tag)))

(defun dsh-bridge--view-previous-link-tag (position)
  "Return the previous textually recognized link tag before POSITION, or nil."
  (save-excursion
    (goto-char position)
    (let (match tag)
      (while (and (not tag)
		  (setq match (text-property-search-backward
			       'dsh-bridge-view-link)))
	(let ((candidate (prop-match-beginning match)))
	  (when (< candidate position)
	    (setq tag candidate))))
      tag)))

(defun dsh-bridge--view-next-segment-tag (position)
  "Return the tag position of the next reply segment after POSITION, or nil."
  (save-excursion
    (goto-char position)
    (let (match tag)
      (while (and (not tag)
		  (setq match (text-property-search-forward
			       'dsh-bridge-view-segment)))
	(let ((candidate (dsh-bridge--view-first-visible
			  (prop-match-beginning match)
			  (prop-match-end match))))
	  (when (and candidate (> candidate position))
	    (setq tag candidate))))
      tag)))

(defun dsh-bridge--view-previous-segment-tag (position)
  "Return the tag position of the previous reply segment before POSITION.
Return nil when there is none."
  (save-excursion
    (goto-char position)
    (let (match tag)
      (while (and (not tag)
		  (setq match (text-property-search-backward
			       'dsh-bridge-view-segment)))
	(let ((candidate (dsh-bridge--view-first-visible
			  (prop-match-beginning match)
			  (prop-match-end match))))
	  (when (and candidate (< candidate position))
	    (setq tag candidate))))
      tag)))

(defun dsh-bridge--view-next-file-button-tag (position)
  "Return the start of the next changed-file button after POSITION, or nil.
Only buttons carrying a `path' property count, so other buttons a view
might add are ignored."
  (let ((button (next-button position)))
    (while (and button (not (button-get button 'path)))
      (setq button (next-button (button-start button))))
    (and button (button-start button))))

(defun dsh-bridge--view-previous-file-button-tag (position)
  "Return the start of the previous changed-file button before POSITION.
A button containing POSITION counts when its start is before POSITION.
Return nil when there is none."
  (let ((button (previous-button position t)))
    (while (and button
		(or (not (button-get button 'path))
		    (>= (button-start button) position)))
      (setq button (previous-button (button-start button))))
    (and button (button-start button))))

(defun dsh-bridge--view-next-tag-position (position gfm)
  "Return the position of the next tag after POSITION, or nil.
GFM non-nil means link tags come from GFM's link faces; the caller
ensures the buffer is fontified in that case."
  (let ((link (if gfm
		  (dsh-bridge--view-next-gfm-link-tag position)
		(dsh-bridge--view-next-link-tag position)))
	(segment (dsh-bridge--view-next-segment-tag position))
	(file (dsh-bridge--view-next-file-button-tag position)))
    (let ((targets (delq nil (list link segment file))))
      (and targets (apply #'min targets)))))

(defun dsh-bridge--view-previous-tag-position (position gfm)
  "Return the position of the previous tag before POSITION, or nil.
GFM non-nil means link tags come from GFM's link faces; the caller
ensures the buffer is fontified in that case."
  (let ((link (if gfm
		  (dsh-bridge--view-previous-gfm-link-tag position)
		(dsh-bridge--view-previous-link-tag position)))
	(segment (dsh-bridge--view-previous-segment-tag position))
	(file (dsh-bridge--view-previous-file-button-tag position)))
    (let ((targets (delq nil (list link segment file))))
      (and targets (apply #'max targets)))))

(defun dsh-bridge--view-goto-tag (count)
  "Move COUNT tags in this DSH-View buffer.
A positive COUNT moves forward and a negative COUNT backward; 0 does not
move.  Signal a `user-error' when there is no tag in that direction."
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (user-error "Not in a DSH-View buffer"))
  (unless (zerop count)
    (let ((gfm (and (derived-mode-p 'gfm-view-mode)
		    (bound-and-true-p font-lock-mode)))
	  (step (if (< count 0) -1 1)))
      (when gfm
	(font-lock-ensure))
      (dotimes (_ (abs count))
	(let ((target (if (> step 0)
			  (dsh-bridge--view-next-tag-position (point) gfm)
			(dsh-bridge--view-previous-tag-position (point) gfm))))
	  (unless target
	    (user-error (if (> step 0)
			    "No next tag"
			  "No previous tag")))
	  (goto-char target))))))

(defun dsh-bridge-view-next-tag (&optional count)
  "Move to the next tag in this DSH-View buffer.
A tag is the first visible character of a reply segment, of text
recognized as a link (including a bare URL or an e-mail address), or of
a changed-file button in the footer.  Activity lines are not tags.

With prefix COUNT, move that many tags; a negative COUNT moves backwards.
Signal a `user-error' when there is no tag in that direction."
  (interactive "p")
  (dsh-bridge--view-goto-tag (or count 1)))

(defun dsh-bridge-view-previous-tag (&optional count)
  "Move to the previous tag in this DSH-View buffer.
A tag is the first visible character of a reply segment, of text
recognized as a link (including a bare URL or an e-mail address), or of
a changed-file button in the footer.  Activity lines are not tags.

With prefix COUNT, move that many tags; a negative COUNT moves forwards.
Signal a `user-error' when there is no tag in that direction."
  (interactive "p")
  (dsh-bridge--view-goto-tag (- (or count 1))))

;; A conditional expression cannot go directly in the parent slot of
;; `define-derived-mode', since the macro quotes it into the mode
;; metadata and the docstring generation calls `symbol-name' on it.

(defmacro dsh-bridge--define-view-mode (parent)
  "Define `dsh-bridge-view-mode' as a variant of PARENT.
PARENT is `gfm-view-mode' if Markdown mode is installed, or
`special-mode' otherwise."
  `(define-derived-mode dsh-bridge-view-mode ,parent "DSH-View"
     "Major mode to view replies from the DeepSeek Harness (DSH).
The DSH-View buffer is read-only and displays one DSH agent turn,
consisting of a sequence of messages starting from a user prompt and
ending at an idle reply.  If Markdown mode is installed, the replies are
formatted based on GitHub-Flavored Markdown via `gfm-view-mode'.

When invoked, the DSH-View buffer is typically bound to a DSH session.
The commands below let you cycle through the session's turn history,
compose a reply (prompt) for the session, etc.
\\{dsh-bridge-view-mode-map}"
     (setq buffer-read-only t)
     (setq-local dsh-bridge--view-activity dsh-bridge-view-activity)
     ;; Follow a reply's `[label](path#Lnnn)' links through markdown-mode's own
     ;; hook, buffer-locally so the prompt buffer is untouched.
     (when (boundp 'markdown-follow-link-functions)
       (add-hook 'markdown-follow-link-functions
                 #'dsh-bridge--view-follow-file-link nil t))
     (setq-local tool-bar-map dsh-bridge--view-tool-bar-map)))

;; The mode and its `gfm-view-mode' parent are chosen at load time, so the
;; byte-compiler cannot see them through the conditional macro expansion;
;; declare them (mirroring the prompt mode) to keep the compile clean.
(declare-function dsh-bridge-view-mode "dsh-bridge")
(declare-function gfm-view-mode "markdown-mode")
(declare-function markdown-enter-key "markdown-mode")
(declare-function markdown-follow-thing-at-point "markdown-mode")
(declare-function markdown-link-at-pos "markdown-mode")
(declare-function markdown-link-p "markdown-mode")
(declare-function markdown-wiki-link-p "markdown-mode")
(declare-function markdown-table-at-point-p "markdown-mode")
(declare-function dsh-bridge-inspect-item "dsh-bridge-extras")
(declare-function dsh-bridge-inspector-session "dsh-bridge-extras")
(declare-function dsh-bridge-latex-annotate
                  "dsh-bridge-extras"
                  (block-beg eqn-beg eqn-end block-end display))
(declare-function dsh-bridge-latex-reap "dsh-bridge-extras")

;; These are named only in the branch that required markdown-mode, so declare
;; them for the byte-compiler.
(defvar gfm-view-mode-map)
(defvar markdown-follow-link-functions)

;; Defined after the mode's menu (from-menu items resolve the menu bindings
;; at load time); declare it for the byte-compiler.
(defvar dsh-bridge--view-tool-bar-map)

(defvar-keymap dsh-bridge-view-mode-map
  :doc "Keymap for `dsh-bridge-view-mode'."
  ;; Act on the item at point; the command preserves link/table behavior.
  "RET" #'dsh-bridge-view-enter
  ;; Walk the reply's tags instead of Markdown's heading cycle.
  "TAB" #'dsh-bridge-view-next-tag
  "<backtab>" #'dsh-bridge-view-previous-tag
  "r"	#'dsh-bridge-reply
  "M-p" #'dsh-bridge-view-previous-reply
  "M-n" #'dsh-bridge-view-next-reply
  "q" #'quit-window
  "g" #'revert-buffer
  "i" #'dsh-bridge-receive
  "a" #'dsh-bridge-answer
  "k" #'dsh-bridge-stop-session
  "o" #'dsh-bridge-compact-session
  "B" #'dsh-bridge-fork-turn
  "D" #'dsh-bridge-describe-session
  "v" #'dsh-bridge-view-toggle-activity
  "l" #'dsh-bridge-list-sessions)

;; A changed-file footer button carries its own keymap, but buttons
;; created before that map existed (or any button using the stock button
;; map) bind TAB and backtab to the stock navigation commands.  Remap
;; those commands so tag navigation wins in this buffer either way.
(define-key dsh-bridge-view-mode-map [remap forward-button]
  #'dsh-bridge-view-next-tag)
(define-key dsh-bridge-view-mode-map [remap backward-button]
  #'dsh-bridge-view-previous-tag)

;; The parent is a load-time choice, so set it here rather than naming it
;; through `:parent'; `define-derived-mode' (below) sees an existing parent and
;; leaves it alone.
(if (and dsh-bridge-view-gfm (require 'markdown-mode nil t))
    (set-keymap-parent dsh-bridge-view-mode-map gfm-view-mode-map)
  (set-keymap-parent dsh-bridge-view-mode-map special-mode-map))

(if (and dsh-bridge-view-gfm (require 'markdown-mode nil t))
    (dsh-bridge--define-view-mode gfm-view-mode)
  (dsh-bridge--define-view-mode special-mode))

(defconst dsh-bridge--plan-goal-menu
  '(["Plan Mode" dsh-bridge-toggle-plan-mode
     :style toggle
     :selected (dsh-bridge--menu-plan-selected)
     :enable (dsh-bridge--menu-plan-available)
     :help "Toggle plan mode for the session at hand"]
    ("Goal"
     ["Set Goal" dsh-bridge-set-goal
      :help "Set or edit the goal objective"]
     ["Goal Active" dsh-bridge-toggle-goal
      :style toggle
      :selected (dsh-bridge--menu-goal-selected)
      :enable (dsh-bridge--menu-goal-available)
      :help "Pause an armed goal, or resume/rearm a stopped one"]
     ["Clear Goal" dsh-bridge-clear-goal
      :help "Clear the current goal"]))
  "Plan-mode and goal menu items shared by the DSH bridge mode menus.")

(easy-menu-define dsh-bridge-view-menu dsh-bridge-view-mode-map
  "Menu bar menu for DSH-View buffers."
  `("DSH Bridge"
    ["Reply" dsh-bridge-reply
     :enable dsh-bridge--view-content-session
     :help "Bind the prompt buffer to the shown session"]
    ["Branch Turn" dsh-bridge-fork-turn
     :enable (dsh-bridge--menu-target-idle-p)
     :help "Branch the shown turn into a new session"]
    ["Stop Session" dsh-bridge-stop-session
     :enable (dsh-bridge--menu-target-running-p)
     :help "Stop the shown session's running turn"]
    ["Compact Context" dsh-bridge-compact-session
     :enable (dsh-bridge--menu-target-idle-p)
     :help "Ask the host to compact the shown session's context history"]
    ["Receive Message…" dsh-bridge-receive
     :help "Receive the latest message DSH sent to Emacs"]
    ["Describe Session" dsh-bridge-describe-session
     :help "Show the session's read-only report"]
    ["Show Turn Activity" dsh-bridge-view-toggle-activity
     :style toggle
     :selected dsh-bridge--view-activity
     :enable dsh-bridge--view-content-session
     :help "Interleave tool calls, results, and thinking summaries"]
    ,@dsh-bridge--plan-goal-menu
    "---"
    ["List Sessions" dsh-bridge-list-sessions
     :help "Browse DSH sessions"]
    "---"
    ["Refresh" revert-buffer
     :help "Re-fetch the shown session's newest turn"]
    ["Quit Window" quit-window
     :help "Dismiss this buffer"]))

;; Placed after the menu: `tool-bar-local-item-from-menu' resolves the menu
;; bindings at load time.
(defvar dsh-bridge--view-tool-bar-map
  (let ((map (make-sparse-keymap)))
    (tool-bar-local-item "left-arrow" #'dsh-bridge-view-previous-reply
			 'dsh-bridge-view-previous-reply map
			 :rtl "right-arrow" :vert-only t
			 :help "View previous reply")
    (tool-bar-local-item "right-arrow" #'dsh-bridge-view-next-reply
			 'dsh-bridge-view-next-reply map
			 :rtl "left-arrow" :vert-only t
			 :help "View next reply")
    (define-key-after map [separator-1] menu-bar-separator)
    (tool-bar-local-item-from-menu 'dsh-bridge-reply "mail/reply" map
				   dsh-bridge-view-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge-stop-session "cancel" map
				   dsh-bridge-view-mode-map :vert-only t)
    (define-key-after map [separator-2] menu-bar-separator)
    (tool-bar-local-item-from-menu 'dsh-bridge-list-sessions "index" map
				   dsh-bridge-view-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'revert-buffer "refresh" map
				   dsh-bridge-view-mode-map :vert-only t)
    (define-key-after map [separator-3] menu-bar-separator)
    (tool-bar-local-item-from-menu 'quit-window "exit" map
				   dsh-bridge-view-mode-map :vert-only t)
    map)
  "Tool bar for DSH-View buffers.")

(defun dsh-bridge--revert-output (&rest _)
  "Re-fetch the newest turn into the current DSH-View buffer."
  (dsh-bridge-fetch dsh-bridge--view-content-session))

;;; DSH-View history navigation (M-p/M-n)

;; M-p/M-n walk the session's *turns*: each turn is the whole run from a
;; prompt to an idle reply, rendered as one buffer with its segments separated
;; by divider lines.  A turn record carries a stable number, so navigation
;; never disambiguates by text equality (identical one-line segments used to
;; be ambiguous to the old reply-index lookup).

(defun dsh-bridge--turns-cache-entry (session-id)
  "The cached entry for SESSION-ID, in the form (EPOCH . TURNS), or nil.
A nil value means the session has no entry (never fetched).  An entry
whose TURNS is nil is known-empty; see `dsh-bridge--turns-cache'."
  (and session-id
       (cdr (assoc session-id dsh-bridge--turns-cache))))

(defun dsh-bridge--turns-cache-turns (session-id)
  "SESSION-ID's cached turn list (newest first), or nil.
A nil return covers both a session with no entry and a known-empty entry;
distinguish via `dsh-bridge--turns-cache-entry'."
  (let ((entry (dsh-bridge--turns-cache-entry session-id)))
    (and entry (cdr entry))))

(defun dsh-bridge--turns-activity-newest-seq (turn)
  "The newest committed activity `seq' of TURN, or nil when it has none."
  (let ((activity (reverse (alist-get 'activity turn)))
	(seq nil))
    (while (and activity (null seq))
      (let ((candidate (alist-get 'seq (car activity))))
	(when (numberp candidate) (setq seq candidate)))
      (setq activity (cdr activity)))
    seq))

(defun dsh-bridge--turns-record-stale-p (candidate reference)
  "Whether CANDIDATE is an older view of the same turn as REFERENCE.
This covers segment counts, committed activity, turn completion, and
process-local activity snapshots from the same bridge instance."
  (or (< (length (alist-get 'segments candidate))
	 (length (alist-get 'segments reference)))
      (let ((candidate-epoch (alist-get 'activityEpoch candidate))
	    (candidate-revision (alist-get 'activityRevision candidate))
	    (reference-revision (alist-get 'activityRevision reference)))
	(and (stringp candidate-epoch)
	     (equal candidate-epoch (alist-get 'activityEpoch reference))
	     (numberp candidate-revision)
	     (numberp reference-revision)
	     (< candidate-revision reference-revision)))
      (let ((candidate-seq (dsh-bridge--turns-activity-newest-seq candidate))
	    (reference-seq (dsh-bridge--turns-activity-newest-seq reference)))
	(and (numberp reference-seq)
	     (or (null candidate-seq) (< candidate-seq reference-seq))))
      (and (alist-get 'endedAt reference)
	   (null (alist-get 'endedAt candidate)))))

(defun dsh-bridge--turns-cache-store (session-id turns epoch)
  "Replace SESSION-ID's turns cache entry with TURNS at EPOCH.
This function updates `dsh-bridge--turns-cache' using the contents of
TURNS with EPOCH as the history epoch (or nil for a response with no
`epoch' field; such an entry can never serve an incremental request).

If EPOCH matches what is already recorded in `dsh-bridge--turns-cache',
and the newest turn in TURNS is older than the cached one, do
nothing.  Do nothing as well when it names that same newest turn with a
stale record (fewer segments, or missing end facts the cache already
carries): a fetch that started before the turn grew can land after a
fresher one, and must not downgrade it (an out-of-order reply)."
  (when session-id
    (let* ((existing (cdr-safe (assoc session-id dsh-bridge--turns-cache)))
	   (existing-newest-record (car-safe (cdr-safe existing)))
	   (existing-newest (alist-get 'turn existing-newest-record))
	   (newest-record (car-safe turns))
	   (newest (alist-get 'turn newest-record)))
      (unless (and (numberp epoch)
		   (equal epoch (car-safe existing))
		   (numberp existing-newest)
		   (numberp newest)
		   (or (< newest existing-newest)
		       (and (= newest existing-newest)
			    (dsh-bridge--turns-record-stale-p
			     newest-record existing-newest-record))))
	(setq dsh-bridge--turns-cache
	      (assoc-delete-all session-id dsh-bridge--turns-cache))
	(push (cons session-id (cons epoch turns)) dsh-bridge--turns-cache)))))

(defun dsh-bridge--turns-query-path (session-id since epoch)
  "Return the `/turns' request path for SESSION-ID with SINCE/EPOCH params."
  (let ((since-str "")
	(epoch-str ""))
    ;; An incremental fetch needs BOTH `since' and a numeric `epoch'.
    (and (numberp since) (numberp epoch)
	 (setq since-str (format "&since=%d" since)
	       epoch-str (format "&epoch=%d" epoch)))
    (concat (dsh-bridge--path "/turns" session-id) since-str epoch-str)))

(defun dsh-bridge--turns-cache-merge (session-id cached since response epoch)
  "Merge an incremental `/turns' RESPONSE into SESSION-ID's CACHED list.
RESPONSE (newest first) holds every visible turn with `turn >= SINCE' —
inclusive, because the boundary turn is exactly the one that changes mid-turn
(segments append to it, a `turn/end' sets its end facts), so it is resent in
full.  Cached turns with `turn >= SINCE' (normally just the head, since SINCE
names the newest cached turn) are dropped, the response is prepended, and the
entry is stored at EPOCH.  Storing through `dsh-bridge--turns-cache-store'
keeps the merge and the epoch atomic."
  (dsh-bridge--turns-cache-store
   session-id
   (append response
	   (seq-drop-while (lambda (record)
			     (>= (or (alist-get 'turn record) 0) since))
			   cached))
   epoch))

(defun dsh-bridge--turns-cache-fetch (session-id)
  "Fetch SESSION-ID's turn list into `dsh-bridge--turns-cache'.
If the session already has an entry with a numeric epoch and at least
one cached turn, request only the incremental turn data.

If the response's `incremental' field is true, the suffix is merged into
the cached list.  Any other response replaces the entry wholesale.

Return non-nil if the session exists and carries a `turns' list (a
known-empty list counts), and nil otherwise.  Callers can read the
resulting list through `dsh-bridge--turns-cache-turns'."
  (when session-id
    (let* ((cached (dsh-bridge--turns-cache-entry session-id))
	   (cached-epoch (car-safe cached))
	   (cached-turns (cdr-safe cached))
	   (newest (car-safe cached-turns))
	   (since (alist-get 'turn newest))
	   (path (dsh-bridge--turns-query-path session-id
					       since cached-epoch))
	   (result (dsh-bridge--request "GET" path nil))
	   (alist (cdr result))
	   (turns-pair (assq 'turns alist)))
      (when turns-pair
	(let ((turns (cdr turns-pair))
	      ;; An epoch-less response must not downgrade a numeric epoch.
	      (epoch (or (alist-get 'epoch alist) cached-epoch)))
	  (if (and (eq (alist-get 'incremental alist) t)
		   cached-turns
		   (numberp since)
		   ;; The incremental response must end at the `since' turn;
		   ;; anything else is a stale-since corner (an entry evicted
		   ;; and refilled by another path): replace fully instead.
		   (equal since (alist-get 'turn (car (last turns)))))
	      (dsh-bridge--turns-cache-merge session-id cached-turns
					     since turns epoch)
	    (dsh-bridge--turns-cache-store session-id turns epoch)))
	t))))

(defun dsh-bridge--view-turns-refresh (&optional force)
  "Return the cached turn list (newest first) for the current view's session.
Fetches `GET /dsh-bridge/turns' (via `dsh-bridge--turns-cache-fetch') when
FORCE is non-nil or the session has no cache entry.  FORCE keeps the position
count current after a fill or a turn-complete refetch; a known-empty entry is
authoritative until such a forced refresh."
  (when-let* ((session dsh-bridge--view-content-session))
    (when (or force (null (dsh-bridge--turns-cache-entry session)))
      (dsh-bridge--turns-cache-fetch session))
    (dsh-bridge--turns-cache-turns session)))

(defun dsh-bridge--view-turns-cache-refresh (session-id)
  "Force-refresh the cached turn list for the DSH bridge's SESSION-ID.
Call `dsh-bridge--turns-cache-fetch' to fetch the session's turns and
update the cache, then apply necessary updates to any DSH-View buffer
viewing SESSION-ID.  A failed fetch leaves those buffers alone; if the
session is neither shown nor cached, it is left alone."
  (when (and (or (dsh-bridge--session-view session-id)
		 (assoc session-id dsh-bridge--turns-cache))
	     (dsh-bridge--turns-cache-fetch session-id))
    (let ((turns (dsh-bridge--turns-cache-turns session-id)))
      (dolist (buf (dsh-bridge--session-views session-id))
	;; For a mid-browse view, the turn may vanish from the
	;; refreshed list (replaced by compaction, or the list
	;; coming back empty for some reason).	In that case,
	;; leave browsing state, returning to "at rest".
	(with-current-buffer buf
	  (when dsh-bridge--view-browsing
	    (setq dsh-bridge--view-browsing
		  (and dsh-bridge--view-turn
		       (dsh-bridge--view-turn-index turns)
		       t)))
	  (setq header-line-format dsh-bridge--view-header-line-format)))
      (dsh-bridge--view-ticker-ensure))))

(defun dsh-bridge--view-show-turn (index turns)
  "Display turn list INDEX (newest first) in the current DSH-View buffer.
Manual navigation enters browsing state, always leaves turn-following
state, and ends any waiting state (`dsh-bridge--view-waiting')."
  (dsh-bridge--view-fill dsh-bridge--view-content-session (nth index turns)
			 nil t)
  (setq-local dsh-bridge--view-browsing t)
  (setq-local dsh-bridge--view-follow nil)
  (setq header-line-format dsh-bridge--view-header-line-format)
  (dsh-bridge--view-ticker-ensure))

(defun dsh-bridge-view-previous-reply ()
  "Show the previous (older) turn of the shown session.
`M-p' walks the session's turns — each turn is the whole run from a prompt to
an idle reply, shown with every segment it committed.  Entering navigation
from rest force-refreshes the session's turn list, so the step and the
`(k/n)' count are current; subsequent steps reuse the cache.  Also leaves
turn-following state.

A view still waiting for its just-sent turn (the `(running...)' placeholder)
is anchored to a turn the list cannot hold yet, so its first `M-p' shows the
newest cached turn."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (user-error "Not in a DSH-View buffer"))
  (setq-local dsh-bridge--view-follow nil)
  (let ((turns (dsh-bridge--view-turns-refresh
		(not dsh-bridge--view-browsing))))
    (if (null turns)
	(message "No turns in this session.")
      (let* ((index (dsh-bridge--view-turn-index turns))
	     ;; POS is the position the walk steps back from.  The buffer's
	     ;; anchor (`dsh-bridge--view-turn') is normally the displayed
	     ;; turn; when it is a number the list does not hold — the
	     ;; awaited turn of a waiting view, or a turn a refresh dropped —
	     ;; the buffer shows content newer than every cached turn, so the
	     ;; step lands on the newest cached one (position -1).  Only
	     ;; an empty view
	     ;; counts as the newest position itself, whose first M-p steps
	     ;; one older.
	     (pos (cond (index index)
			((numberp dsh-bridge--view-turn) -1)
			(t 0)))
	     (next (1+ pos)))
	(if (>= next (length turns))
	    (message "No earlier turns.")
	  (dsh-bridge--view-show-turn next turns))))))

(defun dsh-bridge-view-next-reply ()
  "In a DSH-View buffer, show the next (newer) turn of the current session."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (user-error "Not in a DSH-View buffer"))
  (if dsh-bridge--view-follow
      (message "Already following newest turn.")
    (let* ((turn dsh-bridge--view-turn)
	   ;; At rest, force-refresh the turn list before deriving the
	   ;; turn index; mid-browse steps reuse the cache.  Content
	   ;; with no displayed turn has no newer turn by definition.
	   (turns (and turn
		       (dsh-bridge--view-turns-refresh
			(not dsh-bridge--view-browsing))))
	   (k (and turns (dsh-bridge--view-turn-index turns turn))))
      (cond
       ((null k)
	(message "No newer turns."))
       ((or (zerop k)
	    (and (= k 1) dsh-bridge-view-follow-at-newest))
	(dsh-bridge--view-follow-enter)
	(message "Following the newest turn."))
       (t
	(dsh-bridge--view-show-turn (1- k) turns))))))

;;; Verbs

(defun dsh-bridge--busy-send-choice ()
  "Ask how to send a prompt to a running session.
Return `queue', `steer', or `cancel'.  Quitting with \\[keyboard-quit]
also cancels, by aborting the command before anything is sent."
  (pcase (car (read-multiple-choice
	       "Session is running; send how? "
	       '((?q "queue" "Queue the prompt to run after the current turn")
		 (?s "steer" "Steer the running turn at its next step boundary")
		 (?c "cancel" "Leave the prompt unsent"))))
    (?q 'queue)
    (?s 'steer)
    (_ 'cancel)))

(defun dsh-bridge--send-choice (steer)
  "Decide how a prompt-sending command deposits its prompt.
STEER is the command's raw prefix argument.  Return `send' for an
ordinary follow-up turn, `queue' or `steer' for a running session, or
`cancel' when the user declines to choose.  An idle session (or one
whose cached status is not `running') always returns `send', ignoring
STEER."
  (if (not (eq (dsh-bridge--status-state (dsh-bridge--effective-session))
	       'running))
      'send
    (cond
     (steer 'steer)
     ((eq dsh-bridge-send-while-running 'queue) 'queue)
     ((eq dsh-bridge-send-while-running 'steer) 'steer)
     (t (dsh-bridge--busy-send-choice)))))

(defun dsh-bridge-send (&optional steer exit)
  "Send the current DSH-Prompt buffer's prompt.
This command must be called in a DSH-Prompt buffer.  By default, a
successful send leaves the prompt buffer current with its text in place
and marked unmodified.  If EXIT is non-nil, bury the prompt buffer and
switch away instead (see `dsh-bridge-send-and-exit').

Attachment tag lines (see `dsh-bridge-attach-file') are uploaded with
the prompt and removed from the kept text on success, so an immediate
resend does not re-upload them.  A prompt with no text but at least one
attachment is allowed.

If `dsh-bridge-prompt-resend-confirm' is non-nil and the text exactly
matches the session's last-sent text, confirm first.

A send with no session target is resolved by the host, which reports the
session it chose; on success, the sending buffer is bound to that
session.  A send that carries the pinned target keeps the buffer's
unbound state rather than freezing the pin into a binding.

A prompt for a session that is already running follows the behavior set
in `dsh-bridge-send-while-running': ask (the default), queue the prompt
without asking, or steer the running turn without asking; however, with
a prefix argument STEER, always steer.

The normal hook `dsh-bridge-prompt-send-hook' runs before the text and
attachments are read, so it may edit the prompt or signal an error to
abort the send.  On success, `dsh-bridge-prompt-sent-hook' runs before
the prompt buffer is buried when EXIT is non-nil.

While the prompt history is showing a pending queue entry, this command
refuses: sending would queue a second copy of a prompt that is already
waiting.  Use `\\[dsh-bridge-prompt-steer]' to steer it or
`\\[dsh-bridge-prompt-withdraw]' to withdraw it and keep its text as a
draft."
  (interactive "P")
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (when (dsh-bridge--prompt-current-pending)
    (user-error "Prompt is still queued; use C-c C-t to steer or C-c C-w to withdraw"))
  ;; Let the hook adjust or veto the prompt before it is captured.
  (run-hooks 'dsh-bridge-prompt-send-hook)
  (let* ((target (dsh-bridge--effective-session))
	 (parsed (dsh-bridge--parse-attachments ; strip attachments
		  (substring-no-properties (buffer-string))))
	 (text (car parsed))
	 (attachments (cdr parsed))
	 ;; Whether this send leaves the choice of session to the
	 ;; host.  Note that a send through `dsh-bridge-pinned-target'
	 ;; must keep following the default.
	 (lazy-p (and (null dsh-bridge--prompt-session)
		      (null dsh-bridge-pinned-target))))
    (cond
     ((and (string-empty-p text) (null attachments))
      (user-error "No text or attachments to send"))
     ;; Guard against an identical re-send to the session.
     ((and dsh-bridge-prompt-resend-confirm
	   (equal text (car-safe
			(cdr-safe
			 (assoc target dsh-bridge--last-sent))))
	   (not (y-or-n-p "Prompt was previously sent.  Resend it? ")))
      (user-error "Aborted"))
     (t
      ;; Do the send.  Record the invoking window, and the time at
      ;; which the prompt leaves.  The latter lets us recognize the
      ;; turn for this send, even if the turn committed (or finished)
      ;; while the synchronous POST was in progress.
      (let ((choice (dsh-bridge--send-choice steer))
	    (window (selected-window))
	    (sent-at (floor (* 1000 (float-time)))))
	(if (eq choice 'cancel)
	    (user-error "Aborted"))
	(dsh-bridge-send-text
	 text
	 ;; This callback runs in the buffer that sent the text:
	 (lambda (sent-id)
	   ;; For a target-less send, use the host's report to bind
	   ;; the buffer to the destination session.  Once a prompt has
	   ;; landed, the buffer must not re-roll the host's choice.
	   (when (and lazy-p sent-id)
	     (dsh-bridge--prompt-bind-session sent-id))
	   ;; Judgment call: we drop attachment tags from the kept
	   ;; text, so an immediate resend cannot re-upload them.
	   (when attachments
	     (dsh-bridge--remove-attachment-tags))
	   (run-hooks 'dsh-bridge-prompt-sent-hook)
	   (if exit
	       (dsh-bridge--prompt-exit sent-id window sent-at)
	     (set-buffer-modified-p nil)))
	 attachments
	 (unless (eq choice 'send) choice)))))))

(defun dsh-bridge-send-and-exit (&optional steer)
  "Send the current DSH-Prompt buffer's prompt, then bury it and switch away.
This is the same as \\[dsh-bridge-send], but with EXIT non-nil.

After a successful send, this command buries the prompt buffer, leaving
its text in place and marked unmodified, and pops to a DSH-View buffer
following the session the host chose (see `dsh-bridge--prompt-exit').
With a prefix argument STEER, always steer a running turn."
  (interactive "P")
  (dsh-bridge-send steer t))

(defun dsh-bridge--after-prompt-view (session-id &optional sent-at)
  "Return a DSH-View buffer for SESSION-ID after a prompt.
This sets up a DSH-VIEW buffer for the session in following state,
initializing its header line and other necessary variables.  SENT-AT, when
non-nil, is the ms-epoch at which the prompt was sent."
  ;; Fetch the session's turn list and record the epoch (for later
  ;; incremental fetches, and to know if a turn is already running).
  (let* ((path (dsh-bridge--path "/turns" session-id))
	 (result (dsh-bridge--request "GET" path nil))
	 (alist (cdr-safe result))
	 (turns-pair (assq 'turns alist))
	 (turns (cdr-safe turns-pair)))
    (when turns-pair
      (dsh-bridge--turns-cache-store session-id turns
				     (alist-get 'epoch alist)))
    (let* ((buf (dsh-bridge--view-buffer session-id))
	   (newest (car-safe turns))
	   ;; A turn that began at or after the send is the turn this send
	   ;; started.	It may already carry text — or have completed outright —
	   ;; by the time the blocking POST returns, in which case the waiting
	   ;; placeholder could never be replaced: its gate rejects any turn not
	   ;; strictly newer than the pre-send one, and the pre-send one would
	   ;; be this very turn.
	   (sent-turn (and sent-at newest
			   (>= (or (alist-get 'startedAt newest) 0)
			       sent-at))))
      (with-current-buffer buf
	(if (and newest (or (dsh-bridge--view-turn-open-p newest) sent-turn))
	    ;; The turn is already running, or finished while the send was on
	    ;; the wire: show it as usual, ending at the tail, so its text is
	    ;; in view.  The explicit `goto-char' also covers a fresh buffer,
	    ;; where the fill itself drops the stale follow state.
	    (progn
	      (dsh-bridge--view-fill session-id newest
				     (alist-get 'cwd alist) t t)
	      (goto-char (point-max)))
	  ;; Otherwise, populate with a "running..." message.
	  (dsh-bridge--view-waiting-fill
	   session-id (and newest (alist-get 'turn newest))
	   (alist-get 'cwd alist)))
	(setq-local dsh-bridge--view-follow t)
	(setq header-line-format dsh-bridge--view-header-line-format)
	(dsh-bridge--view-ticker-ensure))
      ;; A `replies-changed' frame for this send's turn can arrive while the
      ;; blocking POST is still on the wire — before this view and its cache
      ;; entry exist — and the deferred refresh then finds neither and drops
      ;; the frame (see `dsh-bridge--view-turns-cache-refresh').  A turn
      ;; parked on a question produces no later frame, so the placeholder
      ;; above would strand the committed reply.  Both now exist, so replay
      ;; one refresh; it is idempotent, and a frame arriving after this fetch
      ;; still refills normally.
      (when (with-current-buffer buf dsh-bridge--view-waiting)
	(dsh-bridge--turns-changed-schedule session-id))
      buf)))

(defun dsh-bridge--prompt-exit (sent-session-id &optional window sent-at)
  "Clean up after a successful send that exits.
Called from `dsh-bridge-send' with EXIT non-nil after the prompt has
been successfully sent to the DSH bridge, with SENT-SESSION-ID as the
host-reported session id to which the prompt was delivered.  See
`dsh-bridge-send-and-exit'.

Bury the DSH-Prompt buffer, keeping its contents (the sent text also
stays in the prompt history).  The text is marked unmodified, so the
next composition erases it silently — an unsent draft, by contrast, is
kept when composing for the same session (see
`dsh-bridge--prompt-buffer').

If SENT-SESSION-ID is non-nil, show a DSH-View buffer for the session in
turn-following state.  WINDOW, if non-nil, is the window the send was
invoked from.  SENT-AT, if non-nil, is the ms-epoch the prompt was sent;
`dsh-bridge--after-prompt-view' uses it to recognize a turn that started
(or even finished) during the send."
  (when (derived-mode-p 'dsh-bridge-prompt-mode)
    (set-buffer-modified-p nil)
    (if (null sent-session-id)
	(bury-buffer)
      (dsh-bridge--exit-to-view
       (dsh-bridge--after-prompt-view sent-session-id sent-at)
       window))))

(defun dsh-bridge-fetch (&optional session-id same-window dedicated)
  "Fetch the latest DSH turn and show it in a DSH-View buffer.
SESSION-ID, if non-nil, names the session directly; otherwise the
session the command targets is used (see `dsh-bridge--focus-session').
With a prefix argument, read another session for this call only
(defaulting to the current session's title) and use a dedicated
session-named view, promoting an existing shared view instead of
reusing a parked one.  Without a prefix, `dsh-bridge-view-buffer-policy'
applies.

If SAME-WINDOW is non-nil, prefer to show the buffer in the same window.
DEDICATED asks for a dedicated session-named view."
  (interactive
   (let ((explicit current-prefix-arg))
     (list (when explicit
	     (dsh-bridge--read-session-id
	      "Fetch from session" (dsh-bridge--focus-session)))
	   nil
	   (and explicit t))))
  (let ((target (or session-id (dsh-bridge--focus-session)))
	(revisions dsh-bridge--status-revision))
    (pcase-let ((`(,status ,body ,http-status)
		 (dsh-bridge--http "GET" (dsh-bridge--path "/turns" target) nil)))
      (let* ((alist (dsh-bridge--parse-json-body body))
	     (err (dsh-bridge--error-message status http-status alist)))
	(cond
	 (err
	  (message "dsh-bridge: %s" err))
	 ((null alist)
	  (message "dsh-bridge: unreadable response: %s" body))
	 (t
	  ;; A nil target is resolved by the host: record it for display.
	  (unless target
	    (dsh-bridge--record-last-resolved alist))
	  (dsh-bridge--view-open alist revisions same-window dedicated)))))))

(defun dsh-bridge-view-toggle-activity ()
  "Toggle whether this DSH-View buffer shows turn activity.
Turn activity includes tool calls and one-line thinking summaries."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (user-error "Not in a DSH-View buffer"))
  (let ((record (dsh-bridge--view-turn-record))
	(waiting (and dsh-bridge--view-waiting
		      (numberp dsh-bridge--view-turn))))
    (unless (or record waiting)
      (user-error "dsh-bridge: no turn displayed"))
    (setq-local dsh-bridge--view-activity (not dsh-bridge--view-activity))
    (dsh-bridge--view-turns-cache-refresh dsh-bridge--view-content-session)
    ;; Clearing the provenance forces a full rebuild.
    (setq-local dsh-bridge--view-provenance nil)
    (when-let* ((displayed (or (dsh-bridge--view-turn-record) record)))
      (dsh-bridge--view-fill dsh-bridge--view-content-session
			     displayed nil t t))
    (message "Turn activity %s."
	     (if dsh-bridge--view-activity "shown" "hidden"))))

;;;###autoload
(defun dsh-bridge-receive ()
  "Receive the latest \"Send to Emacs\" turn into a DSH-View buffer.
This function pulls the host's pending DSH-to-Emacs entries and displays
the newest in a DSH-View buffer.  It is called automatically by the SSE
notification listener, but can also be called interactively (e.g., if
the user has run `dsh-bridge-notifications-stop' to stop the listener).

Unless `dsh-bridge-receive-pop' is nil, select the buffer.  If several
entries were pending, only the latest is shown."
  (interactive)
  (let* ((result (dsh-bridge--request "GET" "/outbox" nil))
	 (status (car result))
	 (alist (cdr result))
	 entries)
    (cond
     ((null status)
      (message "dsh-bridge: failed to fetch outbox"))
     ((>= status 400)
      (message "dsh-bridge: %s"
	       (or (alist-get 'error alist) (format "HTTP %s" status))))
     ((null (setq entries (alist-get 'entries alist)))
      (message "No messages from the DSH bridge."))
     (t
      (let ((buf (dsh-bridge--display-received entries))
	    (payload (mapcar (lambda (e) (alist-get 'id e)) entries)))
	;; Older entries are superseded only once the newest one renders.
	(when buf
	  (dsh-bridge--request "POST" "/outbox/ack" `((ids . ,payload)))
	  (when dsh-bridge-receive-pop
	    (pop-to-buffer buf))
	  (message "dsh-bridge: %s message%s received"
		   (length entries)
		   (if (= (length entries) 1) "" "s")))
	(when (alist-get 'overflowed alist)
	  (message "dsh-bridge: old messages dropped (outbox overflow)")))))))

(defun dsh-bridge--view-suffix-start ()
  "Return the start of this DSH-View buffer's terminal suffix, or nil.
The suffix is the last run of text with the `dsh-bridge-turn-marker'
property; any text after may be deleted when the buffer updates."
  (let ((start (previous-single-property-change
		(point-max) 'dsh-bridge-turn-marker)))
    ;; A change to nil means the last marked run stopped before
    ;; `point-max'; step back to where that run began.
    (and start
	 (null (get-text-property start 'dsh-bridge-turn-marker))
	 (setq start (previous-single-property-change
		      start 'dsh-bridge-turn-marker)))
    (cond (start start)
	  ;; No change before `point-max': either the whole buffer is
	  ;; marked (suffix starts at `point-min'), or nothing is.
	  ((and (> (point-max) (point-min))
		(get-text-property (point-min)
				   'dsh-bridge-turn-marker))
	   (point-min)))))

(defun dsh-bridge--view-tail-windows (suffix-start)
  "Return non-selected windows tailing the current DSH-View buffer.
A window tails the buffer when it is at `point-max' or anywhere on the
terminal suffix that starts at SUFFIX-START, or nil when there is none."
  (let ((threshold (or suffix-start (point-max))))
    (seq-filter
     (lambda (window)
       (and (not (eq window (selected-window)))
	    (>= (window-point window) threshold)))
     (get-buffer-window-list (current-buffer) nil t))))

(defun dsh-bridge--view-window-points ()
  "Return (WINDOW . POINT) for non-selected windows showing this buffer.
`erase-buffer' collapses these points to `point-min', and the buffer's
`goto-char' cannot restore them.  The selected window is omitted: its
point is the buffer's own."
  (let ((selected (selected-window)))
    (delq nil
	  (mapcar (lambda (window)
		    (unless (eq window selected)
		      (cons window (window-point window))))
		  (get-buffer-window-list (current-buffer) nil t)))))

(defun dsh-bridge--view-splice-turn (session-id turn epoch items)
  "Try to splice new content into the current DSH-View buffer.
SESSION-ID is the session id, TURN is the turn record, EPOCH is the
turn's cached epoch, and ITEMS is a list of items to be shown (in the
format of `dsh-bridge--view-turn-items').  Some of ITEMS may already be
present in the buffer.

Return t if the splice was performed, and nil if it was abandoned: the
session, turn, epoch, or activity toggle differs from the recorded
provenance; the recorded length is not a prefix of ITEMS; a boundary
identity differs; or a result whose call is already rendered has no
call line to settle."
  (when (and session-id (consp turn) (numberp epoch))
    ;; Check if we can splice: the buffer must hold a prefix of the
    ;; new turn, with the same activity state.
    (let* ((prov dsh-bridge--view-provenance)
	   (suffix-start (dsh-bridge--view-suffix-start))
	   (nold (plist-get prov :length))
	   ;; Total length is implied by ITEMS; the boundary identities
	   ;; below detect a displaced window.
	   (nnew (length items)))
      (when (and prov
		 (natnump nold)
		 (equal (plist-get prov :session) session-id)
		 (equal (plist-get prov :turn) (alist-get 'turn turn))
		 (equal (plist-get prov :epoch) epoch)
		 (eq (plist-get prov :activity) dsh-bridge--view-activity)
		 (<= nold nnew)
		 ;; The host's bounded activity window can drop entries from
		 ;; the front while the count stays the same; compare the
		 ;; boundary identities so a displaced window rebuilds.
		 (or (= nold 0)
		     (and (equal (plist-get prov :first)
				 (dsh-bridge--view-item-key (car items)))
			  (equal (plist-get prov :last)
				 (dsh-bridge--view-item-key
				  (nth (1- nold) items)))))
		 (dsh-bridge--view-splice-settleable-p items nold))
	;; Ready: do the splice.
	(let ((tail-windows (dsh-bridge--view-tail-windows suffix-start))
	      tail-p)
	  (let ((inhibit-read-only t))
	    ;; Delete the suffix.  If point was in the suffix (or
	    ;; after, at point-max), this leaves it at point-max.
	    (if suffix-start (delete-region suffix-start (point-max)))
	    (setq tail-p (= (point) (point-max)))
	    ;; Append the new items and reinsert the suffix at the end,
	    ;; all under `inhibit-read-only' and inside the excursion so
	    ;; point is restored after.
	    (save-excursion
	      (dsh-bridge--view-render (nthcdr nold items))
	      (dsh-bridge--view-insert-suffix turn session-id)))
	  (setq-local dsh-bridge--view-provenance
		      (dsh-bridge--view-provenance-make session-id
							epoch turn items))
	  (when tail-p (goto-char (point-max)))
	  ;; Follow the tail in all windows displaying the buffer, not
	  ;; just the selected window.
	  (dolist (window tail-windows)
	    (set-window-point window (point-max)))
	  t)))))

(defun dsh-bridge--view-fill (session-id turn &optional cwd no-turns-refresh splice)
  "Fill the current buffer with TURN as the shown content of SESSION-ID.
The current buffer is put into `dsh-bridge-view-mode' if it is not
already.  This function never displays or selects a window; it only
moves the points of windows already showing the buffer.

TURN is either a turn record (see `dsh-bridge--turns-cache') or nil
(empty content).

CWD is the session's current working directory.

NO-TURNS-REFRESH, if non-nil, means not to refresh the turn list.

SPLICE, if non-nil, means to attempt to splice a turn update in place.
Each reader of the buffer keeps its place, except that one parked on the
tail (at `point-max' or on the terminal furniture) follows it to the new
end.  However, if the turn's provenance record
(`dsh-bridge--view-provenance') does not match the cached turn data, do
a full re-render instead; the same point rule then applies."
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (dsh-bridge-view-mode))
  (add-hook 'kill-buffer-hook #'dsh-bridge--view-ticker-ensure nil t)
  (setq-local revert-buffer-function #'dsh-bridge--revert-output)
  ;; If refilling the session, preserve turn-following state and reset
  ;; the turn activity view toggle to its global default.  If
  ;; switching to a new session, reset turn-following to nil; the
  ;; caller is responsible for enabling it.
  (let ((old dsh-bridge--view-content-session))
    (setq-local dsh-bridge--view-content-session session-id)
    (unless (equal session-id old)
      (setq-local dsh-bridge--view-follow nil)
      (setq-local dsh-bridge--view-activity dsh-bridge-view-activity)))
  ;; Reset other DSH-View vars.
  (setq-local dsh-bridge--view-waiting nil)
  (setq-local dsh-bridge--view-browsing nil)
  (setq-local dsh-bridge--view-turn (alist-get 'turn turn))
  (dsh-bridge--apply-session-directory session-id cwd)
  ;; Fetch the turns data if necessary.
  (unless (or (null session-id) no-turns-refresh)
    (dsh-bridge--view-turns-refresh t))
  (let ((items (and turn (dsh-bridge--view-turn-items turn)))
	(epoch (car (dsh-bridge--turns-cache-entry session-id))))
    ;; Either splice in the update...
    (unless (and splice
		 (dsh-bridge--view-splice-turn session-id turn
					       epoch items))
      ;; ... or fill from scratch.  An incremental refill must put every
      ;; reader back where it was: erasing the buffer collapses window
      ;; points to `point-min', and a window that is not selected has a
      ;; point of its own that `goto-char' does not reach.  A reader on the
      ;; tail (at `point-max' or on the terminal furniture) chases the new
      ;; tail; a reader in the body keeps its place.  An explicit
      ;; replacement, by contrast, starts at the top, or at the tail for a
      ;; following view.
      (let* ((tail-start (and splice (or (dsh-bridge--view-suffix-start)
					 (point-max))))
	     (tail-p (and tail-start (>= (point) tail-start)))
	     (saved-point (point))
	     (window-points (and splice (dsh-bridge--view-window-points))))
	(let ((inhibit-read-only t))
	  ;; A full re-render may show a different turn; drop any span
	  ;; overlays and IDs belonging to the old content.
	  (when (featurep 'dsh-bridge-extras)
	    (dsh-bridge-latex-reap))
	  (erase-buffer)
	  (if (null turn)
	      (setq-local dsh-bridge--view-provenance nil)
	    (dsh-bridge--view-render items)
	    (dsh-bridge--view-insert-suffix turn session-id)
	    (setq-local dsh-bridge--view-provenance
			(dsh-bridge--view-provenance-make
			 session-id epoch turn items))))
	(cond
	 ((not splice)
	  (goto-char (if dsh-bridge--view-follow (point-max) (point-min))))
	 (tail-p
	  (goto-char (point-max)))
	 (t
	  (goto-char (min saved-point (point-max)))))
	(dolist (entry window-points)
	  (set-window-point
	   (car entry)
	   (if (>= (cdr entry) tail-start)
	       (point-max)
	     (min (cdr entry) (point-max))))))))
  (setq header-line-format dsh-bridge--view-header-line-format)
  (dsh-bridge--view-ticker-ensure))

(defun dsh-bridge--display-received (entries)
  "Display the turn addressed by the newest entry of ENTRIES, oldest-first.
Reuses a DSH-View buffer already showing the entry's session, or
acquires one under `dsh-bridge-view-buffer-policy'.  Return the buffer,
or nil if the turn could not be displayed for some reason."
  (let* ((entry (car (last entries)))
	 (session-id (alist-get 'sessionId entry))
	 (turn-number (alist-get 'turn entry)))
    (if (or (not (stringp session-id)) (string= session-id "")
	    (not (numberp turn-number)))
	(progn
	  (message "dsh-bridge: received entry without a session id or turn number")
	  nil)
      (let* ((alist (dsh-bridge--session-turns session-id))
	     (turns-pair (and alist (assq 'turns alist)))
	     (turns (cdr-safe turns-pair))
	     (record (seq-find (lambda (candidate)
				 (equal (alist-get 'turn candidate) turn-number))
			       turns)))
	(when turns-pair
	  (dsh-bridge--turns-cache-store session-id turns
					 (alist-get 'epoch alist)))
	(cond
	 ((null alist) nil)
	 ((null record)
	  (message "dsh-bridge: turn %s is not in the history of session %s"
		   turn-number session-id)
	  nil)
	 (t
	  (let ((buf (dsh-bridge--view-buffer session-id)))
	    (with-current-buffer buf
	      (dsh-bridge--view-fill session-id record (alist-get 'cwd alist) t)
	      (if (dsh-bridge--view-turn-open-p record)
		  (setq-local dsh-bridge--view-follow t
			      dsh-bridge--view-browsing nil)
		(setq-local dsh-bridge--view-browsing t
			    dsh-bridge--view-follow nil)))
	    buf)))))))

(defun dsh-bridge--view-await-refresh (session-id)
  "Re-render the terminal furniture of every DSH-View buffer showing SESSION-ID.
This is called after a query or approval request arrives, or is
answered.  It leaves the main body of the DSH-View buffer untouched,
only updating the terminal furniture (e.g., changing a \"running...\"
line to a query message)."
  (dolist (buf (dsh-bridge--session-views session-id))
    (with-current-buffer buf
      (cond
       (dsh-bridge--view-waiting
	;; No content yet: refresh the placeholder/note line in place.
	(let ((inhibit-read-only t))
	  (when (featurep 'dsh-bridge-extras)
	    (dsh-bridge-latex-reap))
	  (erase-buffer)
	  (dsh-bridge--view-insert-suffix 'new session-id)
	  (goto-char (point-min)))
	;; Rewritten outside `dsh-bridge--view-fill': nothing to reconcile.
	(setq-local dsh-bridge--view-provenance nil)
	(setq header-line-format dsh-bridge--view-header-line-format))
       (t
	(let* ((turns (dsh-bridge--turns-cache-turns session-id))
	       (record (and dsh-bridge--view-turn
			    (seq-find (lambda (r)
					(equal (alist-get 'turn r)
					       dsh-bridge--view-turn))
				      turns))))
	  (when (dsh-bridge--view-turn-open-p record)
	    (dsh-bridge--view-fill session-id record nil t t))))))))

;;; Queries

;; The ask-user path registers an in-process answerer on the host's
;; `user-questions/request` waterfall, ahead of the browser forwarder.
;; While an Emacs SSE client is connected, the bridge offers the
;; question to Emacs and, when the web UI is also open, also hands the
;; request to the browser forwarder so its own Q&A panel appears.
;; Whichever presentation answers first settles the request.  The web
;; UI's cancel button (reported to the host as ASK_CANCELLED) cancels
;; the request on both sides.

;; Depending on the host-supplied `multiSelect' flag (see
;; `dsh-bridge--question-multi-p'), each question may have exclusive
;; or multiply selectable answers, and custom replies may be either
;; mutually exclusive with selectable answers, or co-exist with them.

(defvar-local dsh-bridge--question-request-id nil
  "The bridge-minted request id for this DSH-Question buffer.
This is the id listed under `questionId' on the bridge, which is
distinct from the per-question ids in `dsh-bridge--question-questions'.")

(defvar-local dsh-bridge--question-session nil
  "The session id this DSH-Question buffer asks about.")

(defvar-local dsh-bridge--question-questions nil
  "The parsed question list this DSH-Question buffer renders.")

(defvar-local dsh-bridge--question-selection nil
  "Alist of (QID . (SELECTED-LABEL ...)) for marked options.")

(defvar-local dsh-bridge--question-custom nil
  "Alist of (QID . CUSTOM-TEXT) for typed custom answers.")

(defvar-local dsh-bridge--question-skipped nil
  "List of QIDs the user chose to skip (answered with no selection).")

(defvar-local dsh-bridge--question-resolution nil
  "The DSH-Question buffer's resolution banner, or nil if unresolved.")

(defvar-local dsh-bridge--question-sent nil
  "The outcome (`sent' or `declined') posted from this DSH-Question buffer.
The value is nil if no outcome has been posted (including if the
question is resolved from the DSH web interface).")

(defun dsh-bridge--question-find-buffer (request-id)
  "The live question buffer answering REQUEST-ID, or nil."
  (seq-find (lambda (buffer)
	      (with-current-buffer buffer
		(equal dsh-bridge--question-request-id request-id)))
	    (dsh-bridge--get-buffers 'dsh-bridge-question-mode)))

(defun dsh-bridge--question-mark-resolved (request-id outcome)
  "Mark the DSH-Question buffer for REQUEST-ID as resolved.
OUTCOME says how the question was settled and selects the resolution
banner:

- `sent' (this buffer submitted an answer)
- `declined' (this buffer declined the question)
- `cancelled' (another surface cancelled the question)
- `elsewhere' (another surface answered the question)
- `not-pending' (answer was rejected; question already settled)
- `stale' (turn ended with the question still pending)

For the first four, the banner prefers `dsh-bridge--question-sent' if
that is non-nil.  If the host's resolved frame outruns the answer POST's
response, this buffer's own record is the actual banner.  The last two
do not consult it: a rejected POST leaves the record set although this
buffer did not settle the question.

This function does nothing if the buffer was already resolved. It also
performs no window management; the caller is responsible for displaying
the result on-screen."
  (when-let* ((buffer (dsh-bridge--question-find-buffer request-id)))
    (with-current-buffer buffer
      (unless dsh-bridge--question-resolution
	;; Only a settling outcome consults this buffer's own
	;; record: a rejected POST leaves it set although this
	;; buffer did not settle the question.
	(let* ((msgs '((sent . "Your answer was sent.")
		       (declined . "You declined to answer.")
		       (cancelled . "Query cancelled.")
		       (elsewhere . "Query answered elsewhere \
(not in this buffer).")
		       (not-pending . "Query already resolved.")
		       (stale . "Query no longer pending.")))
	       (settled (memq outcome '(sent declined cancelled elsewhere)))
	       (record (or (and settled
				(alist-get dsh-bridge--question-sent msgs))
			   (alist-get outcome msgs))))
	  (if record
	      (setq-local dsh-bridge--question-resolution record)
	    (error "dsh-bridge: unknown query resolution %S" outcome)))
	(dsh-bridge--question-patch-header)))))

(defun dsh-bridge--ask-user-arrive (session-id request-id questions)
  "Process a newly-arrived query from the DSH bridge.
The announcement is made in the echo area and the session's DSH-View
buffer (if any); the query is stored in `dsh-bridge--pending-questions'.
A repeat of the session's stored request id refreshes that copy silently
(this may happen if another SSE client reconnects, which triggers the DSH
plugin to re-announce pending asks); a different id replaces it, which the
host does only after the previous ask was resolved.

This function does not create the DSH-Question buffer; that is done on
demand by `\\[dsh-bridge-answer]'."
  (let* ((entry (assoc session-id dsh-bridge--pending-questions))
	 (replay (and entry (equal (cadr entry) request-id))))
    (if entry
	(setcdr entry (cons request-id questions))
      (push (cons session-id (cons request-id questions))
	    dsh-bridge--pending-questions))
    (unless replay
      (let* ((first (car questions))
	     (q (and (listp first) (alist-get 'question first))))
	(message "dsh-bridge: session \"%s\" asks: %s (press %s to answer)"
		 (dsh-bridge--session-label session-id nil nil t)
		 (or (and (stringp q) (substring q 0 (min 60 (length q)))) "")
		 (substitute-command-keys "\\[dsh-bridge-answer]")))
      (dsh-bridge--status-event-render session-id)
      ;; DSH-View must say session is parked, not "(continuing...)".
      (dsh-bridge--view-await-refresh session-id))))

(defun dsh-bridge--ask-user-resolved (session-id request-id outcome)
  "Retire a query for SESSION-ID if it was answered or cancelled.
Only the stored request id retires the entry: a frame naming an ask this
session has already moved past leaves the live one alone.  Update the
DSH-Question buffer's banner accordingly."
  (when-let* ((entry (assoc session-id dsh-bridge--pending-questions)))
    (when (equal (cadr entry) request-id)
      (setq dsh-bridge--pending-questions
	    (assoc-delete-all session-id dsh-bridge--pending-questions))))
  (dsh-bridge--status-event-render session-id)
  (dsh-bridge--view-await-refresh session-id)
  (dsh-bridge--question-mark-resolved
   request-id
   (if (equal outcome "cancelled") 'cancelled 'elsewhere)))

;; The DSH-Question buffer

(defun dsh-bridge--question-buffer (session-id request-id questions)
  "Return a DSH-Question buffer for REQUEST-ID.
A live buffer already answering REQUEST-ID is returned, keeping any
in-progress marks untouched.  A name collision (two sessions sharing a
label, each with a pending ask) gets a fresh name."
  (let ((existing (dsh-bridge--question-find-buffer request-id)))
    (if (and existing
	     (null (buffer-local-value 'dsh-bridge--question-resolution
				       existing)))
	existing
      (let* ((base (format "*dsh-bridge-question: %s*"
			   (dsh-bridge--session-label session-id)))
	     (name (if (and (get-buffer base)
			    (with-current-buffer (get-buffer base)
			      (and (eq major-mode 'dsh-bridge-question-mode)
				   (not dsh-bridge--question-resolution))))
		       (generate-new-buffer-name base)
		     base))
	     (buffer (get-buffer-create name)))
	(with-current-buffer buffer
	  (unless (eq major-mode 'dsh-bridge-question-mode)
	    (funcall #'dsh-bridge-question-mode))
	  (setq-local dsh-bridge--question-request-id request-id)
	  (setq-local dsh-bridge--question-session session-id)
	  (setq-local dsh-bridge--question-questions questions)
	  (setq-local dsh-bridge--question-selection nil)
	  (setq-local dsh-bridge--question-custom nil)
	  (setq-local dsh-bridge--question-skipped nil)
	  (setq-local dsh-bridge--question-resolution nil)
	  (setq-local dsh-bridge--question-sent nil)
	  (dsh-bridge--question-render))
	buffer))))

(defun dsh-bridge--question-add-face (start end face)
  "Add FACE from START to END, leaving already-faced characters alone.
FACE is set as the `face' property, the only one this buffer reads: it has no
`font-lock-defaults'.  Existing per-character faces win: the key specs
`substitute-command-keys' produces, and markdown fontification."
  (save-excursion
    (goto-char start)
    (while (< (point) end)
      (let ((next (next-single-property-change (point) 'face nil end)))
	(unless (get-text-property (point) 'face)
	  (put-text-property (point) next 'face face))
	(goto-char next)))))

(defun dsh-bridge--question-fontify-detail (detail)
  "Return DETAIL fontified as GitHub-Flavored Markdown when available.
Gated by `dsh-bridge-question-markdown' and a loadable `markdown-mode';
otherwise return DETAIL unchanged.  The buffer paints its `detail' once, so
there is nothing to cache."
  (if (not (and dsh-bridge-question-markdown (require 'markdown-mode nil t)))
      detail
    (dsh-bridge--question-fontify-detail-1 detail)))

(defun dsh-bridge--question-fontify-detail-1 (detail)
  "Fontify DETAIL with `gfm-view-mode' in a temporary buffer and return it."
  ;; Font Lock leaves each character with both `face' and
  ;; `font-lock-face', and the copied string keeps both as-is.  The
  ;; question buffer uses only `face'; the latter is inert.
  (with-temp-buffer
    (insert detail)
    (let ((inhibit-read-only t))
      (delay-mode-hooks (gfm-view-mode))
      (font-lock-ensure))
    (buffer-substring (point-min) (point-max))))

(defvar-keymap dsh-bridge--question-row-map
  :doc "Local keymap for mouse-clickable option and custom rows.
Placed as a `keymap' text property by
`dsh-bridge--question-add-row-affordance'."
  "<mouse-1>" #'dsh-bridge--question-click
  "<mouse-2>" #'dsh-bridge--question-click)

(defun dsh-bridge--question-add-row-affordance (start end help)
  "Make the option or custom row from START to END mouse-clickable with HELP.
RET and the number keys keep using the row's `dsh-bridge-option' /
`dsh-bridge-option-custom' property; this only adds the pointing device."
  (put-text-property start end 'mouse-face 'highlight)
  (put-text-property start end 'help-echo help)
  (put-text-property start end 'keymap dsh-bridge--question-row-map))

(defmacro dsh-bridge--question-edit (&rest body)
  "Run BODY as a programmatic edit of the read-only DSH-Question buffer.
Undo recording is suppressed and the modified flag cleared: the buffer is a
projection of its state variables, not a document the user edits."
  (declare (indent 0) (debug t))
  `(let ((inhibit-read-only t)
	 (buffer-undo-list t))
     (unwind-protect (progn ,@body)
       (set-buffer-modified-p nil))))

(defun dsh-bridge--question-goto-line-column (line column)
  "Move point to LINE at COLUMN, clamping COLUMN to the line's own width."
  (goto-char (point-min))
  (forward-line (1- line))
  (move-to-column column))

(defun dsh-bridge--question-block-bounds (qid)
  "Return the (START . END) of question QID's block, or nil when absent.
START is the first position whose `dsh-bridge-question-id' is QID, and END is
where that property changes again.  A block's separator newline belongs to the
block that follows it, and the last block ends at `point-max'."
  (let ((limit (point-max))
	(pos (point-min))
	start end)
    (while (and (not start) (< pos limit))
      (let ((next (next-single-property-change
		   pos 'dsh-bridge-question-id nil limit)))
	(when (equal (get-text-property pos 'dsh-bridge-question-id) qid)
	  (setq start pos
		end (next-single-property-change
		     pos 'dsh-bridge-question-id nil limit)))
	(setq pos next)))
    (and start (cons start end))))

(defun dsh-bridge--question-span (prop qid)
  "Return the (START . END) of question QID's PROP span, or nil.
The span lies inside QID's block and carries QID as its PROP value."
  (when-let* ((block (dsh-bridge--question-block-bounds qid)))
    (let* ((limit (cdr block))
	   (start (next-single-property-change (car block) prop nil limit)))
      (when (and start (< start limit)
		 (equal (get-text-property start prop) qid))
	(cons start
	      (or (next-single-property-change start prop nil limit)
		  limit))))))

(defun dsh-bridge--question-header-bounds ()
  "Return the (START . END) of the buffer's header/banner line, or nil.
The header is the buffer's first paragraph and ends after its own newline, so
patching it leaves the key-help paragraph below untouched."
  (when (eq t (get-text-property (point-min) 'dsh-bridge-question-header))
    (cons (point-min)
	  (or (next-single-property-change
	       (point-min) 'dsh-bridge-question-header nil (point-max))
	      (point-max)))))

(defun dsh-bridge--question-insert-controls (question selected custom)
  "Insert QUESTION's option rows and custom row at point.
SELECTED is the list of marked option labels and CUSTOM the typed custom
answer, both read from this buffer's state.  Each row carries its
`dsh-bridge-option' / `dsh-bridge-option-custom' property, its faces, and its
mouse affordance, and the `dsh-bridge-question-controls' property covers the
whole region.  Return the region as (START . END), END being just past the
custom row's trailing newline: a patch deletes exactly what this re-inserts."
  (let ((start (point))
	(i 0))
    (dolist (opt (alist-get 'options question))
      (setq i (1+ i))
      (let* ((label (or (alist-get 'label opt) ""))
	     (desc (alist-get 'description opt))
	     (marked (member label selected))
	     (row-start (point)))
	(insert "  ")
	(dsh-bridge--insert "[" 'dsh-bridge-question-furniture-face)
	(dsh-bridge--insert (if marked "x" " ")
			    (if marked
				'dsh-bridge-question-selected-face
			      'dsh-bridge-question-furniture-face))
	(dsh-bridge--insert "]" 'dsh-bridge-question-furniture-face)
	(insert " ")
	(dsh-bridge--insert (format "%d." i)
			    'dsh-bridge-question-furniture-face)
	(insert " ")
	(dsh-bridge--insert label
			    (if marked
				'dsh-bridge-question-selected-face
			      'dsh-bridge-question-option-face))
	(if (and (stringp desc) (not (string-empty-p desc)))
	    (progn
	      (insert " ")
	      (dsh-bridge--insert (concat "— " desc)
				  'dsh-bridge-question-furniture-face)))
	(insert "\n")
	(put-text-property row-start (1- (point)) 'dsh-bridge-option label)
	(put-text-property row-start (1- (point))
			   'rear-nonsticky '(dsh-bridge-option))
	(dsh-bridge--question-add-row-affordance
	 row-start (1- (point)) "mouse-1: toggle this option")))
    ;; The custom-answer row is always present (the web UI offers one per
    ;; question).  Note that we don't draw this as a checkbox.
    (let* ((has-custom (and custom (not (string-empty-p custom))))
	   (row-start (point)))
      (insert "      ")
      (dsh-bridge--insert "c." 'dsh-bridge-question-furniture-face)
      (insert " ")
      (if has-custom
	  (progn
	    (dsh-bridge--insert (concat "Custom answer: " custom)
				'dsh-bridge-question-custom-value-face)
	    (insert " ")
	    (dsh-bridge--insert "(RET to edit; empty clears)"
				'dsh-bridge-question-furniture-face))
	(dsh-bridge--insert "Type a custom answer..."
			    'dsh-bridge-question-furniture-face)
	(insert " ")
	(dsh-bridge--insert "(RET here or `c')"
			    'dsh-bridge-question-furniture-face))
      (insert "\n")
      (put-text-property row-start (1- (point))
			 'dsh-bridge-option-custom t)
      (put-text-property row-start (1- (point))
			 'rear-nonsticky '(dsh-bridge-option-custom))
      (dsh-bridge--question-add-row-affordance
       row-start (1- (point)) "mouse-1: type a custom answer"))
    (put-text-property start (point)
		       'dsh-bridge-question-controls
		       (alist-get 'id question))
    (cons start (point))))

(defun dsh-bridge--question-render ()
  "Populate the current DSH-Question buffer."
  (dsh-bridge--question-edit
   (erase-buffer)
   (let ((start (point)))
     (if dsh-bridge--question-resolution
	 ;; The session is no longer waiting; the resolution banner takes
	 ;; the header's place.
	 (dsh-bridge--insert dsh-bridge--question-resolution
			     'dsh-bridge-question-banner-face t)
       (dsh-bridge--insert (format "Session \"%s\" is waiting for your answer\n"
				   (dsh-bridge--session-label
				    dsh-bridge--question-session))
			   'dsh-bridge-question-heading-face))
     (put-text-property start (point) 'dsh-bridge-question-header t)
     (put-text-property start (point) 'rear-nonsticky
			'(dsh-bridge-question-header)))
   ;; The buffer itself must say how to work it: the mode docstring is not
   ;; visible, and the keys (RET selects, C-c C-c submits) are not guessable.
   ;; `substitute-command-keys' faces the key specs it substitutes; the prose
   ;; takes the furniture face only where those key faces are absent.
   (let ((start (point)))
     (insert (substitute-command-keys
	      (concat
	       "Mark an option with \\[dsh-bridge--question-toggle-at-point] "
	       "or its number key.  To answer with free text, press "
	       "\\[dsh-bridge--question-toggle-at-point] on the `c' row "
	       "(or `c' anywhere in the question): the answer is read in the "
	       "minibuffer, and an empty entry clears it.  On a single-choice "
	       "question a custom answer replaces any marked option; on a "
	       "multi-choice one it accompanies them.\n"
	       "\\[dsh-bridge--question-skip] skips the question at point, "
	       "\\[dsh-bridge--question-next] moves between questions.\n"
	       "\\[dsh-bridge--question-submit] submits your answers, "
	       "\\[dsh-bridge--question-decline] declines (cancels the tool call).\n\n")))
     (dsh-bridge--question-add-face
      start (point) 'dsh-bridge-question-furniture-face))
   (let ((n 0)
	 (total (length dsh-bridge--question-questions)))
     (dolist (question dsh-bridge--question-questions)
       (let* ((qid (alist-get 'id question))
	      (qtext (alist-get 'question question))
	      (header (alist-get 'header question))
	      (detail (alist-get 'detail question))
	      (selected (cdr (assoc qid dsh-bridge--question-selection)))
	      (custom (cdr (assoc qid dsh-bridge--question-custom)))
	      (skipped (member qid dsh-bridge--question-skipped))
	      (block-start (point)))
	 (when (> n 0) (insert "\n"))
	 (setq n (1+ n))
	 (dsh-bridge--insert (format "Question %d of %d" n total)
			     'dsh-bridge-question-furniture-face)
	 (when skipped
	   (let ((skip-start (point)))
	     (dsh-bridge--insert " — skipped" 'dsh-bridge-question-skip-face)
	     (put-text-property skip-start (point)
				'dsh-bridge-question-skip qid)
	     (put-text-property skip-start (point) 'rear-nonsticky
				'(dsh-bridge-question-skip))))
	 (insert "\n\n")
	 (when (and (stringp header) (not (string-empty-p header)))
	   (dsh-bridge--insert (concat header "\n")
			       'dsh-bridge-question-heading-face))
	 (dsh-bridge--insert (concat (or qtext "") "\n")
			     'dsh-bridge-question-text-face)
	 ;; The reviewed artifact (a plan-review's plan markdown) must be
	 ;; visible: deciding on it blind is worse than not surfacing it.
	 (when (and (stringp detail) (not (string-empty-p detail)))
	   (let ((start (point)))
	     (insert "\n" (dsh-bridge--question-fontify-detail detail) "\n")
	     (dsh-bridge--question-add-face
	      start (point) 'dsh-bridge-question-detail-face)))
	 (insert "\n")
	 (dsh-bridge--question-insert-controls question selected custom)
	 (put-text-property block-start (point) 'dsh-bridge-question-id qid))))
   (goto-char (point-min))))

(defun dsh-bridge--question-patch-controls (qid)
  "Rewrite question QID's option rows and custom row from the current state.
Point's line and column survive, because the region keeps its line count.  A
full `dsh-bridge--question-render' is the fallback when the block or its
controls region cannot be located."
  (let* ((bounds (dsh-bridge--question-span 'dsh-bridge-question-controls qid))
	 (question (dsh-bridge--find-by-id qid dsh-bridge--question-questions))
	 (block (dsh-bridge--question-block-bounds qid))
	 ;; Re-apply the block's own id string, never QID as handed in: a block
	 ;; is one run for `next-single-property-change', which compares with
	 ;; `eq', so an equal-but-distinct string would split it in two.
	 (id (and block (get-text-property (car block)
					   'dsh-bridge-question-id)))
	 (line (line-number-at-pos))
	 (column (current-column)))
    (if (or (null bounds) (null question))
	(progn
	  (dsh-bridge--question-render)
	  (dsh-bridge--question-goto-line-column line column))
      (dsh-bridge--question-edit
       (goto-char (car bounds))
       (delete-region (car bounds) (cdr bounds))
       (let ((region (dsh-bridge--question-insert-controls
		      question
		      (cdr (assoc qid dsh-bridge--question-selection))
		      (cdr (assoc qid dsh-bridge--question-custom)))))
	 ;; Plain `insert' inherits no text properties, so the block's
	 ;; `dsh-bridge-question-id' run is re-applied over the rewritten
	 ;; region in one shot.
	 (put-text-property (car region) (cdr region)
			    'dsh-bridge-question-id (or id qid))))
      (dsh-bridge--question-goto-line-column line column))))

(defun dsh-bridge--question-patch-skip (qid)
  "Show or hide question QID's \"— skipped\" suffix to match the state.
Point's line and column survive.  A full `dsh-bridge--question-render' is the
fallback when QID's block cannot be located."
  (let ((bounds (dsh-bridge--question-span 'dsh-bridge-question-skip qid))
	(block (dsh-bridge--question-block-bounds qid))
	(skipped (and (member qid dsh-bridge--question-skipped) t))
	(line (line-number-at-pos))
	(column (current-column)))
    (cond
     ((null block)
      (dsh-bridge--question-render))
     ((and skipped bounds))		; already shown
     ((and skipped (null bounds))
      (dsh-bridge--question-edit
       ;; The block's first line is the title line; every block but the first
       ;; starts on its own separator newline.
       (goto-char (car block))
       (when (eq (char-after) ?\n) (forward-char 1))
       (let ((start (line-end-position)))
	 (goto-char start)
	 (dsh-bridge--insert " — skipped" 'dsh-bridge-question-skip-face)
	 (put-text-property start (point) 'dsh-bridge-question-skip qid)
	 (put-text-property
	  start (point) 'dsh-bridge-question-id
	  (or (get-text-property (car block) 'dsh-bridge-question-id) qid))
	 (put-text-property start (point) 'rear-nonsticky
			    '(dsh-bridge-question-skip)))))
     (bounds
      (dsh-bridge--question-edit
       (delete-region (car bounds) (cdr bounds)))))
    (dsh-bridge--question-goto-line-column line column)))

(defun dsh-bridge--question-patch-header ()
  "Replace the DSH-Question header line with the resolution banner.
The banner text comes from `dsh-bridge--question-resolution'; the key-help
paragraph below the header is left in place, and point's line and column
survive.  A full `dsh-bridge--question-render' is the fallback when the header
cannot be located."
  (let ((bounds (dsh-bridge--question-header-bounds))
	(line (line-number-at-pos))
	(column (current-column)))
    (if (null bounds)
	(progn
	  (dsh-bridge--question-render)
	  (dsh-bridge--question-goto-line-column line column))
      (dsh-bridge--question-edit
       (goto-char (car bounds))
       (delete-region (car bounds) (cdr bounds))
       (let ((start (point)))
	 (dsh-bridge--insert dsh-bridge--question-resolution
			     'dsh-bridge-question-banner-face t)
	 (put-text-property start (point) 'dsh-bridge-question-header t)
	 (put-text-property start (point) 'rear-nonsticky
			    '(dsh-bridge-question-header))))
      (dsh-bridge--question-goto-line-column line column))))

(defun dsh-bridge--question-at-point ()
  "The question id of the block at point, or nil."
  (or (get-text-property (point) 'dsh-bridge-question-id)
      (get-text-property (line-beginning-position) 'dsh-bridge-question-id)))

(defun dsh-bridge--question-multi-p (qid)
  "Whether question QID is a multi-select."
  (seq-some (lambda (q) (and (equal (alist-get 'id q) qid)
			     (eq (alist-get 'multiSelect q) t)))
	    dsh-bridge--question-questions))

(defun dsh-bridge--question-set-selection (qid labels)
  "Set question QID's marked option labels to LABELS."
  (setq dsh-bridge--question-selection
	(assoc-delete-all qid dsh-bridge--question-selection))
  (push (cons qid labels) dsh-bridge--question-selection))

(defun dsh-bridge--question-toggle-option (qid label)
  "Toggle LABEL for question QID (radio for single-select, checkbox for multi).
A single-select pick supersedes any typed custom answer, and any pick rescinds
a skip."
  (let* ((multi (dsh-bridge--question-multi-p qid))
	 (selected (cdr (assoc qid dsh-bridge--question-selection))))
    (if (member label selected)
	(setq selected (delete label selected))
      (setq selected (if multi (append selected (list label)) (list label)))
      (unless multi
	(setq dsh-bridge--question-custom
	      (assoc-delete-all qid dsh-bridge--question-custom))))
    (dsh-bridge--question-set-selection qid selected)
    (setq dsh-bridge--question-skipped (delete qid dsh-bridge--question-skipped))
    (dsh-bridge--question-patch-skip qid)
    (dsh-bridge--question-patch-controls qid)))

(defun dsh-bridge--question-custom-answer (qid)
  "Prompt for a custom (free-text) answer to question QID.
An empty response clears the custom answer.  For a single-select question the
custom text supersedes any marked option; for a multi-select it accompanies
the marks (the harness's `matchesQuestions' wire rules)."
  (interactive (list (or (dsh-bridge--question-at-point)
			 (user-error "dsh-bridge: no question at point"))))
  (let* ((question (dsh-bridge--find-by-id qid dsh-bridge--question-questions))
	 (current (cdr (assoc qid dsh-bridge--question-custom)))
	 (text (read-string (format "Custom answer for \"%s\" (empty clears): "
				    (or (and question (alist-get 'question question)) ""))
			    current)))
    (if (string-empty-p text)
	(setq dsh-bridge--question-custom
	      (assoc-delete-all qid dsh-bridge--question-custom))
      (setq dsh-bridge--question-custom
	    (assoc-delete-all qid dsh-bridge--question-custom))
      (push (cons qid text) dsh-bridge--question-custom)
      (unless (dsh-bridge--question-multi-p qid)
	(dsh-bridge--question-set-selection qid nil)))
    (setq dsh-bridge--question-skipped (delete qid dsh-bridge--question-skipped))
    (dsh-bridge--question-patch-skip qid)
    (dsh-bridge--question-patch-controls qid)))

(defun dsh-bridge--question-toggle-at-point ()
  "Toggle the option at point; on the custom row, prompt for custom text."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-question-mode)
    (user-error "Not in a DSH-Question buffer"))
  (let ((qid (dsh-bridge--question-at-point)))
    (cond
     ((null qid)
      (user-error "No question at point"))
     ((get-text-property (line-beginning-position) 'dsh-bridge-option-custom)
      (dsh-bridge--question-custom-answer qid))
     ((get-text-property (line-beginning-position) 'dsh-bridge-option)
      (dsh-bridge--question-toggle-option
       qid (get-text-property (line-beginning-position) 'dsh-bridge-option)))
     (t
      (user-error "No option at point")))))

(defun dsh-bridge--question-click (event)
  "Toggle the option row, or prompt on the custom row, clicked in EVENT."
  (interactive "e")
  (let* ((position (event-start event))
	 (window (posn-window position))
	 (point (posn-point position)))
    (when (and window (integer-or-marker-p point))
      (with-selected-window window
	(save-excursion
	  (goto-char point)
	  (dsh-bridge--question-toggle-at-point))))))

(defun dsh-bridge--question-toggle-number ()
  "Toggle the Nth option of the question at point, N from the digit pressed."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-question-mode)
    (user-error "Not in a DSH-Question buffer"))
  (let* ((qid (dsh-bridge--question-at-point))
	 (n (string-to-number (this-command-keys)))
	 (question (when qid
		     (dsh-bridge--find-by-id qid dsh-bridge--question-questions)))
	 (opts (and question (alist-get 'options question)))
	 (opt (and (>= n 1) (<= n (length opts)) (nth (1- n) opts))))
    (if opt
	(dsh-bridge--question-toggle-option qid (or (alist-get 'label opt) ""))
      (user-error "No option %d here" n))))

(defun dsh-bridge--question-next ()
  "Move point to the next question block, wrapping to the first."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-question-mode)
    (user-error "Not in a DSH-Question buffer"))
  (let ((here (dsh-bridge--question-at-point))
	(found nil))
    (save-excursion
      (while (and (not found) (eq 0 (forward-line 1)))
	(let ((qid (dsh-bridge--question-at-point)))
	  (when (and qid (not (equal qid here)))
	    (setq found (point))))))
    (goto-char (or found (point-min)))))

(defun dsh-bridge--question-skip ()
  "Toggle skipping the question at point.
A skipped question is answered with an empty selection — the web UI's skip
affordance, valid under the apiproxy's `matchesQuestions'.  Skipping clears
any marks and custom text for the question."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-question-mode)
    (user-error "Not in a DSH-Question buffer"))
  (let ((qid (dsh-bridge--question-at-point)))
    (when (null qid)
      (user-error "No question at point"))
    (if (member qid dsh-bridge--question-skipped)
	(setq dsh-bridge--question-skipped
	      (delete qid dsh-bridge--question-skipped))
      (push qid dsh-bridge--question-skipped)
      (dsh-bridge--question-set-selection qid nil)
      (setq dsh-bridge--question-custom
	    (assoc-delete-all qid dsh-bridge--question-custom)))
    (dsh-bridge--question-patch-skip qid)
    (dsh-bridge--question-patch-controls qid)))

(defun dsh-bridge--question-validate ()
  "Return this buffer's answers, or nil if a question is still unanswered.
Each element of the returned list describes one question's answer, as an
alist of `id', `selected' and (for a custom answer) `custom'.  The value
stored in `selected' is a vector of option labels; a skipped question
contributes an empty vector.

A question counts as answered when it was skipped, has a marked option,
or has a typed custom answer.  For a single-select question the custom
text supersedes the marked option and `selected' is empty; for a
multi-select question it may accompany the marked options.  See
`dsh-bridge--question-submit'."
  (let (answers failed)
    (dolist (question dsh-bridge--question-questions)
      (let* ((qid (alist-get 'id question))
	     (multi (eq (alist-get 'multiSelect question) t))
	     (skipped (member qid dsh-bridge--question-skipped))
	     (selected (cdr (assoc qid dsh-bridge--question-selection)))
	     (custom (cdr (assoc qid dsh-bridge--question-custom)))
	     (custom (and custom (not (string-empty-p custom)) custom)))
	(cond
	 (skipped
	  (push (list (cons 'id qid) (cons 'selected [])) answers))
	 ((or selected custom)
	  (push (append (list (cons 'id qid)
			      (cons 'selected
				    (vconcat (if (or multi (null custom)) selected '()))))
			(and custom (list (cons 'custom custom))))
		answers))
	 (t (setq failed t)))))
    (and (not failed) (nreverse answers))))

(defun dsh-bridge--view-note-record (session-id text)
  "Record TEXT as SESSION-ID's transient answered note.
The note carries the `(STEP . TIME)' baseline of the session's newest open
turn at record time, so `dsh-bridge--view-answer-note' shows it only while
that wait is still the current one (see `dsh-bridge--view-answer-notes')."
  (let* ((newest (car-safe (dsh-bridge--turns-cache-turns session-id)))
	 (last (and (dsh-bridge--view-turn-open-p newest)
		    (car (last (alist-get 'segments newest)))))
	 (baseline (if last (dsh-bridge--view-segment-key last) :unknown)))
    (setq dsh-bridge--view-answer-notes
	  (cons (cons session-id (list :baseline baseline :text text))
		(assoc-delete-all session-id dsh-bridge--view-answer-notes)))))

(defun dsh-bridge--view-answer-note-record (answers)
  "Record ANSWERS for the query in the current buffer.
ANSWERS is `none' when the user declined to answer at all, else the
answers list `dsh-bridge--question-validate' returned: a list of
alists, each with `id', `selected' and, for a custom answer, `custom'.
The answer's text is summarized for the session named by
`dsh-bridge--question-session', which must be set in this buffer."
  (let* ((session-id dsh-bridge--question-session)
	 parts text)
    (cond
     ((eq answers 'none)
      (setq text "You declined to answer"))
     (t
      ;; Take the custom answer and every label, dropping empties.	A
      ;; single-select custom answer has empty `selected'; a
      ;; multi-select one may supplement its labels.
      (dolist (answer answers)
	(let ((lst (cons (alist-get 'custom answer)
			 (append (alist-get 'selected answer) nil))))
	  (setq parts
		(append parts
			(seq-filter #'dsh-bridge--normalized-string lst)))))
      (setq text
	    (cond
	     ((null parts) "You answered")
	     ((null (cdr parts)) (format "You answered \u201c%s\u201d" (car parts)))
	     (t (format "You answered \u201c%s\u201d"
			(mapconcat #'identity parts ", ")))))))
    (dsh-bridge--view-note-record session-id text)))

(defun dsh-bridge--question-submit ()
  "Validate and POST the answers for this question buffer.
On acceptance, the session resumes; clean up the DSH-Question buffer,
and pop to the session's DSH-View in turn-following state."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-question-mode)
    (user-error "Not in a DSH-Question buffer"))
  (when dsh-bridge--question-resolution
    (user-error "Query already resolved"))
  (let ((answers (dsh-bridge--question-validate)))
    (if (null answers)
	(user-error "Not all questions answered")
      ;; Record what this buffer did before the request leaves: the
      ;; resolved frame can outrun the POST's response (see the variable).
      (setq dsh-bridge--question-sent 'sent)
      ;; The view explains why it continues once this answer lands;
      ;; recorded pre-POST for the same race, and dropped on every
      ;; branch that fails to settle the question.
      (dsh-bridge--view-answer-note-record answers)
      ;; Capture the window the answer was typed in, for the exit.
      (let ((window (selected-window))
	    (payload `((questionId . ,dsh-bridge--question-request-id)
		       (sessionId . ,dsh-bridge--question-session)
		       (answers . ,answers))))
	(pcase-let ((`(,status ,body ,http-status)
		     (dsh-bridge--http "POST" "/answer" payload)))
	  (let* ((alist (dsh-bridge--parse-json-body body))
		 (reason (and alist (alist-get 'reason alist)))
		 (accepted (and alist (alist-get 'accepted alist))))
	    (cond
	     ((and status (null accepted))
	      (dsh-bridge--view-answer-note-clear dsh-bridge--question-session)
	      (message "dsh-bridge: %s" (dsh-bridge--error-message status http-status alist)))
	     ((and reason (equal reason "not-pending"))
	      (dsh-bridge--view-answer-note-clear dsh-bridge--question-session)
	      (message "dsh-bridge: already answered or cancelled")
	      (dsh-bridge--question-mark-resolved
	       dsh-bridge--question-request-id 'not-pending))
	     (accepted
	      (message "dsh-bridge: answer sent to \"%s\""
		       (dsh-bridge--session-label dsh-bridge--question-session nil nil t))
	      (dsh-bridge--question-mark-resolved
	       dsh-bridge--question-request-id 'sent)
	      (dsh-bridge--exit-to-view
	       (dsh-bridge--view-for-session dsh-bridge--question-session)
	       window))
	     (t (dsh-bridge--view-answer-note-clear dsh-bridge--question-session)
		(message "dsh-bridge: answer not accepted%s"
			 (if reason (concat ": " reason) ""))))))))))

(defun dsh-bridge--question-decline ()
  "Tell the model we will not answer a query.
On acceptance the cancelled session resumes, so the session's DSH-View is
selected in turn-following state at its tail, exactly as for a submitted
answer; an already-resolved question is bannered in place."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-question-mode)
    (user-error "Not in a DSH-Question buffer"))
  (when dsh-bridge--question-resolution
    (user-error "Query already resolved"))
  (setq dsh-bridge--question-sent 'declined)
  ;; The view explains the continuation exactly as for a submitted answer.
  (dsh-bridge--view-answer-note-record 'none)
  (let ((window (selected-window))
	(payload `((questionId . ,dsh-bridge--question-request-id)
		   (sessionId . ,dsh-bridge--question-session)
		   (cancelled . t))))
    (pcase-let ((`(,_status ,body ,_http-status)
		 (dsh-bridge--http "POST" "/answer" payload)))
      ;; JSON false must decode to nil: the `accepted' branch below
      ;; keys on truthiness, which `dsh-bridge--parse-json-body'
      ;; guarantees.
      (let* ((alist (dsh-bridge--parse-json-body body))
	     (reason (and alist (alist-get 'reason alist)))
	     (accepted (and alist (alist-get 'accepted alist))))
	(cond
	 (accepted
	  (message "dsh-bridge: question cancelled")
	  (dsh-bridge--question-mark-resolved
	   dsh-bridge--question-request-id 'declined)
	  (dsh-bridge--exit-to-view
	   (dsh-bridge--view-for-session dsh-bridge--question-session)
	   window))
	 ((and reason (equal reason "not-pending"))
	  (dsh-bridge--view-answer-note-clear dsh-bridge--question-session)
	  (message "dsh-bridge: already answered or cancelled")
	  (dsh-bridge--question-mark-resolved
	   dsh-bridge--question-request-id 'not-pending))
	 (t (dsh-bridge--view-answer-note-clear dsh-bridge--question-session)
	    (message "dsh-bridge: decline not accepted%s"
		     (if reason (concat ": " reason) ""))))))))

;; The `a' (answer) key: one DWIM command for query and approval

(defun dsh-bridge--answer-session (session)
  "Handle any pending query or approval for SESSION."
  (let (query approval)
    (cond
     ((setq query (cdr (assoc session dsh-bridge--pending-questions)))
      (pop-to-buffer
       (dsh-bridge--question-buffer session (car query) (cdr query))))
     ((setq approval (cadr (assoc session dsh-bridge--pending-approvals)))
      (if (eq dsh-bridge-approval-answer 'notify-only)
	  (progn
	    (dsh-bridge--approval-show session (cdr approval))
	    (message "Approval answering is disabled; use the web UI."))
	(dsh-bridge--approval-prompt session (car approval) (cdr approval))))
     (t
      (message "No pending query or approval.")))))

(defun dsh-bridge-answer ()
  "Handle any pending query or approval for the DSH session at hand.
In a DSH-View, DSH-Prompt, or DSH-Describe buffer, act on the buffer's
session; in a DSH-Sessions buffer, act on the session at point.  Do not
use `dsh-bridge-pinned-target' as a fallback default.

Handling a query opens a DSH-Question buffer; handling an approval reads
the answer with the minibuffer or merely shows the approval request,
depending on `dsh-bridge-approval-answer'.  If SESSION is parked on
neither, report that nothing is pending."
  (interactive)
  (dsh-bridge--answer-session (dsh-bridge--effective-session nil t t)))

(defvar-keymap dsh-bridge-question-mode-map
  :parent special-mode-map
  :doc "Keymap for `dsh-bridge-question-mode'."
  "RET" #'dsh-bridge--question-toggle-at-point
  "c" #'dsh-bridge--question-custom-answer
  "TAB" #'dsh-bridge--question-next
  "C-c C-s" #'dsh-bridge--question-skip
  "C-c C-c" #'dsh-bridge--question-submit
  "C-c C-k" #'dsh-bridge--question-decline
  "q" #'quit-window
  "n" #'forward-line
  "p" #'previous-line)

;; The numbered option keys (1-9) mark the option at that position.
(dotimes (i 9)
  (keymap-set dsh-bridge-question-mode-map (number-to-string (1+ i))
	      #'dsh-bridge--question-toggle-number))

(define-derived-mode dsh-bridge-question-mode special-mode "DSH-Question"
  "Major mode for answering model queries from the DeepSeek Harness (DSH).
This buffer is launched when the user calls `dsh-bridge-answer' to
answer a query emitted by DSH's \"ask-user\" tool.

The buffer is read-only; the user marks options mark options with RET or
an option's number key.	 These commands are also available:
\\{dsh-bridge-question-mode-map}")

;;; Approval requests (the DSH `approval/request` waterfall)

;; The approval path registers an in-process answerer on the host's
;; `approval/request` waterfall (ahead of the browser forwarder).  While an
;; Emacs SSE client that will answer is connected the bridge registers the
;; request for Emacs and, when the web UI is also open, still lets its own
;; approval panel appear: the two presentations race, and whichever answers
;; first settles the request.  A resolution frame lets the web panel dismiss
;; itself after an Emacs answer, and retires Emacs's pending record when the
;; web UI won.	A decision travels over the bearer-authed
;; `POST /dsh-bridge/approval' route; a late or duplicate decision reads 404
;; `not-pending'.  With `dsh-bridge-approval-answer' set to `notify-only' the
;; notification stream declares `answer=0', so the host does not offer the
;; request for Emacs to decide: Emacs displays it, but the web UI remains the
;; answerer.
;;
;; An approval is a decision, not a document: `dsh-bridge-answer' renders the
;; request's details and prompts for the three-way choice in the minibuffer
;; (`dsh-bridge--approval-prompt'), re-fetching the details on every
;; invocation instead of keeping a buffer to revisit.  The read-only buffer
;; named by `dsh-bridge-approval-buffer-name' serves only the `notify-only'
;; display path, where the decision belongs to the web UI.

;; Registry maintenance ------------------------------------------------------

(defun dsh-bridge--approval-retire (session-id approval-id)
  "Drop APPROVAL-ID from SESSION-ID's pending approvals and refresh displays.
Idempotent: a decision POST and the host's `approval-resolved' frame for the
same approval both call this, in either order."
  (when-let* ((entry (assoc session-id dsh-bridge--pending-approvals)))
    ;; Remove all approval entries with id `equal' to APPROVAL-ID
    (let ((remaining nil))
      (dolist (pair (cdr entry))
	(unless (equal (car pair) approval-id)
	  (push pair remaining)))
      (if remaining
	  (setcdr entry (nreverse remaining))
	(setq dsh-bridge--pending-approvals
	      (delq entry dsh-bridge--pending-approvals)))))
  (dsh-bridge--status-event-render session-id)
  (dsh-bridge--view-await-refresh session-id))

(defun dsh-bridge--approval-arrive (session-id approval-id plist)
  "Record a newly arrived approval and announce it.
An approval-id already in the registry is a replay — the host re-announces
pending approvals to every reconnecting SSE client — so it just refreshes
the stored copy, silently, without re-messaging."
  (let* ((entry (assoc session-id dsh-bridge--pending-approvals))
	 (slot (and entry (assoc approval-id (cdr entry)))))
    (if slot
	(setcdr slot plist)
      (if entry
	  (setcdr entry (cons (cons approval-id plist) (cdr entry)))
	(push (cons session-id (list (cons approval-id plist)))
	      dsh-bridge--pending-approvals))
      (message "dsh-bridge: session \"%s\" requests approval for %s (press %s to review)"
	       (dsh-bridge--session-label session-id nil nil t)
	       (or (plist-get plist :tool-name) "a tool")
	       (substitute-command-keys "\\[dsh-bridge-answer]"))
      (dsh-bridge--status-event-render session-id)
      ;; The DSH-View body must say the session is parked, not "(continuing...)".
      (dsh-bridge--view-await-refresh session-id))))

(defun dsh-bridge--approval-resolved (session-id approval-id outcome)
  "Retire a pending approval for SESSION-ID when the host resolved it.
OUTCOME is accepted but not acted on: when this Emacs was the decider the
decision POST already told the user what happened, and a request deferred by
`notify-only' is the web UI's to settle."
  (ignore outcome)
  (dsh-bridge--approval-retire session-id approval-id))

;; The approval body ---------------------------------------------------------

(defun dsh-bridge--approval-format-arguments (text)
  "Pretty-print TEXT as JSON when it parses whole, else return TEXT verbatim.
A truncated arguments string is not parseable, so it is shown as received."
  (if (not (stringp text))
      ""
    (condition-case nil
	(with-temp-buffer
	  (insert text)
	  (json-pretty-print-buffer)
	  (string-trim-right (buffer-string)))
      (error text))))

(defun dsh-bridge--approval-body (session-id plist)
  "Return the rendered details of PLIST's approval request.
SESSION-ID names the asking session.  The string carries faces and ends
with the `notify-only' explanation when answering is disabled; it is the
text shown by `dsh-bridge--approval-show' and used as the help text of the
decision prompt."
  (with-temp-buffer
    (dsh-bridge--insert (format "Session \"%s\" requests approval\n"
				(dsh-bridge--session-label session-id))
			'dsh-bridge-question-heading-face)
    (let ((tool (or (plist-get plist :tool-name) "a tool"))
	  (reason (plist-get plist :reason))
	  (detail (plist-get plist :detail)))
      (insert "\n")
      (dsh-bridge--insert "Tool: " 'dsh-bridge-question-furniture-face)
      (dsh-bridge--insert tool 'dsh-bridge-question-text-face t)
      (when (and (stringp reason) (not (string-empty-p reason)))
	(dsh-bridge--insert "Reason: " 'dsh-bridge-question-furniture-face)
	(dsh-bridge--insert reason 'dsh-bridge-question-text-face t))
      (let ((arguments (and (listp detail) (alist-get 'arguments detail))))
	(when (and (stringp arguments) (not (string-empty-p arguments)))
	  (insert "\n")
	  (dsh-bridge--insert "Tool call arguments"
			      'dsh-bridge-question-heading-face t)
	  (dsh-bridge--insert (dsh-bridge--approval-format-arguments arguments)
			      'dsh-bridge-question-detail-face t))))
    (when (eq dsh-bridge-approval-answer 'notify-only)
      (insert "\n")
      (dsh-bridge--insert "Approval answering is disabled \
(dsh-bridge-approval-answer is notify-only); \
resolve this request in the web UI."
			  'dsh-bridge-question-furniture-face t))
    (buffer-string)))

;; Showing and deciding ------------------------------------------------------

(defun dsh-bridge--approval-show (session-id plist)
  "Show PLIST's approval details read-only, without offering a decision.
SESSION-ID names the asking session.  This is the `notify-only' display path;
`dsh-bridge-answer' prompts for a decision with `dsh-bridge--approval-prompt'
instead."
  (let ((buffer (get-buffer-create dsh-bridge-approval-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'special-mode)
	(special-mode))
      (let ((inhibit-read-only t))
	(erase-buffer)
	(insert (dsh-bridge--approval-body session-id plist)))
      ;; A long details body must display from its heading, not its tail.
      (goto-char (point-min)))
    (pop-to-buffer buffer)))

(defun dsh-bridge--approval-prompt (session-id approval-id plist)
  "Prompt in the minibuffer to decide PLIST's approval, then POST the choice.
SESSION-ID and APPROVAL-ID name the request.  The details are shown
alongside the prompt, and quitting without a choice (\\[keyboard-quit])
leaves the approval pending for a later `dsh-bridge-answer'."
  (let* ((tool (or (plist-get plist :tool-name) "this operation"))
	 (answer (read-multiple-choice
		  (format "Approve %s? " tool)
		  '((?y "allow once" "Allow this operation once (a one-shot grant).")
		    (?n "reject" "Reject this operation.")
		    (?c "cancel" "Cancel the request (the asking tool call fails)."))
		  (dsh-bridge--approval-body session-id plist)
		  t)))
    (pcase (car-safe answer)
      (?y (dsh-bridge--approval-decide
	   session-id approval-id "allowed-once" "You allowed this operation once."))
      (?n (dsh-bridge--approval-decide
	   session-id approval-id "rejected" "You rejected this operation."))
      (?c (dsh-bridge--approval-decide
	   session-id approval-id "cancelled" "You cancelled this request.")))))

(defun dsh-bridge--approval-decide (session-id approval-id decision message)
  "Post DECISION for APPROVAL-ID of SESSION-ID, reporting MESSAGE on acceptance.
DECISION is \"allowed-once\", \"rejected\", or \"cancelled\"."
  ;; This mirrors the ask-user submit path: the view note is recorded
  ;; before the POST leaves (the host's resolved frame races the
  ;; response), and the DSH-View is selected afterwards.
  (unless (eq dsh-bridge-approval-answer 'all)
    (user-error "dsh-bridge: approval answering is disabled (dsh-bridge-approval-answer is notify-only)"))
  (dsh-bridge--view-note-record session-id message)
  (let ((window (selected-window)))
    (pcase-let ((`(,status ,body ,http-status)
		 (dsh-bridge--http "POST" "/approval"
				   (list (cons 'approvalId approval-id)
					 (cons 'sessionId session-id)
					 (cons 'decision decision)))))
      (let* ((alist (dsh-bridge--parse-json-body body))
	     (reason (and alist (alist-get 'reason alist)))
	     (accepted (and alist (alist-get 'accepted alist))))
	(cond
	 ((and status (null accepted))
	  (dsh-bridge--view-answer-note-clear session-id)
	  (message "dsh-bridge: %s" (dsh-bridge--error-message status http-status alist)))
	 ((and reason (equal reason "not-pending"))
	  (dsh-bridge--view-answer-note-clear session-id)
	  (message "dsh-bridge: already resolved")
	  (dsh-bridge--approval-retire session-id approval-id))
	 (accepted
	  (message "dsh-bridge: %s" message)
	  (dsh-bridge--approval-retire session-id approval-id)
	  (dsh-bridge--exit-to-view
	   (dsh-bridge--view-for-session session-id)
	   window))
	 (t (dsh-bridge--view-answer-note-clear session-id)
	    (message "dsh-bridge: decision not accepted%s"
		     (if reason (concat ": " reason) ""))))))))

;;; Prompt-buffer model selection and context occupancy

(defun dsh-bridge--fetch-models (session-id &optional force)
  "Fetch and cache the model catalog for SESSION-ID, returning its value.
When FORCE is nil and SESSION-ID has a cached entry, return it without a
request (the read-through display cache).  Return nil on failure."
  (when session-id
    (when (or force (null (assoc session-id dsh-bridge--session-models)))
      (let* ((result (dsh-bridge--request "GET" (dsh-bridge--path "/models" session-id) nil))
	     (status (car result))
	     (alist (cdr result)))
	(when (and (eq status 200) alist)
	  (setq dsh-bridge--session-models
		(assoc-delete-all session-id dsh-bridge--session-models))
	  (push (cons session-id alist) dsh-bridge--session-models))))
    (cdr (assoc session-id dsh-bridge--session-models))))

(defun dsh-bridge--models-event-refresh (session-id)
  "Force-refresh SESSION-ID's model cache after a turn SSE frame, when cached.
A web-UI model change takes effect at the session's next turn, so the turn
frames are the refresh trigger that keeps the header from going stale.
Sessions with no cache entry (nothing is displaying them) are left alone.
Deferred with `run-at-time' to keep the SSE process filter non-blocking."
  (when (assoc session-id dsh-bridge--session-models)
    (run-at-time 0 nil #'dsh-bridge--fetch-models session-id t)))

(defun dsh-bridge--fetch-context (session-id &optional force)
  "Seed the context cache for SESSION-ID from GET /context, when uncached.
With FORCE non-nil, discard any cached entry and refetch (used after a
compaction, whose reclaimed tokens change the occupancy without a `context'
frame on every host).  Returns the (USED-TOKENS . CONTEXT-WINDOW) entry, or
nil when unknown."
  (when (and session-id (or force (null (assoc session-id dsh-bridge--session-context))))
    (let* ((result (dsh-bridge--request "GET" (dsh-bridge--path "/context" session-id) nil))
	   (status (car result))
	   (alist (cdr result)))
      (when (and (eq status 200) alist)
	(dsh-bridge--session-context-store
	 session-id
	 (alist-get 'usedTokens alist)
	 (alist-get 'contextWindow alist)))))
  (cdr (assoc session-id dsh-bridge--session-context)))

(defun dsh-bridge--model-display-name (data provider model)
  "The catalog display name of PROVIDER/MODEL in DATA, or nil.
Searches the `groups' list for the provider, then its models for the id."
  (when-let* ((groups (alist-get 'groups data))
	      (group (dsh-bridge--find-by-id provider groups))
	      (models (alist-get 'models group))
	      (entry (dsh-bridge--find-by-id model models)))
    (alist-get 'name entry)))

(defun dsh-bridge--prompt-model-label (session-id)
  "The prompt header's model segment for SESSION-ID, or nil when unknown.
The catalog's display name, falling back to the raw model id; nil until the
first GET /models succeeds for the session."
  (when-let* ((data (and session-id
			 (cdr (assoc session-id
				     dsh-bridge--session-models)))))
    (let* ((current (alist-get 'current data))
	   (provider (alist-get 'provider current))
	   (model (alist-get 'model current)))
      (when model
	(or (dsh-bridge--model-display-name data provider model) model)))))

(defun dsh-bridge--refresh-prompt-metadata ()
  "Fetch model/context metadata for the prompt buffer's effective session.
One request each, only when the session's entry is not already cached.	The
requests are synchronous loopback (like the other prompt-open requests); a
failure leaves the header segment empty until the next trigger."
  (when-let* ((session (car-safe (dsh-bridge--prompt-display-target))))
    (dsh-bridge--fetch-models session)
    (dsh-bridge--fetch-context session)
    (dsh-bridge--plan-goal-refresh session t)
    (when-let* ((counts (dsh-bridge--pending-prompt-counts session)))
      (dsh-bridge--queue-counts-store session counts))))

(defun dsh-bridge--select-model-apply (session-id provider model effort)
  "POST /model for SESSION-ID and refresh the model cache on success."
  (let* ((payload (append (list (cons 'sessionId session-id)
				(cons 'provider provider)
				(cons 'model model))
			  (and effort (list (cons 'reasoningEffort effort)))))
	 (result (dsh-bridge--request "POST" "/model" payload))
	 (status (car result))
	 (alist (cdr result)))
    (if (and (eq status 200) alist)
	(progn
	  (setq dsh-bridge--session-models
		(assoc-delete-all session-id dsh-bridge--session-models))
	  (dsh-bridge--fetch-models session-id t)
	  (message "dsh-bridge: model %s/%s%s"
		   provider model (if effort (format " (%s)" effort) "")))
      (message "dsh-bridge: %s" (or (alist-get 'error alist) (format "HTTP %s" status))))))

(defun dsh-bridge--complete-model (catalog)
  "Return a completion function for reading a model from CATALOG.
This is a helper function for `dsh-bridge-select-model'."
  (let ((annotation
	 (lambda (model)
	   (let* ((cell (assoc model catalog))
		  (name (alist-get 'name (nth 2 cell))))
	     (and (stringp name) (not (string-empty-p name))
		  (concat " " name)))))
	(names (mapcar #'car catalog)))
    (lambda (string pred action)
      (if (eq action 'metadata)
	  `(metadata (annotation-function . ,annotation))
	(complete-with-action action names string pred)))))

(defun dsh-bridge-select-model ()
  "Set the model and reasoning effort for the current DSH session.
The buffer must be bound to a session, or `dsh-bridge-pinned-target' set.
Models are picked from the host's live catalog via `completing-read'."
  (interactive)
  (let* ((session-id (dsh-bridge--effective-session nil nil t))
	 (models-data (dsh-bridge--fetch-models session-id t))
	 (current (alist-get 'current models-data))
	 catalog chosen)
    ;; Flatten model data into (PROVIDER/MODEL PROVIDER ENTRY).
    ;; ENTRY is the catalog model alist (id, name, reasoning).
    (dolist (group (alist-get 'groups models-data))
      (let ((provider (alist-get 'id group)))
	(when (and provider (not (string-empty-p provider)))
	  (dolist (model (alist-get 'models group))
	    (let ((name (alist-get 'id model)))
	      (when (and name (not (string-empty-p name)))
		(push (list (format "%s/%s" provider name)
			    provider model)
		      catalog)))))))
    (if (null catalog)
	(message "dsh-bridge: no models available")
      (setq catalog (nreverse catalog))
      ;; Choose a model via `completing-read', requiring a match.
      (let* ((current-provider (alist-get 'provider current))
	     (current-model (alist-get 'model current))
	     (current-key (and current-provider
			       current-model
			       (format "%s/%s" current-provider
				       current-model))))
	(setq chosen
	      (completing-read (format-prompt "Model" current-key)
			       (dsh-bridge--complete-model catalog)
			       nil t nil nil current-key)))
      (when (and chosen (not (string-empty-p chosen)))
	(let* ((model (assoc chosen catalog))
	       (provider (nth 1 model))
	       (entry (nth 2 model))
	       (reasoning (alist-get 'reasoning entry))
	       (efforts (mapcar (lambda (level)
				  (cons (alist-get 'id level)
					(alist-get 'name level)))
				(alist-get 'efforts reasoning)))
	       effort)
	  (unless model
	    (user-error "dsh-bridge: %s not in model catalog" chosen))
	  (when efforts
	    ;; Read the desired reasoning effort level.
	    (let* ((default-id (alist-get 'defaultEffort reasoning))
		   (default (cdr-safe (assoc default-id efforts))))
	      (setq effort
		    (completing-read (format-prompt "Reasoning effort" default)
				     (mapcar #'cdr efforts)
				     nil t nil nil default))
	      (setq effort (car-safe (rassoc effort efforts)))))
	  ;; Post the model through the `session.selectModel' handler.
	  (dsh-bridge--select-model-apply session-id provider
					  (alist-get 'id entry) effort))))))

(defun dsh-bridge--prompt-buffer (session-id)
  "Prepare and return a DSH-Prompt buffer for SESSION-ID.
SESSION-ID is a session id string, or nil for an unbound prompt buffer.
An unbound buffer resolves the pinned target only when a command runs.

If there exists a live DSH-Prompt buffer bound to SESSION-ID, use that,
preserving any unsent draft (a stashed draft behind a history walk is
restored before the walk is reset).  Otherwise, try reusing an existing
DSH-Prompt buffer without a draft.  If none exists, make a new buffer.

The selected buffer is bound through `dsh-bridge--prompt-bind-session'.
The buffer is returned but not displayed."
  ;; Try to get an existing DSH-Prompt buffer.  Prefer one already
  ;; bound to this session, otherwise any that's reusable.
  (if-let* ((buffer (dsh-bridge--get-prompt-buffer session-id)))
      (with-current-buffer buffer
	(unless (derived-mode-p 'dsh-bridge-prompt-mode)
	  (dsh-bridge-prompt-mode))
	(dsh-bridge--prompt-restore-draft)
	(unless (dsh-bridge--prompt-draft-p)
	  ;; Erase the buffer and reset its unsent-draft state.
	  (let ((inhibit-read-only t))
	    (erase-buffer))
	  (setq-local dsh-bridge--prompt-walk nil)
	  (set-buffer-modified-p nil))
	(dsh-bridge--prompt-bind-session session-id)
	buffer)
    ;; Otherwise, prepare a new prompt buffer.  Use a default name
    ;; first; `dsh-bridge--prompt-bind-session' may rename it.
    (let ((buffer (get-buffer-create
		   (generate-new-buffer-name dsh-bridge-prompt-buffer-name))))
      (with-current-buffer buffer
	(unless (derived-mode-p 'dsh-bridge-prompt-mode)
	  (dsh-bridge-prompt-mode))
	;; An explicit-session buffer is automatically named; give the
	;; placeholder its automatic status so the bind can rename it.
	(when session-id
	  (setq-local dsh-bridge--auto-name (buffer-name)))
	(dsh-bridge--prompt-bind-session session-id))
      buffer)))

(defun dsh-bridge-prompt (&optional session-id)
  "Pop to a DSH-Prompt buffer to compose a prompt.
The DSH session for the prompt is determined by how this command is
invoked; for instance, typing r from a DSH-View buffer opens a prompt
for that buffer's session, to continue the conversation.

With a prefix argument, read a session ID for this call only, defaulting
to the current session's title.

If a DSH-Prompt buffer for the intended session exists, reuse it and
keep its unsent prompt.  If the current prompt buffer holds an unsent
prompt for another session, leave that draft in place and open another
prompt buffer; no confirmation is asked.

\\<dsh-bridge-prompt-mode-map>\
\\[dsh-bridge-send-and-exit] sends and buries the buffer;
\\[dsh-bridge-send] sends and stays;
\\[dsh-bridge-fetch] fetches the session's latest turn.

See `dsh-bridge-prompt-mode' for more information."
  (interactive
   (list (when current-prefix-arg
	   (dsh-bridge--read-session-id
	    "Open prompt for session" (dsh-bridge--focus-session)))))
  (pop-to-buffer (dsh-bridge--prompt-buffer
		  (or session-id (dsh-bridge--focus-session)))))

(defun dsh-bridge-reply ()
  "Reply to the session whose reply is shown in the current DSH-View buffer.
The prompt buffer is bound to that session (no pinned-target change) and
shown in another window so the output stays visible."
  (interactive)
  (let ((id dsh-bridge--view-content-session))
    (if (null id)
	(user-error "dsh-bridge: no session to reply to")
      (let ((session (dsh-bridge--session-for-id id)))
	(dsh-bridge--ensure-session-live session)
	(pop-to-buffer (dsh-bridge--prompt-buffer id)
		       dsh-bridge-prompt-display-action)))))

(defun dsh-bridge--shown-turn-record ()
  "The turn record the current DSH-View buffer shows, or nil.
Force-refreshes the session's turn cache when the view is at rest, so the
record's `endSeq' is current, then finds the record by turn number."
  (let* ((turns (dsh-bridge--view-turns-refresh
		 (not dsh-bridge--view-browsing)))
	 (turn dsh-bridge--view-turn))
    (and turn turns
	 (seq-find (lambda (record)
		     (equal (alist-get 'turn record) turn))
		   turns))))

(defun dsh-bridge--fork-turn (session-id at-seq)
  "Fork SESSION-ID at AT-SEQ via POST /fork; return the child id, or nil.
AT-SEQ is the shown turn's `endSeq', the fork anchor the host cuts after.
On failure the host's error is echoed and nil is returned."
  (message "Branching session...")
  (redisplay t)
  (let* ((result (dsh-bridge--request
		  "POST" "/fork"
		  (list (cons 'sessionId session-id) (cons 'atSeq at-seq))))
	 (status (car result))
	 (alist (cdr result)))
    (if (and (memq status '(200 201)) (alist-get 'sessionId alist))
	(alist-get 'sessionId alist)
      (message "dsh-bridge: %s"
	       (or (dsh-bridge--error-message nil status alist)
		   "failed to branch the turn"))
      nil)))

(defun dsh-bridge-fork-turn ()
  "Branch the shown turn into a new session, then open the child.
The child inherits the conversation through the shown turn and the agent
preset, but starts on the default model and is not auto-titled.	 A turn
that has not completed cannot be a fork anchor, so an open turn is
refused.  Only meaningful in a DSH-View buffer."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (user-error "Not in a DSH-View buffer"))
  (let ((id dsh-bridge--view-content-session))
    (unless id
      (user-error "dsh-bridge: this view has no session"))
    (let* ((record (dsh-bridge--shown-turn-record))
	   (end-seq (and record (alist-get 'endSeq record))))
      (unless end-seq
	(user-error "dsh-bridge: the shown turn is not completed; branch a completed turn"))
      (when-let* ((child (dsh-bridge--fork-turn id end-seq)))
	;; Open the child's conversation: its view in this window, then its
	;; prompt below (the `dsh-bridge-reply' window shape).  The child's
	;; newest inherited turn is complete, so `dsh-bridge-fetch' fills the
	;; view with it rather than the waiting placeholder.
	(dsh-bridge-fetch child t)
	(pop-to-buffer (dsh-bridge--prompt-buffer child)
		       dsh-bridge-prompt-display-action)
	(message "dsh-bridge: branched into %s (preset inherited; default model; untitled)"
		 (dsh-bridge--id-tail child))))))

;;; Plan mode and goals

(defun dsh-bridge--goal-replace (session-id new)
  "Replace SESSION-ID's cached goal data with NEW.
NEW should be an alist of the type stored in a session report's `goal'
entry.  If the existing cache entry records the same goal as NEW and has
an `activation' entry, and NEW does not, copy the `activation' over."
  ;; SSE decoder's `:null' (a cleared goal) normalizes to nil
  (when (eq new :null) (setq new nil))
  (let ((entry (assoc session-id dsh-bridge--session-goal)))
    (if (null entry)
	(push (cons session-id new) dsh-bridge--session-goal)
      ;; Update an existing entry, possibly retaining `activation' if
      ;; it's absent from NEW.
      (let ((old (cdr entry))
	    activation)
	(when (and (consp new) (consp old)
		   (null (assq 'activation new))
		   (equal (alist-get 'id (alist-get 'goal old))
			  (alist-get 'id (alist-get 'goal new)))
		   (setq activation (assq 'activation old)))
	  (push activation new)))
      (setcdr entry new))))

(defun dsh-bridge--goal-activation-update (session-id activation goal-id revision)
  "Set SESSION-ID's cached goal ACTIVATION, when GOAL-ID/REVISION match.
A frame whose GOAL-ID/REVISION do not name the cached goal is stale and
ignored; a session with no cached goal is left alone."
  (let ((entry (assoc session-id dsh-bridge--session-goal)))
    (when (and entry (consp (cdr entry)))
      (let* ((section (cdr entry))
	     (snapshot (alist-get 'goal section))
	     (cached-id (alist-get 'id snapshot))
	     (cached-rev (alist-get 'revision snapshot)))
	(when (and (or (null goal-id) (equal goal-id cached-id))
		   (or (null revision) (equal revision cached-rev)))
	  (setcdr entry
		  (cons (cons 'activation activation)
			(assq-delete-all 'activation section))))))))

(defun dsh-bridge--plan-goal-store (session-id report)
  "Seed the plan/goal and context caches for SESSION-ID from REPORT.
REPORT is the alist body of a successful \"/session\" response.  This is
the write half of `dsh-bridge--plan-goal-refresh', shared with
`dsh-bridge-describe-session', whose fetch returns the same report.  The
report's context section seeds `dsh-bridge--session-context' only when
that cache has no entry, so a `context' frame handled while the request
was in flight is never overwritten by an older report."
  (setq dsh-bridge--session-plan
	(cons (cons session-id (alist-get 'plan report))
	      (assoc-delete-all session-id dsh-bridge--session-plan)))
  (dsh-bridge--goal-replace session-id (alist-get 'goal report))
  (when (null (assoc session-id dsh-bridge--session-context))
    (let ((context (alist-get 'context report)))
      (dsh-bridge--session-context-store
       session-id
       (or (alist-get 'projectedTokens context)
	   (alist-get 'pressureTokens context))
       (alist-get 'contextWindow context)))))

(defun dsh-bridge--plan-goal-refresh (session-id &optional keep-cache signal-error)
  "Refresh the plan/goal cache entries for SESSION-ID.
If KEEP-CACHE is non-nil, do nothing if both caches have entries for
SESSION-ID, rather than fetching a fresh report from the bridge.  If
SIGNAL-ERROR is non-nil, a report that cannot be read signals a
`user-error' instead of silently leaving the caches, and any stale
entries in them, in place."
  (let ((plan-entry (assoc session-id dsh-bridge--session-plan))
	(goal-entry (assoc session-id dsh-bridge--session-goal)))
    (unless (and keep-cache plan-entry goal-entry)
      ;; Bind `dsh-bridge-timeout' because a cold target folds its
      ;; whole persisted log.
      (let* ((dsh-bridge-timeout dsh-bridge-describe-timeout)
	     (path (dsh-bridge--path "/session" session-id))
	     (result (dsh-bridge--request "GET" path nil)))
	(cond
	 ((eq (car-safe result) 200)
	  (dsh-bridge--plan-goal-store session-id (cdr result)))
	 (signal-error
	  (user-error "dsh-bridge: could not read session \"%s\""
		      (dsh-bridge--session-label session-id nil nil t))))))))

(defun dsh-bridge--plan-effective (plan)
  "The wanted plan-mode state in PLAN: its pending direction, else active."
  (let ((pending (assq 'pending plan)))
    (if pending
	(not (dsh-bridge--json-false-p (cdr pending)))
      (eq (alist-get 'active plan) t))))

(defun dsh-bridge--goal-error-message (status alist)
  "Report a failed goal POST with STATUS and ALIST, adding a CAS hint."
  (let ((code (alist-get 'code alist))
	(text (or (alist-get 'error alist) (format "HTTP %s" status))))
    (if (equal code "GOAL_STALE_REVISION")
	(format "%s (the goal changed elsewhere; re-check with M-x dsh-bridge-describe-session)"
		text)
      text)))

(defun dsh-bridge--session-goal (session-id)
  "Return SESSION-ID's current goal section, or nil when it has no goal.
This function reads a fresh copy from the DSH bridge, and signals a
`user-error' if no report is available."
  (dsh-bridge--plan-goal-refresh session-id nil t)
  (cdr-safe (assoc session-id dsh-bridge--session-goal)))

(defun dsh-bridge--goal-command (operation &optional session extra-args)
  "Post a goal OPERATION to the DSH bridge for SESSION.
OPERATION is one of `set', `pause', `resume', or `clear'.  When SESSION
is nil, act on the session at hand (the REQUIRE form of
`dsh-bridge--effective-session').  EXTRA-ARGS, when non-nil, is an alist
appended to the request payload.  `set' creates or replaces a goal."
  (unless session
    (setq session (dsh-bridge--effective-session nil nil t)))
  (let* ((op (concat "/goal/" (symbol-name operation)))
	 (payload (append `((sessionId . ,session)) extra-args))
	 (result (dsh-bridge--request "POST" op payload))
	 (status (car result))
	 (alist (cdr result)))
    (cond
     ((eq status 200)
      (dsh-bridge--plan-goal-refresh session)
      (message "dsh-bridge: %s"
	       (pcase operation
		 ('set (format "goal %s: %s"
			       (if (equal (alist-get 'operation alist)
					  "created")
				   "set" "updated")
			       (or (alist-get 'objective alist)
				   (alist-get 'objective extra-args))))
		 ('pause "goal paused")
		 ('resume "goal resumed")
		 ('clear "goal cleared"))))
     ((and (eq status 404)
	   (equal (alist-get 'code alist) "GOAL_NOT_FOUND"))
      (user-error "dsh-bridge: this session has no goal"))
     ((eq status 501)
      (message "dsh-bridge: %s"
	       (or (alist-get 'error alist) "this profile has no goal service")))
     (t
      (message "dsh-bridge: %s" (dsh-bridge--goal-error-message status alist))))))

;;;###autoload
(defun dsh-bridge-toggle-plan-mode (&optional arg session)
  "Toggle plan mode for the session at hand.
Without a prefix argument, toggle the effective wanted state, so a second
press cancels an already-queued change instead of re-queueing it.  A
numeric prefix argument sets explicitly: positive enables, otherwise
disables.  The direction is read fresh from `/session', never from the
advisory cache.	 A session whose preset mounts no plan mode is reported
and nothing is sent."
  (interactive "P")
  (let* ((session (or session (dsh-bridge--confirmed-session)))
	 (plan (progn (dsh-bridge--plan-goal-refresh session nil t)
		      (cdr-safe (assoc session dsh-bridge--session-plan)))))
    (when (null plan)
      (user-error "dsh-bridge: session \"%s\" has no plan mode"
		  (dsh-bridge--session-label session nil nil t)))
    (let* ((active (if arg
		       (> (prefix-numeric-value arg) 0)
		     (not (dsh-bridge--plan-effective plan))))
	   (payload `((sessionId . ,session)
		      (active . ,(if active t json-false))))
	   ;; json.el encodes nil as null, which the host rejects; the
	   ;; `json-false' marker encodes as a real JSON boolean.
	   (result (dsh-bridge--request "POST" "/plan-mode" payload))
	   (status (car result))
	   (alist (cdr result)))
      (cond
       ((and (eq status 200) (alist-get 'outcome alist))
	(dsh-bridge--plan-goal-refresh session)
	(pcase (alist-get 'outcome alist)
	  ("committed"
	   (message "dsh-bridge: plan mode %s" (if active "on" "off")))
	  ("queued"
	   (message "dsh-bridge: plan mode %s from next step"
		    (if active "on" "off")))
	  ("cancelled"
	   (message "dsh-bridge: plan mode change cancelled"))
	  ("noop"
	   (message "dsh-bridge: plan mode already %s" (if active "on" "off")))
	  (_ (message "dsh-bridge: %s" (alist-get 'outcome alist)))))
       ((eq status 501)
	(message "dsh-bridge: %s"
		 (or (alist-get 'error alist) "no plan mode controller")))
       (t
	(message "dsh-bridge: %s"
		 (dsh-bridge--error-message nil status alist)))))))

;;;###autoload
(defun dsh-bridge-set-goal (&optional arg session)
  "Create or edit the goal for the session at hand.
Reads the objective, defaulting to the current one; RET on an unchanged
objective sends nothing.  With a prefix argument, also read the goal
round cap, defaulting to the current cap.  A complete goal is replaced
rather than edited; the host reports which happened."
  (interactive "P")
  (let* ((session (or session (dsh-bridge--confirmed-session)))
	 (snapshot (alist-get 'goal (dsh-bridge--session-goal session)))
	 (current (dsh-bridge--normalized-string
		   (alist-get 'objective snapshot)))
	 (objective (dsh-bridge--read-nonempty "Goal objective" current))
	 (cap (and arg (read-number "Max goal rounds: "
				    (alist-get 'maxGoalRounds snapshot)))))
    (if (and current (equal objective current) (null cap))
	(message "dsh-bridge: goal unchanged")
      (dsh-bridge--goal-command 'set session
				(append `((objective . ,objective))
					(and cap `((maxGoalRounds . ,cap))))))))

;;;###autoload
(defun dsh-bridge-pause-goal ()
  "Pause the session's active goal and disarm automatic continuation."
  (interactive)
  (dsh-bridge--goal-command 'pause))

;;;###autoload
(defun dsh-bridge-resume-goal ()
  "Resume and rearm the session's paused, blocked, or disarmed goal."
  (interactive)
  (dsh-bridge--goal-command 'resume))

;;;###autoload
(defun dsh-bridge-toggle-goal (&optional session)
  "Pause the session's armed goal, or resume and rearm a stopped one.
The decision is read fresh from `/session' so the menu checkbox and the
command agree."
  (interactive)
  (let* ((session (or session (dsh-bridge--confirmed-session)))
	 (section (dsh-bridge--session-goal session))
	 (snapshot (alist-get 'goal section))
	 (phase (alist-get 'phase snapshot)))
    (unless (consp snapshot)
      (user-error "This session has no goal"))
    (if (and (equal phase "active")
	     (equal (alist-get 'activation section) "armed"))
	(dsh-bridge--goal-command 'pause session)
      (dsh-bridge--goal-command 'resume session))))

;;;###autoload
(defun dsh-bridge-clear-goal (&optional session)
  "Clear the session's current goal after confirmation."
  (interactive)
  (let* ((session (or session (dsh-bridge--confirmed-session)))
	 (snapshot (alist-get 'goal (dsh-bridge--session-goal session))))
    (cond
     ((null (consp snapshot))
      (user-error "This session has no goal"))
     ((not (y-or-n-p "Clear the session goal? "))
      (user-error "Aborted"))
     (t
      (dsh-bridge--goal-command 'clear session)))))

(defun dsh-bridge--header-indicator-act (event command)
  "Run COMMAND for the session whose header indicator was clicked in EVENT.
The clicked window must have a session target (either bound to the
buffer, or a non-nil `dsh-bridge-pinned-target') matching the id on
the clicked cell; otherwise, signal an error."
  (let* ((position (event-start event))
	 (window (and position (posn-window position)))
	 (string-pos (and position (posn-string position)))
	 (cell-id (and string-pos
		       (get-text-property (cdr string-pos)
					  'dsh-bridge-session-id
					  (car string-pos)))))
    (unless (window-live-p window)
      (user-error "Clicked header belongs to no live window"))
    ;; A header-line click does not select its window: the cell's keymap
    ;; overrides the global [header-line mouse-1] binding that would.
    (with-selected-window window
      (let ((session (dsh-bridge--effective-session nil nil t)))
	(unless (equal cell-id session)
	  (user-error "Clicked indicator belongs to another session"))
	(funcall command session)))))

(defun dsh-bridge--header-plan-at-mouse (event)
  "Turn plan mode off for the session whose header plan cell EVENT clicked.
Signals a `user-error' when the clicked window's buffer names no session
or names one other than the cell's.  The negative prefix makes
`dsh-bridge-toggle-plan-mode' set the direction explicitly: always off,
so a click cancels a queued-on change instead of re-queueing it."
  (interactive "e")
  (dsh-bridge--header-indicator-act
   event (lambda (session) (dsh-bridge-toggle-plan-mode -1 session))))

(defun dsh-bridge--header-goal-at-mouse (event)
  "Pause or resume the goal whose header goal cell EVENT clicked.
Runs `dsh-bridge-toggle-goal' in the clicked window, so the direction
and refusal rules match the command, its `A' binding, and its menu item."
  (interactive "e")
  (dsh-bridge--header-indicator-act event #'dsh-bridge-toggle-goal))

;;; Menu state helpers (evaluated when a mode menu is built)

(defun dsh-bridge--menu-plan-state ()
  "The cached plan section for the menu's session, or nil.
Seeds the cache through the read-through fetch first: a DSH-Sessions
buffer has no other seed path, so without this the menu items stay
shaded until some other buffer seeds the session."
  (when-let* ((session (dsh-bridge--effective-session)))
    (dsh-bridge--plan-goal-refresh session t)
    (cdr (assoc session dsh-bridge--session-plan))))

(defun dsh-bridge--menu-plan-available ()
  "Whether the Plan Mode menu item can act.
A missing section (no plan mode) shades it; an unseeded session is
seeded read-through, so only a failed seed shades it.  A cold session
stays enabled: its durable projection gives the direction, and the
mutation route resumes it on demand (501 if its preset has none)."
  (let* ((session (dsh-bridge--effective-session))
	 (plan (dsh-bridge--menu-plan-state)))
    (and session (consp plan))))

(defun dsh-bridge--menu-plan-selected ()
  "Whether the Plan Mode menu checkbox is checked for the session at hand."
  (let ((plan (dsh-bridge--menu-plan-state)))
    (and (consp plan) (dsh-bridge--plan-effective plan))))

(defun dsh-bridge--menu-goal-state ()
  "The cached goal section for the menu's session, or nil.
Seeds the cache through the read-through fetch first (the fetch fills
both the plan and goal caches in one request)."
  (when-let* ((session (dsh-bridge--effective-session)))
    (dsh-bridge--plan-goal-refresh session t)
    (cdr (assoc session dsh-bridge--session-goal))))

(defun dsh-bridge--menu-goal-available ()
  "Whether the Goal Active menu item can act.
Shaded without a goal, for a complete goal (resume rejects it), for a cold
session, and when the activation is unknown (never asserted as disarmed)."
  (let* ((session (dsh-bridge--effective-session))
	 (goal (dsh-bridge--menu-goal-state))
	 (snapshot (alist-get 'goal goal)))
    (and session
	 (eq (alist-get 'live (dsh-bridge--session-for-id session)) t)
	 (consp snapshot)
	 (not (equal (alist-get 'phase snapshot) "complete"))
	 (member (alist-get 'activation goal) '("armed" "disarmed")))))

(defun dsh-bridge--menu-goal-selected ()
  "Whether the Goal Active menu checkbox is checked (the goal is armed)."
  (equal (alist-get 'activation (dsh-bridge--menu-goal-state)) "armed"))

(defun dsh-bridge--menu-target-running-p ()
  "Whether the confirmed target session exists and is running."
  (let ((session (dsh-bridge--confirmed-session t)))
    (and session (eq (dsh-bridge--status-state session) 'running))))

(defun dsh-bridge--menu-target-idle-p ()
  "Whether the confirmed target session exists and is idle.
A cold session reports `unknown', so it does not count as idle."
  (let ((session (dsh-bridge--confirmed-session t)))
    (and session (eq (dsh-bridge--status-state session) 'idle))))

;;; The DSH-Prompt buffer

(defconst dsh-bridge--prompt-header-line-format
  '(:eval (dsh-bridge--prompt-header-line (dsh-bridge--header-window-width)))
  "Value of `header-line-format' in DSH-Prompt buffers.")

(defun dsh-bridge--prompt-sent-marker (session-id)
  "The \" ✓ sent HH:MM\" marker when the buffer text was just sent, else \"\".
The last-sent entry for SESSION-ID must equal the current buffer content; a
single edit makes them differ and the marker disappears (the `(:eval)' header
recomputes on the next redisplay)."
  (let ((entry (and session-id (assoc session-id dsh-bridge--last-sent))))
    (if (and entry (equal (cadr entry) (buffer-string)))
	(format " ✓ sent %s" (format-time-string "%H:%M" (cdr (cdr entry))))
      "")))

(defun dsh-bridge--prompt-header-line (&optional width)
  "Return the header line for the DSH-Prompt buffer.
Header line format:

 <status> <label>[ (last active)][ (k/n)] · <workspace>
	[ · plan][ · goal][ · <model>][ · <ctx%>][ ✓ sent HH:MM]

WIDTH, if non-nil, is the display columns available; the session label
and workspace label are shortened to fit it.

The `(last active)' qualifier marks a session the buffer is not bound
to: the id is only a prediction of what a target-less send would hit,
because the host resolves the session when the request arrives.	 A
bound session, and one reached through `dsh-bridge-pinned-target' (the
send does carry that target), are unqualified.

The model and context segments stay empty until their first successful
fetch.	The queued/steering count cells follow the workspace and show the
session's pending prompt totals; the plan and goal cells follow them and
are clickable: mouse-1 turns plan mode off, or pauses and resumes the
goal (see `dsh-bridge--header-plan-at-mouse' and
`dsh-bridge--header-goal-at-mouse').  Editing the text clears the sent
marker.  The `(k/n)' segment appears when walking the prompt history; a
pending queue entry appends its placement and, when queued, its position.
Attachments are not shown here: their tag lines are visible in the
buffer itself."
  (let* ((target (dsh-bridge--prompt-display-target))
	 (session (car-safe target))
	 (qualifier (if (eq (cdr-safe target) 'predicted)
			" (last active)"
		      "")))
    (let* ((status (dsh-bridge--status-glyph session))
	   ;; The qualifier and history position hang off the name
	   ;; with a plain space, so they ride along as the name's
	   ;; untruncated suffix.
	   (label (when session
		    (dsh-bridge--header-text
		     (dsh-bridge--session-label session nil t))))
	   (session-row (dsh-bridge--session-for-id session))
	   (workspace (when session-row
			(dsh-bridge--header-text
			 (dsh-bridge--normalized-string
			  (dsh-bridge--workspace-label session-row)))))
	   (model (dsh-bridge--header-text
		   (dsh-bridge--prompt-model-label session)))
	   (context (dsh-bridge--header-text
		     (dsh-bridge--context-label session)))
	   (plan (and session (dsh-bridge--header-plan-cell session)))
	   (goal (and session (dsh-bridge--header-goal-cell session)))
	   (queue (and session (dsh-bridge--header-queue-cells session)))
	   (compacting (and session (dsh-bridge--header-compacting-cell session)))
	   ;; "sent" would contradict the pending badge on a queued prompt.
	   (sent (unless (dsh-bridge--prompt-current-pending)
		   (dsh-bridge--prompt-sent-marker session)))
	   (hist (dsh-bridge--prompt-history-position))
	   (suffix (concat qualifier hist))
	   (identity (if (dsh-bridge--normalized-string label)
			 (list (dsh-bridge--session-link label session)
			       t suffix)
		       (list suffix t)))
	   (prefix (if (string-empty-p status) " " (concat " " status " "))))
      (concat prefix
	      (dsh-bridge--header-line-join
	       (append (list identity
			     (list workspace t))
		       queue
		       (list plan
			     goal
			     compacting
			     (list model)
			     (list context)))
	       (and width
		    (max 1 (- width (string-width prefix) (string-width sent)))))
	      sent))))

;; Defined after the mode's menu (from-menu items resolve the menu bindings
;; at load time); declare it for the byte-compiler.
(defvar dsh-bridge--prompt-tool-bar-map)

(defun dsh-bridge--prompt-mode-setup ()
  "Common setup for `dsh-bridge-prompt-mode'."
  (setq-local header-line-format dsh-bridge--prompt-header-line-format)
  (setq-local revert-buffer-function #'dsh-bridge--revert-prompt-buffer)
  (setq-local tool-bar-map dsh-bridge--prompt-tool-bar-map)
  (font-lock-add-keywords nil
			  '((dsh-bridge--attachment-tag-search
			     (1 '(face dsh-bridge-attachment-face
				       rear-nonsticky t)
				t)))))

(declare-function markdown-mode "markdown-mode")
;; As for DSH-View, the parent keymap is named only in the branch that
;; required markdown-mode; declare it for the byte-compiler.
(defvar markdown-mode-map)
(declare-function dsh-bridge-prompt-mode "dsh-bridge")

(defmacro dsh-bridge--define-prompt-mode (parent)
  "Define `dsh-bridge-prompt-mode' as a variant of PARENT.
PARENT is `markdown-mode' if installed, or `text-mode' otherwise."
  `(define-derived-mode dsh-bridge-prompt-mode ,parent "DSH-Prompt"
     "Major mode for composing prompts for the DeepSeek Harness (DSH).
This mode inherits from `markdown-mode' if that package is installed,
and `text-mode' otherwise.

Edit the prompt, then send it to DSH with `\\[dsh-bridge-send-and-exit]'
or send and stay with `\\[dsh-bridge-send]'.  Commands are also
available for fetching the reply view for the DSH session, attaching a
file, selecting a model, etc.
\\{dsh-bridge-prompt-mode-map}"
     (dsh-bridge--prompt-mode-setup)))

(defvar-keymap dsh-bridge-prompt-mode-map
  :doc "Keymap for `dsh-bridge-prompt-mode'."
  "C-c C-c" #'dsh-bridge-send-and-exit
  "C-c C-s" #'dsh-bridge-send
  "C-c C-a" #'dsh-bridge-attach-file
  "C-c C-b" #'dsh-bridge-set-prompt-session
  "C-c C-k" #'dsh-bridge-prompt-stop-or-erase
  "C-c C-f" #'dsh-bridge-fetch
  "C-c C-m" #'dsh-bridge-select-model
  "C-c C-l" #'dsh-bridge-list-sessions
  "C-c C-o" #'dsh-bridge-compact-session
  "C-c C-t" #'dsh-bridge-prompt-steer
  "C-c C-w" #'dsh-bridge-prompt-withdraw
  "M-p" #'dsh-bridge-prompt-previous-history
  "M-n" #'dsh-bridge-prompt-next-history)

;; As for DSH-View, the parent is a load-time choice between markdown-mode
;; and text-mode; name it here and let `define-derived-mode' keep it.
(if (and dsh-bridge-prompt-markdown (require 'markdown-mode nil t))
    (set-keymap-parent dsh-bridge-prompt-mode-map markdown-mode-map)
  (set-keymap-parent dsh-bridge-prompt-mode-map text-mode-map))

(if (and dsh-bridge-prompt-markdown (require 'markdown-mode nil t))
    (dsh-bridge--define-prompt-mode markdown-mode)
  (dsh-bridge--define-prompt-mode text-mode))

(defun dsh-bridge-erase-prompt ()
  "Erase the contents of the prompt buffer.
Ask for confirmation when the buffer holds modified text.  Pristine text
\(already sent, or a history entry) is erased silently, and an empty
buffer has nothing worth confirming.

The history walk is reset: the erased entry is no longer being shown, so
the header drops its position, and a draft stashed behind the walk is
discarded rather than restored by `dsh-bridge-prompt-next-history'."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (when (or (= (buffer-size) 0)
	    (not (buffer-modified-p))
	    (yes-or-no-p "Prompt modified; erase anyway? "))
    (erase-buffer)
    ;; `erase-buffer' sets the modified flag; an empty buffer is pristine,
    ;; so clear it.	 Otherwise a second erase would confirm about nothing.
    (set-buffer-modified-p nil)
    ;; The walk describes text that no longer exists; a later M-n must not
    ;; restore the draft discarded with it.
    (setq-local dsh-bridge--prompt-walk nil)))

(defun dsh-bridge-prompt-stop-or-erase (&optional force)
  "Stop the prompt buffer's running session, or else erase the prompt.
The session is the buffer's effective session.	When it is running, ask
to stop it; declining leaves the prompt alone rather than erasing it as
a consolation.	An idle or unknown session erases the prompt instead;
see `dsh-bridge-erase-prompt'.

With FORCE (a prefix argument), take the stop branch whatever the cached
status says, for when Emacs has not heard that the session is busy; an
actually idle session settles host-side as a no-op.  This mirrors the
FORCE argument of `dsh-bridge-stop-session'."
  (interactive "P")
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (if (or force
	  (eq (dsh-bridge--status-state (dsh-bridge--effective-session))
	      'running))
      (dsh-bridge-stop-session force (dsh-bridge--effective-session))
    (dsh-bridge-erase-prompt)))

(defun dsh-bridge--menu-prompt-pending ()
  "The pending queue entry shown in the current DSH-Prompt walk, or nil."
  (and (derived-mode-p 'dsh-bridge-prompt-mode)
       (dsh-bridge--prompt-current-pending)))

(defun dsh-bridge--menu-prompt-previous-enabled ()
  "Whether the Previous Prompt menu item can act.
A modified history entry blocks the walk, as `M-p' does."
  (not (and dsh-bridge--prompt-walk (buffer-modified-p))))

(defun dsh-bridge--menu-prompt-next-enabled ()
  "Whether the Next Prompt menu item can act.
There is no newer prompt at a draft, and a modified entry blocks the walk."
  (and dsh-bridge--prompt-walk
       (not (buffer-modified-p))))

(defun dsh-bridge--menu-prompt-steer-enabled ()
  "Whether the Steer Queued Prompt menu item can act.
Only a queued (not already steering) pending entry is steerable."
  (let ((entry (dsh-bridge--menu-prompt-pending)))
    (and entry (equal (alist-get 'placement entry) "queued"))))

(defun dsh-bridge--menu-prompt-withdraw-enabled ()
  "Whether the Withdraw Queued Prompt menu item can act."
  (and (dsh-bridge--menu-prompt-pending) t))

(easy-menu-define dsh-bridge-prompt-menu dsh-bridge-prompt-mode-map
  "Menu bar menu for the DSH-Prompt buffer."
  `("DSH Bridge"
    ["Send" dsh-bridge-send-and-exit
     :enable (not (dsh-bridge--menu-prompt-pending))
     :help "Send the whole buffer to DSH and bury the prompt buffer"]
    ["Send and Stay" dsh-bridge-send
     :enable (not (dsh-bridge--menu-prompt-pending))
     :help "Send the whole buffer to DSH and stay in the prompt buffer"]
    ["Erase Prompt" dsh-bridge-erase-prompt
     :enable (> (buffer-size) 0)
     :help "Clear the prompt buffer"]
    "---"
    ["Attach File…" dsh-bridge-attach-file
     :help "Insert an attachment tag for a file (MML-style)"]
    ["Clear Attachments" dsh-bridge-clear-attachments
     :active (> (dsh-bridge--attachment-count) 0)
     :help "Remove every attachment tag from this prompt"]
    "---"
    ["Fetch Latest Turn" dsh-bridge-fetch
     :help "Fetch the effective session's latest turn"]
    ["Describe Session" dsh-bridge-describe-session
     :help "Show the effective session's read-only report"]
    ["Stop Session" dsh-bridge-stop-session
     :enable (dsh-bridge--menu-target-running-p)
     :help "Stop the effective session's running turn"]
    ["Compact Context" dsh-bridge-compact-session
     :enable (dsh-bridge--menu-target-idle-p)
     :help "Ask the host to compact the effective session's context history"]
    ["Select Model…" dsh-bridge-select-model
     :enable (dsh-bridge--effective-session)
     :help "Change the session's model and reasoning effort"]
    ,@dsh-bridge--plan-goal-menu
    ["Switch Prompt Session…" dsh-bridge-set-prompt-session
     :help "Switch to another DSH session's prompt buffer"]
    ["List Sessions" dsh-bridge-list-sessions
     :help "Browse DSH sessions"]
    "---"
    ["Previous Prompt" dsh-bridge-prompt-previous-history
     :keys "M-p"
     :enable (dsh-bridge--menu-prompt-previous-enabled)
     :help "Recall the previous prompt sent to this session"]
    ["Next Prompt" dsh-bridge-prompt-next-history
     :keys "M-n"
     :enable (dsh-bridge--menu-prompt-next-enabled)
     :help "Move forward through the prompt history"]
    "---"
    ["Steer Queued Prompt" dsh-bridge-prompt-steer
     :keys "C-c C-t"
     :enable (dsh-bridge--menu-prompt-steer-enabled)
     :help "Steer the queued prompt shown into the running turn"]
    ["Withdraw Queued Prompt" dsh-bridge-prompt-withdraw
     :keys "C-c C-w"
     :enable (dsh-bridge--menu-prompt-withdraw-enabled)
     :help "Withdraw the pending prompt shown, keeping its text as a draft"]
    "---"
    ["Pin Target…" dsh-bridge-pin-target
     :help "Set the bridge-wide pinned target (completing-read)"]))

;; Placed after the menu: `tool-bar-local-item-from-menu' resolves the menu
;; bindings at load time.
(defvar dsh-bridge--prompt-tool-bar-map
  (let ((map (make-sparse-keymap)))
    (tool-bar-local-item-from-menu 'dsh-bridge-send-and-exit "mail/send" map
				   dsh-bridge-prompt-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge-attach-file "attach" map
				   dsh-bridge-prompt-mode-map :vert-only t)
    (tool-bar-local-item "cancel" #'dsh-bridge-prompt-stop-or-erase
			 'dsh-bridge-prompt-stop-or-erase map
			 :vert-only t
			 :help "Stop the running turn, or erase the prompt")
    (define-key-after map [separator-1] menu-bar-separator)
    (tool-bar-local-item-from-menu 'dsh-bridge-list-sessions "index" map
				   dsh-bridge-prompt-mode-map :vert-only t)
    (define-key-after map [separator-2] menu-bar-separator)
    (tool-bar-local-item "close" #'quit-window 'quit-window map
			 :vert-only t :help "Quit window")
    map)
  "Tool bar for DSH-Prompt buffers.")

;;; Session targeting

(defun dsh-bridge--prompt-bind-session (session-id)
  "Bind the current DSH-Prompt buffer to SESSION-ID.
If SESSION-ID is nil, the buffer becomes unbound and resolves the pinned
target only when a command runs.  A buffer that was automatically named
is renamed for SESSION-ID, or back to the canonical name if that is nil;
a user-set buffer name is retained.  Also, update the header, session
directory, and metadata.  If the binding changes, end any history walk,
restoring its stashed draft unless the visible entry was edited.

This low-level operation never switches buffers or selects another
prompt buffer."
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (unless (equal session-id dsh-bridge--prompt-session)
    ;; The history walk refers to the old session; restore any hidden
    ;; draft and end the walk.
    (dsh-bridge--prompt-restore-draft)
    ;; An automatically named buffer follows the binding: session-derived
    ;; when bound, canonical when unbound.  A user-chosen name is never
    ;; changed.
    (cond
     (session-id
      (when (dsh-bridge--buffer-auto-named-p)
	(let ((name (dsh-bridge--session-buffer-base-name "Prompt"
							  session-id)))
	  (rename-buffer name t) ; 2nd arg uniquifies the name
	  (setq-local dsh-bridge--auto-name (buffer-name)))))
     ((dsh-bridge--buffer-auto-named-p)
      (rename-buffer dsh-bridge-prompt-buffer-name t)
      (setq-local dsh-bridge--auto-name nil))
     (t
      ;; The buffer is either using the default name, or one assigned
      ;; by the user: preserve it.
      (setq-local dsh-bridge--auto-name nil))))
  (setq-local dsh-bridge--prompt-session session-id)
  (setq header-line-format dsh-bridge--prompt-header-line-format)
  (dsh-bridge--apply-session-directory session-id nil (current-buffer))
  (dsh-bridge--refresh-prompt-metadata))

(defun dsh-bridge-set-prompt-session (session-id)
  "Switch to the prompt buffer for SESSION-ID.
Reuse the target session's prompt buffer if one exists; otherwise reuse
an empty prompt buffer or create a new buffer.  An unsent draft is never
discarded.  SESSION-ID nil means an unbound prompt buffer."
  (interactive (list (dsh-bridge--read-session-id "Switch to Session")))
  (unless (derived-mode-p 'dsh-bridge-prompt-mode)
    (user-error "Not in a DSH-Prompt buffer"))
  (pop-to-buffer (dsh-bridge--prompt-buffer session-id))
  (when (called-interactively-p 'any)
    (message "Prompt buffer %s"
	     (if (null session-id)
		 "is unbound"
	       (format "bound to session \"%s\""
		       (dsh-bridge--session-label
			session-id nil nil t))))))

(defun dsh-bridge--set-pinned-target (session-id)
  "Make SESSION-ID the pinned target, and follow it in the displays.
If SESSION-ID is nil, unset the pin.

Update the mode line and reset the cwd of any DSH-Prompt buffer that
is unbound.  A bound prompt buffer, including one walking its history,
does not follow the pin and is left alone.  This function does not fetch
or refresh the roster."
  (setq dsh-bridge-pinned-target session-id)
  (force-mode-line-update t)
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (and (derived-mode-p 'dsh-bridge-prompt-mode)
		 (null dsh-bridge--prompt-session))
	(dsh-bridge--apply-session-directory
	 (dsh-bridge--effective-session buf) nil buf)))))

(defun dsh-bridge-pin-target (session-id)
  "Set the DSH bridge's pinned target session to SESSION-ID.
SESSION-ID must be a session id string.  If called interactively, prompt
for a session and use its id.  A saved (cold) session is resumed
automatically.  Use `dsh-bridge-unpin-target' to clear the pin."
  (interactive (list (dsh-bridge--read-session-id "Pin session")))
  (cond
   ((null session-id)
    (user-error "Invalid DSH session"))
   ((eq t (alist-get 'archived
		     (dsh-bridge--session-for-id session-id)))
    (user-error "Session is archived; unarchive it first"))
   (t
    (dsh-bridge--set-pinned-target session-id)
    (dsh-bridge--refresh-sessions-buffer)
    (message "Target session pinned."))))

(defun dsh-bridge-unpin-target ()
  "Clear the pinned target; the bridge falls back to last-active."
  (interactive)
  (dsh-bridge--set-pinned-target nil)
  (dsh-bridge--refresh-sessions-buffer)
  (message "Target session unpinned."))

;;; Stopping a running session

(defun dsh-bridge--pending-prompt-counts (session-id)
  "Return pending-prompt count data for SESSION-ID.
The return value is an alist containing `queued' and `steering' counts,
fetched from the host, or nil if no data could be obtained, e.g., if
there is a transport fault."
  (let ((result (dsh-bridge--request
		 "GET" (dsh-bridge--path "/sessions/queue" session-id) nil)))
    (when (eq (car result) 200)
      (cdr result))))

(defun dsh-bridge--stop-confirmation (session-id)
  "Return the confirmation text for stopping SESSION-ID.
If the session has a pending query or approval, or queued prompt(s), the
confirmation message flags it explicitly."
  (when session-id
    (let* ((counts (dsh-bridge--pending-prompt-counts session-id))
	   (queued (alist-get 'queued counts))
	   (steering (alist-get 'steering counts))
	   (notes nil))
      (when (and steering (> steering 0))
	(push (format "%d steering prompt%s may linger or be discarded"
		      steering (if (= steering 1) "" "s"))
	      notes))
      (when (and queued (> queued 0))
	(push (format "%d prompt%s queued to run afterward"
		      queued (if (= queued 1) "" "s"))
	      notes))
      ;; Query and approval request are exclusive
      (cond ((assoc session-id dsh-bridge--pending-questions)
	     (push "waiting for your answer" notes))
	    ((assoc session-id dsh-bridge--pending-approvals)
	     (push "waiting for your approval" notes)))
      (format "Stop running session%s?"
	      (if notes
		  (format " (%s)" (string-join notes "; "))
		"")))))

(defun dsh-bridge-stop-session (&optional force session)
  "Stop the running turn of the session at hand.
This is the DSH session the buffer is acting on, or the session at point
in a DSH-Sessions buffer, or a non-nil `dsh-bridge-pinned-target'.
Raise an error if there is no such session.

A session that is not running is left alone.  Otherwise, this command
asks for confirmation before asking the host to stop the active turn.
Note that stopping aborts only the active turn; input already queued for
the session survives and can start a new turn right afterward.

With FORCE (a prefix argument), skip the local \"is it running?\" check
and ask the host anyway.  The confirmation prompt still applies, and the
host still settles an idle agent as a no-op."
  (interactive "P")
  (let ((id (or session (dsh-bridge--confirmed-session))))
    (cond
     ((and (not force) (not (eq (dsh-bridge--status-state id) 'running)))
      (message "The DSH session is not running."))
     ((not (y-or-n-p (dsh-bridge--stop-confirmation id)))
      (user-error "Aborted"))
     (t
      (let* ((result (dsh-bridge--request
		      "POST" "/sessions/stop"
		      (list (cons 'sessionId id))))
	     (status (car result))
	     (alist (cdr result)))
	(cond
	 ((and (eq status 200) (eq t (alist-get 'running alist)))
	  (message "dsh-bridge: stopping session \"%s\""
		   (dsh-bridge--session-label id nil nil t)))
	 ((eq status 200)
	  (message "dsh-bridge: session \"%s\" was already stopped"
		   (dsh-bridge--session-label id nil nil t)))
	 ;; A 404 while the session still has a known live state means the
	 ;; route itself is missing: the installed plugin predates it.
	 ((and (eq status 404)
	       (memq (dsh-bridge--status-state id) '(running idle)))
	  (message "dsh-bridge: DSH plugin does not support stopping sessions"))
	 ((eq status 409)
	  (message "dsh-bridge: session \"%s\" is owned by a subagent"
		   (dsh-bridge--session-label id nil nil t)))
	 ((eq status 501)
	  (message "dsh-bridge: DSH profile has no session controller"))
	 (t
	  (message "dsh-bridge: %s"
		   (dsh-bridge--error-message nil status alist)))))))))

(defun dsh-bridge-compact-session (&optional session)
  "Compact the context of the session at hand.
This is the DSH session the buffer is acting on, or the session at point
in a DSH-Sessions buffer, or a non-nil `dsh-bridge-pinned-target'.  Raise
an error if there is no such session.

Ask the host to compact the session's context history (the slash-command
registry's `/compact').  Sessions in a state the host would busy-reject
anyway are refused locally with a `user-error': a running turn, an
active query, or input queued to start a new turn.  A cold session is
resumed on demand by the host.

This asks for confirmation before posting.  The post is asynchronous;
updates arrive as `compaction' SSE frames and are handled on arrival.
The host decides whether to actually do the compaction; a no-op (nothing
compactable) is reported as a success, and a busy session (e.g., another
compaction in progress) is reported with the host-supplied text."
  (interactive)
  (let ((id (or session (dsh-bridge--confirmed-session))))
    (cond
     ((eq (dsh-bridge--status-state id) 'running)
      (user-error "Session is running; stop it first."))
     ((and id (assoc id dsh-bridge--pending-questions))
      (user-error "Session has an active query; answer or cancel first."))
     ((and id (assoc id dsh-bridge--pending-approvals))
      (user-error "Session has an approval request; answer or cancel first."))
     ((let* ((counts (dsh-bridge--pending-prompt-counts id))
	     (queued (alist-get 'queued counts)))
	(and (numberp queued) (> queued 0)))
      (user-error "Session has queued input; stop or send it first"))
     ((let ((context (dsh-bridge--context-label id)))
	(not (y-or-n-p
	      (concat "Compact session"
		      (if context (format " (%s of context used)" context) "")
		      "?"))))
      (user-error "Aborted"))
     (t
      (dsh-bridge--request-async
       "POST" "/sessions/compact"
       (list (cons 'sessionId id))
       (lambda (result)
	 (let ((status (car result))
	       (alist (cdr result)))
	   (cond
	    ;; A 200 is a success (including the "No compactable history yet."
	    ;; no-op).  The host's `commands.execute' awaits the whole
	    ;; transaction, so this response is the settle; the same settle's
	    ;; SSE `compaction/end' frame is suppressed for a manual
	    ;; compaction, making this the single completion message.
	    ((eq status 200)
	     (message "dsh-bridge: %s"
		      (or (alist-get 'text alist)
			  (format "session \"%s\" compacted"
				  (dsh-bridge--session-label id nil nil t)))))
	    ;; A 409 with host text is the sole failure channel for a manual
	    ;; compact (busy/cancelled/changed/summary/commit/persistence).
	    ;; Echo it.
	    ((and (eq status 409) (alist-get 'error alist))
	     (message "dsh-bridge: %s" (alist-get 'error alist)))
	    ;; A 404 while the session still has a known live state means the
	    ;; route itself is missing: the installed plugin predates it.
	    ((and (eq status 404)
		  (memq (dsh-bridge--status-state id) '(running idle)))
	     (message "dsh-bridge: the installed DSH plugin does not support compaction; upgrade the plugin"))
	    ((eq status 501)
	     (message "dsh-bridge: this DSH profile has no compaction command"))
	    ;; Nil STATUS is a transport failure; report it plainly rather
	    ;; than reaching `dsh-bridge--error-message' below, which returns
	    ;; nil and would echo "dsh-bridge: nil".
	    ((null status)
	     (message "dsh-bridge: request failed (is `dsh web' running?)"))
	    (t
	     (message "dsh-bridge: %s"
		      (dsh-bridge--error-message nil status alist)))))))))))

;;; The sessions buffer

(defun dsh-bridge--session-at-point ()
  "In a DSH-Sessions buffer, return the id of the session at point.
Return nil if there is no session at point (list empty or on last row).
Signal a `user-error' if not in a DSH-Sessions buffer."
  (unless (derived-mode-p 'dsh-bridge-sessions-mode)
    (user-error "Not in a DSH-Sessions buffer"))
  (tabulated-list-get-id))

(defun dsh-bridge--sessions-buffer ()
  "Return a usable DSH-Sessions buffer.
Return nil if there is no such live buffer (do not create it), or if
that buffer is not in `dsh-bridge-sessions-mode'."
  (let ((buffer (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
	(when (eq major-mode 'dsh-bridge-sessions-mode)
	  buffer)))))

(defun dsh-bridge--age-sorter (a b)
  "Sort predicate for the Age column: ascending by activity timestamp.
A and B are `tabulated-list' entries (ID COLS); the Age cell is a string
carrying the raw ms-epoch timestamp in its `dsh-bridge-age-ts' text property."
  (let* ((n (seq-position tabulated-list-format "Age"
			  (lambda (e elt) (equal (car e) elt))))
	 (ta (get-text-property 0 'dsh-bridge-age-ts (aref (cadr a) n)))
	 (tb (get-text-property 0 'dsh-bridge-age-ts (aref (cadr b) n))))
    (< ta tb)))

(defun dsh-bridge--session-visible-p (session)
  "Whether SESSION is shown in the current session list.
Archived sessions are hidden unless `dsh-bridge--sessions-archived-p' (or
`dsh-bridge-sessions-show-archived') is set, matching the web UI's default."
  (or dsh-bridge--sessions-archived-p
      (not (alist-get 'archived session))))

(defun dsh-bridge--session-entry (session)
  "Return a `tabulated-list' entry (ID . COLS) for SESSION (a row alist)."
  (let* ((id (alist-get 'id session))
	 (activity (or (alist-get 'lastActive session)
		       (alist-get 'createdAt session) 0))
	 (age (propertize (dsh-bridge--relative-age activity)
			  'dsh-bridge-age-ts activity))
	 (workspace (dsh-bridge--workspace-label session))
	 (cwd (alist-get 'cwd session))
	 (archived (alist-get 'archived session))
	 (title (dsh-bridge--session-label session nil t)))
    ;; Grey out an archived session's row; the status glyph names the state.
    ;; The archived face replaces whatever face the title cell carried.
    (when archived
      (setq title (propertize title 'face 'dsh-bridge-archived-face)
	    age (propertize age 'face 'dsh-bridge-archived-face)
	    workspace (propertize workspace 'face 'dsh-bridge-archived-face)))
    ;; Add help-echo to the workspace cell to show its directory
    (and (stringp cwd) (not (string-empty-p cwd))
	 (setq workspace (propertize workspace 'help-echo cwd)))
    (let ((cols (vector (if (equal id dsh-bridge-pinned-target) "*" " ")
			(dsh-bridge--status-glyph (alist-get 'id session))
			title age workspace)))
      (when dsh-bridge-show-session-ids
	(setq cols (vconcat cols (vector id))))
      (list id cols))))

(defvar-keymap dsh-bridge-sessions-mode-map
  :parent tabulated-list-mode-map
  :doc "Keymap for `dsh-bridge-sessions-mode'."
  "RET" #'dsh-bridge-visit-session
  "r" #'dsh-bridge-open-session
  "t" #'dsh-bridge-pin-target-at-point
  "u" #'dsh-bridge-unpin-target
  "f" #'dsh-bridge-peek-session
  "a" #'dsh-bridge-answer
  "k" #'dsh-bridge-stop-session
  "o" #'dsh-bridge-compact-session
  "v" #'dsh-bridge-toggle-archived-sessions
  "R" #'dsh-bridge-rename-session
  "d" #'dsh-bridge-archive-session
  "U" #'dsh-bridge-unarchive-session
  "+" #'dsh-bridge-create-session
  "W" #'dsh-bridge-rename-workspace
  "D" #'dsh-bridge-describe-session)

;; Defined after the mode's menu (from-menu items resolve the menu bindings
;; at load time); declare it for the byte-compiler.
(defvar dsh-bridge--sessions-tool-bar-map)

(define-derived-mode dsh-bridge-sessions-mode tabulated-list-mode "DSH-Sessions"
  "Major mode for browsing DSH sessions.
\\{dsh-bridge-sessions-mode}"
  (setq-local dsh-bridge--sessions-archived-p dsh-bridge-sessions-show-archived)
  (setq-local tool-bar-map dsh-bridge--sessions-tool-bar-map)
  ;; Override tabulated-list's re-print-only revert: `g' re-fetches
  ;; the session list from the host.
  (setq-local revert-buffer-function 'dsh-bridge--list-sessions-in-buffer))

(defun dsh-bridge--menu-row ()
  "The cached session row at point in a DSH-Sessions buffer, or nil.
A row whose id has no cache entry counts as absent."
  (let ((id (and (derived-mode-p 'dsh-bridge-sessions-mode)
		 (tabulated-list-get-id))))
    (and id (dsh-bridge--session-for-id id))))

(defun dsh-bridge--menu-row-usable-p ()
  "Whether the session at point is a current, non-archived session.
Used to shade the row verbs that refuse an archived session: Visit,
Open, Pin, and Archive (Unarchive enables on its negation)."
  (let ((row (dsh-bridge--menu-row)))
    (and row (not (eq t (alist-get 'archived row))))))

(easy-menu-define dsh-bridge-sessions-menu dsh-bridge-sessions-mode-map
  "Menu bar menu for the DSH-Sessions buffer."
  `("DSH Bridge"
    ["Visit Session" dsh-bridge-visit-session
     :enable (dsh-bridge--menu-row-usable-p)
     :help "Answer pending question, watch running turn, or open view/prompt"]
    ["Open Prompt" dsh-bridge-open-session
     :enable (dsh-bridge--menu-row-usable-p)
     :help "Bind prompt buffer to the session under point and open it"]
    ["Pin Target" dsh-bridge-pin-target-at-point
     :enable (dsh-bridge--menu-row-usable-p)
     :help "Set the pinned target to the session under point"]
    ["Unpin Target" dsh-bridge-unpin-target
     :enable dsh-bridge-pinned-target
     :help "Clear pinned target (use last-active)"]
    ["View Latest Turn" dsh-bridge-peek-session
     :enable (dsh-bridge--menu-row)
     :help "Fetch session's latest turn"]
    ["Show/Hide Archived" dsh-bridge-toggle-archived-sessions
     :style toggle
     :selected dsh-bridge--sessions-archived-p
     :help "Toggle whether archived sessions are shown"]
    ["Rename Session…" dsh-bridge-rename-session
     :enable (dsh-bridge--menu-row)
     :help "Rename the session under point"]
    ["Stop Session" dsh-bridge-stop-session
     :enable (dsh-bridge--menu-target-running-p)
     :help "Stop the session under point if it is running"]
    ["Compact Context" dsh-bridge-compact-session
     :enable (dsh-bridge--menu-target-idle-p)
     :help "Compact the context history for the session under point"]
    ["Archive Session" dsh-bridge-archive-session
     :enable (dsh-bridge--menu-row-usable-p)
     :help "Archive the session under point"]
    ["Unarchive Session" dsh-bridge-unarchive-session
     :enable (and (dsh-bridge--menu-row)
		  (not (dsh-bridge--menu-row-usable-p)))
     :help "Unarchive the session under point and make it runnable again"]
    ["Create Session…" dsh-bridge-create-session
     :help "Create a new untitled session, optionally in a new workspace"]
    ["Rename Workspace…" dsh-bridge-rename-workspace
     :enable (dsh-bridge--menu-row)
     :help "Rename the workspace of the session under point"]
    ["Describe Session" dsh-bridge-describe-session
     :help "Show the session's read-only report"]
    ,@dsh-bridge--plan-goal-menu
    "---"
    ["Refresh" revert-buffer
     :help "Re-fetch the session list"]
    "---"
    ["Pin Target…" dsh-bridge-pin-target
     :help "Choose the pinned target (completing-read)"]
    ["DSH Bridge Dispatcher…" dsh-bridge
     :help "Open the dispatcher"]))

;; Placed after the menu: `tool-bar-local-item-from-menu' resolves the menu
;; bindings at load time.
(defvar dsh-bridge--sessions-tool-bar-map
  (let ((map (make-sparse-keymap)))
    (tool-bar-local-item-from-menu 'dsh-bridge-visit-session "jump-to" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge-open-session "mail/compose" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge-create-session "new" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (define-key-after map [separator-1] menu-bar-separator)
    (tool-bar-local-item-from-menu 'dsh-bridge-stop-session "cancel" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge-archive-session "delete" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge-describe-session "describe" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (define-key-after map [separator-2] menu-bar-separator)
    (tool-bar-local-item-from-menu 'revert-buffer "refresh" map
				   dsh-bridge-sessions-mode-map :vert-only t)
    (define-key-after map [separator-3] menu-bar-separator)
    ;; The sessions menu has no quit item, so there is nothing to copy.
    (tool-bar-local-item "close" #'quit-window 'quit-window map
			 :vert-only t :help "Quit window")
    map)
  "Tool bar for DSH-Sessions buffers.")

(defun dsh-bridge--resume-session (id)
  "Resume the cold session ID via POST /sessions/resume.
Refetches the session list so the row flips to live, reports the resume,
then returns the refreshed row alist — or nil on failure (the host
reports 404 unknown / 409 archived or subagent-owned / 500 composition)."
  (redisplay t)
  (let* ((result (dsh-bridge--request "POST" "/sessions/resume"
				      (list (cons 'sessionId id))))
	 (status (car result))
	 (alist (cdr result)))
    (if (and (eq status 200) alist)
	(progn
	  (dsh-bridge--sessions-fill-live)
	  (message "Session resumed.")
	  ;; Last, so the refreshed row is the return value.
	  (dsh-bridge--session-for-id id))
      (message "dsh-bridge: %s"
	       (or (dsh-bridge--error-message nil status alist)
		   (format "failed to resume session %s" id)))
      nil)))

(defun dsh-bridge--ensure-session-live (session)
  "Signal a `user-error' unless SESSION is live and runnable.
SESSION should be a session descriptor (an alist returned by
`dsh-bridge--session-for-id').  If the session is cold, resume it."
  (cond
   ((not (consp session))
    (user-error "dsh-bridge: unknown session"))
   ((eq (alist-get 'archived session) t)
    (user-error "dsh-bridge: session is archived; unarchive it first"))
   ((alist-get 'live session))
   (t
    (let ((id (alist-get 'id session)))
      (unless (and id (dsh-bridge--resume-session id))
	(user-error "dsh-bridge: session is dead and cannot be resumed"))))))

(defun dsh-bridge-open-session ()
  "In a DSH-Sessions buffer, open a prompt for the session under point.
If the session is saved (cold), resume it first.  This command does not
change the pinned target session."
  (interactive)
  (let ((id (dsh-bridge--session-at-point)))
    (if (null id)
	(message "No session at point.")
      (let ((session (dsh-bridge--session-for-id id)))
	(dsh-bridge--ensure-session-live session)
	;; `pop-to-buffer-same-window' takes no display action.
	(pop-to-buffer-same-window (dsh-bridge--prompt-buffer id))))))

(defun dsh-bridge-visit-session (&optional session-id)
  "Visit a DSH session: do the next logical thing for it.
SESSION-ID is the session to visit; interactively, use the dispatcher's
focus when its menu is open, else the current buffer's effective
session.  With a prefix argument, choose the session explicitly: the
DSH-Sessions row at point when there is one, else prompt for a session
id.

Visiting means, depending on the session state:

- Waiting on a query or approval: open its answer buffer.
- Running a turn: show the session's DSH-View in turn-following state,
  with point at the end, exactly as the prompt flow collects a reply.
- Idle with no output yet: open a prompt in the same window.
- Idle with output: per `dsh-bridge-session-default-visit-action' -- by default
  the prompt takes this window (the one the launcher occupied)
  and the DSH-View goes to another window, else below the prompt,
  selecting the prompt.

If the target session is archived, inform the user and do nothing else;
the user must manually unarchive the session first."
  (interactive
   (list (dsh-bridge--session-for-command "Visit session")))
  (if (null session-id)
      (message "No session to visit.")
    (let ((session (dsh-bridge--session-for-id session-id)))
      (cond
       ((eq (alist-get 'archived session) t)
	(message "Session \"%s\" is archived; unarchive it first."
		 (dsh-bridge--session-label session-id nil nil t)))
       ((or (assoc session-id dsh-bridge--pending-questions)
	    (assoc session-id dsh-bridge--pending-approvals))
	;; The session is named here, so the answerer acts on it even when
	;; the dispatch came from the dispatcher.
	(dsh-bridge--answer-session session-id))
       (t
	(dsh-bridge--ensure-session-live session)
	(let* ((alist (dsh-bridge--session-turns session-id))
	       (turns-pair (and alist (assq 'turns alist)))
	       (turns (cdr-safe turns-pair))
	       (running (eq (alist-get 'running alist) t)))
	  (cond
	   ((null alist)) ; the request already echoed the error
	   ((or running
		(dsh-bridge--view-turn-open-p (car-safe turns)))
	    (dsh-bridge--show-session-view
	     (dsh-bridge--view-for-session session-id alist)))
	   ((null turns)
	    (pop-to-buffer-same-window (dsh-bridge--prompt-buffer session-id)))
	   ((eq dsh-bridge-session-default-visit-action 'prompt)
	    (pop-to-buffer-same-window (dsh-bridge--prompt-buffer session-id)))
	   ((eq dsh-bridge-session-default-visit-action 'view)
	    (dsh-bridge--show-session-view
	     (dsh-bridge--view-for-session session-id alist)))
	   (t
	    ;; `both': the prompt takes this window -- the one the
	    ;; launcher occupied -- while the view goes to another window,
	    ;; else below the prompt (see
	    ;; `dsh-bridge-visit-both-display-action').
	    (let ((view (dsh-bridge--view-for-session session-id alist))
		  (prompt-display (alist-get 'prompt
					     dsh-bridge-visit-both-display-action))
		  (view-display (alist-get 'view
					   dsh-bridge-visit-both-display-action)))
	      (pop-to-buffer (dsh-bridge--prompt-buffer session-id) prompt-display)
	      (display-buffer view view-display)
	      (with-current-buffer view
		(goto-char (point-max))))))))))))

(defun dsh-bridge-pin-target-at-point ()
  "Pin the session at point as the bridge's target.
A saved (cold) session binds directly rather than being resumed: the pin
is a display-and-target choice, and the host resumes the session when a
later request actually acts on it."
  (interactive)
  (let ((id (dsh-bridge--session-at-point)))
    (if id
	(dsh-bridge-pin-target id)
      (message "No session at point."))))

(defun dsh-bridge-peek-session (&optional dedicated)
  "In a DSH-Sessions buffer, view the session under point in a DSH-View buffer.
With a prefix argument, use a dedicated session-named view for the row."
  (interactive "P")
  (let ((id (dsh-bridge--session-at-point)))
    (if id
	(dsh-bridge-fetch id t dedicated)
      (message "No session at point."))))

(defun dsh-bridge-toggle-archived-sessions ()
  "Toggle whether archived sessions are shown in the session list.
Archived sessions are hidden by default (the web UI's behavior); this shows or
hides them for the current buffer only."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-sessions-mode)
    (user-error "Not in a DSH-Sessions buffer"))
  (setq dsh-bridge--sessions-archived-p (not dsh-bridge--sessions-archived-p))
  (dsh-bridge--list-sessions-in-buffer)
  (message (if dsh-bridge--sessions-archived-p
	       "Showing archived sessions."
	     "Hiding archived sessions.")))

;; FIXME: this could be turned into a general-purpose command.
(defun dsh-bridge-rename-session ()
  "Rename the session at point in a DSH-Sessions buffer.
Prompt for the new title (defaulting to the current title), and post a
request to the DSH bridge to rename the session.  A cold session is
resumed first."
  (interactive)
  (let ((id (dsh-bridge--session-at-point)))
    (if (null id)
	(message "No session at point.")
      (let* ((session (dsh-bridge--session-for-id id))
	     (current (or (alist-get 'title session) ""))
	     (title (dsh-bridge--read-nonempty "Rename session to" current))
	     (result (dsh-bridge--request "POST" "/sessions/rename"
					  (list (cons 'sessionId id)
						(cons 'title title))))
	     (status (car result))
	     (alist (cdr result)))
	(if (eq status 200)
	    (progn
	      (dsh-bridge--list-sessions-in-buffer)
	      (message "Session renamed."))
	  (message "dsh-bridge: %s"
		   (dsh-bridge--error-message nil status alist)))))))

(defun dsh-bridge--request-archive (id stop-activity)
  "POST /sessions/archive for session ID.
STOP-ACTIVITY non-nil asks the host to stop the session's live work instead of
refusing the archive.  Return the usual (STATUS . ALIST) request result."
  (dsh-bridge--request "POST" "/sessions/archive"
		       (append (list (cons 'sessionId id))
			       (when stop-activity
				 (list (cons 'stopActivity t))))))

(defun dsh-bridge-archive-session ()
  "Archive the DSH session under point.
Archiving works for both live and cold sessions.  A session whose work
is live is refused by the host; in that case, offer to stop the work and
archive.  Archiving is reversible with \\[dsh-bridge-unarchive-session]."
  (interactive)
  (let ((id (dsh-bridge--session-at-point)))
    (cond
     ((null id)
      (message "No session at point."))
     ((not (y-or-n-p "Archive session? "))
      (user-error "Aborted"))
     (t
      (let* ((result (dsh-bridge--request-archive id nil))
	     (status (car result))
	     (alist (cdr result)))
	;; A running session is refused by the host: offer to stop that
	;; work and archive, as the web UI does.
	(and (eq status 409)
	     (equal (alist-get 'reason alist) "WORKSPACE_ACTIVE_SESSION")
	     (y-or-n-p "Session is running.  Stop it and archive? ")
	     (setq result (dsh-bridge--request-archive id t)
		   status (car result)
		   alist (cdr result)))
	(if (eq status 200)
	    (progn
	      (dsh-bridge--list-sessions-in-buffer)
	      (message "Session archived."))
	  (message "dsh-bridge: %s"
		   (dsh-bridge--error-message nil status alist))))))))

(defun dsh-bridge-unarchive-session ()
  "Unarchive the session at point in the DSH-Sessions buffer."
  (interactive)
  (let ((id (dsh-bridge--session-at-point)))
    (if (null id)
	(message "No session at point.")
      (let* ((result (dsh-bridge--request "POST" "/sessions/unarchive"
					  (list (cons 'sessionId id))))
	     (status (car result))
	     (alist (cdr result)))
	(if (eq status 200)
	    (progn
	      (dsh-bridge--list-sessions-in-buffer)
	      (message "Session unarchived."))
	  ;; The registry drops the id without re-checking that the
	  ;; session exists, so this never reports 404; 501 means the
	  ;; installed plugin predates unarchive support.
	  (message "dsh-bridge: %s"
		   (or (dsh-bridge--error-message nil status alist)
		       (format "failed to unarchive session %s" id))))))))

(defun dsh-bridge-create-session (&optional set-title)
  "Create a new DSH session in an existing or new workspace.
Prompt for a workspace, defaulting to the workspace of the session this
command is acting on: the open dispatcher's focus, else the current
buffer's effective session (for a DSH-Sessions buffer, the session at
point).  Then create a session in it.  If the user names a workspace
that does not exist, prompt for a working directory and create a new
workspace with that name.  Return the id of the new session.

With a prefix argument, or if SET-TITLE is non-nil, read a required title
before creating the session, rather than leaving the session untitled.
This does not change the pinned target; the dispatcher's `+' key calls
this command with SET-TITLE and then pins what it created."
  (interactive "P")
  (let* ((default-session (dsh-bridge--focus-session))
	 (workspace (dsh-bridge--read-workspace
		     "Workspace for new session" default-session))
	 (title (and set-title (dsh-bridge--read-nonempty "Session title")))
	 (payload (append
		   (if (stringp workspace)
		       (list (cons 'workspaceId workspace))
		     (append (list (cons 'path (car workspace)))
			     (and (dsh-bridge--normalized-string (cdr workspace))
				  (list (cons 'workspaceTitle
					      (cdr workspace))))))
		   (and title (list (cons 'title title)))))
	 (result (dsh-bridge--request "POST" "/sessions/create" payload))
	 (status (car-safe result))
	 (alist (cdr-safe result))
	 (session-id (alist-get 'sessionId alist)))
    (unless (eq status 201)
      (error "dsh-bridge: %s"
	     (or (dsh-bridge--error-message nil status alist)
		 "session creation failed")))
    (unless session-id
      (error "dsh-bridge: session creation returned no session id"))
    ;; The cache backs the new id's label and live status, so refresh
    ;; it even when no list is on screen.  A list that is on screen
    ;; has no row for the new session until it is re-filled: fill it,
    ;; then move point to that row.
    (when-let* ((sessions-buffer (dsh-bridge--sessions-fill-live)))
      (with-current-buffer sessions-buffer
	(dsh-bridge--sessions-goto-id session-id)))
    (message "Session created.")
    session-id))

(defun dsh-bridge-rename-workspace ()
  "Rename the workspace of the session at point in the DSH-Sessions buffer.
The row's workspace id comes from the cached session; prompt for the new
title, defaulting to the current workspace title."
  (interactive)
  (let* ((id (dsh-bridge--session-at-point))
	 (session (and id (dsh-bridge--session-for-id id)))
	 (workspaceId (and session (alist-get 'workspaceId session))))
    (cond
     ((null id)
      (message "No DSH session at point."))
     ((null session)
      (user-error "dsh-bridge: no session found; buffer may be out-of-date"))
     ((null workspaceId)
      (user-error "dsh-bridge: session \"%s\" has no workspace"
	     (dsh-bridge--session-label id nil nil t)))
     (t
      (let* ((current (or (alist-get 'workspace session) ""))
	     (prompt (format "Rename workspace %s to" current))
	     (title (dsh-bridge--read-nonempty prompt current))
	     (payload `((workspaceId . ,workspaceId)
			(title . ,title)))
	     (result (dsh-bridge--request "POST" "/workspaces/rename"
					  payload))
	     (status (car result))
	     (alist (cdr result)))
	(if (eq status 200)
	    (progn
	      (dsh-bridge--list-sessions-in-buffer)
	      (message "Workspace renamed."))
	  (message "dsh-bridge: %s"
		   (dsh-bridge--error-message nil status alist))))))))

;;; Session report (DSH-Describe)

(defvar-local dsh-bridge--describe-session nil
  "The session id this DSH-Describe buffer reports, or nil.")

(defvar-keymap dsh-bridge-describe-mode-map
  :parent help-mode-map
  :doc "Keymap for `dsh-bridge-describe-mode'."
  "f" #'dsh-bridge--describe-open-view
  "o" #'dsh-bridge--describe-open-prompt
  "D" #'revert-buffer)

;; Defined after the mode's menu (from-menu items resolve the menu bindings
;; at load time); declare it for the byte-compiler.
(defvar dsh-bridge--describe-tool-bar-map)

(define-derived-mode dsh-bridge-describe-mode help-mode "DSH-Describe"
  "Major mode for the read-only DSH session report.
\\{dsh-bridge-describe-mode}"
  (setq-local tool-bar-map dsh-bridge--describe-tool-bar-map))

(easy-menu-define dsh-bridge-describe-menu dsh-bridge-describe-mode-map
  "Menu bar menu for the DSH-Describe buffer."
  `("DSH Bridge"
    ["Open Prompt Buffer" dsh-bridge--describe-open-prompt
     :enable dsh-bridge--describe-session
     :help "Open a DSH-Prompt buffer for the described session"]
    ["Latest Turn" dsh-bridge--describe-open-view
     :enable dsh-bridge--describe-session
     :help "Fetch the described session's latest turn into DSH-View"]
    ,@dsh-bridge--plan-goal-menu
    "---"
    ["Refresh Report" revert-buffer
     :help "Re-fetch the session report"]
    ["List Sessions" dsh-bridge-list-sessions
     :help "Browse DSH sessions"]
    "---"
    ["Quit Window" quit-window
     :help "Dismiss this buffer"]))

;; Placed after the menu: `tool-bar-local-item-from-menu' resolves the menu
;; bindings at load time.
(defvar dsh-bridge--describe-tool-bar-map
  (let ((map (make-sparse-keymap)))
    (tool-bar-local-item-from-menu 'dsh-bridge--describe-open-view "show" map
				   dsh-bridge-describe-mode-map :vert-only t)
    (tool-bar-local-item-from-menu 'dsh-bridge--describe-open-prompt
				   "mail/compose" map
				   dsh-bridge-describe-mode-map :vert-only t)
    (define-key-after map [separator-1] menu-bar-separator)
    (tool-bar-local-item-from-menu 'revert-buffer "refresh" map
				   dsh-bridge-describe-mode-map :vert-only t)
    (define-key-after map [separator-2] menu-bar-separator)
    (tool-bar-local-item "close" #'quit-window 'quit-window map
			 :vert-only t :help "Quit window")
    map)
  "Tool bar for DSH-Describe buffers.")

(define-button-type 'dsh-bridge-describe-session-xref
  :supertype 'help-xref
  'help-function #'dsh-bridge-describe-session
  'help-echo "mouse-1/RET: describe this session")

(defun dsh-bridge--format-number (n)
  "Format number N with comma thousands separators; non-numbers -> \"—\"."
  (if (not (numberp n)) "—"
    (let* ((negative (< n 0))
	   (digits (number-to-string (abs (truncate n))))
	   (length (length digits))
	   (result ""))
      (dotimes (index length)
	(setq result (concat (substring digits (- length index 1) (- length index))
			     (if (and (> index 0) (= 0 (% index 3))) "," "")
			     result)))
      (concat (if negative "-" "") result))))

(defun dsh-bridge--format-duration (ms &optional style)
  "Format millisecond duration MS.
STYLE `precise' (the default) is the report's static form: \"450ms\",
\"12.3s\", \"2m 13.4s\", or \"1h 35m\".	 STYLE `compact' is the live
run clock's: \"9s\", \"2m 5s\", or \"1h 2m 3s\".  Both glue a unit
letter to its number and separate components with a space.  A
non-number renders as \"—\"; a negative duration counts as zero."
  (if (not (numberp ms)) "—"
    (let* ((ms (max 0 ms))
	   (seconds (/ ms 1000.0))
	   ;; Round to the precision a band displays before choosing
	   ;; it, so a value that rounds up across a unit boundary
	   ;; (59.999s) is shown as "1m 00.0s", not "60.0s".
	   (rounded (/ (round (* 10 seconds)) 10.0)))
      (if (eq style 'compact)
	  (let* ((secs (floor seconds))
		 (hours (floor (/ secs 3600)))
		 (minutes (floor (/ (% secs 3600) 60)))
		 (rest (% secs 60)))
	    (cond ((> hours 0) (format "%dh %dm %ds" hours minutes rest))
		  ((> minutes 0) (format "%dm %ds" minutes rest))
		  (t (format "%ds" rest))))
	(cond
	 ;; The ms band keeps its own boundary; clamping stops a
	 ;; value like 999.6 from printing "1000ms" inside it.
	 ((< ms 1000) (format "%.0fms" (min ms 999.0)))
	 ((< rounded 60) (format "%.1fs" rounded))
	 ((< rounded 3600)
	  (format "%dm %04.1fs" (floor (/ rounded 60))
		  (- rounded (* 60 (floor (/ rounded 60))))))
	 (t (let ((hours (floor (/ rounded 3600))))
	      ;; `rounded' is a float, so take the remainder by
	      ;; subtraction: `%' rejects a float operand.
	      (format "%dh %dm" hours
		      (floor (/ (- rounded (* hours 3600)) 60))))))))))

(defun dsh-bridge--format-time (ms)
  "Format ms-epoch MS as an absolute time plus its relative age; nil -> \"—\"."
  (if (numberp ms)
      (concat (format-time-string "%Y-%m-%d %H:%M:%S" (/ ms 1000))
	      " (" (dsh-bridge--relative-age ms) ")")
    "—"))

(defun dsh-bridge--describe-section (title)
  "Insert a page separator and TITLE as a section heading.
The form feed makes `help-mode''s `n'/`p' walk the report's sections, and
its line is the single blank line between sections; the zero-width
`display' property keeps the `^L' glyph from showing."
  (unless (= (point) (point-min))
    (insert (propertize "\f" 'display "") "\n"))
  (dsh-bridge--insert title 'dsh-bridge-describe-heading-face t))

(defun dsh-bridge--describe-label (label)
  "Insert an aligned row header LABEL for a DSH-Describe buffer."
  (dsh-bridge--insert (format "	 %-16s " label)
		      'dsh-bridge-describe-label-face))

(defun dsh-bridge--describe-model-label (report)
  "The model display line for REPORT, or nil when no selection is known."
  (let* ((model (alist-get 'model report))
	 (name (dsh-bridge--normalized-string (alist-get 'modelName report)))
	 (provider (dsh-bridge--normalized-string (alist-get 'provider model)))
	 (id (dsh-bridge--normalized-string (alist-get 'model model)))
	 (effort (dsh-bridge--normalized-string (alist-get 'reasoningEffort model))))
    (when (or name provider id)
      (concat (or name (if (and provider id) (format "%s/%s" provider id)
			 (or provider id)))
	      (and effort (format " (%s)" effort))))))

(defun dsh-bridge--describe-plan-label (report)
  "Return REPORT's Plan mode row value, or an em dash when it is missing.
The state is `on'/`off', with a `(queued off)'/`(queued on)'/
`(change queued)' suffix when a change is pending."
  (let ((plan (alist-get 'plan report))
	(missing (alist-get 'missing report)))
    (if (or (member "plan" missing) (not (consp plan)))
	"—"
      (let ((active (eq (alist-get 'active plan) t))
	    (pending-pair (assq 'pending plan))
	    (queued (eq (alist-get 'queued plan) t)))
	(concat (if active "on" "off")
		(cond
		 ((and pending-pair
		       (dsh-bridge--json-false-p (cdr pending-pair)))
		  " (queued off)")
		 (pending-pair " (queued on)")
		 (queued " (change queued)")
		 (t "")))))))

(defun dsh-bridge--describe-stats (stats)
  "Insert the Stats section from STATS, the report's `stats' alist."
  (dsh-bridge--describe-section "Stats")
  ;; Turns/steps
  (dsh-bridge--describe-label "Turns / steps")
  (insert (dsh-bridge--format-number (alist-get 'turns stats)) "/"
	  (dsh-bridge--format-number (alist-get 'steps stats)) "\n")
  ;; LLM time amd tool time
  (dsh-bridge--describe-label "LLM time")
  (insert (dsh-bridge--format-duration (alist-get 'llmMs stats)) "\n")
  (dsh-bridge--describe-label "Tool time")
  (insert (dsh-bridge--format-duration (alist-get 'toolMs stats)) "\n")
  ;; Time to first token (or its average)
  (dsh-bridge--describe-label "First token")
  (let* ((ttft (alist-get 'ttftMs stats))
	 (ttft-steps (alist-get 'ttftSteps stats)))
    (if (and (numberp ttft) (numberp ttft-steps) (> ttft-steps 0))
	(insert (dsh-bridge--format-duration (/ ttft (float ttft-steps)))
		" avg over "
		(dsh-bridge--format-number ttft-steps)
		" steps\n")
      (insert (dsh-bridge--format-duration ttft) "\n")))
  ;; Token decode stats
  (dsh-bridge--describe-label "Decode")
  (let ((decode-ms (alist-get 'decodeMs stats))
	(decode-tokens (alist-get 'decodeTokens stats)))
    (insert (dsh-bridge--format-duration decode-ms))
    (when (numberp decode-tokens)
      (insert " · " (dsh-bridge--format-number decode-tokens) " tokens"))
    (when (and (numberp decode-tokens) (numberp decode-ms) (> decode-ms 0))
      (insert (format " · %.1f tok/s"
		      (/ decode-tokens (/ decode-ms 1000.0))))))
  (insert "\n"))

(defun dsh-bridge--describe-tokens (tokens)
  "Insert the Tokens section from TOKENS, the report's `tokens' alist."
  (dsh-bridge--describe-section "Tokens")
  (let ((uncached (alist-get 'uncachedInputTokens tokens))
	(nout (alist-get 'outputTokens tokens))
	(cache-read (alist-get 'cacheReadTokens tokens))
	(cache-write (alist-get 'cacheWriteTokens tokens)))
    (dsh-bridge--describe-label "Input (uncached)")
    (insert (dsh-bridge--format-number uncached) "\n")
    (dsh-bridge--describe-label "Output")
    (insert (dsh-bridge--format-number nout) "\n")
    (dsh-bridge--describe-label "Cache read")
    (insert (dsh-bridge--format-number cache-read) "\n")
    (dsh-bridge--describe-label "Cache write")
    (insert (dsh-bridge--format-number cache-write) "\n")
    (dsh-bridge--describe-label "Cache hit")
    ;; Guard the denominator: `(/ x 0)' yields inf/nan rather than an
    ;; error, so a zero total must fall back to the em dash.
    (let ((total (and (numberp cache-read) (numberp uncached)
		      (+ uncached cache-read))))
      (insert (if (and total (> total 0))
		  (format "%.1f%%\n" (/ (* 100.0 cache-read) total))
		"—\n")))))

(defun dsh-bridge--describe-context (context breakdown)
  "Insert the Context section.
CONTEXT is the report's `context' alist and BREAKDOWN its `breakdown'
alist, or nil when the host reported none."
  (dsh-bridge--describe-section "Context")
  (let ((next (or (alist-get 'projectedTokens context)
		  (alist-get 'pressureTokens context)))
	(window (alist-get 'contextWindow context)))
    (dsh-bridge--describe-label "Next request")
    (if (not (numberp next))
	(insert "—")
      (insert (dsh-bridge--format-number next))
      (if (numberp window)
	  (insert " / " (dsh-bridge--format-number window)))
      (when (and (numberp window) (> window 0))
	(insert (format " (%.1f%%)" (/ (* 100.0 next) window)))))
    (insert "\n"))
  (dsh-bridge--describe-label "Last request")
  (insert (dsh-bridge--format-number (alist-get 'pressureTokens context))
	  "\n")
  (when breakdown
    (dsh-bridge--describe-label "Breakdown")
    (let ((system (alist-get 'systemTokens breakdown))
	  (tools  (alist-get 'toolsTokens breakdown))
	  (messages (alist-get 'messageTokens breakdown)))
      (insert "system " (dsh-bridge--format-number system)
	      " · tools " (dsh-bridge--format-number tools)
	      " · messages " (dsh-bridge--format-number messages)))))

(defun dsh-bridge--describe-goal (goal)
  "Insert the Goal section for GOAL, the report's `goal' alist."
  (dsh-bridge--describe-section "Goal")
  (let* ((snapshot (alist-get 'goal goal))
	 (phase (dsh-bridge--normalized-string (alist-get 'phase snapshot)))
	 (blocked (alist-get 'blockedReason snapshot))
	 (activation (dsh-bridge--normalized-string (alist-get 'activation goal))))
    (dsh-bridge--describe-label "Objective")
    (let ((objective (dsh-bridge--normalized-string
		      (alist-get 'objective snapshot))))
      (if objective
	  (dsh-bridge--insert objective 'dsh-bridge-goal-face t)
	(insert "—\n")))
    (dsh-bridge--describe-label "Phase")
    (insert (or phase "—") "\n")
    (dsh-bridge--describe-label "Rounds")
    (let ((started (alist-get 'roundsStarted goal))
	  (max-rounds (alist-get 'maxGoalRounds snapshot)))
      (insert (dsh-bridge--format-number started) "/"
	      (dsh-bridge--format-number max-rounds) "\n"))
    (when (consp blocked)
      (dsh-bridge--describe-label "Blocked")
      (let ((code (alist-get 'code blocked))
	    (msg (alist-get 'message blocked)))
	(insert (or (dsh-bridge--normalized-string code) "?")
		": "
		(or (dsh-bridge--normalized-string msg) "?")
		"\n")))
    (when (member activation '("armed" "disarmed"))
      (dsh-bridge--describe-label "Armed")
      (insert activation "\n"))
    (dsh-bridge--describe-label "Created")
    (insert (dsh-bridge--format-time (alist-get 'createdAt goal)) "\n")
    (dsh-bridge--describe-label "Updated")
    (insert (dsh-bridge--format-time (alist-get 'updatedAt goal)) "\n")))

(defun dsh-bridge--describe-insert (id session status alist)
  "Insert the report body for session ID (nil when unknown).
SESSION is the cached session row or nil; STATUS and ALIST are the
`/session' response.  A non-200 STATUS renders the cached facts plus the
failure reason, never a fake zero."
  (let ((report (and (eq status 200) (listp alist) alist)))
    ;; Header
    (dsh-bridge--insert
     (format "DSH session %s"
	     (or (dsh-bridge--normalized-string (alist-get 'title report))
		 (dsh-bridge--normalized-string (alist-get 'title session))
		 "[Untitled Session]"))
     'dsh-bridge-describe-heading-face)
    (insert "\n\n")
    (unless report
      (let ((failure (or (dsh-bridge--error-message nil status alist)
			 "request failed or timed out")))
	(dsh-bridge--insert (format "  Report unavailable: %s\n" failure)
			    'error)))
    ;; Session ID and state
    (dsh-bridge--describe-label "Id")
    (insert (or id "(unknown)") "\n")
    (dsh-bridge--describe-label "State")
    (let ((live (if report
		    (eq (alist-get 'live report) t)
		  (and session (alist-get 'live session))))
	  (running (and report (eq (alist-get 'running report) t))))
      (insert (if live "live" "saved")
	      (if running " · running\n" "\n")))
    ;; Creation, prompt, and last-active time
    (dsh-bridge--describe-label "Created")
    (let ((created (or (alist-get 'createdAt report)
		       (alist-get 'createdAt session))))
      (insert (dsh-bridge--format-time created) "\n"))
    (dsh-bridge--describe-label "Last prompt")
    (insert (dsh-bridge--format-time (alist-get 'lastPromptAt report))
	    "\n")
    (dsh-bridge--describe-label "Last active")
    (insert (dsh-bridge--format-time (or (alist-get 'lastActive report)
					 (alist-get 'lastActive session)))
	    "\n")
    ;; Working directory and workspace
    (let ((cwd (or (alist-get 'cwd report)
		   (alist-get 'cwd session)))
	  (workspace (alist-get 'workspace report)))
      (dsh-bridge--describe-label "Directory")
      (setq cwd (dsh-bridge--normalized-string cwd))
      (if cwd
	  (insert-text-button cwd
			      'path cwd
			      'action #'dsh-bridge--button-visit
			      'follow-link t)
	(insert "—"))
      (insert "\n")
      (dsh-bridge--describe-label "Workspace")
      (insert (or (dsh-bridge--normalized-string workspace) "—") "\n"))
    ;; Preset, model, permissions
    (dsh-bridge--describe-label "Preset")
    (insert (or (dsh-bridge--normalized-string (alist-get 'agentPreset report))
		"—")
	    "\n")
    (dsh-bridge--describe-label "Model")
    (insert (or (dsh-bridge--describe-model-label report) "(default)"))
    (insert "\n")
    (dsh-bridge--describe-label "Permissions")
    (let* ((permissions (alist-get 'permissions report))
	   (current	(dsh-bridge--normalized-string
			 (alist-get 'currentValue permissions)))
	   (options	(alist-get 'options permissions))
	   match)
      (if (null current)
	  (insert "—")
	(setq match (seq-find (lambda (opt)
				(equal (alist-get 'value opt) current))
			      options))
	(insert (or (dsh-bridge--normalized-string (alist-get 'name match))
		    current "—"))))
    (insert "\n")
    ;; Parent session
    (when-let* ((parent (dsh-bridge--normalized-string
			 (alist-get 'parentSession report))))
      (dsh-bridge--describe-label "Forked from")
      (help-insert-xref-button parent 'dsh-bridge-describe-session-xref
			       parent))
    (when (eq (alist-get 'isSeeded report) t)
      (dsh-bridge--describe-label "Seeded")
      (insert "yes\n"))
    ;; Plan and goal mode indicators
    (let ((goal (alist-get 'goal report)))
      (dsh-bridge--describe-label "Plan mode")
      (insert (dsh-bridge--describe-plan-label report))
      (insert "\n")
      (when goal
	(dsh-bridge--describe-goal goal)))
    ;; Other sections
    (let ((stats   (alist-get 'stats report))
	  (tokens  (alist-get 'tokens report))
	  (context (alist-get 'context report))
	  (breakdown (alist-get 'breakdown report)))
      (when stats	(dsh-bridge--describe-stats stats))
      (when tokens	(dsh-bridge--describe-tokens tokens))
      (when context (dsh-bridge--describe-context context breakdown)))))

(defun dsh-bridge--describe-open-prompt ()
  "Open the DSH-Prompt buffer for the described session."
  (interactive)
  (let ((id dsh-bridge--describe-session))
    (if id
	(pop-to-buffer (dsh-bridge--prompt-buffer id)
		       dsh-bridge-prompt-display-action)
      (message "No DSH session for this buffer."))))

(defun dsh-bridge--describe-open-view ()
  "Fetch the described session's latest turn into a DSH-View buffer."
  (interactive)
  (let ((id dsh-bridge--describe-session))
    (if id
	(dsh-bridge-fetch id)
      (message "No DSH session for this buffer."))))

(defun dsh-bridge-describe-session-at-mouse (event)
  "Describe the session named by the clicked header-line label in EVENT."
  (interactive "e")
  ;; A header-line click's position names no buffer point (`posn-point' is
  ;; nil there); the id travels on the clicked string.
  (let* ((position (event-start event))
	 (string-pos (and position (posn-string position)))
	 (id (and string-pos
		  (get-text-property (cdr string-pos)
				     'dsh-bridge-session-id
				     (car string-pos)))))
    (if id (dsh-bridge-describe-session id))))

(defun dsh-bridge-describe-session (&optional session-id)
  "Show a read-only report for SESSION-ID.
Interactively, use the dispatcher's focus when its menu is open, else
the current buffer's effective session.  With a prefix argument, choose
the session explicitly: the DSH-Sessions row at point when there is one,
else prompt for a session id."
  (interactive
   (list (dsh-bridge--session-for-command "Describe session")))
  (let* ((result (let ((dsh-bridge-timeout dsh-bridge-describe-timeout))
		   (dsh-bridge--request "GET" (dsh-bridge--path "/session" session-id) nil)))
	 (status (car result))
	 (alist (cdr result))
	 (report (and (eq status 200) (listp alist) alist))
	 (id (or (and report (dsh-bridge--normalized-string (alist-get 'sessionId report)))
		 session-id))
	 (session (and id (dsh-bridge--session-for-id id)))
	 (buffer (get-buffer-create dsh-bridge-describe-buffer-name))
	 (here (eq (current-buffer) buffer)))
    ;; The report's plan/goal sections are the same ones fetched
    ;; through `dsh-bridge--plan-goal-refresh', so seed the caches.
    (when (and report id)
      (dsh-bridge--plan-goal-store id report))
    (with-current-buffer buffer
      (unless (derived-mode-p 'help-mode)
	(dsh-bridge-describe-mode))
      ;; `help-buffer' returns THIS buffer only when
      ;; `help-xref-following' is non-nil AND the buffer is already
      ;; help-mode-derived, and `help-setup-xref' must run before
      ;; `erase-buffer' as it records point for the [back] button.
      (let ((inhibit-read-only t)
	    (help-xref-following t))
	(help-setup-xref (list #'dsh-bridge-describe-session id)
			 (called-interactively-p 'interactive))
	(erase-buffer)
	(setq-local dsh-bridge--describe-session id)
	(dsh-bridge--describe-insert id session status alist)
	(help-make-xrefs (current-buffer)))
      (goto-char (point-min)))
    (unless here
      (pop-to-buffer buffer))))

(defun dsh-bridge--sessions-goto-id (id)
  "Move point to the DSH-Sessions row for session ID, when it is present.
Return point, or nil when no row carries ID.  The buffer must already be
printed."
  (when id
    (goto-char (point-min))
    (catch 'found
      (while (not (eobp))
	(when (equal (tabulated-list-get-id) id)
	  (throw 'found (point)))
	(forward-line 1)))))

(defun dsh-bridge--sessions-fill (sessions)
  "Display the visible SESSIONS in the current DSH-Sessions buffer.
Signal an error when the current buffer is not a DSH-Sessions buffer."
  ;; `tabulated-list-print' writes into any buffer whatever its major mode,
  ;; so without this check a same-named buffer would be overwritten.
  (let* ((id (dsh-bridge--session-at-point))
	 (oldpoint (and id (point))))
    (setq tabulated-list-format (dsh-bridge--sessions-format))
    (setq tabulated-list-sort-key '("Age" . t))
    (setq tabulated-list-entries
	  (mapcar #'dsh-bridge--session-entry
		  (seq-filter #'dsh-bridge--session-visible-p sessions)))
    (tabulated-list-init-header)
    ;; The REMEMBER-POS arg for `tabulated-list-print' keeps point on
    ;; the same session across the reprint, but this fails if the
    ;; session is no longer listed (e.g., archived while archived
    ;; sessions are hidden).  In that case, reset point manually.
    (tabulated-list-print t)
    (when (and id (not (equal (tabulated-list-get-id) id)))
      (goto-char oldpoint))))

(defun dsh-bridge--sessions-fill-live ()
  "Fetch the session roster and fill the open DSH-Sessions buffer, if any.
Return the buffer if it was filled, else nil; the fetch happens either way."
  (let ((fetch (dsh-bridge--fetch-sessions)))
    (when (eq (car fetch) 200)
      ;; Don't use `dsh-bridge--sessions-buffer' here, since the mode
      ;; guard is handled by `dsh-bridge--sessions-fill'.
      (let ((buffer (get-buffer dsh-bridge-sessions-buffer-name)))
	(when (buffer-live-p buffer)
	  (with-current-buffer buffer
	    (dsh-bridge--sessions-fill (cdr fetch)))
	  buffer)))))

(defun dsh-bridge--list-sessions-in-buffer (&rest _)
  "Populate the current DSH-Sessions buffer from a fresh roster fetch.
Signal an error when the current buffer is not a DSH-Sessions buffer.  If
the fetch fails, leave the buffer untouched."
  (unless (derived-mode-p 'dsh-bridge-sessions-mode)
    (error "Not in a DSH-Sessions buffer"))
  (let ((fetch (dsh-bridge--fetch-sessions)))
    (when (eq (car fetch) 200)
      (dsh-bridge--sessions-fill (cdr fetch)))))

(defun dsh-bridge--refresh-sessions-buffer ()
  "Re-render the DSH-Sessions buffer if it is live.
Do nothing when there is no such buffer."
  ;; As in `dsh-bridge--sessions-fill-live', the mode guard belongs to
  ;; `dsh-bridge--list-sessions-in-buffer', which refuses a foreign buffer.
  (let ((buffer (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
	(dsh-bridge--list-sessions-in-buffer)))))

(defun dsh-bridge--sessions-format ()
  "The `tabulated-list-format' for the sessions buffer.
The status column is two columns wide under the `emoji' indicator: emoji
glyphs are double-width, and in a one-column cell `tabulated-list-print-col'
would cover the glyph with an ellipsis `display' property."
  (let ((format (vector (list "*" 1 t)
			(list "?" (if (eq dsh-bridge-status-indicator 'emoji) 2 1) t)
			(list "Session" dsh-bridge--label-display-cap t)
			(list "Age" 8 'dsh-bridge--age-sorter)
			(list "Workspace" 0 t))))
    (if dsh-bridge-show-session-ids
	(vconcat format [("Id" 40 t)])
      format)))

(defun dsh-bridge--refresh-status-display ()
  "Re-render the session status indicators in all open DSH Bridge buffers.
This function reads the sessions cache, without fetching from the host."
  (force-mode-line-update t)
  (when-let* ((buffer (dsh-bridge--sessions-buffer)))
    (with-current-buffer buffer
      ;; The status column's width depends on the indicator style, so the
      ;; format (and its rendered header) must be recomputed too.
      (setq tabulated-list-format (dsh-bridge--sessions-format))
      (tabulated-list-init-header)
      (setq tabulated-list-entries
	    (mapcar #'dsh-bridge--session-entry
		    (seq-filter #'dsh-bridge--session-visible-p
				dsh-bridge--sessions-cache)))
      (tabulated-list-print t))))

;;; Turn events and status re-rendering

(defun dsh-bridge--status-event-render (session-id)
  "Re-render all buffers showing the DSH Bridge session SESSION-ID."
  (dolist (buf (dsh-bridge--session-views session-id))
    (with-current-buffer buf
      (setq header-line-format dsh-bridge--view-header-line-format)))
  (dsh-bridge--view-ticker-ensure)
  ;; The DSH-Prompt header is a shared `(:eval)' form, so it has to be
  ;; refreshed via a global `force-mode-line-update'.
  (force-mode-line-update t)
  (when-let* ((buffer (dsh-bridge--sessions-buffer)))
    (with-current-buffer buffer
      (dsh-bridge--status-reprint-row session-id))))

(defun dsh-bridge--status-reprint-row (session-id)
  "Reprint the DSH-Sessions row corresponding to SESSION-ID.
This update uses local session data, without fetching from the host."
  (when-let* ((session (dsh-bridge--session-for-id session-id))
	      (idx (seq-position tabulated-list-entries session-id
				 (lambda (entry id)
				   (equal (car entry) id)))))
    (setf (nth idx tabulated-list-entries)
	  (dsh-bridge--session-entry session))
    (tabulated-list-print t)))

(defun dsh-bridge--view-browsing-p (&optional buffer)
  "Whether BUFFER is a DSH-View buffer that is browsing the turn history.
If BUFFER is omitted or nil, it defaults to the current buffer."
  (let ((buf (or buffer (current-buffer))))
    (and (buffer-live-p buf)
	 (with-current-buffer buf
	   (and (derived-mode-p 'dsh-bridge-view-mode)
		dsh-bridge--view-browsing)))))

(defun dsh-bridge--turn-complete-text (session-id reason failure)
  "Return a display-ready one-line description of the ended turn.
SESSION-ID names the session; REASON is the host's completion reason
string; FAILURE is the frame's sanitized failure alist `(code . message)',
or nil.  The result names the session's label and describes the outcome,
e.g. session \"Docs\" completed.

This is shared by the echo-area notice and by the MESSAGE argument of
`dsh-bridge-turn-complete-functions'."
  (format "session \"%s\" %s"
	  (dsh-bridge--session-label session-id nil nil t)
	  (pcase reason
	    ("completed" "completed")
	    ("aborted" "aborted")
	    ("blocked" "blocked")
	    ("error"
	     (if failure
		 (format "failed \u2014 %s"
			 (dsh-bridge--failure-text failure))
	       "failed"))
	    ("max-tokens" "stopped at token limit")
	    (_ "ended"))))

(defun dsh-bridge--turn-complete-notify (session-id reason text)
  "Run `dsh-bridge-turn-complete-functions' for an ended turn.
SESSION-ID, REASON and TEXT are the hook's three arguments; see
`dsh-bridge-turn-complete-functions'.  This function is called from a
timer by `dsh-bridge--turn-complete-act', so that a hook function may
make a synchronous bridge request without re-entering the notification
listener's process filter."
  (run-hook-with-args 'dsh-bridge-turn-complete-functions
		      session-id reason text))

(defun dsh-bridge--turn-complete-act (session-id reason &optional turn failure)
  "Update cache and inform the user after a turn ends.
SESSION-ID is the session id for the ended session, REASON is a string
describing how/why it ended, TURN, when non-nil, is the ended turn's
number from the frame, and FAILURE, when non-nil, is the frame's sanitized
failure alist `(code . message)'.

This function runs the actions prescribed by `dsh-bridge-turn-complete',
then emits a message if `dsh-bridge-turn-boundary-echo' is non-nil and no
visible window is showing SESSION-ID's DSH-View (the view itself shows the
boundary; see `dsh-bridge--view-displayed-p').  It also schedules
`dsh-bridge-turn-complete-functions' from a timer, outside the
notification filter.

The refetch runs whenever a view shows SESSION-ID, browsing or not:
`dsh-bridge--turn-complete-refetch' leaves a browse on an untouched turn
alone, but refreshes one parked on the turn that just ended, whose
terminal marker is now stale.  Only a session no view shows falls back to
the cache-only refresh."
  (if (and (eq dsh-bridge-turn-complete 'refetch)
	   (dsh-bridge--session-view session-id))
      (run-at-time 0 nil #'dsh-bridge--turn-complete-refetch
		   session-id reason turn failure)
    (run-at-time 0 nil #'dsh-bridge--view-turns-cache-refresh session-id))
  (let ((text (dsh-bridge--turn-complete-text session-id reason failure)))
    (run-at-time 0 nil #'dsh-bridge--turn-complete-notify
		 session-id reason text)
    (when (and dsh-bridge-turn-boundary-echo
	       (not (dsh-bridge--view-displayed-p session-id)))
      (message "dsh-bridge: %s" text))))

(defun dsh-bridge--view-blocked-fill (session-id &optional turn)
  "Render SESSION-ID's rejected (`blocked') turn as a terminal note.
TURN is the rejected turn number, defaulting to the current view's
displayed turn.  Keep that number as the display anchor after the reset,
so history navigation starts from the rejected turn rather than from an
empty view."
  (let ((rejected (or turn dsh-bridge--view-turn)))
    (dsh-bridge--view-fill-suffix-only session-id 'blocked)
    (setq-local dsh-bridge--view-turn rejected)
    ;; `view-fill' ensured the ticker before the display anchor existed; ask
    ;; again in case the cached record for this turn is still marked open.
    (dsh-bridge--view-ticker-ensure)))

(defun dsh-bridge--turn-complete-refetch (session-id &optional reason ended-turn failure)
  "Refill DSH-View buffers showing SESSION-ID's completed turn.
This function fetches the turn data from the host and updates any
DSH-View buffer following the turn, without popping to the buffer.
REASON, ENDED-TURN and FAILURE are the completed turn's facts from the
frame.

The update clears the DSH-View buffer's \"(continuing...)\" tag,
preserving point.  A buffer showing an earlier turn is left alone."
  ;; Sample `dsh-bridge--status-revision' before the request.
  (pcase-let* ((revisions dsh-bridge--status-revision)
	       (`(,status ,body ,http-status)
		(dsh-bridge--http "GET"
				  (dsh-bridge--path "/turns" session-id) nil)))
    (let* ((alist (dsh-bridge--parse-json-body body))
	   (err (dsh-bridge--error-message status http-status alist)))
      (if err
	  (when (eq http-status 404)
	    ;; Forget SESSION-ID's tracked status.
	    (setq dsh-bridge--session-status
		  (assoc-delete-all session-id dsh-bridge--session-status)))
	(let* ((shown-id (or (alist-get 'sessionId alist) session-id))
	       (turns-pair (assq 'turns alist))
	       (turns (cdr turns-pair))
	       (views (dsh-bridge--session-views shown-id))
	       (newest (car-safe turns))
	       (turn (alist-get 'turn newest))
	       (running-pair (assq 'running alist)))
	  ;; An empty `turns' list (no turns, e.g. after compaction)
	  ;; replaces the stale cache entry, and the response's
	  ;; `epoch' is recorded for later incremental fetches.
	  (when turns-pair
	    (dsh-bridge--turns-cache-store shown-id turns
					   (alist-get 'epoch alist)))
	  ;; Seed the tracker only when the response carries
	  ;; `running'; JSON `false' decodes to nil, `true' to t.  A
	  ;; `turn-start' for the next turn can land while this read
	  ;; is blocked, in which case the snapshot is already stale.
	  (when running-pair
	    (dsh-bridge--status-set-if-unmoved
	     revisions shown-id
	     (if (eq (cdr running-pair) t) 'running 'idle)))
	  ;; Update DSH-View buffer(s).
	  (dolist (buf views)
	    (with-current-buffer buf
	      (cond
	       ;; For a browse parked on the turn that just ended,
	       ;; `(continuing...)' (or an awaiting note) is stale.
	       ;; Refill the displayed record, not `newest' (a queued
	       ;; prompt may already have started a newer turn), and
	       ;; restore the browse state and point.  A DSH-View
	       ;; buffer browsing an earlier turn is left alone.
	       ((dsh-bridge--view-browsing-p)
		(let ((record (and dsh-bridge--view-turn
				   (seq-find (lambda (r)
					       (equal (alist-get 'turn r)
						      dsh-bridge--view-turn))
					     turns))))
		  (when (and record
			     (not (dsh-bridge--view-turn-open-p record)))
		    (let ((pos (point)))
		      (dsh-bridge--view-fill shown-id record nil t t)
		      (setq-local dsh-bridge--view-browsing t)
		      (goto-char (min pos (point-max)))))))
	       ;; If there are already segments, continue filling.
	       ((null dsh-bridge--view-waiting)
		;; A record with nothing to draw (an activity-only turn with the
		;; toggle off and no changed files) must not blank the view.
		(when (and newest
			   (not (dsh-bridge--view-turn-renders-empty-p newest)))
		  (dsh-bridge--view-fill shown-id newest nil t t)))
	       ;; A failed turn produced no reply and never will.
	       ;; Unlike `blocked', it may have emitted no text or
	       ;; activity, so the segment/activity guard below would
	       ;; drop its empty-segment record and blank the waiting
	       ;; view.  Fill the ended turn's failure record instead.
	       ((and dsh-bridge--view-waiting
		     (or failure (equal reason "error"))
		     (numberp ended-turn))
		(let ((record (seq-find (lambda (r)
					  (equal (alist-get 'turn r) ended-turn))
					turns)))
		  (when (and record (alist-get 'failure record))
		    (dsh-bridge--view-fill shown-id record nil t t))))
	       ;; If the buffer is being prepped for a fresh turn,
	       ;; insert the new segment if it's for the awaited turn
	       ;; (or a later one).  A synthetic activity-only record
	       ;; (empty `segments') qualifies only while the activity
	       ;; toggle is on: if off, the record renders nothing,
	       ;; and filling it would blank the waiting view.
	       ((and newest
		     (numberp turn)
		     (numberp dsh-bridge--view-turn)
		     (>= turn dsh-bridge--view-turn)
		     (or (alist-get 'segments newest)
			 dsh-bridge--view-activity))
		(dsh-bridge--view-fill shown-id newest nil t t))
	       ;; A `blocked' turn produced no reply and never will.
	       ;; Explain the wait instead of leaving the placeholder.
	       ((and dsh-bridge--view-waiting
		     (equal reason "blocked")
		     (or (and (numberp ended-turn)
			      (numberp dsh-bridge--view-turn)
			      (= ended-turn dsh-bridge--view-turn))
			 (null (dsh-bridge--view-turn-index turns))))
		(dsh-bridge--view-blocked-fill shown-id ended-turn))
	       ;; Otherwise the content is not the new turn's (or
	       ;; there is none): blank the view to idle.
	       (t
		(dsh-bridge--view-fill shown-id nil nil t))))))))))

;;;###autoload
(defun dsh-bridge-list-sessions ()
  "List the DeepSeek Harness (DSH) sessions in a tabulated list buffer."
  (interactive)
  ;; Fetch before creating anything: a failed roster fetch must not leave
  ;; an empty list buffer behind (a later invocation then retries).
  (let ((fetch (dsh-bridge--fetch-sessions)))
    (if (not (eq (car fetch) 200))
	(message "dsh-bridge: failed to fetch sessions")
      (let ((buffer (get-buffer-create dsh-bridge-sessions-buffer-name)))
	(with-current-buffer buffer
	  (unless (derived-mode-p 'dsh-bridge-sessions-mode)
	    (dsh-bridge-sessions-mode))
	  (dsh-bridge--sessions-fill (cdr fetch)))
	(pop-to-buffer buffer)))))

;;; The dispatcher

;;; The dispatcher's suffixes

;; Every session verb of the open menu resolves its target through the
;; menu focus first, whether it runs from the menu or directly: the reads
;; through `dsh-bridge--focus-session', and the session-state mutators
;; through `dsh-bridge--confirmed-session', which refuses a focus that
;; was only an advisory last-active guess.

(defun dsh-bridge--dispatcher-header ()
  "Header string for the dispatcher: status plus the focus session.
This has the format \"<status> <label> (i/n)\" while unpinned, where
(i/n) is the focus's position in the cycle set (suppressed when the set
has at most one session), or \"<status> <label> [pinned]\" while a pin
locks the focus.  Provenance is never rendered: a session-state mutator
explains itself when it refuses (see the dispatcher's suffixes).

A focus that names no session renders a state line instead — \"host
unreachable\" or \"no sessions\" — never a blank line.  This runs on
every transient redisplay, so it reads the seeded roster and must not
fetch anything itself."
  (let* ((id (car dsh-bridge--focus))
	 (pinned (eq (cdr dsh-bridge--focus) 'pinned))
	 (label (and id (dsh-bridge--session-label id nil t t))))
    (cond
     ((null id)
      (if (eq dsh-bridge--dispatcher-roster 'unreachable)
	  "host unreachable"
	"no sessions"))
     (t
      (let ((status (dsh-bridge--status-glyph id)))
	;; The transient leaves point at point-min; the leading space keeps
	;; the cursor off the status glyph.  An indicator style with no glyph
	;; contributes no space at all.
	(if pinned
	    (concat (if (string-empty-p status) "" (concat " " status " "))
		    label
		    (propertize " [pinned]" 'face 'bold-italic))
	  (let* ((total (length dsh-bridge--focus-cycle))
		 (index (dsh-bridge--cycle-index id))
		 (position (and index (< 1 total)
				(format " (%d/%d)" (1+ index) total))))
	    (if (string-empty-p status)
		(concat label position)
	      (concat " " status " " label position)))))))))

(defun dsh-bridge--dispatcher-cycle (&optional backward)
  "Move the dispatcher's focus one session through its cycle set.
BACKWARD walks toward older sessions, and otherwise toward newer; the walk
wraps.  A pinned menu reports that it is locked instead of cycling."
  (cond
   ((eq (cdr dsh-bridge--focus) 'pinned)
    (message "Target session is pinned; unpin it to reselect."))
   ((< (length dsh-bridge--focus-cycle) 2)
    ;; There is nowhere to walk, but the keystroke still confirms the
    ;; displayed guess: the refusal message sends the user here.
    (when-let* ((only (car dsh-bridge--focus-cycle)))
      (unless (eq (cdr dsh-bridge--focus) 'pinned)
	(setq dsh-bridge--focus (cons only 'cycled)))))
   (t
    (let* ((total (length dsh-bridge--focus-cycle))
	   (index (or (dsh-bridge--cycle-index) 0))
	   ;; The snapshot is newest-first, so an older session sits one
	   ;; index further along, and a newer one one index back.
	   (next (if backward
		     (if (= index (1- total)) 0 (1+ index))
		   (if (zerop index) (1- total) (1- index))))
	   (to-session (nth next dsh-bridge--focus-cycle)))
      ;; Cycling is what confirms an advisory guess, even when the
      ;; walk comes back around to the same session.
      (when to-session
	(setq dsh-bridge--focus (cons to-session 'cycled)))))))

(defun dsh-bridge--dispatcher-prev ()
  "Focus the next older session in the dispatcher's cycle set."
  (interactive)
  (dsh-bridge--dispatcher-cycle t))

(defun dsh-bridge--dispatcher-next ()
  "Focus the next newer session in the dispatcher's cycle set."
  (interactive)
  (dsh-bridge--dispatcher-cycle))

(defun dsh-bridge--dispatcher-pin ()
  "Pin the dispatcher's focus session as the target.
Pinning an unconfirmed advisory guess is intentional: you pin what the
menu shows.  The focus record is re-pointed so the header shows the pin
without a re-invocation."
  (interactive)
  (let ((session (dsh-bridge--focus-session)))
    (if (null session)
	(message "No session to pin.")
      (dsh-bridge-pin-target session)
      (setq dsh-bridge--focus (cons session 'pinned)))))

(defun dsh-bridge--dispatcher-unpin ()
  "Clear the pinned target, leaving the focus on the session it named.
The tracked session stays the focus with explicit provenance: it was
user-confirmed, so the mutators may still act on it."
  (interactive)
  (dsh-bridge-unpin-target)
  (when-let* ((session (car dsh-bridge--focus)))
    ;; The user pinned that session, so it is confirmed -- but it is not
    ;; a buffer binding, and must not claim to be.
    (unless (eq (cdr dsh-bridge--focus) 'advisory)
      (setq dsh-bridge--focus (cons session 'cycled)))))

(defun dsh-bridge--dispatcher-create ()
  "Create a titled session, pin it, and re-point the focus at it."
  (interactive)
  (when-let* ((session (dsh-bridge-create-session t)))
    ;; The cycle set was snapshotted when the menu opened, so the new
    ;; session is not in it: rebuild and re-point the focus.
    (dsh-bridge-pin-target session)
    (dsh-bridge--dispatcher-cycle-init)
    (setq dsh-bridge--focus (cons session 'pinned))))

;; Define the item inspector's entry point without loading the optional
;; library.  DSH-View invokes it only for an activity line at point.
;;;###autoload
(autoload 'dsh-bridge-inspect-item "dsh-bridge-extras"
  "Inspect the DSH activity item at point." t)

;; We can't put the autoload cookie on the `transient-define-prefix'
;; form itself, as that would make `loaddefs-generate' copy that form
;; verbatim into the package's autoloads file, where it will error out
;; if `transient' isn't loaded yet.

;;;###autoload (autoload 'dsh-bridge "dsh-bridge" "Dispatch actions for the DeepSeek Harness (DSH) bridge." t)
(transient-define-prefix dsh-bridge (&optional arg)
  "Dispatch actions for the DeepSeek Harness (DSH) bridge.
This command opens a transient menu listing a set of actions.
Type the corresponding key to perform an action: r to reply (or open a
prompt buffer), f to fetch the latest turn, etc.

The first line in the transient menu is the menu's focus: the session
every key in it acts on.  It is the pinned target when one is set, else
the invoking buffer's own session, else the last-active session as an
advisory guess (shown with its position in the session cycle, which
M-p/M-n walk).  The session-state mutators (k, o, p, G, A, X) refuse an
advisory focus: the guess is not a mutation target until you confirm it
by cycling or pinning.

The menu stays open after keys that operate on the shown session.  Only
keys that open another buffer (RET, r, f, D, l), and q, leave the menu.

With a prefix argument, re-fetch the session roster before painting,
instead of trusting the cached one."
  ;; A bare `[:description ...]'  group doesn't work since Transient
  ;; Menu drops any group with empty suffix list.  We could also use
  ;; `:info' and `:info*' rows, but Emacs 29 does not support these;
  ;; revisit later.
  [:description (lambda ()
		  (concat (dsh-bridge--dispatcher-header)
			  "\n\n"
			  (propertize "Send and Receive"
				      'face 'transient-heading)))
   ("RET" dsh-bridge-visit-session
    :description "visit session")
   ("r" dsh-bridge-prompt
    :description "  open prompt buffer")
   ("f" dsh-bridge-fetch
    :description "  fetch latest turn")]
  ["Sessions"
   ("D" dsh-bridge-describe-session
    :description "describe session")
   ("t" dsh-bridge--dispatcher-pin
    :description "pin" :transient t)
   ("u" dsh-bridge--dispatcher-unpin
    :description "unpin" :transient t)
   ("k" dsh-bridge-stop-session
    :description "stop running session" :transient t)
   ("o" dsh-bridge-compact-session
    :description "compact context" :transient t)
   ("l" dsh-bridge-list-sessions
    :description "list sessions")
   ("+" dsh-bridge--dispatcher-create
    :description "create and pin session" :transient t)]
  ["Plan and Goal"
   ("p" dsh-bridge-toggle-plan-mode
    :description "toggle plan mode" :transient t)
   ("G" dsh-bridge-set-goal
    :description "set/edit goal" :transient t)
   ("A" dsh-bridge-toggle-goal
    :description "pause/resume goal" :transient t)
   ("X" dsh-bridge-clear-goal
    :description "clear goal" :transient t)]
  ["Cycle and Quit"
   ("M-p" dsh-bridge--dispatcher-prev
    :description "cycle to older session" :transient t)
   ("M-n" dsh-bridge--dispatcher-next
    :description "cycle to newer session" :transient t)
   ("q" transient-quit-one :description "  quit")]
  (interactive "P")
  (dsh-bridge--dispatcher-init arg)
  (transient-setup 'dsh-bridge))

(defun dsh-bridge--dispatcher-exit ()
  "Clear the menu-scoped dispatcher state once the dispatcher is gone.
This function runs from `transient-exit-hook'.  Note that the hook also
runs when the menu is only or replaced by a stacked transient, so keep
the state while a suspended `dsh-bridge' sits on `transient--stack'."
  (unless (seq-some (lambda (entry) (eq (car entry) 'dsh-bridge))
                    transient--stack)
    (setq dsh-bridge--focus nil
	  dsh-bridge--focus-cycle nil
	  dsh-bridge--dispatcher-roster nil)))

;; `transient-exit-hook' is the only exit notification offered by the
;; transient menu.  Registering it once at load time keeps the prefix
;; body free of side effects.
(add-hook 'transient-exit-hook #'dsh-bridge--dispatcher-exit)

;;; Menu bar (under Tools)

;; `easy-menu-define' can only install a menu as a top-level menu bar item,
;; so MAPS is nil here: the menu keymap is defined by the macro and then
;; inserted under Tools with `easy-menu-add-item'.  Unlike a bare `defvar',
;; the macro rebuilds the keymap on reload.
(easy-menu-define dsh-bridge-menu nil
  "DSH Bridge menu, installed under Tools."
  '("DSH Bridge"
    ["DSH Bridge Dispatcher" dsh-bridge
     :help "Open the DSH bridge dispatcher"]
    ["List Sessions" dsh-bridge-list-sessions
     :help "Browse DSH sessions in a tabulated list"]
    "---"
    ["Edit Prompt Buffer" dsh-bridge-prompt
     :help "Pop to the DSH prompt buffer"]
    "---"
    ["Fetch Latest Turn" dsh-bridge-fetch
     :help "Fetch the latest assistant turn into a DSH-View buffer (C-u: choose session, dedicated view)"]
    ["Describe Session" dsh-bridge-describe-session
     :help "Show a read-only report for a session"]
    ["Stop Running Session" dsh-bridge-stop-session
     :enable (dsh-bridge--menu-target-running-p)
     :help "Stop the effective session's running turn"]
    ["Compact Context" dsh-bridge-compact-session
     :enable (dsh-bridge--menu-target-idle-p)
     :help "Ask the host to compact the effective session's context history"]
    ["Receive Message…" dsh-bridge-receive
     :help "Receive the latest message sent from DSH to Emacs"]
    ["Pin Target Session" dsh-bridge-pin-target
     :help "Set or clear the default DSH target session"]))

(easy-menu-add-item nil '("Tools") dsh-bridge-menu)

(provide 'dsh-bridge)

;;; dsh-bridge.el ends here
