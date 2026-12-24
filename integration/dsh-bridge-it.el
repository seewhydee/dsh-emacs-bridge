;;; dsh-bridge-it.el — batch Emacs end-to-end tests against a live fixture. -*- lexical-binding: t -*-
;;; Copyright (C) 2026  Chong Yidong <cyd@stupidchicken.com>
;;;
;;; This program is free software: you can redistribute it and/or modify
;;; it under the terms of the GNU General Public License as published by
;;; the Free Software Foundation, either version 3 of the License, or
;;; (at your option) any later version.
;;;
;;; This program is distributed in the hope that it will be useful,
;;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;;; GNU General Public License for more details.
;;;
;;; You should have received a copy of the GNU General Public License
;;; along with this program.  If not, see <https://www.gnu.org/licenses/>.
;;;
;;; The asynchronous ERT layer in this repo.  The unit suite
;;; (emacs/dsh-bridge-tests.el) is purely synchronous; these tests boot the
;;; repo's REAL `dsh-bridge.el` against a live DSH host (the fixture launcher)
;;; and drive the async notification/SSE paths:
;;;
;;; - `dsh-bridge-it-describe-session`: the DSH-Describe report rendering
;;;   live host statistics.
;;; - `dsh-bridge-it-fork-turn`: branching a completed turn from its DSH-View.
;;; - `dsh-bridge-it-inspect-activity-items`: RET loads extras and fetches one
;;;   real reasoning block or logical tool invocation from the live host.
;;; - `dsh-bridge-it-ask-user`: the ask-user waterfall's live seat; the mock
;;;   asks, the pending-question registry populates via SSE.
;;; - `dsh-bridge-it-ask-user-decline`: declining from the real question
;;;   buffer settles the ask and the turn runs on.
;;; - `dsh-bridge-it-notifications-reconnect`: the SSE listener survives the
;;;   host dying and reconnects to a fresh fixture on the same port.
;;; - `dsh-bridge-it-list-sessions`: DSH-Sessions renders the live roster.
;;; - `dsh-bridge-it-receive-outbox`: a turn-addressed outbox deposit lands in
;;;   a DSH-View buffer and the ack drains the host outbox.
;;; - `dsh-bridge-it-cold-resume`: a persisted-only session resumes on demand
;;;   when Emacs sends to it after a host restart.
;;; - `dsh-bridge-it-attach-file`: C-c C-a staging plus send-time tag
;;;   stripping through the real attachment store.
;;; - the incremental DSH-View filling tests (see the section below).
;;; - `dsh-bridge-it-goal-lifecycle`: the goal commands create, edit, pause,
;;;   resume, toggle, and clear a goal on a live host.
;;; - `dsh-bridge-it-toggle-plan-mode`: the plan-mode toggle through the
;;;   preset's controller.
;;; - `dsh-bridge-it-goal-frames-refresh-the-cache`: a goal mutated out of
;;;   band reaches Emacs over the SSE frames alone.
;;;
;;; Run via `make integration-test`: `emacs --batch -L emacs -L integration -l
;;; integration/dsh-bridge-it.el -f ert-run-tests-batch-and-exit`.  The fixture
;;; launcher needs `DSH_BRIDGE_DSH_COMMAND` and (for a checkout dsh)
;;; `DSH_BRIDGE_FIXTURE_CWD` set in the environment (inherited by emacs and by
;;; the make-process children).

;;; Code:

(require 'ert)
(require 'json)
(require 'cl-lib)

;; This file's directory, captured AT LOAD TIME: `load-file-name' and
;; `buffer-file-name' are both nil when a test function runs in batch Emacs,
;; so any path computed inside a function body from those variables fails.
(defconst dsh-bridge-it--directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding this file (the repo's integration/ directory).")

;; The repo's real Emacs package: this file lives in integration/, so emacs/ is
;; one directory up. Requiring it here also makes byte-compilation know the
;; dsh-bridge symbols it drives.
(add-to-list 'load-path (expand-file-name "../emacs" dsh-bridge-it--directory))
(require 'dsh-bridge)

;; url.el's request-session vars are dynamically scoped; require url and declare
;; them special so `let' binds them dynamically (and byte-compile does not flag
;; them as unused lexical bindings).
(require 'url)
(defvar url-request-method nil)
(defvar url-request-extra-headers nil)
(defvar url-request-data nil)

(defvar dsh-bridge-it--fixture-proc nil
  "The running fixture launcher process, or nil.")
(defvar dsh-bridge-it--fixture-output ""
  "Accumulated stdout from the fixture launcher.")
(defvar dsh-bridge-it--fixture nil
  "The parsed fixture facts alist, or nil.")
(defvar dsh-bridge-it--fixture-args nil
  "Extra launcher CLI arguments for the next `dsh-bridge-it--with-fixture' boot.")

(defun dsh-bridge-it--fixture-filter (_proc string)
  "Accumulate STRING from the fixture launcher into `dsh-bridge-it--fixture-output'."
  (setq dsh-bridge-it--fixture-output
        (concat dsh-bridge-it--fixture-output string)))

(defun dsh-bridge-it--fixture-json ()
  "Parse the `FIXTURE_JSON ...' marker line from the accumulated output, or nil."
  (when (string-match "^FIXTURE_JSON \\(.+\\)$" dsh-bridge-it--fixture-output)
    (json-parse-string (match-string 1 dsh-bridge-it--fixture-output)
                       :object-type 'alist)))

(defun dsh-bridge-it--boot-fixture-process (command)
  "Start COMMAND as a fixture launcher; wait for and return its facts alist."
  (let ((proc (make-process
               :name "dsh-bridge-it-fixture"
               :command command
               :connection-type 'pipe
               :filter #'dsh-bridge-it--fixture-filter
               :noquery t
               :stderr (get-buffer-create "*dsh-bridge-it-fixture-stderr*"))))
    (setq dsh-bridge-it--fixture-proc proc)
    (setq dsh-bridge-it--fixture-output "")
    (let ((deadline (+ (float-time) 120))
          facts)
      (while (and (null (setq facts (dsh-bridge-it--fixture-json)))
                  (< (float-time) deadline)
                  (process-live-p proc))
        (accept-process-output proc 0.5)
        (sleep-for 0.2))
      (unless facts
        (error "dsh-bridge-it: fixture did not report facts within 120s"))
      facts)))

(defun dsh-bridge-it--boot-fixture (&optional args)
  "Boot one fixture via the launcher CLI; return its facts alist.
ARGS are extra launcher CLI arguments, e.g. (\"--port\" \"12345\") to reuse
a just-released port.  `dsh-bridge-it--fixture-args' is appended first, so a
test can disable a host row without repeating the whole boot."
  (dsh-bridge-it--boot-fixture-process
   (append (list "node"
                 (expand-file-name "host/launch.mjs" dsh-bridge-it--directory))
           dsh-bridge-it--fixture-args
           args)))

(defun dsh-bridge-it--boot-fixture-on-home (home)
  "Boot one fixture reusing the caller-owned HOME; return its facts alist.
The launcher CLI only boots launcher-owned temp homes, so this drives the
library API of host/launch.mjs directly.  HOME survives the fixture's death
and is the caller's to remove (the cold-resume case)."
  (dsh-bridge-it--boot-fixture-process
   (list "node" "--input-type=module" "-e"
         (format "import(%s).then(async (m) => {
  const h = await m.launch({ dshHome: %s });
  process.stdout.write('FIXTURE_JSON ' + JSON.stringify({ url: h.url, port: h.port, pid: h.pid, dshHome: h.dshHome, token: h.token, logPath: h.logPath, version: h.version }) + '\\n');
  const shutdown = () => { h.kill().finally(() => process.exit(0)); };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
})"
                 (json-encode-string
                  (concat "file://"
                          (expand-file-name "host/launch.mjs"
                                            dsh-bridge-it--directory)))
                 (json-encode-string (expand-file-name home))))))

(defun dsh-bridge-it--kill-fixture ()
  "Terminate the fixture launcher (and, via its SIGTERM handler, the dsh child).
Wait until the launcher is actually dead before returning, so the port and
temp home are reliably released; escalate to SIGKILL after 10s."
  (when (and dsh-bridge-it--fixture-proc
             (process-live-p dsh-bridge-it--fixture-proc))
    (signal-process (process-id dsh-bridge-it--fixture-proc) 'SIGTERM)
    (let ((deadline (+ (float-time) 10)))
      (while (and (process-live-p dsh-bridge-it--fixture-proc)
                  (< (float-time) deadline))
        (accept-process-output dsh-bridge-it--fixture-proc 0.2)))
    (when (process-live-p dsh-bridge-it--fixture-proc)
      (signal-process (process-id dsh-bridge-it--fixture-proc) 'SIGKILL)
      (accept-process-output dsh-bridge-it--fixture-proc 2)))
  (setq dsh-bridge-it--fixture-proc nil))

(defun dsh-bridge-it--url ()
  "The fixture bridge URL (base, without the /dsh-bridge suffix)."
  (alist-get 'url dsh-bridge-it--fixture))

(defun dsh-bridge-it--token ()
  "The fixture bearer token."
  (alist-get 'token dsh-bridge-it--fixture))

(defun dsh-bridge-it--wait (predicate &optional timeout-ms)
  "Wait for PREDICATE to return non-nil, up to TIMEOUT-MS (default 30000)."
  (let ((deadline (+ (float-time) (/ (or timeout-ms 30000) 1000.0))))
    (while (and (not (funcall predicate))
                (< (float-time) deadline))
      (sleep-for 0.2))
    (funcall predicate)))

(defun dsh-bridge-it--post (path body)
  "POST BODY (alist) to PATH on the fixture; return the parsed response alist."
  (require 'url)
  (let* ((url (concat (dsh-bridge-it--url) path))
         (url-request-method "POST")
         (url-request-extra-headers
          (list (cons "Content-Type" "application/json")
                (cons "Authorization" (concat "Bearer " (dsh-bridge-it--token)))))
         (url-request-data (json-encode body))
         (buffer (url-retrieve-synchronously url))
         (raw nil))
    (unwind-protect
        (progn
          (when (buffer-live-p buffer)
            (setq raw (with-current-buffer buffer
                        (goto-char (point-min))
                        ;; url.el leaves CRLF header endings in the buffer
                        ;; (same reason dsh-bridge.el matches "\r?\n\r?\n").
                        (re-search-forward "\r?\n\r?\n")
                        (buffer-substring-no-properties (point) (point-max)))))
          raw)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun dsh-bridge-it--parse-json (string)
  "Parse STRING as JSON into an alist."
  (json-parse-string string :object-type 'alist))

(defun dsh-bridge-it--script-mock (script)
  "Replace the mock LLM script queue with SCRIPT."
  (dsh-bridge-it--post "/mock-llm/script" (list (cons 'script script))))

(defun dsh-bridge-it--create-session (path)
  "Create a session in a workspace by PATH; return its session id."
  (let* ((body (dsh-bridge-it--parse-json
                (dsh-bridge-it--post "/dsh-bridge/sessions/create"
                                     (list (cons 'path path)))))
         (id (alist-get 'sessionId body)))
    (unless id (error "dsh-bridge-it: create-session failed: %s" body))
    id))

;; (The repo's Emacs package is loaded near the top, before the helpers.)

(defun dsh-bridge-it--wait-for-turns (session-id timeout-ms)
  "Wait until SESSION-ID has at least one folded turn, up to TIMEOUT-MS."
  (dsh-bridge-it--wait
   (lambda ()
     (let* ((result (dsh-bridge--request "GET" (dsh-bridge--path "/turns" session-id) nil))
            (turns (alist-get 'turns (cdr result))))
       (and (listp turns) turns)))
   timeout-ms))

(defun dsh-bridge-it--wait-for-completed-turn (session-id timeout-ms)
  "Wait until SESSION-ID's newest folded turn carries an `endSeq', up to TIMEOUT-MS.
An assistant message folds into `/turns' before its `turn/end' is logged, so
waiting for a turn is not the same as waiting for a forkable anchor."
  (dsh-bridge-it--wait
   (lambda ()
     (let* ((result (dsh-bridge--request "GET" (dsh-bridge--path "/turns" session-id) nil))
            (turns (alist-get 'turns (cdr result)))
            (newest (car turns)))
       (and newest (alist-get 'endSeq newest))))
   timeout-ms))

(defun dsh-bridge-it--session-ids ()
  "The fixture roster's session ids (live and persisted)."
  (let* ((result (dsh-bridge--request "GET" "/sessions" nil))
         (rows (alist-get 'sessions (cdr result))))
    (mapcar (lambda (row) (alist-get 'id row)) rows)))

(defmacro dsh-bridge-it--with-fixture (&rest body)
  "Boot one fixture, bind the bridge globals, run BODY, then tear down.
BODY runs with `dsh-bridge-it--fixture' set and `dsh-bridge-url' /
`dsh-bridge-token-file' pointed at the fixture.  The teardown drops the
notification listener BEFORE the fixture dies, so a later test that boots
its own fixture does not inherit a reconnect loop aimed at a dead port; it
also clears the ask-user registry and question buffers, so a parked
question cannot leak into another test's pending-question logic."
  (declare (indent 0) (debug t))
  `(unwind-protect
       (let* ((facts (dsh-bridge-it--boot-fixture)))
         (setq dsh-bridge-it--fixture facts)
         (setq dsh-bridge-url (concat (dsh-bridge-it--url) "/dsh-bridge"))
         (setq dsh-bridge-token-file
               (expand-file-name "dsh-bridge-token" (alist-get 'dshHome facts)))
         ,@body)
     (when (get-buffer "*dsh-bridge-prompt*")
       (kill-buffer "*dsh-bridge-prompt*"))
     (setq dsh-bridge--pending-questions nil)
     (dolist (buffer (buffer-list))
       (when (eq (buffer-local-value 'major-mode buffer)
                 'dsh-bridge-question-mode)
         (kill-buffer buffer)))
     (dsh-bridge-notifications-stop)
     (dsh-bridge-it--kill-fixture)))

(defmacro dsh-bridge-it--with-goal-fixture (&rest body)
  "Boot one fixture without the host's goal round driver, run BODY, tear down.
An armed goal on an idle agent starts automatic rounds immediately, and the
mock's unscripted replies let a current host exhaust the round budget before
the first report read.  The goal-command tests own the command and route
lifecycle, not auto-continuation, so the driver is disabled for determinism."
  (declare (indent 0) (debug t))
  `(let ((dsh-bridge-it--fixture-args '("--disable" "goal-round-driver")))
     (dsh-bridge-it--with-fixture ,@body)))

(defun dsh-bridge-it--notifications-start ()
  "Connect the live notification listener to the current fixture.
Stops a listener left latched to an earlier fixture first, so several
fixture-booting tests can share one Emacs process."
  (dsh-bridge-notifications-stop)
  (dsh-bridge-notifications-start))

(ert-deftest dsh-bridge-it-describe-session ()
  "The real session report renders live host statistics in a help-mode buffer."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector (list :kind "text" :text "Report me.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--send-text session-id "Please report.")
      (should (dsh-bridge-it--wait-for-turns session-id 30000))
      (dsh-bridge-describe-session session-id)
      (with-current-buffer dsh-bridge-describe-buffer-name
        (should (derived-mode-p 'help-mode))
        (let ((text (buffer-string)))
          (should (string-match-p "DSH session" text))
          ;; The real turn count, not just the label: exactly one turn
          ;; completed (steps are left loose — an async auto-title may
          ;; fold in extra ones).
          (should (string-match-p "Turns / steps\\s-+1/[0-9]" text))
          (should (string-match-p "Tokens" text))
          (should (string-match-p "Cache hit" text))))
      (kill-buffer dsh-bridge-describe-buffer-name))))

(ert-deftest dsh-bridge-it-fork-turn ()
  "The live-Emacs seat of branching: `B' forks the shown turn into a child.
Drives the real command against the live fixture: fetch a session with one
completed turn, fork from its view, and prove the new child is seeded from
that source.  Ordinary forks are independent of source lineage — the source
is named only by the fork route's own response, while a historical fork
header may still carry `parentSession' — so `isSeeded' is the durable fact
the report still carries."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector (list :kind "text" :text "Branch this.")))
    (let* ((session-id (dsh-bridge-it--create-session
                        (expand-file-name "../" dsh-bridge-it--directory)))
           (before (dsh-bridge-it--session-ids)))
      (dsh-bridge-it--send-text session-id "Please branch.")
      ;; Wait for the anchor, not merely for a turn: the reply folds into
      ;; `/turns' a moment before the turn closes, and an open turn is not
      ;; branchable.
      (should (dsh-bridge-it--wait-for-completed-turn session-id 30000))
      ;; Open the session's DSH-View, which selects the buffer, then branch
      ;; the shown (completed) turn; the command opens the child and its
      ;; prompt.
      (dsh-bridge-fetch session-id t)
      (dsh-bridge-fork-turn)
      (let* ((after (dsh-bridge-it--session-ids))
             (child (seq-find (lambda (id) (not (member id before))) after)))
        (should child)
        (let* ((result (dsh-bridge--request
                        "GET" (dsh-bridge--path "/session" child) nil))
               (report (cdr result)))
          ;; `parentSession' may still be present on a historical fork header,
          ;; but the current harness omits it for ordinary forks.
          (should (eq (alist-get 'isSeeded report) t)))))))

(ert-deftest dsh-bridge-it-ask-user ()
  "The live-Emacs seat of the ask-user path.
Notifications start, a prompt goes out, the mock asks a question and parks;
the bridge's waterfall answerer offers it to the connected Emacs listener,
and the pending-question registry populates over SSE."
  (dsh-bridge-it--with-fixture
    ;; Script the mock: ask a question, then continue with text.
    (dsh-bridge-it--script-mock
     (vector
      (list :kind "tool-call" :name "ask_user_question"
            :arguments (list
                        :questions
                        (vector
                         (list :id "q1" :question "Pick a color"
                               :options (vector (list :label "Red")
                                                (list :label "Blue"))))))
      (list :kind "text" :text "Proceeding with your choice.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--send-text session-id "Pick a color for me.")
      ;; The ask surfaces via the waterfall answerer → SSE → Emacs.
      (should (dsh-bridge-it--wait
               (lambda () (assoc session-id dsh-bridge--pending-questions))
               15000))
      ;; The session is awaiting, not continuing.
      (should (assoc session-id dsh-bridge--pending-questions)))))

(ert-deftest dsh-bridge-it-ask-user-decline ()
  "Declining a live ask-user question settles it and lets the turn run on.
Drives the real question buffer's `C-c C-k' path (`dsh-bridge--question-decline')
against the live fixture: the host accepts the decline, the pending registry
clears via the SSE `ask-user-resolved' frame, the question buffer is bannered
resolved, and the cancelled tool call's turn runs to completion on the mock's
follow-up."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector
      (list :kind "tool-call" :name "ask_user_question"
            :arguments (list
                        :questions
                        (vector
                         (list :id "q1" :question "Pick a color"
                               :options (vector (list :label "Red")
                                                (list :label "Blue"))))))
      (list :kind "text" :text "Continuing without an answer.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--prompt-send session-id "Pick a color for me.")
      (should (dsh-bridge-it--wait
               (lambda () (assoc session-id dsh-bridge--pending-questions))
               15000))
      ;; The bridge mints the question id, so read it from the pending
      ;; registry rather than assuming the asker's own id.
      (let ((question-id (cadr (assoc session-id dsh-bridge--pending-questions))))
        ;; `dsh-bridge-answer' acts on the buffer's own session, so drive it
        ;; from the view following the asking session.
        (with-current-buffer (dsh-bridge-it--view session-id)
          (dsh-bridge-answer))
        (with-current-buffer (dsh-bridge--question-find-buffer question-id)
          (should (eq major-mode 'dsh-bridge-question-mode))
          (dsh-bridge--question-decline))
        ;; The host accepted the decline: the registry clears via SSE and the
        ;; question buffer is bannered resolved (the resolution variable holds
        ;; the banner text; a rejected decline would leave it nil).
        (should (dsh-bridge-it--wait
                 (lambda () (null (assoc session-id dsh-bridge--pending-questions)))
                 15000))
        (should (equal (buffer-local-value 'dsh-bridge--question-resolution
                                           (dsh-bridge--question-find-buffer question-id))
                       "You declined to answer."))
        ;; The cancelled tool call fails; the turn resumes on the mock's
        ;; follow-up entry and completes.
        (should (dsh-bridge-it--wait
                 (lambda ()
                   (let* ((result (dsh-bridge--request
                                   "GET" (dsh-bridge--path "/turns" session-id) nil))
                          (turns (alist-get 'turns (cdr result)))
                          (newest (car turns)))
                     (and newest (alist-get 'endSeq newest))))
                 30000))))))

(ert-deftest dsh-bridge-it-notifications-reconnect ()
  "The SSE listener survives the host dying and reconnects to a fresh fixture.
Kills the fixture under a connected listener, proves the drop is noticed (the
listener process is gone and the retry timer is armed), boots a new fixture on
the SAME port, and proves the retried connection delivers events again: a
prompt sent to the new fixture surfaces its ask-user question in the pending
registry."
  (dsh-bridge-it--with-fixture
    (let ((port (alist-get 'port dsh-bridge-it--fixture)))
      (dsh-bridge-it--notifications-start)
      (should (dsh-bridge-it--wait
               (lambda () (and dsh-bridge--notifications-process
                               (process-live-p dsh-bridge--notifications-process)))
               15000))
      ;; Kill the host; the SSE connection drops, and the sentinel arms the
      ;; reconnect retry.  The listener keeps the dead process object (only its
      ;; liveness marks the drop), so the wait is for not-live, not for nil.
      (dsh-bridge-it--kill-fixture)
      (should (dsh-bridge-it--wait
               (lambda () (not (process-live-p dsh-bridge--notifications-process)))
               15000))
      (should (dsh-bridge-it--wait
               (lambda () (timerp dsh-bridge--notifications-timer))
               15000))
      ;; A fresh fixture on the same port.  Its fresh home means a new token,
      ;; so re-point the bridge globals; the retry loop re-reads them on each
      ;; attempt.
      (let ((facts (dsh-bridge-it--boot-fixture
                    (list "--port" (number-to-string port)))))
        (setq dsh-bridge-it--fixture facts)
        (setq dsh-bridge-url (concat (dsh-bridge-it--url) "/dsh-bridge"))
        (setq dsh-bridge-token-file
              (expand-file-name "dsh-bridge-token" (alist-get 'dshHome facts))))
      (should (equal (alist-get 'port dsh-bridge-it--fixture) port))
      ;; The retry loop connects once the new fixture is listening.
      (should (dsh-bridge-it--wait
               (lambda () (and dsh-bridge--notifications-process
                               (process-live-p dsh-bridge--notifications-process)))
               60000))
      ;; The reconnected stream delivers events: this ask reaches Emacs.
      (dsh-bridge-it--script-mock
       (vector
        (list :kind "tool-call" :name "ask_user_question"
              :arguments (list
                          :questions
                          (vector
                           (list :id "q1" :question "Still there?"
                                 :options (vector (list :label "Yes"))))))
        (list :kind "text" :text "Good.")))
      (let ((session-id (dsh-bridge-it--create-session
                         (expand-file-name "../" dsh-bridge-it--directory))))
        (dsh-bridge-it--send-text session-id "Are you still there?")
        (should (dsh-bridge-it--wait
                 (lambda () (assoc session-id dsh-bridge--pending-questions))
                 30000))))))

(ert-deftest dsh-bridge-it-list-sessions ()
  "DSH-Sessions renders the live roster: the seeded session's row appears."
  (dsh-bridge-it--with-fixture
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory)))
          (dsh-bridge-show-session-ids t))
      (dsh-bridge-list-sessions)
      (with-current-buffer "*dsh-bridge-sessions*"
        (should (eq major-mode 'dsh-bridge-sessions-mode))
        (should (assoc session-id tabulated-list-entries))
        (should (string-match-p session-id (buffer-string))))
      (kill-buffer "*dsh-bridge-sessions*"))))

(ert-deftest dsh-bridge-it-receive-outbox ()
  "A turn-addressed outbox deposit lands in a DSH-View buffer and acks.
Creates a real assistant message, deposits its durable id through the seam
the web UI's \"Send to Emacs\" action uses, and receives it with the real
`dsh-bridge-receive'.  The addressed turn, not the session's newest turn,
renders before the ack drains the host outbox."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector (list :kind "text" :text "Pushed from DSH.")
             (list :kind "text" :text "A later turn.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--send-text session-id "First prompt.")
      (should (dsh-bridge-it--wait-for-completed-turn session-id 30000))
      (dsh-bridge-it--send-text session-id "Second prompt.")
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let* ((result (dsh-bridge--request
                                 "GET" (dsh-bridge--path "/turns" session-id) nil))
                        (newest (car (alist-get 'turns (cdr result)))))
                   (and newest (equal (alist-get 'turn newest) 2)
                        (alist-get 'endSeq newest))))
               30000))
      ;; The second request replays the first assistant message and thereby
      ;; exposes its host-minted id to the test.
      (let* ((requests (alist-get 'requests
                                  (dsh-bridge-it--get "/mock-llm/requests")))
             (main (seq-filter (lambda (request)
                                 (null (alist-get 'purpose request)))
                               requests))
             (messages (and (= (length main) 2)
                            (alist-get 'messages (elt main 1))))
             (assistant
              (seq-find
               (lambda (message)
                 (and (equal (alist-get 'role message) "assistant")
                      (seq-some (lambda (block)
                                  (and (equal (alist-get 'type block) "text")
                                       (equal (alist-get 'text block)
                                              "Pushed from DSH.")))
                                (alist-get 'content message))))
               messages))
             (message-id (and assistant (alist-get 'id assistant))))
        (should message-id)
        (dsh-bridge-it--post "/dsh-bridge/outbox"
                             (list (cons 'sessionId session-id)
                                   (cons 'messageId message-id)))
        (dsh-bridge-receive)
        (let ((buffer (or (dsh-bridge-it--view session-id)
                          (get-buffer "*dsh-bridge-output*"))))
          (should buffer)
          (with-current-buffer buffer
            (should (derived-mode-p 'dsh-bridge-view-mode))
            (should (equal dsh-bridge--view-turn 1))
            (should (eq dsh-bridge--view-browsing t))
            (should-not dsh-bridge--view-follow)
            (should (string-match-p "Pushed from DSH\\." (buffer-string)))
            (should-not (string-match-p "A later turn\\." (buffer-string)))))
        ;; The ack drained the host outbox.
        (should (null (alist-get 'entries
                                 (cdr (dsh-bridge--request "GET" "/outbox" nil)))))
        (let (seen)
          (cl-letf (((symbol-function 'message)
                     (lambda (format-string &rest args)
                       (push (apply #'format-message format-string args) seen))))
            (dsh-bridge-receive))
          (should (seq-some (lambda (m) (string-match-p "No messages" m)) seen)))
        (when (get-buffer "*dsh-bridge-output*")
          (kill-buffer "*dsh-bridge-output*"))))))

(ert-deftest dsh-bridge-it-cold-resume ()
  "A persisted-only session resumes on demand when Emacs sends to it.
Seeds a session with one turn, restarts the fixture host on the SAME home so
the session is persisted-only, then sends to it from Emacs and proves the
host resumed it: the roster still lists it and a second turn completes."
  (let ((home (make-temp-file "dsh-bridge-it-home" t)))
    (unwind-protect
        (progn
          (let ((facts (dsh-bridge-it--boot-fixture-on-home home)))
            (setq dsh-bridge-it--fixture facts)
            (setq dsh-bridge-url (concat (dsh-bridge-it--url) "/dsh-bridge"))
            (setq dsh-bridge-token-file
                  (expand-file-name "dsh-bridge-token" (alist-get 'dshHome facts))))
          (dsh-bridge-it--script-mock
           (vector (list :kind "text" :text "First life.")))
          (let ((session-id (dsh-bridge-it--create-session
                             (expand-file-name "../" dsh-bridge-it--directory))))
            (dsh-bridge-it--send-text session-id "Seed me.")
            (should (dsh-bridge-it--wait-for-turns session-id 30000))
            ;; Restart the host on the same home: the session is now
            ;; persisted-only.  The token file survives (same home).
            (dsh-bridge-it--kill-fixture)
            (let ((facts (dsh-bridge-it--boot-fixture-on-home home)))
              (setq dsh-bridge-it--fixture facts)
              (setq dsh-bridge-url (concat (dsh-bridge-it--url) "/dsh-bridge"))
              (setq dsh-bridge-token-file
                    (expand-file-name "dsh-bridge-token" (alist-get 'dshHome facts))))
            ;; The cold roster lists it.
            (should (member session-id (dsh-bridge-it--session-ids)))
            ;; Sending to the cold id resumes it on demand; a second turn
            ;; completes.
            (dsh-bridge-it--script-mock
             (vector (list :kind "text" :text "Second life.")))
            (dsh-bridge-it--send-text session-id "Wake up.")
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (let* ((result (dsh-bridge--request
                                       "GET" (dsh-bridge--path "/turns" session-id) nil))
                              (turns (alist-get 'turns (cdr result)))
                              (newest (car turns)))
                         (and (>= (length turns) 2)
                              newest (alist-get 'endSeq newest))))
                     30000))))
      (dsh-bridge-notifications-stop)
      (dsh-bridge-it--kill-fixture)
      (delete-directory home t))))

(defun dsh-bridge-it--get (path)
  "GET PATH on the fixture's base URL; return the parsed JSON alist, or nil."
  (require 'url)
  (let* ((url (concat (dsh-bridge-it--url) path))
         (url-request-method "GET")
         (url-request-extra-headers
          (list (cons "Authorization" (concat "Bearer " (dsh-bridge-it--token)))))
         (buffer (url-retrieve-synchronously url))
         (raw nil))
    (unwind-protect
        (progn
          (when (buffer-live-p buffer)
            (setq raw (with-current-buffer buffer
                        (goto-char (point-min))
                        (re-search-forward "\r?\n\r?\n")
                        (buffer-substring-no-properties (point) (point-max)))))
          (when (and raw (not (string-empty-p raw)))
            (dsh-bridge-it--parse-json raw)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun dsh-bridge-it--prompt-entries (session-id)
  "Return SESSION-ID's visible history prompts, newest first, from /prompt."
  (let ((entries nil)
	(lookup (dsh-bridge-it--get
		 (format "/dsh-bridge/prompt?direction=older&sessionId=%s"
			 (url-hexify-string session-id)))))
    (while (and lookup (equal (alist-get 'result lookup) "found"))
      (let ((prompt (alist-get 'prompt lookup)))
	(push prompt entries)
	(if (and (numberp (alist-get 'index lookup))
		 (numberp (alist-get 'total lookup))
		 (= (alist-get 'index lookup)
		    (1- (alist-get 'total lookup))))
	    (setq lookup nil)
	  (setq lookup
		(dsh-bridge-it--get
		 (format "/dsh-bridge/prompt?direction=older&sessionId=%s&id=%s"
			 (url-hexify-string session-id)
			 (url-hexify-string (alist-get 'id prompt))))))))
    (nreverse entries)))

(defconst dsh-bridge-it--png-1x1
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACXBIWXMAAAPoAAAD6AG1e1JrAAAADUlEQVQImWP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
  "Base64 of a valid 1x1 PNG the attachment store's decoder accepts.")

(ert-deftest dsh-bridge-it-attach-file ()
  "The live-Emacs seat of attachments: attach a file in the prompt buffer,
send, and prove the host staged it and stripped the tag.
Drives the real `C-c C-a' machinery (`dsh-bridge-attach-file' plus the
send-time tag parse) against the live fixture: the image must reach the
provider as an image block, and the logged prompt text must no longer carry
the tag line."
  (dsh-bridge-it--with-fixture
    (let ((png (make-temp-file "dsh-bridge-it" nil ".png")))
      (unwind-protect
          (progn
            (with-temp-file png
              (set-buffer-multibyte nil)
              (insert (base64-decode-string dsh-bridge-it--png-1x1)))
            (dsh-bridge-it--script-mock
             (vector (list :kind "text" :text "Saw it.")))
            (let ((session-id (dsh-bridge-it--create-session
                               (expand-file-name "../" dsh-bridge-it--directory))))
              (setq dsh-bridge-default-session session-id)
              (dsh-bridge-prompt)
              (insert "Look at this.\n")
              (dsh-bridge-attach-file (list png))
              ;; Attachments no longer get a header segment; the tag line in
              ;; the buffer is the visible record of what is attached.
              (should-not (string-match-p "📎" (dsh-bridge--prompt-header-line)))
              (dsh-bridge-send-and-exit)
              (should (dsh-bridge-it--wait-for-turns session-id 30000))
              ;; The tag is stripped from the text the host logged (the
              ;; newline that preceded the tag line remains part of the text).
              (let* ((prompts (dsh-bridge-it--prompt-entries session-id))
                     (ours (seq-find (lambda (prompt)
                                       (equal (string-trim
                                               (alist-get 'text prompt))
                                              "Look at this."))
                                     prompts)))
                (should ours)
                (should-not (string-match-p
                             "<#attachment" (alist-get 'text ours))))
              ;; The image reached the mock provider as an image block.
              (let* ((requests (alist-get 'requests
                                          (dsh-bridge-it--get "/mock-llm/requests")))
                     (blocks (seq-mapcat
                              (lambda (request)
                                (seq-mapcat (lambda (message)
                                              (alist-get 'content message))
                                            (alist-get 'messages request)))
                              requests)))
                (should (seq-some (lambda (block)
                                    (equal (alist-get 'type block) "image"))
                                  blocks)))))
        (delete-file png)))))

;;; Incremental DSH-View filling
;;
;; The unit suite (emacs/dsh-bridge-tests.el) pins the fill algorithm against
;; synthetic turn records; these tests drive it through the real pipeline: a
;; live mock turn commits segments one at a time, the plugin broadcasts
;; `replies-changed', Emacs refreshes the turn cache and splices the view.  The
;; mock parks the turn on an ask-user question after the first committed
;; segment, which makes the one-segment state deterministic to observe.

(defun dsh-bridge-it--view (session-id)
  "The live DSH-View buffer showing SESSION-ID, or nil."
  (dsh-bridge--session-view session-id))

(defun dsh-bridge-it--view-text (session-id)
  "The text of SESSION-ID's live DSH-View buffer, or nil."
  (let ((buffer (dsh-bridge-it--view session-id)))
    (and buffer (with-current-buffer buffer (buffer-string)))))

(defun dsh-bridge-it--view-provenance (session-id)
  "SESSION-ID's DSH-View fill provenance plist, or nil."
  (let ((buffer (dsh-bridge-it--view session-id)))
    (and buffer (buffer-local-value 'dsh-bridge--view-provenance buffer))))

(defun dsh-bridge-it--view-settled-p (session-id)
  "Whether SESSION-ID's newest cached turn is closed and its view agrees.
Both facts update on their own frames: the segment append can land before
the completion fill that removes the open-turn marker.  This predicate is
for a turn with no changed files and no terminal furniture, whose completed
view therefore carries no `dsh-bridge-turn-marker' suffix."
  (let ((record (car (dsh-bridge--turns-cache-turns session-id)))
	(buffer (dsh-bridge-it--view session-id)))
    (and record
	 buffer
	 (not (dsh-bridge--view-turn-open-p record))
	 (with-current-buffer buffer
	   (not (text-property-any (point-min) (point-max)
				   'dsh-bridge-turn-marker t))))))

(defun dsh-bridge-it--turn-render (turn session-id)
  "Buffer text for the whole TURN record, or \"\" for nil.
Apply TURN's render items and then its terminal suffix, as the production
fill does, in a temp DSH-View buffer carrying the caller's activity
toggle."
  (if (null turn)
      ""
    (let ((activity dsh-bridge--view-activity))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-activity activity)
        (let ((inhibit-read-only t))
          (dsh-bridge--view-render (dsh-bridge--view-turn-items turn))
          (dsh-bridge--view-insert-suffix turn session-id)
          (buffer-string))))))

(defun dsh-bridge-it--send-text (session-id text)
  "Send TEXT to SESSION-ID as a raw prompt through the real sender.
Unlike `dsh-bridge-it--prompt-send', this skips the prompt buffer's
send-and-exit flow: the text goes straight to `dsh-bridge-send-text',
which resolves its target from the invoking buffer, so the call runs
inside the DSH-Prompt buffer bound to SESSION-ID."
  (with-current-buffer (dsh-bridge--prompt-buffer session-id)
    (dsh-bridge-send-text text)))

(defun dsh-bridge-it--prompt-send (session-id text)
  "Send TEXT to SESSION-ID through the real prompt-buffer flow.
This is the `C-c C-c' path: it opens the DSH-View following the session and
shows the `(running...)' placeholder, which is what makes the first committed
reply tail."
  (setq dsh-bridge-default-session session-id)
  (dsh-bridge-prompt)
  (insert text)
  (dsh-bridge-send-and-exit))

(defun dsh-bridge-it--answer-pending (session-id label)
  "Answer SESSION-ID's pending ask-user question with option LABEL.
Posts through the bridge's own `/answer' route — the settlement the question
buffer's `C-c C-c' performs — so the turn can resume."
  (let ((entry (cdr (assoc session-id dsh-bridge--pending-questions))))
    (unless entry
      (error "dsh-bridge-it: session %s has no pending question" session-id))
    (let* ((questions (cdr entry))
           (question-id (alist-get 'id (car questions))))
      (dsh-bridge-it--post
       "/dsh-bridge/answer"
       (list (cons 'questionId (car entry))
             (cons 'sessionId session-id)
             (cons 'answers
                   (vector (list (cons 'id question-id)
                                 (cons 'selected (vector label))))))))))

(ert-deftest dsh-bridge-it-incremental-fill-append ()
  "A followed DSH-View splices a live turn's later segments in place.
The mock commits \"First segment.\" and then parks the turn on an ask-user
question, so the one-segment state is deterministic.  The test plants a
marker inside the rendered body, answers, and proves the second segment and
the completion furniture were spliced around it (a rebuild would collapse the
marker).  It also pins the first-reply tail after `C-c C-c' and the recorded
provenance against the live `/turns' epoch and `(step . time)' segments."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector
      (list :kind "tool-call" :name "ask_user_question"
            :text "First segment."
            :arguments (list :questions
                             (vector (list :id "q1"
                                           :question "Pause here"
                                           :options (vector (list :label "Go"))))))
      (list :kind "text" :text "Second segment.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory)))
          probe)
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--prompt-send session-id "Go.")
      ;; The first committed segment refills the waiting view, which tails.
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id)))
                   (and (assoc session-id dsh-bridge--pending-questions)
                        text
                        (string-match-p "First segment\\." text))))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (should (string-match-p "Awaiting response" (buffer-string)))
        (should (equal (point) (point-max)))     ; the first reply tailed
        (let ((prov dsh-bridge--view-provenance))
          (should (equal (plist-get prov :turn) 1))
          (should (numberp (plist-get prov :epoch)))
          (should (equal (plist-get prov :epoch)
                         (car (dsh-bridge--turns-cache-entry session-id))))
          (should (equal (plist-get prov :length) 1)))
        ;; Plant a marker inside the rendered body; a rebuild collapses it.
        (setq probe (copy-marker (+ (point-min) 4))))
      (dsh-bridge-it--answer-pending session-id "Go")
      ;; The turn resumes, commits its second segment, and completes.
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id)))
                   (and text
                        (string-match-p "Second segment\\." text)
                        (dsh-bridge-it--view-settled-p session-id))))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (let* ((record (car (dsh-bridge--turns-cache-turns session-id)))
               (keys (mapcar (lambda (seg)
                               (cons (alist-get 'step seg)
                                     (alist-get 'time seg)))
                             (alist-get 'segments record)))
               (prov dsh-bridge--view-provenance))
          ;; Byte-identical to the reference render of the live record.
          (should (equal (buffer-string)
                         (dsh-bridge-it--turn-render record session-id)))
          (should (equal (plist-get prov :length) (length keys)))
          (should (equal (plist-get prov :first) (car keys)))
          (should (equal (plist-get prov :last) (car (last keys))))
          (should-not (dsh-bridge--view-turn-open-p record))
          (should (equal (point) (point-max)))
          ;; The body was never rewritten: the planted marker stayed put.
          (should (equal (marker-position probe) 5))
          (should-not (text-property-any (point-min) (point-max)
                                         'dsh-bridge-turn-marker t))))
      (set-marker probe nil))))

(ert-deftest dsh-bridge-it-answer-note-splices-into-view ()
  "Answering from the question buffer leaves a note in the DSH-View.
The mock asks after its first segment and then hangs, so the continuation
never arrives: the view must name the answer in the terminal furniture slot
instead of the bare `(continuing...)' marker, which is what explains the wait."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector
      (list :kind "tool-call" :name "ask_user_question"
            :text "First segment."
            :arguments (list :questions
                             (vector (list :id "q1"
                                           :question "Pause here"
                                           :options (vector (list :label "Go"))))))
      (list :kind "hang")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--prompt-send session-id "Go.")
      ;; Wait until the parked turn is on screen awaiting the answer.
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id)))
                   (and (assoc session-id dsh-bridge--pending-questions)
                        text
                        (string-match-p "First segment\\." text))))
               30000))
      ;; Answer through the real question buffer (the `C-c C-c' path).  The
      ;; bridge mints the question id, so read it from the pending registry
      ;; rather than assuming the asker's own id.
      (let ((question-id (cadr (assoc session-id dsh-bridge--pending-questions))))
        (with-current-buffer (dsh-bridge-it--view session-id)
          (dsh-bridge-answer))
        (with-current-buffer (dsh-bridge--question-find-buffer question-id)
          (should (eq major-mode 'dsh-bridge-question-mode))
          (goto-char (point-min))
          (re-search-forward "1\\. Go")
          (goto-char (line-beginning-position))
          (dsh-bridge--question-toggle-at-point)
          (dsh-bridge--question-submit))
        ;; The turn hangs, so the note itself is the terminal furniture.
        (should (dsh-bridge-it--wait
                 (lambda ()
                   (let ((text (dsh-bridge-it--view-text session-id)))
                     (and text (string-match-p "You answered" text))))
                 15000))
        (with-current-buffer (dsh-bridge-it--view session-id)
          (should (string-match-p "You answered “Go”" (buffer-string)))
          (should-not (string-match-p "(continuing\\.\\.\\.)" (buffer-string)))
          (should (text-property-any (point-min) (point-max)
                                     'face 'dsh-bridge-view-answered-face)))
        (when (dsh-bridge--question-find-buffer question-id)
          (kill-buffer (dsh-bridge--question-find-buffer question-id)))))))

(ert-deftest dsh-bridge-it-incremental-fill-turn-swap ()
  "A following DSH-View rebuilds onto a newer turn instead of splicing.
After one completed turn, a second prompt's turn changes the shown record, so
the fill falls back to a full re-render: a marker planted in the old body
collapses, and the view lands at the new turn's tail."
  (dsh-bridge-it--with-fixture
    ;; The instant mock finishes this turn inside the blocking send;
    ;; `--after-prompt-view' must show the completed turn rather than strand a
    ;; `(running...)' placeholder (the regression this test pins).
    (dsh-bridge-it--script-mock
     (vector (list :kind "text" :text "Turn one.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory)))
          probe)
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--prompt-send session-id "One.")
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id)))
                   (and text
                        (string-match-p "Turn one\\." text)
                        (dsh-bridge-it--view-settled-p session-id))))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (should (equal (plist-get dsh-bridge--view-provenance :turn) 1))
        (setq probe (copy-marker (+ (point-min) 3))))
      ;; A second prompt starts turn 2 while the view still follows turn 1:
      ;; the newer record replaces the body wholesale.
      (dsh-bridge-it--script-mock
       (vector (list :kind "text" :text "Turn two.")))
      (dsh-bridge-it--send-text session-id "Two.")
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id))
                       (prov (dsh-bridge-it--view-provenance session-id)))
                   (and text
                        (string-match-p "Turn two\\." text)
                        (equal (plist-get prov :turn) 2)
                        (dsh-bridge-it--view-settled-p session-id))))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (let* ((record (car (dsh-bridge--turns-cache-turns session-id)))
               (prov dsh-bridge--view-provenance))
          (should (equal (plist-get prov :turn) 2))
          (should (equal (buffer-string)
                         (dsh-bridge-it--turn-render record session-id)))
          (should (equal (point) (point-max)))
          ;; The swap rebuilt the body, so the old marker collapsed.
          (should (equal (marker-position probe) (point-min)))))
      (set-marker probe nil))))

(ert-deftest dsh-bridge-it-view-previous-after-send ()
  "The post-send `(running...)' view: header, M-p walk, and M-n return.
The reported sequence: a session with completed history, a prompt sent from
the DSH-Prompt buffer (the mock hangs, so the popped DSH-View keeps its
placeholder), then M-p.  The placeholder is anchored to the awaited turn,
which `/turns' does not hold yet: it must still show the `(latest/n)'
position of the cached list, M-p must step to the newest cached turn (it
used to step past it, refusing with \"at the oldest turn\" when there was
one prior turn), and M-n from there must return to the placeholder rather
than stop on the last populated turn."
  (dsh-bridge-it--with-fixture
    ;; Two completed turns of history, with distinct reply texts.
    (dsh-bridge-it--script-mock
     (vector (list :kind "text" :text "Reply one.")
             (list :kind "text" :text "Reply two.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--send-text session-id "Prompt one.")
      (should (dsh-bridge-it--wait-for-completed-turn session-id 30000))
      (dsh-bridge-it--send-text session-id "Prompt two.")
      ;; Wait for the *second* turn specifically; the first is already a
      ;; completed newest turn and would satisfy a looser predicate.
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let* ((path (dsh-bridge--path "/turns" session-id))
                        (result (dsh-bridge--request "GET" path nil))
                        (newest (car (alist-get 'turns (cdr result)))))
                   (and newest (equal (alist-get 'turn newest) 2)
                        (alist-get 'endSeq newest))))
               30000))
      ;; The reported send: the mock hangs, so the view shows the placeholder.
      (dsh-bridge-it--script-mock (vector (list :kind "hang")))
      (dsh-bridge-it--prompt-send session-id "Prompt three.")
      (with-current-buffer (dsh-bridge-it--view session-id)
        (should (eq dsh-bridge--view-waiting t))
        (should (equal dsh-bridge--view-turn 3))
        (should (string-match-p "(running\\.\\.\\.)" (buffer-string)))
        ;; The placeholder is in turn-following state, so it carries the
        ;; `(latest/n)' position of the turns that exist so far — not a
        ;; missing indicator.  The awaited turn has no record yet, so it is
        ;; not counted until its first reply folds in.
        (should (string-match-p " (latest/2)" (dsh-bridge--view-header-line)))
        ;; M-p shows the immediately previous turn (turn 2), not turn 1 and
        ;; not a refusal; browsing ends the waiting state.
        (dsh-bridge-view-previous-reply)
        (should (equal dsh-bridge--view-turn 2))
        (should (eq dsh-bridge--view-browsing t))
        (should (null dsh-bridge--view-waiting))
        (should (string-match-p "Reply two\\." (buffer-string)))
        (should-not (string-match-p "Reply one\\." (buffer-string)))
        (should (string-match-p " (1/2)" (dsh-bridge--view-header-line)))
        ;; M-n from the newest cached turn returns to the running
        ;; placeholder for the awaited turn, restoring the post-send state.
        (dsh-bridge-view-next-reply)
        (should (eq dsh-bridge--view-waiting t))
        (should (equal dsh-bridge--view-turn 3))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing))
        (should (string-match-p "(running\\.\\.\\.)" (buffer-string)))
        (should (string-match-p " (latest/2)" (dsh-bridge--view-header-line)))
        ;; The walk continues to the oldest turn from the placeholder.
        (dsh-bridge-view-previous-reply)
        (should (equal dsh-bridge--view-turn 2))
        (dsh-bridge-view-previous-reply)
        (should (equal dsh-bridge--view-turn 1))
        (should (string-match-p "Reply one\\." (buffer-string)))
        (should (string-match-p " (2/2)" (dsh-bridge--view-header-line)))
        ;; M-n walks back toward the placeholder one turn at a time; the
        ;; placeholder is the newest position, not a wall.
        (dsh-bridge-view-next-reply)
        (dsh-bridge-view-next-reply)
        (should (eq dsh-bridge--view-waiting t))
        (should (equal dsh-bridge--view-turn 3))
        (should (string-match-p "(running\\.\\.\\.)" (buffer-string)))))))

(ert-deftest dsh-bridge-it-stop-session ()
  "Stopping a hung turn works end to end and a second stop is a no-op.
The mock hangs the turn, so the only way it can end is the stop route; the
turn must close with the web UI's stop reason (`aborted'), and the live
status must return to idle."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock (vector (list :kind "hang")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--prompt-send session-id "Run forever.")
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let* ((body (dsh-bridge-it--get "/dsh-bridge/sessions"))
                        (row (seq-find (lambda (r) (equal (alist-get 'id r) session-id))
                                       (alist-get 'sessions body))))
                   (alist-get 'running row)))
               30000))
      ;; The stop reports the pre-stop running state and is admitted.  Parse
      ;; with the package's own reader so JSON false reads as nil.
      (let ((body (dsh-bridge--parse-json-body
                   (dsh-bridge-it--post "/dsh-bridge/sessions/stop"
                                        (list (cons 'sessionId session-id))))))
        (should (eq (alist-get 'accepted body) t))
        (should (eq (alist-get 'running body) t)))
      ;; The hung turn closes with the stop reason the web UI produces.
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let* ((result (dsh-bridge--request
                                 "GET" (dsh-bridge--path "/turns" session-id) nil))
                        (turns (alist-get 'turns (cdr result))))
                   (seq-some (lambda (turn)
                               (equal (alist-get 'reason turn) "aborted"))
                             turns)))
               30000))
      ;; A second stop finds an attached but idle agent: accepted, not running.
      (let ((body (dsh-bridge--parse-json-body
                   (dsh-bridge-it--post "/dsh-bridge/sessions/stop"
                                        (list (cons 'sessionId session-id))))))
        (should (eq (alist-get 'accepted body) t))
        (should-not (alist-get 'running body))))))

(ert-deftest dsh-bridge-it-activity-live-and-toggle ()
  "Turn activity streams live into a followed DSH-View and toggles in place.
The mock answers with a reasoning block plus an ask-user tool call and no
text, so the turn carries activity before it carries any reply.  With
`dsh-bridge-view-activity' bound non-nil, the debounced `activity-changed'
frame refills the waiting view with the synthesized activity-only record; the
line is the folded one-line summary (the block's first line), never a later
reasoning paragraph.
Answering completes the turn, and toggling the buffer rebuilds without (and
then with) the activity lines."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector
      (list :kind "reasoning"
            :text "Ask the user before touching anything.\n\nINTERNAL-REASONING-MARKER: never rendered."
            :toolCall (list :name "ask_user_question"
                            :arguments (list :questions
                                             (vector (list :id "q1"
                                                           :question "Proceed?"
                                                           :options (vector (list :label "Go")))))))
      (list :kind "text" :text "Finished after the answer.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory)))
          (dsh-bridge-view-activity t))
      (dsh-bridge-it--notifications-start)
      (dsh-bridge-it--prompt-send session-id "Go.")
      ;; The activity frame refills the waiting view before any reply segment
      ;; exists (the tool call parks the turn, so the state is deterministic).
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id)))
                   (and (assoc session-id dsh-bridge--pending-questions)
                        text
                        (string-match-p "thinking: " text))))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (let ((text (buffer-string)))
          (should (string-match-p "Ask the user before" text))
          (should (string-match-p "ask_user_question" text))
          ;; Summary-only: the reasoning's later paragraph stays host-side.
          (should-not (string-match-p "INTERNAL-REASONING-MARKER" text))
          (let ((record (car (dsh-bridge--turns-cache-turns session-id))))
            (should (null (alist-get 'segments record)))
            (should (alist-get 'activity record)))
          ;; The recorded provenance's leading identity is the activity
          ;; item, so a later splice of the answer text extends that prefix.
          (should (memq (car-safe
                         (plist-get dsh-bridge--view-provenance :first))
                        '(thinking tool-call tool-result)))))
      (dsh-bridge-it--answer-pending session-id "Go")
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let ((text (dsh-bridge-it--view-text session-id)))
                   (and text
                        (string-match-p "Finished after the answer\\." text)
                        (dsh-bridge-it--view-settled-p session-id))))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (let ((record (car (dsh-bridge--turns-cache-turns session-id))))
          ;; The live view equals the reference render of the live record.
          (should (equal (buffer-string)
                         (dsh-bridge-it--turn-render record session-id)))
          ;; Toggling off rebuilds without the activity lines...
          (dsh-bridge-view-toggle-activity)
          (should-not dsh-bridge--view-activity)
          (should-not (string-match-p "thinking: " (buffer-string)))
          (should (string-match-p "Finished after the answer\\." (buffer-string)))
          ;; ...and toggling back on restores them.
          (dsh-bridge-view-toggle-activity)
          (should dsh-bridge--view-activity)
          (should (string-match-p "thinking: " (buffer-string)))
          (should (equal (buffer-string)
                         (dsh-bridge-it--turn-render record session-id))))))))

(ert-deftest dsh-bridge-it-inflight-reasoning-snapshot ()
  "A followed DSH-View shows live reasoning and RET snapshots it on demand.
The mock holds the attempt after its first line, then after the later
paragraph.  The view's in-progress line appears before settlement; RET loads
only the retained first line; releasing more chunks does not mutate the open
inspector until `g`; settlement replaces the view line and promotes the
inspector on refresh."
  (dsh-bridge-it--with-fixture
    (let* ((first-line "LIVE-SUMMARY first line.")
           (marker "LIVE-SECOND-PARAGRAPH-MARKER")
           (cot (concat first-line "\n\n" marker))
           (session-id nil)
           (extras-buffer nil))
      (dsh-bridge-it--script-mock
       (vector
        (list :kind "reasoning" :text cot
              :pauses (vector (list :after (length first-line) :key "it-prefix")
                              (list :after (length cot) :key "it-rest")))))
      (setq session-id (dsh-bridge-it--create-session
                        (expand-file-name "../" dsh-bridge-it--directory)))
      (unwind-protect
          (let ((dsh-bridge-view-activity t))
            (dsh-bridge-it--notifications-start)
            (dsh-bridge-it--prompt-send session-id "Think live.")
            ;; The in-progress line is visible while the attempt is paused.
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (let ((text (dsh-bridge-it--view-text session-id)))
                         (and text
                              (string-match-p "thinking (in progress):" text)
                              (string-match-p first-line text))))
                     30000))
            (should-not (string-match-p marker (dsh-bridge-it--view-text session-id)))
            ;; RET opens the snapshot: the retained first line only.
            (with-current-buffer (dsh-bridge-it--view session-id)
              (goto-char (point-min))
              (search-forward "thinking (in progress):")
              (dsh-bridge-view-enter))
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (let ((buffer (get-buffer dsh-bridge-inspector-buffer-name)))
                         (and buffer
                              (equal (alist-get 'kind
                                                (buffer-local-value
                                                 'dsh-bridge--inspector-item buffer))
                                     "thinking"))))
                     15000))
            (setq extras-buffer (get-buffer dsh-bridge-inspector-buffer-name))
            (with-current-buffer extras-buffer
              (should (string-match-p "Thinking (in progress)" (buffer-string)))
              (should (string-match-p first-line (buffer-string)))
              (should-not (string-match-p marker (buffer-string))))
            ;; Release the later paragraph.  The inspector is a stable
            ;; snapshot: it changes only when the user asks for another one.
            (should (eq (alist-get 'ok (dsh-bridge-it--parse-json
                                        (dsh-bridge-it--post
                                         "/mock-llm/release"
                                         '((key . "it-prefix")))))
                        t))
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (with-current-buffer extras-buffer
                         (let* ((path (dsh-bridge--inspector-item-path
                                       session-id dsh-bridge--inspector-turn
                                       dsh-bridge--inspector-selector))
                                (result (dsh-bridge--request "GET" path nil))
                                (parts (alist-get 'parts (cdr result)))
                                (reasoning (alist-get 'reasoning parts))
                                (text (alist-get 'text reasoning)))
                           (and (eq (car result) 200)
                                (string-match-p marker text)))))
                     15000))
            (with-current-buffer extras-buffer
              (should-not (string-match-p marker (buffer-string))))
            ;; g fetches the larger snapshot.
            (with-current-buffer extras-buffer
              (dsh-bridge-inspector-refresh))
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (with-current-buffer extras-buffer
                         (string-match-p marker (buffer-string))))
                     15000))
            ;; Settlement replaces the view line with the committed one.
            (should (eq (alist-get 'ok (dsh-bridge-it--parse-json
                                        (dsh-bridge-it--post
                                         "/mock-llm/release"
                                         '((key . "it-rest")))))
                        t))
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (let ((text (dsh-bridge-it--view-text session-id)))
                         (and text
                              (string-match-p "thinking: " text)
                              (not (string-match-p "in progress" text))
                              (dsh-bridge-it--view-settled-p session-id))))
                     30000))
            (with-current-buffer (dsh-bridge-it--view session-id)
              (should-not (string-match-p marker (buffer-string)))
              (should (= (length (seq-filter
                                  (lambda (entry)
                                    (eq (alist-get 'inFlight entry) t))
                                  (alist-get 'activity
                                             (car (dsh-bridge--turns-cache-turns
                                                   session-id)))))
                         0)))
            ;; A refresh promotes the transient selector to the committed item.
            (with-current-buffer extras-buffer
              (dsh-bridge-inspector-refresh))
            (should (dsh-bridge-it--wait
                     (lambda ()
                       (with-current-buffer extras-buffer
                         (and (string-match-p "^Thinking — step" (buffer-string))
                              (not (string-match-p "in progress" (buffer-string)))
                              (string-match-p marker (buffer-string)))))
                     15000)))
        (when (and extras-buffer (buffer-live-p extras-buffer))
          (kill-buffer extras-buffer))))))

(ert-deftest dsh-bridge-it-inspect-activity-items ()
  "RET inspects only the live activity item at point, through the real host.
The first reasoning inspection loads extras through its autoload and reveals
text deliberately absent from DSH-View.  A write-tool inspection then shows
that invocation's arguments, result, and durable per-call diff."
  (dsh-bridge-it--with-fixture
    (let ((workspace (make-temp-file "dsh-bridge-item-it-" t))
          (marker "FULL-REASONING-FROM-LIVE-HOST")
          (session-id nil))
      (unwind-protect
          (progn
            (dsh-bridge-it--script-mock
             (vector
              (list :kind "reasoning"
                    :text (concat "Inspect this one block.\n\n" marker)
                    :toolCall (list :name "write"
                                    :arguments (list :file_path "item.txt"
                                                     :content "alpha\n")))
              (list :kind "text" :text "Finished writing.")))
            (setq session-id (dsh-bridge-it--create-session workspace))
            (let ((dsh-bridge-view-activity t))
              (dsh-bridge-it--notifications-start)
              (dsh-bridge-it--prompt-send session-id "Write one file.")
              (should (dsh-bridge-it--wait
                       (lambda ()
                         (let ((text (dsh-bridge-it--view-text session-id)))
                           (and text
                                (string-match-p "thinking: " text)
                                (string-match-p "write" text)
                                (string-match-p "Finished writing\\." text)
                                (alist-get 'endSeq
                                           (car (dsh-bridge--turns-cache-turns
                                                 session-id))))))
                       30000))
            (let ((view (dsh-bridge-it--view session-id)))
              (with-current-buffer view
                (goto-char (point-min))
                (search-forward "thinking: ")
                (dsh-bridge-view-enter))
              (should (dsh-bridge-it--wait
                       (lambda ()
                         (let ((buffer (get-buffer dsh-bridge-inspector-buffer-name)))
                           (and buffer
                                (equal (alist-get 'kind
                                                  (buffer-local-value
                                                   'dsh-bridge--inspector-item buffer))
                                       "thinking"))))
                       15000))
              (with-current-buffer dsh-bridge-inspector-buffer-name
                (should (string-match-p marker (buffer-string)))
                (should-not (string-match-p "Finished writing\\." (buffer-string)))
                (should-not (string-match-p "^Arguments$" (buffer-string))))
              (with-current-buffer view
                (goto-char (point-min))
                (search-forward "write")
                (dsh-bridge-view-enter))
              (should (dsh-bridge-it--wait
                       (lambda ()
                         (let ((buffer (get-buffer dsh-bridge-inspector-buffer-name)))
                           (and buffer
                                (equal (alist-get 'kind
                                                  (buffer-local-value
                                                   'dsh-bridge--inspector-item buffer))
                                       "tool"))))
                       15000))
              (with-current-buffer dsh-bridge-inspector-buffer-name
                (let ((text (buffer-string)))
                  (should (string-match-p "^write$" text))
                  (should (string-match-p "\"file_path\": \"item.txt\"" text))
                  (should (string-match-p "^Result$" text))
                  (should (string-match-p "^Changed files$" text))
                  (should (string-match-p "item.txt" text))
                  (should-not (string-match-p marker text))))))
        (when (get-buffer dsh-bridge-inspector-buffer-name)
          (kill-buffer dsh-bridge-inspector-buffer-name))
        (delete-directory workspace t))))))

(ert-deftest dsh-bridge-it-activity-toggle-while-waiting ()
  "Toggling activity on while the post-send placeholder is up shows activity.
The view waits on a just-started turn whose first step is reasoning plus a
tool call and no text.  With activity off its frames are ignored, so the
placeholder stays up; the toggle must work from that state and fold in the
activity the host already serves, without waiting for the first reply."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock
     (vector
      (list :kind "reasoning"
            :text "Think before asking."
            :toolCall (list :name "ask_user_question"
                            :arguments (list :questions
                                             (vector (list :id "q1"
                                                           :question "Proceed?"
                                                           :options (vector (list :label "Go")))))))
      (list :kind "text" :text "Done after the answer.")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory)))
          (dsh-bridge-view-activity nil))
      (dsh-bridge-it--notifications-start)
      ;; Park the view in the post-send waiting state for the turn the direct
      ;; send below starts.  `--prompt-send' is racy here: its blocking POST
      ;; can already see the turn's synthetic activity record, which makes the
      ;; send path fill the view instead of waiting.
      (with-current-buffer (get-buffer-create "*dsh-bridge-output*")
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session session-id)
        (dsh-bridge--view-waiting-fill session-id nil))
      (dsh-bridge-it--post "/dsh-bridge/send"
                           (list (cons 'text "Go.") (cons 'sessionId session-id)))
      (should (dsh-bridge-it--wait
               (lambda () (assoc session-id dsh-bridge--pending-questions))
               30000))
      (with-current-buffer (dsh-bridge-it--view session-id)
        (should dsh-bridge--view-waiting)
        (should-not dsh-bridge--view-activity)
        (should-not (string-match-p "Think before asking" (buffer-string)))
        ;; Toggling on from the placeholder folds the activity in.
        (dsh-bridge-view-toggle-activity)
        (should dsh-bridge--view-activity)
        (should-not dsh-bridge--view-waiting)
        (should (string-match-p "Think before asking" (buffer-string)))
        (should (string-match-p "ask_user_question" (buffer-string))))
      (dsh-bridge-it--answer-pending session-id "Go"))))

;;; Plan mode and goals against a live host
;;
;; The unit suite drives these commands with `dsh-bridge--request' and
;; `dsh-bridge--plan-goal-refresh' stubbed, so it never sees the wire shape of
;; the report a command reads or the route and payload it posts.  These seats
;; drive the real commands from a real DSH-Prompt buffer against the fixture,
;; and check three views of the result at every step: the host's own report,
;; the caches behind the header cells and menu items, and the message the
;; command reports.

(defun dsh-bridge-it--report (session-id)
  "SESSION-ID's live `/session' report alist, or nil on a failed read."
  (let ((result (dsh-bridge--request
                 "GET" (dsh-bridge--path "/session" session-id) nil)))
    (and (eq (car result) 200) (cdr result))))

(defun dsh-bridge-it--host-goal (session-id)
  "SESSION-ID's goal section from its live report, or nil."
  (alist-get 'goal (dsh-bridge-it--report session-id)))

(defun dsh-bridge-it--cached-goal (session-id)
  "SESSION-ID's cached goal section, or nil."
  (cdr (assoc session-id dsh-bridge--session-goal)))

(defun dsh-bridge-it--messages (thunk)
  "Run THUNK, returning the list of `message' strings it reported."
  (let (messages)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
      (funcall thunk))
    messages))

(defun dsh-bridge-it--message-some (pattern messages)
  "Whether some string in MESSAGES matches PATTERN."
  (seq-some (lambda (message) (string-match-p pattern message)) messages))

(defun dsh-bridge-it--cell-text (cell)
  "The string parts of a header CELL concatenated, or \"\".
A header cell mixes its strings with markers (e.g. an untruncatable
suffix), so it cannot be concatenated wholesale."
  (apply #'concat (seq-filter #'stringp cell)))

(defmacro dsh-bridge-it--with-prompt (session-id &rest body)
  "Run BODY inside the real DSH-Prompt buffer bound to SESSION-ID.
This is the path every plan/goal command resolves its target through."
  (declare (indent 1) (debug t))
  `(let ((dsh-bridge-default-session ,session-id))
     (dsh-bridge-prompt)
     (with-current-buffer (dsh-bridge--prompt-buffer ,session-id)
       ,@body)))

(ert-deftest dsh-bridge-it-goal-lifecycle ()
  "The goal commands create, edit, pause, resume, toggle, and clear a goal.
Driven from a live DSH-Prompt buffer: `set' must work on a session with no
goal at all (it is the one operation that does not require a current goal),
while every other operation must refuse without one.  Each step is checked
against the host's report, the cached goal the header cell and menu render,
and the message the command reports."
  (dsh-bridge-it--with-goal-fixture
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--with-prompt session-id
        (should-not (dsh-bridge-it--host-goal session-id))

        ;; Create: the host reports `created', and Emacs reports the
        ;; objective it just read.
        (let ((messages (dsh-bridge-it--messages
                         (lambda ()
                           (cl-letf (((symbol-function 'read-string)
                                      (lambda (&rest _) "ship it")))
                             (dsh-bridge-set-goal))))))
          (should (dsh-bridge-it--message-some "goal set: ship it" messages)))
        (let ((goal (dsh-bridge-it--host-goal session-id)))
          (should (equal (alist-get 'objective (alist-get 'goal goal)) "ship it"))
          (should (equal (alist-get 'phase (alist-get 'goal goal)) "active"))
          (should (equal (alist-get 'activation goal) "armed")))
        ;; The cache the header renders agrees, and the same read seeded the
        ;; plan half (which is what lets the menu answer without refetching).
        (should (equal (alist-get 'objective
                                  (alist-get 'goal
                                             (dsh-bridge-it--cached-goal session-id)))
                       "ship it"))
        (should (assoc session-id dsh-bridge--session-plan))
        (should (string-match-p "active: ship it"
                                (dsh-bridge-it--cell-text
                                 (dsh-bridge--header-goal-cell session-id))))
        (setq dsh-bridge--sessions-cache
              (alist-get 'sessions (cdr (dsh-bridge--request "GET" "/sessions" nil))))
        (should (dsh-bridge--menu-goal-available))

        ;; Edit: the round cap rides along as an extra payload field.
        (let ((messages (dsh-bridge-it--messages
                         (lambda ()
                           (cl-letf (((symbol-function 'read-string)
                                      (lambda (&rest _) "ship it now"))
                                     ((symbol-function 'read-number)
                                      (lambda (&rest _) 12)))
                             (dsh-bridge-set-goal 4))))))
          (should (dsh-bridge-it--message-some "goal updated: ship it now" messages)))
        (let ((snapshot (alist-get 'goal (dsh-bridge-it--host-goal session-id))))
          (should (equal (alist-get 'objective snapshot) "ship it now"))
          (should (equal (alist-get 'maxGoalRounds snapshot) 12)))

        ;; An unchanged objective with no cap sends nothing.
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "ship it now")))
          (should (dsh-bridge-it--message-some
                   "goal unchanged" (dsh-bridge-it--messages #'dsh-bridge-set-goal))))

        ;; Pause disarms; resume rearms.
        (should (dsh-bridge-it--message-some
                 "goal paused" (dsh-bridge-it--messages #'dsh-bridge-pause-goal)))
        (let ((goal (dsh-bridge-it--host-goal session-id)))
          (should (equal (alist-get 'phase (alist-get 'goal goal)) "paused"))
          (should (equal (alist-get 'activation goal) "disarmed")))
        (should (equal (alist-get 'phase
                                  (alist-get 'goal
                                             (dsh-bridge-it--cached-goal session-id)))
                       "paused"))
        (should (equal (dsh-bridge-it--cell-text
                        (dsh-bridge--header-goal-cell session-id))
                       "paused: ship it now"))
        (should (dsh-bridge-it--message-some
                 "goal resumed" (dsh-bridge-it--messages #'dsh-bridge-resume-goal)))
        (should (equal (alist-get 'activation (dsh-bridge-it--host-goal session-id))
                       "armed"))

        ;; toggle-goal pauses an armed active goal, and resumes it next time.
        (should (dsh-bridge-it--message-some
                 "goal paused" (dsh-bridge-it--messages #'dsh-bridge-toggle-goal)))
        (should (dsh-bridge-it--message-some
                 "goal resumed" (dsh-bridge-it--messages #'dsh-bridge-toggle-goal)))

        ;; Clear, then a goal-requiring operation refuses without one.  The
        ;; cache keeps a known-absent entry, so the header cell is hidden
        ;; without the session reading as unseeded.
        (let ((messages (dsh-bridge-it--messages
                         (lambda ()
                           (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                             (dsh-bridge-clear-goal))))))
          (should (dsh-bridge-it--message-some "goal cleared" messages)))
        (should-not (dsh-bridge-it--host-goal session-id))
        (should (assoc session-id dsh-bridge--session-goal))
        (should-not (dsh-bridge-it--cached-goal session-id))
        (should-not (dsh-bridge--header-goal-cell session-id))
        (should-error (dsh-bridge-pause-goal) :type 'user-error)))))

(ert-deftest dsh-bridge-it-toggle-plan-mode ()
  "Toggling plan mode from a live prompt buffer drives the preset controller.
The command reads the report over the wire, POSTs the toggle, re-reads it,
and reports; the cached plan section behind the header cell and the menu's
Plan Mode item, and the host's own report, all follow."
  (dsh-bridge-it--with-fixture
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--with-prompt session-id
        ;; The standard preset mounts plan mode, off.
        (let ((plan (alist-get 'plan (dsh-bridge-it--report session-id))))
          (should (consp plan))
          (should-not (dsh-bridge--plan-effective plan)))
        ;; On.  The outcome may be committed or queued until the next step,
        ;; so assert the wanted direction rather than the committed flag.
        (should (dsh-bridge-it--message-some
                 "plan mode on" (dsh-bridge-it--messages #'dsh-bridge-toggle-plan-mode)))
        (should (dsh-bridge--plan-effective
                 (cdr (assoc session-id dsh-bridge--session-plan))))
        (should (dsh-bridge--plan-effective
                 (alist-get 'plan (dsh-bridge-it--report session-id))))
        (should (string-match-p "plan"
                                (dsh-bridge-it--cell-text
                                 (dsh-bridge--header-plan-cell session-id))))
        (should (dsh-bridge--menu-plan-available))
        ;; Off again.
        (should (dsh-bridge-it--message-some
                 "plan mode off" (dsh-bridge-it--messages #'dsh-bridge-toggle-plan-mode)))
        (should-not (dsh-bridge--plan-effective
                     (cdr (assoc session-id dsh-bridge--session-plan))))
        (should-not (dsh-bridge--plan-effective
                     (alist-get 'plan (dsh-bridge-it--report session-id))))))))

(ert-deftest dsh-bridge-it-goal-frames-refresh-the-cache ()
  "A goal mutated out of band reaches Emacs over the SSE frames alone.
Nothing here drives an Emacs command: the goal is created and then paused
straight through the host's own routes, so the caches and the header cell
can move only if the live `goal' frame (and the phase change it carries) is
delivered and folded.  Waiting for the response headers first avoids racing
the stream's connect, since the frames are not replayed."
  (dsh-bridge-it--with-goal-fixture
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--notifications-start)
      (should (dsh-bridge-it--wait
               (lambda () dsh-bridge--notifications-headers-done) 15000))
      (dsh-bridge-it--post "/dsh-bridge/goal/set"
                           (list (cons 'sessionId session-id)
                                 (cons 'objective "frame it")))
      (should (dsh-bridge-it--wait
               (lambda ()
                 (equal (alist-get 'objective
                                   (alist-get 'goal
                                              (dsh-bridge-it--cached-goal session-id)))
                        "frame it"))
               15000))
      (should (string-match-p "active: frame it"
                              (dsh-bridge-it--cell-text
                               (dsh-bridge--header-goal-cell session-id))))
      ;; The pause reaches the cache as the phase change it is.
      (dsh-bridge-it--post "/dsh-bridge/goal/pause"
                           (list (cons 'sessionId session-id)))
      (should (dsh-bridge-it--wait
               (lambda ()
                 (equal (alist-get 'phase
                                   (alist-get 'goal
                                              (dsh-bridge-it--cached-goal session-id)))
                        "paused"))
               15000))
      (should (equal (dsh-bridge-it--cell-text
                      (dsh-bridge--header-goal-cell session-id))
                     "paused: frame it")))))

(ert-deftest dsh-bridge-it-queue-history ()
  "The prompt history surfaces a live queue, and steer/withdraw act by id.
A hanging turn parks two queued prompts and one steering prompt; M-p from
the draft reaches the prelude, C-c C-w withdraws the first queued prompt
while keeping its text as the draft, and C-c C-t steers the second.  The
host's /prompt responses prove the exact occurrences were mutated."
  (dsh-bridge-it--with-fixture
    (dsh-bridge-it--script-mock (vector (list :kind "hang")))
    (let ((session-id (dsh-bridge-it--create-session
                       (expand-file-name "../" dsh-bridge-it--directory))))
      (dsh-bridge-it--send-text session-id "Never finish.")
      ;; Wait until the hanging turn is running, so later sends park.
      (should (dsh-bridge-it--wait
               (lambda ()
                 (let* ((rows (alist-get 'sessions
                                         (dsh-bridge-it--get "/dsh-bridge/sessions")))
                        (row (seq-find
                              (lambda (candidate)
                                (equal (alist-get 'id candidate) session-id))
                              rows)))
                   (and row (eq (alist-get 'running row) t))))
               20000))
      (with-current-buffer (dsh-bridge--prompt-buffer session-id)
        (dsh-bridge-send-text "first queued")
        (dsh-bridge-send-text "second queued")
        (dsh-bridge-send-text "steer me" nil nil 'steer))
      ;; The prelude is steering first, then queued FIFO.
      (with-current-buffer (dsh-bridge--prompt-buffer session-id)
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "steer me"))
        (should (string-match-p
                 "steering"
                 (substring-no-properties (dsh-bridge--prompt-history-position))))
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "first queued"))
        (should (string-match-p
                 "queued 1/2"
                 (substring-no-properties (dsh-bridge--prompt-history-position))))
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "second queued"))
        (should (string-match-p
                 "queued 2/2"
                 (substring-no-properties (dsh-bridge--prompt-history-position))))
        ;; Withdraw the first queued prompt; its text stays as the draft.
        (dsh-bridge-prompt-next-history)
        (should (equal (buffer-string) "first queued"))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
          (dsh-bridge-prompt-withdraw))
        (should (equal (buffer-string) "first queued"))
        (should (null dsh-bridge--prompt-walk))
        (should (buffer-modified-p))
        ;; Its queue count drops; the steering count is unchanged.
        (should (equal (cdr (assoc session-id dsh-bridge--session-queue-counts))
                       '(1 . 1)))
        ;; The refreshed prelude now has one queued prompt left.
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "steer me"))
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "second queued"))
        (dsh-bridge-prompt-steer)
        (should (equal (cdr (assoc session-id dsh-bridge--session-queue-counts))
                       '(0 . 2)))
        (should (string-match-p
                 "steering"
                 (substring-no-properties (dsh-bridge--prompt-history-position)))))
      ;; The host agrees: the first queued text is gone and both survivors
      ;; are steering.
      (let ((items (seq-filter
                    (lambda (item) (alist-get 'placement item))
                    (dsh-bridge-it--prompt-entries session-id))))
        (should (equal (mapcar (lambda (item) (alist-get 'text item))
                               items)
                       '("steer me" "second queued")))
        (should (equal (mapcar (lambda (item) (alist-get 'placement item))
                               items)
                       '("steering" "steering")))))))

(provide 'dsh-bridge-it)
;;; dsh-bridge-it.el ends here
