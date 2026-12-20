;;; dsh-bridge-tests.el --- ERT tests for dsh-bridge -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Chong Yidong <cyd@stupidchicken.com>
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Run with:
;;   emacs --batch -L emacs -l emacs/dsh-bridge-tests.el \
;;         -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'dsh-bridge)

;;; Low-level HTTP plumbing

(ert-deftest dsh-bridge-path-no-session ()
  (should (equal (dsh-bridge--path "/output" nil) "/output")))

(ert-deftest dsh-bridge-path-with-session ()
  (should (equal (dsh-bridge--path "/output" "session-1")
                 "/output?sessionId=session-1")))

(defmacro dsh-bridge-test--with-token-file (content &rest body)
  "Run BODY with `dsh-bridge-token-file' bound to a temp file holding CONTENT."
  (declare (indent 1))
  `(let* ((file (make-temp-file "dsh-bridge-token"))
          (dsh-bridge-token-file file))
     (unwind-protect
         (progn
           (with-temp-file file (insert ,content))
           ,@body)
       (delete-file file))))

(defmacro dsh-bridge-test--with-prompt-session (session-id &rest body)
  "Run BODY in a DSH-Prompt buffer bound to SESSION-ID.
`dsh-bridge-send-text' resolves its target from the invoking buffer, so a
test that needs a particular session must run inside such a buffer."
  (declare (indent 1))
  `(with-temp-buffer
     (dsh-bridge-prompt-mode)
     (setq-local dsh-bridge--prompt-session ,session-id)
     ,@body))

(defun dsh-bridge-test--install-walk (session index pending draft)
  "Install a prompt-history walk for SESSION with INDEX, PENDING, DRAFT."
  (setq-local dsh-bridge--prompt-walk
              (list :session session :index index
                    :pending (copy-tree pending) :draft draft)))

(ert-deftest dsh-bridge-extra-headers-with-token ()
  (dsh-bridge-test--with-token-file "secret"
    (should (equal (dsh-bridge--extra-headers nil)
                   '(("Authorization" . "Bearer secret"))))))

(ert-deftest dsh-bridge-extra-headers-with-payload-and-token ()
  (dsh-bridge-test--with-token-file "secret"
    (should (equal (dsh-bridge--extra-headers '((text . "x")))
                   '(("Content-Type" . "application/json")
                     ("Authorization" . "Bearer secret"))))))

(ert-deftest dsh-bridge-extra-headers-no-token ()
  (let ((dsh-bridge-token-file "/nonexistent/dsh-bridge-token"))
    (should (equal (dsh-bridge--extra-headers nil) nil))))

(ert-deftest dsh-bridge-extra-headers-token-is-unibyte ()
  ;; A multibyte (even pure-ASCII) token header value poisons url-http's
  ;; request concatenation: a body containing non-ASCII bytes then fails
  ;; with "Multibyte text in HTTP request" (bug#23750).  The token is read
  ;; from the file as multibyte text, then coerced to unibyte.
  (dsh-bridge-test--with-token-file "secret"
    (dolist (pair (dsh-bridge--extra-headers '((text . "x"))))
      (should-not (multibyte-string-p (car pair)))
      (should-not (multibyte-string-p (cdr pair))))))

(ert-deftest dsh-bridge-error-message-http-status ()
  (should (equal (dsh-bridge--error-message nil 401 '((error . "unauthorized")))
                 "HTTP 401: unauthorized")))

(ert-deftest dsh-bridge-error-message-transport ()
  (should (equal (dsh-bridge--error-message '(:error "connection refused") nil nil)
                 "request failed: connection refused")))

(ert-deftest dsh-bridge-error-message-body-error ()
  (should (equal (dsh-bridge--error-message nil 200 '((error . "boom"))) "boom")))

(ert-deftest dsh-bridge-error-message-success ()
  (should (equal (dsh-bridge--error-message nil 200 '((ok . t))) nil)))

(ert-deftest dsh-bridge-extra-headers-token-trailing-newline ()
  "A trailing newline in the token file is trimmed."
  (dsh-bridge-test--with-token-file "secret\n"
    (should (equal (dsh-bridge--extra-headers nil)
                   '(("Authorization" . "Bearer secret"))))))

(defmacro dsh-bridge-test--with-http (retrieve &rest body)
  "Run BODY with the HTTP plumbing stubbed for `dsh-bridge--http'.
RETRIEVE replaces `url-retrieve-synchronously'; `dsh-bridge--parse-response'
reports a 200 with the JSON body `{\"ok\":true}'; the plugin check and the
SSE listener are disabled."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'url-retrieve-synchronously) ,retrieve)
             ((symbol-function 'dsh-bridge--parse-response)
              (lambda (_buffer) (cons 200 "{\"ok\":true}")))
             ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
             ((symbol-function 'dsh-bridge-notifications-start) #'ignore))
     ,@body))

(defun dsh-bridge-test--mock-response (status body)
  "Return a mock url-http response buffer with STATUS and BODY."
  (let ((buf (generate-new-buffer " *dsh-bridge-mock*")))
    (with-current-buffer buf
      (insert (format "HTTP/1.1 %s OK\r\n\r\n" status))
      (insert body)
      (set (make-local-variable 'url-http-response-status) status))
    buf))

(defmacro dsh-bridge-test--with-http-async (retrieve &rest body)
  "Run BODY with the asynchronous HTTP plumbing stubbed.
RETRIEVE replaces `url-retrieve'; the plugin check and the SSE listener
are disabled."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'url-retrieve) ,retrieve)
             ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
             ((symbol-function 'dsh-bridge-notifications-start) #'ignore))
     ,@body))

(defun dsh-bridge-test--mock-async-response (status body &optional plist)
  "Return a `url-retrieve' stub answering with a STATUS/BODY response.
The callback runs with the response buffer current and receives PLIST as
its status argument, emulating the `:error' tagging `url-http' adds to an
HTTP error such as a 409."
  (lambda (_url callback &rest _)
    (let ((buffer (dsh-bridge-test--mock-response status body)))
      (with-current-buffer buffer
        (funcall callback plist))
      buffer)))

(ert-deftest dsh-bridge-http-success ()
  "`--http' returns (nil BODY STATUS), and `--request' parses the body
into the (STATUS . ALIST) pair — through the real `--parse-response'."
  (cl-letf (((symbol-function 'url-retrieve-synchronously)
             (lambda (&rest _)
               (dsh-bridge-test--mock-response 200 "{\"ok\":true}")))
            ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
            ((symbol-function 'dsh-bridge-notifications-start) #'ignore))
    (should (equal (dsh-bridge--http "GET" "/x" nil)
                   (list nil "{\"ok\":true}" 200)))
    (should (equal (dsh-bridge--request "GET" "/x" nil)
                   (cons 200 '((ok . t)))))))

(ert-deftest dsh-bridge-http-timeout ()
  "A nil retrieval becomes a timeout: an `:error' plist for `--http', and
(nil . nil) for `--request'."
  (dsh-bridge-test--with-http (lambda (&rest _) nil)
    (should (equal (dsh-bridge--http "GET" "/x" nil)
                   (list '(:error "request timed out") nil nil)))
    (should (equal (dsh-bridge--request "GET" "/x" nil) (cons nil nil)))))

(ert-deftest dsh-bridge-http-survives-dead-buffer-gc ()
  "A response marked dead survives the buffer GC of a nested request.
A 204 marks its buffer dead; `url-gc-dead-buffers' at the entry of any
request started while the synchronous caller waits would collect it
first.  The bridge suppresses that collection for the wait, parses the
response, and returns its status and body."
  (let ((buffer (dsh-bridge-test--mock-response 204 "")))
    (unwind-protect
        (cl-letf (((symbol-function 'url-retrieve-synchronously)
                   (lambda (&rest _)
                     (url-mark-buffer-as-dead buffer)
                     ;; What a timer-driven nested request does at its entry.
                     (url-gc-dead-buffers)
                     buffer))
                  ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
                  ((symbol-function 'dsh-bridge-notifications-start) #'ignore))
          (should (equal (dsh-bridge--http "GET" "/x" nil)
                         (list nil "" 204))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (setq url-dead-buffer-list (delq buffer url-dead-buffer-list)))))

(ert-deftest dsh-bridge-http-signaled-error-is-not-a-signal ()
  "A signaled retrieval error becomes an `:error' plist, and `--request'
reports (nil . nil) instead of letting the signal escape."
  (dsh-bridge-test--with-http (lambda (&rest _) (error "boom"))
    (should (equal (dsh-bridge--http "GET" "/x" nil)
                   (list '(:error "boom") nil nil)))
    (should (equal (dsh-bridge--request "GET" "/x" nil) (cons nil nil)))))

(ert-deftest dsh-bridge-http-401-clears-status-cache ()
  "A 401/404 response clears the cached bridge status, for both wrappers."
  (let ((dsh-bridge--bridge-status-cache 'running))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _) (generate-new-buffer " *dsh-bridge-test-http*")))
              ((symbol-function 'dsh-bridge--parse-response)
               (lambda (_buffer) (cons 401 "")))
              ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
              ((symbol-function 'dsh-bridge-notifications-start) #'ignore))
      (should (equal (dsh-bridge--request "GET" "/x" nil) (cons 401 nil)))
      (should (null dsh-bridge--bridge-status-cache)))))

(ert-deftest dsh-bridge-http-async-success ()
  "`--http-async' reports the response triple, and `--request-async' folds
it into the same (STATUS . ALIST) pair as the synchronous wrappers."
  (dsh-bridge-test--with-http-async
      (dsh-bridge-test--mock-async-response 200 "{\"ok\":true}")
    (let (seen)
      (dsh-bridge--http-async
       "GET" "/x" nil
       (lambda (url-status body status)
         (setq seen (list url-status body status))))
      (should (equal seen (list nil "{\"ok\":true}" 200))))
    (let (seen)
      (dsh-bridge--request-async
       "GET" "/x" nil (lambda (result) (setq seen result)))
      (should (equal seen (cons 200 '((ok . t))))))))

(ert-deftest dsh-bridge-http-async-http-error-is-a-response ()
  "A 409's `:error' status plist must not shadow its readable body.
The sync path's callback ignores the plist for the same reason."
  (dsh-bridge-test--with-http-async
      (dsh-bridge-test--mock-async-response
       409 "{\"error\":\"busy\"}" '(:error (error http 409)))
    (let (seen)
      (dsh-bridge--request-async
       "GET" "/x" nil (lambda (result) (setq seen result)))
      (should (equal seen (cons 409 '((error . "busy"))))))))

(ert-deftest dsh-bridge-http-async-signaled-error ()
  "A failure to even start the request becomes an `:error' plist, and
`--request-async' reports (nil . nil) instead of letting the signal escape."
  (dsh-bridge-test--with-http-async (lambda (&rest _) (error "boom"))
    (let (seen)
      (dsh-bridge--http-async
       "GET" "/x" nil
       (lambda (url-status body status)
         (setq seen (list url-status body status))))
      (should (equal seen (list '(:error "boom") nil nil))))
    (let (seen)
      (dsh-bridge--request-async
       "GET" "/x" nil (lambda (result) (setq seen result)))
      (should (equal seen (cons nil nil))))))

(ert-deftest dsh-bridge-http-async-unhandled-url ()
  "A nil `url-retrieve' (no loader for the URL) reports an `:error'
instead of leaving the callback to never run."
  (dsh-bridge-test--with-http-async (lambda (&rest _) nil)
    (let (seen)
      (dsh-bridge--http-async
       "GET" "/x" nil
       (lambda (url-status body status)
         (setq seen (list url-status body status))))
      (should (equal seen (list '(:error "request not handled") nil nil))))))

(ert-deftest dsh-bridge-http-async-401-clears-status-cache ()
  "A 401/404 response clears the cached bridge status on the async path too."
  (let ((dsh-bridge--bridge-status-cache 'running) (seen nil))
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (_url callback &rest _)
                 (let ((buffer (generate-new-buffer " *dsh-bridge-test-http*")))
                   (with-current-buffer buffer
                     (funcall callback nil))
                   buffer)))
              ((symbol-function 'dsh-bridge--parse-response)
               (lambda (_buffer) (cons 401 "")))
              ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
              ((symbol-function 'dsh-bridge-notifications-start) #'ignore))
      (dsh-bridge--request-async
       "GET" "/x" nil (lambda (result) (setq seen result))))
    (should (equal seen (cons 401 nil)))
    (should (null dsh-bridge--bridge-status-cache))))

;;; Targeting: the effective-session rule and the pinned target

(ert-deftest dsh-bridge-effective-session-default-only ()
  "With no buffer session, the effective session is the pinned target."
  (let ((dsh-bridge-pinned-target "s1"))
    (with-temp-buffer
      (should (equal (dsh-bridge--effective-session) "s1")))))

(ert-deftest dsh-bridge-effective-session-nil-without-default ()
  "With no buffer session and no pinned target, the effective session is nil
(last-active)."
  (let ((dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (should (null (dsh-bridge--effective-session))))))

(ert-deftest dsh-bridge-effective-session-prompt-binding-wins ()
  "A prompt-buffer binding beats the pinned target."
  (let ((dsh-bridge-pinned-target "default"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "bound")
      (should (equal (dsh-bridge--effective-session) "bound")))))

(ert-deftest dsh-bridge-effective-session-output-content-wins ()
  "The output buffer's shown session beats the pinned target."
  (let ((dsh-bridge-pinned-target "default"))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "shown")
      (should (equal (dsh-bridge--effective-session) "shown")))))

(ert-deftest dsh-bridge-pin-target-local ()
  "`dsh-bridge-pin-target' sets the Emacs-side default directly and
never POSTs /select (the host pin is gone)."
  (let ((dsh-bridge-pinned-target "old") (posts nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (method path _payload)
                 (when (equal method "POST") (push path posts))
                 (cons 200 (list (cons 'sessions nil))))))
      (dsh-bridge-pin-target "new"))
    (should (equal dsh-bridge-pinned-target "new"))
    (should-not (member "/select" posts))))

(ert-deftest dsh-bridge-unpin-target-local ()
  "`dsh-bridge-unpin-target' clears the pinned target, no host
round-trip."
  (let ((dsh-bridge-pinned-target "pinned"))
    (dsh-bridge-unpin-target))
  (should (null dsh-bridge-pinned-target)))

(ert-deftest dsh-bridge-pin-target-offers-saved-sessions ()
  "Completion offers live and saved sessions, and only sessions."
  (let ((table-seen nil)
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "live-1") (title . "A") (live . t) (cwd . "/a"))
                         ((id . "saved-1") (title . "B") (live . nil) (cwd . "/b"))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _rest)
                 (setq table-seen table)
                 "A")))
      (call-interactively #'dsh-bridge-pin-target))
    (should (equal (all-completions "" table-seen) '("A" "B")))))

(ert-deftest dsh-bridge-pin-target-refuses-archived ()
  "An archived session cannot become the pinned target.
The pin names the session the context-free commands act on, and every
run-oriented command refuses an archived session."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--sessions-cache
         '(((id . "a1") (title . "Arch") (archived . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--refresh-sessions-buffer)
               (lambda () nil)))
      (let ((caught (should-error (dsh-bridge-pin-target "a1")
                                  :type 'user-error)))
        (should (string-match-p "is archived; unarchive it first"
                                (error-message-string caught)))))
    (should (null dsh-bridge-pinned-target))))

(ert-deftest dsh-bridge-pin-target-refuses-nil ()
  "A pin must name a session: nil is refused, never silently cleared.
Clearing is `dsh-bridge-unpin-target'."
  (let ((dsh-bridge-pinned-target "s1"))
    (should-error (dsh-bridge-pin-target nil) :type 'user-error)
    (should (equal dsh-bridge-pinned-target "s1"))))

(ert-deftest dsh-bridge-pin-target-allows-uncached-session ()
  "A pin whose session has no cached row binds: absence proves nothing.
A failed persistence listing drops every cold row, and a cold session is
a legal pin."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "Other")))))
    (cl-letf (((symbol-function 'dsh-bridge--refresh-sessions-buffer)
               (lambda () nil)))
      (dsh-bridge-pin-target "gone-1"))
    (should (equal dsh-bridge-pinned-target "gone-1"))))

(ert-deftest dsh-bridge-dispatcher-header-labels ()
  "The dispatcher header renders the focus from the record alone.
A leading space (protecting the status glyph from the menu cursor) is
present iff the indicator style produces a glyph.  The `(i/n)' position
is shown only while unpinned and only for a focus inside a multi-session
cycle set, and provenance is never rendered."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (live . t) (running . t))))
        ;; The tracker outranks the row's `running' flag for a live session,
        ;; so the idle glyph below proves the tracker entry is consulted.
        (dsh-bridge--session-status '(("s1" idle)))
        (dsh-bridge-status-indicator 'geometric)
        (dsh-bridge--dispatcher-roster 'ok)
        (dsh-bridge--focus-cycle '("s1")))
    ;; A focus from the invoking buffer: plain label.
    (let ((dsh-bridge--focus '("s1" . buffer)))
      ;; string-equal: the glyph carries face properties.
      (should (string-equal (dsh-bridge--dispatcher-header) " \u25cf T")))
    ;; An advisory focus renders exactly like a confirmed one: provenance is
    ;; machinery, not display.
    (let ((dsh-bridge--focus '("s1" . advisory)))
      (should (string-equal (dsh-bridge--dispatcher-header) " \u25cf T")))
    ;; A pinned focus announces itself, bracketed, with no position.
    (let ((dsh-bridge--focus '("s1" . pinned)))
      (should (string-equal (dsh-bridge--dispatcher-header) " \u25cf T [pinned]")))
    ;; A multi-session cycle set adds the focus's position.
    (let ((dsh-bridge--focus-cycle '("s2" "s1" "s3"))
          (dsh-bridge--sessions-cache
           '(((id . "s1") (title . "T") (live . t) (running . t))
             ((id . "s2") (title . "U") (live . t))
             ((id . "s3") (title . "V") (live . t)))))
      (let ((dsh-bridge--focus '("s1" . cycled)))
        (should (string-equal (dsh-bridge--dispatcher-header) " \u25cf T (2/3)")))
      ;; A pinned focus suppresses the position even in a large set.
      (let ((dsh-bridge--focus '("s1" . pinned)))
        (should (string-equal (dsh-bridge--dispatcher-header) " \u25cf T [pinned]"))))
    ;; No sessions: the header says so instead of staying blank, and an
    ;; unreachable host has its own line.
    (let ((dsh-bridge--focus nil)
          (dsh-bridge--dispatcher-roster 'empty))
      (should (string-equal (dsh-bridge--dispatcher-header) "no sessions")))
    (let ((dsh-bridge--focus nil)
          (dsh-bridge--dispatcher-roster 'unreachable))
      (should (string-equal (dsh-bridge--dispatcher-header) "host unreachable")))
    (let ((dsh-bridge--focus nil)
          (dsh-bridge--dispatcher-roster nil)
          (dsh-bridge--sessions-cache nil))
      (should (string-equal (dsh-bridge--dispatcher-header) "no sessions")))
    ;; A focus outside the cycle snapshot (pinned from outside the roster)
    ;; shows its label without a position; its status is simply unknown.
    (let ((dsh-bridge--focus '("s9" . pinned)))
      (should (string-equal (dsh-bridge--dispatcher-header) " ○ s9 [pinned]")))
    ;; With indicator style `none' there is no glyph, hence no leading space
    ;; -- for an unpinned focus either.
    (let ((dsh-bridge-status-indicator 'none)
          (dsh-bridge--focus '("s1" . pinned)))
      (should (string-equal (dsh-bridge--dispatcher-header) "T [pinned]")))
    (let ((dsh-bridge-status-indicator 'none)
          (dsh-bridge--focus '("s1" . cycled)))
      (should (string-equal (dsh-bridge--dispatcher-header) "T")))))

(ert-deftest dsh-bridge-dispatcher-focus-resolution ()
  "The dispatcher's focus resolves pin, then buffer binding, then advisory.
The pinned target wins over the invoking buffer's own binding; without a
pin the buffer binding wins; with neither, the focus is only an advisory
last-active guess."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t) (lastActive . 10))
           ((id . "s2") (title . "T2") (live . t) (lastActive . 20))))
        (dsh-bridge--last-resolved-active nil)
        (dsh-bridge--dispatcher-roster nil)
        (dsh-bridge--focus nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      ;; Pin beats the buffer binding.
      (let ((dsh-bridge-pinned-target "s2"))
        (dsh-bridge--dispatcher-init nil)
        (should (equal (car dsh-bridge--focus) "s2"))
        (should (eq (cdr dsh-bridge--focus) 'pinned)))
      ;; Buffer binding beats the advisory guess.
      (let ((dsh-bridge-pinned-target nil))
        (dsh-bridge--dispatcher-init nil)
        (should (equal (car dsh-bridge--focus) "s1"))
        (should (eq (cdr dsh-bridge--focus) 'buffer)))
      ;; With neither, the newest live session is only an advisory guess.
      (setq-local dsh-bridge--prompt-session nil)
      (let ((dsh-bridge-pinned-target nil))
        (dsh-bridge--dispatcher-init nil)
        (should (equal (car dsh-bridge--focus) "s2"))
        (should (eq (cdr dsh-bridge--focus) 'advisory)))
      ;; The host's recorded resolution outranks the local cache.
      (let ((dsh-bridge-pinned-target nil)
            (dsh-bridge--last-resolved-active '("s1" . "T1")))
        (dsh-bridge--dispatcher-init nil)
        (should (equal (car dsh-bridge--focus) "s1")))
      ;; Nothing names a session: no focus, so the header explains itself.
      (let ((dsh-bridge-pinned-target nil)
            (dsh-bridge--last-resolved-active nil)
            (dsh-bridge--sessions-cache nil))
        ;; The empty cache makes the init fetch; stub the host out.
        (cl-letf (((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
                  ((symbol-function 'dsh-bridge--fetch-sessions)
                   (lambda () (cons 200 nil))))
          (dsh-bridge--dispatcher-init nil)
          (should (null dsh-bridge--focus))))
      ;; A pin does not depend on the roster: an unreachable host must
      ;; not drop the focus the user explicitly set.
      (let ((dsh-bridge-pinned-target "s2")
            (dsh-bridge--sessions-cache nil))
        (cl-letf (((symbol-function 'dsh-bridge--ensure-plugin) #'ignore)
                  ((symbol-function 'dsh-bridge--fetch-sessions)
                   (lambda () (cons nil nil))))
          (dsh-bridge--dispatcher-init nil)
          (should (equal (car dsh-bridge--focus) "s2"))
          (should (eq (cdr dsh-bridge--focus) 'pinned)))))))

(ert-deftest dsh-bridge-cache-last-active-skips-archived ()
  "The last-active default ignores an archived session even while it is live.
Archiving does not dispose a live session's agent, so a roster can report a
session as both `live' and `archived'; it is still not a run target, so the
bridge must not select it as the last-active default."
  (let ((dsh-bridge--sessions-cache
         '(((id . "arch") (live . t) (archived . t) (lastActive . 300))
           ((id . "new") (live . t) (lastActive . 200))
           ((id . "old") (live . t) (lastActive . 100)))))
    ;; The archived session is the newest, but the newest eligible one wins.
    (should (equal (dsh-bridge--cache-last-active) "new")))
  (let ((dsh-bridge--sessions-cache
         '(((id . "arch") (live . t) (archived . t) (lastActive . 300)))))
    ;; Nothing else is live: nil, never the archived session.
    (should (null (dsh-bridge--cache-last-active))))
  (let ((dsh-bridge--sessions-cache
         '(((id . "cold") (live . nil) (lastActive . 400))
           ((id . "arch") (live . t) (archived . t) (lastActive . 300)))))
    ;; A cold row is not live, so it never becomes the live default.
    (should (null (dsh-bridge--cache-last-active)))))

(ert-deftest dsh-bridge-dispatcher-focus-skips-archived-last-active ()
  "An archived session is never the dispatcher's advisory focus.
Archiving can leave the session live, so it otherwise wins the last-active
guess; the focus would then name a session no key can legally act on, and
`r' would open a prompt buffer that every send refuses."
  (let ((dsh-bridge--sessions-cache
         '(((id . "arch") (title . "Arch") (live . t) (archived . t)
            (lastActive . 300))
           ((id . "new") (title . "New") (live . t) (lastActive . 200))))
        (dsh-bridge--last-resolved-active nil)
        (dsh-bridge--dispatcher-roster nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--focus-cycle nil)
        (dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (dsh-bridge--dispatcher-init nil)
      (should (equal dsh-bridge--focus '("new" . advisory)))
      (should (equal dsh-bridge--focus-cycle '("new")))))
  ;; With only the archived session there is no focus at all, and the header
  ;; explains itself instead of naming a dead end.
  (let ((dsh-bridge--sessions-cache
         '(((id . "arch") (title . "Arch") (live . t) (archived . t))))
        (dsh-bridge--last-resolved-active nil)
        (dsh-bridge--dispatcher-roster nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--focus-cycle nil)
        (dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (dsh-bridge--dispatcher-init nil)
      (should (null dsh-bridge--focus))
      (should (equal (dsh-bridge--dispatcher-header) "no sessions")))))

(ert-deftest dsh-bridge-dispatcher-focus-falls-back-outside-menu ()
  "Outside a menu, the focus accessors fall back on the buffer's session.
This keeps the session verbs usable in isolation."
  (let ((dsh-bridge--focus nil)
        (dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should (equal (dsh-bridge--focus-session) "s1")))
    ;; With a menu open, the record answers instead.
    (let ((dsh-bridge--focus '("s2" . advisory)))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (should (equal (dsh-bridge--focus-session) "s2"))))))

(ert-deftest dsh-bridge-session-for-command-without-prefix ()
  "Without a prefix, the chooser reads the command's context.
The open dispatcher's focus wins; otherwise the buffer's own session is
used, so a command works the same inside and outside the menu."
  (let ((dsh-bridge--focus nil)
        (dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should (equal (dsh-bridge--session-for-command "Visit session") "s1")))
    (let ((dsh-bridge--focus (cons "s2" 'cycled)))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (should (equal (dsh-bridge--session-for-command "Visit session")
                       "s2"))))))

(ert-deftest dsh-bridge-session-for-command-prefix-row-wins ()
  "With a prefix argument, a DSH-Sessions row is chosen without prompting.
A prefix in the sessions list therefore selects the row at point rather
than the open menu's focus."
  (let ((dsh-bridge--focus (cons "s2" 'cycled))
        (dsh-bridge-pinned-target nil)
        (current-prefix-arg '(4)))
    (with-temp-buffer
      (dsh-bridge-sessions-mode)
      (let ((inhibit-read-only t))
        (insert (propertize "row" 'tabulated-list-id "s1")))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'dsh-bridge--read-session-id)
                 (lambda (&rest _) (ert-fail "must not prompt for a row")))
                ((symbol-function 'dsh-bridge--focus-session)
                 (lambda (&rest _) (ert-fail "must not use the focus"))))
        (should (equal (dsh-bridge--session-for-command "Visit session")
                       "s1"))))))

(ert-deftest dsh-bridge-session-for-command-prefix-prompts ()
  "With a prefix argument and no row, the user is prompted for a session id.
This holds in an empty DSH-Sessions buffer and outside the sessions list,
where the menu focus is deliberately ignored."
  (let ((dsh-bridge--focus (cons "s2" 'cycled))
        (dsh-bridge-pinned-target nil)
        (current-prefix-arg '(4))
        (asked nil))
    (cl-letf (((symbol-function 'dsh-bridge--read-session-id)
               (lambda (prompt) (setq asked prompt) "s3")))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (should (equal (dsh-bridge--session-for-command "Visit session")
                       "s3")))
      (should (equal asked "Visit session"))
      (with-temp-buffer
        (should (equal (dsh-bridge--session-for-command "Visit session")
                       "s3"))))))

(ert-deftest dsh-bridge-dispatcher-cycle-snapshot ()
  "The cycle set is the non-archived roster, newest first.
Live and cold sessions are both included; an archived row and a row with
no id are excluded.  The snapshot does not follow later cache updates,
so mid-menu SSE traffic cannot reshuffle the positions."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t) (lastActive . 10))
           ((id . "s2") (title . "T2") (live . t) (lastActive . 30))
           ((id . "s3") (title . "T3") (archived . t) (lastActive . 40))
           ((title . "not a session") (lastActive . 50))
           ((id . "s4") (title . "T4") (lastActive . 20))))
        (dsh-bridge--focus-cycle nil))
    (should (equal (dsh-bridge--dispatcher-cycle-init) '("s2" "s4" "s1")))
    (should (equal (dsh-bridge--cycle-index "s4") 1))
    (should (null (dsh-bridge--cycle-index "s3")))
    (should (null (dsh-bridge--cycle-index nil)))
    ;; A later cache change leaves the snapshot alone.
    (setq dsh-bridge--sessions-cache
          '(((id . "s1") (title . "T1") (live . t) (lastActive . 99))))
    (should (equal dsh-bridge--focus-cycle '("s2" "s4" "s1")))))

(ert-deftest dsh-bridge-dispatcher-init-seeds-roster ()
  "The roster seed fetches only when the cache is cold, or when forced.
The fetch is bounded by `dsh-bridge-roster-timeout', and the outcomes --
fetched, host answered with nothing, host unreachable -- are recorded in
`dsh-bridge--dispatcher-roster' for the header."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--dispatcher-roster nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--focus-cycle nil)
        (dsh-bridge-pinned-target nil)
        (dsh-bridge--plugin-diagnosed nil)
        (dsh-bridge--bridge-status-cache 'running)
        (dsh-bridge-timeout 8)
        (dsh-bridge-roster-timeout 1.5)
        (seen-timeout nil)
        (calls 0))
    (cl-letf (((symbol-function 'dsh-bridge--ensure-plugin) #'ignore))
      ;; A cold cache seeds, with the roster timeout bound.
      (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                 (lambda ()
                   (setq calls (1+ calls)
                         seen-timeout dsh-bridge-timeout)
                   (setq dsh-bridge--sessions-cache
                         '(((id . "s1") (title . "T1") (live . t))))
                   (cons 200 dsh-bridge--sessions-cache))))
        (dsh-bridge--dispatcher-init nil)
        (should (eq dsh-bridge--dispatcher-roster 'ok))
        (should (= calls 1))
        (should (= seen-timeout 1.5)))
      ;; A warm cache is taken on faith: no fetch, and no plugin probe.
      (setq calls 0)
      (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                 (lambda () (setq calls (1+ calls)) (cons 200 nil)))
                ((symbol-function 'dsh-bridge--ensure-plugin)
                 (lambda () (error "should not probe on a warm cache"))))
        (dsh-bridge--dispatcher-init nil)
        (should (eq dsh-bridge--dispatcher-roster 'ok))
        (should (= calls 0)))
      ;; The prefix argument forces a refresh even with a warm cache.
      (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                 (lambda ()
                   (setq calls (1+ calls))
                   (cons 200 '(((id . "s1") (title . "T1") (live . t)))))))
        (dsh-bridge--dispatcher-init t)
        (should (eq dsh-bridge--dispatcher-roster 'ok))
        (should (= calls 1)))
      ;; The host answered, and the roster is empty.
      (setq dsh-bridge--sessions-cache nil)
      (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                 (lambda () (cons 200 nil))))
        (dsh-bridge--dispatcher-init nil)
        (should (eq dsh-bridge--dispatcher-roster 'empty)))
      ;; A transport failure is the unreachable story.
      (setq dsh-bridge--sessions-cache nil)
      (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                 (lambda () (cons nil nil))))
        (dsh-bridge--dispatcher-init nil)
        (should (eq dsh-bridge--dispatcher-roster 'unreachable)))
      ;; So is a plugin probe that signals before any fetch happens.
      (setq dsh-bridge--sessions-cache nil
            dsh-bridge--bridge-status-cache nil)
      (cl-letf (((symbol-function 'dsh-bridge--ensure-plugin)
                 (lambda () (error "dsh-bridge: no bridge")))
                ((symbol-function 'dsh-bridge--fetch-sessions)
                 (lambda () (cons 200 nil))))
        (dsh-bridge--dispatcher-init nil)
        (should (eq dsh-bridge--dispatcher-roster 'unreachable))))))

(ert-deftest dsh-bridge-dispatcher-cycling ()
  "Cycling walks the snapshot toward older (M-p) or newer (M-n), wraps,
and confirms an advisory focus.  A pinned menu refuses to cycle and says so.
The snapshot is newest-first, so \"s1\" is the newest and \"s3\" the oldest."
  (let ((dsh-bridge--focus-cycle '("s1" "s2" "s3"))
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t))
           ((id . "s2") (title . "T2") (live . t))
           ((id . "s3") (title . "T3") (live . t))))
        (dsh-bridge--focus '("s1" . advisory)))
    ;; M-p steps one older and confirms the advisory guess in passing.
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "s2"))
    (should (eq (cdr dsh-bridge--focus) 'cycled))
    ;; M-n steps back one newer.
    (dsh-bridge--dispatcher-next)
    (should (equal (car dsh-bridge--focus) "s1"))
    (should (eq (cdr dsh-bridge--focus) 'cycled))
    ;; M-p from the newest walks down the list, not around it.
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "s2"))
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "s3"))
    ;; ... and wraps to the newest from the oldest.
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "s1"))
    ;; M-n wraps to the oldest from the newest.
    (dsh-bridge--dispatcher-next)
    (should (equal (car dsh-bridge--focus) "s3"))
    ;; A pin locks cycling.
    (setq dsh-bridge--focus (cons "s1" 'pinned))
    (dsh-bridge--dispatcher-next)
    (should (equal (car dsh-bridge--focus) "s1"))
    ;; A one-session set cycles nowhere, but still confirms the guess, so
    ;; the cycle keys keep their confirming effect.
    (setq dsh-bridge--focus-cycle '("s1"))
    (setq dsh-bridge--focus (cons "s1" 'advisory))
    (dsh-bridge--dispatcher-next)
    (should (equal (car dsh-bridge--focus) "s1"))))

(ert-deftest dsh-bridge-dispatcher-cycle-follows-age-order ()
  "M-p steps to the next-older session of the newest-first snapshot.
This ties the walk to the real snapshot ordering rather than a hardcoded
list: opening on the newest session, one M-p move lands on the
second-newest, never on the oldest."
  (let ((dsh-bridge--sessions-cache
         '(((id . "new") (title . "NEW") (live . t) (lastActive . 3000))
           ((id . "mid") (title . "MID") (live . t) (lastActive . 2000))
           ((id . "old") (title . "OLD") (live . t) (lastActive . 1000))))
        (dsh-bridge--last-resolved-active nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--focus-cycle nil)
        (dsh-bridge-pinned-target nil))
    (dsh-bridge--dispatcher-init nil)
    ;; The advisory guess is the newest session, at position (1/3).
    (should (equal (car dsh-bridge--focus) "new"))
    (should (equal dsh-bridge--focus-cycle '("new" "mid" "old")))
    ;; One M-p move is the *next* older session, not the oldest.
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "mid"))
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "old"))
    (dsh-bridge--dispatcher-prev)
    (should (equal (car dsh-bridge--focus) "new"))
    (dsh-bridge--dispatcher-next)
    (should (equal (car dsh-bridge--focus) "old"))))

(ert-deftest dsh-bridge-dispatcher-mutators-refuse-advisory ()
  "A session-state mutator refuses an advisory focus and acts otherwise.
The refusal is a `user-error' telling the user to confirm or pin, and
the guess never reaches the host."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T1") (live . t))))
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--dispatcher-roster 'ok)
        (calls nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'accepted t) (cons 'running t))))))
      ;; Advisory: refuse, and do not reach the host.
      (let ((dsh-bridge--focus (cons "s1" 'advisory)))
        (let ((err (condition-case e
                       (progn (dsh-bridge-stop-session) nil)
                     (user-error (error-message-string e)))))
          (should (string-match-p "unconfirmed" err))
          (should (string-match-p "confirm or pin" err))
          (should (string-match-p "pin it first" err)))
        (should (null calls)))
      ;; Confirmed by cycling: proceed, addressed to the focus.
      (let ((dsh-bridge--focus (cons "s1" 'cycled)))
        (dsh-bridge-stop-session)
        (let ((stop (cadr (assoc "/sessions/stop"
                                 (mapcar (lambda (c) (list (cadr c) c)) calls)))))
          (should stop)
          (should (equal (cdr (assoc 'sessionId (caddr stop))) "s1"))))
      ;; Pinned: proceed too.
      (setq calls nil)
      (let ((dsh-bridge--focus (cons "s1" 'pinned)))
        (dsh-bridge-stop-session)
        (let ((stop (cadr (assoc "/sessions/stop"
                                 (mapcar (lambda (c) (list (cadr c) c)) calls)))))
          (should stop)
          (should (equal (cdr (assoc 'sessionId (caddr stop))) "s1")))))))

(ert-deftest dsh-bridge-dispatcher-verbs-address-the-focus ()
  "Reads address the displayed focus, not the invoking buffer.
A menu opened in session Y's buffer while focused on X reads X."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t))
           ((id . "s2") (title . "T2") (live . t))))
        (dsh-bridge--focus (cons "s2" 'cycled))
        (dsh-bridge--dispatcher-roster 'ok)
        (prompted nil) (fetch-path nil) (describe-path nil))
    (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (id) (setq prompted id) (current-buffer)))
              ((symbol-function 'pop-to-buffer) #'ignore)
              ((symbol-function 'dsh-bridge--http)
               (lambda (_method path _body)
                 (setq fetch-path path)
                 (list nil "{\"ok\":true}" 200)))
              ((symbol-function 'dsh-bridge--view-open) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (setq describe-path path)
                 (cons 200 (list (cons 'sessionId (car dsh-bridge--focus))))))
              ((symbol-function 'dsh-bridge--plan-goal-store) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--describe-insert) (lambda (&rest _) nil)))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-prompt)
        (dsh-bridge-fetch)
        (call-interactively 'dsh-bridge-describe-session))
      (should (equal prompted "s2"))
      (should (string-match-p "sessionId=s2" fetch-path))
      (should (string-match-p "sessionId=s2" describe-path)))))

(ert-deftest dsh-bridge-dispatcher-visit-addresses-the-focus ()
  "RET visits the menu focus, even an advisory guess.
Visiting is a read, so it does not require the confirmation the
session-state mutators demand, and the focus wins over the invoking
buffer's own session."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (setq-local dsh-bridge--view-content-session "s1")
    (let ((dsh-bridge--sessions-cache '(((id . "s2") (live . t))))
          (dsh-bridge--focus (cons "s2" 'advisory))
          (dsh-bridge--pending-questions nil)
          (dsh-bridge--pending-approvals nil)
          (prompted nil) (opened nil))
      (cl-letf (((symbol-function 'dsh-bridge--ensure-session-live)
                 (lambda (_id) t))
                ((symbol-function 'dsh-bridge--session-turns)
                 (lambda (_id) '((turns))))
                ((symbol-function 'dsh-bridge--prompt-buffer)
                 (lambda (id) (setq prompted id) 'prompt-buffer))
                ((symbol-function 'pop-to-buffer-same-window)
                 (lambda (buffer) (setq opened buffer))))
        (call-interactively #'dsh-bridge-visit-session))
      (should (equal prompted "s2"))
      (should (eq opened 'prompt-buffer)))))

(ert-deftest dsh-bridge-dispatcher-visit-without-a-focus ()
  "RET with no focus and no buffer binding reports and opens nothing."
  (with-temp-buffer
    (let ((dsh-bridge--focus nil)
          (dsh-bridge-pinned-target nil)
          (msg nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (call-interactively #'dsh-bridge-visit-session))
      (should (string-match-p "No session to visit" msg)))))

(ert-deftest dsh-bridge-dispatcher-visit-answers-for-the-focus ()
  "RET's answer step names the focus, not the invoking buffer's session.
The dispatcher runs while another buffer is current, so sharing the
DSH-Sessions dispatch must not let that buffer choose the answer target."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (setq-local dsh-bridge--view-content-session "s1")
    (let ((dsh-bridge--sessions-cache '(((id . "s2") (live . t))))
          (dsh-bridge--focus (cons "s2" 'cycled))
          (dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s2" "Q?"))
          (answered nil))
      (cl-letf (((symbol-function 'dsh-bridge--answer-session)
                 (lambda (id) (setq answered id))))
        (call-interactively #'dsh-bridge-visit-session))
      (should (equal answered "s2")))))

(ert-deftest dsh-bridge-dispatcher-pin-and-unpin-write-the-focus ()
  "Pin and unpin re-point the focus record so the header follows.
Pinning an advisory guess is allowed; unpinning leaves the pinned session
as an explicitly confirmed focus."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t))
           ((id . "s2") (title . "T2") (live . t))))
        (dsh-bridge-pinned-target nil))
    ;; Pin the advisory focus.
    (setq dsh-bridge--focus (cons "s1" 'advisory))
    (dsh-bridge--dispatcher-pin)
    (should (equal dsh-bridge-pinned-target "s1"))
    (should (eq (cdr dsh-bridge--focus) 'pinned))
    ;; Unpin: the name stays the focus, now explicitly confirmed.
    (dsh-bridge--dispatcher-unpin)
    (should (null dsh-bridge-pinned-target))
    (should (equal (car dsh-bridge--focus) "s1"))))

(ert-deftest dsh-bridge-dispatcher-create-pins-and-focuses ()
  "`+' pins the created session and re-points the focus at it."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--focus-cycle '(("s9" . "old")))
        (dsh-bridge-pinned-target nil)
        (dsh-bridge--focus '("s9" . advisory)))
    (cl-letf (((symbol-function 'dsh-bridge-create-session)
               (lambda (&rest _) "new-1")))
      (dsh-bridge--dispatcher-create))
    (should (equal dsh-bridge-pinned-target "new-1"))
    (should (equal (car dsh-bridge--focus) "new-1"))
    (should (eq (cdr dsh-bridge--focus) 'pinned))))

(ert-deftest dsh-bridge-dispatcher-exit-clears-menu-state ()
  "The focus is menu-scoped: the exit hook drops it, not the pin."
  (let ((dsh-bridge-pinned-target "s1")
        (transient--stack nil))
    (setq dsh-bridge--focus (cons "s1" 'pinned))
    (setq dsh-bridge--focus-cycle '(("s1" . "T1"))
          dsh-bridge--dispatcher-roster 'ok)
    (dsh-bridge--dispatcher-exit)
    (should (null dsh-bridge--focus))
    (should (null dsh-bridge--focus-cycle))
    (should (null dsh-bridge--dispatcher-roster))
    (should (equal dsh-bridge-pinned-target "s1"))))

(ert-deftest dsh-bridge-dispatcher-exit-defers-while-suspended ()
  "A suspended dispatcher keeps its state across the exit hook.
`transient-exit-hook' runs when the dispatcher is only suspended (C-z),
and transient resumes it without rerunning the prefix body, so the
focus must outlive that hook run.  A stack left by another transient
does not protect the state: that dispatcher is gone for good."
  (let ((dsh-bridge--focus (cons "s2" 'cycled))
        (dsh-bridge--focus-cycle '("s2" "s1"))
        (dsh-bridge--dispatcher-roster 'ok)
        (transient--stack '((dsh-bridge nil nil))))
    (dsh-bridge--dispatcher-exit)
    (should (equal dsh-bridge--focus '("s2" . cycled)))
    (should (equal dsh-bridge--focus-cycle '("s2" "s1")))
    (should (eq dsh-bridge--dispatcher-roster 'ok)))
  (let ((dsh-bridge--focus (cons "s2" 'cycled))
        (dsh-bridge--focus-cycle '("s2" "s1"))
        (dsh-bridge--dispatcher-roster 'ok)
        (transient--stack '((other-transient nil nil))))
    (dsh-bridge--dispatcher-exit)
    (should (null dsh-bridge--focus))
    (should (null dsh-bridge--focus-cycle))
    (should (null dsh-bridge--dispatcher-roster))))

(ert-deftest dsh-bridge-dispatcher-stay-verbs ()
  "Every in-menu verb that acts on a session is declared transient.
A plain suffix exits on Emacs 31.1's transient, so no key that acts on
the shown session may be left plain: the header has to show the result
and the next key has to act on it again.  Only the keys that open
another buffer keep the default, which exits."
  (let ((stays '("M-p" "M-n" "t" "u" "+" "k" "o" "p" "G" "A" "X"))
        (leaves '("RET" "r" "f" "D" "l")))
    ;; The layout carries the declaration.
    (dolist (key stays)
      (should (eq (plist-get (cdr (transient-get-suffix 'dsh-bridge key))
                             :transient)
                  t)))
    (dolist (key leaves)
      (should-not (plist-get (cdr (transient-get-suffix 'dsh-bridge key))
                             :transient)))
    ;; ...and transient resolves each stay to the stay pre-command.
    (cl-letf (((symbol-function 'dsh-bridge--dispatcher-init)
               (lambda (&optional _) 'ok))
              ((symbol-function 'dsh-bridge--ensure-plugin) #'ignore))
      (dsh-bridge)
      (let ((map (transient--make-predicate-map)))
        (dolist (key stays)
          (should (eq (lookup-key map (vector (plist-get
                                               (cdr (transient-get-suffix
                                                     'dsh-bridge key))
                                               :command)))
                      'transient--do-call)))))
    (dsh-bridge--dispatcher-exit)))

(ert-deftest dsh-bridge-dispatcher-header-is-first-line ()
  "The painted menu's first line names the focus.
This asserts on the rendered transient buffer, not on
`dsh-bridge--dispatcher-header' alone: transient silently drops a group
whose suffix list is empty, so a `:description'-only header group never
paints and only a render-level check catches the line going missing."
  (let ((dsh-bridge-status-indicator 'none)
        (dsh-bridge-pinned-target "s1")
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--dispatcher-roster 'ok))
    (unwind-protect
        ;; The warm cache keeps the real init off the network, so the
        ;; focus resolution under test actually runs.
        (cl-letf (((symbol-function 'dsh-bridge--ensure-plugin) #'ignore))
          (dsh-bridge)
          (with-current-buffer " *transient*"
            (should (equal (buffer-substring-no-properties
                            (point-min) (line-end-position))
                           "T [pinned]"))
            ;; A group has one description slot, so the header shares it
            ;; with the first section's title: the title must survive
            ;; below the header, not be clobbered by it.  Skip whatever
            ;; blank spacing the description puts between the two.
            (save-excursion
              (goto-char (point-min))
              (forward-line)
              (while (and (not (eobp)) (looking-at-p "[ \t]*$"))
                (forward-line))
              (should (equal (buffer-substring-no-properties
                              (line-beginning-position) (line-end-position))
                             "Send and Receive")))
            ;; ...and the header does not displace the group's suffixes.
            (should (string-match-p "open prompt buffer"
                                    (buffer-string)))))
      ;; Tear the transient down before the next prefix test; leaving it
      ;; active makes the next `(dsh-bridge)' re-enter a dead buffer.
      (ignore-errors (transient--pre-exit))
      (dsh-bridge--dispatcher-exit))))

(ert-deftest dsh-bridge-confirmed-session-no-focus-refuses ()
  "A menu with no focus and a direct call with no target both signal.
The menu case reports the empty roster."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--focus nil)
        (dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (let ((dsh-bridge--dispatcher-roster 'empty))
        (let ((err (condition-case e
                       (progn (dsh-bridge--confirmed-session) nil)
                     (user-error (error-message-string e)))))
          (should (string-match-p "no sessions" err))
          (should (string-match-p "available" err))))
      ;; No menu open: fall through to the REQUIRE form, which signals.
      (let ((dsh-bridge--dispatcher-roster nil))
        (should-error (dsh-bridge--confirmed-session) :type 'user-error)))))

(ert-deftest dsh-bridge-confirmed-session-refuses-advisory ()
  "The confirmed-session resolver refuses an advisory focus.
The `user-error' tells the user to confirm or pin the guess."
  (let ((dsh-bridge--dispatcher-roster 'ok)
        (dsh-bridge--focus (cons "s1" 'advisory)))
    (let ((err (condition-case e
                   (progn (dsh-bridge--confirmed-session) nil)
                 (user-error (error-message-string e)))))
      (should (string-match-p "unconfirmed" err))
      (should (string-match-p "confirm or pin" err))
      (should (string-match-p "pin it first" err)))))

(ert-deftest dsh-bridge-confirmed-session-requires-outside-menu ()
  "Outside a menu the resolver falls back on the REQUIRE effective session.
With no buffer session and no pin it signals a `user-error'; with a pin,
it returns the pin."
  (let ((dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil))
    (with-temp-buffer
      (let ((dsh-bridge-pinned-target nil))
        (should-error (dsh-bridge--confirmed-session) :type 'user-error)))
    (with-temp-buffer
      (let ((dsh-bridge-pinned-target "p1"))
        (should (equal (dsh-bridge--confirmed-session) "p1"))))))

(ert-deftest dsh-bridge-prompt-addresses-the-focus ()
  "The prompt verb opens a prompt for the menu focus, not the buffer.
This guards the `r' drift: with a view bound to s1 and the focus s2, the
prompt is prepared for s2 even when that focus is only advisory."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t))
           ((id . "s2") (title . "T2") (live . t))))
        (dsh-bridge--focus (cons "s2" 'advisory))
        (prompted nil))
    (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (id) (setq prompted id) (current-buffer)))
              ((symbol-function 'pop-to-buffer) #'ignore))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-prompt))
      (should (equal prompted "s2")))))

(ert-deftest dsh-bridge-prompt-prefix-selects-session ()
  "C-u on `dsh-bridge-prompt' reads a session (current as default) and
opens that session's prompt buffer."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge--sessions-cache nil)
	(asked nil) (default nil) (popped nil))
    (cl-letf (((symbol-function 'dsh-bridge--read-session-id)
	       (lambda (prompt &optional def)
		 (setq asked prompt default def)
		 "s2"))
	      ((symbol-function 'dsh-bridge--refresh-prompt-metadata)
	       #'ignore)
	      ((symbol-function 'pop-to-buffer)
	       (lambda (buffer &rest _) (setq popped buffer))))
      (let ((current-prefix-arg '(4)))
	(call-interactively #'dsh-bridge-prompt)))
    (should asked)
    (should (equal default "s1"))
    (should (buffer-live-p popped))
    (with-current-buffer popped
      (should (derived-mode-p 'dsh-bridge-prompt-mode))
      (should (equal (buffer-name) "*DSH-Prompt: s2*"))
      (should (equal dsh-bridge--prompt-session "s2"))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-header-indicator-passes-clicked-session ()
  "A header click passes the clicked window's session, not the menu focus.
With the menu focused elsewhere, a plan/goal cell click still invokes the
command with the clicked window's own session."
  (let ((buffer (generate-new-buffer " *dsh-bridge-header*"))
        (outside (current-buffer))
        (invoked-session nil))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (cl-letf (((symbol-function 'dsh-bridge--effective-session)
                     (lambda (&rest _) "s1"))
                    ((symbol-function 'dsh-bridge-toggle-plan-mode)
                     (lambda (_arg session) (setq invoked-session session)))
                    ((symbol-function 'dsh-bridge-toggle-goal)
                     (lambda (session) (setq invoked-session session)))
                    ((symbol-function 'message) (lambda (&rest _) nil)))
            (let ((dsh-bridge--focus (cons "s2" 'pinned))
                  (dsh-bridge--dispatcher-roster 'ok))
              (dsh-bridge--header-plan-at-mouse
               (list 'mouse-1
                     (list (selected-window) 'header-line '(0 . 0) 0
                           (cons (propertize "plan"
                                             'dsh-bridge-session-id "s1")
                                 0))))
              (should (equal invoked-session "s1"))
              (setq invoked-session nil)
              (dsh-bridge--header-goal-at-mouse
               (list 'mouse-1
                     (list (selected-window) 'header-line '(0 . 0) 0
                           (cons (propertize "active: ship it"
                                             'dsh-bridge-session-id "s1")
                                 0))))
              (should (equal invoked-session "s1")))))
      (set-window-buffer (selected-window) outside)
      (kill-buffer buffer))))

(ert-deftest dsh-bridge-prompt-stop-or-erase-passes-buffer-session ()
  "The prompt stop/erase path passes the buffer's own session to stop.
Even with a menu focused elsewhere, stopping from a prompt buffer acts on
the buffer's bound session."
  (let ((dsh-bridge--focus (cons "s2" 'pinned))
        (dsh-bridge--dispatcher-roster 'ok)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (stopped-session nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session)
               (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge-stop-session)
               (lambda (_force session) (setq stopped-session session)))
              ((symbol-function 'dsh-bridge-erase-prompt) (lambda (&rest _) nil)))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (dsh-bridge-prompt-stop-or-erase nil))
      (should (equal stopped-session "s1")))))

(ert-deftest dsh-bridge-revert-output-passes-shown-session ()
  "`g' in a view refetches the shown session, never the menu focus.
This is the first coverage of the view revert path: it verifies both the
revert function wiring and the session it passes."
  (let ((dsh-bridge--focus (cons "s2" 'pinned))
        (dsh-bridge--dispatcher-roster 'ok)
        (fetched nil))
    (cl-letf (((symbol-function 'dsh-bridge-fetch)
               (lambda (session) (setq fetched session))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        ;; `dsh-bridge--view-open' sets this; mirror it here so the revert
        ;; wiring is asserted without a full open.
        (setq-local revert-buffer-function #'dsh-bridge--revert-output)
        (should (eq revert-buffer-function #'dsh-bridge--revert-output))
        (dsh-bridge--revert-output))
      (should (equal fetched "s1")))))

(ert-deftest dsh-bridge-dispatcher-advisory-guess-includes-cold ()
  "A roster whose sessions are all cold still names an advisory focus.
DSH applies cold state aggressively, so the guess falls back past the
live-only cache to the newest roster session; the header then shows it
rather than claiming there are no sessions."
  (let ((dsh-bridge--sessions-cache
         '(((id . "cold-2") (title . "C2") (lastActive . 20))
           ((id . "cold-1") (title . "C1") (lastActive . 10))))
        (dsh-bridge--last-resolved-active nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--focus-cycle nil)
        (dsh-bridge--dispatcher-roster 'ok))
    (dsh-bridge--dispatcher-init nil)
    (should (equal (car dsh-bridge--focus) "cold-2"))
    (should (eq (cdr dsh-bridge--focus) 'advisory))
    (should (string-match-p "C2" (dsh-bridge--dispatcher-header)))))

(ert-deftest dsh-bridge-dispatcher-create-prompts-for-a-title ()
  "`+' asks for a title, as the retired titled-create binding did."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge-pinned-target nil)
        (asked nil))
    (cl-letf (((symbol-function 'dsh-bridge-create-session)
               (lambda (&optional set-title) (setq asked set-title) "new-1")))
      (dsh-bridge--dispatcher-create))
    (should (eq asked t))
    (should (equal dsh-bridge-pinned-target "new-1"))))

(ert-deftest dsh-bridge-send-text-records-last-resolved ()
  "A nil-target send records the host-resolved session for display."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--last-resolved-active nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path payload)
                 (list nil
                          "{\"ok\":true,\"sessionId\":\"s1\",\"title\":\"T\"}"
                          200))))
      (dsh-bridge-send-text "hello"))
    (should (equal (car dsh-bridge--last-resolved-active) "s1"))
    (should (equal (cdr dsh-bridge--last-resolved-active) "T"))))

(ert-deftest dsh-bridge-explicit-target-does-not-record-last-resolved ()
  "An explicit target is not the host's last-active resolution; nothing is
recorded."
  (let ((dsh-bridge-pinned-target "s1")
        (dsh-bridge--last-resolved-active nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path payload)
                 (list nil
                          "{\"ok\":true,\"sessionId\":\"s1\",\"title\":\"T\"}"
                          200))))
      (dsh-bridge-send-text "hello"))
    (should (null dsh-bridge--last-resolved-active))))

(ert-deftest dsh-bridge-explicit-target-clears-stale-last-resolved ()
  "An explicit target that differs from the record retires the record.
The user's actual activity moved to another session, so the recorded
resolution must stop shadowing the computed last-active fallback; a send
to the recorded session itself leaves it in place."
  (let ((dsh-bridge-pinned-target "s2")
        (dsh-bridge--last-resolved-active '("s1" . "T1")))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil "{\"ok\":true}" 200))))
      (dsh-bridge-send-text "hello"))
    (should (null dsh-bridge--last-resolved-active)))
  (let ((dsh-bridge-pinned-target "s1")
        (dsh-bridge--last-resolved-active '("s1" . "T1")))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil "{\"ok\":true}" 200))))
      (dsh-bridge-send-text "hello"))
    (should (equal dsh-bridge--last-resolved-active '("s1" . "T1")))))

(ert-deftest dsh-bridge-send-text-missing-response-session ()
  "A response without a `sessionId' falls back to the resolved target; with
neither, the send is still reported but no session state is touched."
  ;; A resolved target: the fallback keeps the normal bookkeeping.
  (dsh-bridge-test--with-prompt-session "s1"
    (let ((dsh-bridge--session-status nil)
          (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
          (dsh-bridge--prompt-history nil)
          (dsh-bridge--last-sent nil)
          (sent 'uncalled)
          (msg nil))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_method _path _payload)
                   (list nil "{\"ok\":true}" 200)))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-send-text "hello" (lambda (id) (setq sent id))))
      (should (equal sent "s1"))
      (should (eq (dsh-bridge--status-state "s1") 'running))
      (should (string-match-p "prompt sent" msg))))
  ;; No target at all: the host named no session, so nothing is tracked or
  ;; rendered, but the prompt is still reported as sent.
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--session-status nil)
        (sent 'uncalled)
        (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil "{\"ok\":true}" 200)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (dsh-bridge-send-text "hello" (lambda (id) (setq sent id))))
    (should (null sent))
    (should (null dsh-bridge--session-status))
    (should (string-match-p "no session" msg))))

;;; Session labels

(ert-deftest dsh-bridge-session-label-precedence ()
  "The label is the title, else \"[Untitled Session]\"; a bare id with no
cached row still labels as that id, and NO-DEFAULT drops the untitled
placeholder so completion can skip such sessions.  ADD-FACE tags the
result with the session's display role."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (cwd . "/x"))
           ((id . "s2") (cwd . "/x/y")))))
    ;; A cached row is found for a bare id too, so a titled session labels as
    ;; its title and an untitled one as the placeholder, not the raw id.
    (should (equal (dsh-bridge--session-label "s1") "T"))
    (should (equal (dsh-bridge--session-label "s2") "[Untitled Session]"))
    ;; No cached row: the id is all we have, so it labels as itself.  This is
    ;; what keeps a message naming an unknown session informative.
    (should (equal (dsh-bridge--session-label "missing") "missing"))
    (should (equal (dsh-bridge--session-label nil) "[Untitled Session]"))
    ;; Session data alists are accepted directly (no cache lookup).
    (should (equal (dsh-bridge--session-label '((id . "s3") (title . "T3"))) "T3"))
    (should (equal (dsh-bridge--session-label '((id . "s4"))) "[Untitled Session]"))
    ;; NO-DEFAULT suppresses the \"[Untitled Session]\" fallback, so a known
    ;; untitled session labels as nil (the completing-read candidate).  A bare
    ;; id with no row is not \"known untitled\" and still labels as the id, so
    ;; an explicit id stays usable.  A real title still wins under NO-DEFAULT.
    (should (null (dsh-bridge--session-label '((id . "s4")) t)))
    (should (null (dsh-bridge--session-label "s2" t)))
    (should (equal (dsh-bridge--session-label "missing" t) "missing"))
    (should (equal (dsh-bridge--session-label '((id . "s7") (title . "T7")) t) "T7"))
    (should (null (dsh-bridge--session-label '((cwd . "/x")) t)))
    (should (null (dsh-bridge--session-label nil t))))
  ;; ADD-FACE names the display role of the label: the pinned target, an
  ;; ordinary title, or the untitled placeholder.  Without it no face is added.
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (cwd . "/x"))
           ((id . "s2") (cwd . "/x/y"))))
        (dsh-bridge-pinned-target "s1"))
    (should-not (get-text-property 0 'face (dsh-bridge--session-label "s1")))
    (should (eq (get-text-property 0 'face (dsh-bridge--session-label "s1" nil t))
                'dsh-bridge-session-pinned-face))
    (should (eq (get-text-property 0 'face
                                   (dsh-bridge--session-label '((id . "s5")
                                                                (title . "T5"))
                                                              nil t))
                'dsh-bridge-session-default-face))
    (should (eq (get-text-property 0 'face (dsh-bridge--session-label "s2" nil t))
                'dsh-bridge-session-untitled-face))
    ;; A bare id with no cached row is a label too, so it takes the default
    ;; face; NO-DEFAULT still suppresses the untitled placeholder entirely.
    (should (eq (get-text-property 0 'face (dsh-bridge--session-label "missing" nil t))
                'dsh-bridge-session-default-face))
    (should (null (dsh-bridge--session-label "s2" t t)))))

(ert-deftest dsh-bridge-session-label-trim ()
  "TRIM caps a label at `dsh-bridge--label-display-cap' display columns.
Session titles are arbitrary host text, and an echo-area message that
embeds one must stay a readable line, so the cut is measured in display
columns: a wide-character title cannot slip past the cap by being short
in characters."
  (let* ((long (make-string 60 ?x))
         (wide (make-string 30 ?漢))
         (fit (make-string dsh-bridge--label-display-cap ?y))
         (label (dsh-bridge--session-label `((id . "s1") (title . ,long))
                                           nil nil t)))
    (should (<= (string-width label) dsh-bridge--label-display-cap))
    (should (string-prefix-p (substring long 0 10) label))
    ;; The cut lands mid-run of "x", so an ellipsis was appended.
    (should-not (eq (aref label (1- (length label))) ?x))
    ;; A title that already fits is returned untouched.
    (should (equal (dsh-bridge--session-label `((id . "s2") (title . ,fit))
                                              nil nil t)
                   fit))
    ;; Without TRIM nothing is cut.
    (should (equal (dsh-bridge--session-label `((id . "s3") (title . ,long)))
                   long))
    ;; Display columns, not characters: 30 wide characters are 60 columns.
    (should (<= (string-width (dsh-bridge--session-label
                               `((id . "s4") (title . ,wide)) nil nil t))
                dsh-bridge--label-display-cap))
    ;; The face lands on the truncated label.
    (should (eq (get-text-property
                 0 'face
                 (dsh-bridge--session-label `((id . "s5") (title . ,long))
                                            nil t t))
                'dsh-bridge-session-default-face))
    ;; The untitled placeholder is short, so TRIM leaves it alone.
    (should (equal (dsh-bridge--session-label '((id . "s6")) nil nil t)
                   "[Untitled Session]"))))

(ert-deftest dsh-bridge-read-session-id-skips-untitled ()
  "Untitled sessions are not completion candidates; a titled one still is.
Excluding them is why the dispatcher's create verb demands a title."
  (let ((table-seen nil) (seen-prompt nil) (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "s1") (title . "T") (live . t) (cwd . "/a"))
                         ((id . "s2") (live . t) (cwd . "/b"))
                         ((id . "s3") (live . nil) (cwd . "/c"))))))
              ((symbol-function 'completing-read)
               (lambda (prompt table &rest _rest)
                 (setq table-seen table seen-prompt prompt)
                 "T")))
      (should (equal (dsh-bridge--read-session-id "Pinned target") "s1")))
    ;; The two untitled rows do not become candidates.
    (should (equal (all-completions "" table-seen) '("T")))))

(ert-deftest dsh-bridge-read-session-id-untitled-only-signals ()
  "A roster of only untitled sessions leaves no session candidate, so the
reader signals rather than offering a non-session sentinel."
  (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
             (lambda () (cons 200 '(((id . "s2") (live . t) (cwd . "/b")))))))
    (should-error (dsh-bridge--read-session-id "Pinned target")
                  :type 'user-error)))

(ert-deftest dsh-bridge-read-session-id-offers-sessions-only ()
  "The session reader offers sessions only, never a (default) sentinel."
  (let ((table-seen nil) (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200 '(((id . "s1") (title . "A") (live . t) (cwd . "/a"))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _rest)
                 (setq table-seen table) "A")))
      (should (equal (dsh-bridge--read-session-id "Session") "s1")))
    (should (equal (all-completions "" table-seen) '("A")))))

(ert-deftest dsh-bridge-read-session-id-default-title ()
  "The current session's title is offered as the minibuffer default.
The prompt displays it the way `format-prompt' requires."
  (let ((default-seen nil) (prompt-seen nil) (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "s1") (title . "Current") (live . t) (cwd . "/a"))
                         ((id . "s2") (title . "Other") (live . t) (cwd . "/b"))))))
              ((symbol-function 'completing-read)
               (lambda (prompt _table _pred _req _initial _hist &optional def)
                 (setq prompt-seen prompt)
                 (setq default-seen def)
                 "Current")))
      (should (equal (dsh-bridge--read-session-id "Session" "s1")
                     "s1")))
    (should (equal default-seen "Current"))
    (should (equal prompt-seen (format-prompt "Session" "Current")))))

(ert-deftest dsh-bridge-read-session-id-default-disambiguates ()
  "Accepting a shared default title still prompts to disambiguate."
  (let ((default-seen nil) (answers '("Same" "WS-A"))
	(dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "s1") (title . "Same") (live . t)
                          (cwd . "/a") (workspace . "WS-A"))
                         ((id . "s2") (title . "Same") (live . t)
                          (cwd . "/b") (workspace . "WS-B"))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt _table &rest rest)
                 (unless default-seen
                   (setq default-seen (nth 4 rest)))
                 (pop answers))))
      (should (equal (dsh-bridge--read-session-id "Session" "s1")
                     "s1")))
    (should (equal default-seen "Same"))))

(ert-deftest dsh-bridge-read-session-id-disambiguates-duplicates ()
  "A shared title is one candidate that says how many sessions match;
choosing it prompts for the distinguishing workspace, and the workspace
alone is the follow-up candidate."
  (let ((tables '()) (answers '("T" "WS-B")) (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "s1") (title . "T") (live . t) (cwd . "/a")
                          (workspace . "WS-A"))
                         ((id . "s2") (title . "T") (live . t) (cwd . "/b")
                          (workspace . "WS-B"))))))
              ((symbol-function 'completing-read)
               (lambda (prompt table &rest _rest)
                 (push (cons prompt table) tables)
                 (pop answers))))
      (should (equal (dsh-bridge--read-session-id "Session") "s2")))
    ;; Stage 2 ran second, so it is the most recent push.
    (let ((stage2 (car tables)) (stage1 (cadr tables)))
      ;; Stage 1 offers the shared title once, annotated with the degeneracy.
      (should (equal (all-completions "" (cdr stage1)) '("T")))
      (should (string-match-p
               "2 sessions"
               (funcall (cdr (assq 'annotation-function
                                   (funcall (cdr stage1) "" nil 'metadata)))
                        "T")))
      ;; Stage 2 offers the workspace labels only and names the title.
      (should (equal (all-completions "" (cdr stage2)) '("WS-A" "WS-B")))
      (should (string-match-p "workspace" (car stage2))))))

(ert-deftest dsh-bridge-read-session-id-falls-back-to-id-tails ()
  "Workspace labels that do not distinguish fall back to id tails, and the
tails lengthen until they are pairwise distinct."
  (let ((table-seen nil) (answers '("T" "0abcdef"))
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "session-0abcdef") (title . "T") (live . t)
                          (cwd . "/a") (workspace . "same"))
                         ((id . "session-1abcdef") (title . "T") (live . t)
                          (cwd . "/b") (workspace . "same"))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _rest)
                 (setq table-seen table)
                 (pop answers))))
      (should (equal (dsh-bridge--read-session-id "Session")
                     "session-0abcdef")))
    (should (equal (all-completions "" table-seen) '("0abcdef" "1abcdef")))))

(ert-deftest dsh-bridge-group-annotation-names-suffixes ()
  "A shared title's annotation says how many sessions match and which
suffixes the follow-up prompt will offer."
  (let ((sessions '(((id . "s1") (title . "T") (workspace . "WS-A") (cwd . "/a"))
                    ((id . "s2") (title . "T") (workspace . "WS-B") (cwd . "/b")))))
    (let ((annotation (dsh-bridge--group-annotation sessions)))
      (should (string-match-p "2 sessions" annotation))
      (should (string-match-p "WS-A" annotation))
      (should (string-match-p "WS-B" annotation)))))

(ert-deftest dsh-bridge-workspace-label ()
  "The workspace label is the title, else the cwd basename, else the cwd."
  (should (equal (dsh-bridge--workspace-label '((workspace . "proj") (cwd . "/x/y")))
                 "proj"))
  (should (equal (dsh-bridge--workspace-label '((cwd . "/x/y"))) "y"))
  (should (equal (dsh-bridge--workspace-label '((cwd . "/x/"))) "x"))
  (should (equal (dsh-bridge--workspace-label '((cwd . "/"))) "/"))
  (should (equal (dsh-bridge--workspace-label '((id . "i"))) "")))

;;; Text senders

(ert-deftest dsh-bridge-send-text-no-target-omits-session ()
  "With neither a buffer session nor a pinned target, no sessionId is sent."
  (let ((captured nil)
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path payload)
                 (setq captured payload) nil)))
      (dsh-bridge-send-text "hi"))
    (should (equal (cdr (assoc 'text captured)) "hi"))
    (should (null (assoc 'sessionId captured)))))

(ert-deftest dsh-bridge-fetch-uses-pinned-target ()
  "`dsh-bridge-fetch' requests /turns with the pinned target when the
current buffer has no session of its own."
  (let ((dsh-bridge-pinned-target "s1")
        (captured nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method path _payload)
                 (setq captured path) nil)))
      (dsh-bridge-fetch))
    (should (equal captured "/turns?sessionId=s1"))))

(ert-deftest dsh-bridge-fetch-populates-output ()
  "Fetch writes the newest turn into the DSH-View buffer in `dsh-bridge-view-mode'."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"turns\":["
                                  "{\"turn\":2,\"startedAt\":1000,\"endedAt\":2000,\"reason\":\"completed\",\"segments\":["
                                  "{\"text\":\"reply text\",\"time\":1000000,\"step\":1}]}]}")
                          200))))
      (dsh-bridge-fetch))
    (let ((buf (get-buffer dsh-bridge-view-buffer-name)))
      (should buf)
      (with-current-buffer buf
        (should (equal (buffer-string) "reply text\n\n"))
        (should (eq major-mode 'dsh-bridge-view-mode))
        (should buffer-read-only)
        (should (equal dsh-bridge--view-content-session "s1"))
        (should (equal dsh-bridge--view-turn 2))
        (should (string-match-p " s1" (dsh-bridge--view-header-line)))
        (should (string-match-p "· " (dsh-bridge--view-header-line)))))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-fetch-peek-labels-content-session ()
  "A peek/override fetch labels the output buffer with the content's session,
not the pinned target."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s2\",\"turns\":["
                                  "{\"turn\":3,\"startedAt\":1000,\"endedAt\":2000,\"reason\":\"completed\",\"segments\":["
                                  "{\"text\":\"other reply\",\"time\":1000000,\"step\":1}]}]}")
                          200))))
      (dsh-bridge-fetch "s2"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) "other reply\n\n"))
      (should (equal dsh-bridge--view-content-session "s2"))
      (should (string-match-p " s2" (dsh-bridge--view-header-line)))
      (should-not (string-match-p " s1" (dsh-bridge--view-header-line)))
      (should-not (string-match-p "target:" (dsh-bridge--view-header-line))))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-fetch-seeds-status ()
  "Fetch seeds the tracker from /turns' running flag: true -> running,
false -> idle.  JSON `false' decodes to nil (see `dsh-bridge--parse-json-body'),
so the check must compare against t, not truthiness (a regression: a
`running:false' session used to be seeded `running' and show amber)."
  (dolist (case (list (cons (concat "{\"sessionId\":\"s1\",\"turns\":[],"
                                    "\"running\":true}")
                            'running)
                      (cons (concat "{\"sessionId\":\"s1\",\"turns\":[],"
                                    "\"running\":false}")
                            'idle)))
    (let ((dsh-bridge-pinned-target "s1")
	  (dsh-bridge-view-buffer-policy 'single)
          (dsh-bridge--session-status nil))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_method _path _payload)
                   (list nil (car case) 200))))
        (dsh-bridge-fetch "s1"))
      (should (eq (dsh-bridge--status-state "s1") (cdr case)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-fetch-running-turn-follows ()
  "A fetch whose newest turn is still running turns on following: the view
then grows in place as further segments commit."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"running\":true,\"turns\":["
                                  "{\"turn\":5,\"startedAt\":1000,\"segments\":["
                                  "{\"text\":\"partial reply\",\"time\":1000000,\"step\":1}]}]}")
                          200))))
      (dsh-bridge-fetch))
    (let ((buf (get-buffer dsh-bridge-view-buffer-name)))
      (should buf)
      (with-current-buffer buf
        (should (equal dsh-bridge--view-content-session "s1"))
        (should (equal dsh-bridge--view-turn 5))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing))
        (should (string-prefix-p "partial reply" (buffer-string)))
        (should (string-match-p "latest" (dsh-bridge--view-header-line)))))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-fetch-idle-turn-stays-snapshot ()
  "A fetch of a completed (idle) newest turn does not turn on following."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"running\":false,\"turns\":["
                                  "{\"turn\":5,\"startedAt\":1000,\"endedAt\":2000,\"reason\":\"completed\",\"segments\":["
                                  "{\"text\":\"final reply\",\"time\":1000000,\"step\":1}]}]}")
                          200))))
      (dsh-bridge-fetch))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) "final reply\n\n"))
      (should (null dsh-bridge--view-follow)))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-fetch-caches-whole-turn-list ()
  "A fetch records the response's whole `turns' array (newest first) as the
cache entry, including the shown newest turn, so the position count and
later incremental requests see every turn."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single)
        (dsh-bridge--turns-cache nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"running\":false,\"turns\":["
                                  "{\"turn\":3,\"startedAt\":1000,\"endedAt\":2000,\"reason\":\"completed\",\"segments\":["
                                  "{\"text\":\"newest\",\"time\":1000000,\"step\":1}]},"
                                  "{\"turn\":2,\"startedAt\":900,\"endedAt\":1900,\"reason\":\"completed\",\"segments\":["
                                  "{\"text\":\"older\",\"time\":900000,\"step\":1}]}]}")
                          200))))
      (dsh-bridge-fetch))
    (let ((cached (dsh-bridge--turns-cache-turns "s1")))
      (should (= (length cached) 2))
      (should (equal (alist-get 'turn (car cached)) 3))
      (should (equal (alist-get 'turn (cadr cached)) 2)))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-fetch-last-resolved-recording ()
  "A nil-target fetch records the host-resolved session for display; an
explicit target is not the host's resolution, so nothing is recorded."
  (dolist (case (list (cons nil t) (cons "s1" nil)))
    (let ((dsh-bridge-pinned-target (car case))
	  (dsh-bridge-view-buffer-policy 'single)
          (dsh-bridge--last-resolved-active nil))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_method _path _payload)
                   (list nil
                            "{\"sessionId\":\"s1\",\"title\":\"T\",\"turns\":[]}"
                            200))))
        (dsh-bridge-fetch))
      (if (cdr case)
          (should (equal dsh-bridge--last-resolved-active '("s1" . "T")))
        (should (null dsh-bridge--last-resolved-active)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-fetch-missing-session-id-signals ()
  "A `/turns' response without a sessionId is a protocol error: the view is
not opened and no guessed target is used."
  (let ((dsh-bridge-pinned-target "s1"))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil "{\"turns\":[]}" 200))))
      (should-error (dsh-bridge-fetch) :type 'error))))

(ert-deftest dsh-bridge-apply-session-directory ()
  "The helper sets default-directory (trailing slash), with cache fallback."
  (with-temp-buffer
    (dsh-bridge--apply-session-directory "s1" "/home/user/proj")
    (should (equal default-directory "/home/user/proj/")))
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (cwd . "/cache/dir")))))
    (with-temp-buffer
      (dsh-bridge--apply-session-directory "s1" nil)
      (should (equal default-directory "/cache/dir/"))))
  (with-temp-buffer
    (let ((before default-directory))
      (dsh-bridge--apply-session-directory "s1" nil)
      (should (equal default-directory before)))))

(ert-deftest dsh-bridge-fetch-sets-output-directory ()
  "Fetch sets the output buffer's default-directory to the session cwd."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"cwd\":\"/w/sess1\","
                                  "\"turns\":[{\"turn\":2,\"startedAt\":1000,\"endedAt\":2000,\"reason\":\"completed\","
                                  "\"segments\":[{\"text\":\"reply\",\"time\":1000000,\"step\":1}]}]}")
                          200))))
      (dsh-bridge-fetch))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal default-directory "/w/sess1/"))
      (should (equal (buffer-string) "reply\n\n")))
    (kill-buffer dsh-bridge-view-buffer-name)))

;;; The prompt buffer: session binding, header, history

(ert-deftest dsh-bridge-set-prompt-session-sets-directory ()
  "Binding the prompt buffer sets its default-directory from the cache."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (cwd . "/w/sess1") (live . t)))))
    (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata)
                 #'ignore))
        (dsh-bridge-set-prompt-session "s1")
        (should (equal default-directory "/w/sess1/")))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-set-prompt-session-requires-prompt-mode ()
  "`dsh-bridge-set-prompt-session' refuses to run outside DSH-Prompt buffers."
  (with-temp-buffer
    (should-error (dsh-bridge-set-prompt-session "s1") :type 'user-error)))

(ert-deftest dsh-bridge-pin-target-sets-prompt-directory ()
  "Setting the pinned target re-points an unbound prompt buffer's directory."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (cwd . "/w/sess1") (live . t))))
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil)))
      (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
        (dsh-bridge-prompt-mode))
      (dsh-bridge-pin-target "s1")
      (with-current-buffer dsh-bridge-prompt-buffer-name
        (should (equal default-directory "/w/sess1/")))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-mode-basics ()
  "The prompt mode derives from text-mode in a markdown-less environment and
binds the compose keys plus send, fetch, session switching, and listing."
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (should (eq major-mode 'dsh-bridge-prompt-mode))
    (should (provided-mode-derived-p major-mode 'text-mode))
    (should (eq (car-safe header-line-format) :eval)))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-c"))
              #'dsh-bridge-send-and-exit))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-s"))
              #'dsh-bridge-send))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-b"))
              #'dsh-bridge-set-prompt-session))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-a"))
              #'dsh-bridge-attach-file))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-k"))
              #'dsh-bridge-prompt-stop-or-erase))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-f"))
              #'dsh-bridge-fetch))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-m"))
              #'dsh-bridge-select-model))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "C-c C-l"))
              #'dsh-bridge-list-sessions))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "M-p"))
              #'dsh-bridge-prompt-previous-history))
  (should (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "M-n"))
              #'dsh-bridge-prompt-next-history)))

(ert-deftest dsh-bridge-erase-prompt-confirms-when-modified ()
  "A modified prompt asks before erasing; declining keeps the text."
  (let ((asked nil))
    (cl-letf (((symbol-function 'yes-or-no-p)
               (lambda (_prompt) (setq asked t) nil)))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (insert "half-written")
        (set-buffer-modified-p t)
        (dsh-bridge-erase-prompt)
        (should asked)
        (should (equal (buffer-string) "half-written")))))
  (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (insert "half-written")
      (set-buffer-modified-p t)
      (dsh-bridge-erase-prompt)
      (should (equal (buffer-string) "")))))

(ert-deftest dsh-bridge-erase-prompt-unmodified-erases-silently ()
  "An unmodified prompt is erased without asking."
  (cl-letf (((symbol-function 'yes-or-no-p)
             (lambda (_prompt) (error "should not ask"))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (insert "text")
      (set-buffer-modified-p nil)
      (dsh-bridge-erase-prompt)
      (should (equal (buffer-string) "")))))

(ert-deftest dsh-bridge-erase-prompt-resets-modified-flag ()
  "After an erase the buffer is pristine again, so the next erase is silent.
`erase-buffer' sets the modified flag; an empty buffer must not be left
looking like an unsent draft."
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (insert "text")
    (set-buffer-modified-p nil)
    (dsh-bridge-erase-prompt)
    (should (equal (buffer-string) ""))
    (should-not (buffer-modified-p)))
  ;; The same holds after a confirmed erase of modified text.
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (insert "draft")
    (set-buffer-modified-p t)
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
      (dsh-bridge-erase-prompt))
    (should (equal (buffer-string) ""))
    (should-not (buffer-modified-p))))

(ert-deftest dsh-bridge-erase-prompt-empty-never-prompts ()
  "An empty buffer is erased without asking, even with a stray flag."
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (set-buffer-modified-p t)
    (cl-letf (((symbol-function 'yes-or-no-p)
               (lambda (_prompt) (error "should not ask"))))
      (dsh-bridge-erase-prompt))
    (should (equal (buffer-string) ""))
    (should-not (buffer-modified-p))))

(ert-deftest dsh-bridge-erase-prompt-resets-history-walk ()
  "Erasing a prompt resets the history walk.
The header stops claiming a position, and a draft stashed behind the walk
is discarded rather than restored by M-n."
  (let ((dsh-bridge--prompt-history (list (list "s1" "new" "mid" "old"))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk "s1" 1 nil "my draft")
      (dsh-bridge--prompt-show-history (dsh-bridge--buffer-prompt-history))
      (should (equal (dsh-bridge--prompt-history-position) " (2/3)"))
      (dsh-bridge-erase-prompt)
      (should (equal (buffer-string) ""))
      (should (null dsh-bridge--prompt-walk))
      (should (equal (dsh-bridge--prompt-history-position) ""))
      ;; M-n must not resurrect the discarded draft.
      (dsh-bridge-prompt-next-history)
      (should (equal (buffer-string) "")))))

(ert-deftest dsh-bridge-prompt-stop-or-erase-running-stops ()
  "A running effective session takes the stop branch."
  (let ((called 'none)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge-stop-session)
               (lambda (force _session) (setq called force))))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (insert "draft")
        (dsh-bridge-prompt-stop-or-erase)
        (should (eq called nil))
        (should (equal (buffer-string) "draft"))))))

(ert-deftest dsh-bridge-prompt-stop-or-erase-idle-erases ()
  "An idle session takes the erase branch."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge-stop-session)
               (lambda (&optional _force) (error "should not stop"))))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (insert "stale")
        (set-buffer-modified-p nil)
        (dsh-bridge-prompt-stop-or-erase)
        (should (equal (buffer-string) ""))))))

(ert-deftest dsh-bridge-prompt-stop-or-erase-declining-does-not-erase ()
  "Declining the stop confirmation must not erase the prompt as a fallback.
The refusal surfaces as a `user-error'."
  (let ((dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 nil)))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (insert "draft")
        (set-buffer-modified-p t)
        (should-error (dsh-bridge-prompt-stop-or-erase) :type 'user-error)
        (should (equal (buffer-string) "draft"))))))

(ert-deftest dsh-bridge-prompt-stop-or-erase-force-stops-when-idle ()
  "A prefix argument takes the stop branch despite an idle cached status."
  (let ((called 'none)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge-stop-session)
               (lambda (force _session) (setq called force))))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (insert "draft")
        (dsh-bridge-prompt-stop-or-erase t)
        (should (equal called t))
        (should (equal (buffer-string) "draft"))))))

(ert-deftest dsh-bridge-prompt-stop-or-erase-unknown-erases ()
  "A cold (unknown-status) or absent session is never running: erase."
  (dolist (cache '(nil (((id . "s1") (title . "T")))))
    (let ((dsh-bridge--session-status nil)
          (dsh-bridge--sessions-cache cache))
      (cl-letf (((symbol-function 'dsh-bridge-stop-session)
                 (lambda (&optional _force) (error "should not stop"))))
        (with-temp-buffer
          (dsh-bridge-prompt-mode)
          (setq-local dsh-bridge--prompt-session "s1")
          (insert "x")
          (set-buffer-modified-p nil)
          (dsh-bridge-prompt-stop-or-erase)
          (should (equal (buffer-string) "")))))))

(ert-deftest dsh-bridge-prompt-header-session-label ()
  "The prompt header qualifies a guessed last-active session.
A bound session is a true binding, and one reached through the default
target does get sent as an explicit target, so both name the session
bare; the cache arms only predict what a target-less send would hit."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-status nil))
    ;; Bound buffer session: plain label (header refreshes after binding).
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should (string-match-p " T$" (dsh-bridge--prompt-header-line))))
    (with-temp-buffer
      (let ((dsh-bridge-pinned-target "s1"))
        (dsh-bridge-prompt-mode)
        (should (string-match-p " T$" (dsh-bridge--prompt-header-line)))
        (should-not (string-match-p "(default)"
                                    (dsh-bridge--prompt-header-line)))))
    ;; Unbound, but the host's recorded resolution names a session.
    (with-temp-buffer
      (let ((dsh-bridge-pinned-target nil)
            (dsh-bridge--last-resolved-active '("s1" . "T")))
        (dsh-bridge-prompt-mode)
        (should (string-match-p " T (last active)$"
                                (dsh-bridge--prompt-header-line)))))
    ;; Unbound and unresolved: the computed cache arm is likewise a guess.
    (with-temp-buffer
      (let ((dsh-bridge-pinned-target nil)
            (dsh-bridge--last-resolved-active nil)
            (dsh-bridge-status-indicator 'geometric))
        (dsh-bridge-prompt-mode)
        (should (string-match-p "● T (last active)$"
                                (dsh-bridge--prompt-header-line)))))
    ;; Nothing bound, resolved, or live: no session label, only the status
    ;; glyph for the unresolved session.
    (with-temp-buffer
      (let ((dsh-bridge-pinned-target nil)
            (dsh-bridge--last-resolved-active nil)
            (dsh-bridge--sessions-cache nil))
        (dsh-bridge-prompt-mode)
        (should-not (string-match-p "Untitled" (dsh-bridge--prompt-header-line)))
        (should-not (string-match-p "\\(last active\\)"
                                    (dsh-bridge--prompt-header-line)))))))

(ert-deftest dsh-bridge-set-prompt-session-binds ()
  "`C-c C-b' switches an empty prompt buffer to the chosen session."
  (let ((dsh-bridge-pinned-target "default"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--read-session-id)
                 (lambda (_prompt) "live-1"))
                ((symbol-function 'dsh-bridge--refresh-prompt-metadata)
                 #'ignore))
        (call-interactively #'dsh-bridge-set-prompt-session))
      (should (equal dsh-bridge--prompt-session "live-1")))))

(ert-deftest dsh-bridge-set-prompt-session-needs-a-session ()
  "Interactively the prompt session is always an explicit session, so an
empty roster errors instead of yielding a follow-the-default binding."
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 nil))))
      (should-error (call-interactively #'dsh-bridge-set-prompt-session)
                    :type 'user-error))))

(ert-deftest dsh-bridge-prompt-history-navigation ()
  "M-p/M-n cycle the prompt buffer through the session's prompt history."
  (let ((dsh-bridge-pinned-target "s1"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (_method _path _payload)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'prompts
                                         (list "third" "second" "first")))))))
        (insert "my draft")
        ;; M-p: newest prompt, draft saved.
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "third"))
        (should (equal (plist-get dsh-bridge--prompt-walk :draft)
		       "my draft"))
        (should (equal (plist-get dsh-bridge--prompt-walk :index)
		       0))
        ;; M-p again: older, then oldest, then stays.
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "second"))
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "first"))
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "first"))
        ;; M-n walks back to the newest, then restores the draft.
        (dsh-bridge-prompt-next-history)
        (should (equal (buffer-string) "second"))
        (dsh-bridge-prompt-next-history)
        (should (equal (buffer-string) "third"))
        (dsh-bridge-prompt-next-history)
        (should (equal (buffer-string) "my draft"))
        (should (null dsh-bridge--prompt-walk))))))

(ert-deftest dsh-bridge-prompt-history-fetches ()
  "M-p fetches the effective session's prompts from the host when not cached."
  (let ((dsh-bridge-pinned-target "s1"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (method path _payload)
                   (should (equal method "GET"))
                   (should (equal path "/prompts?sessionId=s1"))
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'prompts (list "new" "old")))))))
        (dsh-bridge-prompt-previous-history))
      (should (equal (buffer-string) "new"))
      (should (equal (cdr (assoc "s1" dsh-bridge--prompt-history))
                     (list "new" "old"))))))

(ert-deftest dsh-bridge-prompt-history-no-prompts ()
  "M-p with an empty session history reports it and leaves the buffer alone."
  (let ((dsh-bridge-pinned-target "s1"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (_method _path _payload)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'prompts '()))))))
        (insert "draft")
        (dsh-bridge-prompt-previous-history)
        (should (equal (buffer-string) "draft"))
        (should (null dsh-bridge--prompt-walk))))))

(ert-deftest dsh-bridge-prompt-history-record-send ()
  "A recorded send prepends the text and returns the buffer to the draft slot."
  (let ((dsh-bridge--prompt-history (list (list "s1" "old")))
        (dsh-bridge--last-sent nil))
    (dsh-bridge-test--kill-prompt-buffer)
    (let ((buf (get-buffer-create dsh-bridge-prompt-buffer-name)))
      (with-current-buffer buf
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (dsh-bridge-test--install-walk "s1" 1 nil nil))
      (dsh-bridge--prompt-history-record-send "s1" "just sent" buf)
      (should (equal (cdr (assoc "s1" dsh-bridge--prompt-history))
                     (list "just sent" "old")))
      (with-current-buffer buf
        (should (null dsh-bridge--prompt-walk)))
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-prompt-history-edited-blocks-walk ()
  "Editing a history entry blocks walking with a `user-error' until it is
sent or reverted."
  (let ((dsh-bridge-pinned-target "s1"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'prompts (list "new" "old")))))))
        (insert "draft")
        (dsh-bridge-prompt-previous-history)
        (insert " edited")
        (should-error (dsh-bridge-prompt-previous-history) :type 'user-error)
        (should (equal (buffer-string) "new edited"))
        (should-error (dsh-bridge-prompt-next-history) :type 'user-error)
        (should (equal (buffer-string) "new edited"))))))

(ert-deftest dsh-bridge-prompt-revert-history ()
  "`revert-buffer' restores an edited history entry, or returns to the
draft when the entry shown is pristine."
  (let ((dsh-bridge-pinned-target "s1"))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should (eq revert-buffer-function #'dsh-bridge--revert-prompt-buffer))
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'prompts (list "new" "old")))))))
        (insert "my draft")
        (dsh-bridge-prompt-previous-history)
        ;; Edited entry: revert restores the pristine text.
        (insert " edited")
        (revert-buffer nil t)
        (should (equal (buffer-string) "new"))
        (should (equal (plist-get dsh-bridge--prompt-walk :index)
		       0))
        ;; Pristine entry: revert returns to the draft.
        (revert-buffer nil t)
        (should (equal (buffer-string) "my draft"))
        (should (null dsh-bridge--prompt-walk))))))

(ert-deftest dsh-bridge-send-text-records-history ()
  "A successful send records the prompt into the session history cache."
  (let ((dsh-bridge-pinned-target "s1")
        (dsh-bridge--prompt-history nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path payload)
                 (list nil
                          "{\"ok\":true,\"sessionId\":\"s1\",\"title\":\"T\"}"
                          200))))
      (dsh-bridge-send-text "hello"))
    (should (equal (cdr (assoc "s1" dsh-bridge--prompt-history))
                   (list "hello")))))

;;; The pending prompt queue in the prompt history

(defun dsh-bridge-test--pending-entry (id placement text &optional extra)
  "Build one `GET /prompts' pending entry for tests.
EXTRA alist pairs replace or add to the default fields."
  (let ((entry (list (cons 'id id) (cons 'placement placement)
		     (cons 'text text) (cons 'textOnly t)
		     (cons 'attachments nil))))
    (dolist (pair extra)
      (setf (alist-get (car pair) entry) (cdr pair)))
    entry))

(ert-deftest dsh-bridge-prompt-history-pending-prelude ()
  "M-p walks steering, then queued, then committed history."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending nil)
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (_method _path _payload)
		   (cons 200
			 (list (cons 'sessionId "s1")
			       (cons 'prompts (list "committed"))
			       (cons 'pending
				     (list (dsh-bridge-test--pending-entry
					    "m1" "steering" "steer")
					   (dsh-bridge-test--pending-entry
					    "m2" "queued" "queued"))))))))
	(insert "draft")
	(dsh-bridge-prompt-previous-history)
	(should (equal (buffer-string) "steer"))
	(should (equal (plist-get dsh-bridge--prompt-walk :draft)
		       "draft"))
	(should (equal (substring-no-properties (dsh-bridge--prompt-history-position))
		       " (1/3 · steering)"))
	(dsh-bridge-prompt-previous-history)
	(should (equal (buffer-string) "queued"))
	(should (equal (substring-no-properties (dsh-bridge--prompt-history-position))
		       " (2/3 · queued)"))
	(dsh-bridge-prompt-previous-history)
	(should (equal (buffer-string) "committed"))
	(should (equal (substring-no-properties (dsh-bridge--prompt-history-position))
		       " (3/3)"))
	(dsh-bridge-prompt-previous-history)
	(should (equal (buffer-string) "committed"))
	(dotimes (_ 3)
	  (dsh-bridge-prompt-next-history))
	(should (equal (buffer-string) "draft"))
	(should (null dsh-bridge--prompt-walk))))))

(ert-deftest dsh-bridge-prompt-pending-badge-and-header ()
  "The pending badge names placement and queued position, but gives an
attachment-only entry no special marker.  The header totals come from the
counts cache with no HTTP."
  (let ((dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m3" "steering" "steer")
			   (dsh-bridge-test--pending-entry
			    "m1" "queued" "one" '((position . 1)))
			   (dsh-bridge-test--pending-entry
			    "m2" "queued" ""
			    '((textOnly) (position . 2)
			      (attachments . (((kind . "file")
					       (name . "notes.txt")
					       (bytes . 12))))))))))
	(dsh-bridge--session-queue-counts '(("s1" . (2 . 1))))
	(dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
	(dsh-bridge--last-sent '(("s1" "one" . 1.0))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk "s1" 1
				     (cdr (assoc "s1" dsh-bridge--prompt-pending))
				     nil)
      (insert "one")
      (should (equal (substring-no-properties (dsh-bridge--prompt-history-position))
		     " (2/3 · queued 1/2)"))
      (setq-local dsh-bridge--prompt-walk
                  (plist-put dsh-bridge--prompt-walk :index 2))
      (should (equal (substring-no-properties (dsh-bridge--prompt-history-position))
		     " (3/3 · queued 2/2)"))
      (setq-local dsh-bridge--prompt-walk
                  (plist-put dsh-bridge--prompt-walk :index 1))
      (insert "one")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (error "header must not perform HTTP"))))
	(let ((header (dsh-bridge--prompt-header-line)))
	  (should (string-match-p "2 queued" header))
	  (should (string-match-p "1 steering" header))
	  (should-not (string-match-p "✓ sent" header)))))))

(ert-deftest dsh-bridge-prompt-open-seeds-queue-counts ()
  "Opening a prompt buffer seeds the header counts from the queue route."
  (let ((dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--fetch-models) #'ignore)
		((symbol-function 'dsh-bridge--fetch-context) #'ignore)
		((symbol-function 'dsh-bridge--plan-goal-refresh) #'ignore)
		((symbol-function 'dsh-bridge--pending-prompt-counts)
		 (lambda (_session) '(2 . 1))))
	(dsh-bridge--refresh-prompt-metadata))
      (should (equal (cdr (assoc "s1" dsh-bridge--session-queue-counts))
		     '(2 . 1))))))

(ert-deftest dsh-bridge-prompt-history-unbound-session-resolution ()
  "An unbound prompt adopts the host-resolved session when a walk starts."
  (let ((dsh-bridge-pinned-target nil)
	(dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending nil)
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (_method _path _payload)
		   (cons 200 (list (cons 'sessionId "s1")
				   (cons 'prompts (list "new" "old"))))))
		((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		 #'ignore))
	(insert "draft")
	(dsh-bridge-prompt-previous-history)
	(should (equal (buffer-string) "new"))
	(should (equal dsh-bridge--prompt-session "s1"))
	(should (equal (plist-get dsh-bridge--prompt-walk :session)
		       "s1"))
	(dsh-bridge-prompt-previous-history)
	(should (equal (buffer-string) "old"))))))

(ert-deftest dsh-bridge-prompt-history-pinned-unbound-binds-before-walk ()
  "A walk in an unbound prompt adopts the pin, so a later pin change
cannot retarget the displayed history."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending nil)
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (_method path _payload)
		   (should (equal path "/prompts?sessionId=s1"))
		   (cons 200 (list (cons 'sessionId "s1")
				   (cons 'prompts (list "new" "old"))))))
		((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		 #'ignore))
	(insert "draft")
	(dsh-bridge-prompt-previous-history)
	(should (equal dsh-bridge--prompt-session "s1"))
	(should (equal (plist-get dsh-bridge--prompt-walk :session)
		       "s1"))
	(dsh-bridge--set-pinned-target "s2")
	(should (equal dsh-bridge--prompt-session "s1"))
	(should (equal (plist-get dsh-bridge--prompt-walk :session)
		       "s1"))
	(should (equal (buffer-string) "new"))))))

(ert-deftest dsh-bridge-prompt-history-empty-unbound-stays-unbound ()
  "An empty history fetch does not adopt the host-resolved session."
  (let ((dsh-bridge-pinned-target nil)
	(dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending nil)
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _)
		   (cons 200 (list (cons 'sessionId "s1")
				   (cons 'prompts nil)
				   (cons 'pending nil))))))
	(insert "draft")
	(dsh-bridge-prompt-previous-history)
	(should-not dsh-bridge--prompt-session)
	(should-not dsh-bridge--prompt-walk)
	(should (equal (buffer-string) "draft"))))))

(ert-deftest dsh-bridge-prompt-history-pending-only-unbound-binds ()
  "A pending-only history adopts the host-resolved session and starts a walk."
  (let ((dsh-bridge-pinned-target nil)
	(dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending nil)
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _)
		   (cons 200 (list (cons 'sessionId "s1")
				   (cons 'prompts nil)
				   (cons 'pending
					 (list (dsh-bridge-test--pending-entry
						"m1" "queued" "queued")))))))
		((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		 #'ignore))
	(insert "draft")
	(dsh-bridge-prompt-previous-history)
	(should (equal dsh-bridge--prompt-session "s1"))
	(should (equal (plist-get dsh-bridge--prompt-walk :session)
		       "s1"))
	(should (equal (buffer-string) "queued"))))))

(ert-deftest dsh-bridge-prompt-steer-sends-exact-item ()
  "C-c C-t posts the shown item's id and flips it to steering."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry
			    "m1" "queued" "text" '((position . 1)))))))
	(dsh-bridge--session-queue-counts '(("s1" . (1 . 0))))
	(calls nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "text")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (method path payload)
		   (push (list method path payload) calls)
		   (cons 200 (list (cons 'accepted t))))))
	(dsh-bridge-prompt-steer))
      (should (equal (nreverse calls)
		     (list (list "POST" "/sessions/queue"
				 '((sessionId . "s1")
				   (itemId . "m1")
				   (action . "steer"))))))
      (should (equal (alist-get 'placement
				(car (cdr (assoc "s1" dsh-bridge--prompt-pending))))
		     "steering"))
      (should (equal (cdr (assoc "s1" dsh-bridge--session-queue-counts))
		     '(0 . 1))))))

(ert-deftest dsh-bridge-prompt-steer-refuses-non-queued ()
  "C-c C-t refuses a steering entry and a committed history entry."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "steering" "text")))))
	(dsh-bridge--session-queue-counts nil)
	(dsh-bridge--prompt-history '(("s1" "committed"))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (error "must not post"))))
	(should-error (dsh-bridge-prompt-steer) :type 'user-error))
      (setq-local dsh-bridge--prompt-walk
                  (plist-put dsh-bridge--prompt-walk :index 1))
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (error "must not post"))))
	(should-error (dsh-bridge-prompt-steer) :type 'user-error)))))

(ert-deftest dsh-bridge-prompt-steer-stale-keeps-text ()
  "A 409 from the host leaves the entry and the buffer untouched."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "text"))))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "text")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _)
		   (cons 409 (list (cons 'error "queued item is no longer pending"))))))
	(dsh-bridge-prompt-steer))
      (should (equal (buffer-string) "text"))
      (should (equal (alist-get 'placement
				(car (cdr (assoc "s1" dsh-bridge--prompt-pending))))
		     "queued")))))

(ert-deftest dsh-bridge-prompt-withdraw-keeps-text-and-clears-sent ()
  "C-c C-w removes the item but leaves its text as a modified draft."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "withdraw me")))))
	(dsh-bridge--session-queue-counts '(("s1" . (1 . 0))))
	(dsh-bridge--last-sent '(("s1" "withdraw me" . 1.0))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "withdraw me")
      (set-buffer-modified-p nil)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (cons 200 (list (cons 'accepted t)))))
		((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
	(dsh-bridge-prompt-withdraw))
      (should (equal (buffer-string) "withdraw me"))
      (should (null dsh-bridge--prompt-walk))
      (should (buffer-modified-p))
      (should (null (cdr (assoc "s1" dsh-bridge--prompt-pending))))
      (should (null (assoc "s1" dsh-bridge--last-sent)))
      (should (equal (cdr (assoc "s1" dsh-bridge--session-queue-counts))
		     '(0 . 0))))))

(ert-deftest dsh-bridge-prompt-withdraw-stale-keeps-entry ()
  "A 409 from the host leaves the walk position and the text untouched."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "text")))))
	(dsh-bridge--session-queue-counts '(("s1" . (1 . 0)))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "text")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _)
		   (cons 409 (list (cons 'error "queued item is no longer pending")))))
		((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
	(dsh-bridge-prompt-withdraw))
      (should (equal (buffer-string) "text"))
      (should (equal (plist-get dsh-bridge--prompt-walk :index)
		     0))
      (should (consp (assoc "s1" dsh-bridge--prompt-pending))))))

(ert-deftest dsh-bridge-send-and-exit-refuses-pending ()
  "C-c C-c on a pending history entry must not queue a second copy."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "text"))))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "text")
      (cl-letf (((symbol-function 'dsh-bridge--http)
		 (lambda (&rest _) (error "must not send"))))
	(should-error (dsh-bridge-send-and-exit) :type 'user-error)))))

(ert-deftest dsh-bridge-queue-changed-updates-counts-and-schedules ()
  "A queue-changed frame updates counts and schedules an at-draft refetch."
  (let ((dsh-bridge--session-queue-counts nil)
	(timers nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (insert "draft")
      (cl-letf (((symbol-function 'run-at-time)
		 (lambda (_secs _repeat function &rest args)
		   (push (cons function args) timers)
		   'fake-timer)))
	(dsh-bridge--notification-handle-events
	 '(((kind . "queue-changed") (sessionId . "s1")
	    (queued . 2) (steering . 1)))))
      (should (equal (cdr (assoc "s1" dsh-bridge--session-queue-counts))
		     '(2 . 1)))
      (should (equal (car timers)
		     (cons #'dsh-bridge--prompt-pending-refresh '("s1")))))))

(ert-deftest dsh-bridge-queue-changed-leaves-walking-buffer-alone ()
  "A queue-changed frame updates counts but never schedules a walking refetch."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge--session-queue-counts nil)
	(dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "queued text")))))
	(timers nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "queued text")
      (cl-letf (((symbol-function 'run-at-time)
		 (lambda (&rest _) (push t timers) 'fake-timer)))
	(dsh-bridge--notification-handle-events
	 '(((kind . "queue-changed") (sessionId . "s1")
	    (queued . 2) (steering . 1)))))
      (should (equal (cdr (assoc "s1" dsh-bridge--session-queue-counts))
		     '(2 . 1)))
      (should (equal (buffer-string) "queued text"))
      (should (null timers)))))

(ert-deftest dsh-bridge-prompt-walk-keeps-pending-identity-across-refresh ()
  "Another buffer's refresh cannot retarget a frozen pending walk."
  (let ((dsh-bridge--prompt-history nil)
	(dsh-bridge--session-queue-counts nil)
	(dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "first")
			   (dsh-bridge-test--pending-entry "m2" "queued" "second")))))
	(walker (generate-new-buffer " *dsh-queue-walker*"))
	(draft (generate-new-buffer " *dsh-queue-draft*")))
    (unwind-protect
	(progn
	  (dolist (buffer (list walker draft))
	    (with-current-buffer buffer
	      (dsh-bridge-prompt-mode)
	      (setq-local dsh-bridge--prompt-session "s1")))
	  (with-current-buffer walker
	    (dsh-bridge-test--install-walk
	     "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
	    (insert "first"))
	  (with-current-buffer draft
	    (insert "draft"))
	  (cl-letf (((symbol-function 'dsh-bridge--request)
		     (lambda (&rest _)
		       (cons 200
			     (list (cons 'sessionId "s1")
				   (cons 'prompts nil)
				   (cons 'pending
					 (list (dsh-bridge-test--pending-entry
						"m2" "queued" "second"))))))))
	    (dsh-bridge--prompt-pending-refresh "s1"))
	  (with-current-buffer walker
	    (should (equal (buffer-string) "first"))
	    (should (equal (alist-get 'id (dsh-bridge--prompt-current-pending))
			   "m1")))
	  (should (equal (mapcar (lambda (entry) (alist-get 'id entry))
				 (cdr (assoc "s1" dsh-bridge--prompt-pending)))
			 '("m2"))))
      (kill-buffer walker)
      (kill-buffer draft))))

(ert-deftest dsh-bridge-prompt-steer-renumbers-queued-snapshot ()
  "Steering one of three queued prompts leaves positions one and two."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (cl-loop for i from 1 to 3
			      collect (dsh-bridge-test--pending-entry
				       (format "m%d" i) "queued" (format "text %d" i)
				       (list (cons 'position i)))))))
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "text 1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (cons 200 (list (cons 'accepted t))))))
	(dsh-bridge-prompt-steer))
      (should (equal (mapcar (lambda (entry) (alist-get 'placement entry))
			     (plist-get dsh-bridge--prompt-walk :pending))
		     '("steering" "queued" "queued")))
      (should (equal (mapcar (lambda (entry) (alist-get 'position entry))
			     (plist-get dsh-bridge--prompt-walk :pending))
		     '(nil 1 2)))
      (should (equal (cdr (assoc "s1" dsh-bridge--session-queue-counts))
		     '(2 . 1))))))

(ert-deftest dsh-bridge-prompt-withdraw-renumbers-queued-cache ()
  "Withdrawing the first of three queued prompts renumbers the survivors."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (cl-loop for i from 1 to 3
			      collect (dsh-bridge-test--pending-entry
				       (format "m%d" i) "queued" (format "text %d" i)
				       (list (cons 'position i)))))))
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (insert "text 1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (cons 200 (list (cons 'accepted t)))))
		((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
	(dsh-bridge-prompt-withdraw))
      (let ((pending (cdr (assoc "s1" dsh-bridge--prompt-pending))))
	(should (equal (mapcar (lambda (entry) (alist-get 'id entry)) pending)
		       '("m2" "m3")))
	(should (equal (mapcar (lambda (entry) (alist-get 'position entry)) pending)
		       '(1 2)))))))

(ert-deftest dsh-bridge-prompt-withdraw-confirms-attachment-loss ()
  "The withdrawal confirmation discloses attachment and text retention."
  (let ((dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry
			    "m1" "queued" ""
			    '((textOnly)
			      (attachments . (((kind . "file")
					       (name . "notes.txt")
					       (bytes . 12))))))))))
	(confirmation nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (cl-letf (((symbol-function 'dsh-bridge--request)
		 (lambda (&rest _) (error "declined withdrawal must not post")))
		((symbol-function 'yes-or-no-p)
		 (lambda (prompt) (setq confirmation prompt) nil)))
	(dsh-bridge-prompt-withdraw))
      (should (string-match-p "no prompt text to keep" confirmation))
      (should (string-match-p "attachment will be discarded" confirmation)))))

(ert-deftest dsh-bridge-prompt-menu-enable-states ()
  "The prompt menu enables Send, navigation, and queue actions by walk state.
Send's enable form is simply `(not (dsh-bridge--menu-prompt-pending))'."
  (let ((dsh-bridge--prompt-history '(("s1" "committed")))
	(dsh-bridge--prompt-pending
	 (list (cons "s1"
		     (list (dsh-bridge-test--pending-entry "m1" "queued" "queued text")
			   (dsh-bridge-test--pending-entry
			    "m2" "steering" "steering text")))))
	(dsh-bridge--session-queue-counts nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (insert "draft")
      ;; A draft: nothing is pending, so Send can act; there is no newer
      ;; prompt and no pending queue entry under the cursor.
      (should-not (dsh-bridge--menu-prompt-pending))
      (should (dsh-bridge--menu-prompt-previous-enabled))
      (should-not (dsh-bridge--menu-prompt-next-enabled))
      (should-not (dsh-bridge--menu-prompt-steer-enabled))
      (should-not (dsh-bridge--menu-prompt-withdraw-enabled))
      ;; Walking the queued entry: Send is shaded (it would duplicate the
      ;; pending prompt), while both navigation directions and both queue
      ;; actions can act.
      (dsh-bridge-test--install-walk
       "s1" 0 (cdr (assoc "s1" dsh-bridge--prompt-pending)) nil)
      (erase-buffer)
      (insert "queued text")
      (set-buffer-modified-p nil)
      (should (dsh-bridge--menu-prompt-pending))
      (should (dsh-bridge--menu-prompt-next-enabled))
      (should (dsh-bridge--menu-prompt-previous-enabled))
      (should (dsh-bridge--menu-prompt-steer-enabled))
      (should (dsh-bridge--menu-prompt-withdraw-enabled))
      ;; A steering entry can be withdrawn, not steered again.
      (erase-buffer)
      (insert "steering text")
      (set-buffer-modified-p nil)
      (setq-local dsh-bridge--prompt-walk
                  (plist-put dsh-bridge--prompt-walk :index 1))
      (should-not (dsh-bridge--menu-prompt-steer-enabled))
      (should (dsh-bridge--menu-prompt-withdraw-enabled))
      ;; A committed entry: Send acts, the queue actions do not.
      (erase-buffer)
      (insert "committed")
      (set-buffer-modified-p nil)
      (setq-local dsh-bridge--prompt-walk
                  (plist-put dsh-bridge--prompt-walk :index 2))
      (should-not (dsh-bridge--menu-prompt-pending))
      (should-not (dsh-bridge--menu-prompt-steer-enabled))
      (should-not (dsh-bridge--menu-prompt-withdraw-enabled))
      ;; A modified walk blocks navigation, as M-p/M-n do.
      (insert " edited")
      (should-not (dsh-bridge--menu-prompt-previous-enabled))
      (should-not (dsh-bridge--menu-prompt-next-enabled)))))


;;; The view buffers

(ert-deftest dsh-bridge-view-mode-basics ()
  "The view mode is read-only and binds g/q/r/k/B/i/l/v plus RET and
M-p/M-n — and no compose/fetch/targeting verbs."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (should buffer-read-only)
    (should (eq major-mode 'dsh-bridge-view-mode)))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "g")) #'revert-buffer))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "q")) #'quit-window))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "r")) #'dsh-bridge-reply))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "k"))
              #'dsh-bridge-stop-session))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "B"))
              #'dsh-bridge-fork-turn))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "i"))
              #'dsh-bridge-receive))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "v"))
              #'dsh-bridge-view-toggle-activity))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "l"))
              #'dsh-bridge-list-sessions))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "RET"))
              #'dsh-bridge-view-enter))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "D"))
              #'dsh-bridge-describe-session))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "M-p"))
              #'dsh-bridge-view-previous-reply))
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "M-n"))
              #'dsh-bridge-view-next-reply))
  ;; The view map's own letters must not pick up the dispatcher's same-key
  ;; verbs.
  (dolist (spec '(("f" . dsh-bridge-fetch)
                  ("t" . dsh-bridge--dispatcher-pin)
                  ("u" . dsh-bridge--dispatcher-unpin)))
    (should-not (eq (lookup-key dsh-bridge-view-mode-map (kbd (car spec)))
                    (cdr spec)))))
(ert-deftest dsh-bridge-view-mode-gfm ()
  "When markdown-mode is loadable, the view mode derives from gfm-view-mode for
GFM rendering (read-only, native code-block font-locking); the bridge's own
keys win over the inherited markdown view map, which also contributes bare
outline navigation (p/n/f/b/u)."
  (when (require 'markdown-mode nil t)
    (with-temp-buffer
      (insert "# Heading\n")
      (dsh-bridge-view-mode)
      (should (derived-mode-p 'gfm-mode))
      (should font-lock-defaults)
      (should markdown-fontify-code-blocks-natively)
      (should buffer-read-only)
      ;; Effective bindings: the bridge's keys override the inherited
      ;; gfm-view-mode chain (which binds q to `kill-this-buffer' and
      ;; M-n/M-p to link navigation).
      (should (eq (key-binding (kbd "M-p")) #'dsh-bridge-view-previous-reply))
      (should (eq (key-binding (kbd "M-n")) #'dsh-bridge-view-next-reply))
      (should (eq (key-binding (kbd "g")) #'revert-buffer))
      (should (eq (key-binding (kbd "q")) #'quit-window))
      ;; gfm-view-mode's own map contributes bare outline navigation.
      (should (eq (key-binding (kbd "p")) #'markdown-outline-previous))
      (should (eq (key-binding (kbd "n")) #'markdown-outline-next)))))

(ert-deftest dsh-bridge-reply-binds-shown-session ()
  "`dsh-bridge-reply' in the output buffer binds the prompt to the shown
session and never touches the pinned target."
  (let ((dsh-bridge-pinned-target "target")
        (dsh-bridge--sessions-cache '(((id . "shown") (live . t))))
        (bound nil) (popped nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "shown")
      (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
                 (lambda (id) (setq bound id)
                         (get-buffer-create dsh-bridge-prompt-buffer-name)))
                ((symbol-function 'pop-to-buffer)
                 (lambda (buf action) (setq popped (list buf action)))))
        (dsh-bridge-reply))
      (should (equal bound "shown"))
      (should (equal dsh-bridge-pinned-target "target"))
      (should (equal (car popped) (get-buffer-create dsh-bridge-prompt-buffer-name)))
      (should (equal (cadr popped) dsh-bridge-prompt-display-action)))))

(ert-deftest dsh-bridge-reply-not-live-errors ()
  "Reply to an unknown session refuses without a resume attempt.
The id is absent from the cache, so no resume is tried and the command
signals a user-error."
  (let ((dsh-bridge--sessions-cache nil)
        (bound nil) (resumed nil) (caught nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "gone")
      (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
                 (lambda (id) (setq bound id)))
                ((symbol-function 'dsh-bridge--resume-session)
                 (lambda (id) (setq resumed id) nil)))
        (setq caught (should-error (dsh-bridge-reply) :type 'user-error)))
      (should (null bound))
      (should (null resumed))
      (should (string-match-p "unknown session"
                              (error-message-string caught))))))

(ert-deftest dsh-bridge-reply-resume-failure-keeps-host-message ()
  "A failed resume echoes the host's error, then the command signals.
The host's reason is what the user sees first; the caller's own error must
not be mistaken for the cause."
  (let ((dsh-bridge--sessions-cache '(((id . "saved-1") (live . nil))))
        (bound nil) (msg nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "saved-1")
      (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
                 (lambda (id) (setq bound id)))
                ((symbol-function 'dsh-bridge--resume-session)
                 (lambda (_id) (message "dsh-bridge: HTTP 409: subagent-owned") nil))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (should-error (dsh-bridge-reply) :type 'error))
      (should (null bound))
      (should (string-match-p "HTTP 409" msg)))))

;;; Fork (branch) a turn

(defun dsh-bridge-test--fork-record (turn end-seq)
  "A completed turn record for TURN carrying END-SEQ as its fork anchor."
  (append (dsh-bridge-test--view-turn
           turn 1000 (list (dsh-bridge-test--view-segment "reply" 1100 1)) 1200)
          (list (cons 'endSeq end-seq))))

(ert-deftest dsh-bridge-fork-turn-posts-ended-turn-and-opens-child ()
  "`B' forks the shown completed turn at its endSeq and opens the child.
The round trip posts the shown session id and the record's `endSeq' to
POST /fork, then opens the child's view and prompt."
  (let ((dsh-bridge--turns-cache
         (dsh-bridge-test--view-cache (list (dsh-bridge-test--fork-record 30 42))))
        (seen nil) (fetched nil) (prompted nil) (popped nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-turn 30)
      ;; Browsing state keeps the turn refresh off the wire: the seeded cache
      ;; is authoritative, so only the fork request is issued.
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (setq seen (list method path payload))
                   (cons 201 '((ok . t) (sessionId . "child")))))
                ((symbol-function 'dsh-bridge-fetch)
                 (lambda (id same-window) (setq fetched (list id same-window))))
                ((symbol-function 'dsh-bridge--prompt-buffer)
                 (lambda (id) (setq prompted id)
                         (get-buffer-create dsh-bridge-prompt-buffer-name)))
                ((symbol-function 'pop-to-buffer)
                 (lambda (buf &optional action) (setq popped (list buf action)))))
        (dsh-bridge-fork-turn))
      (should (equal (car seen) "POST"))
      (should (equal (cadr seen) "/fork"))
      (should (equal (alist-get 'sessionId (caddr seen)) "s1"))
      (should (equal (alist-get 'atSeq (caddr seen)) 42))
      (should (equal fetched '("child" t)))
      (should (equal prompted "child"))
      (should (equal (car popped) (get-buffer-create dsh-bridge-prompt-buffer-name)))
      (should (equal (cadr popped) dsh-bridge-prompt-display-action)))))

(ert-deftest dsh-bridge-fork-turn-refuses-open-turn ()
  "An open (still running) shown turn is refused: it has no `endSeq' anchor.
No request is issued."
  (let ((dsh-bridge--turns-cache
         (dsh-bridge-test--view-cache
          (list (dsh-bridge-test--view-turn
                 30 1000 (list (dsh-bridge-test--view-segment "partial" 1100 1))))))
        (requested nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-turn 30)
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) (setq requested t))))
        (should-error (dsh-bridge-fork-turn) :type 'user-error))
      (should-not requested))))

(ert-deftest dsh-bridge-fork-turn-refuses-empty-view ()
  "An empty view has no fork anchor; no request is issued."
  (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
        (requested nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-turn nil)
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) (setq requested t))))
        (should-error (dsh-bridge-fork-turn) :type 'user-error))
      (should-not requested))))

(ert-deftest dsh-bridge-fork-turn-refuses-outside-view ()
  "The command is a DSH-View verb; elsewhere it is a user error."
  (with-temp-buffer
    (should-error (dsh-bridge-fork-turn) :type 'user-error)))

(ert-deftest dsh-bridge-fork-turn-echoes-host-error ()
  "A failed fork echoes the host's error and opens nothing."
  (let ((dsh-bridge--turns-cache
         (dsh-bridge-test--view-cache (list (dsh-bridge-test--fork-record 30 42))))
        (fetched nil) (msg nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-turn 30)
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) (cons 409 '((error . "not completed")))))
                ((symbol-function 'dsh-bridge-fetch)
                 (lambda (&rest _) (setq fetched t)))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-fork-turn))
      (should-not fetched)
      (should (string-match-p "not completed" msg)))))

;;; Receive (the DSH→Emacs push; the outbox is invisible transport)

(defconst dsh-bridge-test--receive-turn
  '((turn . 2) (startedAt . 1000) (endedAt . 2000) (reason . "completed")
    (segments . (((text . "first") (time . 1100) (step . 1))
                 ((text . "newest") (time . 1200) (step . 2))))
    (files . (((path . "src/a.ts") (op . "write"))))))

(defun dsh-bridge-test--receive-turns-response-for (turn)
  "Return a successful `/turns' response containing TURN, or no turns for nil."
  (cons 200
        (list (cons 'sessionId "s2")
              (cons 'cwd "/w/sess2")
              (cons 'epoch 1)
              (cons 'turns (and turn (list turn))))))

(defvar dsh-bridge-test--receive-turns-response
  (dsh-bridge-test--receive-turns-response-for dsh-bridge-test--receive-turn))

(defvar dsh-bridge-test--receive-response
  (cons 200
        (list (cons 'entries
                    (list (list (cons 'id "e1")
                                (cons 'sessionId "s1")
                                (cons 'source "message-action")
                                (cons 'turn 1)
                                (cons 'ts 1000000))
                          (list (cons 'id "e2")
                                (cons 'sessionId "s2")
                                (cons 'source "message-action")
                                (cons 'turn 2)
                                (cons 'ts 2000000))))
              (cons 'overflowed nil))))

(defvar dsh-bridge-test--receive-acked nil)

(defun dsh-bridge-test--receive-request (method path payload)
  "Serve the outbox, turns, and ack fixtures used by the receive tests."
  (cond
   ((and (equal method "GET") (equal path "/outbox"))
    dsh-bridge-test--receive-response)
   ((and (equal method "GET") (string-prefix-p "/turns?" path))
    dsh-bridge-test--receive-turns-response)
   ((and (equal method "POST") (equal path "/outbox/ack"))
    (setq dsh-bridge-test--receive-acked payload)
    (cons 200 (list (cons 'ok t))))
   (t
    (cons 404 (list (cons 'error "unexpected request"))))))

(defmacro dsh-bridge-test--with-receive (&rest body)
  "Run BODY with receive HTTP stubbed and the output buffer cleaned up."
  (declare (indent 0) (debug t))
  `(let ((dsh-bridge--turns-cache nil)
	 (dsh-bridge-view-buffer-policy 'single)
         (dsh-bridge--sessions-cache nil)
         (dsh-bridge-test--receive-acked nil))
     (when (get-buffer dsh-bridge-view-buffer-name)
       (kill-buffer dsh-bridge-view-buffer-name))
     (unwind-protect
         (cl-letf (((symbol-function 'dsh-bridge--request)
                    #'dsh-bridge-test--receive-request))
           ,@body)
       (when (get-buffer dsh-bridge-view-buffer-name)
         (kill-buffer dsh-bridge-view-buffer-name)))))

(ert-deftest dsh-bridge-receive-shows-newest-and-acks-all ()
  "Receive renders the newest pushed turn and acks every collected id."
  (dsh-bridge-test--with-receive
    (dsh-bridge-receive)
    (should (equal dsh-bridge-test--receive-acked '((ids . ("e1" "e2")))))
    (with-current-buffer dsh-bridge-view-buffer-name
      (let ((text (buffer-string))
            (header (dsh-bridge--view-header-line)))
        (should (string-match-p "first" text))
        (should (string-match-p "newest" text))
        (should (< (string-match "first" text) (string-match "newest" text)))
        (should (string-match-p "Changed files: a.ts" text))
        (should (string-match-p " s2" header))
        (should (string-match-p "(1/1)" header))
        (should (string-match-p "done" header))
        (should-not (string-match-p "running" header)))
      (should (equal dsh-bridge--view-content-session "s2"))
      (should (equal dsh-bridge--view-turn 2))
      (should (eq dsh-bridge--view-browsing t))
      (should-not dsh-bridge--view-follow))))

(ert-deftest dsh-bridge-receive-multiple-messages-message ()
  "Several pending entries produce the honest 'received' message."
  (dsh-bridge-test--with-receive
    (let (msg)
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-receive))
      (should (string-match-p "2 messages received" msg)))))

(ert-deftest dsh-bridge-receive-single-message-message ()
  "One pending entry produces the singular 'received' message."
  (dsh-bridge-test--with-receive
    (let ((dsh-bridge-test--receive-response
           (cons 200
                 (list (cons 'entries
                             (list (list (cons 'id "e1")
                                         (cons 'sessionId "s2")
                                         (cons 'turn 2)
                                         (cons 'ts 1000000)))))))
          (msg nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-receive))
      (should (string-match-p "1 message received" msg))
      (should-not (string-match-p "1 messages received" msg)))))

(ert-deftest dsh-bridge-receive-overflow-warns ()
  "When the host reports outbox overflow, receive warns that it dropped
older messages; without the flag there is no warning."
  (dsh-bridge-test--with-receive
    (let ((dsh-bridge-test--receive-response
           (cons 200
                 (list (cons 'entries
                             (alist-get 'entries dsh-bridge-test--receive-response))
                       (cons 'overflowed t))))
          (msgs nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (push (apply #'format args) msgs))))
        (dsh-bridge-receive))
      (should (seq-some (lambda (m) (string-match-p "old messages dropped" m)) msgs))
      (should (seq-some (lambda (m) (string-match-p "messages received" m)) msgs))))
  (dsh-bridge-test--with-receive
    (let ((msgs nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (push (apply #'format args) msgs))))
        (dsh-bridge-receive))
      (should-not (seq-some (lambda (m) (string-match-p "old messages dropped" m))
                            msgs)))))

(ert-deftest dsh-bridge-receive-pops-by-default ()
  "With `dsh-bridge-receive-pop' (the default), receive selects the output
buffer."
  (dsh-bridge-test--with-receive
    (let ((popped nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (&rest _) (setq popped t))))
        (dsh-bridge-receive))
      (should popped))))

(ert-deftest dsh-bridge-receive-does-not-pop-when-disabled ()
  "With `dsh-bridge-receive-pop' nil, receive fills the output buffer without
selecting it."
  (dsh-bridge-test--with-receive
    (let ((popped nil)
          (dsh-bridge-receive-pop nil))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (&rest _) (setq popped t))))
        (dsh-bridge-receive))
      (should (null popped)))))

(ert-deftest dsh-bridge-receive-nothing-pending ()
  "With nothing pending, receive says so and leaves the output alone."
  (dsh-bridge-test--with-receive
    (let ((dsh-bridge-test--receive-response
           (cons 200 (list (cons 'entries nil))))
          (msg nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-receive))
      (should (string-match-p "No messages from the DSH bridge." msg))
      (should-not (get-buffer dsh-bridge-view-buffer-name)))))

(ert-deftest dsh-bridge-receive-sets-workspace-best-effort ()
  "Receive points the output buffer at the workspace returned by `/turns'."
  (dsh-bridge-test--with-receive
    (dsh-bridge-receive)
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal default-directory "/w/sess2/")))))

(ert-deftest dsh-bridge-receive-open-turn-follows ()
  "An open pushed turn enters turn-following state rather than browsing."
  (dsh-bridge-test--with-receive
    (let* ((open-turn '((turn . 2) (startedAt . 1000)
                        (segments . (((text . "streaming")
                                      (time . 1100) (step . 1))))))
           (dsh-bridge-test--receive-turns-response
            (dsh-bridge-test--receive-turns-response-for open-turn)))
      (dsh-bridge-receive))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (eq dsh-bridge--view-follow t))
      (should-not dsh-bridge--view-browsing)
      (should (string-match-p "continuing" (buffer-string))))))

(ert-deftest dsh-bridge-receive-missing-turn-does-not-ack ()
  "A pushed turn absent from `/turns' is diagnosed and left unacknowledged."
  (dsh-bridge-test--with-receive
    (let ((dsh-bridge-test--receive-turns-response
           (dsh-bridge-test--receive-turns-response-for nil))
          (msgs nil)
          (popped nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (push (apply #'format args) msgs)))
                ((symbol-function 'pop-to-buffer)
                 (lambda (&rest _) (setq popped t))))
        (dsh-bridge-receive))
      (should-not dsh-bridge-test--receive-acked)
      (should-not popped)
      (should-not (get-buffer dsh-bridge-view-buffer-name))
      (should (seq-some (lambda (m) (string-match-p "turn 2 is not in" m)) msgs))
      (should-not (seq-some (lambda (m) (string-match-p "messages received" m)) msgs)))))

(ert-deftest dsh-bridge-receive-turns-failure-does-not-ack ()
  "A failed `/turns' fetch leaves the collected entries unacknowledged."
  (dsh-bridge-test--with-receive
    (let ((dsh-bridge-test--receive-turns-response nil)
          (msgs nil)
          (popped nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (push (apply #'format args) msgs)))
                ((symbol-function 'pop-to-buffer)
                 (lambda (&rest _) (setq popped t))))
        (dsh-bridge-receive))
      (should-not dsh-bridge-test--receive-acked)
      (should-not popped)
      (should-not (get-buffer dsh-bridge-view-buffer-name))
      (should (seq-some (lambda (m) (string-match-p "failed to fetch turns" m)) msgs))
      (should-not (seq-some (lambda (m) (string-match-p "messages received" m)) msgs)))))

(ert-deftest dsh-bridge-receive-malformed-entry-does-not-ack ()
  "An entry without a session id or numeric turn is diagnosed, not acked."
  (dsh-bridge-test--with-receive
    (dolist (entry (list (list (cons 'id "e1") (cons 'turn 2))
                         (list (cons 'id "e1") (cons 'sessionId "s2"))))
      (let ((dsh-bridge-test--receive-response
             (cons 200 (list (cons 'entries (list entry)))))
            (msgs nil))
        (cl-letf (((symbol-function 'message)
                   (lambda (&rest args) (push (apply #'format args) msgs))))
          (dsh-bridge-receive))
        (should-not dsh-bridge-test--receive-acked)
        (should-not (get-buffer dsh-bridge-view-buffer-name))
        (should (seq-some
                 (lambda (m) (string-match-p "without a session id or turn number" m))
                 msgs))
        (should-not (seq-some (lambda (m) (string-match-p "messages received" m))
                              msgs))))))

;;; Turn navigation (M-p / M-n in the output buffer)

;; Navigation and view fixtures use turn records shaped like
;; `GET /dsh-bridge/turns' entries (see `dsh-bridge--turns-cache').

(defun dsh-bridge-test--view-segment (text &optional time step)
  "A turn-record segment alist for TEXT at TIME (default 1000) or STEP (default 1)."
  (list (cons 'text text)
        (cons 'time (or time 1000))
        (cons 'step (or step 1))))

(defun dsh-bridge-test--view-turn (turn started-at segments &optional ended-at reason files activity failure)
  "A turn-record alist: TURN number, STARTED-AT ms-epoch, SEGMENTS oldest first.
The turn is open (running) unless ENDED-AT is given; REASON defaults to
\"completed\".  FILES, when non-nil, is the changed-files list `GET /turns'
attaches to a turn that mutated files, as `((path . P) (op . O))' alists.
ACTIVITY, when non-nil, is the turn's host activity list (see
`dsh-bridge-test--view-thinking' et al.).  FAILURE, when non-nil, is the
turn's sanitized failure alist `(code . message)'."
  (let ((record (list (cons 'turn turn)
                      (cons 'startedAt started-at)
                      (cons 'segments segments))))
    (when ended-at
      (setq record (append record (list (cons 'endedAt ended-at)
                                        (cons 'reason (or reason "completed"))))))
    (when files
      (setq record (append record (list (cons 'files files)))))
    (when activity
      (setq record (append record (list (cons 'activity activity)))))
    (when failure
      (setq record (append record (list (cons 'failure failure)))))
    record))

(defun dsh-bridge-test--view-thinking (summary &optional seq ord step time)
  "A host `thinking' activity entry for SUMMARY."
  (list (cons 'kind "thinking")
        (cons 'summary summary)
        (cons 'seq (or seq 40))
        (cons 'ord (or ord 0))
        (cons 'step (or step 1))
        (cons 'time (or time 1000))))

(defun dsh-bridge-test--view-tool-call (name summary &optional call-id seq step time)
  "A host `tool-call' activity entry for NAME with SUMMARY."
  (list (cons 'kind "tool-call")
        (cons 'name name)
        (cons 'summary summary)
        (cons 'callId (or call-id "call-1"))
        (cons 'seq (or seq 41))
        (cons 'ord 0)
        (cons 'step (or step 1))
        (cons 'time (or time 1000))))

(defun dsh-bridge-test--view-tool-result (name &optional call-id is-error seq step time)
  "A host `tool-result' activity entry for NAME, failed when IS-ERROR."
  (list (cons 'kind "tool-result")
        (cons 'name name)
        (cons 'callId (or call-id "call-1"))
        (cons 'isError (and is-error t))
        (cons 'seq (or seq 42))
        (cons 'ord 0)
        (cons 'step (or step 1))
        (cons 'time (or time 1000))))

(defun dsh-bridge-test--view-file (path &optional op)
  "A changed-file row for the DSH-View footer: PATH with OP (default \"write\")."
  (list (cons 'path path) (cons 'op (or op "write"))))

;; The canonical s1 turn list for the navigation tests: three completed turns,
;; newest first.  Turn 30 has two segments (to exercise divider rendering in
;; navigation); its elapsed is 2s, turn 20's 4s, turn 10's 3s.
(defconst dsh-bridge-test--view-turns
  (list
   (dsh-bridge-test--view-turn 30 3000000
     (list (dsh-bridge-test--view-segment "newest first" 3000500 1)
           (dsh-bridge-test--view-segment "newest second" 3001000 2))
     3002000)
   (dsh-bridge-test--view-turn 20 2000000
     (list (dsh-bridge-test--view-segment "middle" 2001000 1))
     2004000)
   (dsh-bridge-test--view-turn 10 1000000
     (list (dsh-bridge-test--view-segment "oldest" 1001000 1))
     1003000))
  "Three-turn fixture, newest first: turn 30 (two segments), turn 20, turn 10.")

(defconst dsh-bridge-test--turns-response
  (cons 200
        (list (cons 'sessionId "s1")
              (cons 'turns dsh-bridge-test--view-turns)
              (cons 'epoch 0)
              (cons 'incremental nil))))

;; The package renders a turn's body and terminal suffix directly into the
;; buffer, so the whole-turn render the tests assert against is produced the
;; same way: insert the items, then insert the suffix.

(defmacro dsh-bridge-test--with-render-buffer (&rest body)
  "Evaluate BODY in a temp buffer in `dsh-bridge-view-mode'.
The caller's `dsh-bridge--view-activity' is carried over, so the production
renderers see the same state they would in the view."
  `(let ((activity dsh-bridge--view-activity))
     (with-temp-buffer
       (dsh-bridge-view-mode)
       (setq-local dsh-bridge--view-activity activity)
       (let ((inhibit-read-only t))
         ,@body))))

(defun dsh-bridge-test--view-turn-body (turn)
  "The body of TURN, as the package renders it.
Built through `dsh-bridge--view-render' in a temp buffer."
  (dsh-bridge-test--with-render-buffer
    (dsh-bridge--view-render (dsh-bridge--view-turn-items turn))
    (buffer-string)))

(defun dsh-bridge-test--view-turn-suffix (turn &optional session-id)
  "The terminal suffix TURN appends to its body in SESSION-ID's view.
The body is seeded first because the leading separator is decided from what
the buffer already holds.  TURN may be `new' (an empty body)."
  (dsh-bridge-test--with-render-buffer
    (when (consp turn)
      (dsh-bridge--view-render (dsh-bridge--view-turn-items turn)))
    (let ((start (point)))
      (dsh-bridge--view-insert-suffix turn session-id)
      (buffer-substring start (point)))))

(defun dsh-bridge-test--view-turn-render (turn &optional session-id)
  "Buffer text for the whole TURN record, or \"\" for nil.
A test-local composition of the production body and suffix inserters."
  (if (null turn)
      ""
    (dsh-bridge-test--with-render-buffer
      (dsh-bridge--view-render (dsh-bridge--view-turn-items turn))
      (dsh-bridge--view-insert-suffix turn session-id)
      (buffer-string))))

(defconst dsh-bridge-test--view-newest-rendered
  (dsh-bridge-test--view-turn-render (nth 0 dsh-bridge-test--view-turns)))

(defconst dsh-bridge-test--view-middle-rendered
  (dsh-bridge-test--view-turn-render (nth 1 dsh-bridge-test--view-turns)))

(defconst dsh-bridge-test--view-oldest-rendered
  (dsh-bridge-test--view-turn-render (nth 2 dsh-bridge-test--view-turns)))

(defun dsh-bridge-test--view-cache (turns &optional epoch)
  "A `dsh-bridge--turns-cache' alist for session \"s1\": TURNS (newest first)
at EPOCH (default 0)."
  (list (cons "s1" (cons (or epoch 0) turns))))

(defun dsh-bridge-test--kill-view-buffer ()
  "Kill every live DSH-View buffer and the shared view buffer."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (eq major-mode 'dsh-bridge-view-mode)
	(kill-buffer buffer))))
  (let ((buffer (get-buffer dsh-bridge-view-buffer-name)))
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(defun dsh-bridge-test--turns-response-alist (turns &optional epoch incremental)
  "A `/turns' response alist: TURNS (default the fixture list) at EPOCH
(default 0), with INCREMENTAL true only when requested."
  (list (cons 'sessionId "s1")
        (cons 'turns (or turns dsh-bridge-test--view-turns))
        (cons 'epoch (or epoch 0))
        (cons 'incremental (and incremental t))))

(ert-deftest dsh-bridge-view-turn-navigation ()
  "M-p/M-n cycle the output buffer through the session's turns, newest first.
A turn renders as the whole run from a prompt to a reply — its committed
segments joined by `---' horizontal rules, the finished turn ending cleanly
after its last segment."
  (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
        (dsh-bridge--session-status nil)
        (newest (nth 0 dsh-bridge-test--view-turns)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((inhibit-read-only t))
        (insert (dsh-bridge-test--view-turn-render newest))
        (setq-local dsh-bridge--view-turn (alist-get 'turn newest)))
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (method path _payload)
                   (should (equal method "GET"))
                   ;; The seeded cache makes the refresh incremental.
                   (should (string-prefix-p "/turns?sessionId=s1&"
                                            path))
                   dsh-bridge-test--turns-response)))
        ;; First M-p from rest (the newest turn): step one older.
        (dsh-bridge-view-previous-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-middle-rendered))
        (should (eq dsh-bridge--view-browsing t))
        (should (string-match-p " (2/3)" (dsh-bridge--view-header-line)))
        ;; Older, then at the oldest it stays.
        (dsh-bridge-view-previous-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-oldest-rendered))
        (should (string-match-p " (3/3)" (dsh-bridge--view-header-line)))
        (dsh-bridge-view-previous-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-oldest-rendered))
        ;; M-n walks back toward the newest; arriving there resumes
        ;; turn-following.
        (dsh-bridge-view-next-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-middle-rendered))
        (dsh-bridge-view-next-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-newest-rendered))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing))
        (should (string-match-p " (latest/3)" (dsh-bridge--view-header-line)))))))

(ert-deftest dsh-bridge-view-turn-navigation-waiting ()
  "M-p from a post-send `(running...)' placeholder reaches the prior turn.
The placeholder is anchored to the awaited turn, which has no record yet, so a
miss on that lookup must step from *before* the list start; treating it as
\"already showing the newest cached turn\" stepped past it."
  (let ((dsh-bridge--turns-cache
         (dsh-bridge-test--view-cache dsh-bridge-test--view-turns)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 30)
      (should (eq dsh-bridge--view-waiting t))
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) dsh-bridge-test--turns-response)))
        (dsh-bridge-view-previous-reply))
      (should (equal (buffer-string) dsh-bridge-test--view-newest-rendered))
      (should (equal dsh-bridge--view-turn 30))
      (should (eq dsh-bridge--view-browsing t))
      (should (null dsh-bridge--view-waiting))
      (should (string-match-p " (1/3)" (dsh-bridge--view-header-line)))
      ;; The walk then continues to the next older turn as usual.
      (dsh-bridge-view-previous-reply)
      (should (equal (buffer-string) dsh-bridge-test--view-middle-rendered)))))

(ert-deftest dsh-bridge-view-turn-navigation-waiting-single-turn ()
  "With one cached turn, M-p from the placeholder shows it instead of refusing.
The old step arithmetic saw the awaited turn's miss as position 0 and stepped
to position 1, which is past the single cached turn: it reported \"at the
oldest turn\" and left the placeholder on screen."
  (let* ((only (list (nth 0 dsh-bridge-test--view-turns)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache only))
         (response (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns only)
                                   (cons 'epoch 0)
                                   (cons 'incremental nil)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 30)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) response)))
        (dsh-bridge-view-previous-reply))
      (should (equal (buffer-string) dsh-bridge-test--view-newest-rendered))
      (should (equal dsh-bridge--view-turn 30))
      (should (eq dsh-bridge--view-browsing t)))))

(ert-deftest dsh-bridge-view-turn-navigation-waiting-return ()
  "M-n from the newest cached turn returns to the awaited turn's placeholder.
While the session runs a turn with no `/turns' record, the newest cached turn
is closed, so the live tail is the unrecorded turn: M-n there must re-enter
following state as the `(running...)' placeholder, not stop on that turn.
With the session idle, the same step keeps the plain follow fill."
  (let ((dsh-bridge--turns-cache
         (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
        (newest (car dsh-bridge-test--view-turns)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      ;; A running session whose newest cached turn (30) is already closed.
      (setq-local dsh-bridge--session-status '(("s1" running . 3000000)))
      (dsh-bridge--view-fill "s1" newest nil t)
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) dsh-bridge-test--turns-response)))
        (dsh-bridge-view-next-reply))
      (should (eq dsh-bridge--view-waiting t))
      (should (equal dsh-bridge--view-turn 31))
      (should (eq dsh-bridge--view-follow t))
      (should (null dsh-bridge--view-browsing))
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder))
      (should (equal (dsh-bridge--view-turn-position) " (latest/3)")))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      ;; The same session gone idle: the newest cached turn is the tail.
      (setq-local dsh-bridge--session-status '(("s1" idle)))
      (dsh-bridge--view-fill "s1" newest nil t)
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) dsh-bridge-test--turns-response)))
        (dsh-bridge-view-next-reply))
      (should (null dsh-bridge--view-waiting))
      (should (eq dsh-bridge--view-follow t))
      (should (equal dsh-bridge--view-turn 30))
      (should (equal (buffer-string) dsh-bridge-test--view-newest-rendered))
      (should (equal (dsh-bridge--view-turn-position) " (latest/3)")))))

(ert-deftest dsh-bridge-view-turn-navigation-no-turns ()
  "With no turns, M-p reports it and leaves the buffer alone."
  (let ((dsh-bridge--turns-cache nil)
        (msg nil))
    (with-temp-buffer
      (insert "content")
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (_method _path _payload)
                   (cons 200 (list (cons 'sessionId "s1") (cons 'turns nil)))))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-view-previous-reply))
      (should (equal (buffer-string) "content"))
      (should (string-match-p "no turns" msg)))))

(ert-deftest dsh-bridge-fetch-resets-turn-navigation ()
  "Fetching a fresh turn resets turn navigation to rest: no mid-browse state,
and the view is bound to the fetched turn's number."
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single)
        (dsh-bridge--turns-cache nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"turns\":["
                                  "{\"turn\":2,\"startedAt\":1000,\"endedAt\":2000,\"reason\":\"completed\",\"segments\":["
                                  "{\"text\":\"fresh\",\"time\":1000000,\"step\":1}]}]}")
                          200))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-browsing t))
      (dsh-bridge-fetch)
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (equal (buffer-string) "fresh\n\n"))
        (should (null dsh-bridge--view-browsing))
        (should (equal dsh-bridge--view-turn 2)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-turn-render-dividers ()
  "A turn renders its segments joined by GFM horizontal-rule dividers.  A
running turn ends with the propertized `(continuing...)' marker; a completed
turn ends after its last segment's trailing blank line."
  (let ((multi (dsh-bridge-test--view-turn 30 3000000
                (list (dsh-bridge-test--view-segment "a" 3000500 1)
                      (dsh-bridge-test--view-segment "b" 3001000 2))
                3002000))
        (open (dsh-bridge-test--view-turn 40 4000000
               (list (dsh-bridge-test--view-segment "growing" 4001000 1))))
        (open-multi (dsh-bridge-test--view-turn 41 4100000
                     (list (dsh-bridge-test--view-segment "a" 4100500 1)
                           (dsh-bridge-test--view-segment "b" 4101000 2))))
        (aborted (dsh-bridge-test--view-turn 50 5000000
                  (list (dsh-bridge-test--view-segment "partial" 5001000 1))
                  5001000 "aborted"))
        (marker dsh-bridge--view-running-marker))
    ;; Two segments, completed: rule-only boundary, no label, no footer.
    (should (equal (dsh-bridge-test--view-turn-render multi)
                   "a\n\n---\nb\n\n"))
    ;; A running turn ends with the marker after its last segment's blank
    ;; line.
    (should (equal (dsh-bridge-test--view-turn-render open)
                   (concat "growing\n\n" marker)))
    (should (equal (dsh-bridge-test--view-turn-render open-multi)
                   (concat "a\n\n---\nb\n\n" marker)))
    ;; The marker is propertized, so it reads as furniture, never model text.
    (let ((rendered (dsh-bridge-test--view-turn-render open)))
      (should (text-property-any 0 (length rendered)
                                 'dsh-bridge-turn-marker t rendered))
      (should (eq (get-text-property 0 'face marker)
                  'dsh-bridge-view-marker-face)))
    ;; A completed turn — even an abnormal one — ends cleanly.
    (should (equal (dsh-bridge-test--view-turn-render aborted) "partial\n\n"))
    ;; nil renders empty.
    (should (equal (dsh-bridge-test--view-turn-render nil) ""))))

(ert-deftest dsh-bridge-view-render-helpers-require-a-record ()
  "The render helpers reject a non-record TURN.
An empty view clears through `dsh-bridge--view-fill' itself, which never
routes nil through them; a nil or non-record argument is a caller error."
  (should-error (dsh-bridge--view-turn-items nil) :type 'error)
  (should-error (dsh-bridge--view-insert-suffix nil "s1") :type 'error))

(ert-deftest dsh-bridge-view-fill-append-preserves-point ()
  "Refilling a growing turn splices: point inside the earlier content
survives, while point parked at the end follows the new tail.  Replacing the
shown turn resets point."
  (let* ((one (dsh-bridge-test--view-turn 7 7000000
              (list (dsh-bridge-test--view-segment "first" 7001000 1))))
        (two (dsh-bridge-test--view-turn 7 7000000
              (list (dsh-bridge-test--view-segment "first" 7001000 1)
                    (dsh-bridge-test--view-segment "second" 7002000 2))))
        (other (dsh-bridge-test--view-turn 8 8000000
                (list (dsh-bridge-test--view-segment "other turn" 8001000 1))))
        (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      ;; Read a middle position of the first segment, then append.
      (goto-char 3)
      (dsh-bridge--view-fill "s1" two nil t t)
      (should (equal (point) 3))
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render two)))
      ;; Point parked at the very end follows the new tail rather than
      ;; staying behind the appended segment.
      (goto-char (point-max))
      (dsh-bridge--view-fill "s1" two nil t t)
      (should (equal (point) (point-max)))
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render two)))
      ;; A different turn is a swap, not an append: point goes to the top.
      (dsh-bridge--view-fill "s1" other nil t)
      (should (equal (point) (point-min))))))

(ert-deftest dsh-bridge-view-fill-splices-and-tails ()
  "An append leaves earlier text byte-identical and tails the window when
point sits at the end; completion drops the terminal marker and its blank
line without resetting point.  The spliced body always equals the reference
render."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second" 7002000 2))
         (open (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (done (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2) 7003000))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list done two open))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" open nil t)
      (setq-local dsh-bridge--view-follow t)
      (goto-char (point-max))
      (dsh-bridge--view-fill "s1" two nil t t)
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render two "s1")))
      (should (equal (point) (point-max)))
      (should (equal (how-many "(continuing\\.\\.\\.)" (point-min) (point-max))
                     1))
      ;; A mid-body reader is untouched by the next append.
      (goto-char 3)
      (dsh-bridge--view-fill "s1" two nil t t)
      (should (equal (point) 3))
      ;; Completion drops the marker and its blank line, keeping the tail.
      (goto-char (point-max))
      (dsh-bridge--view-fill "s1" done nil t t)
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render done "s1")))
      (should (equal (point) (point-max)))
      (should-not (text-property-any (point-min) (point-max)
                                     'dsh-bridge-turn-marker t)))))

(ert-deftest dsh-bridge-view-fill-tails-a-non-selected-window ()
  "A DSH-View displayed in a non-selected window still follows its tail.
Each window has its own point, so the fill's `goto-char' moves only the
buffer's point.  A window parked at the end, or anywhere on the terminal
furniture, must chase the new tail; a window parked in the body keeps its
place."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second" 7002000 2))
         (one (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one)))
         (view (generate-new-buffer " *dsh-bridge-view-window*"))
         (other (generate-new-buffer " *dsh-bridge-other-window*"))
         (config (current-window-configuration))
         (view-window nil))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) view)
          (with-current-buffer view
            (dsh-bridge-view-mode)
            (dsh-bridge--view-fill "s1" one nil t)
            (setq-local dsh-bridge--view-follow t)
            (goto-char (point-max)))
          (setq view-window (selected-window))
          ;; Display something else in a second, selected window.  The
          ;; view's window keeps the tail as its own saved point.
          (select-window (split-window))
          (set-window-buffer (selected-window) other)
          (should-not (eq view-window (selected-window)))
          (should (= (window-point view-window)
                     (with-current-buffer view (point-max))))
          ;; Appending a segment moves the window's point to the new tail.
          (with-current-buffer view
            (dsh-bridge--view-fill "s1" two nil t t))
          (should (= (window-point view-window)
                     (with-current-buffer view (point-max))))
          ;; Point anywhere on the "(continuing...)" furniture follows too.
          (set-window-point view-window
                            (with-current-buffer view (1- (point-max))))
          (with-current-buffer view
            (dsh-bridge--view-fill "s1" two nil t t))
          (should (= (window-point view-window)
                     (with-current-buffer view (point-max))))
          ;; A window parked in the body is not dragged to the tail.
          (set-window-point view-window 3)
          (with-current-buffer view
            (dsh-bridge--view-fill "s1" two nil t t))
          (should (= (window-point view-window) 3)))
      (set-window-configuration config)
      (kill-buffer view)
      (kill-buffer other))))

(ert-deftest dsh-bridge-view-fill-rebuild-tails-a-non-selected-window ()
  "A full rebuild leaves a non-selected tail window at the new tail.
`erase-buffer' collapses every marker to `point-min', so the rebuild has
to remember which displayed windows were parked on the tail; the
buffer's `goto-char' cannot reach them."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (one (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (other-turn (dsh-bridge-test--view-turn
                      8 8000000
                      (list (dsh-bridge-test--view-segment "other" 8001000 1))))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list other-turn one)))
         (view (generate-new-buffer " *dsh-bridge-view-window*"))
         (other (generate-new-buffer " *dsh-bridge-other-window*"))
         (config (current-window-configuration))
         (view-window nil))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) view)
          (with-current-buffer view
            (dsh-bridge-view-mode)
            (dsh-bridge--view-fill "s1" one nil t)
            (setq-local dsh-bridge--view-follow t)
            (goto-char (point-max)))
          (setq view-window (selected-window))
          (select-window (split-window))
          (set-window-buffer (selected-window) other)
          ;; A different turn rebuilds the body instead of splicing it.
          (with-current-buffer view
            (dsh-bridge--view-fill "s1" other-turn nil t t))
          (should (= (window-point view-window)
                     (with-current-buffer view (point-max))))
          (select-window view-window)
          (should (= (point) (point-max))))
      (set-window-configuration config)
      (kill-buffer view)
      (kill-buffer other))))

(ert-deftest dsh-bridge-view-fill-falls-back-on-divergence ()
  "Every recorded-identity mismatch rebuilds the whole body instead of splicing.
A text marker planted in the body survives a splice and collapses to
`point-min' on a rebuild, which distinguishes the two.  The record holds the
length and the boundary identities, so a middle insertion or an edit inside
the body is not detected; a recorded boundary that no longer matches is.
Text appended after the terminal suffix is not a reason to rebuild: the
buffer is renderer-owned, so the splice deletes it with the suffix."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second" 7002000 2))
         (one (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (gap (dsh-bridge-test--view-turn 7 7000000 (list seg2)))
         (other (dsh-bridge-test--view-turn 8 8000000 (list seg1)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-follow t)
      (cl-labels ((refill (turn)
                    (dsh-bridge--view-fill "s1" turn nil t t)
                    (equal (buffer-string)
                           (dsh-bridge-test--view-turn-render turn "s1"))))
        ;; Control: equal epoch and a prefix -> splice keeps the marker.
        (refill one)
        (let ((probe (copy-marker 3)))
          (should (refill two))
          (should (equal (marker-position probe) 3))
          (set-marker probe nil))
        ;; Epoch changed -> rebuild.
        (refill one)
        (let ((probe (copy-marker 3))
              (dsh-bridge--turns-cache
               (dsh-bridge-test--view-cache (list two one) 1)))
          (should (refill two))
          (should (equal (marker-position probe) (point-min)))
          (set-marker probe nil))
        ;; Non-numeric epoch -> rebuild.
        (refill one)
        (let ((probe (copy-marker 3))
              (dsh-bridge--turns-cache
               (list (cons "s1" (cons nil (list two one))))))
          (should (refill two))
          (should (equal (marker-position probe) (point-min)))
          (set-marker probe nil))
        ;; A segment-key gap -> rebuild.
        (refill one)
        (let ((probe (copy-marker 3)))
          (should (refill gap))
          (should (equal (marker-position probe) (point-min)))
          (set-marker probe nil))
        ;; Text after the suffix is deleted with it, not a reason to
        ;; rebuild.
        (refill one)
        (let ((probe (copy-marker 3)))
          (let ((inhibit-read-only t))
            (goto-char (point-max))
            (insert "stray"))
          (should (refill two))
          (should (equal (marker-position probe) 3))
          (set-marker probe nil))
        ;; A different turn -> rebuild.
        (refill one)
        (let ((probe (copy-marker 3)))
          (should (refill other))
          (should (equal (marker-position probe) (point-min)))
          (set-marker probe nil))
        ;; Recorded activity-toggle state differs from the current -> rebuild.
        (refill one)
        (let ((probe (copy-marker 3)))
          (setq-local dsh-bridge--view-activity (not dsh-bridge--view-activity))
          (should (refill two))
          (should (equal (marker-position probe) (point-min)))
          (set-marker probe nil))))))

;;; Turn activity

(ert-deftest dsh-bridge-view-activity-render-order ()
  "Activity weaves between segments per step: thinking, text, then tools.
A segment's edge takes a blank line; consecutive activity lines are
adjacent; the `---' divider survives only between adjacent segments.
Every item leaves the buffer ready for the next one."
  (let ((turn (dsh-bridge-test--view-turn
                7 7000000
                (list (dsh-bridge-test--view-segment "answer one" 7001000 1)
                      (dsh-bridge-test--view-segment "answer two" 7002000 2))
                7003000 "completed" nil
                (list (dsh-bridge-test--view-thinking "think one" 10 0 1 7001000)
                      (dsh-bridge-test--view-tool-call "read" "src/a.ts" "c1" 11 1 7001100)
                      (dsh-bridge-test--view-tool-result "read" "c1" nil 12 1 7001200)
                      (dsh-bridge-test--view-thinking "think two" 20 0 2 7002000)
                      (dsh-bridge-test--view-tool-call "edit" "src/a.ts" "c2" 21 2 7002100)
                      (dsh-bridge-test--view-tool-result "edit" "c2" t 22 2 7002200)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity t)
      ;; Summaries go through the production wrapper so the expectation
      ;; holds whether the view derives from `gfm-view-mode' or not (a
      ;; load-time choice depending on markdown-mode's presence).
      (should (equal (dsh-bridge-test--view-turn-body turn)
                     (concat "\u22ef thinking: " (dsh-bridge--view-literal "think one") "\n\n"
                             "answer one\n\n"
                             "\u2713 read " (dsh-bridge--view-literal "src/a.ts") "\n"
                             "\u22ef thinking: " (dsh-bridge--view-literal "think two") "\n\n"
                             "answer two\n\n"
                             "\u2717 edit " (dsh-bridge--view-literal "src/a.ts") "\n"))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (should (equal (dsh-bridge-test--view-turn-body turn)
                     "answer one\n\n---\nanswer two\n\n")))))

(ert-deftest dsh-bridge-view-turn-items-keeps-step-segments ()
  "Every segment a step carries renders, in host order, joined by the divider.
The host fold does not dedupe segments by step, so the item pipeline must
not either: dropping one would vanish reply text."
  (let ((turn (dsh-bridge-test--view-turn
               7 7000000
               (list (dsh-bridge-test--view-segment "part one" 7001000 1)
                     (dsh-bridge-test--view-segment "part two" 7002000 1)
                     (dsh-bridge-test--view-segment "next step" 7003000 2))
               7004000)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (should (equal (dsh-bridge-test--view-turn-body turn)
                     "part one\n\n---\npart two\n\n---\nnext step\n\n")))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity t)
      (should (equal (length (dsh-bridge--view-turn-items turn)) 3))
      (should (equal (dsh-bridge-test--view-turn-body turn)
                     "part one\n\n---\npart two\n\n---\nnext step\n\n")))))

(ert-deftest dsh-bridge-view-item-separator-rules ()
  "Separators are chosen from the buffer at insertion time.
A segment's edge takes a blank line; consecutive activity lines are
adjacent, and adjacent segments take the divider.  Each item leaves the
buffer ready for the next one."
  (let ((dsh-bridge--view-activity t)
        (seg-a (cons 'segment (dsh-bridge-test--view-segment "a" 1000 1)))
        (seg-b (cons 'segment (dsh-bridge-test--view-segment "b" 2000 2)))
        (think-a (cons 'thinking
                       (dsh-bridge-test--view-thinking "t" 5 0 1 1000)))
        (call-a (cons 'tool-call
                      (dsh-bridge-test--view-tool-call
                       "read" "src/a.ts" "c1" 7 1 1000)))
        (call-b (cons 'tool-call
                      (dsh-bridge-test--view-tool-call
                       "read" "src/a.ts" "c2" 6 2 1000))))
    (cl-labels ((pair (first second)
                  (dsh-bridge-test--with-render-buffer
                    (dsh-bridge--view-render (list first second))
                    (substring-no-properties (buffer-string)))))
      (should (equal (pair seg-a seg-b) "a\n\n---\nb\n\n"))
      (should (equal (pair seg-a think-a) "a\n\n\u22ef thinking: t\n"))
      (should (equal (pair think-a seg-a) "\u22ef thinking: t\n\na\n\n"))
      (should (equal (pair think-a call-a)
                     "\u22ef thinking: t\n\u2192 read src/a.ts\n"))
      (should (equal (pair think-a call-b)
                     "\u22ef thinking: t\n\u2192 read src/a.ts\n"))
      (dsh-bridge-test--with-render-buffer
        (dsh-bridge--view-render (list seg-a))
        (should (equal (substring-no-properties (buffer-string)) "a\n\n"))))))

(ert-deftest dsh-bridge-view-segment-padding-normalized ()
  "A segment's model padding is trimmed, not stacked onto the separator.
The host serves committed reply text verbatim, and a real model commonly
ends a step with a newline or a whole blank line; the renderer trims the
text and supplies exactly the item protocol's spacing."
  (dolist (pad '("\n" "\n\n" "\n\n\n" "  \n\n" "\r\n\r\n"))
    (let ((turn (dsh-bridge-test--view-turn
                 1 1000000
                 (list (dsh-bridge-test--view-segment (concat "head" pad) 1000100 1)
                       (dsh-bridge-test--view-segment (concat pad "tail") 1000200 2))
                 1000300)))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (should (equal (dsh-bridge-test--view-turn-body turn)
                       "head\n\n---\ntail\n\n")))))
  ;; Leading whitespace counts as padding and is trimmed with the rest.
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (should (equal (dsh-bridge-test--view-turn-body
                    (dsh-bridge-test--view-turn
                     1 1000000
                     (list (dsh-bridge-test--view-segment "    code\n" 1000100 1))
                     1000300))
                   "code\n\n")))
  ;; A trailing blank line no longer widens the gap before an open turn's
  ;; terminal marker either.
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (should (equal (dsh-bridge-test--view-turn-render
                    (dsh-bridge-test--view-turn
                     1 1000000
                     (list (dsh-bridge-test--view-segment "growing\n\n" 1000100 1))))
                   (concat "growing\n\n" dsh-bridge--view-running-marker)))))

(ert-deftest dsh-bridge-view-fill-splices-padded-segments ()
  "A padded appended segment splices to exactly the full render.
The recorded body length must stay in lockstep with the normalized text,
so the saved prefix is untouched and the delta lands at the body end."
  (let* ((seg1 (dsh-bridge-test--view-segment "first\n\n" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second\n\n" 7002000 2))
         (open (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two open))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-follow t)
      (dsh-bridge--view-fill "s1" open nil t)
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render open "s1")))
      (goto-char (point-max))
      (let ((probe (copy-marker 3)))
        (dsh-bridge--view-fill "s1" two nil t t)
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render two "s1")))
        (should (equal (point) (point-max)))
        ;; The marker survives, so this was a splice, not a full rebuild.
        (should (equal (marker-position probe) 3))
        (set-marker probe nil)))))

(ert-deftest dsh-bridge-view-activity-line-grammar ()
  "Activity lines carry their kind's prefix, face, and identity.
A call with a result renders settled; an unpaired result keeps its own
line and cannot be mistaken for a call line."
  (let* ((dsh-bridge--view-activity t)
         (thinking-entry (dsh-bridge-test--view-thinking "one two" 10 1 2 1000))
         (call-entry (dsh-bridge-test--view-tool-call
                      "read" "src/a.ts" "call-9" 11 1 1000))
         (same-entry (dsh-bridge-test--view-tool-call
                      "read" "read" "call-9" 11 1 1000))
         (empty-entry (dsh-bridge-test--view-tool-call
                       "read" "" "call-9" 11 1 1000))
         (ok-entry (dsh-bridge-test--view-tool-result
                    "read" "call-9" nil 12 1 1000))
         (bad-entry (dsh-bridge-test--view-tool-result
                     "read" "call-9" t 13 1 1000)))
    (cl-labels ((render (entries)
                  (dsh-bridge-test--with-render-buffer
                    (dsh-bridge--view-render
                     (mapcar (lambda (entry)
                               (cons (intern (alist-get 'kind entry)) entry))
                             entries))
                    (buffer-string))))
      (let ((thinking (render (list thinking-entry))))
        (should (equal (substring-no-properties thinking)
                       "\u22ef thinking: one two\n"))
        (should (eq (get-text-property 0 'face thinking)
                    'dsh-bridge-view-activity-face))
        (should (eq (get-text-property
                     (length dsh-bridge--view-thinking-prefix)
                     'face thinking)
                    'dsh-bridge-view-thinking-face))
        (should (eq (get-text-property
                     (length dsh-bridge--view-thinking-prefix)
                     'font-lock-face thinking)
                    'dsh-bridge-view-thinking-face))
        (should (equal (get-text-property 0 'dsh-bridge-activity thinking)
                       '(10 . 1)))
        ;; The identity property spans the terminal newline.
        (should (equal (get-text-property
                        (1- (length thinking)) 'dsh-bridge-activity thinking)
                       '(10 . 1))))
      (let ((call (render (list call-entry))))
        (should (equal (substring-no-properties call) "\u2192 read src/a.ts\n"))
        (should (eq (get-text-property 0 'face call)
                    'dsh-bridge-view-activity-face))
        (should (equal (get-text-property 0 'dsh-bridge-activity call)
                       "call-9")))
      (let ((same (render (list same-entry)))
            (empty (render (list empty-entry))))
        (should (equal (substring-no-properties same) "\u2192 read\n"))
        (should (equal (substring-no-properties empty) "\u2192 read\n")))
      (let ((settled-ok (render (list call-entry ok-entry)))
            (settled-bad (render (list call-entry bad-entry))))
        (should (equal (substring-no-properties settled-ok)
                       "\u2713 read src/a.ts\n"))
        (should (equal (substring-no-properties settled-bad)
                       "\u2717 read src/a.ts\n"))
        (should (eq (get-text-property 0 'face settled-bad)
                    'dsh-bridge-view-activity-error-face))
        ;; The line keeps the call's identity, not the result's.
        (should (equal (get-text-property 0 'dsh-bridge-activity settled-ok)
                       "call-9")))
      (let ((orphan (render (list ok-entry))))
        (should (equal (substring-no-properties orphan) "\u2713 read\n"))
        (should (equal (get-text-property 0 'dsh-bridge-activity orphan)
                       '(tool-result . "call-9"))))
      (should-not (text-property-any
                   0 (length (render (list call-entry)))
                   'dsh-bridge-turn-marker t
                   (render (list call-entry)))))))

(ert-deftest dsh-bridge-view-activity-only-turn ()
  "A turn with no text segment renders its activity and its footer.
With activity off, the same turn renders as just its footer, with no leading
blank line (the empty body sits flush)."
  (let ((turn (dsh-bridge-test--view-turn
               7 7000000 nil 7003000 "completed"
               (list (dsh-bridge-test--view-file "logic.ts"))
               (list (dsh-bridge-test--view-thinking "guard both sites" 10 0 1 7001000)
                     (dsh-bridge-test--view-tool-call "edit" "src/logic.ts" "c1" 11 1 7001100)
                     (dsh-bridge-test--view-tool-result "edit" "c1" nil 12 1 7001200)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity t)
      ;; Summaries go through the production wrapper so the expectation
      ;; holds whether the view derives from `gfm-view-mode' or not.
      (should (equal (substring-no-properties (dsh-bridge-test--view-turn-render turn "s1"))
                     (concat "\u22ef thinking: " (dsh-bridge--view-literal "guard both sites") "\n"
                             "\u2713 edit " (dsh-bridge--view-literal "src/logic.ts") "\n\n"
                             "Changed files: logic.ts"))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (should (equal (substring-no-properties (dsh-bridge-test--view-turn-render turn "s1"))
                     "Changed files: logic.ts")))))

(ert-deftest dsh-bridge-view-activity-splice ()
  "Activity appends splice in place; a toggle flip forces a rebuild."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (think1 (dsh-bridge-test--view-thinking "one" 10 0 1 7001000))
         (call1 (dsh-bridge-test--view-tool-call "read" "src/a.ts" "c1" 11 1 7001100))
         (result1 (dsh-bridge-test--view-tool-result "read" "c1" nil 12 1 7001200))
         (one (dsh-bridge-test--view-turn 7 7000000 (list seg1) nil nil nil (list think1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1) nil nil nil
                                          (list think1 call1 result1)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one)))
         ;; The first fill counts as a session change and reseeds the toggle
         ;; from this option, so bind it for the whole test.
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (should dsh-bridge--view-activity)
      (setq-local dsh-bridge--view-follow t)
      (let ((probe (copy-marker 3)))
        (dsh-bridge--view-fill "s1" two nil t t)
        (should (equal (substring-no-properties (buffer-string))
                       (substring-no-properties
                        (dsh-bridge-test--view-turn-render two "s1"))))
        ;; Spliced, not rebuilt: a marker inside the first segment survived.
        (should (equal (marker-position probe) 3))
        (set-marker probe nil))
      ;; A toggle flip mismatches the recorded :activity and rebuilds.
      (dsh-bridge--view-fill "s1" one nil t t)
      (let ((probe (copy-marker 3)))
        (setq-local dsh-bridge--view-activity nil)
        (dsh-bridge--view-fill "s1" one nil t t)
        (should (equal (marker-position probe) (point-min)))
        (set-marker probe nil)))))

(ert-deftest dsh-bridge-view-tool-call-settles-in-place ()
  "A call and its result render as one settled line.
The line keeps the call's identity, not the result's, so a second result
can find it again."
  (let* ((call (dsh-bridge-test--view-tool-call
                "read" "src/a.ts" "c1" 11 1 7001100))
         (result (dsh-bridge-test--view-tool-result
                  "read" "c1" nil 12 1 7001200))
         (turn (dsh-bridge-test--view-turn
                7 7000000 nil 7003000 "completed" nil (list call result)))
         (dsh-bridge--view-activity t))
    (dsh-bridge-test--with-render-buffer
      (dsh-bridge--view-render (dsh-bridge--view-turn-items turn))
      (should (equal (substring-no-properties (buffer-string))
                     "\u2713 read src/a.ts\n"))
      (should (equal (get-text-property (point-min) 'dsh-bridge-activity)
                     "c1"))
      (should (equal (mapcar (lambda (item)
                               (list (car item)
                                     (alist-get 'callId (cdr item))))
                             (dsh-bridge--view-turn-items turn))
                     '((tool-call "c1") (tool-result "c1")))))))

(ert-deftest dsh-bridge-view-completion-splices ()
  "An arriving result rewrites its call's line in place.
The body matches the reference render, and a marker inside the already
rendered prefix survives, so this was a splice rather than a rebuild."
  (let* ((seg (dsh-bridge-test--view-segment "first" 7001000 1))
         (call (dsh-bridge-test--view-tool-call
                "read" "src/a.ts" "c1" 11 1 7001100))
         (result (dsh-bridge-test--view-tool-result
                  "read" "c1" nil 12 1 7001200))
         (running (dsh-bridge-test--view-turn
                   7 7000000 (list seg) nil nil nil (list call)))
         (settled (dsh-bridge-test--view-turn
                   7 7000000 (list seg) nil nil nil (list call result)))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list settled running)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" running nil t)
      (setq-local dsh-bridge--view-follow t)
      (goto-char (point-max))
      (let ((probe (copy-marker 3)))
        (dsh-bridge--view-fill "s1" settled nil t t)
        (should (equal (substring-no-properties (buffer-string))
                       (substring-no-properties
                        (dsh-bridge-test--view-turn-render settled "s1"))))
        (should (equal (marker-position probe) 3))
        (should (equal (point) (point-max)))
        (should (string-match-p "\u2713 read src/a.ts" (buffer-string)))
        (should-not (string-match-p "\u2192 read src/a.ts" (buffer-string)))
        (set-marker probe nil)))))

(ert-deftest dsh-bridge-view-completion-missing-target-rebuilds ()
  "A splice whose call line lost its property falls back to a rebuild.
The body is still correct, and the old prefix's marker is gone."
  (let* ((seg (dsh-bridge-test--view-segment "first" 7001000 1))
         (call (dsh-bridge-test--view-tool-call
                "read" "src/a.ts" "c1" 11 1 7001100))
         (result (dsh-bridge-test--view-tool-result
                  "read" "c1" nil 12 1 7001200))
         (running (dsh-bridge-test--view-turn
                   7 7000000 (list seg) nil nil nil (list call)))
         (settled (dsh-bridge-test--view-turn
                   7 7000000 (list seg) nil nil nil (list call result)))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list settled running)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" running nil t)
      (setq-local dsh-bridge--view-follow t)
      (let ((probe (copy-marker 3)))
        ;; An external edit could remove the line's identity; the splice
        ;; must notice and rebuild rather than leave a running line.
        (let ((inhibit-read-only t))
          (remove-text-properties (point-min) (point-max)
                                  '(dsh-bridge-activity nil)))
        (dsh-bridge--view-fill "s1" settled nil t t)
        (should (equal (substring-no-properties (buffer-string))
                       (substring-no-properties
                        (dsh-bridge-test--view-turn-render settled "s1"))))
        (should (equal (marker-position probe) (point-min)))
        (set-marker probe nil)))))

(ert-deftest dsh-bridge-view-orphan-result-keeps-its-line ()
  "A result whose call is absent renders its own line, as before.
A result before its call in the record degrades the same way rather than
editing a line that does not exist yet."
  (let* ((call (dsh-bridge-test--view-tool-call
                "read" "src/a.ts" "c1" 11 1 7001100))
         (result (dsh-bridge-test--view-tool-result
                  "read" "c1" nil 12 1 7001200))
         (orphan (dsh-bridge-test--view-turn
                  7 7000000 nil 7003000 "completed" nil (list result)))
         (reversed (dsh-bridge-test--view-turn
                    7 7000000 nil 7003000 "completed" nil (list result call)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" orphan nil t)
      (should (equal (substring-no-properties (buffer-string))
                     "\u2713 read\n"))
      (should (equal (plist-get dsh-bridge--view-provenance :length) 1))
      (should (equal (plist-get dsh-bridge--view-provenance :first)
                     '(tool-result . "c1")))
      (should (equal (plist-get dsh-bridge--view-provenance :last)
                     '(tool-result . "c1"))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" reversed nil t)
      (should (equal (substring-no-properties (buffer-string))
                     "\u2713 read\n\u2192 read src/a.ts\n")))))

(ert-deftest dsh-bridge-view-multiple-results-last-wins ()
  "Each result edits the call line; the last result in host order wins.
A second result arriving later is a new operation, so the splice applies it
without re-reading the call line's text.  A later success also replaces the
earlier error prefix and face."
  (let* ((seg (dsh-bridge-test--view-segment "first" 7001000 1))
         (call (dsh-bridge-test--view-tool-call
                "read" "src/a.ts" "c1" 11 1 7001100))
         (ok (dsh-bridge-test--view-tool-result
              "read" "c1" nil 12 1 7001200))
         (bad (dsh-bridge-test--view-tool-result
               "read" "c1" t 13 1 7001300))
         (ok-again (dsh-bridge-test--view-tool-result
                    "read" "c1" nil 14 1 7001400))
         (one (dsh-bridge-test--view-turn
               7 7000000 (list seg) nil nil nil (list call ok)))
         (two (dsh-bridge-test--view-turn
               7 7000000 (list seg) nil nil nil (list call ok bad)))
         (three (dsh-bridge-test--view-turn
                 7 7000000 (list seg) nil nil nil
                 (list call ok bad ok-again)))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list three two one)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (setq-local dsh-bridge--view-follow t)
      (goto-char (point-max))
      (let ((probe (copy-marker 3)))
        (dsh-bridge--view-fill "s1" two nil t t)
        (should (equal (substring-no-properties (buffer-string))
                       (substring-no-properties
                        (dsh-bridge-test--view-turn-render two "s1"))))
        (should (string-match-p "\u2717 read src/a.ts"
                                (buffer-string)))
        (should (equal (marker-position probe) 3))
        (dsh-bridge--view-fill "s1" three nil t t)
        (should (equal (substring-no-properties (buffer-string))
                       (substring-no-properties
                        (dsh-bridge-test--view-turn-render three "s1"))))
        (should (string-match-p "\u2713 read src/a.ts" (buffer-string)))
        (should-not (string-match-p " (error)" (buffer-string)))
        (should (equal (marker-position probe) 3))
        (set-marker probe nil)))))

(ert-deftest dsh-bridge-view-turn-items-order ()
  "Items interleave per step: thinking, segments, then tool activity.
The ordering is the single place that defines the view's render order."
  (let* ((seg1 (dsh-bridge-test--view-segment "one" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "two" 7002000 2))
         (think1 (dsh-bridge-test--view-thinking "a" 10 0 1 7001000))
         (think2 (dsh-bridge-test--view-thinking "b" 20 0 2 7002000))
         (call (dsh-bridge-test--view-tool-call
                "read" "src/a.ts" "c1" 11 1 7001100))
         (result (dsh-bridge-test--view-tool-result
                  "read" "c1" nil 12 1 7001200))
         (turn (dsh-bridge-test--view-turn
                7 7000000 (list seg1 seg2) nil nil nil
                (list think1 call result think2)))
         (dsh-bridge--view-activity t))
    (should (equal
             (mapcar (lambda (item)
                       (let ((entry (cdr item)))
                         (list (car item)
                               (or (alist-get 'kind entry) 'segment)
                               (alist-get 'step entry))))
                     (dsh-bridge--view-turn-items turn))
             '((thinking "thinking" 1)
               (segment segment 1)
               (tool-call "tool-call" 1)
               (tool-result "tool-result" 1)
               (thinking "thinking" 2)
               (segment segment 2))))))

(ert-deftest dsh-bridge-view-activity-toggle-command ()
  "The toggle flips the buffer-local state, rebuilds, echoes, keeps point."
  (let* ((turn (dsh-bridge-test--view-turn
                7 7000000 (list (dsh-bridge-test--view-segment "reply" 7001000 1))
                nil nil nil (list (dsh-bridge-test--view-thinking "one" 10 0 1 7001000))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list turn)))
         (messages nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" turn nil t)
      (should-not dsh-bridge--view-activity)
      (cl-letf (((symbol-function 'dsh-bridge--view-turns-cache-refresh) #'ignore)
                ((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (push (apply #'format format-string args) messages))))
        (goto-char 5)
        (dsh-bridge-view-toggle-activity)
        (should dsh-bridge--view-activity)
        (should (equal (substring-no-properties (buffer-string))
                       (substring-no-properties
                        (dsh-bridge-test--view-turn-render turn "s1"))))
        ;; A mid-body point keeps its approximate place across the rebuild.
        (should (= (point) 5))
        (should (string-match-p "shown" (car messages)))
        (dsh-bridge-view-toggle-activity)
        (should-not dsh-bridge--view-activity)
        (should (string-match-p "hidden" (car messages)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (should-error (dsh-bridge-view-toggle-activity) :type 'user-error))))

(ert-deftest dsh-bridge-view-toggle-activity-waiting ()
  "The toggle works from the post-send placeholder, so early activity shows.
A waiting view has no record for its awaited turn until the host folds one;
the toggle must still flip, and the refresh it forces folds the synthetic
activity-only record in."
  (let ((dsh-bridge--turns-cache nil)
        (messages nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-waiting-fill "s1" 2)
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder))
      (cl-letf (((symbol-function 'dsh-bridge--view-turns-cache-refresh)
                 (lambda (_session-id)
                   (setq dsh-bridge--turns-cache
                         (dsh-bridge-test--view-cache
                          (list (dsh-bridge-test--view-turn
                                 3 3000000 nil nil nil nil
                                 (list (dsh-bridge-test--view-thinking
                                        "early" 10 0 1 3000100))))))))
                ((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (push (apply #'format format-string args) messages))))
        (should-not dsh-bridge--view-activity)
        (dsh-bridge-view-toggle-activity)
        (should dsh-bridge--view-activity)
        (should (null dsh-bridge--view-waiting))
        (should (equal dsh-bridge--view-turn 3))
        (should (string-match-p "early" (buffer-string)))
        (should (string-match-p "shown" (car messages)))))))

(ert-deftest dsh-bridge-view-toggle-activity-waiting-without-activity ()
  "Toggling from the placeholder before any activity flips but stays waiting."
  (let ((dsh-bridge--turns-cache nil)
        (messages nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-waiting-fill "s1" 2)
      (cl-letf (((symbol-function 'dsh-bridge--view-turns-cache-refresh) #'ignore)
                ((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (push (apply #'format format-string args) messages))))
        (dsh-bridge-view-toggle-activity)
        (should dsh-bridge--view-activity)
        (should dsh-bridge--view-waiting)
        (should (equal dsh-bridge--view-turn 3))
        (should (equal (buffer-string) dsh-bridge--view-running-placeholder))
        (should (string-match-p "shown" (car messages)))))))

(ert-deftest dsh-bridge-turns-record-stale-by-activity ()
  "A candidate whose newest activity entry predates the reference is stale.
The per-turn window slides, so the entry count alone cannot separate an older
response from a newer one (both sit at the cap); the newest `seq' can."
  (let* ((think (dsh-bridge-test--view-thinking "one" 10 0 1 1000))
         (call (dsh-bridge-test--view-tool-call "read" "a" "c1" 11 1 1100))
         (base (dsh-bridge-test--view-turn 7 1000 nil nil nil nil (list think)))
         (more (dsh-bridge-test--view-turn 7 1000 nil nil nil nil (list think call)))
         (old-window (dsh-bridge-test--view-turn
                      7 1000 nil nil nil nil
                      (list (dsh-bridge-test--view-thinking "a" 5 0 1 1000)
                            (dsh-bridge-test--view-tool-call "read" "a" "c1" 60 1 1060))))
         (new-window (dsh-bridge-test--view-turn
                      7 1000 nil nil nil nil
                      (list (dsh-bridge-test--view-thinking "b" 6 0 1 1000)
                            (dsh-bridge-test--view-tool-call "read" "a" "c2" 61 1 1061))))
         (none (dsh-bridge-test--view-turn 7 1000 nil nil nil nil nil)))
    (should (dsh-bridge--turns-record-stale-p base more))
    (should-not (dsh-bridge--turns-record-stale-p more base))
    (should-not (dsh-bridge--turns-record-stale-p more more))
    ;; Equal entry counts, different windows: the newest seq decides.
    (should (dsh-bridge--turns-record-stale-p old-window new-window))
    (should-not (dsh-bridge--turns-record-stale-p new-window old-window))
    ;; Losing activity the reference already has is stale; gaining it is not.
    (should (dsh-bridge--turns-record-stale-p none more))
    (should-not (dsh-bridge--turns-record-stale-p more none))))

(ert-deftest dsh-bridge-view-activity-window-slide-rebuilds ()
  "A slid activity window is no longer a prefix, so the fill rebuilds whole.
The host's per-turn cap drops the oldest entries, so a re-sent record's
boundary identities no longer match the recorded ones; the provenance check
must re-render rather than splice a tail under a body that is no longer
there."
  (let* ((think (dsh-bridge-test--view-thinking "one" 5 0 1 7000000))
         (call (dsh-bridge-test--view-tool-call "read" "a" "c1" 6 1 7000100))
         (result (dsh-bridge-test--view-tool-result "read" "c1" nil 7 1 7000200))
         (one (dsh-bridge-test--view-turn 7 7000000 nil nil nil nil (list think call)))
         (two (dsh-bridge-test--view-turn 7 7000000 nil nil nil nil (list call result)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (let ((probe (copy-marker 3)))
        (dsh-bridge--view-fill "s1" two nil t t)
        ;; Rebuilt, not spliced: the old body, and the marker in it, is gone.
        (should (equal (marker-position probe) (point-min)))
        (set-marker probe nil))
      (should (equal (substring-no-properties (buffer-string))
                     (substring-no-properties
                      (dsh-bridge-test--view-turn-render two "s1")))))))

(ert-deftest dsh-bridge-activity-changed-refetch-gate ()
  "`activity-changed' schedules a refetch only while a view renders activity."
  (let ((calls nil)
        (dsh-bridge--turns-changed-timers nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_secs _repeat function &rest args)
                   (push (cons function args) calls))))
        (dsh-bridge--notification-handle-events
         (list (list (cons 'kind "activity-changed") (cons 'sessionId "s1"))))
        (should-not calls)
        (setq-local dsh-bridge--view-activity t)
        (dsh-bridge--notification-handle-events
         (list (list (cons 'kind "activity-changed") (cons 'sessionId "s1"))))
        (should (equal (cdr (car calls)) '("s1")))
        (should (eq (car (car calls)) #'dsh-bridge--turns-changed))
        ;; A frame for another session does not touch this view's session.
        (setq calls nil)
        (dsh-bridge--notification-handle-events
         (list (list (cons 'kind "activity-changed") (cons 'sessionId "s2"))))
        (should-not calls)))))

(ert-deftest dsh-bridge-view-literal-markdown ()
  "Summaries are code-spanned under gfm-view-mode and raw otherwise."
  (should (equal (dsh-bridge--longest-backtick-run "a``b`c") 2))
  (should (equal (dsh-bridge--longest-backtick-run "plain") 0))
  ;; Outside a gfm-view-mode buffer the text is inserted verbatim.
  (should (equal (dsh-bridge--view-literal "a*b*") "a*b*"))
  (cl-letf (((symbol-function 'derived-mode-p)
             (lambda (mode) (eq mode 'gfm-view-mode))))
    (should (equal (dsh-bridge--view-literal "**/*.spec.ts") "`**/*.spec.ts`"))
    (should (equal (dsh-bridge--view-literal "a``b") "```a``b```"))
    (should (equal (dsh-bridge--view-literal "`pwd`") "`` `pwd` ``"))
    (should (equal (dsh-bridge--view-literal "") ""))))

(ert-deftest dsh-bridge-view-turn-renders-empty-p ()
  "Only a settled turn with nothing to draw for this buffer is empty.
That means no reply segments, no activity to draw, no failure note, and no
changed-files footer.  The running marker and the footer both count as
content, so a refill must still take a record that carries either.  An open
turn stays non-empty whatever it is parked on, since its note only adds to
the running marker that is already terminal furniture."
  (let ((blank (dsh-bridge-test--view-turn
                2 2000000 nil 2000900 "completed" nil
                (list (dsh-bridge-test--view-tool-call "read" "a.ts" "c1" 11 1 2000200))))
        (bare (dsh-bridge-test--view-turn 3 3000000 nil 3000900 "completed"))
        (with-files (dsh-bridge-test--view-turn
                     2 2000000 nil 2000900 "completed"
                     (list (dsh-bridge-test--view-file "a.ts"))))
        (open (dsh-bridge-test--view-turn 2 2000000 nil nil nil nil nil))
        (textual (dsh-bridge-test--view-turn
                  2 2000000 (list (dsh-bridge-test--view-segment "reply" 2000100 1)) 2000900)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity nil)
      (should (dsh-bridge--view-turn-renders-empty-p blank))
      (should (dsh-bridge--view-turn-renders-empty-p bare))
      (should-not (dsh-bridge--view-turn-renders-empty-p with-files))
      (should-not (dsh-bridge--view-turn-renders-empty-p open))
      (should-not (dsh-bridge--view-turn-renders-empty-p textual))
      (should-not (dsh-bridge--view-turn-renders-empty-p nil))
      (setq-local dsh-bridge--view-activity t)
      (should-not (dsh-bridge--view-turn-renders-empty-p blank))
      ;; The toggle being on is not itself content: a record carrying no
      ;; activity entry still draws nothing.
      (should (dsh-bridge--view-turn-renders-empty-p bare))
      ;; Parking an open turn on a query, an approval, or an answer echo
      ;; does not make it empty.
      (setq-local dsh-bridge--view-activity nil)
      (let ((dsh-bridge--pending-questions (list (cons "s1" (cons "q1" nil)))))
        (should-not (dsh-bridge--view-turn-renders-empty-p open)))
      (let ((dsh-bridge--pending-approvals
             (list (cons "s1" (list (cons "a1" (list :tool-name "Bash")))))))
        (should-not (dsh-bridge--view-turn-renders-empty-p open)))
      (let ((dsh-bridge-view-answer-echo t)
            (dsh-bridge--view-answer-notes
             (list (cons "s1" (list :baseline :unknown :text "yes")))))
        (should-not (dsh-bridge--view-turn-renders-empty-p open))))))

(ert-deftest dsh-bridge-view-failure-text ()
  "Known failure codes map to fixed display strings; unknown ones fall back
to the host message, and a blank message (e.g. the privacy-blanked AUTH) falls
back to a generic phrase."
  (should (equal (dsh-bridge--failure-text (list (cons 'code "AUTH") (cons 'message "")))
                 "API key is invalid"))
  (should (equal (dsh-bridge--failure-text (list (cons 'code "QUOTA") (cons 'message "")))
                 "Request quota exhausted."))
  (should (equal (dsh-bridge--failure-text (list (cons 'code "ACCOUNT_QUOTA") (cons 'message "")))
                 "Request quota exhausted."))
  (should (equal (dsh-bridge--failure-text (list (cons 'code "ACCOUNT_SIGNED_OUT") (cons 'message "")))
                 "Stopped because you signed out of DeepSeek."))
  (should (equal (dsh-bridge--failure-text (list (cons 'message "rate limited")))
                 "rate limited"))
  (should (equal (dsh-bridge--failure-text (list (cons 'message "")))
                 "the turn failed")))

(ert-deftest dsh-bridge-view-failure-suffix-note ()
  "A completed failed turn renders its failure note as terminal furniture.
The note follows any body text (a partial turn keeps its text alongside the
failure) and makes the record non-empty."
  (let ((failed-text (dsh-bridge-test--view-turn
                      7 7000000
                      (list (dsh-bridge-test--view-segment "partial" 7001000 1))
                      7002000 "error" nil nil
                      (list (cons 'code "AUTH") (cons 'message ""))))
        (failed-empty (dsh-bridge-test--view-turn
                       8 8000000 nil 8002000 "error" nil nil
                       (list (cons 'code "AUTH") (cons 'message "")))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity nil)
      (let ((text-suffix (dsh-bridge-test--view-turn-suffix failed-text "s1"))
            (empty-suffix (dsh-bridge-test--view-turn-suffix failed-empty "s1")))
        (should (string-match-p "API key is invalid" text-suffix))
        (should (string-match-p "API key is invalid" empty-suffix))
        (should (string-match-p "failed" text-suffix)))
      (should-not (dsh-bridge--view-turn-renders-empty-p failed-text))
      (should-not (dsh-bridge--view-turn-renders-empty-p failed-empty)))))

(ert-deftest dsh-bridge-turn-complete-refetch-error-note ()
  "A turn that fails with no text becomes an explicit terminal failure note.
The host serves a failure-only record with empty `segments'; the waiting view
must fill it (rather than blank to idle), showing the failure note where the
`(running...)' placeholder was."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil)
        (response (concat "{\"sessionId\":\"s1\",\"turns\":["
                          "{\"turn\":3,\"startedAt\":3000000,"
                          "\"endedAt\":3009000,\"reason\":\"error\","
                          "\"segments\":[],"
                          "\"failure\":{\"code\":\"AUTH\",\"message\":\"\"}}]}")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2)
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder)))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil response 200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1" "error" 3
                                          (list (cons 'code "AUTH") (cons 'message "")))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "API key is invalid" (buffer-string)))
        (should (null dsh-bridge--view-waiting))
        (should (equal dsh-bridge--view-turn 3))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-refetch-error-partial ()
  "A turn that emitted partial text then failed keeps that text and adds the
failure note, rather than one replacing the other."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil)
        (response (concat "{\"sessionId\":\"s1\",\"turns\":["
                          "{\"turn\":3,\"startedAt\":3000000,"
                          "\"endedAt\":3009000,\"reason\":\"error\","
                          "\"segments\":[{\"text\":\"partial reply\","
                          "\"time\":3001000,\"step\":1}],"
                          "\"failure\":{\"code\":\"RATE_LIMIT\","
                          "\"message\":\"rate limited\"}}]}")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil response 200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1" "error" 3)
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "partial reply" (buffer-string)))
        (should (string-match-p "rate limited" (buffer-string)))
        (should (null dsh-bridge--view-waiting))
        (should (equal dsh-bridge--view-turn 3))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-link-target ()
  "A local file link's line is parsed from its anchor or a :LINE suffix.
Declined: non-file URLs, plain links with no line, unknown fragments."
  (should (equal (dsh-bridge--view-link-target "PLAN.md#L169") '("PLAN.md" . 169)))
  (should (equal (dsh-bridge--view-link-target "emacs/dsh-bridge.el#L24-L30")
                 '("emacs/dsh-bridge.el" . 24)))
  (should (equal (dsh-bridge--view-link-target "/abs/PLAN.md#l7") '("/abs/PLAN.md" . 7)))
  (should (equal (dsh-bridge--view-link-target "PLAN.md:169") '("PLAN.md" . 169)))
  (dolist (url '("https://x/y#L1" "PLAN.md" "PLAN.md#section" "PLAN.md#" "#L1"
                 "PLAN.md#L0" ""))
    (should-not (dsh-bridge--view-link-target url))))

(ert-deftest dsh-bridge-view-follow-file-link ()
  "The hook opens a line link at its line and declines every other URL."
  (let ((opened nil)
        (line nil))
    (cl-letf (((symbol-function 'find-file)
               (lambda (file &rest _) (setq opened file)))
              ((symbol-function 'goto-line)
               (lambda (n &rest _) (setq line n))))
      (should (dsh-bridge--view-follow-file-link "emacs/dsh-bridge.el#L24-L30"))
      (should (equal opened "emacs/dsh-bridge.el"))
      (should (equal line 24))
      (setq opened nil line nil)
      (should-not (dsh-bridge--view-follow-file-link "https://x/y#L1"))
      (should-not (dsh-bridge--view-follow-file-link "PLAN.md"))
      (should-not (dsh-bridge--view-follow-file-link "PLAN.md#section"))
      (should (null opened))
      (should (null line)))))

(ert-deftest dsh-bridge-view-enter-follows-link ()
  "RET follows a Markdown link, tested within its line.
The follow must not see earlier lines, but may see the rest of the buffer.
Ordinary reply text is still refused."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t))
      (insert "Reply text.\n\nSee [x.el:1](x.el#L1) here.\n\nordinary line\n"))
    (goto-char (point-min))
    (search-forward "x.el")
    (let ((followed nil))
      (cl-letf (((symbol-function 'markdown-follow-thing-at-point)
                 (lambda (_arg)
                   (setq followed (list (buffer-narrowed-p)
                                        (point-min) (point-max)))))
                ((symbol-function 'markdown-link-p) (lambda () t))
                ((symbol-function 'markdown-wiki-link-p) (lambda () nil))
                ((symbol-function 'markdown-link-at-pos) (lambda (&rest _) nil)))
        (dsh-bridge-view-enter)
        (should (equal followed (list t (line-beginning-position)
                                      (point-max))))
        (cl-letf (((symbol-function 'markdown-link-p) (lambda () nil)))
          (should-error (dsh-bridge-view-enter) :type 'user-error))))))

(ert-deftest dsh-bridge-view-enter-ignores-cross-line-markdown-link ()
  "RET does not follow a link whose match crosses a line break.
Markdown mode's inline-link regexp lets the link text span lines, so one
stray `[' pairs with a later `](...)' and `markdown-link-p' reports a link
at every point between the two.  Here the emulated match begins on the
first line and ends on the last, so RET on the prose between them must
fall through to the activity item instead of following the later link."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t))
      (insert "thinking `\\[` line\n\n")
      (let ((start (point)))
        (insert "plain prose line")
        (add-text-properties start (point) '(dsh-bridge-activity (1 . 0))))
      (insert "\n\n- [x](y) link\n"))
    (goto-char (point-min))
    (search-forward "prose")
    (let ((followed nil)
          (inspected nil))
      (cl-letf (((symbol-function 'markdown-follow-thing-at-point)
                 (lambda (_arg) (setq followed t)))
                ((symbol-function 'markdown-link-p)
                 (lambda ()
                   (let ((beg (save-excursion
                                (goto-char (point-min))
                                (and (search-forward "[" nil t)
                                     (1- (point)))))
                         (end (save-excursion
                                (goto-char (point-min))
                                (and (search-forward "](" nil t)
                                     (1+ (point))))))
                     (and beg end (<= beg (point)) (<= (point) end)))))
                ((symbol-function 'markdown-wiki-link-p) (lambda () nil))
                ((symbol-function 'markdown-link-at-pos) (lambda (&rest _) nil))
                ((symbol-function 'dsh-bridge-inspect-item)
                 (lambda () (interactive) (setq inspected t))))
        (dsh-bridge-view-enter))
      (should-not followed)
      (should inspected))))

(ert-deftest dsh-bridge-view-enter-ignores-real-cross-line-link ()
  "RET does not follow a real Markdown match spanning several lines.
Markdown mode's inline-link regexp lets the link text cross line breaks,
so the `\\[' of an inline code span pairs with a later `](...)' and
`markdown-link-p' reports a link at every point between the two.  Only
runs when Markdown mode is loadable; the emulated test above covers the
same guard without it."
  (when (require 'markdown-mode nil t)
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((inhibit-read-only t))
        (insert "thinking `\\[` line\n\n")
        (let ((start (point)))
          (insert "plain prose line")
          (add-text-properties start (point) '(dsh-bridge-activity (1 . 0))))
        (insert "\n\n- [x](y.el#L1) link\n"))
      (font-lock-ensure)
      (goto-char (point-min))
      (search-forward "prose")
      (let ((opened nil)
            (inspected nil))
        (cl-letf (((symbol-function 'find-file)
                   (lambda (file &rest _) (setq opened file)))
                  ((symbol-function 'dsh-bridge-inspect-item)
                   (lambda () (interactive) (setq inspected t))))
          (dsh-bridge-view-enter))
        (should-not opened)
        (should inspected)))))

(ert-deftest dsh-bridge-view-enter-visits-changed-file ()
  "RET activates a changed-file button before considering inspection."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t)
          (visited nil))
      (insert-text-button "file.el" 'path "/w/file.el"
                          'action #'dsh-bridge--button-visit)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'find-file)
                 (lambda (path &optional _wildcards) (setq visited path))))
        (dsh-bridge-view-enter))
      (should (equal visited "/w/file.el")))))

(ert-deftest dsh-bridge-view-enter-answers-active-note ()
  "RET on a live query or approval note invokes the ordinary answer command."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t)
          (answered nil))
      (insert (propertize "Awaiting response" 'dsh-bridge-view-answer t))
      (goto-char (point-max))
      (cl-letf (((symbol-function 'dsh-bridge-answer)
                 (lambda () (interactive) (setq answered t))))
        (dsh-bridge-view-enter))
      (should answered))))

(ert-deftest dsh-bridge-view-enter-navigates-table ()
  "RET keeps Markdown table navigation ahead of item inspection."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((entered nil))
      (cl-letf (((symbol-function 'markdown-table-at-point-p) (lambda () t))
                ((symbol-function 'markdown-enter-key)
                 (lambda () (setq entered t))))
        (dsh-bridge-view-enter))
      (should entered))))

(ert-deftest dsh-bridge-view-enter-inspects-activity-item ()
  "RET inspects only the activity identity on the current line."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t)
          (inspected nil))
      (insert (propertize "thinking\n" 'dsh-bridge-activity '(4 . 0)))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'dsh-bridge-inspect-item)
                 (lambda () (interactive) (setq inspected t))))
        (dsh-bridge-view-enter))
      (should inspected))))

(ert-deftest dsh-bridge-view-follow-link-hook-installed ()
  "A DSH-View buffer registers the file-link hook buffer-locally.
Markdown-mode is not on the batch load-path, so its hook variable is
provided here when absent; with markdown-mode loaded the mode body installs
into the real variable instead."
  (let ((was-bound (boundp 'markdown-follow-link-functions)))
    (unwind-protect
        (progn
          (unless was-bound (set 'markdown-follow-link-functions nil))
          (with-temp-buffer
            (dsh-bridge-view-mode)
            (should (memq #'dsh-bridge--view-follow-file-link
                          (buffer-local-value 'markdown-follow-link-functions
                                              (current-buffer))))))
      (unless was-bound (makunbound 'markdown-follow-link-functions)))))

;;; Tags (TAB/S-TAB)

(ert-deftest dsh-bridge-view-segment-property-marks-reply-text ()
  "Only a reply segment's text carries the segment property.
Its value is the segment's (STEP . TIME) identity."
  (let* ((first (dsh-bridge-test--view-segment "first" 2001000 1))
         (second (dsh-bridge-test--view-segment "second" 2002000 2))
         (turn (dsh-bridge-test--view-turn 2 2000000 (list first second))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((inhibit-read-only t))
        (dsh-bridge--view-render (dsh-bridge--view-turn-items turn)))
      (goto-char (point-min))
      (should (looking-at "first"))
      (should (equal (get-text-property (point) 'dsh-bridge-view-segment)
                     '(1 . 2001000)))
      (goto-char (point-min))
      (should (search-forward "---" nil t))
      (should-not (get-text-property (match-beginning 0)
                                     'dsh-bridge-view-segment))
      (goto-char (point-min))
      (should (search-forward "second" nil t))
      (should (equal (get-text-property (match-beginning 0)
                                        'dsh-bridge-view-segment)
                     '(2 . 2002000))))))

(defun dsh-bridge-test--view-link-tags (text)
  "Insert TEXT as a reply segment in the current buffer.
Return the positions it tagged as links."
  (let ((beg (point)))
    (dsh-bridge--view-insert-segment
     (list (cons 'text text) (cons 'time 1000) (cons 'step 1)))
    (let ((pos beg)
          (end (point))
          tags)
      (while (< pos end)
        (when (get-text-property pos 'dsh-bridge-view-link)
          (push pos tags))
        (setq pos (1+ pos)))
      (nreverse tags))))

(ert-deftest dsh-bridge-view-tag-links-forms ()
  "The textual fallback recognizes every common visible-link form."
  (with-temp-buffer
    (let ((tags (dsh-bridge-test--view-link-tags
                 (concat "A [inline](x.el#L1) ![img](i.png) [ref][id] "
                         "https://e.com/plain <https://e.com/angle> "
                         "<a@b.c> mailto:x@y\n"))))
      (should (= (length tags) 7))
      (dolist (needle '("inline" "img" "ref" "https://e.com/plain"
                        "https://e.com/angle" "a@b.c" "mailto:x@y"))
        (goto-char (point-min))
        (should (search-forward needle nil t))
        (should (memq (match-beginning 0) tags))))))

(ert-deftest dsh-bridge-view-tag-links-skips-fences-and-definitions ()
  "Fenced code and reference definitions contribute no tags."
  (with-temp-buffer
    (let ((tags (dsh-bridge-test--view-link-tags
                 (concat "```\n[hidden](x.el)\n```\n[shown](y.el)\n"
                         "\n[id]: https://e.com/definition\n"
                         "   [other]: https://e.com/other\n"
                         "https://e.com/visible\n"))))
      (should (= (length tags) 2))
      (dolist (needle '("shown" "https://e.com/visible"))
        (goto-char (point-min))
        (should (search-forward needle nil t))
        (should (memq (match-beginning 0) tags)))
      (dolist (needle '("hidden" "https://e.com/definition"
                        "https://e.com/other"))
        (goto-char (point-min))
        (should (search-forward needle nil t))
        (should-not (memq (match-beginning 0) tags))))))

(ert-deftest dsh-bridge-view-tag-links-fence-variants ()
  "Fence detection handles info strings, longer runs, and open fences."
  (with-temp-buffer
    (let ((tags (dsh-bridge-test--view-link-tags
                 (concat "```python\nhttps://hidden.example\n```\n"
                         "https://shown.example\n"
                         "````\n```\nhttps://hidden-too.example\n```\n````\n"
                         "https://shown-too.example\n"
                         "```\nhttps://hidden-longer-close.example\n````\n"
                         "https://shown-longer-close.example\n"
                         "```\nhttps://hidden-trailing.example\n"
                         "``` https://e.com/trailing\n"
                         "https://shown-trailing.example\n"
                         "~~~\nhttps://hidden-three.example\n~~~\n"
                         "https://shown-three.example\n"
                         "~~~\n```\nhttps://hidden-mixed.example\n```\n~~~\n"
                         "https://shown-mixed.example\n"
                         "   ```\nhttps://hidden-four.example\n   ```\n"
                         "https://shown-four.example\n"
                         "\t```\nhttps://hidden-five.example\n\t```\n"
                         "https://shown-five.example\n"
                         "https://before-open.example\n```\n"
                         "https://hidden-six.example\n"))))
      (dolist (needle '("https://shown.example"
                        "https://shown-too.example"
                        "https://shown-longer-close.example"
                        "https://shown-trailing.example"
                        "https://shown-three.example"
                        "https://shown-mixed.example"
                        "https://shown-four.example"
                        "https://shown-five.example"
                        "https://before-open.example"))
        (goto-char (point-min))
        (should (search-forward needle nil t))
        (should (memq (match-beginning 0) tags)))
      (dolist (needle '("https://hidden.example"
                        "https://hidden-too.example"
                        "https://hidden-longer-close.example"
                        "https://hidden-trailing.example"
                        "https://e.com/trailing"
                        "https://hidden-three.example"
                        "https://hidden-mixed.example"
                        "https://hidden-four.example"
                        "https://hidden-five.example"
                        "https://hidden-six.example"))
        (goto-char (point-min))
        (should (search-forward needle nil t))
        (should-not (memq (match-beginning 0) tags))))))

(ert-deftest dsh-bridge-view-tags-navigate-segments-and-links ()
  "TAB and S-TAB walk segment starts and link text in buffer order."
  (let* ((first (dsh-bridge-test--view-segment
                 "first [label](x.el#L1)" 2001000 1))
         (second (dsh-bridge-test--view-segment
                  "second https://e.com" 2002000 2))
         (turn (dsh-bridge-test--view-turn 2 2000000 (list first second))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((inhibit-read-only t))
        (dsh-bridge--view-render (dsh-bridge--view-turn-items turn)))
      (goto-char (point-min))
      (should (looking-at "first"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "label"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "second"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "https://e.com"))
      (should-error (dsh-bridge-view-next-tag) :type 'user-error)
      (dsh-bridge-view-previous-tag)
      (should (looking-at "second"))
      (dsh-bridge-view-previous-tag)
      (should (looking-at "label"))
      (dsh-bridge-view-previous-tag)
      (should (equal (point) (point-min)))
      (should-error (dsh-bridge-view-previous-tag) :type 'user-error))))

(ert-deftest dsh-bridge-view-tags-numeric-prefix ()
  "A numeric prefix moves by several tags, in either direction."
  (let* ((first (dsh-bridge-test--view-segment
                 "first [a](a.el)" 2001000 1))
         (second (dsh-bridge-test--view-segment
                  "second https://e.com" 2002000 2))
         (turn (dsh-bridge-test--view-turn 2 2000000 (list first second))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((inhibit-read-only t))
        (dsh-bridge--view-render (dsh-bridge--view-turn-items turn)))
      (goto-char (point-min))
      (dsh-bridge-view-next-tag 2)
      (should (looking-at "second"))
      (dsh-bridge-view-next-tag -2)
      (should (equal (point) (point-min)))
      (dsh-bridge-view-next-tag 0)
      (should (equal (point) (point-min)))
      (dsh-bridge-view-next-tag 3)
      (should (looking-at "https://e.com"))
      (dsh-bridge-view-previous-tag 2)
      (should (looking-at "a"))
      (dsh-bridge-view-previous-tag -1)
      (should (looking-at "second"))
      (goto-char (point-min))
      (should-error (dsh-bridge-view-next-tag 99) :type 'user-error)
      (should (looking-at "https://e.com"))
      (goto-char (point-min))
      (should-error (dsh-bridge-view-previous-tag 2) :type 'user-error)
      (should (equal (point) (point-min)))
      (goto-char (point-min))
      (let ((current-prefix-arg 2))
        (call-interactively #'dsh-bridge-view-next-tag))
      (should (looking-at "second")))))

(ert-deftest dsh-bridge-view-tags-include-changed-files ()
  "TAB and S-TAB visit the changed-files footer buttons."
  (let* ((files (list (dsh-bridge-test--view-file "src/a.ts")
                      (dsh-bridge-test--view-file "src/b.ts")))
         (turn (dsh-bridge-test--view-turn
                7 7000000
                (list (dsh-bridge-test--view-segment "done [link](x.el)"
                                                     7001000 1))
                7002000 nil files)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" turn nil t)
      (goto-char (point-min))
      (dsh-bridge-view-next-tag)
      (should (looking-at "link"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "a.ts"))
      (should (button-at (point)))
      (dsh-bridge-view-next-tag)
      (should (looking-at "b.ts"))
      (should (button-at (point)))
      (should-error (dsh-bridge-view-next-tag) :type 'user-error)
      (dsh-bridge-view-previous-tag)
      (should (looking-at "a.ts"))
      (dsh-bridge-view-previous-tag)
      (should (looking-at "link"))
      ;; Point inside a button keeps that button's start as the previous tag.
      (goto-char (point-min))
      (should (search-forward "a.ts" nil t))
      (goto-char (1+ (match-beginning 0)))
      (dsh-bridge-view-previous-tag)
      (should (looking-at "a.ts"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "b.ts"))
      ;; The button's own keymap routes its TAB/S-TAB to the tag commands.
      (goto-char (point-min))
      (should (search-forward "a.ts" nil t))
      (goto-char (match-beginning 0))
      (should (eq (key-binding (kbd "TAB")) #'dsh-bridge-view-next-tag))
      (should (eq (key-binding (kbd "<backtab>"))
                  #'dsh-bridge-view-previous-tag))
      (dsh-bridge-view-next-tag)
      (should (looking-at "b.ts"))
      ;; A footer button rendered before the custom button keymap existed
      ;; still remaps the stock button-navigation commands.
      (goto-char (point-min))
      (should (search-forward "b.ts" nil t))
      (let ((start (match-beginning 0))
            (end (match-end 0)))
        (let ((inhibit-read-only t))
          (put-text-property start end 'keymap button-map))
        (goto-char start)
        (should (eq (key-binding (kbd "TAB")) #'dsh-bridge-view-next-tag))
        (dsh-bridge-view-previous-tag)
        (should (looking-at "a.ts"))
        (dsh-bridge-view-previous-tag)
        (should (looking-at "link"))))))

(ert-deftest dsh-bridge-view-tags-remap-stock-button-keys ()
  "A stock text button routes TAB/S-TAB to tag navigation."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t))
      (insert "body ")
      (insert-text-button "legacy.ts" 'path "legacy.ts" 'action #'ignore))
    (goto-char (point-min))
    (should (search-forward "legacy.ts" nil t))
    (goto-char (match-beginning 0))
    (should (eq (key-binding (kbd "TAB")) #'dsh-bridge-view-next-tag))
    (should (eq (key-binding (kbd "<backtab>"))
                #'dsh-bridge-view-previous-tag))))

(ert-deftest dsh-bridge-view-tags-skip-activity ()
  "An activity line is not a tag, even when it carries a URL."
  (let* ((activity (list (dsh-bridge-test--view-thinking
                          "see https://e.com" 1 1 2 2002500)))
         (turn (dsh-bridge-test--view-turn
                2 2000000
                (list (dsh-bridge-test--view-segment "before" 2001000 1)
                      (dsh-bridge-test--view-segment "after" 2003000 2))
                2004000 "completed" nil activity)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity t)
      (let ((inhibit-read-only t))
        (dsh-bridge--view-render (dsh-bridge--view-turn-items turn)))
      (goto-char (point-min))
      (should (looking-at "before"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "after"))
      (should-error (dsh-bridge-view-next-tag) :type 'user-error)
      (dsh-bridge-view-previous-tag)
      (should (looking-at "before")))))

(ert-deftest dsh-bridge-view-tag-commands-refuse-outside-view ()
  "The tag commands are DSH-View verbs."
  (with-temp-buffer
    (should-error (dsh-bridge-view-next-tag) :type 'user-error)
    (should-error (dsh-bridge-view-previous-tag) :type 'user-error)))

(ert-deftest dsh-bridge-view-tag-keys ()
  "TAB and backtab run the tag commands in a DSH-View buffer."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (should (eq (key-binding (kbd "TAB")) #'dsh-bridge-view-next-tag))
    (should (eq (key-binding (kbd "<backtab>"))
                #'dsh-bridge-view-previous-tag))))

(ert-deftest dsh-bridge-view-gfm-link-tags-use-faces ()
  "GFM link tags follow link faces, merging face changes.
Hidden markup maps to visible text, code is skipped, and links outside a
reply segment are not tags."
  (let* ((text (concat "[**bold** link](x.el) and https://e.com "
                       "`[code](y.el)`\n\nsuffix https://e.com/suffix\n"))
         (url-index (string-match "https://e.com" text))
         (suffix-index (string-match "https://e.com/suffix" text))
         (segment-end (1+ (string-match "\n" text)))
         (bold (1+ (string-match "bold" text)))
         (url (1+ url-index)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((inhibit-read-only t))
        (insert text)
        (add-text-properties (point-min) segment-end
                             (list 'dsh-bridge-view-segment (cons 1 100)))
        (setq-local buffer-invisibility-spec '((markdown-markup . t)))
        (add-text-properties 1 2 '(invisible markdown-markup))
        (add-text-properties 2 15 '(face markdown-link-face))
        (add-text-properties 2 4
                             '(face (markdown-bold-face markdown-link-face)
                                    invisible markdown-markup))
        (add-text-properties 8 10
                             '(face (markdown-bold-face markdown-link-face)
                                    invisible markdown-markup))
        (add-text-properties 15 22 '(invisible markdown-markup))
        (put-text-property (1+ url-index)
                           (+ 1 url-index (length "https://e.com"))
                           'face 'markdown-plain-url-face)
        (put-text-property (1+ suffix-index)
                           (+ 1 suffix-index (length "https://e.com/suffix"))
                           'face 'markdown-plain-url-face))
      (should (equal (dsh-bridge--view-next-gfm-link-tag (point-min))
                     bold))
      (should (equal (dsh-bridge--view-next-gfm-link-tag bold) url))
      (should-not (dsh-bridge--view-next-gfm-link-tag url))
      (should (equal (dsh-bridge--view-previous-gfm-link-tag url) bold))
      (should-not (dsh-bridge--view-previous-gfm-link-tag bold)))))

(ert-deftest dsh-bridge-view-tags-use-marked-links ()
  "Without GFM link faces, navigation uses the recorded link tags."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t))
      (insert "see [x](y.el) and https://e.com\n")
      (add-text-properties (point-min) (point-max)
                           '(dsh-bridge-view-segment t))
      (goto-char (point-min))
      (dsh-bridge--view-tag-links (point-max)))
    (goto-char (point-min))
    (dsh-bridge-view-next-tag)
    (should (looking-at "x"))
    (dsh-bridge-view-next-tag)
    (should (looking-at "https://e.com"))
    (should-error (dsh-bridge-view-next-tag) :type 'user-error)
    (dsh-bridge-view-previous-tag)
    (should (looking-at "x"))))

(ert-deftest dsh-bridge-view-tags-refresh-on-splice ()
  "A spliced segment gets its property and its link tags."
  (let* ((seg1 (dsh-bridge-test--view-segment "first [a](a.el)" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second https://e.com" 7002000 2))
         (one (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (dsh-bridge--view-fill "s1" two nil t t)
      (goto-char (point-min))
      (should (equal (get-text-property (point) 'dsh-bridge-view-segment)
                     '(1 . 7001000)))
      (goto-char (point-min))
      (should (search-forward "second" nil t))
      (should (equal (get-text-property (match-beginning 0)
                                        'dsh-bridge-view-segment)
                     '(2 . 7002000)))
      (goto-char (point-min))
      (dsh-bridge-view-next-tag)
      (should (looking-at "a"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "second"))
      (dsh-bridge-view-next-tag)
      (should (looking-at "https://e.com")))))

(ert-deftest dsh-bridge-view-gfm-tag-faces-real-markdown ()
  "With Markdown mode, GFM link faces drive tag navigation."
  (when (require 'markdown-mode nil t)
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((inhibit-read-only t))
        (insert "A [link](x.el) and https://e.com and `[code](y.el)`.\n")
        (add-text-properties (point-min) (point-max)
                             '(dsh-bridge-view-segment t)))
      (font-lock-ensure)
      (let ((font-lock-mode t))
        (goto-char (point-min))
        (dsh-bridge-view-next-tag)
        (should (looking-at "link"))
        (dsh-bridge-view-next-tag)
        (should (looking-at "https://e.com"))
        (should-error (dsh-bridge-view-next-tag) :type 'user-error)
        (dsh-bridge-view-previous-tag)
        (should (looking-at "link"))))))

(ert-deftest dsh-bridge-view-fill-provenance ()
  "A record fill records the render provenance, a splice extends it, and the
waiting placeholder clears it."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second" 7002000 2))
         (one (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (two (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (let ((prov dsh-bridge--view-provenance))
        (should (equal (plist-get prov :session) "s1"))
        (should (equal (plist-get prov :epoch) 0))
        (should (equal (plist-get prov :turn) 7))
        (should (equal (plist-get prov :length) 1))
        (should (equal (plist-get prov :first) '(1 . 7001000)))
        (should (equal (plist-get prov :last) '(1 . 7001000)))
        (should-not (plist-member prov :body-length))
        (should-not (plist-member prov :tail-length)))
      (dsh-bridge--view-fill "s1" two nil t t)
      (let ((prov dsh-bridge--view-provenance))
        (should (equal (plist-get prov :length) 2))
        (should (equal (plist-get prov :first) '(1 . 7001000)))
        (should (equal (plist-get prov :last) '(2 . 7002000))))
      ;; A waiting placeholder is not a reconcilable body.
      (dsh-bridge--view-waiting-fill "s1" 7)
      (should-not dsh-bridge--view-provenance))))

(ert-deftest dsh-bridge-view-fill-follow-flip-tails ()
  "A followed view flipping to a newer turn rebuilds in place.
A reader parked on the tail chases the new turn's tail; one parked in the
previous turn's body keeps that position, since only the tail follows."
  (let* ((one (dsh-bridge-test--view-turn 7 7000000
               (list (dsh-bridge-test--view-segment "first" 7001000 1))))
         (newer (dsh-bridge-test--view-turn 8 8000000
                  (list (dsh-bridge-test--view-segment "next" 8001000 1))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list newer one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t t)
      (setq-local dsh-bridge--view-follow t)
      (goto-char (point-max))
      (dsh-bridge--view-fill "s1" newer nil t t)
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render newer "s1")))
      (should (equal (point) (point-max)))
      ;; A flip with point in the old body leaves that position alone.
      (goto-char (point-min))
      (dsh-bridge--view-fill "s1" one nil t t)
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render one "s1")))
      (should (equal (point) (point-min))))))

;;; The sessions list

(ert-deftest dsh-bridge-sessions-keymap ()
  "RET visits, r opens, t sets the pinned target, u clears it, f peeks, k
stops a running session, v toggles archived visibility, R renames, d archives,
U unarchives, + creates, W renames the workspace, and p is previous-line again."
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "RET"))
              #'dsh-bridge-visit-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "r"))
              #'dsh-bridge-open-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "t"))
              #'dsh-bridge-pin-target-at-point))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "u"))
              #'dsh-bridge-unpin-target))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "f"))
              #'dsh-bridge-peek-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "k"))
              #'dsh-bridge-stop-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "v"))
              #'dsh-bridge-toggle-archived-sessions))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "R"))
              #'dsh-bridge-rename-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "d"))
              #'dsh-bridge-archive-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "U"))
              #'dsh-bridge-unarchive-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "+"))
              #'dsh-bridge-create-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "W"))
              #'dsh-bridge-rename-workspace))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "D"))
              #'dsh-bridge-describe-session))
  ;; `p' inherits previous-line from tabulated-list-mode again.
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "p"))
              #'previous-line)))

(ert-deftest dsh-bridge-open-session-binds-prompt-not-default ()
  "RET binds the prompt buffer to the row's session; the pinned target is
untouched."
  (let ((dsh-bridge--sessions-cache '(((id . "live-1") (live . t) (cwd . "/w"))))
        (dsh-bridge-pinned-target "default")
        (bound nil) (popped nil))
    ;; `tabulated-list-get-id' is a defsubst: byte-compilation inlines it,
    ;; so cl-letf cannot mock it.  Stand point on a real tabulated-list-id
    ;; text property instead.
    (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (id) (setq bound id)
                       (get-buffer-create dsh-bridge-prompt-buffer-name)))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) (setq popped t))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "live-1 row" 'tabulated-list-id "live-1")))
        (goto-char (point-min))
        (dsh-bridge-open-session)))
    (should (equal bound "live-1"))
    (should (equal dsh-bridge-pinned-target "default"))
    (should popped)))

(ert-deftest dsh-bridge-open-session-not-live-errors ()
  "RET on an unknown id refuses without a resume attempt.
The id is absent from the cache, so no resume is tried and the command
signals a user-error."
  (let ((dsh-bridge--sessions-cache nil)
        (bound nil) (resumed nil) (caught nil))
    (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (id) (setq bound id)))
              ((symbol-function 'dsh-bridge--resume-session)
               (lambda (id) (setq resumed id) nil)))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "gone row" 'tabulated-list-id "gone")))
        (goto-char (point-min))
        (setq caught (should-error (dsh-bridge-open-session)
                                   :type 'user-error))))
    (should (null bound))
    (should (null resumed))
    (should (string-match-p "unknown session"
                            (error-message-string caught)))))

(ert-deftest dsh-bridge-open-session-resume-failure-keeps-host-message ()
  "RET on a saved row whose resume fails echoes the host's error, then signals.
The host's reason is what the user sees first."
  (let ((dsh-bridge--sessions-cache '(((id . "saved-1") (live . nil))))
        (bound nil) (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (id) (setq bound id)))
              ((symbol-function 'dsh-bridge--resume-session)
               (lambda (_id) (message "dsh-bridge: HTTP 409: subagent-owned") nil))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "saved-1 row" 'tabulated-list-id "saved-1")))
        (goto-char (point-min))
        (should-error (dsh-bridge-open-session) :type 'error)))
    (should (null bound))
    (should (string-match-p "HTTP 409" msg))))

(ert-deftest dsh-bridge-open-session-resumes-saved ()
  "RET on a saved row resumes it first, then binds the prompt buffer."
  (let ((dsh-bridge--sessions-cache '(((id . "saved-1") (live . nil))))
        (bound nil) (popped nil) (resumed nil))
    (cl-letf (((symbol-function 'dsh-bridge--resume-session)
               (lambda (id) (setq resumed id) t))
              ((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (id) (setq bound id)
                       (get-buffer-create dsh-bridge-prompt-buffer-name)))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) (setq popped t))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "saved-1 row" 'tabulated-list-id "saved-1")))
        (goto-char (point-min))
        (dsh-bridge-open-session)))
    (should (equal resumed "saved-1"))
    (should (equal bound "saved-1"))
    (should popped)))

;;; dsh-bridge-visit-session (RET)

(defun dsh-bridge-test--visit-session (id)
  "Run `dsh-bridge-visit-session' with point on a fake row for ID."
  (with-temp-buffer
	(dsh-bridge-sessions-mode)
	(let ((inhibit-read-only t))
	  (insert (propertize "row" 'tabulated-list-id id)))
	(goto-char (point-min))
	;; No menu is open, so the interactive choice is the row at point.
	(let ((dsh-bridge--focus nil))
	  (call-interactively #'dsh-bridge-visit-session))))

(ert-deftest dsh-bridge-visit-session-pending-answers ()
  "A pending question sends RET to the answer buffer, before any resume/fetch."
  (let ((answered nil) (ensured nil) (fetched nil)
	(dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s1" "Q?")))
	(cl-letf (((symbol-function 'dsh-bridge--answer-session)
		   (lambda (id) (setq answered id)))
			  ((symbol-function 'dsh-bridge--ensure-session-live)
			   (lambda (_id) (setq ensured t) t))
			  ((symbol-function 'dsh-bridge--session-turns)
			   (lambda (_id) (setq fetched t) nil)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (equal answered "s1"))
	(should-not ensured)
	(should-not fetched)))

(ert-deftest dsh-bridge-visit-session-running-shows-view ()
  "A running session shows its DSH-View in following state, not a prompt."
  (let ((alist '((sessionId . "s1") (cwd . "/w") (running . t) (turns)))
		(shown nil) (prompted nil))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
			  ((symbol-function 'dsh-bridge--view-for-session)
			   (lambda (_id &optional _alist) 'view-buffer))
			  ((symbol-function 'dsh-bridge--show-session-view)
			   (lambda (buffer) (setq shown buffer) buffer))
			  ((symbol-function 'dsh-bridge--prompt-buffer)
			   (lambda (_id) (setq prompted t) 'prompt-buffer)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (eq shown 'view-buffer))
	(should-not prompted)))

(ert-deftest dsh-bridge-visit-session-open-turn-shows-view ()
  "An idle-status session whose newest turn is still open shows the view."
  (let ((alist '((sessionId . "s1") (cwd . "/w")
				 (turns ((turn . 1) (segments . nil)))))
		(shown nil))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
			  ((symbol-function 'dsh-bridge--view-for-session)
			   (lambda (_id &optional _alist) 'view-buffer))
			  ((symbol-function 'dsh-bridge--show-session-view)
			   (lambda (buffer) (setq shown buffer) buffer)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (eq shown 'view-buffer))))

(ert-deftest dsh-bridge-visit-session-empty-opens-prompt ()
  "A session with no output opens a prompt in the same window."
  (let ((alist '((sessionId . "s1") (cwd . "/w") (turns)))
		(popped nil) (shown nil))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
			  ((symbol-function 'dsh-bridge--prompt-buffer)
			   (lambda (_id) 'prompt-buffer))
			  ((symbol-function 'pop-to-buffer-same-window)
			   (lambda (buffer) (setq popped buffer)))
			  ((symbol-function 'dsh-bridge--show-session-view)
			   (lambda (buffer) (setq shown buffer) buffer)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (eq popped 'prompt-buffer))
	(should-not shown)))

(defconst dsh-bridge-test--complete-turn
  '((turn . 1) (endedAt . 2) (reason . "completed") (segments . nil))
  "A completed turn record for the RET dispatch tests.")

(ert-deftest dsh-bridge-visit-session-history-both ()
  "By default an idle session with output puts the prompt in this window and
the view in another window (else below the prompt), selecting the prompt."
  (let ((alist (list (cons 'sessionId "s1") (cons 'cwd "/w")
		     (cons 'turns (list dsh-bridge-test--complete-turn))))
	(view (get-buffer-create "*dsh-bridge-test-both-view*"))
	(dsh-bridge-session-default-visit-action 'both)
	(events nil))
    (unwind-protect
	(progn
	  (cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
		    ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
		    ((symbol-function 'dsh-bridge--view-for-session)
		     (lambda (_id &optional _alist) view))
		    ((symbol-function 'dsh-bridge--prompt-buffer)
		     (lambda (_id) 'prompt-buffer))
		    ((symbol-function 'pop-to-buffer)
		     (lambda (buffer &optional action)
		       (push (list 'prompt buffer action) events)))
		    ((symbol-function 'display-buffer)
		     (lambda (buffer &optional action)
		       (push (list 'view buffer action) events))))
	    (dsh-bridge-test--visit-session "s1"))
	  ;; The prompt is shown first, in the window under point; the view
	  ;; then goes to a different window (or below), leaving the prompt
	  ;; selected.
	  (should (equal (nreverse events)
			 (list (list 'prompt 'prompt-buffer
				     '((display-buffer-reuse-window
					display-buffer-same-window)))
			       (list 'view view
				     '((display-buffer-reuse-window
					display-buffer-use-some-window
					display-buffer-below-selected)
				       (inhibit-same-window . t)))))))
      (when (buffer-live-p view) (kill-buffer view)))))

(ert-deftest dsh-bridge-visit-session-both-reuses-the-idle-window ()
  "`both' gives the prompt the launcher's window and the view the one the
launcher left behind, so the frame keeps two usable windows."
  (let ((config (current-window-configuration))
        (view (get-buffer-create dsh-bridge-view-buffer-name))
        (prompt (get-buffer-create dsh-bridge-prompt-buffer-name))
        (sessions (get-buffer-create "*dsh-bridge-test-sessions*"))
        (work (get-buffer-create "*dsh-bridge-test-work*"))
        (dsh-bridge-session-default-visit-action 'both)
        (alist (list (cons 'sessionId "s1") (cons 'cwd "/w")
                     (cons 'turns (list dsh-bridge-test--complete-turn))))
        work-window sessions-window)
    (unwind-protect
        (progn
          (delete-other-windows)
          (setq work-window (selected-window))
          (set-window-buffer work-window work)
          ;; The frame `dsh-bridge-list-sessions' leaves behind: the work
          ;; buffer beside the sessions list, with the list selected.
          (split-window-right)
          (other-window 1)
          (setq sessions-window (selected-window))
          (set-window-buffer sessions-window sessions)
          (cl-letf (((symbol-function 'dsh-bridge--ensure-session-live)
                     (lambda (_id) t))
                    ((symbol-function 'dsh-bridge--session-turns)
                     (lambda (_id) alist))
                    ((symbol-function 'dsh-bridge--view-for-session)
                     (lambda (_id &optional _alist) view))
                    ((symbol-function 'dsh-bridge--prompt-buffer)
                     (lambda (_id) prompt)))
            (dsh-bridge-test--visit-session "s1"))
          ;; Two windows: the prompt where the launcher was, the view in the
          ;; window the launcher left, rather than the old nested split.
          (should (= (length (window-list)) 2))
          (should (eq (get-buffer-window prompt) sessions-window))
          (should (eq (get-buffer-window view) work-window))
          (should (eq (window-buffer (selected-window)) prompt)))
      (set-window-configuration config)
      (dolist (b (list view prompt sessions work))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest dsh-bridge-visit-session-history-view-only ()
  "`dsh-bridge-session-default-visit-action' = view shows only the view."
  (let ((alist (list (cons 'sessionId "s1") (cons 'cwd "/w")
					 (cons 'turns (list dsh-bridge-test--complete-turn))))
		(dsh-bridge-session-default-visit-action 'view)
		(shown nil) (prompted nil))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
			  ((symbol-function 'dsh-bridge--view-for-session)
			   (lambda (_id &optional _alist) 'view-buffer))
			  ((symbol-function 'dsh-bridge--show-session-view)
			   (lambda (buffer) (setq shown buffer) buffer))
			  ((symbol-function 'dsh-bridge--prompt-buffer)
			   (lambda (_id) (setq prompted t) 'prompt-buffer)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (eq shown 'view-buffer))
	(should-not prompted)))

(ert-deftest dsh-bridge-visit-session-history-prompt-only ()
  "`dsh-bridge-session-default-visit-action' = prompt shows only the prompt."
  (let ((alist (list (cons 'sessionId "s1") (cons 'cwd "/w")
					 (cons 'turns (list dsh-bridge-test--complete-turn))))
		(dsh-bridge-session-default-visit-action 'prompt)
		(popped nil) (shown nil))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
			  ((symbol-function 'dsh-bridge--prompt-buffer)
			   (lambda (_id) 'prompt-buffer))
			  ((symbol-function 'pop-to-buffer-same-window)
			   (lambda (buffer) (setq popped buffer)))
			  ((symbol-function 'dsh-bridge--show-session-view)
			   (lambda (buffer) (setq shown buffer) buffer)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (eq popped 'prompt-buffer))
	(should-not shown)))

(ert-deftest dsh-bridge-visit-session-not-live-errors ()
  "An unknown (or unresumable) id refuses without a fetch.
`dsh-bridge--ensure-session-live' signals before the /turns fetch, so a
dead session never reaches the network."
  (let ((dsh-bridge--sessions-cache nil)
        (caught nil))
	(cl-letf (((symbol-function 'dsh-bridge--session-turns)
			   (lambda (_id) (ert-fail "must not fetch for a dead session"))))
	  (setq caught (should-error (dsh-bridge-test--visit-session "gone")
								 :type 'user-error)))
	(should (string-match-p "unknown session" (error-message-string caught)))))

(ert-deftest dsh-bridge-visit-session-fetch-failure-stops ()
  "A failed /turns fetch opens nothing (the request already echoed the error)."
  (let ((shown nil) (prompted nil))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) nil))
			  ((symbol-function 'dsh-bridge--show-session-view)
			   (lambda (buffer) (setq shown buffer) buffer))
			  ((symbol-function 'dsh-bridge--prompt-buffer)
			   (lambda (_id) (setq prompted t) 'prompt-buffer)))
	  (dsh-bridge-test--visit-session "s1"))
	(should-not shown)
	(should-not prompted)))

(ert-deftest dsh-bridge-visit-session-keeps-pinned-target ()
  "RET acts on the row without touching the pinned target."
  (let ((dsh-bridge-pinned-target "default")
		(alist '((sessionId . "s1") (turns))))
	(cl-letf (((symbol-function 'dsh-bridge--ensure-session-live) (lambda (_id) t))
			  ((symbol-function 'dsh-bridge--session-turns) (lambda (_id) alist))
			  ((symbol-function 'dsh-bridge--prompt-buffer)
			   (lambda (_id) 'prompt-buffer))
			  ((symbol-function 'pop-to-buffer-same-window) (lambda (&rest _) nil)))
	  (dsh-bridge-test--visit-session "s1"))
	(should (equal dsh-bridge-pinned-target "default"))))

(ert-deftest dsh-bridge-view-for-session-running-placeholder ()
  "A running session with no committed turn shows the running placeholder."
  (let ((alist '((sessionId . "s1") (cwd . "/w") (running . t) (turns)))
		(waited nil))
	(cl-letf (((symbol-function 'dsh-bridge--view-waiting-fill)
			   (lambda (id base &optional cwd) (setq waited (list id base cwd))))
			  ((symbol-function 'dsh-bridge--view-fill)
			   (lambda (&rest _) (ert-fail "running+empty must use the waiting fill")))
			  ((symbol-function 'dsh-bridge--session-view) (lambda (_id) nil))
			  ((symbol-function 'dsh-bridge--turns-cache-store) (lambda (&rest _) nil)))
	  (dsh-bridge--view-for-session "s1" alist))
	(should (equal waited '("s1" nil "/w")))))

(ert-deftest dsh-bridge-pin-target-at-point ()
  "`t' sets the pinned target to the row's session."
  (let ((dsh-bridge--sessions-cache '(((id . "live-1") (live . t))))
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge-pin-target)
               (lambda (id) (setq dsh-bridge-pinned-target id))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "live-1 row" 'tabulated-list-id "live-1")))
        (goto-char (point-min))
        (dsh-bridge-pin-target-at-point)))
    (should (equal dsh-bridge-pinned-target "live-1"))))

(ert-deftest dsh-bridge-pin-target-at-point-unknown-errors ()
  "`t' pins an id the cache does not know, without resuming it.
A cold or unknown session binds directly: the pin is a targeting choice,
not a request, so no resume is attempted."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge-pinned-target nil)
        (set nil) (resumed nil))
    (cl-letf (((symbol-function 'dsh-bridge-pin-target)
               (lambda (id) (setq set id)))
              ((symbol-function 'dsh-bridge--resume-session)
               (lambda (id) (setq resumed id) nil)))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "gone row" 'tabulated-list-id "gone")))
        (goto-char (point-min))
        (dsh-bridge-pin-target-at-point)))
    (should (equal set "gone"))
    (should (null resumed))))

(ert-deftest dsh-bridge-list-sessions-columns-and-marker ()
  "The session list shows marker/S/Session/Age/Workspace columns."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-pinned-target "live-1")
        (dsh-bridge-status-indicator 'geometric))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (let ((sessions
                        '(((id . "live-1") (live . t) (running . t) (title . "First live")
                           (cwd . "/a") (lastActive . 1700000000000)
                           (workspace . "WS A") (workspaceId . "w1"))
                          ((id . "saved-1") (live . nil) (title . "A saved one") (cwd . "/b")
                           (createdAt . 1690000000000)))))
                   (setq dsh-bridge--sessions-cache sessions)
                   (cons 200 sessions))))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions))
    (let ((buf (get-buffer dsh-bridge-sessions-buffer-name)))
      (should buf)
      (should (= (length (buffer-local-value 'tabulated-list-format buf)) 5))
      (should (equal (buffer-local-value 'tabulated-list-sort-key buf)
                     '("Age" . t)))
      (let* ((entries (buffer-local-value 'tabulated-list-entries buf))
             (live (assoc "live-1" entries))
             (saved (assoc "saved-1" entries))
             (live-cells (cadr live))
             (saved-cells (cadr saved)))
        (should live)
        (should saved)
        ;; Pinned-target marker (index 0): a bare "*"; the pinned session's
        ;; title carries the pinned face instead (see index 2).
        (should (equal (aref live-cells 0) "*"))
        (should-not (get-text-property 0 'face (aref live-cells 0)))
        (should (equal (aref saved-cells 0) " "))
        ;; Status cell (index 1): the state glyph — filled square for running
        ;; (amber), `?' for saved (no live agent).
        (should (equal (aref live-cells 1) "■"))
        (should (equal (aref saved-cells 1) "○"))
        ;; Session name (index 2): the pinned session's title is bold-faced,
        ;; an ordinary title takes the default session face.
        (should (equal (aref live-cells 2) "First live"))
        (should (eq (get-text-property 0 'face (aref live-cells 2))
                    'dsh-bridge-session-pinned-face))
        (should (equal (aref saved-cells 2) "A saved one"))
        (should (eq (get-text-property 0 'face (aref saved-cells 2))
                    'dsh-bridge-session-default-face))
        ;; Age (index 3) carries the raw activity timestamp.
        (should (equal (get-text-property 0 'dsh-bridge-age-ts
                                          (aref live-cells 3))
                       1700000000000))
        (should (equal (get-text-property 0 'dsh-bridge-age-ts
                                          (aref saved-cells 3))
                       1690000000000))
        ;; Workspace (index 4) is the workspace title, else the cwd basename.
        (should (equal (aref live-cells 4) "WS A"))
        (should (equal (aref saved-cells 4) "b"))))))

(ert-deftest dsh-bridge-list-sessions-emoji-status-column ()
  "Under the `emoji' indicator the status column is two columns wide.
Emoji glyphs are double-width; in a one-column cell
`tabulated-list-print-col' would cover the glyph with an ellipsis
`display' property, so the row must print it unelided."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge-status-indicator 'emoji))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (let ((sessions
                        '(((id . "live-1") (live . t) (running . nil) (title . "First live")
                           (lastActive . 1700000000000) (workspace . "WS A")))))
                   (setq dsh-bridge--sessions-cache sessions)
                   (cons 200 sessions))))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions))
    (let ((buf (get-buffer dsh-bridge-sessions-buffer-name)))
      (should buf)
      (should (= (nth 1 (aref (buffer-local-value 'tabulated-list-format buf) 1))
                 2))
      (with-current-buffer buf
        (goto-char (point-min))
        (should (search-forward "🟢" nil t))
        ;; The printed glyph must not be hidden behind an ellipsis display.
        (should-not (get-text-property (1- (point)) 'display))))))

(ert-deftest dsh-bridge-session-cell-untitled ()
  "The session cell shows the title, or \"[Untitled Session]\" (untitled face).
An untitled row falls back on the placeholder with
`dsh-bridge-session-untitled-face' rather than its raw id; a titled row takes
`dsh-bridge-session-default-face'."
  (let ((dsh-bridge--session-status nil)
        (a '((id . "aaaaaa") (live . t) (cwd . "/x")))
        (b '((id . "bbbbbb") (live . t) (title . "B"))))
    ;; The Session column is index 2 of the entry's cell vector.
    (let ((a-cell (aref (cadr (dsh-bridge--session-entry a)) 2))
          (b-cell (aref (cadr (dsh-bridge--session-entry b)) 2)))
      (should (string= a-cell "[Untitled Session]"))
      (should (eq (get-text-property 0 'face a-cell)
                  'dsh-bridge-session-untitled-face))
      (should (string= b-cell "B"))
      (should (eq (get-text-property 0 'face b-cell)
                  'dsh-bridge-session-default-face)))))

(ert-deftest dsh-bridge-list-sessions-shows-ids-when-enabled ()
  "With `dsh-bridge-show-session-ids' non-nil, an Id column appears."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge-show-session-ids t))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 '(((id . "live-1") (live . t) (cwd . "/a"))))))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions))
    (let ((buf (get-buffer dsh-bridge-sessions-buffer-name)))
      (should (= (length (buffer-local-value 'tabulated-list-format buf)) 6))
      (let* ((entries (buffer-local-value 'tabulated-list-entries buf))
             (cells (cadr (assoc "live-1" entries))))
        (should (equal (aref cells 5) "live-1"))))))

(ert-deftest dsh-bridge-sessions-archived-toggle ()
  "The `v' toggle shows/hides archived sessions; live and cold rows stay visible."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (cons 200
                       '(((id . "live-1") (live . t) (cwd . "/a"))
                         ((id . "saved-1") (live . nil) (cwd . "/b"))
                         ((id . "arch-1") (live . nil) (archived . t) (cwd . "/c"))))))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions)
      (let ((buf (get-buffer dsh-bridge-sessions-buffer-name)))
        ;; Default: archived hidden.
        (let ((entries (buffer-local-value 'tabulated-list-entries buf)))
          (should (assoc "live-1" entries))
          (should (assoc "saved-1" entries))
          (should-not (assoc "arch-1" entries)))
        ;; Toggle on: archived shown too.
        (with-current-buffer buf (dsh-bridge-toggle-archived-sessions))
        (let ((entries (buffer-local-value 'tabulated-list-entries buf)))
          (should (assoc "arch-1" entries)))
        ;; Toggle off: archived hidden again.
        (with-current-buffer buf (dsh-bridge-toggle-archived-sessions))
        (let ((entries (buffer-local-value 'tabulated-list-entries buf)))
          (should-not (assoc "arch-1" entries)))))))

(ert-deftest dsh-bridge-session-visible-p ()
  "Visibility depends only on the archived flag and the archived toggle."
  (let ((dsh-bridge--sessions-archived-p nil))
    (should (dsh-bridge--session-visible-p '((live . t) (cwd . "/a"))))
    (should (dsh-bridge--session-visible-p '((live . nil) (cwd . "/b"))))
    (should-not (dsh-bridge--session-visible-p '((live . nil) (archived . t)))))
  (let ((dsh-bridge--sessions-archived-p t))
    (should (dsh-bridge--session-visible-p '((live . nil) (archived . t))))
    (should (dsh-bridge--session-visible-p '((live . t) (cwd . "/a"))))))

(ert-deftest dsh-bridge-rename-session-sends-row-id ()
  "Rename from the sessions list sends the row's session id and prompted title."
  (let ((calls nil))
    (cl-letf (((symbol-function 'read-string)
               (lambda (_prompt &optional _default) "New title"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'ok t))))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (dsh-bridge-rename-session)))
    (let ((rename (cadr (assoc "/sessions/rename"
                               (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should rename)
      (should (equal (car rename) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr rename))) "s1"))
      (should (equal (cdr (assoc 'title (caddr rename))) "New title")))))

(ert-deftest dsh-bridge-archive-session-marshals-args ()
  "Archive confirms, then POSTs the session id to /sessions/archive."
  (let ((calls nil) (msg nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'ok t)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (dsh-bridge-archive-session)))
    (let ((archive (cadr (assoc "/sessions/archive"
                                (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should archive)
      (should (equal (car archive) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr archive))) "s1"))
      (should (string-match-p "Session archived" msg)))))

(ert-deftest dsh-bridge-archive-session-unpins-the-target ()
  "Archiving the pinned session drops the pin along with the roster refetch.
The archive command itself has no pin logic: the refetched roster reports
the session archived, and that observation retires the pin."
  (let ((dsh-bridge-pinned-target "s1")
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-status nil)
        (msgs nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (if (equal path "/sessions/archive")
                     (cons 200 (list (cons 'ok t)))
                   (cons 200
                         (list (cons 'sessions
                                     (list (list (cons 'id "s1")
                                                 (cons 'title "T")
                                                 (cons 'archived t)))))))))
              ((symbol-function 'message)
               (lambda (&rest args) (push (apply #'format args) msgs))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (dsh-bridge-archive-session)))
    (should (null dsh-bridge-pinned-target))
    (should (member "Session archived." msgs))))

(ert-deftest dsh-bridge-archive-session-aborts-on-no ()
  "Archive declines without a request when the user answers no."
  (let ((called nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (setq called (list method path payload))
                 (cons 200 (list (cons 'ok t))))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (should-error (dsh-bridge-archive-session) :type 'user-error)))
    (should (null called))))

(ert-deftest dsh-bridge-archive-session-stops-active-and-retries ()
  "A 409 WORKSPACE_ACTIVE_SESSION offers to stop, then re-archives with
stopActivity."
  (let ((calls nil) (msg nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (if (eq t (cdr (assoc 'stopActivity payload)))
                     (cons 200 (list (cons 'ok t)))
                   (cons 409 (list (cons 'error "session is running")
                                   (cons 'reason "WORKSPACE_ACTIVE_SESSION"))))))
              ((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 nil)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (dsh-bridge-archive-session)))
    ;; Oldest first: the refused plain archive, then the stop-and-archive.
    (let ((attempts (reverse calls)))
      (should (= (length attempts) 2))
      (should (null (assoc 'stopActivity (caddr (car attempts)))))
      (should (eq t (cdr (assoc 'stopActivity (caddr (cadr attempts))))))
      (should (string-match-p "Session archived" msg)))))

(ert-deftest dsh-bridge-unarchive-session-marshals-args ()
  "Unarchive POSTs the row's session id to /sessions/unarchive."
  (let ((calls nil) (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'ok t)))))
              ((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 nil)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (dsh-bridge-unarchive-session)))
    (let ((unarchive (cadr (assoc "/sessions/unarchive"
                                  (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should unarchive)
      (should (equal (car unarchive) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr unarchive))) "s1"))
      (should (string-match-p "Session unarchived" msg)))))

(ert-deftest dsh-bridge-ensure-session-live-refuses-archived ()
  "An archived session is refused, never resumed."
  (let ((session '((id . "a1") (live . nil) (archived . t) (title . "Arch")))
        (resumed nil))
    (cl-letf (((symbol-function 'dsh-bridge--resume-session)
               (lambda (&rest _) (setq resumed t) t)))
      (let ((caught (should-error (dsh-bridge--ensure-session-live session)
                                  :type 'user-error)))
        (should (string-match-p "archived" (error-message-string caught)))))
    (should-not resumed)))

(ert-deftest dsh-bridge-ensure-session-live-signals ()
  "A live session passes; a cold one is resumed as a side effect.
An unknown descriptor, or a cold one whose resume fails, signals a
`user-error' instead of returning a value."
  ;; Live: no signal, and no resume attempt.
  (let ((resumed nil))
    (cl-letf (((symbol-function 'dsh-bridge--resume-session)
               (lambda (&rest _) (setq resumed t) t)))
      (dsh-bridge--ensure-session-live '((id . "s1") (live . t)))
      (should-not resumed)))
  ;; Cold: resumed, and the resume's outcome decides.
  (let ((resumed-id nil))
    (cl-letf (((symbol-function 'dsh-bridge--resume-session)
               (lambda (id) (setq resumed-id id) t)))
      (dsh-bridge--ensure-session-live '((id . "s1") (live . nil)))
      (should (equal resumed-id "s1"))))
  ;; An unknown descriptor, a cold row with no id, and a failed resume all
  ;; signal the same way their callers previously mapped to their own errors.
  (should-error (dsh-bridge--ensure-session-live nil) :type 'user-error)
  (cl-letf (((symbol-function 'dsh-bridge--resume-session)
             (lambda (&rest _) nil)))
    (should-error (dsh-bridge--ensure-session-live '((id . "s1") (live . nil)))
                  :type 'user-error)
    (should-error (dsh-bridge--ensure-session-live '((live . nil)))
                  :type 'user-error)))

(ert-deftest dsh-bridge-resume-session-single-fetch-fills-list ()
  "Resuming fetches the roster once and re-fills an open sessions list.
The fetch backs both the cache lookup and the list refresh, so it must not
be repeated for the two."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let* ((fetches 0)
         (fetch-stub (lambda ()
                       (setq fetches (1+ fetches))
                       (let ((sessions
                              '(((id . "s1") (live . t) (title . "T")
                                 (lastActive . 1000)))))
                         (setq dsh-bridge--sessions-cache sessions)
                         (cons 200 sessions)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (if (equal path "/sessions/resume")
                     (cons 200 (list (cons 'live t)))
                   (cons 200 nil))))
              ((symbol-function 'dsh-bridge--fetch-sessions) fetch-stub)
              ((symbol-function 'message) #'ignore))
      (unwind-protect
          (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
            (dsh-bridge-sessions-mode)
            (should (dsh-bridge--resume-session "s1"))
            (should (= fetches 1))
            (should (assoc "s1" tabulated-list-entries)))
        (when (buffer-live-p (get-buffer dsh-bridge-sessions-buffer-name))
          (kill-buffer dsh-bridge-sessions-buffer-name))))))

(ert-deftest dsh-bridge-session-entry-marks-archived ()
  "An archived row is greyed and its status cell shows the archived glyph.
The title carries no \"[archived]\" suffix; the glyph names the state."
  (let* ((dsh-bridge-status-indicator 'geometric)
         (session '((id . "a1") (live . nil) (archived . t) (title . "Arch")))
         ;; The status glyph reads the archived flag from the roster cache,
         ;; which is the source the entries themselves come from.
         (dsh-bridge--sessions-cache (list session))
         (cells (cadr (dsh-bridge--session-entry session)))
         (status (aref cells 1))
         (title (aref cells 2))
         (age (aref cells 3)))
    (should (string= title "Arch"))
    (should-not (string-match-p "archived" title))
    (should (eq (get-text-property 0 'face title) 'dsh-bridge-archived-face))
    (should (eq (get-text-property 0 'face age) 'dsh-bridge-archived-face))
    (should (string= status "◎"))
    (should (eq (get-text-property 0 'face status) 'dsh-bridge-archived-face))))

(ert-deftest dsh-bridge-visit-session-archived-refuses ()
  "RET on an archived row says so and opens nothing."
  (let ((dsh-bridge--sessions-cache
         '(((id . "a1") (live . nil) (archived . t) (title . "Arch"))))
        (opened nil) (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
               (lambda (&rest _) (setq opened t)))
              ((symbol-function 'dsh-bridge--show-session-view)
               (lambda (&rest _) (setq opened t)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "a1 row" 'tabulated-list-id "a1")))
        (goto-char (point-min))
        (let ((dsh-bridge--focus nil))
          (call-interactively #'dsh-bridge-visit-session))))
    (should-not opened)
    (should (string-match-p "archived" msg))))

;;; Stopping a running session

(ert-deftest dsh-bridge-stop-session-marshals-args ()
  "Stop confirms, then POSTs the view's shown session to /sessions/stop."
  (let ((calls nil) (msg nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'accepted t) (cons 'running t)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session)))
    (let ((stop (cadr (assoc "/sessions/stop"
                             (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should stop)
      (should (equal (car stop) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr stop))) "s1"))
      (should (string-match-p "stopping session" msg)))))

(ert-deftest dsh-bridge-stop-session-not-running-noop ()
  "A session that is not running is reported and never contacted."
  (let ((called nil) (msg nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest args) (setq called args) (cons 200 nil)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session)))
    (should-not called)
    (should (string-match-p "is not running" msg))))

(ert-deftest dsh-bridge-stop-session-aborts-on-no ()
  "Declining the confirmation refuses with a `user-error' and sends no stop
request.  The advisory queue read still happens, since it words the
confirmation."
  (let ((calls nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 nil))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-error (dsh-bridge-stop-session) :type 'user-error)))
    (should-not (assoc "/sessions/stop"
                       (mapcar (lambda (c) (cadr c)) calls)))))

(ert-deftest dsh-bridge-stop-session-race-reports-no-longer-running ()
  "A host that settled the stop as a no-op is reported honestly."
  (let ((msg nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 (list (cons 'accepted t)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session)))
    (should (string-match-p "already stopped" msg))))

(ert-deftest dsh-bridge-stop-session-route-errors ()
  "Route failures surface the matching message, including version skew."
  (dolist (case '((409 . "owned by a subagent")
                  (501 . "no session controller")))
    (let ((msg nil)
          (dsh-bridge--session-status '(("s1" running . 1000)))
          (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) (cons (car case) (list (cons 'error "boom")))))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (with-temp-buffer
          (dsh-bridge-view-mode)
          (setq-local dsh-bridge--view-content-session "s1")
          (dsh-bridge-stop-session)))
      (should (string-match-p (cdr case) msg))))
  ;; A 404 while the session still reads as live means the installed plugin
  ;; predates the route.
  (let ((msg nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 404 (list (cons 'error "not found")))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session)))
    (should (string-match-p "does not support stopping" msg)))
  ;; A forced stop on a session with no known live state is just an error.
  (let ((msg nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 404 (list (cons 'error "unknown session")))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session t)))
    (should (string-match-p "HTTP 404" msg))))

(ert-deftest dsh-bridge-stop-session-force-bypasses-local-check ()
  "A prefix argument stops without consulting the cached status."
  (let ((calls nil))
    (let ((dsh-bridge--session-status nil)
          (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (push (list method path payload) calls)
                   (cons 200 (list (cons 'accepted t) (cons 'running nil)))))
                ((symbol-function 'message) #'ignore))
        (with-temp-buffer
          (dsh-bridge-view-mode)
          (setq-local dsh-bridge--view-content-session "s1")
          (dsh-bridge-stop-session t))))
    (should (assoc "/sessions/stop"
                   (mapcar (lambda (c) (list (cadr c) c)) calls)))))

(ert-deftest dsh-bridge-stop-session-stale-cold-row-still-stops ()
  "A tracked running session is stopped even when the roster calls it cold.
The row is a snapshot the `turn-start' frame postdates, so the command
must reach the host rather than refusing the session as not running."
  (let ((stop nil) (msg nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . nil)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method path payload)
                 (when (equal path "/sessions/stop") (setq stop payload))
                 (cons 200 (list (cons 'accepted t) (cons 'running t)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session)))
    (should (equal (cdr (assoc 'sessionId stop)) "s1"))
    (should (string-match-p "stopping session" msg))))

(ert-deftest dsh-bridge-stop-session-sessions-row-target ()
  "In DSH-Sessions the stop targets the row under point."
  (let ((calls nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (live . t) (running . t)
            (lastActive . 1000)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 dsh-bridge--sessions-cache)))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'accepted t) (cons 'running t))))))
      (unwind-protect
          (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
            (dsh-bridge-sessions-mode)
            (dsh-bridge--list-sessions-in-buffer)
            (should (dsh-bridge--sessions-goto-id "s1"))
            (dsh-bridge-stop-session))
        (when (buffer-live-p (get-buffer dsh-bridge-sessions-buffer-name))
          (kill-buffer dsh-bridge-sessions-buffer-name))))
    (let ((stop (cadr (assoc "/sessions/stop"
                             (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should (equal (cdr (assoc 'sessionId (caddr stop))) "s1")))))

(ert-deftest dsh-bridge-stop-session-prompt-target ()
  "In DSH-Prompt the stop targets the buffer's effective session."
  (let ((calls nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'accepted t) (cons 'running t))))))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (dsh-bridge-stop-session)))
    (let ((stop (cadr (assoc "/sessions/stop"
                             (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should stop)
      (should (equal (car stop) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr stop))) "s1")))))

(ert-deftest dsh-bridge-stop-session-no-target-refuses ()
  "With no session at hand the command refuses and sends nothing."
  (let ((called nil) (dsh-bridge-pinned-target nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest args) (setq called args) (cons 200 nil))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (should-error (dsh-bridge-stop-session) :type 'user-error)))
    (should-not called)))

(ert-deftest dsh-bridge-stop-confirmation-names-pending-interaction ()
  "A pending question or approval is named in the stop confirmation."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 nil))))
      (let ((dsh-bridge--pending-questions
             (list (cons "s1" (cons "q1" nil))))
            (dsh-bridge--pending-approvals nil))
        (should (string-match-p "waiting for your answer"
                                (dsh-bridge--stop-confirmation "s1"))))
      (let ((dsh-bridge--pending-questions nil)
            (dsh-bridge--pending-approvals
             (list (cons "s1" (list (cons "a1" nil))))))
        (should (string-match-p "waiting for your approval"
                                (dsh-bridge--stop-confirmation "s1")))))))

(ert-deftest dsh-bridge-stop-confirmation-names-queued-prompts ()
  "Queued and steering counts are folded into the one confirmation, and a
zero count for either is omitted.  The wording names no session label: a
title can be arbitrarily long, and the stop always acts on the session at
hand."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "A very long session title") (live . t))))
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--pending-approvals nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200 (list (cons 'queued 2) (cons 'steering 1))))))
      (let ((text (dsh-bridge--stop-confirmation "s1")))
        (should (equal text
                       (concat "Stop running session"
                               " (2 prompts queued to run afterward;"
                               " 1 steering prompt may linger or be discarded)?")))
        (should-not (string-match-p "A very long session title" text))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200 (list (cons 'queued 1) (cons 'steering 0))))))
      (let ((text (dsh-bridge--stop-confirmation "s1")))
        (should (string-match-p "1 prompt queued to run afterward" text))
        (should-not (string-match-p "steering" text))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200 (list (cons 'queued 0) (cons 'steering 3))))))
      (let ((text (dsh-bridge--stop-confirmation "s1")))
        (should-not (string-match-p "queued" text))
        (should (string-match-p "3 steering prompts" text))))))

(ert-deftest dsh-bridge-stop-confirmation-survives-read-failure ()
  "A queue read that does not answer drops the note and keeps the stop.
The counts only word the confirmation, so a transport fault, a 404 from an
old plugin, or an empty body must never block the stop."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--pending-approvals nil))
    (dolist (result '((nil . nil) (404 . ((error . "not found"))) (200 . nil)))
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) result)))
        (let ((text (dsh-bridge--stop-confirmation "s1")))
          (should (equal text "Stop running session?"))
          (should-not (string-match-p "queued\\|steering" text)))))))

(ert-deftest dsh-bridge-stop-session-prompt-names-queued ()
  "The command's own confirmation carries the helper's queue note, and no
session label."
  (let ((prompt nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--pending-approvals nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method _path _payload)
                 (if (equal method "GET")
                     (cons 200 (list (cons 'queued 2)))
                   (cons 200 (list (cons 'accepted t) (cons 'running t))))))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-stop-session)))
    (should (equal prompt
                   "Stop running session (2 prompts queued to run afterward)?"))))

(ert-deftest dsh-bridge-rename-workspace-marshals-args ()
  "Rename-workspace POSTs the row's workspace id and new title."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (workspaceId . "w1") (workspace . "WS"))))
        (calls nil))
    (cl-letf (((symbol-function 'read-string)
               (lambda (_prompt &optional _default) "New WS"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 (list (cons 'ok t))))))
      (with-temp-buffer
        (dsh-bridge-sessions-mode)
        (let ((inhibit-read-only t))
          (insert (propertize "s1 row" 'tabulated-list-id "s1")))
        (goto-char (point-min))
        (dsh-bridge-rename-workspace)))
    (let ((rename (cadr (assoc "/workspaces/rename"
                               (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should rename)
      (should (equal (cdr (assoc 'workspaceId (caddr rename))) "w1"))
      (should (equal (cdr (assoc 'title (caddr rename))) "New WS")))))

(ert-deftest dsh-bridge-create-session-marshals-args ()
  "Create fetches /workspaces, POSTs the chosen workspace, and leaves the
pinned target alone (only the dispatcher's titled create binds it)."
  (let ((called nil) (bound-target 'unset))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt _table &rest _rest) "WS B"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A"))
                                             (list (cons 'id "w2") (cons 'title "WS B"))))))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil))
              ((symbol-function 'dsh-bridge-pin-target)
               (lambda (id) (setq bound-target id))))
      ;; Without SET-TITLE: the DSH-Sessions "+" route, which never asks.
      (let ((dsh-bridge-pinned-target nil))
        (cl-letf (((symbol-function 'read-string)
                   (lambda (&rest _) (ert-fail "prompted for a title without set-title"))))
          (dsh-bridge-create-session))))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'workspaceId (caddr create))) "w2"))
      (should-not (assoc 'title (caddr create)))
      (should (eq bound-target 'unset)))))

(ert-deftest dsh-bridge-create-session-prompts-for-required-title ()
  "With SET-TITLE, an empty answer is refused and the title is POSTed.
This is the transient dispatcher's route, which must produce a completable
(named) session."
  (let ((called nil) (prompts 0))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "WS A"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A"))))))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ;; Answers: blank, whitespace-only, then the title.  A prompt that
              ;; accepted the first answer would POST "" and stop at one read.
              ((symbol-function 'read-string)
               (lambda (&rest _) (setq prompts (1+ prompts))
                 (nth (1- prompts) '("" "   " "My New Session"))))
              ((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil)))
      (let ((dsh-bridge-pinned-target nil))
        (dsh-bridge-create-session t)))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'title (caddr create))) "My New Session"))
      ;; The two blank answers were rejected by re-prompting.
      (should (= prompts 3)))))

(ert-deftest dsh-bridge-create-session-empty-workspaces ()
  "With no workspaces, a fresh name creates one at the prompted directory.
The roster is offered as-is (no \"New workspace…\" sentinel); an answer that
matches no workspace names a new one."
  (let ((called nil) (table-seen nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _rest)
                 (setq table-seen table)
                 "Fresh WS"))
              ((symbol-function 'read-directory-name)
               (lambda (&rest _) default-directory))
              ((symbol-function 'read-string)
               (lambda (&rest _) (ert-fail "prompted for a title without set-title")))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200 (list (cons 'workspaces nil)))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil)))
      (let ((dsh-bridge-pinned-target nil))
        (dsh-bridge-create-session)))
    ;; An empty roster yields an empty candidate list, not a sentinel entry.
    (should (equal (all-completions "" table-seen) nil))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'workspaceTitle (caddr create))) "Fresh WS"))
      ;; The answer arrives in `read-directory-name' form, so it must be
      ;; expanded before it reaches the host.
      (should (equal (cdr (assoc 'path (caddr create)))
                     (expand-file-name default-directory))))))

(ert-deftest dsh-bridge-create-session-expands-new-workspace-path ()
  "A `~'-relative new-workspace answer is expanded before it is POSTed.
The host's workspace registry rejects a path that is not fully qualified."
  (let ((called nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "Fresh WS"))
              ((symbol-function 'read-directory-name)
               (lambda (&rest _) "~/dsh-bridge-test-dir/"))
              ;; Accept only the expanded form, so an unexpanded `~' answer
              ;; would fail the existing-directory check and never POST.
              ((symbol-function 'file-directory-p)
               (lambda (dir) (equal dir (expand-file-name "~/dsh-bridge-test-dir/"))))
              ((symbol-function 'read-string)
               (lambda (&rest _) (ert-fail "prompted for a title without set-title")))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200 (list (cons 'workspaces nil)))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil)))
      (let ((dsh-bridge-pinned-target nil))
        (dsh-bridge-create-session)))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'path (caddr create)))
                     (expand-file-name "~/dsh-bridge-test-dir/"))))))

(ert-deftest dsh-bridge-create-session-rejects-non-directory ()
  "A new-workspace path that is not a directory is a user error, no POST."
  (let ((called nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "Fresh WS"))
              ((symbol-function 'read-directory-name)
               (lambda (&rest _) "/nonexistent-dsh-bridge-test-dir/"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (cons 200 (list (cons 'workspaces nil))))))
      (let ((dsh-bridge-pinned-target nil))
        (should-error (dsh-bridge-create-session) :type 'user-error)))
    (should-not (assoc "/sessions/create"
                       (mapcar (lambda (c) (list (cadr c) c)) called)))))

(ert-deftest dsh-bridge-create-session-reports-host-error ()
  "A failed POST surfaces the host's own error message, not a generic one."
  (let ((dsh-bridge-pinned-target nil) (caught nil))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "WS A"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A"))))))
                   (cons 409 (list (cons 'error "workspace named WS A exists")))))))
      (setq caught (should-error (dsh-bridge-create-session) :type 'error)))
    (should (string-match-p "workspace named WS A exists"
                            (error-message-string caught)))))

(ert-deftest dsh-bridge-create-session-selects-new-row ()
  "After `+' creates a session, point is on the new session's row.
The new row sorts to the top, where `tabulated-list-print''s REMEMBER-POS
would otherwise leave point on the row that held the line before."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let* ((created nil)
         (dsh-bridge-pinned-target nil)
         (old '((id . "s-old") (title . "Old") (live . t) (lastActive . 1000)
                (cwd . "/a") (workspace . "WS")))
         (new '((id . "s-new") (title . "New") (live . t) (lastActive . 2000)
                (cwd . "/a") (workspace . "WS"))))
    (cl-letf (((symbol-function 'dsh-bridge--read-workspace)
               (lambda (_prompt _session-id) "w1"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (if (equal path "/sessions/create")
                     (cons 201 (list (cons 'sessionId "s-new")))
                   (cons 200 nil))))
              ((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 (if created (list new old) (list old))))))
      ;; Point starts on the only existing row.
      (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
        (dsh-bridge-sessions-mode)
        (dsh-bridge--list-sessions-in-buffer)
        (should (dsh-bridge--sessions-goto-id "s-old"))
        (should (equal (tabulated-list-get-id) "s-old")))
      (setq created t)
      (dsh-bridge-create-session)
      (with-current-buffer dsh-bridge-sessions-buffer-name
        (should (equal (tabulated-list-get-id) "s-new"))))
    (kill-buffer dsh-bridge-sessions-buffer-name)))

(ert-deftest dsh-bridge-create-session-goto-only-in-sessions-list ()
  "Creating from another buffer never moves point in that buffer.
The new session's row is selected in the sessions list; with no list open
there is nothing to select, and the invoking buffer is left alone."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--read-workspace)
               (lambda (_prompt _session-id) "w1"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (if (equal path "/sessions/create")
                     (cons 201 (list (cons 'sessionId "s-new")))
                   (cons 200 nil))))
              ((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 nil)))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (insert "caller text")
        (goto-char (point-min))
        (dsh-bridge-create-session)
        (should (= (point) (point-min)))))))

(ert-deftest dsh-bridge-create-session-default-accepts-ret ()
  "RET (the prompt default) addresses the default workspace by id.
The default is the effective session's workspace, verified against the fresh
roster, so accepting it skips name matching entirely."
  (let ((called nil) (seen-prompt nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A")
                                                   (cons 'path "/a"))
                                             (list (cons 'id "w2") (cons 'title "WS B")
                                                   (cons 'path "/b"))))))
                   (cons 201 (list (cons 'sessionId "s-new")))))))
      (let ((dsh-bridge--sessions-cache
             '(((id . "s1") (live . t) (lastActive . 20)
                (workspace . "WS B") (workspaceId . "w2"))))
            (dsh-bridge-pinned-target "s1"))
        (cl-letf (((symbol-function 'completing-read)
                   ;; Stands in for accepting the prompt default: "".
                   (lambda (prompt &rest _rest)
                     (setq seen-prompt prompt)
                     "")))
          (dsh-bridge-create-session))))
    ;; The prompt names the default workspace, but completion returns no
    ;; candidate; the id, not the name, is what the request carries.
    (should (string-match-p "WS B" seen-prompt))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'workspaceId (caddr create))) "w2"))
      (should-not (assoc 'path (caddr create))))))

(ert-deftest dsh-bridge-create-session-default-verified-against-roster ()
  "A cached workspace id absent from the fresh roster is not the default.
RET then has no default to accept, so it is refused."
  (let ((dsh-bridge-pinned-target "s1"))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
		 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A")
                                                   (cons 'path "/a"))))))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'completing-read) (lambda (&rest _) "")))
      (let ((dsh-bridge--sessions-cache
             '(((id . "s1") (workspace . "WS gone") (workspaceId . "w-gone")))))
	(should-error (dsh-bridge-create-session) :type 'user-error)))))

(ert-deftest dsh-bridge-create-session-default-from-dispatcher-focus ()
  "The dispatcher's focus supplies the default workspace.
Even an advisory focus -- the menu's last-active guess -- does, so opening
the dispatcher in an unrelated buffer and pressing `+' offers the workspace
of the session the header names rather than no default at all."
  (let ((called nil) (seen-prompt nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A")
                                                   (cons 'path "/a"))
                                             (list (cons 'id "w2") (cons 'title "WS B")
                                                   (cons 'path "/b"))))))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'completing-read)
               (lambda (prompt &rest _rest)
                 (setq seen-prompt prompt)
                 "")))
      (let ((dsh-bridge--sessions-cache
             '(((id . "s1") (live . t) (lastActive . 20)
                (workspace . "WS A") (workspaceId . "w1"))
               ((id . "s2") (live . t) (lastActive . 10)
                (workspace . "WS B") (workspaceId . "w2"))))
            (dsh-bridge--focus '("s2" . advisory))
            (dsh-bridge-pinned-target nil))
        (dsh-bridge-create-session)))
    (should (string-match-p "WS B" seen-prompt))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'workspaceId (caddr create))) "w2"))
      (should-not (assoc 'path (caddr create))))))

(ert-deftest dsh-bridge-create-session-default-from-sessions-point ()
  "In the DSH-Sessions buffer, the row at point supplies the default.
With no menu open, the pinned target is only the fallback for a buffer that
names no session at point; a visible row is the user's choice."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let* ((called nil) (seen-prompt nil)
         (cache '(((id . "s1") (title . "One") (live . t) (lastActive . 10)
                   (cwd . "/a") (workspace . "WS A") (workspaceId . "w1"))
                  ((id . "s2") (title . "Two") (live . t) (lastActive . 20)
                   (cwd . "/b") (workspace . "WS B") (workspaceId . "w2")))))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 cache)))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200
                           (list (cons 'workspaces
                                       (list (list (cons 'id "w1") (cons 'title "WS A")
                                                   (cons 'path "/a"))
                                             (list (cons 'id "w2") (cons 'title "WS B")
                                                   (cons 'path "/b"))))))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'completing-read)
               (lambda (prompt &rest _rest)
                 (setq seen-prompt prompt)
                 "")))
      (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
        (dsh-bridge-sessions-mode)
        (dsh-bridge--sessions-fill cache)
        (should (dsh-bridge--sessions-goto-id "s2"))
        (let ((dsh-bridge--sessions-cache cache)
              (dsh-bridge--focus nil)
              (dsh-bridge-pinned-target "s1"))
          (dsh-bridge-create-session))))
    (when (get-buffer dsh-bridge-sessions-buffer-name)
      (kill-buffer dsh-bridge-sessions-buffer-name))
    (should (string-match-p "WS B" seen-prompt))
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'workspaceId (caddr create))) "w2"))
      (should-not (assoc 'path (caddr create))))))

(ert-deftest dsh-bridge-read-workspace-default-verifies-roster ()
  "An empty answer accepts SESSION-ID's workspace while the fresh roster has
it.  A cached id the roster no longer knows, or a nil session id, leaves
no default to accept."
  (let* ((roster '(((id . "w9") (title . "WS X") (path . "/x"))))
         (seen-prompt nil))
    (cl-letf (((symbol-function 'dsh-bridge--get-workspaces) (lambda () roster))
              ((symbol-function 'read-directory-name)
               (lambda (&rest _)
                 (ert-fail "empty input reached the directory prompt")))
              ((symbol-function 'completing-read)
               (lambda (prompt &rest _)
                 (setq seen-prompt prompt)
                 "")))
      ;; The cached workspace is still in the roster: accept its id, and
      ;; show the roster's current label rather than the stale cache.
      (let ((dsh-bridge--sessions-cache
             '(((id . "s1") (workspace . "old name") (workspaceId . "w9")))))
        (should (equal (dsh-bridge--read-workspace "Workspace" "s1") "w9"))
        (should (string-match-p "WS X" seen-prompt)))
      ;; The cached workspace is gone from the roster: no default.
      (let ((dsh-bridge--sessions-cache
             '(((id . "s1") (workspace . "WS gone") (workspaceId . "w-gone")))))
        (should-error (dsh-bridge--read-workspace "Workspace" "s1")
                      :type 'user-error))
      ;; A session the cache no longer holds, or no session at all: no default.
      (let ((dsh-bridge--sessions-cache nil))
        (should-error (dsh-bridge--read-workspace "Workspace" "s1")
                      :type 'user-error)
        (should-error (dsh-bridge--read-workspace "Workspace" nil)
                      :type 'user-error)))))

(ert-deftest dsh-bridge-read-workspace-whitespace-accepts-default ()
  "Whitespace-only input counts as empty input, so it accepts the default.
`completing-read' returns the raw minibuffer text, which must be trimmed
before the empty-input branch."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (workspace . "WS B") (workspaceId . "w2"))))
        (roster '(((id . "w2") (title . "WS B") (path . "/b")))))
    (cl-letf (((symbol-function 'dsh-bridge--get-workspaces) (lambda () roster))
              ((symbol-function 'completing-read) (lambda (&rest _) "   "))
              ((symbol-function 'read-directory-name)
               (lambda (&rest _)
                 (ert-fail "whitespace-only input reached the directory prompt"))))
      (should (equal (dsh-bridge--read-workspace "Workspace" "s1") "w2")))))

(ert-deftest dsh-bridge-read-workspace-return-shapes ()
  "`dsh-bridge--read-workspace' returns an existing workspace's id, or a
(PATH . TITLE) descriptor for a new one; duplicate titles disambiguate."
  (let ((workspaces '(((id . "w1") (title . "WS A") (path . "/a"))
                      ((id . "w2") (title . "WS B") (path . "/b")))))
    (cl-letf (((symbol-function 'dsh-bridge--get-workspaces) (lambda () workspaces))
              ((symbol-function 'read-directory-name) (lambda (&rest _) "/new"))
              ((symbol-function 'file-directory-p)
               (lambda (dir) (equal dir "/new"))))
      ;; An existing workspace is addressed by id.
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "WS B")))
	(should (equal (dsh-bridge--read-workspace "Workspace" nil) "w2")))
      ;; An unknown name is a new workspace, whose directory is read.
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Fresh WS")))
	(should (equal (dsh-bridge--read-workspace "Workspace" nil)
                       (cons "/new" "Fresh WS"))))
      ;; Duplicate titles resolve with a second, path-annotated prompt.
      (let ((dups (append workspaces '(((id . "w3") (title . "WS B") (path . "/c"))))))
	(cl-letf (((symbol-function 'dsh-bridge--get-workspaces) (lambda () dups))
                  ((symbol-function 'completing-read)
                   (lambda (prompt &rest _)
                     (if (string-match-p "Which" prompt) "WS B — /c" "WS B"))))
          (should (equal (dsh-bridge--read-workspace "Workspace" nil) "w3")))))))

(ert-deftest dsh-bridge-read-workspace-new-directory-defaults-to-buffer ()
  "The new-workspace directory prompt starts at the invoking buffer's directory.
The reference session's workspace supplies the default for the workspace
prompt, not the starting directory for a different, new workspace."
  (let* ((default-directory "/tmp/")
         (captured nil)
         (dsh-bridge--sessions-cache
          '(((id . "s1") (workspace . "WS A") (workspaceId . "w1"))))
         (workspaces '(((id . "w1") (title . "WS A") (path . "/workspace/a/")))))
    (cl-letf (((symbol-function 'dsh-bridge--get-workspaces)
               (lambda () workspaces))
              ((symbol-function 'read-directory-name)
               (lambda (_prompt dir &rest _)
                 (setq captured dir)
                 "/new/dir/"))
              ;; Only the result path is a directory, so native compilation's
              ;; own `file-directory-p' probes of temp files still see files.
              ((symbol-function 'file-directory-p)
               (lambda (dir) (equal dir "/new/dir/"))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "Fresh WS")))
        (should (equal (dsh-bridge--read-workspace "Workspace" "s1")
                       (cons "/new/dir/" "Fresh WS")))
        (should (equal captured default-directory))))))

(ert-deftest dsh-bridge-create-session-new-workspace-always-prompts-directory ()
  "A new workspace name always prompts for the workspace directory.
An answer that happens to name an existing directory is a name like any
other; the directory must come from the prompt."
  (let ((called nil) (prompted nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "/direct/answer"))
              ((symbol-function 'read-directory-name)
               (lambda (&rest _) (setq prompted t) "/prompted/dir"))
              ;; Only the prompted directory exists, so an implementation
              ;; that short-circuited on the answer would not POST.
              ((symbol-function 'file-directory-p)
               (lambda (dir) (equal dir (expand-file-name "/prompted/dir"))))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) called)
                 (if (equal path "/workspaces")
                     (cons 200 (list (cons 'workspaces nil)))
                   (cons 201 (list (cons 'sessionId "s-new"))))))
              ((symbol-function 'dsh-bridge--fetch-sessions) (lambda () nil)))
      (let ((dsh-bridge-pinned-target nil))
        (dsh-bridge-create-session)))
    (should prompted)
    (let ((create (cadr (assoc "/sessions/create"
                               (mapcar (lambda (c) (list (cadr c) c)) called)))))
      (should create)
      (should (equal (cdr (assoc 'path (caddr create)))
                     (expand-file-name "/prompted/dir")))
      (should (equal (cdr (assoc 'workspaceTitle (caddr create))) "/direct/answer")))))

(ert-deftest dsh-bridge-status-glyph-session-states ()
  "The status glyph reflects the session state under the geometric indicator:
a filled circle for an idle live session, a filled square for a running one,
`?' for saved (cold) sessions and for unknown ids, `◎' for an archived one."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s-run") (live . t) (running . t))
           ((id . "s-idle") (live . t) (running . nil))
           ((id . "s-cold") (live . nil))
           ((id . "s-arch") (live . nil) (archived . t))))
        (dsh-bridge-status-indicator 'geometric))
    (should (string= (dsh-bridge--status-glyph "s-run") "■"))
    (should (string= (dsh-bridge--status-glyph "s-idle") "●"))
    (should (string= (dsh-bridge--status-glyph "s-cold") "○"))
    (should (string= (dsh-bridge--status-glyph "s-arch") "◎"))
    (should (string= (dsh-bridge--status-glyph "s-unknown") "○"))))

(ert-deftest dsh-bridge-status-glyph-archived-styles ()
  "An archived session reads as archived under every indicator style.
A pending ask still outranks it: the question needs an answer."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (live . nil) (archived . t))))
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--pending-approvals nil))
    (let ((dsh-bridge-status-indicator 'emoji))
      (should (string= (dsh-bridge--status-glyph "s1") "⭕")))
    (let ((dsh-bridge-status-indicator 'geometric))
      (should (string= (dsh-bridge--status-glyph "s1") "◎")))
    (let ((dsh-bridge-status-indicator 'text))
      (should (string= (dsh-bridge--status-glyph "s1") "Z")))
    (let ((dsh-bridge-status-indicator 'none))
      (should (string= (dsh-bridge--status-glyph "s1") "")))
    (let ((dsh-bridge-status-indicator 'geometric)
          (dsh-bridge--pending-questions '(("s1" "q1"))))
      (should (string= (dsh-bridge--status-glyph "s1") "▲")))))

(ert-deftest dsh-bridge-relative-age ()
  "Ages match DSH's buckets (now/min/h/d/mo/y)."
  (let ((now 1700000000))
    (should (equal (dsh-bridge--relative-age (* now 1000) now) "now"))
    (should (equal (dsh-bridge--relative-age (* (- now 90) 1000) now) "1min"))
    (should (equal (dsh-bridge--relative-age (* (- now 7200) 1000) now) "2h"))
    (should (equal (dsh-bridge--relative-age (* (- now 86400) 1000) now) "1d"))
    (should (equal (dsh-bridge--relative-age (* (- now (* 45 86400)) 1000) now) "1mo"))
    (should (equal (dsh-bridge--relative-age (* (- now (* 400 86400)) 1000) now) "1y"))))

(ert-deftest dsh-bridge-sessions-revert-refetches ()
  "`g' in the sessions buffer re-fetches the list from the host."
  (let ((dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 '(((id . "live-1") (live . t) (cwd . "/a"))))))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 '(((id . "live-2") (live . t) (cwd . "/b"))))))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (with-current-buffer (get-buffer dsh-bridge-sessions-buffer-name)
        (revert-buffer t t)))
    (let ((entries (buffer-local-value 'tabulated-list-entries
                                       (get-buffer dsh-bridge-sessions-buffer-name))))
      (should (assoc "live-2" entries))
      (should-not (assoc "live-1" entries)))))

(ert-deftest dsh-bridge-fetch-sessions-empty-roster-is-success ()
  "A 200 `{sessions: []}' decodes to an empty roster that still counts as
success: the fetch returns (200 . nil), clears the stale sessions cache, and
empties the status tracker (a wiped roster must not linger)."
  (let ((dsh-bridge--sessions-cache '(((id . "old") (live . t))))
        (dsh-bridge--session-status '(("old" idle))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 (list (cons 'sessions nil))))))
      (let ((fetch (dsh-bridge--fetch-sessions)))
        (should (eq (car fetch) 200))
        (should (null (cdr fetch)))))
    (should (null dsh-bridge--sessions-cache))
    (should (null dsh-bridge--session-status))))

(ert-deftest dsh-bridge-fetch-sessions-clears-vanished-last-resolved ()
  "A roster without the recorded session retires the record.
The recorded id then names a deleted session, which must not keep shadowing
the live replica; a record that is merely not the newest stays, since
naming the host's own resolution is its purpose."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--last-resolved-active '("s9" . "Gone")))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200 (list (cons 'sessions
                                       (list (list (cons 'id "s1") (cons 'live t)))))))))
      (dsh-bridge--fetch-sessions))
    (should (null dsh-bridge--last-resolved-active)))
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--last-resolved-active '("s1" . "Older")))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200 (list (cons 'sessions
                                       (list (list (cons 'id "s1") (cons 'live t))
                                             (list (cons 'id "s2") (cons 'live t)))))))))
      (dsh-bridge--fetch-sessions))
    (should (equal dsh-bridge--last-resolved-active '("s1" . "Older")))))

(ert-deftest dsh-bridge-fetch-sessions-drops-archived-last-resolved ()
  "A roster reporting the recorded resolution archived retires the record.
The record names where a target-less send last landed, and an archived
session can never be a run target, so the record must not keep shadowing
the replica; a live, non-archived record stays."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--last-resolved-active '("s1" . "Arch")))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200
                       (list (cons 'sessions
                                   (list (list (cons 'id "s1")
                                               (cons 'title "Arch")
                                               (cons 'live t)
                                               (cons 'archived t)))))))))
      (dsh-bridge--fetch-sessions))
    (should (null dsh-bridge--last-resolved-active)))
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--last-resolved-active '("s1" . "Live")))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200
                       (list (cons 'sessions
                                   (list (list (cons 'id "s1")
                                               (cons 'title "Live")
                                               (cons 'live t)))))))))
      (dsh-bridge--fetch-sessions))
    (should (equal dsh-bridge--last-resolved-active '("s1" . "Live")))))

(ert-deftest dsh-bridge-fetch-sessions-drops-archived-pin ()
  "A roster reporting the pinned session archived drops the pin.
Pinning and archival are mutually exclusive: an archived session is not a
run target, so it cannot stay the pin.  The roster is the one funnel every
archive is observed through, so the prune covers an archive made anywhere;
unarchiving does not restore the pin."
  (let ((dsh-bridge-pinned-target "s1")
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200
                       (list (cons 'sessions
                                   (list (list (cons 'id "s1")
                                               (cons 'title "Arch")
                                               (cons 'archived t)))))))))
      (dsh-bridge--fetch-sessions))
    (should (null dsh-bridge-pinned-target))))

(ert-deftest dsh-bridge-fetch-sessions-keeps-unarchived-pin ()
  "A roster that does not report the pinned session archived keeps the pin.
An absent row is not evidence of archival: a failed persistence listing
drops every cold row, and a cold session is a legal pin."
  (dolist (sessions (list (list (list (cons 'id "s1") (cons 'live nil)))
                          (list (list (cons 'id "s2") (cons 'live t)))))
    (let ((dsh-bridge-pinned-target "s1")
          (dsh-bridge--sessions-cache nil)
          (dsh-bridge--session-status nil)
          (messages 0))
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _)
                   (cons 200 (list (cons 'sessions sessions)))))
                ((symbol-function 'message)
                 (lambda (&rest _) (setq messages (1+ messages)))))
        (dsh-bridge--fetch-sessions))
      (should (equal dsh-bridge-pinned-target "s1"))
      (should (zerop messages)))))

(ert-deftest dsh-bridge-fetch-sessions-seeds-cache-and-status ()
  "A 200 with sessions returns them and reseeds the cache and status tracker."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (cons 200
                       (list (cons 'sessions
                                   (list (list (cons 'id "s1") (cons 'live t)
                                               (cons 'running t))
                                         (list (cons 'id "s2") (cons 'live t)))))))))
      (let ((fetch (dsh-bridge--fetch-sessions)))
        (should (eq (car fetch) 200))
        (should (= (length (cdr fetch)) 2))))
    (should (equal (mapcar (lambda (s) (alist-get 'id s))
                           dsh-bridge--sessions-cache)
                   '("s1" "s2")))
    (should (eq (dsh-bridge--status-state "s1") 'running))
    (should (eq (dsh-bridge--status-state "s2") 'idle))))

(ert-deftest dsh-bridge-fetch-sessions-failure-keeps-cache ()
  "A failed fetch (HTTP error or transport failure) is reported and leaves
the cached roster and tracker untouched."
  (dolist (case (list (cons 500 (list (cons 'error "boom")))
                      (cons nil nil)))
    (let ((dsh-bridge--sessions-cache '(((id . "old") (live . t)))))
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) case)))
        (let ((fetch (dsh-bridge--fetch-sessions)))
          (should (eq (car fetch) (car case)))
          (should (null (cdr fetch)))))
      (should (equal dsh-bridge--sessions-cache
                     '(((id . "old") (live . t))))))))

(ert-deftest dsh-bridge-list-sessions-empty-roster-opens-list ()
  "An empty roster still opens the session list: an empty tabulated buffer,
so the list's actions (`+' create, `g' re-fetch, `v' archived visibility)
stay available instead of a bare error message."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 nil)))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions))
    (let ((buf (get-buffer dsh-bridge-sessions-buffer-name)))
      (should buf)
      (should (eq (buffer-local-value 'major-mode buf)
                  'dsh-bridge-sessions-mode))
      (should (null (buffer-local-value 'tabulated-list-entries buf)))
      ;; The column header is still in place, so the layout renders.
      (should (buffer-local-value 'tabulated-list-format buf)))))

(ert-deftest dsh-bridge-list-sessions-failed-fetch-no-buffer ()
  "A failed roster fetch reports an error and opens no sessions buffer."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((msg nil)
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons nil nil)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (dsh-bridge-list-sessions))
    (should (string-match-p "failed to fetch sessions" msg))
    (should-not (get-buffer dsh-bridge-sessions-buffer-name))))

(ert-deftest dsh-bridge-list-sessions-refreshes-open-list ()
  "Invoking the list command again re-fetches the roster.
The command is the list's entry point, not merely a window switch: a list
already on screen is re-populated (in-buffer `g' stays the other refresh)."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((fetches 0)
        (roster '(((id . "s1") (live . t) (title . "One")
                   (lastActive . 1000))))
        (dsh-bridge-pinned-target nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda ()
                 (setq fetches (1+ fetches))
                 (cons 200 roster)))
              ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
      (dsh-bridge-list-sessions)
      (setq roster '(((id . "s1") (live . t) (title . "One")
                      (lastActive . 1000))
                     ((id . "s2") (live . t) (title . "Two")
                      (lastActive . 2000))))
      (dsh-bridge-list-sessions))
    ;; One fetch per invocation: the second must not reuse the first roster.
    (should (= fetches 2))
    (let ((buf (get-buffer dsh-bridge-sessions-buffer-name)))
      (should (assoc "s2" (buffer-local-value 'tabulated-list-entries buf))))
    (kill-buffer dsh-bridge-sessions-buffer-name)))

(ert-deftest dsh-bridge-list-sessions-in-buffer-refuses-foreign-buffer ()
  "The populate primitive refuses a buffer that is not a DSH-Sessions buffer."
  (with-temp-buffer
    (should-error (dsh-bridge--list-sessions-in-buffer) :type 'error)))

(ert-deftest dsh-bridge-sessions-buffer-optional-display-lookup ()
  "The display-surface lookup returns nil instead of signaling.
Background paths (the notification debounce, the status repaint) must skip
a same-named buffer in another mode rather than turn event handling into an
error; only the painter entry points refuse such a buffer."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (should (null (dsh-bridge--sessions-buffer)))
  (let ((buf (get-buffer-create dsh-bridge-sessions-buffer-name)))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (fundamental-mode)
            (insert "user notes"))
          (should (null (dsh-bridge--sessions-buffer))))
      (kill-buffer buf)))
  (let ((buf (get-buffer-create dsh-bridge-sessions-buffer-name)))
    (unwind-protect
        (progn
          (with-current-buffer buf (dsh-bridge-sessions-mode))
          (should (eq (dsh-bridge--sessions-buffer) buf)))
      (kill-buffer buf))))

(ert-deftest dsh-bridge-refresh-sessions-buffer-signals-foreign-buffer ()
  "Refresh refuses a same-named buffer that is not a DSH-Sessions buffer.
The strict list primitive signals before it fetches, so the roster is not
even requested."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((fetched nil)
        (buf (get-buffer-create dsh-bridge-sessions-buffer-name)))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (fundamental-mode)
            (insert "user notes"))
          (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                     (lambda () (setq fetched t) (cons 200 nil))))
            (should-error (dsh-bridge--refresh-sessions-buffer) :type 'error))
          (should-not fetched)
          (should (equal (with-current-buffer buf (buffer-string))
                         "user notes")))
      (kill-buffer buf))))

(ert-deftest dsh-bridge-sessions-fill-live-refuses-foreign-buffer ()
  "Filling refuses a same-named buffer in another mode without touching it.
`tabulated-list-print' does not check the mode, so the painter's own guard
is what keeps a repurposed buffer's contents from being overwritten."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((buf (get-buffer-create dsh-bridge-sessions-buffer-name)))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (fundamental-mode)
            (insert "user notes"))
          (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
                     (lambda ()
                       (cons 200 '(((id . "s1") (live . t) (title . "T")))))))
            (should-error (dsh-bridge--sessions-fill-live) :type 'error))
          (should (equal (with-current-buffer buf (buffer-string))
                         "user notes")))
      (kill-buffer buf))))

(ert-deftest dsh-bridge-refresh-sessions-skips-fetch-without-buffers ()
  "`dsh-bridge--refresh-sessions' does not fetch when no bridge buffer is open."
  (dsh-bridge-test--kill-view-buffer)
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((sessions (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p sessions) (kill-buffer sessions)))
  (let ((fetched nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
	       (lambda () (setq fetched t) (cons 200 nil))))
      (dsh-bridge--refresh-sessions))
    (should-not fetched)))

(ert-deftest dsh-bridge-refresh-sessions-fetches-and-repaints-sessions-buffer ()
  "`dsh-bridge--refresh-sessions' fetches once, then repaints a live list."
  (dsh-bridge-test--kill-view-buffer)
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((sessions (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p sessions) (kill-buffer sessions)))
  (let ((buffer (get-buffer-create dsh-bridge-sessions-buffer-name))
	(calls 0))
    (unwind-protect
	(progn
	  (with-current-buffer buffer
	    (dsh-bridge-sessions-mode))
	  (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
		     (lambda ()
		       (setq calls (1+ calls))
		       (cons 200 '(((id . "s1") (title . "T")
				    (live . t) (lastActive . 1000)))))))
	    (dsh-bridge--refresh-sessions))
	  (should (= calls 1))
	  (with-current-buffer buffer
	    (should (equal (mapcar #'car tabulated-list-entries) '("s1")))))
      (kill-buffer buffer))))

;;; Plugin availability: probe and install-state diagnosis

(ert-deftest dsh-bridge-bridge-status-running ()
  "A 200 naming dsh-emacs-bridge with the package version means running."
  (let ((dsh-bridge--bridge-status-cache nil)
        (dsh-bridge--plugin-reported-version nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response
                  200 (format "{\"name\":\"dsh-emacs-bridge\",\"version\":\"%s\"}"
                              dsh-bridge-version)))))
      (should (eq (dsh-bridge--bridge-status) 'running))
      (should (equal dsh-bridge--plugin-reported-version dsh-bridge-version))
      (should (eq dsh-bridge--bridge-status-cache nil)))))

(ert-deftest dsh-bridge-bridge-status-incompatible ()
  "A version mismatch (or no reported version) means incompatible.
The reported version is recorded either way, for the mismatch warning."
  (let ((dsh-bridge--bridge-status-cache nil)
        (dsh-bridge--plugin-reported-version nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response
                  200 "{\"name\":\"dsh-emacs-bridge\",\"version\":\"0.0.0-test\"}"))))
      (should (eq (dsh-bridge--bridge-status) 'incompatible))
      (should (equal dsh-bridge--plugin-reported-version "0.0.0-test")))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response
                  200 "{\"name\":\"dsh-emacs-bridge\",\"version\":null}"))))
      (should (eq (dsh-bridge--bridge-status) 'incompatible))
      (should (null dsh-bridge--plugin-reported-version)))))

(ert-deftest dsh-bridge-bridge-status-wrong-name ()
  "A 200 naming something else is not the bridge plugin."
  (let ((dsh-bridge--bridge-status-cache nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response
                  200 "{\"name\":\"something-else\",\"version\":\"1.2.3\"}"))))
      (should (eq (dsh-bridge--bridge-status) 'not-running)))))

(ert-deftest dsh-bridge-bridge-status-html-body ()
  "A 200 with an HTML body (a catch-all SPA fallback) is not the plugin."
  (let ((dsh-bridge--bridge-status-cache nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response 200 "<html><body>app</body></html>"))))
      (should (eq (dsh-bridge--bridge-status) 'not-running)))))

(ert-deftest dsh-bridge-bridge-status-404 ()
  "A 404 means the plugin is not loaded (the static-file fallback)."
  (let ((dsh-bridge--bridge-status-cache nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response 404 ""))))
      (should (eq (dsh-bridge--bridge-status) 'not-running)))))

(ert-deftest dsh-bridge-bridge-status-forbidden ()
  "A 403 is reported distinctly from not-loaded."
  (let ((dsh-bridge--bridge-status-cache nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (dsh-bridge-test--mock-response 403 "{\"error\":\"forbidden\"}"))))
      (should (eq (dsh-bridge--bridge-status) 'forbidden)))))

(ert-deftest dsh-bridge-bridge-status-unreachable ()
  "A transport failure means `dsh web' is unreachable."
  (let ((dsh-bridge--bridge-status-cache nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _) nil)))
      (should (eq (dsh-bridge--bridge-status) 'unreachable)))))

(ert-deftest dsh-bridge-bridge-status-cached ()
  "`dsh-bridge--ensure-plugin' caches the probe result per session."
  (let ((dsh-bridge--bridge-status-cache nil) (calls 0)
        (dsh-bridge--plugin-diagnosed nil))
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (setq calls (1+ calls))
                 (dsh-bridge-test--mock-response
                  200 (format "{\"name\":\"dsh-emacs-bridge\",\"version\":\"%s\"}"
                              dsh-bridge-version)))))
      (dsh-bridge--ensure-plugin)
      (dsh-bridge--ensure-plugin)
      (should (= calls 1))
      (should (eq dsh-bridge--bridge-status-cache 'running)))
    (dsh-bridge--note-request-failure)
    (cl-letf (((symbol-function 'url-retrieve-synchronously)
               (lambda (&rest _)
                 (setq calls (1+ calls))
                 (dsh-bridge-test--mock-response
                  200 (format "{\"name\":\"dsh-emacs-bridge\",\"version\":\"%s\"}"
                              dsh-bridge-version)))))
      (dsh-bridge--ensure-plugin)
      (should (= calls 2))
      (should (eq dsh-bridge--bridge-status-cache 'running)))
    ;; Do not leak the cached state into later tests.
    (setq dsh-bridge--bridge-status-cache nil)))

(ert-deftest dsh-bridge-note-request-failure ()
  "A 404 drops the cache only when it contradicts the cached state."
  (let ((dsh-bridge--bridge-status-cache 'running))
    (dsh-bridge--note-request-failure)
    (should (null dsh-bridge--bridge-status-cache)))
  (let ((dsh-bridge--bridge-status-cache 'not-running))
    (dsh-bridge--note-request-failure)
    (should (eq dsh-bridge--bridge-status-cache 'not-running)))
  (let ((dsh-bridge--bridge-status-cache 'running))
    (dsh-bridge--note-request-failure)
    (should (null dsh-bridge--bridge-status-cache))))

(ert-deftest dsh-bridge-plugin-install-state-manifest ()
  "The profile manifest decides installed state: dependencies or bundles."
  (let ((dsh-bridge-profile "web")
        (home (make-temp-file "dsh-test-" t)))
    (unwind-protect
        (cl-letf (((symbol-function 'dsh-bridge--dsh-home) (lambda () home)))
          (make-directory (expand-file-name "profiles/web" home) t)
          ;; In dependencies.
          (with-temp-file (expand-file-name "profiles/web/package.json" home)
            (insert "{\"dependencies\":{\"dsh-emacs-bridge\":\"file:.\"}}"))
          (should (eq (dsh-bridge--plugin-install-state) 'installed))
          ;; In dsh.profile.bundles.
          (with-temp-file (expand-file-name "profiles/web/package.json" home)
            (insert "{\"dsh\":{\"profile\":{\"bundles\":[\"dsh-emacs-bridge\"]}}}"))
          (should (eq (dsh-bridge--plugin-install-state) 'installed))
          ;; Neither.
          (with-temp-file (expand-file-name "profiles/web/package.json" home)
            (insert "{}"))
          (should (eq (dsh-bridge--plugin-install-state) 'not-installed))
          ;; Invalid JSON.
          (with-temp-file (expand-file-name "profiles/web/package.json" home)
            (insert "not json"))
          (should (eq (dsh-bridge--plugin-install-state) 'not-installed)))
      (delete-directory home t))))

(ert-deftest dsh-bridge-ensure-plugin-running-noop ()
  "A running plugin needs no diagnosis and produces no message."
  (let ((dsh-bridge--bridge-status-cache nil) (dsh-bridge--plugin-diagnosed nil) (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--bridge-status)
               (lambda () 'running))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (dsh-bridge--ensure-plugin))
    (should (null msg))
    (should (null dsh-bridge--plugin-diagnosed))))

(ert-deftest dsh-bridge-ensure-plugin-incompatible-names-versions ()
  "A version mismatch warns under `dsh-bridge', naming both versions.
The plugin and the Emacs package are released in lockstep, so the
message must make a mismatched artifact pair self-explanatory."
  (let ((dsh-bridge--bridge-status-cache nil) (dsh-bridge--plugin-diagnosed nil)
        (dsh-bridge--plugin-reported-version "0.0.0-test")
        (warned nil) (warned-type nil))
    (cl-letf (((symbol-function 'dsh-bridge--bridge-status)
               (lambda () 'incompatible))
              ((symbol-function 'dsh-bridge--plugin-install-state) (lambda () 'installed))
              ((symbol-function 'display-warning)
               (lambda (type msg &rest _) (setq warned-type type warned msg))))
      (dsh-bridge--ensure-plugin))
    (should (eq warned-type 'dsh-bridge))
    (should (string-match-p "0\\.0\\.0-test" warned))
    (should (string-match-p (regexp-quote dsh-bridge-version) warned))
    ;; The group in the warning header already names the bridge.
    (should-not (string-match-p "dsh-bridge:" warned))
    (should (eq dsh-bridge--plugin-diagnosed t))))

(ert-deftest dsh-bridge-ensure-plugin-not-installed ()
  "Not-running + not installed warns that the plugin is absent, and latches."
  (let ((dsh-bridge--bridge-status-cache nil) (dsh-bridge--plugin-diagnosed nil)
        (warned nil))
    (cl-letf (((symbol-function 'dsh-bridge--bridge-status)
               (lambda () 'not-running))
              ((symbol-function 'dsh-bridge--plugin-install-state) (lambda () 'not-installed))
              ((symbol-function 'display-warning)
               (lambda (_type msg &rest _) (setq warned msg))))
      (dsh-bridge--ensure-plugin))
    (should (string-match-p "not installed" warned))
    (should-not (string-match-p "dsh-bridge:" warned))
    ;; The diagnosis is latched: a second call does not warn again.
    (let ((warned nil))
      (cl-letf (((symbol-function 'dsh-bridge--plugin-install-state) (lambda () 'not-installed))
                ((symbol-function 'display-warning)
                 (lambda (_type msg &rest _) (setq warned msg))))
        (dsh-bridge--ensure-plugin))
      (should (null warned)))))

(ert-deftest dsh-bridge-ensure-plugin-installed-not-loaded ()
  "Not-running + installed says to restart DSH."
  (let ((dsh-bridge--bridge-status-cache nil) (dsh-bridge--plugin-diagnosed nil) (warned nil))
    (cl-letf (((symbol-function 'dsh-bridge--bridge-status)
               (lambda () 'not-running))
              ((symbol-function 'dsh-bridge--plugin-install-state) (lambda () 'installed))
              ((symbol-function 'display-warning)
               (lambda (_type msg &rest _) (setq warned msg))))
      (dsh-bridge--ensure-plugin))
    (should (string-match-p "restart" warned))))

(ert-deftest dsh-bridge-ensure-plugin-unreachable ()
  "Unreachable + installed reports that no bridge is running."
  (let ((dsh-bridge--bridge-status-cache nil) (dsh-bridge--plugin-diagnosed nil) (warned nil))
    (cl-letf (((symbol-function 'dsh-bridge--bridge-status)
               (lambda () 'unreachable))
              ((symbol-function 'dsh-bridge--plugin-install-state) (lambda () 'installed))
              ((symbol-function 'display-warning)
               (lambda (_type msg &rest _) (setq warned msg))))
      (dsh-bridge--ensure-plugin))
    (should (string-match-p "no bridge running" warned))
    (should (string-match-p (regexp-quote dsh-bridge-url) warned))))

(ert-deftest dsh-bridge-ensure-plugin-unreachable-not-installed ()
  "Unreachable + not installed reports no bridge at the configured URL."
  (let ((dsh-bridge--bridge-status-cache nil) (dsh-bridge--plugin-diagnosed nil) (warned nil))
    (cl-letf (((symbol-function 'dsh-bridge--bridge-status)
               (lambda () 'unreachable))
              ((symbol-function 'dsh-bridge--plugin-install-state) (lambda () 'not-installed))
              ((symbol-function 'display-warning)
               (lambda (_type msg &rest _) (setq warned msg))))
      (dsh-bridge--ensure-plugin))
    (should (string-match-p "no bridge running" warned))
    (should (string-match-p (regexp-quote dsh-bridge-url) warned))
    (should-not (string-match-p "dsh-bridge:" warned))))

(ert-deftest dsh-bridge-plugin-install-state-tri-state ()
  "The profile probe distinguishes installed / not-installed / no-profile."
  (let ((dsh-bridge-profile "web")
        (home (make-temp-file "dsh-test-" t)))
    (unwind-protect
        (cl-letf (((symbol-function 'dsh-bridge--dsh-home) (lambda () home)))
          ;; No profile directory at all.
          (should (eq (dsh-bridge--plugin-install-state) 'no-profile))
          ;; Profile directory without a manifest.
          (make-directory (expand-file-name "profiles/web" home) t)
          (should (eq (dsh-bridge--plugin-install-state) 'not-installed))
          ;; Manifest without the plugin.
          (with-temp-file (expand-file-name "profiles/web/package.json" home)
            (insert "{}"))
          (should (eq (dsh-bridge--plugin-install-state) 'not-installed))
          ;; Manifest with the plugin.
          (with-temp-file (expand-file-name "profiles/web/package.json" home)
            (insert "{\"dependencies\":{\"dsh-emacs-bridge\":\"file:.\"}}"))
          (should (eq (dsh-bridge--plugin-install-state) 'installed)))
      (delete-directory home t))))

;;; Autoloads (packaging)

(ert-deftest dsh-bridge-autoloads-register-the-dispatcher-plainly ()
  "The generated autoloads must register `dsh-bridge' as a plain command.
A `;;;###autoload' cookie on the `transient-define-prefix' form itself makes
`loaddefs-generate' copy that form verbatim, and evaluating it at startup
signals `void-function transient-define-prefix' on any session that has not
loaded `transient' yet -- costing the dispatcher its autoload.  This pins the
plain-command form so the library (and `transient' with it) stays deferred
until the dispatcher actually runs."
  (require 'loaddefs-gen)
  (let ((dir (make-temp-file "dsh-bridge-autoloads-" t)))
    (unwind-protect
        (let ((lib (or (locate-library "dsh-bridge")
                       (symbol-file 'dsh-bridge-version 'defconst))))
          (should lib)
          (copy-file lib (expand-file-name "dsh-bridge.el" dir) t)
          (loaddefs-generate dir (expand-file-name "out-autoloads.el" dir))
          (let ((out (with-temp-buffer
                       (insert-file-contents (expand-file-name "out-autoloads.el" dir))
                       (buffer-string))))
            (should (string-match-p "(autoload 'dsh-bridge \"dsh-bridge\"" out))
            (should-not (string-match-p "(transient-define-prefix dsh-bridge" out))))
      (delete-directory dir t))))

;;; Dispatcher and menus

(ert-deftest dsh-bridge-dispatcher-suffixes ()
  "The dispatcher's key set is the intended one.
The prefix's literal groups are the only source of truth, so the
expected keys live here: visiting is RET, reply/open is `r', targeting
lives on `t'/`u', and the retired inbox (`i'), select (`S'), region/buffer
send (`s'/`d'), and pin-by-title (`T') mnemonics stay gone."
  (dolist (key '("RET" "r" "f" "D" "t" "u" "k" "l" "+"
                 "p" "G" "A" "X" "M-p" "M-n"))
    (should (transient-get-suffix 'dsh-bridge key)))
  ;; RET is the sessions list's own command, not a dispatcher-only copy.
  (should (eq (plist-get (cdr (transient-get-suffix 'dsh-bridge "RET"))
                         :command)
              #'dsh-bridge-visit-session))
  ;; `transient-get-suffix' signals when the key is absent.
  (dolist (absent '("i" "I" "S" "s" "d" "T"))
    (should-not (condition-case nil
                    (progn (transient-get-suffix 'dsh-bridge absent) t)
                  (error nil)))))

(ert-deftest dsh-bridge-mode-menus ()
  "Each dsh-bridge mode installs a menu-bar menu, and the stop command is a
menu item in the DSH-View, DSH-Prompt, and DSH-Sessions menus."
  (let ((key (vector 'menu-bar (intern "dsh bridge"))))
    (dolist (map (list dsh-bridge-sessions-mode-map
                       dsh-bridge-view-mode-map
                       dsh-bridge-prompt-mode-map))
      (should (lookup-key map key)))
    (dolist (map (list dsh-bridge-sessions-mode-map
                       dsh-bridge-view-mode-map
                       dsh-bridge-prompt-mode-map))
      (should (lookup-key map (vconcat key (vector (intern "Stop Session"))))))))

;;; SSE machinery (unchanged behavior)

(ert-deftest dsh-bridge-chunked-decode ()
  "HTTP/1.1 chunked transfer encoding is decoded byte-for-byte."
  (let ((decoded (dsh-bridge--chunked-decode
                  (string-to-unibyte "5\r\nhello\r\n0\r\n\r\n"))))
    (should (equal (car decoded) (string-to-unibyte "hello")))
    (should (equal (cdr decoded) "")))
  ;; An incomplete chunk is held back whole for the next call.
  (let ((decoded (dsh-bridge--chunked-decode (string-to-unibyte "5\r\nhel"))))
    (should (equal (car decoded) ""))
    (should (equal (cdr decoded) (string-to-unibyte "5\r\nhel"))))
  ;; Multibyte UTF-8 payloads are framed by their byte length.
  (let ((decoded (dsh-bridge--chunked-decode
                  (encode-coding-string "3\r\n…\r\n0\r\n\r\n" 'utf-8))))
    (should (equal (decode-coding-string (car decoded) 'utf-8) "…"))
    (should (equal (cdr decoded) ""))))

(ert-deftest dsh-bridge-sse-parse ()
  "SSE `data:' frames are decoded; non-data lines and partial frames are handled."
  (let ((result (dsh-bridge--sse-parse "")))
    (should (null (car result)))
    (should (equal (cdr result) "")))
  (let ((result (dsh-bridge--sse-parse "retry: 5000\n\n")))
    (should (null (car result)))
    (should (equal (cdr result) "")))
  (let ((result (dsh-bridge--sse-parse "data: {\"kind\":\"outbox\"}\n\n")))
    (should (equal (car result) '(((kind . "outbox")))))
    (should (equal (cdr result) "")))
  ;; No trailing blank line yet: held back.
  (let ((result (dsh-bridge--sse-parse "data: {\"kind\":\"outbox\"}")))
    (should (null (car result)))
    (should (equal (cdr result) "data: {\"kind\":\"outbox\"}")))
  ;; Several events in one buffer.
  (let ((result (dsh-bridge--sse-parse
                 "data: {\"kind\":\"draft\"}\n\ndata: {\"kind\":\"outbox\"}\n\n")))
    (should (equal (car result) '(((kind . "draft")) ((kind . "outbox")))))
    (should (equal (cdr result) ""))))

(ert-deftest dsh-bridge-sse-parse-utf8-straddle ()
  "A `data:' payload whose UTF-8 character straddles a chunk boundary decodes.
Framing is done on raw bytes, so a split character is never decoded
prematurely; the payload is decoded only at the point of consumption."
  (let* ((p1 (unibyte-string
              #x64 #x61 #x74 #x61 #x3a #x20 #x7b #x22 #x6d #x73 #x67 #x22 #x3a #x22 #xC3)) ; ...\xC3
         (p2 (unibyte-string #xA9 #x22 #x7d #x0a #x0a)))                       ; "\xA9\"}\n\n
    ;; First read: payload is incomplete (no blank line), held back as raw bytes.
    (let* ((init (dsh-bridge--sse-parse p1))
           (acc (cdr init)))
      (should (null (car init)))
      (should (equal acc p1))
      ;; Second read: concatenate the raw remainder with the new bytes, then frame.
      (let* ((parsed (dsh-bridge--sse-parse (concat acc p2)))
             (events (car parsed)))
        (should (equal (length events) 1))
        (let ((msg (alist-get 'msg (car events))))
          (should (equal msg "é"))
          (should (equal (encode-coding-string msg 'utf-8)
                         (unibyte-string #xC3 #xA9))))))))

(ert-deftest dsh-bridge-sse-decode-roundtrip ()
  "A full chunked SSE body decodes to an outbox notice."
  (let* ((payload "data: {\"kind\":\"outbox\"}\n\n")
         (size (length (encode-coding-string payload 'utf-8)))
         (raw (encode-coding-string
               (concat (format "%x\r\n" size) payload "\r\n0\r\n\r\n")
               'utf-8)))
    (let* ((decoded (dsh-bridge--chunked-decode raw))
           (parsed (dsh-bridge--sse-parse (car decoded))))
      (should (equal (car parsed) '(((kind . "outbox"))))))))

(defun dsh-bridge-test--sse-chunked-body (json)
  "A complete HTTP chunked body carrying one SSE data frame holding JSON."
  (let ((line (concat "data: " json "\n\n")))
    (format "%x\r\n%s\r\n0\r\n\r\n" (length line) line)))

(ert-deftest dsh-bridge-notification-filter-accumulates ()
  "The notification filter consumes the HTTP response headers before parsing
SSE, and accumulates raw bytes across calls: a chunk split between two filter
calls parses only once its closing bytes arrive."
  (let ((dsh-bridge--notifications-raw "")
        (dsh-bridge--notifications-headers-done nil)
        (dsh-bridge--notifications-sse "")
        (dsh-bridge--notifications-receive-pending nil)
        (handled nil))
    (cl-letf (((symbol-function 'dsh-bridge--notification-handle-events)
               (lambda (events) (setq handled (append handled events))))
              ((symbol-function 'run-at-time) (lambda (&rest _) nil)))
      ;; Headers alone: consumed, nothing parsed yet.
      (dsh-bridge--notification-filter
       nil "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
      (should dsh-bridge--notifications-headers-done)
      (should-not handled)
      ;; A partial chunk is held back whole until the rest arrives.
      (let ((body (dsh-bridge-test--sse-chunked-body
                   "{\"kind\":\"turn-start\",\"sessionId\":\"s1\"}")))
        (dsh-bridge--notification-filter nil (substring body 0 10))
        (should-not handled)
        (dsh-bridge--notification-filter nil (substring body 10))
        (should (equal handled
                       '(((kind . "turn-start") (sessionId . "s1")))))))))

(ert-deftest dsh-bridge-notification-filter-debounces-outbox-receive ()
  "An outbox frame schedules one debounced receive; while a receive is
pending, further outbox frames do not re-schedule, and the deferred receive
clears the pending flag.  A non-outbox frame never schedules a receive."
  (let ((dsh-bridge--notifications-raw "")
        (dsh-bridge--notifications-headers-done nil)
        (dsh-bridge--notifications-sse "")
        (dsh-bridge--notifications-receive-pending nil)
        (scheduled nil)
        (received 0))
    (cl-letf (((symbol-function 'dsh-bridge--notification-handle-events) #'ignore)
              ((symbol-function 'run-at-time)
               (lambda (_time _repeat fn &rest args)
                 (push (cons fn args) scheduled)
                 'timer))
              ((symbol-function 'dsh-bridge-receive)
               (lambda () (setq received (1+ received)))))
      (dsh-bridge--notification-filter
       nil (concat "HTTP/1.1 200 OK\r\n\r\n"
                   (dsh-bridge-test--sse-chunked-body "{\"kind\":\"outbox\"}")))
      (should dsh-bridge--notifications-receive-pending)
      (should (equal (mapcar #'car scheduled)
                     (list #'dsh-bridge--notification-receive)))
      ;; A second outbox frame while pending does not re-schedule.
      (dsh-bridge--notification-filter
       nil (dsh-bridge-test--sse-chunked-body "{\"kind\":\"outbox\"}"))
      (should (= (length scheduled) 1))
      ;; A non-outbox frame never schedules a receive.
      (dsh-bridge--notification-filter
       nil (dsh-bridge-test--sse-chunked-body
            "{\"kind\":\"turn-start\",\"sessionId\":\"s1\"}"))
      (should (= (length scheduled) 1))
      ;; The deferred receive clears the flag and calls `dsh-bridge-receive'.
      (dsh-bridge--notification-receive)
      (should-not dsh-bridge--notifications-receive-pending)
      (should (= received 1)))))

(ert-deftest dsh-bridge-notifications-retry-arms-unless-live ()
  "The retry helper re-arms a reconnect only when no listener is live and no
reconnect timer is already pending."
  (let ((dsh-bridge--notifications-process nil)
        (dsh-bridge--notifications-timer nil)
        (armed nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (time _repeat fn &rest args)
                 (setq armed (list time fn args))
                 (timer-create))))
      (dsh-bridge--notifications-retry)
      (should (equal armed '(5 dsh-bridge-notifications-start nil)))
      (should (timerp dsh-bridge--notifications-timer))
      ;; Already armed: no second timer.
      (setq armed nil)
      (dsh-bridge--notifications-retry)
      (should-not armed)))
  (let ((dsh-bridge--notifications-process 'live-proc)
        (dsh-bridge--notifications-timer nil)
        (armed nil))
    (cl-letf (((symbol-function 'process-live-p) (lambda (_proc) t))
              ((symbol-function 'run-at-time)
               (lambda (&rest _) (setq armed t) 'timer)))
      (dsh-bridge--notifications-retry)
      (should-not armed)
      (should (null dsh-bridge--notifications-timer)))))

(ert-deftest dsh-bridge-notification-sentinel-reconnects-unless-paused ()
  "A dropped connection re-arms the reconnect unless the listener is paused;
an `open' event is not a drop."
  (let ((dsh-bridge--notifications-process 'proc)
        (retried nil))
    (cl-letf (((symbol-function 'dsh-bridge--notifications-retry)
               (lambda () (setq retried t))))
      (dsh-bridge--notification-sentinel 'proc "connection broken")
      (should retried)))
  (let ((dsh-bridge--notifications-process 'paused)
        (retried nil))
    (cl-letf (((symbol-function 'dsh-bridge--notifications-retry)
               (lambda () (setq retried t))))
      (dsh-bridge--notification-sentinel 'proc "deleted")
      (should-not retried)
      (should (eq dsh-bridge--notifications-process 'paused))))
  (let ((dsh-bridge--notifications-process 'proc)
        (retried nil))
    (cl-letf (((symbol-function 'dsh-bridge--notifications-retry)
               (lambda () (setq retried t))))
      (dsh-bridge--notification-sentinel 'proc "open")
      (should-not retried)
      (should (eq dsh-bridge--notifications-process 'proc)))))

(ert-deftest dsh-bridge-notifications-start-stop-latch ()
  "Start/stop are latched: a double start does not reconnect, a stop after a
stop is a no-op, a conditional start stays off while paused, and an explicit
start after a stop re-listens."
  (let ((dsh-bridge--notifications-process nil)
        (dsh-bridge--notifications-timer nil)
        (connects 0)
        (deletes 0))
    (cl-letf (((symbol-function 'dsh-bridge--token) (lambda () "tok"))
              ((symbol-function 'dsh-bridge--notifications-connect)
               (lambda (_token)
                 (setq connects (1+ connects)
                       dsh-bridge--notifications-process 'fake-proc)))
              ((symbol-function 'process-live-p)
               (lambda (proc) (eq proc 'fake-proc)))
              ((symbol-function 'delete-process)
               (lambda (_proc) (setq deletes (1+ deletes)))))
      (dsh-bridge-notifications-start)
      (should (eq dsh-bridge--notifications-process 'fake-proc))
      (should (= connects 1))
      ;; A double start sees the live process and does not reconnect.
      (dsh-bridge-notifications-start)
      (should (= connects 1))
      ;; A conditional start while enabled is a no-op.
      (dsh-bridge-notifications-start t)
      (should (= connects 1))
      (dsh-bridge-notifications-stop)
      (should (eq dsh-bridge--notifications-process 'paused))
      (should (= deletes 1))
      ;; Stop after stop: nothing left to tear down.
      (dsh-bridge-notifications-stop)
      (should (= deletes 1))
      ;; A conditional start while paused stays off.
      (dsh-bridge-notifications-start t)
      (should (= connects 1))
      (should (eq dsh-bridge--notifications-process 'paused))
      ;; An explicit start after a stop re-listens.
      (dsh-bridge-notifications-start)
      (should (eq dsh-bridge--notifications-process 'fake-proc))
      (should (= connects 2)))))

(ert-deftest dsh-bridge-notifications-stop-does-not-rearm-reconnect ()
  "Stopping a live listener latches the pause before deleting the process, so
the sentinel that `delete-process' runs synchronously cannot re-arm a
reconnect for the listener the user just paused."
  (let ((dsh-bridge--notifications-process 'fake-proc)
        (dsh-bridge--notifications-timer nil)
        (deleting nil)
        (armed nil))
    (cl-letf (((symbol-function 'process-live-p)
               (lambda (proc)
                 (and (eq proc 'fake-proc) (not deleting))))
              ((symbol-function 'delete-process)
               (lambda (proc)
                 ;; `delete-process' runs the sentinel synchronously, by which
                 ;; point the process is already dead.
                 (setq deleting t)
                 (unwind-protect
                     (dsh-bridge--notification-sentinel proc "killed\n")
                   (setq deleting nil))))
              ((symbol-function 'run-at-time)
               (lambda (&rest _) (setq armed t) 'timer)))
      (dsh-bridge-notifications-stop)
      (should (eq dsh-bridge--notifications-process 'paused))
      (should-not armed)
      (should (null dsh-bridge--notifications-timer)))))

;;; Turn notifications, session status, and the header line

(defun dsh-bridge-test--notification-turn-complete (session-id)
  "Drive the production `turn-complete' notification for SESSION-ID.
The handler's display and refetch side effects are stubbed out, leaving
the registry cleanup a turn boundary performs."
  (cl-letf (((symbol-function 'dsh-bridge--status-event-render) #'ignore)
            ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore)
            ((symbol-function 'dsh-bridge--describe-maybe-refresh) #'ignore)
            ((symbol-function 'dsh-bridge--turn-complete-act) #'ignore))
    (dsh-bridge--notification-handle-events
     (list (list (cons 'kind "turn-complete") (cons 'sessionId session-id))))))

(defun dsh-bridge-test--notification-turn-start (session-id)
  "Drive the production `turn-start' notification for SESSION-ID.
The handler's display and refetch side effects are stubbed out, leaving
the status-tracker update a turn boundary performs."
  (cl-letf (((symbol-function 'dsh-bridge--view-answer-note-clear) #'ignore)
            ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
            ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore)
            ((symbol-function 'dsh-bridge--view-turns-cache-refresh) #'ignore))
    (dsh-bridge--notification-handle-events
     (list (list (cons 'kind "turn-start") (cons 'sessionId session-id))))))

(ert-deftest dsh-bridge-status-unknown-fallback ()
  "With no tracker and no session row, the status is unknown; the row's
`running' flag is a seed when the tracker has no opinion."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil))
    (should (eq (dsh-bridge--status-state "s1") 'unknown)))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (live . t) (running . t)))))
    (should (eq (dsh-bridge--status-state "s1") 'running)))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (live . t) (running . nil)))))
    (should (eq (dsh-bridge--status-state "s1") 'idle))))

(ert-deftest dsh-bridge-status-running-outranks-stale-cold-row ()
  "A tracked `running' beats a roster row calling the session cold, while
a tracked `idle' keeps the cold row's `unknown'."
  (let ((dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . nil)))))
    (should (eq (dsh-bridge--status-state "s1") 'running)))
  (let ((dsh-bridge--session-status '(("s1" idle)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . nil)))))
    (should (eq (dsh-bridge--status-state "s1") 'unknown))))

(ert-deftest dsh-bridge-status-glyph ()
  "The status glyph reflects the indicator type and the session state."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge-status-indicator 'geometric))
    (should (string= (dsh-bridge--status-glyph nil) "○"))
    (dsh-bridge--status-set "s1" 'idle)
    (should (string= (dsh-bridge--status-glyph "s1") "●"))
    (dsh-bridge--status-set "s1" 'running)
    (should (string= (dsh-bridge--status-glyph "s1") "■")))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge-status-indicator 'text))
    (dsh-bridge--status-set "s1" 'idle)
    (should (string= (dsh-bridge--status-glyph "s1") "I")))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge-status-indicator 'none))
    (should (string= (dsh-bridge--status-glyph "s1") ""))))

(ert-deftest dsh-bridge-notification-turn-events ()
  "The notification dispatch updates the tracker for start/complete frames."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil))
    (dsh-bridge--notification-handle-events
     '(((kind . "turn-start") (sessionId . "s1"))))
    (should (eq (dsh-bridge--status-state "s1") 'running))
    (dsh-bridge--notification-handle-events
     '(((kind . "turn-complete") (sessionId . "s1") (reason . "completed"))))
    (should (eq (dsh-bridge--status-state "s1") 'idle))))

(ert-deftest dsh-bridge-status-set-if-unmoved ()
  "A snapshot write is dropped when the tracker moved since the capture,
and lands when it did not."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--status-revision nil))
    (let ((revisions dsh-bridge--status-revision))
      ;; A live frame lands while the read is in flight.
      (dsh-bridge--status-set "s1" 'running 1000)
      (dsh-bridge--status-set-if-unmoved revisions "s1" 'idle)
      (should (eq (dsh-bridge--status-state "s1") 'running))))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--status-revision nil))
    (let ((revisions dsh-bridge--status-revision))
      (dsh-bridge--status-set-if-unmoved revisions "s1" 'idle)
      (should (eq (dsh-bridge--status-state "s1") 'idle)))))

(ert-deftest dsh-bridge-status-snapshot-loses-to-frame-during-read ()
  "A frame handled while a status-seeding read is in flight wins, for the
roster fetch, the view-opening `/turns' read, and the turn-complete refetch."
  ;; The roster snapshot predates the turn and does not list the session.
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--status-revision nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _)
                 (dsh-bridge-test--notification-turn-start "s2")
                 (cons 200
                       (list (cons 'sessions
                                   (list (list (cons 'id "s1")
                                               (cons 'live t)))))))))
      (dsh-bridge--fetch-sessions))
    (should (eq (dsh-bridge--status-state "s2") 'running))
    (should (equal (mapcar (lambda (row) (alist-get 'id row))
                           dsh-bridge--sessions-cache)
                   '("s1"))))
  ;; Opening a view: the snapshot says the turn that just began is over.
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge-view-buffer-policy 'single)
        (dsh-bridge--session-status nil)
        (dsh-bridge--status-revision nil)
        (dsh-bridge--turns-cache nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (dsh-bridge-test--notification-turn-start "s1")
                 (list nil
                       "{\"sessionId\":\"s1\",\"turns\":[],\"running\":false}"
                       200))))
      (dsh-bridge-fetch "s1"))
    (should (eq (dsh-bridge--status-state "s1") 'running))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name)))
  ;; The turn-complete refetch of a superseded turn.
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--status-revision nil)
        (dsh-bridge--turns-cache nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (dsh-bridge-test--notification-turn-start "s1")
                 (list nil
                       "{\"sessionId\":\"s1\",\"turns\":[],\"running\":false}"
                       200))))
      (dsh-bridge--turn-complete-refetch "s1" "completed" 1 nil))
    (should (eq (dsh-bridge--status-state "s1") 'running))))

(ert-deftest dsh-bridge-status-event-render-forces-redisplay ()
  "A tracker change forces the DSH-Prompt header's `(:eval)' repaint.
The prompt header is a shared `(:eval)' form that no buffer assignment
invalidates, so without the global `force-mode-line-update' its
running/idle flip waits for an unrelated redisplay; DSH-View happens to
be repainted by its own text refresh.  Batch Emacs cannot observe the
painted glyph, so this pins the repaint request itself."
  (let ((forced 'unset))
    (cl-letf (((symbol-function 'force-mode-line-update)
               (lambda (&optional all) (setq forced all)))
              ((symbol-function 'dsh-bridge--view-ticker-ensure) #'ignore))
      (dsh-bridge--status-event-render "s1"))
    (should (eq forced t))))

(ert-deftest dsh-bridge-notification-turn-start-invalidates-resolved ()
  "A turn-start in a different session drops the recorded resolution, so the
display waterfall falls through to the freshly computed last-active session.
A turn in the same session leaves the recorded answer in place."
  (let ((dsh-bridge--last-resolved-active '("s1" . "T1"))
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t) (lastActive . 10))
           ((id . "s2") (title . "T2") (live . t) (lastActive . 20))))
        (dsh-bridge-pinned-target nil)
        (dsh-bridge--session-status nil))
    (cl-letf (((symbol-function 'run-at-time) #'ignore)
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore))
      ;; Same session: the recorded resolution still answers.
      (dsh-bridge--notification-handle-events
       '(((kind . "turn-start") (sessionId . "s1"))))
      (should (equal dsh-bridge--last-resolved-active '("s1" . "T1")))
      ;; A turn in s2 supersedes it; the computed cache now names s2.
      (dsh-bridge--notification-handle-events
       '(((kind . "turn-start") (sessionId . "s2"))))
      (should (null dsh-bridge--last-resolved-active)))))

(ert-deftest dsh-bridge-view-position ()
  "The view position is newest-first (k/n) over the session's turns, derived
from the shown turn's number at rest and while browsing; an empty view or a
turn no longer cached shows nothing."
  (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      ;; The shown turn's number decides: turn 20 is (2/3) at rest ...
      (setq-local dsh-bridge--view-turn 20)
      (should (equal (dsh-bridge--view-turn-position) " (2/3)"))
      ;; ... and mid-browse; turn 30 is (1/3), turn 10 is (3/3).
      (setq-local dsh-bridge--view-browsing t)
      (should (equal (dsh-bridge--view-turn-position) " (2/3)"))
      (setq-local dsh-bridge--view-turn 30)
      (should (equal (dsh-bridge--view-turn-position) " (1/3)"))
      (setq-local dsh-bridge--view-turn 10)
      (should (equal (dsh-bridge--view-turn-position) " (3/3)"))
      ;; At rest on a turn no longer cached (e.g. after a compaction) or on an
      ;; empty view: no indicator.
      (setq-local dsh-bridge--view-browsing nil)
      (setq-local dsh-bridge--view-turn 999)
      (should (equal (dsh-bridge--view-turn-position) nil))
      (setq-local dsh-bridge--view-turn nil)
      (should (equal (dsh-bridge--view-turn-position) nil))
      ;; Turn-following reads (latest/n), pinned to the newest turn.
      (setq-local dsh-bridge--view-turn 30)
      (setq-local dsh-bridge--view-follow t)
      (should (equal (dsh-bridge--view-turn-position) " (latest/3)"))
      (setq-local dsh-bridge--view-follow nil))))

(ert-deftest dsh-bridge-view-header-provenance ()
  "The output header's time segment describes the displayed turn.
An empty view has none; a settled turn shows its end clock; an open turn
shows its elapsed run, even after it has committed a segment."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge-status-indicator 'geometric)
        (dsh-bridge--session-context nil)
        (dsh-bridge--sessions-compacting nil))
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) 1065.0)))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-not (string-match-p "done" (dsh-bridge--view-header-line)))
        (should-not (string-match-p "running" (dsh-bridge--view-header-line)))
        (setq-local dsh-bridge--view-turn 2)
        (setq-local dsh-bridge--turns-cache
                  '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                            (endedAt . 1600000000000)
                            (reason . "completed") (segments)))))
        (should (string-match-p " done " (dsh-bridge--view-header-line)))
        ;; A running turn with a committed segment still ticks; its last
        ;; segment time is not an end time.
        (setq-local dsh-bridge--turns-cache
                  '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                            (segments ((time . 1005000) (text . "hi")))))))
        (should (string-match-p " · 1m 5s"
                                (dsh-bridge--view-header-line)))
        (should-not (string-match-p "done"
                                    (dsh-bridge--view-header-line)))
        (should-not (string-match-p "running"
                                    (dsh-bridge--view-header-line)))
        ;; With the ticker off, the open turn has no time cell.
        (let ((dsh-bridge-view-elapsed-ticker nil))
          (should-not (string-match-p "1m 5s"
                                      (dsh-bridge--view-header-line))))))))

(ert-deftest dsh-bridge-view-header-context ()
  "The view header's compaction/context slot shows `ctx N%' only while
the displayed turn runs, and yields to the compacting indicator."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge-status-indicator 'geometric)
        (dsh-bridge--session-context '(("s1" . (45000 . 100000))))
        (dsh-bridge--sessions-compacting nil))
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) 1065.0)))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (setq-local dsh-bridge--view-turn 2)
        ;; An open turn shows the cached occupancy before the elapsed time.
        (setq-local dsh-bridge--turns-cache
                  '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                            (segments ((time . 1005000) (text . "hi")))))))
        (let ((header (dsh-bridge--view-header-line)))
          (should (string-match-p "ctx 45%%" header))
          (should (< (string-match "ctx 45%%" header)
                     (string-match "1m 5s" header))))
        ;; The ticker option does not gate the context cell.
        (let ((dsh-bridge-view-elapsed-ticker nil))
          (should (string-match-p "ctx 45%%"
                                  (dsh-bridge--view-header-line))))
        ;; Compaction takes the same slot; the context cell is not shown
        ;; alongside it.
        (let ((dsh-bridge--sessions-compacting '("s1")))
          (let ((header (dsh-bridge--view-header-line)))
            (should (string-match-p "compacting" header))
            (should-not (string-match-p "ctx " header))))
        ;; A settled turn omits the context cell.
        (setq-local dsh-bridge--turns-cache
                  '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                            (endedAt . 1600000000000)
                            (reason . "completed") (segments)))))
        (should-not (string-match-p "ctx "
                                    (dsh-bridge--view-header-line)))
        ;; Browsing an older settled turn while the session runs omits it.
        (setq-local dsh-bridge--view-turn 1)
        (setq-local dsh-bridge--turns-cache
                  '(("s1" 1 ((turn . 1) (startedAt . 500) (endedAt . 900)
                            (reason . "completed") (segments))
                     ((turn . 2) (startedAt . 1000000)
                      (segments ((time . 1005000) (text . "hi")))))))
        (should-not (string-match-p "ctx "
                                    (dsh-bridge--view-header-line)))
        ;; A waiting turn with no record still shows the cached value.
        (setq-local dsh-bridge--view-turn 3)
        (setq-local dsh-bridge--view-waiting t)
        (setq-local dsh-bridge--turns-cache nil)
        (should (string-match-p "ctx 45%%"
                                (dsh-bridge--view-header-line)))
        ;; No cached entry means no cell; a context frame fills it.
        (let ((dsh-bridge--session-context nil))
          (should-not (string-match-p "ctx "
                                      (dsh-bridge--view-header-line)))
          (dsh-bridge--notification-handle-events
           '(((kind . "context") (sessionId . "s1")
              (usedTokens . 45000) (contextWindow . 100000))))
          (should (string-match-p "ctx 45%%"
                                  (dsh-bridge--view-header-line))))))))

(ert-deftest dsh-bridge-view-header-percent-escaped ()
  "A `%' in the session title is escaped for `header-line-format'."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "50% done") (live . t)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (should (string-match-p (regexp-quote "50%% done")
                              (dsh-bridge--view-header-line))))))

(ert-deftest dsh-bridge-view-header-workspace ()
  "The view header shows the workspace after the session label."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (workspace . "myproj") (live . t))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (should (string-match-p "T · myproj" (dsh-bridge--view-header-line)))))
  ;; A session the cache knows but has no workspace for shows no segment.
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (should-not (string-match-p " · " (dsh-bridge--view-header-line))))))

(ert-deftest dsh-bridge-view-header-session-title-face ()
  "The view header's session title carries the session's display face:
the pinned face when the shown session is `dsh-bridge-pinned-target', and
the default session face otherwise."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge-status-indicator 'none)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T1") (live . t))
           ((id . "s2") (title . "T2") (live . t)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let* ((dsh-bridge-pinned-target "s1")
             (header (dsh-bridge--view-header-line)))
        (should (eq (get-text-property (string-match "T1" header) 'face header)
                    'dsh-bridge-session-pinned-face)))
      (let* ((dsh-bridge-pinned-target "s2")
             (header (dsh-bridge--view-header-line)))
        (should (eq (get-text-property (string-match "T1" header) 'face header)
                    'dsh-bridge-session-default-face))))))

(ert-deftest dsh-bridge-view-header-truncation ()
  "A width-constrained header protects the tail and shortens the labels."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1")
            (title . "A very long session title that would otherwise hide the tail")
            (workspace . "a-long-workspace-name") (live . t))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-turn 1)
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 1) (startedAt . 1000)
                          (endedAt . 1600000000000) (reason . "completed")
                          (segments)))))
      (let ((narrow (dsh-bridge--view-header-line 60)))
        (should (string-match-p "done " narrow))
        (should (string-match-p "…" narrow))
        (should (<= (string-width narrow) 60)))
      ;; A nil width never truncates.
      (should-not (string-match-p "…" (dsh-bridge--view-header-line))))))

(ert-deftest dsh-bridge-header-truncate-keeps-percent-pair ()
  "Truncation never splits a `%%' escape into a lone `%'.
A bare `%' in a `header-line-format' result is a construct; the display
engine would consume the character after it (here the ellipsis)."
  ;; The cut lands between the two `%' of the escaped title "ab%cd".
  (let ((cut (dsh-bridge--truncate-to-width "ab%%cd" 4)))
    (should (equal cut "ab%%…"))
    (should-not (string-match-p "%" (string-replace "%%" "" cut))))
  ;; A string that fits is returned with its escaping intact.
  (should (equal (dsh-bridge--truncate-to-width "ab%%cd" 5) "ab%%cd"))
  (should (equal (dsh-bridge--truncate-to-width "plain" 99) "plain"))
  (should (equal (dsh-bridge--truncate-to-width "ab%%cd" 0) ""))
  ;; Measurement counts the escape as the one column it displays, so a
  ;; title whose display width fits is not cut just because its escaped
  ;; form is longer.
  (should (= (dsh-bridge--header-text-width "50%% done") 8))
  (should (equal (dsh-bridge--header-line-join (list (list "50%% done" t)) 8)
                 "50%% done")))

(ert-deftest dsh-bridge-view-header-archived-segment ()
  "An archived session's view header names the state and renders.
The segment is a cell like any other; passing it as a bare string made
`dsh-bridge--header-line-join' call `car' on a string."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge-status-indicator 'none)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (live . t) (archived . t)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (should (string-match-p "archived" (dsh-bridge--view-header-line))))))

(ert-deftest dsh-bridge-view-header-format-eval ()
  "DSH-View installs a `:eval' header so each window sizes to its own width."
  (should (eq (car-safe dsh-bridge--view-header-line-format) :eval))
  (should (equal (cadr dsh-bridge--view-header-line-format)
                 '(dsh-bridge--view-header-line (dsh-bridge--header-window-width)))))

(ert-deftest dsh-bridge-prompt-sent-marker ()
  "The prompt header's `✓ sent' marker appears after a send and clears on edit."
  (let ((dsh-bridge--last-sent '(("s1" . ("hello" . 1234567.0)))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (erase-buffer)
      (insert "hello")
      (should (string-match-p "sent" (dsh-bridge--prompt-sent-marker "s1")))
      (erase-buffer)
      (insert "hello!")
      (should (equal (dsh-bridge--prompt-sent-marker "s1") "")))))

(ert-deftest dsh-bridge-send-and-exit-resend-guard ()
  "C-c C-c confirms before an identical re-send to the same session;
declining aborts the send with a `user-error', and edited text sends
without asking."
  (let ((dsh-bridge-prompt-resend-confirm t)
        (dsh-bridge--last-sent '(("s1" . ("hello" . 1234567.0))))
        ;; The session reads idle, so the busy choice never prompts.
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (asked nil) (sent nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge-send-text)
                 (lambda (text &rest _) (setq sent text)))
                ((symbol-function 'y-or-n-p)
                 (lambda (&rest _) (setq asked t) nil)))
        ;; Identical text: the guard fires; declining aborts the send.
        (insert "hello")
        (should-error (dsh-bridge-send-and-exit) :type 'user-error)
        (should asked)
        (should (null sent))
        ;; Edited text: no guard, sends.
        (setq asked nil)
        (insert "!")
        (dsh-bridge-send-and-exit)
        (should (null asked))
        (should (equal sent "hello!"))))))

(ert-deftest dsh-bridge-send-and-exit-resend-guard-unbound ()
  "An unbound prompt buffer does not key the guard on a guessed session.
The send leaves a nil target to the host, so a cached last-active id must not
decide whether the identical-text confirmation fires."
  (let ((dsh-bridge-prompt-resend-confirm t)
        (dsh-bridge-pinned-target nil)
        (dsh-bridge--last-resolved-active '("s1" . "T"))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--last-sent '(("s1" . ("hello" . 1234567.0))))
        (asked nil) (sent nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge-send-text)
                 (lambda (text &rest _) (setq sent text)))
                ((symbol-function 'y-or-n-p)
                 (lambda (&rest _) (setq asked t) nil)))
        (insert "hello")
        (dsh-bridge-send-and-exit)
        (should-not asked)
        (should (equal sent "hello"))))))

(ert-deftest dsh-bridge-prompt-send-hook-edits-and-aborts ()
  "The send hook runs before the prompt is captured: edits are sent, and a
hook error aborts the send before the POST."
  (let ((dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (sent nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (insert "hello")
      (cl-letf (((symbol-function 'dsh-bridge-send-text)
                 (lambda (text &rest _) (setq sent text))))
        (let ((dsh-bridge-prompt-send-hook
               (list (lambda ()
                       (goto-char (point-max))
                       (insert " and goodbye")))))
          (dsh-bridge-send-and-exit))
        (should (equal sent "hello and goodbye"))
        ;; A `user-error' from the hook stops the send before it starts.
        (setq sent nil)
        (let ((dsh-bridge-prompt-send-hook
               (list (lambda () (user-error "Not now")))))
          (should-error (dsh-bridge-send-and-exit) :type 'user-error))
        (should (null sent))))))

(ert-deftest dsh-bridge-prompt-sent-hook-runs-before-exit ()
  "The sent hook runs once in the bound prompt buffer, before the prompt exit,
and is skipped when the send fails."
  (let ((dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge-send-while-running 'queue)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--last-sent nil)
        (events nil))
    (let ((dsh-bridge-prompt-sent-hook
           (list (lambda ()
                   (push (list 'sent (current-buffer)
                               dsh-bridge--prompt-session
                               (buffer-string))
                         events)))))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (insert "hello")
        (let ((buf (current-buffer)))
          (cl-letf (((symbol-function 'dsh-bridge--http)
                     (lambda (&rest _)
                       (list nil "{\"sessionId\":\"s1\"}" 200)))
                    ((symbol-function 'dsh-bridge--prompt-exit)
                     (lambda (&rest _)
                       (push (list 'exit (current-buffer)) events))))
            (dsh-bridge-send-and-exit))
          (should (equal events
                         (list (list 'exit buf)
                               (list 'sent buf "s1" "hello"))))
          ;; A failed send reports the error and never reaches the hook.
          (setq events nil)
          (cl-letf (((symbol-function 'dsh-bridge--http)
                     (lambda (&rest _)
                       (list nil "{\"error\":\"boom\"}" 500))))
            (dsh-bridge-send-and-exit))
          (should (null events)))))))

(defun dsh-bridge-test--lazy-send (prompt-session default-session sent-id)
  "Send \"hello\" from a fresh prompt buffer and return (SESSION . MESSAGES).
PROMPT-SESSION is the buffer's binding and DEFAULT-SESSION the global
pinned target; the stubbed host reports SENT-ID for the send.  SESSION is
the buffer's binding after the send and MESSAGES the list of `message'
strings it saw."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-models nil)
        (dsh-bridge--session-context nil)
        (dsh-bridge-pinned-target default-session)
        (messages '())
        session)
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil (format "{\"sessionId\":\"%s\"}" sent-id) 200)))
              ((symbol-function 'dsh-bridge--prompt-exit) (lambda (&rest _) nil))
              ((symbol-function 'message)
               (lambda (fmt &rest args)
                 (push (apply #'format fmt args) messages))))
      (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session prompt-session)
        (insert "hello")
        (dsh-bridge-send-and-exit)
        (setq session dsh-bridge--prompt-session)))
    (dsh-bridge-test--kill-prompt-buffer)
    (cons session (nreverse messages))))
(ert-deftest dsh-bridge-send-and-exit-adopts-lazy-send ()
  "A target-less send adopts the host-reported session as the buffer binding.
The response is the only ground truth about where the host put the prompt,
so the buffer must stop re-rolling the host's last-active resolution on
every later send from it."
  (let ((result (dsh-bridge-test--lazy-send nil nil "s1")))
    (should (equal (car result) "s1"))
    (should-not (seq-some (lambda (m) (string-match-p "bound to session" m))
                          (cdr result)))))

(ert-deftest dsh-bridge-send-and-exit-does-not-adopt-explicit-targets ()
  "Only a send with no target at all adopts the host's session.
A send through the pinned target carries that target explicitly, and a
bound buffer carries its own: neither may be frozen to the host's answer."
  ;; The pinned target supplied the session: keep following the default.
  (let ((result (dsh-bridge-test--lazy-send nil "s2" "s2")))
    (should-not (car result))
    (should-not (seq-some (lambda (m) (string-match-p "bound to session" m))
                          (cdr result))))
  ;; The buffer was bound: the binding stands, with no adoption message.
  (let ((result (dsh-bridge-test--lazy-send "s2" nil "s2")))
    (should (equal (car result) "s2"))
    (should-not (seq-some (lambda (m) (string-match-p "bound to session" m))
                          (cdr result)))))

(defun dsh-bridge-test--busy-send-and-exit (choice &optional steer option)
  "Run `dsh-bridge-send-and-exit' from a running session's prompt buffer.
CHOICE is the value stubbed for `read-multiple-choice'; nil makes any
prompt an error, for asserting that none happens.  STEER is the prefix
argument and OPTION overrides `dsh-bridge-send-while-running'.  Return
the MODE argument handed to `dsh-bridge-send-text', or `none' when
nothing was sent."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((mode 'none)
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge-send-while-running (or option 'ask))
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--bridge-status-cache 'running))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (setq-local dsh-bridge--prompt-session "s1")
          (insert "hello")
          (cl-letf (((symbol-function 'read-multiple-choice)
                     (lambda (&rest _)
                       (if choice choice (error "should not prompt"))))
                    ((symbol-function 'dsh-bridge-send-text)
                     (lambda (_text &optional on-success _attachments m)
                       (setq mode m)
                       (when on-success (funcall on-success "s1"))))
                    ((symbol-function 'dsh-bridge--prompt-exit) #'ignore))
            (dsh-bridge-send-and-exit steer)))
      (dsh-bridge-test--kill-prompt-buffer))
    mode))

(ert-deftest dsh-bridge-send-and-exit-busy-choice-marshals-mode ()
  "The busy prompt wires q to a queued send and s to a steered send."
  (should (eq (dsh-bridge-test--busy-send-and-exit '(?q "queue")) 'queue))
  (should (eq (dsh-bridge-test--busy-send-and-exit '(?s "steer")) 'steer)))

(ert-deftest dsh-bridge-send-and-exit-busy-cancel-keeps-prompt ()
  "Choosing cancel sends nothing, refuses with a `user-error', and leaves
the prompt untouched."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((sent nil)
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--bridge-status-cache 'running))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (setq-local dsh-bridge--prompt-session "s1")
          (insert "hello")
          (cl-letf (((symbol-function 'read-multiple-choice)
                     (lambda (&rest _) (list ?c "cancel")))
                    ((symbol-function 'dsh-bridge-send-text)
                     (lambda (&rest _) (setq sent t))))
            (should-error (dsh-bridge-send-and-exit) :type 'user-error))
          (should-not sent)
          (should (equal (buffer-string) "hello")))
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-send-and-exit-steer-prefix-always-steers ()
  "A prefix argument steers a running session without prompting."
  (should (eq (dsh-bridge-test--busy-send-and-exit nil t) 'steer)))

(ert-deftest dsh-bridge-send-and-exit-idle-ignores-steer-prefix ()
  "An idle session sends normally; a steer prefix is silently ignored."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((mode 'none)
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--bridge-status-cache 'running))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (setq-local dsh-bridge--prompt-session "s1")
          (insert "hello")
          (cl-letf (((symbol-function 'read-multiple-choice)
                     (lambda (&rest _) (error "should not prompt")))
                    ((symbol-function 'dsh-bridge-send-text)
                     (lambda (_text &optional on-success _attachments m)
                       (setq mode m)
                       (when on-success (funcall on-success "s1"))))
                    ((symbol-function 'dsh-bridge--prompt-exit) #'ignore))
            (dsh-bridge-send-and-exit t)))
      (dsh-bridge-test--kill-prompt-buffer))
    (should (eq mode nil))))

(ert-deftest dsh-bridge-send-and-exit-while-running-option ()
  "A queue/steer option suppresses the busy prompt."
  (should (eq (dsh-bridge-test--busy-send-and-exit nil nil 'queue) 'queue))
  (should (eq (dsh-bridge-test--busy-send-and-exit nil nil 'steer) 'steer)))

(ert-deftest dsh-bridge-send-text-marshals-mode-and-message ()
  "A steered send carries `mode'; a queued or plain send omits it."
  (dolist (case '((steer . "steer") (queue . nil) (nil . nil)))
    (let ((payload nil) (msg nil)
          (dsh-bridge--prompt-history nil)
          (dsh-bridge--session-status nil)
          (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_method _path p)
                   (setq payload p)
                   (list nil "{\"ok\":true,\"sessionId\":\"s1\"}" 200)))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (setq msg (apply #'format fmt args)))))
        (dsh-bridge-test--with-prompt-session "s1"
          (dsh-bridge-send-text "hi" nil nil (car case))))
      (should (equal (alist-get 'mode payload) (cdr case)))
      (should (string-match-p (pcase (car case)
                                ('steer "steering requested")
                                ('queue "queued for after the running turn")
                                (_ "prompt sent"))
                              msg)))))

(ert-deftest dsh-bridge-send-text-yields-to-a-racing-turn-boundary ()
  "A send whose request races the notifier does not clobber the truth.
A fast turn can start and finish before `POST /send' answers; the optimistic
\"running\" mark must then be skipped, or an idle session keeps a stale
running status and the next send prompts."
  (let ((dsh-bridge--prompt-history nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    ;; Control: with no tracker movement during the request, the send marks
    ;; the session running.
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil "{\"ok\":true,\"sessionId\":\"s1\"}" 200)))
              ((symbol-function 'message) #'ignore))
      (dsh-bridge-test--with-prompt-session "s1"
        (dsh-bridge-send-text "one")))
    (should (eq (dsh-bridge--status-state "s1") 'running))
    ;; The racing case: the notifier settles the turn while the request is in
    ;; flight, so its idle is the truth and the stale running mark is skipped.
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (dsh-bridge--status-set "s1" 'idle)
                 (list nil "{\"ok\":true,\"sessionId\":\"s1\"}" 200)))
              ((symbol-function 'message) #'ignore))
      (dsh-bridge-test--with-prompt-session "s1"
        (dsh-bridge-send-text "two")))
    (should (eq (dsh-bridge--status-state "s1") 'idle))))

(ert-deftest dsh-bridge-send-text-steer-records-history ()
  "A steered send is recorded in the prompt history like a plain send."
  (let ((dsh-bridge--prompt-history nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (list nil "{\"ok\":true,\"sessionId\":\"s1\"}" 200)))
              ((symbol-function 'message) #'ignore))
      (dsh-bridge-test--with-prompt-session "s1"
        (dsh-bridge-send-text "hello" nil nil 'steer)))
    (should (equal (cdr (assoc "s1" dsh-bridge--prompt-history))
                   (list "hello")))))

(ert-deftest dsh-bridge-send-exit-pops-view ()
  "The send-and-exit success branch shows the output buffer in turn-following
state (rather than burying): the user lands on the live view after sending.
The just-sent prompt has not committed any content yet, so the view is erased
to the `(running...)' placeholder and remembers the pre-send (previous
newest) turn, so only a genuinely newer turn's content replaces it."
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name))
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (setq-local dsh-bridge--prompt-session "s1")
    (let ((shown nil)
	  (dsh-bridge-view-buffer-policy 'single)
          (dsh-bridge--turns-cache nil)
          (dsh-bridge--session-status nil))
      (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) (setq shown t)))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns (list (dsh-bridge-test--view-turn
                                                       2 1000
                                                       (list (dsh-bridge-test--view-segment "latest"))
                                                       2000))))))))
        (dsh-bridge--prompt-exit "s1"))
      (should shown)
      (with-current-buffer (get-buffer dsh-bridge-view-buffer-name)
        (should (equal dsh-bridge--view-content-session "s1"))
        (should (eq dsh-bridge--view-follow t))
        (should (eq dsh-bridge--view-waiting t))
        (should (equal dsh-bridge--view-turn 3))
        (should (equal (buffer-string) dsh-bridge--view-running-placeholder)))))
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-send-exit-shows-already-running-turn ()
  "When the session was already running at send time (a queued second send),
prompt-exit shows the open turn live instead of erasing to the placeholder:
its committed content is what the user should be watching."
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name))
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (setq-local dsh-bridge--prompt-session "s1")
    (let* ((running (dsh-bridge-test--view-turn
                     2 1000
                     (list (dsh-bridge-test--view-segment "streaming"))))
           (shown nil)
           (dsh-bridge--turns-cache nil)
           (dsh-bridge-view-buffer-policy 'single)
           (dsh-bridge--session-status nil))
      (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) (setq shown t)))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns (list running)))))))
        (dsh-bridge--prompt-exit "s1"))
      (should shown)
      (with-current-buffer (get-buffer dsh-bridge-view-buffer-name)
        (should (equal dsh-bridge--view-content-session "s1"))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-waiting))
        (should (equal dsh-bridge--view-turn 2))
        (should (equal (buffer-string)
                       (dsh-bridge-test--view-turn-render running))))))
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-send-exit-shows-turn-finished-during-send ()
  "A turn that commits (or finishes) while the blocking send is on the wire is
shown rather than hidden behind a `(running...)' placeholder the waiting gate
could never replace.  `--after-prompt-view' recognizes it as this send's turn
by its `startedAt'."
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name))
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (setq-local dsh-bridge--prompt-session "s1")
    (let* ((sent-at 5000)
           (finished (dsh-bridge-test--view-turn
                      2 5001
                      (list (dsh-bridge-test--view-segment "done"))
                      5002))
           (shown nil)
           (dsh-bridge--turns-cache nil)
           (dsh-bridge-view-buffer-policy 'single)
           (dsh-bridge--session-status nil))
      (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) (setq shown t)))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns (list finished)))))))
        (dsh-bridge--prompt-exit "s1" nil sent-at))
      (should shown)
      (with-current-buffer (get-buffer dsh-bridge-view-buffer-name)
        (should (equal dsh-bridge--view-content-session "s1"))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-waiting))
        (should (equal dsh-bridge--view-turn 2))
        (should (equal (buffer-string)
                       (dsh-bridge-test--view-turn-render finished "s1")))
        (should (equal (point) (point-max))))))
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-send-exit-waits-when-newest-turn-precedes-send ()
  "A completed turn that began before the send is the pre-send turn: the view
still gets the `(running...)' placeholder, and only a strictly newer turn may
replace it (the regression guard for the fix above)."
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name))
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (setq-local dsh-bridge--prompt-session "s1")
    (let* ((sent-at 5000)
           (previous (dsh-bridge-test--view-turn
                      2 1000
                      (list (dsh-bridge-test--view-segment "latest"))
                      2000))
           (shown nil)
           (dsh-bridge--turns-cache nil)
           (dsh-bridge-view-buffer-policy 'single)
           (dsh-bridge--session-status nil))
      (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) (setq shown t)))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns (list previous)))))))
        (dsh-bridge--prompt-exit "s1" nil sent-at))
      (should shown)
      (with-current-buffer (get-buffer dsh-bridge-view-buffer-name)
        (should (eq dsh-bridge--view-follow t))
        (should (eq dsh-bridge--view-waiting t))
        (should (equal dsh-bridge--view-turn 3))
        (should (equal (buffer-string) dsh-bridge--view-running-placeholder)))))
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-send-exit-replays-a-replies-changed-race ()
  "A `replies-changed' frame can arrive while the blocking send is on the wire,
before the view and its turns-cache entry exist; the deferred refresh then
drops the frame.  `--after-prompt-view' leaves the waiting placeholder and
replays one refresh, so a turn parked on a question does not strand the reply
it announced.  A view that already holds content needs no replay."
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name))
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (setq-local dsh-bridge--prompt-session "s1")
    (let* ((sent-at 5000)
           (dsh-bridge--turns-cache nil)
           (dsh-bridge-view-buffer-policy 'single)
           (dsh-bridge--turns-changed-timers nil)
           (dsh-bridge--session-status nil)
           (replayed nil))
      (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns nil)
                                   (cons 'running t)
                                   (cons 'epoch 0)))))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest args) (apply fn args)))
                ((symbol-function 'dsh-bridge--turns-changed)
                 (lambda (id) (push id replayed))))
        (dsh-bridge--prompt-exit "s1" nil sent-at))
      (with-current-buffer (get-buffer dsh-bridge-view-buffer-name)
        (should (eq dsh-bridge--view-waiting t)))
      (should (equal replayed '("s1"))))
    ;; A response that already carries the turn fills it; no replay is due.
    (let* ((sent-at 5000)
           (finished (dsh-bridge-test--view-turn
                      1 5001 (list (dsh-bridge-test--view-segment "done")) 5002))
           (dsh-bridge--turns-cache nil)
           (dsh-bridge-view-buffer-policy 'single)
           (dsh-bridge--turns-changed-timers nil)
           (dsh-bridge--session-status nil)
           (replayed nil))
      (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_m _p _pl)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns (list finished))
                                   (cons 'running nil)
                                   (cons 'epoch 0)))))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest args) (apply fn args)))
                ((symbol-function 'dsh-bridge--turns-changed)
                 (lambda (id) (push id replayed))))
        (dsh-bridge--prompt-exit "s1" nil sent-at))
      (with-current-buffer (get-buffer dsh-bridge-view-buffer-name)
        (should-not dsh-bridge--view-waiting))
      (should-not replayed)))
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-send-and-exit-passes-send-instant ()
  "The success callback carries the send instant to `--prompt-exit', so
`--after-prompt-view' can tell this send's turn from the pre-send one."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((captured 'unset)
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--prompt-session "s1"))
    (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
      (dsh-bridge-prompt-mode)
      (insert "hello")
      (cl-letf (((symbol-function 'dsh-bridge-send-text)
                 (lambda (_text &optional on-success _attachments _mode)
                   (when on-success (funcall on-success "s1"))))
                ((symbol-function 'dsh-bridge--prompt-exit)
                 (lambda (&rest args) (setq captured args))))
        (dsh-bridge-send-and-exit))
      (should (equal (car captured) "s1"))
      (should (integerp (nth 2 captured)))
      (should (> (nth 2 captured) 0)))
    (dsh-bridge-test--kill-prompt-buffer)))

(defun dsh-bridge-test--prompt-exit-two-windows (steal hint)
  "Set up a prompt window below a view window and run `dsh-bridge--prompt-exit'.
STEAL, when non-nil, makes the stubbed `dsh-bridge--after-prompt-view' pop to
the view before returning, simulating a process filter (an outbox push) that
moves window selection during the synchronous send.  HINT, when non-nil, passes
the invoking window to `dsh-bridge--prompt-exit'; otherwise it is omitted so
the prompt's window must be found by buffer.  Returns the prompt buffer and the
view buffer; the caller must unwind the window configuration."
  (let ((view (get-buffer-create dsh-bridge-view-buffer-name))
        (prompt (get-buffer-create dsh-bridge-prompt-buffer-name))
        w1 w2)
    (with-current-buffer view
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1"))
    (with-current-buffer prompt
      (dsh-bridge-prompt-mode))
    (delete-other-windows)
    (setq w1 (selected-window))
    (set-window-buffer w1 view)
    (setq w2 (split-window w1 nil 'below))
    (set-window-buffer w2 prompt)
    (select-window w2)
    (cl-letf (((symbol-function 'dsh-bridge--after-prompt-view)
               (lambda (_id &optional _sent-at)
                 (when steal
                   ;; Mimic a process filter popping the view during the
                   ;; fetch: window selection moves, but the current buffer
                   ;; is restored around the filter call.
                   (save-current-buffer (pop-to-buffer view)))
                 view)))
      (with-current-buffer prompt
        (if hint
            (dsh-bridge--prompt-exit "s1" w2)
          (dsh-bridge--prompt-exit "s1"))))
    (list prompt view)))

(defun dsh-bridge-test--assert-prompt-window-quit (steal hint)
  "Run the two-window prompt-exit scenario and assert the prompt window is gone."
  (let ((config (current-window-configuration)))
    (unwind-protect
        (let ((pair (dsh-bridge-test--prompt-exit-two-windows steal hint)))
          (should-not (get-buffer-window (nth 0 pair)))
          (should (eq (window-buffer) (nth 1 pair))))
      (set-window-configuration config)
      (dolist (b (list dsh-bridge-view-buffer-name
                       dsh-bridge-prompt-buffer-name))
        (when (buffer-live-p (get-buffer b)) (kill-buffer b))))))

(ert-deftest dsh-bridge-prompt-exit-quits-prompt-window-when-selection-moves ()
  "C-c C-c removes the prompt window even when window selection moves to the
DSH-View while the synchronous send runs (e.g. an outbox push pops the view).
The prompt window is identified by buffer, so the stale-selection check that
used to strand it on screen no longer applies."
  (dsh-bridge-test--assert-prompt-window-quit t t))

(ert-deftest dsh-bridge-prompt-exit-finds-prompt-window-without-hint ()
  "Without the invoking-window hint, `dsh-bridge--prompt-exit' still finds the
prompt's window by buffer when selection has moved away."
  (dsh-bridge-test--assert-prompt-window-quit t nil))

(ert-deftest dsh-bridge-prompt-exit-quits-prompt-window-without-steal ()
  "The normal case still quits the prompt's window when the view is already
shown and selection never moves."
  (dsh-bridge-test--assert-prompt-window-quit nil t))

(ert-deftest dsh-bridge-send-and-exit-captures-window-before-send ()
  "The invoking window is captured before the synchronous POST, so window
selection moving during the send cannot strand the prompt on screen."
  (let ((config (current-window-configuration))
        (view (get-buffer-create dsh-bridge-view-buffer-name))
        (prompt (get-buffer-create dsh-bridge-prompt-buffer-name))
        (dsh-bridge-pinned-target nil)
        (dsh-bridge--last-resolved-active nil)
        (dsh-bridge--last-sent nil)
        (dsh-bridge-prompt-resend-confirm nil)
        w1 w2)
    (unwind-protect
        (progn
          (with-current-buffer view
            (dsh-bridge-view-mode)
            (setq-local dsh-bridge--view-content-session "s1"))
          (with-current-buffer prompt
            (dsh-bridge-prompt-mode)
            (insert "hi")
            (setq-local dsh-bridge--prompt-session "s1"))
          (delete-other-windows)
          (setq w1 (selected-window))
          (set-window-buffer w1 view)
          (setq w2 (split-window w1 nil 'below))
          (set-window-buffer w2 prompt)
          (select-window w2)
          (cl-letf (((symbol-function 'dsh-bridge--http)
                     (lambda (_method _path _payload)
                       ;; Steal selection during the POST, then answer.
                       (save-current-buffer (pop-to-buffer view))
                       (list nil "{\"sessionId\":\"s1\"}" 200)))
                    ((symbol-function 'dsh-bridge--after-prompt-view)
                     (lambda (_id &optional _sent-at) view)))
            (with-current-buffer prompt
              (dsh-bridge-send-and-exit)))
          (should-not (get-buffer-window prompt))
          (should (eq (window-buffer) view)))
      (set-window-configuration config)
      (dolist (b (list dsh-bridge-view-buffer-name
                       dsh-bridge-prompt-buffer-name))
        (when (buffer-live-p (get-buffer b)) (kill-buffer b))))))

(ert-deftest dsh-bridge-exit-to-view-same-window ()
  "With no window showing the view, the exit replaces the old buffer in the
selected window (no split) and leaves point at the view's end, so following
replies splice in above it."
  (let ((config (current-window-configuration))
        (view (get-buffer-create dsh-bridge-view-buffer-name))
        (old (get-buffer-create "*dsh-bridge-exit-old*")))
    (unwind-protect
        (progn
          (with-current-buffer view
            (insert "shown reply")
            (dsh-bridge-view-mode))
          (with-current-buffer old
            (insert "old action buffer"))
          (delete-other-windows)
          (set-window-buffer (selected-window) old)
          (set-buffer old)
          (dsh-bridge--exit-to-view view)
          (should (eq (window-buffer) view))
          (should (= (length (window-list)) 1))
          (should-not (get-buffer-window old))
          (should (equal (point) (point-max))))
      (set-window-configuration config)
      (dolist (b (list view old))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest dsh-bridge-exit-to-view-reuses-and-quits ()
  "With the view already shown in another window, that window is selected and
the window the action came from is quit, so the old buffer does not linger."
  (let ((config (current-window-configuration))
        (view (get-buffer-create dsh-bridge-view-buffer-name))
        (old (get-buffer-create "*dsh-bridge-exit-old*"))
        w1 w2)
    (unwind-protect
        (progn
          (with-current-buffer view
            (insert "shown reply")
            (dsh-bridge-view-mode))
          (with-current-buffer old
            (insert "old action buffer"))
          (delete-other-windows)
          (setq w1 (selected-window))
          (set-window-buffer w1 view)
          (setq w2 (split-window w1 nil 'below))
          (set-window-buffer w2 old)
          (select-window w2)
          (with-current-buffer old
            (dsh-bridge--exit-to-view view w2))
          (should (eq (window-buffer) view))
          (should-not (get-buffer-window old)))
      (set-window-configuration config)
      (dolist (b (list view old))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest dsh-bridge-view-waiting-state ()
  "The waiting state shows the `(running...)' placeholder, holds the awaited
turn number in `dsh-bridge--view-turn' (a number with no record yet, so
lookups by it miss and commands acting on the shown turn stay inert), reads
`(latest/n)' off the cached turn list, and is ended by a content fill.  The
acceptance gate is a per-buffer decision, not a helper: it is covered at the
caller level by `dsh-bridge-view-follow-refill-waiting-gate' and
`dsh-bridge-turn-complete-refetch-waiting-newer'."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--turns-cache (dsh-bridge-test--view-cache
                                  (list (dsh-bridge-test--view-turn 2 1000 nil 2000)))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2)
      ;; The placeholder is propertized furniture.
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder))
      (should (text-property-any (point-min) (point-max)
                                 'face 'dsh-bridge-view-marker-face))
      (should (eq dsh-bridge--view-waiting t))
      (should (equal dsh-bridge--view-turn 3))
      (should (eq dsh-bridge--view-follow t))
      ;; The awaited turn has no record yet: a lookup by its number misses,
      ;; which is what keeps fork/copy inert during the placeholder (M-p still
      ;; walks back to the newest cached turn, and M-n returns here; see
      ;; `dsh-bridge-view-turn-navigation-waiting').
      (should-not (dsh-bridge--view-turn-index
                   (dsh-bridge--turns-cache-turns "s1")))
      ;; The placeholder follows the live tail, so it reads `(latest/n)' off
      ;; the cached list; the awaited turn is not counted until its first
      ;; reply folds in.
      (should (equal (dsh-bridge--view-turn-position) " (latest/1)"))
      (should (string-match-p " (latest/1)" (dsh-bridge--view-header-line))))
    ;; A fresh session (nothing was showing) records the fresh marker, which
    ;; a content fill then ends.
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" nil)
      (should (eq dsh-bridge--view-waiting t))
      (should (equal dsh-bridge--view-turn 1))
      (dsh-bridge--view-fill "s1" nil nil t)
      (should (null dsh-bridge--view-waiting)))))

(ert-deftest dsh-bridge-view-waiting-awaiting-note ()
  "A waiting view with a pending ask-user question shows the awaiting note
instead of the `(running...)' placeholder: the fresh turn may ask before it
commits any text.  Resolving the question restores the placeholder."
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--pending-questions
         (dsh-bridge-test--pending-ask "s1" "Approve this plan?")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2)
      (should (string-match-p "Awaiting response: press a" (buffer-string)))
      (should-not (string-match-p "(running\\.\\.\\.)" (buffer-string)))
      (should (text-property-any (point-min) (point-max)
                                 'face 'dsh-bridge-view-awaiting-face)))
    ;; No pending question: back to the plain placeholder.
    (let ((dsh-bridge--pending-questions nil))
      (dsh-bridge--view-await-refresh "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (string-match-p "(running\\.\\.\\.)" (buffer-string)))
      (should-not (string-match-p "Awaiting response:" (buffer-string)))))
  (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
    (kill-buffer dsh-bridge-view-buffer-name)))

;;; Prompt-buffer model selection and context occupancy

(ert-deftest dsh-bridge-prompt-model-label ()
  "The model segment reads the catalog display name, with fallbacks."
  (let ((dsh-bridge--session-models
         '(("s1" (current . ((provider . "p") (model . "m")))
            (groups . (((id . "p") (name . "P")
                        (models . (((id . "m") (name . "Model M")))))))))))
    (should (equal (dsh-bridge--prompt-model-label "s1") "Model M")))
  (let ((dsh-bridge--session-models
         '(("s1" (current . ((provider . "p") (model . "x")))
            (groups . (((id . "p") (name . "P") (models . (((id . "m") (name . "M")))))))))))
    (should (equal (dsh-bridge--prompt-model-label "s1") "x")))
  (let ((dsh-bridge--session-models nil))
    (should (null (dsh-bridge--prompt-model-label "s1")))))

(ert-deftest dsh-bridge-prompt-context-label ()
  "The context segment applies the DSH percent formula, clamps, and rounds."
  (let ((dsh-bridge--session-context '(("s1" . (45000 . 100000)))))
    (should (equal (dsh-bridge--context-label "s1") "45%")))
  (let ((dsh-bridge--session-context '(("s1" . (150000 . 100000)))))
    (should (equal (dsh-bridge--context-label "s1") "100%")))
  (let ((dsh-bridge--session-context '(("s1" . (1 . 3)))))
    (should (equal (dsh-bridge--context-label "s1") "33%")))
  (let ((dsh-bridge--session-context nil))
    (should (null (dsh-bridge--context-label "s1")))))

(ert-deftest dsh-bridge-prompt-header-model-context ()
  "The header appends model and context segments when cached, and omits them
when the caches are empty."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-models
         '(("s1" (current . ((provider . "p") (model . "m")))
            (groups . (((id . "p") (name . "P")
                        (models . (((id . "m") (name . "Model M"))))))))))
        (dsh-bridge--session-context '(("s1" . (45000 . 100000)))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      ;; The session binding carries the session explicitly, so the segments
      ;; describe a session this send will really hit.
      (setq-local dsh-bridge--prompt-session "s1")
      (let ((header (dsh-bridge--prompt-header-line)))
        (should (string-match-p "Model M" header))
        ;; `header-line-format' interprets `%' constructs even in `:eval'
        ;; results, so the header string must carry the escaped form.
        (should (string-match-p (regexp-quote "45%%") header)))))
  (let ((dsh-bridge--session-models nil)
        (dsh-bridge--session-context nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should-not (string-match-p " · " (dsh-bridge--prompt-header-line))))))

(ert-deftest dsh-bridge-prompt-header-workspace ()
  "The prompt header shows the workspace of the session it names."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (workspace . "myproj") (live . t))))
        (dsh-bridge--session-models nil)
        (dsh-bridge--session-context nil)
        (dsh-bridge--last-sent nil)
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should (string-match-p "T · myproj" (dsh-bridge--prompt-header-line))))
    ;; A predicted session's qualifier stays adjacent to its name, before the
    ;; workspace.
    (let ((dsh-bridge--prompt-session nil)
          (dsh-bridge--last-resolved-active '("s1" . "T")))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (should (string-match-p "T (last active) · myproj"
                                (dsh-bridge--prompt-header-line)))))))

(ert-deftest dsh-bridge-select-model-catalog-flattening ()
  "The catalog offers provider/model candidates in group then catalog order.
A group or model whose id is missing or empty contributes nothing, rather
than becoming an unusable candidate."
  (let ((table nil)
        (dsh-bridge-pinned-target "s1"))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-models)
               (lambda (&rest _)
                 '((current . ((provider . "p1") (model . "m1")))
                   (groups . (((id . "p1")
                               (models . (((id . "m1") (name . "M1"))
                                          ((name . "No id")))))
                              ((name . "No provider id")
                               (models . (((id . "m3")))))
                              ((id . "")
                               (models . (((id . "m4")))))
                              ((id . "p2")
                               (models . (((id . "m5") (name . "M5"))))))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _)
                 (setq table collection)
                 "p1/m1"))
              ((symbol-function 'dsh-bridge--select-model-apply)
               (lambda (&rest _) nil)))
      (dsh-bridge-select-model))
    ;; All candidates, in group then catalog order; the unusable ids are gone.
    (should (equal (funcall table "" nil t) '("p1/m1" "p2/m5")))))

(ert-deftest dsh-bridge-fetch-models-cache ()
  "fetch-models caches per session and force-refreshes."
  (let ((dsh-bridge--session-models nil) (calls 0))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (method path _payload)
                 (setq calls (1+ calls))
                 (should (equal method "GET"))
                 (should (equal path "/models?sessionId=s1"))
                 (cons 200 '((current . ((provider . "p") (model . "m")))
                             (groups . nil))))))
      (dsh-bridge--fetch-models "s1")
      (dsh-bridge--fetch-models "s1")
      (should (= calls 1))
      (dsh-bridge--fetch-models "s1" t)
      (should (= calls 2)))))

(ert-deftest dsh-bridge-select-model-annotation-separated ()
  "Model completion annotations are separated from the candidate by a space,
and a model with no display name gets no annotation."
  (let ((annotation nil)
        (dsh-bridge-pinned-target "s1"))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-models)
               (lambda (&rest _)
                 '((current . ((provider . "p1") (model . "m1")))
                   (groups . (((id . "p1")
                               (models . (((id . "m1") (name . "M1"))
                                          ((id . "m2"))))))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (setq annotation
                       (completion-metadata-get (funcall table "" nil 'metadata)
                                                'annotation-function))
                 "p1/m1"))
              ((symbol-function 'dsh-bridge--select-model-apply)
               (lambda (&rest _) t)))
      (dsh-bridge-select-model))
    (should annotation)
    (should (equal (funcall annotation "p1/m1") " M1"))
    (should (null (funcall annotation "p1/m2")))))

(ert-deftest dsh-bridge-select-model-no-session-errors ()
  "Changing state refuses to guess a last-active session.
With no buffer binding and no pinned target, the command must error rather
than post the change to whatever the advisory caches name."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--last-resolved-active '("s1" . "T"))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (should-error (dsh-bridge-select-model) :type 'user-error))))

(ert-deftest dsh-bridge-select-model-unknown-key-refuses ()
  "A chosen key with no catalog entry refuses instead of posting an empty
provider/model pair.  The reachable shape is a session whose current model is
absent from the catalog (its provider failed to enumerate): pressing RET takes
the prompt's default, which `completing-read' returns unchecked."
  (let ((dsh-bridge-pinned-target "s1")
        (posted nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-models)
               (lambda (&rest _)
                 '((current . ((provider . "p1") (model . "m9")))
                   (groups . (((id . "p1")
                               (models . (((id . "m1") (name . "M1"))))))))))
              ;; RET on the prompt's default: returned even though the
              ;; completion table never offered it.
              ((symbol-function 'completing-read)
               (lambda (_prompt _collection &rest args) (nth 4 args)))
              ((symbol-function 'dsh-bridge--select-model-apply)
               (lambda (&rest _) (setq posted t))))
      (should-error (dsh-bridge-select-model) :type 'user-error))
    (should-not posted)))

(ert-deftest dsh-bridge-select-model-empty-choice-aborts ()
  "RET on a model prompt with no default selects nothing and posts nothing.
With no current selection the prompt's DEFAULT is nil, and `completing-read'
lets the null string exit."
  (let ((dsh-bridge-pinned-target "s1")
        (posted nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-models)
               (lambda (&rest _)
                 '((current . nil)
                   (groups . (((id . "p1")
                               (models . (((id . "m1") (name . "M1"))))))))))
              ((symbol-function 'completing-read) (lambda (&rest _) ""))
              ((symbol-function 'dsh-bridge--select-model-apply)
               (lambda (&rest _) (setq posted t))))
      (dsh-bridge-select-model))
    (should-not posted)))

(ert-deftest dsh-bridge-select-model-apply-posts-and-refetches ()
  "A successful switch POSTs provider/model — plus `reasoningEffort' when
set — drops the session's cached catalog, force-refetches it, and echoes the
selection."
  (let ((dsh-bridge--session-models '(("s1" . ((stale . t)))))
        (posted nil)
        (refetched nil)
        (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (should (equal method "POST"))
                 (should (equal path "/model"))
                 (setq posted payload)
                 (cons 200 '((ok . t)))))
              ((symbol-function 'dsh-bridge--fetch-models)
               (lambda (id force) (push (list id force) refetched)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (dsh-bridge--select-model-apply "s1" "p1" "m1" "high")
      (should (equal posted '((sessionId . "s1") (provider . "p1")
                              (model . "m1") (reasoningEffort . "high"))))
      ;; The stale entry was dropped and a forced refetch was kicked off.
      (should-not (assoc "s1" dsh-bridge--session-models))
      (should (equal refetched '(("s1" t))))
      (should (string-match-p "model p1/m1 (high)" msg))
      ;; Without an effort, no reasoningEffort key and a plainer echo.
      (setq posted nil msg nil)
      (dsh-bridge--select-model-apply "s1" "p1" "m2" nil)
      (should-not (assq 'reasoningEffort posted))
      (should (equal msg "dsh-bridge: model p1/m2")))))

(ert-deftest dsh-bridge-select-model-apply-error-echoes ()
  "A failed switch echoes the host's error (or the bare HTTP status) and
leaves the cached catalog alone: no forced refetch runs."
  (let ((dsh-bridge--session-models '(("s1" . ((cached . t)))))
        (refetched nil)
        (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 400 '((error . "no such model")))))
              ((symbol-function 'dsh-bridge--fetch-models)
               (lambda (&rest _) (setq refetched t)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (dsh-bridge--select-model-apply "s1" "p1" "m9" nil)
      (should (equal msg "dsh-bridge: no such model"))
      (should-not refetched)
      (should (assoc "s1" dsh-bridge--session-models)))
    ;; An error body without an `error' field falls back to the status.
    (setq msg nil)
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 500 nil)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (dsh-bridge--select-model-apply "s1" "p1" "m9" nil)
      (should (equal msg "dsh-bridge: HTTP 500")))))

(ert-deftest dsh-bridge-select-model-effort-default-preselection ()
  "For a reasoning model, the effort prompt offers level names and preselects
the catalog's `defaultEffort' by name — never the session's current effort,
which belongs to the model in force and does not carry over.  The chosen name
maps back to its id for the apply call."
  (let ((dsh-bridge-pinned-target "s1")
        (data nil)
        (reads nil)
        (applied nil))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-models)
               (lambda (&rest _) data))
              ((symbol-function 'completing-read)
               (lambda (prompt collection &rest args)
                 (push (list prompt (nth 4 args) collection) reads)
                 (nth 4 args)))
              ((symbol-function 'dsh-bridge--select-model-apply)
               (lambda (session provider model effort)
                 (setq applied (list session provider model effort))
                 nil)))
      ;; A session effort of "low" is ignored: the model's default wins.
      (setq data '((current . ((provider . "p1") (model . "m1")
                               (reasoningEffort . "low")))
                   (groups . (((id . "p1")
                               (models . (((id . "m1")
                                           (reasoning
                                            . ((defaultEffort . "medium")
                                               (efforts . (((id . "low") (name . "Low"))
                                                           ((id . "medium") (name . "Medium"))
                                                           ((id . "high") (name . "High"))))))))))))))
      (dsh-bridge-select-model)
      (let ((calls (nreverse reads)))
        ;; Model first (defaulted to the current key), then the effort level.
        (should (equal (nth 1 (car calls)) "p1/m1"))
        (should (equal (nth 1 (cadr calls)) "Medium"))
        (should (equal (nth 2 (cadr calls)) '("Low" "Medium" "High"))))
      (should (equal applied '("s1" "p1" "m1" "medium")))
      ;; With no current effort at all, the same catalog default is read.
      (setq reads nil
            applied nil
            data '((current . ((provider . "p1") (model . "m1")))
                   (groups . (((id . "p1")
                               (models . (((id . "m1")
                                           (reasoning
                                            . ((defaultEffort . "medium")
                                               (efforts . (((id . "low") (name . "Low"))
                                                           ((id . "medium") (name . "Medium"))
                                                           ((id . "high") (name . "High"))))))))))))))
      (dsh-bridge-select-model)
      (should (equal (nth 1 (cadr (nreverse reads))) "Medium"))
      (should (equal applied '("s1" "p1" "m1" "medium"))))))

(ert-deftest dsh-bridge-fetch-context ()
  "fetch-context seeds the cache once and skips when cached."
  (let ((dsh-bridge--session-context nil) (calls 0))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (setq calls (1+ calls))
                 (cons 200 '((usedTokens . 45) (contextWindow . 100000))))))
      (should (equal (dsh-bridge--fetch-context "s1") (cons 45 100000)))
      (dsh-bridge--fetch-context "s1")
      (should (= calls 1)))))

(ert-deftest dsh-bridge-notification-context ()
  "A context SSE frame folds into the session-context cache."
  (let ((dsh-bridge--session-context nil))
    (dsh-bridge--notification-handle-events
     '(((kind . "context") (sessionId . "s1") (usedTokens . 45) (contextWindow . 100000))))
    (should (equal (assoc "s1" dsh-bridge--session-context) '("s1" 45 . 100000)))))

(ert-deftest dsh-bridge-plan-goal-refresh-read-through ()
  "The read-through seed reads /session once and caches both sections.
A cold report can fold a whole persisted log, so the refresh binds the
request timeout to the longer describe timeout."
  (let ((dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil)
        (calls 0)
        (seen-timeout nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (setq calls (1+ calls)
                       seen-timeout dsh-bridge-timeout)
                 (should (string-match-p "sessionId=s1" path))
                 (cons 200 '((plan . ((active . t) (pending . nil)))
                             (goal . ((goal . ((id . "g") (revision . 1)
                                               (objective . "ship") (phase . "active")
                                               (maxGoalRounds . 5)))
                                      (roundsStarted . 0) (createdAt . 1) (updatedAt . 2)
                                      (activation . "armed"))))))))
      (dsh-bridge--plan-goal-refresh "s1" t)
      (let ((plan (cdr (assoc "s1" dsh-bridge--session-plan)))
            (goal (cdr (assoc "s1" dsh-bridge--session-goal))))
        (should (eq (alist-get 'active plan) t))
        (should (assoc 'pending plan))
        (should (equal (alist-get 'activation goal) "armed")))
      ;; Read-through: a second seed makes no request.
      (dsh-bridge--plan-goal-refresh "s1" t)
      (should (= calls 1))
      (should (= seen-timeout dsh-bridge-describe-timeout))
      ;; The accessor hands back the cache's own section: a fresh read
      ;; follows, and the nested `goal' member is the snapshot with the
      ;; `activation' beside it — not inside it.
      (let ((goal (dsh-bridge--session-goal "s1")))
        (should (equal (alist-get 'activation goal) "armed"))
        (should (equal (alist-get 'objective (alist-get 'goal goal)) "ship")))
      ;; A fresh plan read lands in the cache the toggle command inlines.
      (dsh-bridge--plan-goal-refresh "s1" nil t)
      (should (eq (alist-get 'active (cdr (assoc "s1" dsh-bridge--session-plan))) t))
      (should (= calls 3)))))

(ert-deftest dsh-bridge-plan-goal-store-seeds-context ()
  "A /session report seeds context occupancy when the cache is empty.
An existing SSE value is never overwritten, and an incomplete context
section leaves the cache absent."
  (let ((dsh-bridge--session-context nil)
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil))
    (dsh-bridge--plan-goal-store
     "s1"
     '((context . ((pressureTokens . 45)
                   (projectedTokens . 60)
                   (contextWindow . 100000)))))
    (should (equal (assoc "s1" dsh-bridge--session-context)
                   '("s1" 60 . 100000))))
  ;; A cached value wins over a report that was fetched while a newer
  ;; context frame was handled.
  (let ((dsh-bridge--session-context '(("s1" . (50 . 100000))))
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil))
    (dsh-bridge--plan-goal-store
     "s1"
     '((context . ((pressureTokens . 45)
                   (contextWindow . 100000)))))
    (should (equal (assoc "s1" dsh-bridge--session-context)
                   '("s1" 50 . 100000))))
  ;; Without a window there is nothing to display; leave the cache absent.
  (let ((dsh-bridge--session-context nil)
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil))
    (dsh-bridge--plan-goal-store
     "s1"
     '((context . ((pressureTokens . 45)))))
    (should-not (assoc "s1" dsh-bridge--session-context))))

(ert-deftest dsh-bridge-plan-goal-refresh-failure-signal ()
  "A failed read signals only where the caller asked it to.
A read-through seed must stay silent (a menu evaluation may never error),
while a caller that refuses to act on stale state must hear about the
failure instead of mistaking it for an absent section."
  (let ((dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 500 nil))))
      ;; The seed leaves both caches unseeded, without erroring.
      (dsh-bridge--plan-goal-refresh "s1" t)
      (should-not (assoc "s1" dsh-bridge--session-plan))
      (should-not (assoc "s1" dsh-bridge--session-goal))
      (should-error (dsh-bridge--plan-goal-refresh "s1" nil t) :type 'user-error)
      (should-error (dsh-bridge--session-goal "s1") :type 'user-error))))

(ert-deftest dsh-bridge-notification-plan ()
  "A plan SSE frame replaces the session-plan cache."
  (let ((dsh-bridge--session-plan nil))
    (dsh-bridge--notification-handle-events
     '(((kind . "plan") (sessionId . "s1") (plan . ((active . t) (pending . :false))))))
    (should (equal (assoc "s1" dsh-bridge--session-plan)
                   '("s1" (active . t) (pending . :false))))))

(ert-deftest dsh-bridge-notification-goal-and-activation ()
  "A goal frame seeds the cache; an activation frame updates one slot.
A stale activation frame, or a durable frame lacking activation, must
not clobber the known activation for the same goal."
  (let ((dsh-bridge--session-goal nil)
        (goal-section '((goal . ((id . "g1") (revision . 2) (objective . "ship")
                                 (phase . "active") (maxGoalRounds . 9)))
                        (roundsStarted . 1) (createdAt . 10) (updatedAt . 20))))
    (dsh-bridge--notification-handle-events
     (list (list (cons 'kind "goal") (cons 'sessionId "s1") (cons 'goal goal-section))))
    (should (null (alist-get 'activation (cdr (assoc "s1" dsh-bridge--session-goal)))))
    (dsh-bridge--notification-handle-events
     '(((kind . "goal-activation") (sessionId . "s1") (activation . "armed")
        (goalId . "g1") (revision . 2))))
    (should (equal (alist-get 'activation (cdr (assoc "s1" dsh-bridge--session-goal)))
                   "armed"))
    ;; A stale revision is ignored.
    (dsh-bridge--notification-handle-events
     '(((kind . "goal-activation") (sessionId . "s1") (activation . "disarmed")
        (goalId . "g1") (revision . 99))))
    (should (equal (alist-get 'activation (cdr (assoc "s1" dsh-bridge--session-goal)))
                   "armed"))
    ;; A durable frame without activation preserves the known one.
    (dsh-bridge--notification-handle-events
     (list (list (cons 'kind "goal") (cons 'sessionId "s1") (cons 'goal goal-section))))
    (should (equal (alist-get 'activation (cdr (assoc "s1" dsh-bridge--session-goal)))
                   "armed"))
    ;; A cleared goal arrives as the SSE decoder's :null and normalizes
    ;; to a nil entry, matching the report path's representation.
    (dsh-bridge--notification-handle-events
     '(((kind . "goal") (sessionId . "s1") (goal . :null))))
    (should (assoc "s1" dsh-bridge--session-goal))
    (should (null (cdr (assoc "s1" dsh-bridge--session-goal))))))

(ert-deftest dsh-bridge-view-header-plan-cell ()
  "The view header renders the plan cell from the cached plan section."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-goal nil))
    (dolist (case '(("active" ((active . t)) "plan")
                    ("queued on" ((active . nil) (pending . t)) "plan (queued on)")
                    ("queued off :false" ((active . t) (pending . :false)) "plan (queued off)")
                    ("queued off nil" ((active . t) (pending . nil)) "plan (queued off)")
                    ("change queued" ((active . t) (queued . t)) "plan (change queued)")
                    ("inactive" ((active . nil)) nil)
                    ("missing" nil nil)))
      (let ((dsh-bridge--session-plan (list (cons "s1" (cadr case)))))
        (with-temp-buffer
          (dsh-bridge-view-mode)
          (setq-local dsh-bridge--view-content-session "s1")
          (let ((header (dsh-bridge--view-header-line)))
            (if (nth 2 case)
                (should (string-match-p (regexp-quote (nth 2 case)) header))
              (should-not (string-match-p "plan" header)))))))))

(ert-deftest dsh-bridge-view-header-goal-cell ()
  "The view header renders the goal cell and hides complete/absent goals."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-plan nil))
    (let ((dsh-bridge--session-goal
           (list (cons "s1" '((goal . ((id . "g1") (revision . 1)
                                      (objective . "fix the build")
                                      (phase . "active") (maxGoalRounds . 9)))
                              (roundsStarted . 0) (createdAt . 1) (updatedAt . 2)
                              (activation . "disarmed"))))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should (string-match-p (regexp-quote "active: fix the build (disarmed)")
                                (dsh-bridge--view-header-line)))))
    (let ((dsh-bridge--session-goal
           (list (cons "s1" '((goal . ((id . "g2") (revision . 2)
                                      (objective . "done")
                                      (phase . "complete") (maxGoalRounds . 9)))
                              (roundsStarted . 9) (createdAt . 1) (updatedAt . 2))))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-not (string-match-p "complete:" (dsh-bridge--view-header-line)))))))

(ert-deftest dsh-bridge-prompt-header-plan-goal ()
  "The prompt header appends the plan and goal cells when cached."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-models nil)
        (dsh-bridge--session-context nil)
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-plan (list (cons "s1" '((active . t)))))
        (dsh-bridge--session-goal
         (list (cons "s1" '((goal . ((id . "g1") (revision . 1)
                                    (objective . "ship it")
                                    (phase . "active") (maxGoalRounds . 9)))
                            (roundsStarted . 0) (createdAt . 1) (updatedAt . 2))))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (let ((header (dsh-bridge--prompt-header-line)))
        (should (string-match-p (regexp-quote "plan") header))
        (should (string-match-p (regexp-quote "active: ship it") header))))))

(ert-deftest dsh-bridge-view-header-indicator-order ()
  "Plan and goal cells sit between the workspace and the turn time."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (workspace . "myproj") (live . t))))
        (dsh-bridge--session-plan '(("s1" . ((active . t)))))
        (dsh-bridge--session-goal
         (list (cons "s1"
                     (dsh-bridge-test--goal-section
                      "active" "armed" "fix it"))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-turn 2)
      (setq-local dsh-bridge--turns-cache
                  '(("s1" 1 ((turn . 2) (startedAt . 1000)
                             (endedAt . 1600000000000)
                             (reason . "completed") (segments)))))
      (let ((header (dsh-bridge--view-header-line)))
        (should (string-match-p (regexp-quote "myproj · plan") header))
        (should (string-match-p (regexp-quote "fix it · done") header))))))

(ert-deftest dsh-bridge-view-header-indicator-properties ()
  "Plan and goal cells carry their faces, hover text, and click keymaps."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-plan '(("s1" . ((active . t)))))
        (dsh-bridge--session-goal
         (list (cons "s1"
                     (dsh-bridge-test--goal-section
                      "active" "armed" "fix it"))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let* ((header (dsh-bridge--view-header-line))
             (plan (string-match (regexp-quote "plan") header))
             (goal (string-match (regexp-quote "fix it") header)))
        (should plan)
        (should goal)
        (should (eq (get-text-property plan 'face header)
                    'dsh-bridge-plan-face))
        (should (eq (get-text-property plan 'mouse-face header) 'highlight))
        (should (equal (get-text-property plan 'help-echo header)
                       "mouse-1: turn plan mode off"))
        (should (eq (lookup-key (get-text-property plan 'keymap header)
                                [header-line mouse-1])
                    #'dsh-bridge--header-plan-at-mouse))
        (should (equal (get-text-property plan 'dsh-bridge-session-id header)
                       "s1"))
        (should (eq (get-text-property goal 'face header)
                    'dsh-bridge-goal-face))
        (should (equal (get-text-property goal 'help-echo header)
                       "mouse-1: pause the goal"))
        (should (eq (lookup-key (get-text-property goal 'keymap header)
                                [header-line mouse-1])
                    #'dsh-bridge--header-goal-at-mouse)))))
  ;; A stopped goal advertises the resuming direction, and its
  ;; untruncatable suffix is part of the clickable cell.
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal
         (list (cons "s1"
                     (dsh-bridge-test--goal-section
                      "active" "disarmed" "fix it"))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let* ((header (dsh-bridge--view-header-line))
             (goal (string-match (regexp-quote "fix it") header))
             (suffix (string-match (regexp-quote "(disarmed)") header)))
        (should goal)
        (should (equal (get-text-property goal 'help-echo header)
                       "mouse-1: resume and rearm the goal"))
        (should suffix)
        (should (eq (get-text-property suffix 'face header)
                    'dsh-bridge-goal-face))
        (should (eq (lookup-key (get-text-property suffix 'keymap header)
                                [header-line mouse-1])
                    #'dsh-bridge--header-goal-at-mouse))))))

(ert-deftest dsh-bridge-prompt-header-indicator-order ()
  "Plan and goal cells sit between the workspace and the model segment."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (workspace . "myproj") (live . t))))
        (dsh-bridge--session-models
         '(("s1" (current . ((provider . "p") (model . "m")))
            (groups . (((id . "p") (name . "P")
                        (models . (((id . "m") (name . "Model M"))))))))))
        (dsh-bridge--session-context '(("s1" . (45000 . 100000))))
        (dsh-bridge--last-sent nil)
        (dsh-bridge--session-plan '(("s1" . ((active . t)))))
        (dsh-bridge--session-goal
         (list (cons "s1"
                     (dsh-bridge-test--goal-section
                      "active" "armed" "ship it"))))
        (dsh-bridge-status-indicator 'geometric))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (let ((header (dsh-bridge--prompt-header-line)))
        (should (string-match-p (regexp-quote "myproj · plan") header))
        (should (string-match-p (regexp-quote "ship it · Model M")
                                header))))))

(ert-deftest dsh-bridge-header-indicator-click-commands ()
  "A plan cell click sets plan mode off; a goal cell click toggles the goal.
Both commands run in the clicked window's buffer."
  (let ((buffer (generate-new-buffer " *dsh-bridge-header*"))
        (outside (current-buffer))
        plan-arg plan-buffer goal-buffer)
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (cl-letf (((symbol-function 'dsh-bridge--effective-session)
                     (lambda (&rest _) "s1"))
                    ((symbol-function 'dsh-bridge-toggle-plan-mode)
                     (lambda (arg _session)
                       (setq plan-arg arg plan-buffer (current-buffer))))
                    ((symbol-function 'dsh-bridge-toggle-goal)
                     (lambda (_session) (setq goal-buffer (current-buffer)))))
            ;; A real header-line click carries the cell string as
            ;; (STRING . STR-POS) and names no buffer point.
            (dsh-bridge--header-plan-at-mouse
             (list 'mouse-1
                   (list (selected-window) 'header-line '(0 . 0) 0
                         (cons (propertize "plan"
                                           'dsh-bridge-session-id "s1")
                               0))))
            (should (equal plan-arg -1))
            (should (eq plan-buffer buffer))
            (dsh-bridge--header-goal-at-mouse
             (list 'mouse-1
                   (list (selected-window) 'header-line '(0 . 0) 0
                         (cons (propertize "active: ship it"
                                           'dsh-bridge-session-id "s1")
                               0))))
            (should (eq goal-buffer buffer))))
      (set-window-buffer (selected-window) outside)
      (kill-buffer buffer))))

(ert-deftest dsh-bridge-header-indicator-click-refusals ()
  "A cell click refuses a foreign cell, an unbound buffer, or no window."
  (let ((buffer (generate-new-buffer " *dsh-bridge-header*"))
        (outside (current-buffer))
        (ran nil))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (cl-letf (((symbol-function 'dsh-bridge-toggle-plan-mode)
                     (lambda (&rest _) (setq ran t)))
                    ((symbol-function 'dsh-bridge-toggle-goal)
                     (lambda (&rest _) (setq ran t))))
            ;; The cell names a session the buffer is not bound to.
            (cl-letf (((symbol-function 'dsh-bridge--effective-session)
                       (lambda (&rest _) "s1")))
              (should-error
               (dsh-bridge--header-plan-at-mouse
                (list 'mouse-1
                      (list (selected-window) 'header-line '(0 . 0) 0
                            (cons (propertize "plan"
                                              'dsh-bridge-session-id "s2")
                                  0))))
               :type 'user-error))
            ;; No session at all: a buffer following last-active only.
            ;; The real resolver signals; no mock needed.
            (let ((dsh-bridge-pinned-target nil))
              (should-error
               (dsh-bridge--header-goal-at-mouse
                (list 'mouse-1
                      (list (selected-window) 'header-line '(0 . 0) 0
                            (cons (propertize "active: ship it"
                                              'dsh-bridge-session-id "s1")
                                  0))))
               :type 'user-error))
            ;; No live window behind the header.
            (should-error
             (dsh-bridge--header-plan-at-mouse
              (list 'mouse-1
                    (list nil 'header-line '(0 . 0) 0
                          (cons (propertize "plan"
                                            'dsh-bridge-session-id "s1")
                                0))))
             :type 'user-error)
            (should-not ran)))
      (set-window-buffer (selected-window) outside)
      (kill-buffer buffer))))

(ert-deftest dsh-bridge-describe-indicator-faces ()
  "The Plan-mode row is plain text and the Goal objective carries its face."
  (dsh-bridge-test--with-describe '((plan . ((active . t))))
				  (dsh-bridge-describe-session "s1")
				  (with-current-buffer dsh-bridge-describe-buffer-name
				    (goto-char (point-min))
				    (re-search-forward "Plan mode +")
				    (should-not (get-text-property (point) 'face))))
  (dsh-bridge-test--with-describe
   (list (cons 'goal
               (dsh-bridge-test--goal-section
                "active" "armed" "fix it")))
   (dsh-bridge-describe-session "s1")
   (with-current-buffer dsh-bridge-describe-buffer-name
     (goto-char (point-min))
     (re-search-forward "Objective +")
     (should (eq (get-text-property (point) 'face)
                 'dsh-bridge-goal-face)))))

(ert-deftest dsh-bridge-notification-turn-frames-refresh-models ()
  "Turn frames force-refresh a cached session's model entry, and leave
uncached sessions alone.  `run-at-time' is stubbed to run immediately."
  (let ((dsh-bridge--session-models '(("s1" . ((current . ((provider . "p") (model . "m")))))))
        (dsh-bridge--session-status nil)
        (refetched nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat fn &rest args) (apply fn args)))
              ((symbol-function 'dsh-bridge--fetch-models)
               (lambda (id force) (push (cons id force) refetched)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ;; The deferred turn-cache refresh would issue a real request
              ;; for any session an earlier test left in the global turns
              ;; cache; stub it like the sibling turn-start test does.
              ((symbol-function 'dsh-bridge--view-turns-cache-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--turn-complete-act) #'ignore))
      (dsh-bridge--notification-handle-events
       '(((kind . "turn-start") (sessionId . "s1"))
         ((kind . "turn-complete") (sessionId . "s1"))
         ((kind . "turn-complete") (sessionId . "s2"))))
      (should (equal refetched '(("s1" . t) ("s1" . t)))))))

(ert-deftest dsh-bridge-notification-turn-start-refreshes-turns ()
  "A turn-start frame schedules a turn-cache refresh so the View `(k/n)'
counter tracks the live turn list during a turn, not only after it completes."
  (let ((dsh-bridge--session-status nil)
        (refreshed nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat fn &rest args) (apply fn args)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--view-turns-cache-refresh)
               (lambda (id) (push id refreshed))))
      (dsh-bridge--notification-handle-events
       '(((kind . "turn-start") (sessionId . "s1"))))
      (should (equal refreshed '("s1"))))))

(ert-deftest dsh-bridge-notification-turn-complete-forwards-turn ()
  "A turn-complete frame forwards its reason and turn number to the act, so
the refetch can settle a blocked turn that `/turns' cannot name."
  (let ((dsh-bridge--session-status nil)
        (seen nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat fn &rest args) (apply fn args)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--view-turns-cache-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--turn-complete-act)
               (lambda (id reason turn &optional failure) (setq seen (list id reason turn failure)))))
      (dsh-bridge--notification-handle-events
       '(((kind . "turn-complete") (sessionId . "s1")
          (reason . "blocked") (turn . 7)))))
    (should (equal seen '("s1" "blocked" 7 nil)))))

(ert-deftest dsh-bridge-notification-replies-changed-refreshes ()
  "A replies-changed frame schedules a turn-cache refresh for the session."
  (let ((refreshed nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat fn &rest args) (apply fn args)))
              ((symbol-function 'dsh-bridge--view-turns-cache-refresh)
               (lambda (id) (push id refreshed))))
      (dsh-bridge--notification-handle-events
       '(((kind . "replies-changed") (sessionId . "s1"))))
      (should (equal refreshed '("s1"))))))

(ert-deftest dsh-bridge-turns-changed-schedule-coalesces-a-burst ()
  "A burst of turn-change nudges runs one refresh per throttle window.
A multi-step turn emits a `replies-changed' frame per committed message;
each frame must not queue its own synchronous `/turns' fetch."
  (let* ((sid "coalesce-test-session")
         (dsh-bridge--turns-changed-timers nil)
         (refreshed nil))
    (cl-letf (((symbol-function 'dsh-bridge--view-turns-cache-refresh)
               (lambda (id) (push id refreshed))))
      (dotimes (_ 10)
        (dsh-bridge--turns-changed-schedule sid))
      ;; Only one timer is pending during the burst.
      (should (= (length dsh-bridge--turns-changed-timers) 1))
      (should-not (member sid refreshed))
      (sleep-for (+ dsh-bridge--turns-changed-delay 0.15))
      (should (= (seq-count (lambda (id) (equal id sid)) refreshed) 1))
      ;; Once it has fired, the next nudge opens a new window.
      (dsh-bridge--turns-changed-schedule sid)
      (sleep-for (+ dsh-bridge--turns-changed-delay 0.15))
      (should (= (seq-count (lambda (id) (equal id sid)) refreshed) 2))
      (should-not dsh-bridge--turns-changed-timers))))

(ert-deftest dsh-bridge-turns-changed-schedule-keys-by-session ()
  "Throttling one session's refreshes does not swallow another's."
  (let* ((s1 "coalesce-a")
         (s2 "coalesce-b")
         (dsh-bridge--turns-changed-timers nil)
         (refreshed nil))
    (cl-letf (((symbol-function 'dsh-bridge--view-turns-cache-refresh)
               (lambda (id) (push id refreshed))))
      (dsh-bridge--turns-changed-schedule s1)
      (dsh-bridge--turns-changed-schedule s2)
      (should (= (length dsh-bridge--turns-changed-timers) 2))
      (sleep-for (+ dsh-bridge--turns-changed-delay 0.15))
      (should (equal (sort (seq-filter (lambda (id) (member id (list s1 s2))) refreshed)
                           #'string<)
                     (list s1 s2))))))

(ert-deftest dsh-bridge-status-reprint-row-repaints-cell ()
  "Reprinting a sessions-list row repaints a changed status cell in place."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((dsh-bridge-status-indicator 'geometric)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (live . t) (running . nil) (lastActive . 0))))
        (dsh-bridge--session-status nil))
    (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
      (dsh-bridge-sessions-mode)
      (setq tabulated-list-format (dsh-bridge--sessions-format))
      (setq tabulated-list-sort-key '("Age" . t))
      (setq tabulated-list-entries
	    (mapcar #'dsh-bridge--session-entry
		    (seq-filter #'dsh-bridge--session-visible-p
				dsh-bridge--sessions-cache)))
      (tabulated-list-init-header)
      (tabulated-list-print t)
      (should (string-match-p "●" (buffer-string)))
      (dsh-bridge--status-set "s1" 'running)
      (dsh-bridge--status-reprint-row "s1")
      (should (string-match-p "■" (buffer-string)))
      (should-not (string-match-p "●" (buffer-string))))
    (kill-buffer dsh-bridge-sessions-buffer-name)))

(ert-deftest dsh-bridge-view-next-reply-at-newest-enters-follow ()
  "M-n at the newest turn enters turn-following state (acting like \"turn 0\"),
even when newer turns have arrived mid-walk, and announces it."
  (let* ((newest-open (dsh-bridge-test--view-turn 40 4000000
                       (list (dsh-bridge-test--view-segment "newest2" 4001000 1))))
         (turns (cons newest-open dsh-bridge-test--view-turns))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache turns))
         (msg nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((inhibit-read-only t))
        (insert (dsh-bridge-test--view-turn-render newest-open))
        (setq-local dsh-bridge--view-turn (alist-get 'turn newest-open)))
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args))))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (_method _path _payload)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns turns))))))
        (dsh-bridge-view-next-reply))
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render newest-open)))
      (should (eq dsh-bridge--view-follow t))
      (should (null dsh-bridge--view-browsing))
      (should (string-match-p "Following the newest turn" msg)))))

(ert-deftest dsh-bridge-view-turns-cache-refresh-keeps-browsing-position ()
  "A turn-cache refresh keeps a browsing view on its shown turn: the `(k/n)'
counter is derived from the shown turn's number, so it stays honest when
newer turns arrive."
  (let* ((newest-open (dsh-bridge-test--view-turn 40 4000000
                       (list (dsh-bridge-test--view-segment "newest2" 4001000 1))))
         (new-turns (cons newest-open dsh-bridge-test--view-turns))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns new-turns))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        ;; Browsing turn 20, at index 1 of the 3-turn list.
        (setq-local dsh-bridge--view-turn 20)
        (setq-local dsh-bridge--view-browsing t)
        (dsh-bridge--view-turns-cache-refresh "s1")
        (should (equal (dsh-bridge--turns-cache-turns "s1") new-turns))
        ;; Turn 20 now sits at index 2 in the refreshed list: (3/4).
        (should (eq dsh-bridge--view-browsing t))
        (should (string-match-p " (3/4)" (dsh-bridge--view-header-line))))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-turns-cache-refresh-vanished-turn-rests ()
  "When the shown turn vanished from the refreshed list (a compaction replaced
it), a browsing view returns to at-rest rather than deriving a position from
an unrelated turn; the buffer text is untouched."
  (let ((new-turns (list (nth 0 dsh-bridge-test--view-turns)
                         (nth 2 dsh-bridge-test--view-turns)))
        (dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns new-turns))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (let ((inhibit-read-only t)) (insert "browsing turn 20"))
        (setq-local dsh-bridge--view-turn 20)
        (setq-local dsh-bridge--view-browsing t)
        (dsh-bridge--view-turns-cache-refresh "s1")
        (should (equal (dsh-bridge--turns-cache-turns "s1") new-turns))
        (should (null dsh-bridge--view-browsing))
        (should (equal (buffer-string) "browsing turn 20")))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-turns-cache-refresh-empty-list-clears ()
  "A `/turns' response with an explicit empty turn list replaces the cached
entry (the session genuinely has no turns, e.g. after a full compaction); a
response without a `turns' field (an error body) leaves the cache alone."
  (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (list (cons 'sessionId "s1") (cons 'turns nil))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (setq-local dsh-bridge--view-turn 20)
        (setq-local dsh-bridge--view-browsing t)
        (dsh-bridge--view-turns-cache-refresh "s1")
        ;; The entry survives as empty, and the browsing view rests.
        (should (assoc "s1" dsh-bridge--turns-cache))
        (should (null (dsh-bridge--turns-cache-turns "s1")))
        (should (null dsh-bridge--view-browsing)))
      (kill-buffer dsh-bridge-view-buffer-name)))
  (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 404 (list (cons 'error "unknown session"))))))
      (should (null (dsh-bridge--turns-cache-fetch "s1"))))
    (should (equal (dsh-bridge--turns-cache-turns "s1")
                   dsh-bridge-test--view-turns))))

(ert-deftest dsh-bridge-turns-cache-store-ignores-stale-same-epoch-response ()
  "A slow, out-of-order `/turns' response must not shrink the cache within an
equal epoch: the visible turn list only grows, so an older newest turn is
ignored (otherwise a later refill could revert a DSH-View to an older turn).
A changed epoch, an unknown epoch, and an explicit empty list still replace."
  (let* ((t1 (dsh-bridge-test--view-turn
              1 1000 (list (dsh-bridge-test--view-segment "a" 1001 1))))
         (t2 (dsh-bridge-test--view-turn
              2 2000 (list (dsh-bridge-test--view-segment "b" 2001 1))))
         (t3 (dsh-bridge-test--view-turn
              3 3000 (list (dsh-bridge-test--view-segment "c" 3001 1))))
         (turns (lambda () (dsh-bridge--turns-cache-turns "s1")))
         (dsh-bridge--turns-cache nil))
    (dsh-bridge--turns-cache-store "s1" (list t2 t1) 5)
    ;; Stale same-epoch response: ignored.
    (dsh-bridge--turns-cache-store "s1" (list t1) 5)
    (should (equal (funcall turns) (list t2 t1)))
    (should (equal (car (dsh-bridge--turns-cache-entry "s1")) 5))
    ;; A newer same-epoch response still updates.
    (dsh-bridge--turns-cache-store "s1" (list t3 t2 t1) 5)
    (should (equal (funcall turns) (list t3 t2 t1)))
    ;; A changed epoch replaces even with an older newest turn.
    (dsh-bridge--turns-cache-store "s1" (list t1) 6)
    (should (equal (funcall turns) (list t1)))
    ;; A non-numeric epoch cannot anchor the guarantee: replace.
    (dsh-bridge--turns-cache-store "s1" (list t3) nil)
    (should (equal (funcall turns) (list t3)))
    ;; An explicit empty list is still the documented known-empty snapshot.
    (dsh-bridge--turns-cache-store "s1" nil 6)
    (should (assoc "s1" dsh-bridge--turns-cache))
    (should (null (funcall turns)))))

(ert-deftest dsh-bridge-turns-cache-store-ignores-stale-same-turn-record ()
  "A refetch sent before the newest turn grew can land after a fresher one.
Within an equal epoch that turn only ever grows, so the stale reply must not
downgrade its cached record: fewer segments, or same segments without the end
facts the cache already stored, is ignored.  A record that adds the end facts
still applies."
  (let* ((open (dsh-bridge-test--view-turn
                1 1000 (list (dsh-bridge-test--view-segment "a" 1001 1))))
         (grown (dsh-bridge-test--view-turn
                 1 1000 (list (dsh-bridge-test--view-segment "a" 1001 1)
                             (dsh-bridge-test--view-segment "b" 1002 2))))
         (ended (dsh-bridge-test--view-turn
                 1 1000 (list (dsh-bridge-test--view-segment "a" 1001 1)
                             (dsh-bridge-test--view-segment "b" 1002 2))
                 1003))
         (turns (lambda () (dsh-bridge--turns-cache-turns "s1")))
         (dsh-bridge--turns-cache nil))
    (dsh-bridge--turns-cache-store "s1" (list ended) 5)
    ;; Fewer segments than the cached record: an out-of-order reply.
    (dsh-bridge--turns-cache-store "s1" (list open) 5)
    (should (equal (funcall turns) (list ended)))
    ;; Same segments but missing the end facts the cache already carries.
    (dsh-bridge--turns-cache-store "s1" (list grown) 5)
    (should (equal (funcall turns) (list ended)))
    ;; A record that gains the end facts is newer and applies.
    (setq dsh-bridge--turns-cache nil)
    (dsh-bridge--turns-cache-store "s1" (list grown) 5)
    (dsh-bridge--turns-cache-store "s1" (list ended) 5)
    (should (equal (funcall turns) (list ended)))))

;;; Phase 2: incremental `/turns' fetch and cache merge (epoch + since)

(ert-deftest dsh-bridge-turns-cache-fetch-incremental-merge ()
  "An incremental `/turns' response — the boundary turn grown by a segment,
plus a brand-new turn — merges into the cached list: the response is
prepended and the cached turns at or above `since' (the boundary head) are
dropped.  The fetch request carried `since' = the newest cached turn and the
stored `epoch'; the response epoch is stored."
  (let* ((cached-7 (dsh-bridge-test--view-turn 7 7000000
                    (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (grown-7 (dsh-bridge-test--view-turn 7 7000000
                   (list (dsh-bridge-test--view-segment "old" 7001000 1)
                         (dsh-bridge-test--view-segment "new" 7002000 2))))
         (new-8 (dsh-bridge-test--view-turn 8 8000000
                 (list (dsh-bridge-test--view-segment "new turn" 8001000 1))))
         (older-5 (dsh-bridge-test--view-turn 5 5000000
                   (list (dsh-bridge-test--view-segment "older" 5001000 1))))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list cached-7 older-5) 3))
         (paths nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method path _payload)
                 (push path paths)
                 ;; Respond with the incremental suffix for the asked `since':
                 ;; the newest cached turn is 7 (then 8 after the first merge).
                 (if (string-match-p "since=8" path)
                     (cons 200 (dsh-bridge-test--turns-response-alist
                                (list new-8) 3 t))
                   (cons 200 (dsh-bridge-test--turns-response-alist
                              (list new-8 grown-7) 3 t))))))
      (dsh-bridge--view-turns-cache-refresh "s1")
      ;; First request names since=7 (newest cached) and the stored epoch.
      (should (equal (car paths) "/turns?sessionId=s1&since=7&epoch=3"))
      ;; Boundary turn replaced in full, newer turn prepended, older kept.
      (should (equal (dsh-bridge--turns-cache-turns "s1")
                     (list new-8 grown-7 older-5)))
      (should (equal (car (dsh-bridge--turns-cache-entry "s1")) 3))
      ;; Idempotent: a second incremental fetch (now since=8) changes nothing.
      (dsh-bridge--view-turns-cache-refresh "s1")
      (should (equal (dsh-bridge--turns-cache-turns "s1")
                     (list new-8 grown-7 older-5)))
      (should (string-match-p "since=8" (car paths))))))

(ert-deftest dsh-bridge-view-turns-cache-refresh-incremental-keeps-index ()
  "An incremental merge keeps a mid-browse view's `(k/n)' position honest
against the merged list: browsing an older turn, the position is derived
from the shown turn's number."
  (let* ((cached-7 (dsh-bridge-test--view-turn 7 7000000
                    (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (grown-7 (dsh-bridge-test--view-turn 7 7000000
                   (list (dsh-bridge-test--view-segment "old" 7001000 1)
                         (dsh-bridge-test--view-segment "new" 7002000 2))))
         (new-8 (dsh-bridge-test--view-turn 8 8000000
                 (list (dsh-bridge-test--view-segment "new turn" 8001000 1))))
         (older-5 (dsh-bridge-test--view-turn 5 5000000
                   (list (dsh-bridge-test--view-segment "older" 5001000 1))))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list cached-7 older-5) 3)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (dsh-bridge-test--turns-response-alist
                            (list new-8 grown-7) 3 t)))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        ;; Browsing turn 5, at index 1 of the 2-turn cache.
        (setq-local dsh-bridge--view-turn 5)
        (setq-local dsh-bridge--view-browsing t)
        (dsh-bridge--view-turns-cache-refresh "s1")
        ;; The merged list is [8, 7, 5]; turn 5 derives index 2.
        (should (eq dsh-bridge--view-browsing t))
        (should (string-match-p " (3/3)" (dsh-bridge--view-header-line))))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turns-cache-fetch-stale-since-replaces-fully ()
  "An incremental response whose oldest turn is not the `since' sent (a
stale-since corner) is treated as full: the entry is replaced, never merged."
  (let* ((cached-7 (dsh-bridge-test--view-turn 7 7000000
                    (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (older-5 (dsh-bridge-test--view-turn 5 5000000
                   (list (dsh-bridge-test--view-segment "older" 5001000 1))))
         (replacement (dsh-bridge-test--view-turn 9 9000000
                       (list (dsh-bridge-test--view-segment "replacement"
                                                             9001000 1))))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list cached-7 older-5) 3)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (dsh-bridge-test--turns-response-alist
                            (list replacement) 3 t)))))
      (dsh-bridge--turns-cache-fetch "s1")
      ;; Oldest returned turn 9 != since 7: full replace, no merge.
      (should (equal (dsh-bridge--turns-cache-turns "s1") (list replacement))))))

(ert-deftest dsh-bridge-turns-cache-fetch-full-replaces-on-full-response ()
  "A non-incremental response (the host fell back, e.g. an epoch mismatch)
replaces the whole entry and records the new epoch."
  (let* ((cached-7 (dsh-bridge-test--view-turn 7 7000000
                    (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (older-5 (dsh-bridge-test--view-turn 5 5000000
                   (list (dsh-bridge-test--view-segment "older" 5001000 1))))
         (fresh (dsh-bridge-test--view-turn 11 11000000
                 (list (dsh-bridge-test--view-segment "fresh history"
                                                       11001000 1))))
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list cached-7 older-5) 3)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (dsh-bridge-test--turns-response-alist
                            (list fresh) 9 nil)))))
      (dsh-bridge--view-turns-cache-refresh "s1")
      (should (equal (dsh-bridge--turns-cache-turns "s1") (list fresh)))
      (should (equal (car (dsh-bridge--turns-cache-entry "s1")) 9)))))

(ert-deftest dsh-bridge-turns-cache-known-empty-repopulates ()
  "A known-empty entry (full compaction) is authoritative until a forced
refresh returns content again — the epoch is kept and then updated."
  (let* ((cached-7 (dsh-bridge-test--view-turn 7 7000000
                    (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (older-5 (dsh-bridge-test--view-turn 5 5000000
                   (list (dsh-bridge-test--view-segment "older" 5001000 1))))
         (fresh-8 (dsh-bridge-test--view-turn 8 8000000
                   (list (dsh-bridge-test--view-segment "fresh" 8001000 1))))
         (calls 0)
         (dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache (list cached-7 older-5) 3)))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (setq calls (1+ calls))
                 (if (= calls 1)
                     ;; Explicit empty list at epoch 4: evict to known-empty.
                     (cons 200 (list (cons 'sessionId "s1") (cons 'turns nil)
                                     (cons 'epoch 4) (cons 'incremental nil)))
                   ;; Forced refresh with content again, epoch 5.
                   (cons 200 (dsh-bridge-test--turns-response-alist
                              (list fresh-8) 5 nil))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        ;; First refresh: the entry survives as known-empty at epoch 4.
        (dsh-bridge--view-turns-cache-refresh "s1")
        (should (assoc "s1" dsh-bridge--turns-cache))
        (should (null (dsh-bridge--turns-cache-turns "s1")))
        (should (equal (car (dsh-bridge--turns-cache-entry "s1")) 4))
        ;; The view has no turns to navigate; position shows nothing.
        (should (equal (dsh-bridge--view-turn-position) nil))
        ;; A forced refresh refetches and repopulates.
        (dsh-bridge--view-turns-cache-refresh "s1")
        (should (equal (dsh-bridge--turns-cache-turns "s1") (list fresh-8)))
        (should (equal (car (dsh-bridge--turns-cache-entry "s1")) 5)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-next-reply-from-rest-steps-to-newer ()
  "M-n at rest refreshes the turn list and steps to a newer turn when one has
arrived (new turns land at the head); landing on the newest resumes following."
  (let* ((newest-open (dsh-bridge-test--view-turn 40 4000000
                       (list (dsh-bridge-test--view-segment "brand-new" 4001000 1))))
         (new-turns (cons newest-open dsh-bridge-test--view-turns))
         (stale-turns (list (nth 0 dsh-bridge-test--view-turns)
                            (nth 1 dsh-bridge-test--view-turns)))
         (shown (nth 0 dsh-bridge-test--view-turns))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache stale-turns)))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (dsh-bridge-test--view-turn-render shown))
        (setq-local dsh-bridge--view-turn (alist-get 'turn shown)))
      (setq-local dsh-bridge--view-browsing nil)
      (cl-letf (((symbol-function 'dsh-bridge--request)
                 (lambda (_method _path _payload)
                   (cons 200 (list (cons 'sessionId "s1")
                                   (cons 'turns new-turns))))))
        (dsh-bridge-view-next-reply))
      (should (equal (buffer-string) (dsh-bridge-test--view-turn-render newest-open)))
      ;; Reaching the new newest resumes following rather than pinning it.
      (should (eq dsh-bridge--view-follow t))
      (should (null dsh-bridge--view-browsing)))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-view-next-reply-from-rest-at-newest ()
  "M-n at rest when the shown turn is still the newest enters turn-following
state (\"turn 0\") and announces it."
  (let* ((newest (nth 0 dsh-bridge-test--view-turns))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
         (dsh-bridge--session-status nil)
         (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns dsh-bridge-test--view-turns)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (dsh-bridge-test--view-turn-render newest))
          (setq-local dsh-bridge--view-turn (alist-get 'turn newest)))
        (setq-local dsh-bridge--view-browsing nil)
        (dsh-bridge-view-next-reply)
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render newest)))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing))
        (should (string-match-p "Following the newest turn" msg)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-next-reply-from-empty-view ()
  "M-n on an empty view reports no newer turns and leaves the buffer alone."
  (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
        (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns dsh-bridge-test--view-turns)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (setq-local dsh-bridge--view-turn nil)
        (setq-local dsh-bridge--view-browsing nil)
        (dsh-bridge-view-next-reply)
        (should (equal (buffer-string) ""))
        (should (null dsh-bridge--view-browsing))
        (should (string-match-p "no newer turns" msg))))))

(ert-deftest dsh-bridge-view-next-reply-auto-follows-at-newest ()
  "M-n onto the newest turn resumes following directly: browsing up from the
second-newest turn needs no extra M-n (the pinned `(1/X)' stop is gone)."
  (let* ((dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
         (dsh-bridge--session-status nil)
         (dsh-bridge-view-follow-at-newest t))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_m _p _pl)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns dsh-bridge-test--view-turns))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert dsh-bridge-test--view-middle-rendered))
        ;; Mid-browse on the newest-but-one turn: M-n follows.
        (setq-local dsh-bridge--view-turn 20)
        (setq-local dsh-bridge--view-browsing t)
        (dsh-bridge-view-next-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-newest-rendered))
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-next-reply-follow-at-newest-off-pins ()
  "With `dsh-bridge-view-follow-at-newest' nil, M-n onto the newest turn pins
it at `(1/X)' (browsing the newest turn, not following); a further M-n turns
following on."
  (let* ((dsh-bridge--turns-cache
          (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
         (dsh-bridge-view-follow-at-newest nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_m _p _pl)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns dsh-bridge-test--view-turns))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert dsh-bridge-test--view-middle-rendered))
        (setq-local dsh-bridge--view-turn 20)
        (setq-local dsh-bridge--view-browsing t)
        ;; Pinned at the newest: shown at (1/X), not following.
        (dsh-bridge-view-next-reply)
        (should (equal (buffer-string) dsh-bridge-test--view-newest-rendered))
        (should (eq dsh-bridge--view-browsing t))
        (should (string-match-p " (1/3)" (dsh-bridge--view-header-line)))
        (should-not dsh-bridge--view-follow)
        ;; One more M-n turns following on.
        (dsh-bridge-view-next-reply)
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing)))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-prompt-history-position ()
  "The prompt-history position is newest-first (k/n), absent at rest."
  (let ((dsh-bridge--prompt-history (list (list "s1" "new" "mid" "old"))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (should (equal (dsh-bridge--prompt-history-position) ""))
      (dsh-bridge-test--install-walk "s1" 0 nil nil)
      (should (equal (dsh-bridge--prompt-history-position) " (1/3)"))
      (setq-local dsh-bridge--prompt-walk
                  (plist-put dsh-bridge--prompt-walk :index 2))
      (should (equal (dsh-bridge--prompt-history-position) " (3/3)")))))

(ert-deftest dsh-bridge-session-update-last-active ()
  "A turn frame's `time' folds into the session cache's `lastActive'; a missing
time is a no-op and an unknown id is ignored."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (lastActive . 1) (live . t)))))
    (dsh-bridge--session-update-last-active "s1" 99)
    (should (equal (alist-get 'lastActive (dsh-bridge--session-for-id "s1")) 99))
    (dsh-bridge--session-update-last-active "s1" nil)
    (should (equal (alist-get 'lastActive (dsh-bridge--session-for-id "s1")) 99))
    (dsh-bridge--session-update-last-active "s2" 5)
    (should (null (dsh-bridge--session-for-id "s2")))))

(ert-deftest dsh-bridge-view-displayed-sessions-row-not ()
  "Point on a row in the DSH-Sessions list is NOT \"looking\": a tabulated-list
buffer is a navigation surface, and cursor position must not redirect the
turn-boundary messages."
  (when (get-buffer dsh-bridge-view-buffer-name) (kill-buffer dsh-bridge-view-buffer-name))
  (when (get-buffer dsh-bridge-prompt-buffer-name) (kill-buffer dsh-bridge-prompt-buffer-name))
  (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
    (dsh-bridge-sessions-mode)
    (let ((inhibit-read-only t))
      (insert (propertize "s1 row" 'tabulated-list-id "s1")))
    (goto-char (point-min))
    (should-not (dsh-bridge--view-displayed-p "s1"))
    (should-not (dsh-bridge--view-displayed-p "s2")))
  (kill-buffer dsh-bridge-sessions-buffer-name))

(ert-deftest dsh-bridge-view-displayed-p-visible-window ()
  "A DSH-View shows a session on-screen only when the buffer is displayed in a
window; a hidden view showing the session does not count as \"looking\"."
  (when (get-buffer dsh-bridge-view-buffer-name) (kill-buffer dsh-bridge-view-buffer-name))
  (when (get-buffer dsh-bridge-prompt-buffer-name) (kill-buffer dsh-bridge-prompt-buffer-name))
  (when (get-buffer dsh-bridge-sessions-buffer-name) (kill-buffer dsh-bridge-sessions-buffer-name))
  (let ((window (selected-window))
        (previous (window-buffer (selected-window))))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
          (dsh-bridge-view-mode)
          (setq-local dsh-bridge--view-content-session "s1")
          ;; Hidden (not in a window): not looking.
          (should-not (dsh-bridge--view-displayed-p "s1"))
          ;; Displayed in the selected window: looking.
          (set-window-buffer window (current-buffer))
          (should (dsh-bridge--view-displayed-p "s1"))
          (should-not (dsh-bridge--view-displayed-p "s2")))
      (set-window-buffer window previous)
      (kill-buffer dsh-bridge-view-buffer-name))))

;;; Live turn feedback: turn-following state, elapsed ticker, boundary echo,
;;; blank-on-send, and the follow auto-refill.

(ert-deftest dsh-bridge-view-follow-enter ()
  "Turn-following shows the newest turn (resetting any mid-browse state) and
declares itself following (so the follow helper sees it)."
  (let* ((newest (nth 0 dsh-bridge-test--view-turns))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
         (dsh-bridge--session-status nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_m _p _pl)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns dsh-bridge-test--view-turns))))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (setq-local dsh-bridge--view-browsing t)
        (dsh-bridge--view-follow-enter)
        (should (eq dsh-bridge--view-follow t))
        (should (null dsh-bridge--view-browsing))
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render newest)))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-follow-navigation-interactions ()
  "M-p leaves turn-following (stepping older); M-n while following is a no-op."
  (let* ((newest (nth 0 dsh-bridge-test--view-turns))
         (middle (nth 1 dsh-bridge-test--view-turns))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache dsh-bridge-test--view-turns))
         (dsh-bridge--session-status nil)
         (msg nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_m _p _pl)
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns dsh-bridge-test--view-turns)))))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (setq-local dsh-bridge--view-follow t)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (dsh-bridge-test--view-turn-render newest))
          (setq-local dsh-bridge--view-turn (alist-get 'turn newest)))
        ;; M-n while following is a no-op.
        (dsh-bridge-view-next-reply)
        (should (eq dsh-bridge--view-follow t))
        (should (string-match-p "already following" msg))
        ;; M-p leaves follow and steps one older.
        (dsh-bridge-view-previous-reply)
        (should-not dsh-bridge--view-follow)
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render middle)))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-turn-time-label ()
  "The time segment describes the displayed turn, not the session.
An open turn shows its elapsed run (and drives the ticker), a settled turn
shows its end clock, and an empty view shows nothing.  With the ticker
disabled, a running turn has no time segment."
  ;; `float-time' is frozen so the rendered duration is exact.
  (cl-letf (((symbol-function 'float-time) (lambda (&rest _) 1065.0)))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      ;; An empty view has no time segment, ticker or no ticker.
      (should (null (dsh-bridge--view-turn-time-label "s1")))
      (should-not (dsh-bridge--view-running-duration-p))
      (let ((dsh-bridge-view-elapsed-ticker nil))
        (should (null (dsh-bridge--view-turn-time-label "s1"))))
      ;; An open turn times from its own startedAt, 65s before the frozen
      ;; now.  Its committed segment must not make it look settled.
      (setq-local dsh-bridge--view-turn 2)
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                          (segments ((time . 1005000) (text . "hi")))))))
      (should (equal (dsh-bridge--view-turn-time-label "s1") "1m 5s"))
      (should (dsh-bridge--view-running-duration-p))
      ;; Disabling the ticker drops the duration entirely.
      (let ((dsh-bridge-view-elapsed-ticker nil))
        (should (null (dsh-bridge--view-turn-time-label "s1")))
        (should-not (dsh-bridge--view-running-duration-p)))
      ;; A missing or non-numeric start time yields no segment.
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 2) (startedAt . "soon")
                          (segments ((time . 1005000) (text . "hi")))))))
      (should (null (dsh-bridge--view-turn-time-label "s1")))
      (should-not (dsh-bridge--view-running-duration-p))
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 2)
                          (segments ((time . 1005000) (text . "hi")))))))
      (should (null (dsh-bridge--view-turn-time-label "s1")))
      ;; A settled turn shows its end clock and never ticks, with the
      ;; ticker on or off.
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                          (endedAt . 1600000000000) (reason . "completed")
                          (segments)))))
      (should (string-prefix-p "done " (dsh-bridge--view-turn-time-label "s1")))
      (should-not (dsh-bridge--view-running-duration-p))
      (let ((dsh-bridge-view-elapsed-ticker nil))
        (should (string-prefix-p "done "
                                 (dsh-bridge--view-turn-time-label "s1"))))
      ;; Browsing an older settled turn while the session runs a newer one
      ;; still describes the older turn, and does not tick.
      (setq-local dsh-bridge--session-status '(("s1" running . 1000000)))
      (setq-local dsh-bridge--view-turn 1)
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 1) (startedAt . 500) (endedAt . 900)
                          (reason . "completed") (segments))
                   ((turn . 2) (startedAt . 1000000)
                    (segments ((time . 1005000) (text . "hi")))))))
      (should (string-prefix-p "done " (dsh-bridge--view-turn-time-label "s1")))
      (should-not (dsh-bridge--view-running-duration-p))
      ;; A waiting turn without a cached record uses the tracker's start.
      (setq-local dsh-bridge--view-turn 3)
      (setq-local dsh-bridge--view-waiting t)
      (setq-local dsh-bridge--turns-cache nil)
      (should (equal (dsh-bridge--view-turn-time-label "s1") "1m 5s"))
      (should (dsh-bridge--view-running-duration-p))
      ;; With the ticker off, waiting also has no time segment.
      (let ((dsh-bridge-view-elapsed-ticker nil))
        (should (null (dsh-bridge--view-turn-time-label "s1")))
        (should-not (dsh-bridge--view-running-duration-p)))
      ;; A cached settled record with no end time stays settled even while
      ;; the view is waiting; it must not borrow the tracker's start.
      (setq-local dsh-bridge--view-turn 2)
      (setq-local dsh-bridge--turns-cache
                '(("s1" 1 ((turn . 2) (startedAt . 1000000)
                          (reason . "interrupted") (segments)))))
      (should (null (dsh-bridge--view-turn-time-label "s1")))
      (should-not (dsh-bridge--view-running-duration-p)))))

(ert-deftest dsh-bridge-turn-boundary-echo ()
  "Turn boundaries echo when the session has no visible DSH-View ('is
running...' on turn-start, the reason phrase on turn-complete), are suppressed
while a visible window shows that session's DSH-View (the view itself shows the
boundary), and never echo when `dsh-bridge-turn-boundary-echo' is nil."
  (when (get-buffer dsh-bridge-view-buffer-name) (kill-buffer dsh-bridge-view-buffer-name))
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge-turn-boundary-echo t)
        (dsh-bridge-turn-complete 'refetch)
        (window (selected-window))
        (previous (window-buffer (selected-window)))
        (msg nil))
    (cl-letf (((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args))))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore)
              ((symbol-function 'run-at-time) (lambda (&rest _))))
      (unwind-protect
          (progn
            ;; Make sure no earlier test's buffer occupies the window.
            (set-window-buffer window (get-buffer-create " *dsh-bridge-echo-test*"))
            ;; No visible view: both boundaries echo.
            (dsh-bridge--notification-handle-events
             '(((kind . "turn-start") (sessionId . "s1") (time . 1))))
            (should (string-match-p "is running..." msg))
            (setq msg nil)
            (dsh-bridge--notification-handle-events
             '(((kind . "turn-complete") (sessionId . "s1") (reason . "completed"))))
            (should (string-match-p "T" msg))
            (should (string-match-p "completed" msg))
            ;; A visible DSH-View of s1 suppresses the echo as redundant.
            (setq msg nil)
            (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
              (dsh-bridge-view-mode)
              (setq-local dsh-bridge--view-content-session "s1"))
            (set-window-buffer window (get-buffer dsh-bridge-view-buffer-name))
            (dsh-bridge--notification-handle-events
             '(((kind . "turn-start") (sessionId . "s1") (time . 2))))
            (should-not msg)
            (dsh-bridge--notification-handle-events
             '(((kind . "turn-complete") (sessionId . "s1") (reason . "completed"))))
            (should-not msg)
            ;; Hidden again, the echo returns; the option off wins either way.
            (set-window-buffer window (get-buffer " *dsh-bridge-echo-test*"))
            (kill-buffer dsh-bridge-view-buffer-name)
            (dsh-bridge--notification-handle-events
             '(((kind . "turn-start") (sessionId . "s1") (time . 3))))
            (should (string-match-p "is running..." msg))
            (setq msg nil)
            (let ((dsh-bridge-turn-boundary-echo nil))
              (dsh-bridge--notification-handle-events
               '(((kind . "turn-complete") (sessionId . "s1") (reason . "completed"))))
              (should-not msg)))
        (set-window-buffer window previous)
        (when (get-buffer " *dsh-bridge-echo-test*")
          (kill-buffer " *dsh-bridge-echo-test*"))
        (when (get-buffer dsh-bridge-view-buffer-name)
          (kill-buffer dsh-bridge-view-buffer-name))))))

(ert-deftest dsh-bridge-send-text-optimistic-running ()
  "A successful send marks the session running before any SSE turn-start frame,
re-renders the surfaces, and announces it."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (msg nil)
        (rendered nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_m _p _pl) (list nil "{\"sessionId\":\"s1\"}" 200)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args))))
              ((symbol-function 'dsh-bridge--status-event-render)
               (lambda (id) (push id rendered)))
              ((symbol-function 'dsh-bridge--prompt-history-record-send) #'ignore))
      (dsh-bridge-test--with-prompt-session "s1"
        (dsh-bridge-send-text "hello")))
    (should (eq (dsh-bridge--status-state "s1") 'running))
    (should (equal rendered '("s1")))
    (should (string-match-p "prompt sent" msg))))

(ert-deftest dsh-bridge-prompt-buffer-same-session-keeps-draft ()
  "Preparing a prompt buffer for the session it is already bound to
keeps an unsent draft (modified text) without asking, but silently
erases text kept from a previous send (unmodified, already processed),
so a fresh composition starts empty."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore)
            ((symbol-function 'y-or-n-p) (lambda (_) (error "should not ask"))))
    (let ((buf (dsh-bridge--prompt-buffer "s1")))
      (with-current-buffer buf
	(insert "unsent text"))
      ;; An unsent (modified) draft is kept.
      (should (eq (dsh-bridge--prompt-buffer "s1") buf))
      (with-current-buffer buf
	(should (equal (buffer-string) "unsent text"))
	(set-buffer-modified-p nil))
      ;; Text kept from a previous send (unmodified) is erased.
      (dsh-bridge--prompt-buffer "s1")
      (with-current-buffer buf
	(should (equal (buffer-string) "")))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-buffer-other-session-keeps-draft ()
  "An unsent draft is never discarded when preparing another session.
An unmodified buffer is reused and cleared silently.  A modified draft is
left in a session-named buffer and a fresh session-named buffer is created
for the other session, without asking for confirmation."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore)
	    ((symbol-function 'y-or-n-p)
	     (lambda (_) (error "should not ask"))))
    (with-current-buffer (dsh-bridge--prompt-buffer "s1")
      (insert "kept from a previous send")
      (set-buffer-modified-p nil))
    ;; Unmodified text is erased silently, and the buffer rebinds.
    (with-current-buffer (dsh-bridge--prompt-buffer "s2")
      (should (equal (buffer-string) ""))
      (should (equal dsh-bridge--prompt-session "s2"))
      (insert "unsent text for s2"))
    ;; The modified s2 draft stays in its session-named buffer, and a
    ;; fresh session-named buffer opens for s1.
    (let ((new (dsh-bridge--prompt-buffer "s1"))
	  (s2-buffer (get-buffer "*DSH-Prompt: s2*")))
      (should-not (eq new s2-buffer))
      (should (equal (buffer-name new) "*DSH-Prompt: s1*"))
      (should (buffer-live-p s2-buffer))
      (with-current-buffer new
	(should (equal (buffer-string) ""))
	(should (equal dsh-bridge--prompt-session "s1")))
      (with-current-buffer s2-buffer
	(should (equal (buffer-string) "unsent text for s2"))
	(should (equal dsh-bridge--prompt-session "s2"))
	(should (buffer-modified-p)))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-buffer-reuses-renamed-buffer ()
  "Selection ignores buffer names: an unmodified prompt buffer is reused
for another session even when the user renamed it, while a draft is never
reused and a fresh buffer is named for its session."
  (dsh-bridge-test--kill-prompt-buffer)
  (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
    (dsh-bridge-prompt-mode)
    (setq-local dsh-bridge--prompt-session "s1")
    (rename-buffer "prompt-s1" t))
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore))
    (should (eq (dsh-bridge--prompt-buffer "s1") (get-buffer "prompt-s1")))
    ;; No draft: the same buffer is reused for s2.
    (should (eq (dsh-bridge--prompt-buffer "s2") (get-buffer "prompt-s1")))
    (with-current-buffer "prompt-s1"
      (should (equal dsh-bridge--prompt-session "s2")))
    ;; A draft there forces a fresh session-named buffer for s3.
    (with-current-buffer "prompt-s1"
      (insert "draft")
      (set-buffer-modified-p t))
    (let ((new (dsh-bridge--prompt-buffer "s3")))
      (should-not (eq new (get-buffer "prompt-s1")))
      (should (equal (buffer-name new) "*DSH-Prompt: s3*")))
    (with-current-buffer "prompt-s1"
      (should (equal dsh-bridge--prompt-session "s2"))
      (should (equal (buffer-string) "draft"))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-binds-effective-session ()
  "`dsh-bridge-prompt' prepares the prompt buffer for the current buffer's
effective session (the dispatcher's `r' continues the shown conversation)."
  (let ((dsh-bridge-pinned-target "target")
        (got nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "shown")
      (cl-letf (((symbol-function 'dsh-bridge--prompt-buffer)
                 (lambda (id) (setq got id)
                         (get-buffer-create dsh-bridge-prompt-buffer-name)))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (dsh-bridge-prompt)))
    (should (equal got "shown"))
    (kill-buffer dsh-bridge-prompt-buffer-name)))

(ert-deftest dsh-bridge-replies-changed-refills-following ()
  "A replies-changed frame appends the new segment to the shown turn of every
turn-following view; the frame runs one turn-cache refresh (one `/turns'
round-trip) and no per-view request."
  (let* ((dsh-bridge--turns-cache nil)
         (before (dsh-bridge-test--view-turn 7 7000000
                  (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (after (dsh-bridge-test--view-turn 7 7000000
                 (list (dsh-bridge-test--view-segment "old" 7001000 1)
                       (dsh-bridge-test--view-segment "new" 7002000 2))))
         (requests 0))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-follow t)
      (dsh-bridge--view-fill "s1" before nil t))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_t _r fn &rest args) (apply fn args)))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path _payload)
                 (setq requests (1+ requests))
                 (should (equal method "GET"))
                 (should (equal path "/turns?sessionId=s1"))
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns (list after)))))))
      (dsh-bridge--notification-handle-events
       '(((kind . "replies-changed") (sessionId . "s1"))))
      (should (= requests 1))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render after)))))))

(ert-deftest dsh-bridge-replies-changed-refills-all-following-views ()
  "Every DSH-View buffer following the session is refilled, not just one; a
non-following view of the same session is left alone.  The frame fetches the
turn list once for all views (the shared cache refresh), never once per
following view."
  (let* ((dsh-bridge--turns-cache nil)
         (before (dsh-bridge-test--view-turn 7 7000000
                  (list (dsh-bridge-test--view-segment "old" 7001000 1))))
         (after (dsh-bridge-test--view-turn 7 7000000
                 (list (dsh-bridge-test--view-segment "old" 7001000 1)
                       (dsh-bridge-test--view-segment "new" 7002000 2))))
         (requests 0))
    (dolist (buf (list dsh-bridge-view-buffer-name "*dsh-bridge-output-2*"))
      (with-current-buffer (get-buffer-create buf)
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (setq-local dsh-bridge--view-follow t)
        (dsh-bridge--view-fill "s1" before nil t)))
    (with-current-buffer (get-buffer-create "*dsh-bridge-output-3*")
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((inhibit-read-only t)) (erase-buffer) (insert "browsing")))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_t _r fn &rest args) (apply fn args)))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (setq requests (1+ requests))
                 (cons 200 (list (cons 'sessionId "s1")
                                 (cons 'turns (list after)))))))
      (dsh-bridge--notification-handle-events
       '(((kind . "replies-changed") (sessionId . "s1"))))
      (should (= requests 1))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render after))))
      (with-current-buffer "*dsh-bridge-output-2*"
        (should (equal (buffer-string) (dsh-bridge-test--view-turn-render after))))
      (with-current-buffer "*dsh-bridge-output-3*"
        (should (equal (buffer-string) "browsing"))))
    (dolist (b (list dsh-bridge-view-buffer-name "*dsh-bridge-output-2*"
                     "*dsh-bridge-output-3*"))
      (when (buffer-live-p (get-buffer b))
        (kill-buffer b)))))

(ert-deftest dsh-bridge-turn-complete-refetch-one-fetch ()
  "The deferred turn-complete refetch fills every shown, non-browsing view
with the completed turn — appending its closing divider — fetching `/turns'
once for all of them."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil)
        (fetches 0))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((inhibit-read-only t)) (erase-buffer) (insert "old-1")))
    (with-current-buffer (get-buffer-create "*dsh-bridge-output-2*")
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-follow t)
      (let ((inhibit-read-only t)) (erase-buffer) (insert "old-2")))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (setq fetches (1+ fetches))
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"turns\":["
                                  "{\"turn\":7,\"startedAt\":7000000,"
                                  "\"endedAt\":7003000,\"reason\":\"completed\","
                                  "\"segments\":[{\"text\":\"new\","
                                  "\"time\":7001000,\"step\":1}]}]}")
                          200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1")
      (should (= fetches 1))
      (dolist (b (list dsh-bridge-view-buffer-name "*dsh-bridge-output-2*"))
        (with-current-buffer b
          ;; The completed turn renders with its closing elapsed divider.
          (should (equal (buffer-string) "new\n\n")))))
    (dolist (b (list dsh-bridge-view-buffer-name "*dsh-bridge-output-2*"))
      (when (buffer-live-p (get-buffer b))
        (kill-buffer b)))))

(ert-deftest dsh-bridge-turn-complete-refetch-waiting-newer ()
  "A view waiting on a just-sent prompt accepts the completion refetch's
content when the completed turn is genuinely newer than the pre-send one:
the reply replaces the `(running...)' placeholder and the waiting state ends."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil)
        (calls 0))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2)
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder)))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (setq calls (1+ calls))
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"turns\":["
                                  "{\"turn\":3,\"startedAt\":3000000,"
                                  "\"endedAt\":3009000,\"reason\":\"completed\","
                                  "\"segments\":[{\"text\":\"the reply\","
                                  "\"time\":3001000,\"step\":1}]}]}")
                          200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1")
      (should (= calls 1))
      (with-current-buffer dsh-bridge-view-buffer-name
        ;; Turn 3 is newer than the pre-send turn 2: accepted.
        (should (equal (buffer-string) "the reply\n\n"))
        (should (equal dsh-bridge--view-turn 3))
        (should (null dsh-bridge--view-waiting))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-refetch-waiting-textless-blanks ()
  "When the sent turn completes without producing any newer content, the
completion refetch clears the waiting view to blank (idle) rather than
resurrecting the pre-send turn: `(running...)' gives way to nothing."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2))
    ;; The response still names turn 2 as newest: no newer content was ever
    ;; committed, so the turn was textless.
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_method _path _payload)
                 (list nil
                          (concat "{\"sessionId\":\"s1\",\"turns\":["
                                  "{\"turn\":2,\"startedAt\":2000000,"
                                  "\"endedAt\":2009000,\"reason\":\"completed\","
                                  "\"segments\":[{\"text\":\"old\","
                                  "\"time\":2001000,\"step\":1}]}]}")
                          200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) ""))
      (should (null dsh-bridge--view-turn))
      (should (null dsh-bridge--view-waiting)))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-refetch-blocked-note ()
  "A `blocked' turn, absent from `/turns', becomes an explicit terminal note.
Without it the waiting view would keep its placeholder while the status glyph
already reads idle."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2)
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder)))
    ;; The blocked turn is turn 3; `/turns' still names turn 2 as newest.
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (list nil
                       (concat "{\"sessionId\":\"s1\",\"turns\":["
                               "{\"turn\":2,\"startedAt\":2000000,"
                               "\"endedAt\":2009000,\"reason\":\"completed\","
                               "\"segments\":[{\"text\":\"old\","
                               "\"time\":2001000,\"step\":1}]}]}")
                       200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1" "blocked" 3))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (string-match-p "blocked" (buffer-string)))
      (should (null dsh-bridge--view-waiting))
      ;; The rejected turn stays the display anchor even though `/turns'
      ;; does not hold it; navigation starts from it rather than an empty view.
      (should (equal dsh-bridge--view-turn 3))
      (should-not dsh-bridge--view-provenance)
      (should (text-property-any (point-min) (point-max)
                                 'dsh-bridge-turn-marker t)))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-refetch-blocked-activity-note ()
  "A `blocked' turn synthesized into `/turns' still yields the terminal note.
The host names an activity-bearing blocked turn through a synthetic record
with empty `segments'; with activity rendering off that record renders
nothing, so the waiting view must fall through to the blocked note rather
than go blank.  With the toggle on the same record fills normally, showing
its activity lines."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil)
        (response
         (concat "{\"sessionId\":\"s1\",\"turns\":["
                 "{\"turn\":3,\"startedAt\":3000000,"
                 "\"endedAt\":3009000,\"reason\":\"blocked\","
                 "\"segments\":[],"
                 "\"activity\":[{\"kind\":\"thinking\","
                 "\"summary\":\"checking the gate\",\"seq\":10,"
                 "\"ord\":0,\"step\":1,\"time\":3000100}]}]}")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2)
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder)))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil response 200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      ;; Toggle off: the synthetic record renders nothing, so the waiting
      ;; view falls through to the explicit blocked note.
      (with-current-buffer dsh-bridge-view-buffer-name
        (setq-local dsh-bridge--view-activity nil))
      (dsh-bridge--turn-complete-refetch "s1" "blocked" 3)
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "blocked" (buffer-string)))
        (should-not (string-match-p "checking the gate" (buffer-string)))
        (should (null dsh-bridge--view-waiting))
        (should (equal dsh-bridge--view-turn 3))
        (should-not dsh-bridge--view-provenance))
      ;; Toggle on: the same record fills and shows its activity lines.
      (with-current-buffer dsh-bridge-view-buffer-name
        (dsh-bridge--view-waiting-fill "s1" 2)
        (setq-local dsh-bridge--view-activity t))
      (dsh-bridge--turn-complete-refetch "s1" "blocked" 3)
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "checking the gate" (buffer-string)))
        (should-not (string-match-p "(blocked" (buffer-string)))
        (should (equal dsh-bridge--view-turn 3))
        (should (null dsh-bridge--view-waiting))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-keeps-following-view-content ()
  "A settled record that renders nothing does not blank a following view.
The host serves a synthetic activity-only record for a turn that produced no
text; with activity rendering off that record has no body and no suffix, so
the refill must leave the previously displayed turn alone (filling it would
erase the view).  With the toggle on the same record fills and shows its
activity."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil)
        (response
         (concat "{\"sessionId\":\"s1\",\"turns\":["
                 "{\"turn\":2,\"startedAt\":2000000,"
                 "\"endedAt\":2009000,\"reason\":\"completed\","
                 "\"segments\":[],"
                 "\"activity\":[{\"kind\":\"tool-call\",\"name\":\"read\","
                 "\"summary\":\"a.ts\",\"callId\":\"c1\",\"seq\":10,"
                 "\"ord\":0,\"step\":1,\"time\":2000100}]},"
                 "{\"turn\":1,\"startedAt\":1000000,"
                 "\"endedAt\":1000900,\"reason\":\"completed\","
                 "\"segments\":[{\"text\":\"first reply\","
                 "\"time\":1000100,\"step\":1}]}]}")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-activity nil)
      (dsh-bridge--view-fill "s1" (dsh-bridge-test--view-turn
                                   1 1000000
                                   (list (dsh-bridge-test--view-segment
                                          "first reply" 1000100 1))
                                   1000900)
                             nil t)
      (setq-local dsh-bridge--view-follow t))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (list nil response 200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      ;; Toggle off: the empty record must not replace the shown turn.
      (dsh-bridge--turn-complete-refetch "s1" "completed" 2)
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (equal dsh-bridge--view-turn 1))
        (should (string-match-p "first reply" (buffer-string))))
      ;; Toggle on: the same record renders its activity and fills.
      (with-current-buffer dsh-bridge-view-buffer-name
        (setq-local dsh-bridge--view-activity t))
      (dsh-bridge--turn-complete-refetch "s1" "completed" 2)
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (equal dsh-bridge--view-turn 2))
        (should (string-match-p "read" (buffer-string)))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-follow-refill-keeps-content-on-empty-record ()
  "A following view is not blanked by a newest record that renders nothing."
  (let* ((one (dsh-bridge-test--view-turn
               1 1000000
               (list (dsh-bridge-test--view-segment "first reply" 1000100 1)) 1000900))
         (empty (dsh-bridge-test--view-turn
                 2 2000000 nil 2000900 "completed" nil
                 (list (dsh-bridge-test--view-tool-call "read" "a.ts" "c1" 11 1 2000200))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list empty one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-activity nil)
      (dsh-bridge--view-fill "s1" one nil t)
      (setq-local dsh-bridge--view-follow t)
      (dsh-bridge--view-follow-refill "s1")
      (should (equal dsh-bridge--view-turn 1))
      (should (string-match-p "first reply" (buffer-string)))
      ;; With activity on, the same record renders and fills.
      (setq-local dsh-bridge--view-activity t)
      (dsh-bridge--view-follow-refill "s1")
      (should (equal dsh-bridge--view-turn 2))
      (should (string-match-p "read" (buffer-string))))))

(ert-deftest dsh-bridge-view-blocked-fill-names-archived ()
  "The blocked note names the archived cause when the session is archived."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (live . t) (archived . t) (title . "Arch")))))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" nil)
      (dsh-bridge--view-blocked-fill "s1")
      (should (string-match-p "archived" (buffer-string)))
      (should (null dsh-bridge--view-waiting))
      (should (equal dsh-bridge--view-turn 1))
      (should-not dsh-bridge--view-provenance)
      (should (text-property-any (point-min) (point-max)
                                 'dsh-bridge-turn-marker t)))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-blocked-fill-anchors-navigation ()
  "M-p from a blocked note starts from the rejected turn, not an empty view.
The rejected turn is absent from the cached list, so the existing
\"number not in the list\" rule steps to the newest cached turn; a nil
displayed turn would instead take the empty-view position and skip it."
  (let* ((turns (list (dsh-bridge-test--view-turn
                       2 2000000
                       (list (dsh-bridge-test--view-segment "newest" 2001000 1))
                       2009000)
                      (dsh-bridge-test--view-turn
                       1 1000000
                       (list (dsh-bridge-test--view-segment "older" 1001000 1))
                       1009000)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache turns))
         (dsh-bridge--session-status nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      ;; The waiting view has sent turn 3; the rejected turn consumes it.
      (dsh-bridge--view-waiting-fill "s1" 2)
      (dsh-bridge--view-blocked-fill "s1")
      (should (equal dsh-bridge--view-turn 3))
      (cl-letf (((symbol-function 'dsh-bridge--view-turns-refresh)
                 (lambda (&optional _) turns)))
        (dsh-bridge-view-previous-reply))
      (should (equal dsh-bridge--view-turn 2))
      (should (string-match-p "newest" (buffer-string)))
      (kill-buffer (current-buffer)))))

(ert-deftest dsh-bridge-turn-complete-refetch-browsing-ended-turn ()
  "A browse parked on the turn that just ended drops its running marker.
The refresh re-fills the displayed record in place, so the content, the
browse state and point are all preserved."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-fill
       "s1"
       '((turn . 3) (startedAt . 3000000)
         (segments . (((text . "the reply") (time . 3001000) (step . 1)))))
       nil t t)
      ;; `M-p'/`M-n' leave the view browsing, not following.
      (setq-local dsh-bridge--view-browsing t)
      (setq-local dsh-bridge--view-follow nil)
      (should (equal (buffer-string) "the reply\n\n(continuing...)"))
      (goto-char 4))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (list nil
                       (concat "{\"sessionId\":\"s1\",\"turns\":["
                               "{\"turn\":3,\"startedAt\":3000000,"
                               "\"endedAt\":3009000,\"reason\":\"aborted\","
                               "\"segments\":[{\"text\":\"the reply\","
                               "\"time\":3001000,\"step\":1}]}]}")
                       200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) "the reply\n\n"))
      (should dsh-bridge--view-browsing)
      (should (null dsh-bridge--view-follow))
      (should (= (point) 4)))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-refetch-browsing-other-turn ()
  "A browse parked on a different turn is left untouched by a completion.
Refreshing it would yank the reader to the completing turn."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-fill
       "s1"
       '((turn . 2) (startedAt . 2000000) (endedAt . 2009000)
         (reason . "completed")
         (segments . (((text . "older") (time . 2001000) (step . 1)))))
       nil t t)
      (setq-local dsh-bridge--view-browsing t)
      (setq-local dsh-bridge--view-follow nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (list nil
                       (concat "{\"sessionId\":\"s1\",\"turns\":["
                               "{\"turn\":3,\"startedAt\":3000000,"
                               "\"endedAt\":3009000,\"reason\":\"aborted\","
                               "\"segments\":[{\"text\":\"newer\","
                               "\"time\":3001000,\"step\":1}]}]}")
                       200)))
              ((symbol-function 'dsh-bridge--status-set) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      (dsh-bridge--turn-complete-refetch "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) "older\n\n"))
      (should dsh-bridge--view-browsing)
      (should (equal dsh-bridge--view-turn 2)))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-act-refetches-browsing-view ()
  "A browsing view still routes through the completion refetch, not the
cache-only refresh: the refetch is what drops a stale marker from the
ended turn, and it leaves an unparked browse alone per view."
  (let ((dsh-bridge-turn-complete 'refetch)
        (scheduled nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-browsing t)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_secs _repeat function &rest args)
                   (push (cons function args) scheduled)))
                ((symbol-function 'dsh-bridge--view-displayed-p)
                 (lambda (&rest _) t)))
        (dsh-bridge--turn-complete-act "s1" "aborted"))
      (should (memq #'dsh-bridge--turn-complete-refetch
                    (mapcar #'car scheduled)))
      ;; The user hook runs from its own timer, not in the SSE filter.
      (should (memq #'dsh-bridge--turn-complete-notify
                    (mapcar #'car scheduled))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-turn-complete-functions-receive-the-turn-facts ()
  "The completion hook is scheduled with the frame's facts, whatever the
refill policy says.  Each function is called with the session id, the
host's reason string, and a display-ready message naming the session and
outcome."
  (let ((dsh-bridge-turn-complete nil)
        (dsh-bridge-turn-boundary-echo nil)
        (dsh-bridge--sessions-cache nil)
        (scheduled nil)
        (calls nil)
        (failure '((code . "AUTH") (message . "bad key"))))
    (let ((dsh-bridge-turn-complete-functions
           (list (lambda (session-id reason message)
                   (push (list session-id reason message) calls)))))
      (cl-labels ((run (reason turn failure)
                    (setq scheduled nil)
                    (cl-letf (((symbol-function 'run-at-time)
                               (lambda (_secs _repeat function &rest args)
                                 (push (cons function args) scheduled))))
                      (dsh-bridge--turn-complete-act "s1" reason turn failure))
                    (let ((entry
                           (seq-find
                            (lambda (candidate)
                              (eq (car candidate)
                                  #'dsh-bridge--turn-complete-notify))
                            scheduled)))
                      (should entry)
                      (apply (car entry) (cdr entry)))))
        (run "error" 7 failure)
        (run "completed" 7 nil)))
    (should (equal calls
                   (list (list "s1" "completed" "session \"s1\" completed")
                         (list "s1" "error"
                               (concat "session \"s1\" failed "
                                       "\u2014 API key is invalid")))))))


(ert-deftest dsh-bridge-view-follow-refill-waiting-gate ()
  "A waiting view is refilled by `replies-changed' only with a turn newer than
the pre-send one: a still-running pre-send turn (or nothing newer) keeps the
`(running...)' placeholder and the waiting state; a newer turn replaces it.
A fresh waiting view (no pre-send turn) accepts any committed turn but keeps
the placeholder when the cache holds none."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--turns-cache nil))
    ;; Case 1: the cache's newest is still the pre-send turn 2 (open, no new
    ;; content committed): the placeholder survives the refill.
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (dsh-bridge--view-waiting-fill "s1" 2))
    (let ((dsh-bridge--turns-cache
           (dsh-bridge-test--view-cache
            (list (dsh-bridge-test--view-turn 2 2000000
                    (list (dsh-bridge-test--view-segment "old" 2001000 1)))))))
      (dsh-bridge--view-follow-refill "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder))
      (should (eq dsh-bridge--view-waiting t))
      (should (equal dsh-bridge--view-turn 3)))
    ;; Case 2: a newer turn (3) has started producing: it replaces the
    ;; placeholder and clears the waiting state.  The header's position is
    ;; computed after the placeholder ends, so `(k/n)' appears immediately
    ;; rather than only on the next ticker repaint.
    (let ((dsh-bridge--turns-cache
           (dsh-bridge-test--view-cache
            (list (dsh-bridge-test--view-turn 3 3000000
                    (list (dsh-bridge-test--view-segment "fresh" 3001000 1)))))))
      (dsh-bridge--view-follow-refill "s1")
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (equal (buffer-string) "fresh\n\n(continuing...)"))
        (should (null dsh-bridge--view-waiting))
        (should (string-match-p "latest/1" (dsh-bridge--view-header-line)))))
    ;; Case 3: a fresh session (waiting for turn 1, no pre-send turn) accepts
    ;; the first committed turn — there is no earlier turn to reject.
    (with-current-buffer dsh-bridge-view-buffer-name
      (dsh-bridge--view-waiting-fill "s1" nil)
      (should (eq dsh-bridge--view-waiting t))
      (should (equal dsh-bridge--view-turn 1)))
    (let ((dsh-bridge--turns-cache
           (dsh-bridge-test--view-cache
            (list (dsh-bridge-test--view-turn 1 1000000
                    (list (dsh-bridge-test--view-segment "first" 1001000 1)))))))
      (dsh-bridge--view-follow-refill "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) "first\n\n(continuing...)"))
      (should (null dsh-bridge--view-waiting)))
    ;; Case 4: a fresh session with no committed turn has nothing to accept:
    ;; the placeholder survives (the guard requires a turn record).
    (with-current-buffer dsh-bridge-view-buffer-name
      (dsh-bridge--view-waiting-fill "s1" nil))
    (let ((dsh-bridge--turns-cache (dsh-bridge-test--view-cache nil)))
      (dsh-bridge--view-follow-refill "s1"))
    (with-current-buffer dsh-bridge-view-buffer-name
      (should (equal (buffer-string) dsh-bridge--view-running-placeholder))
      (should (eq dsh-bridge--view-waiting t))
      (should (equal dsh-bridge--view-turn 1)))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))))

(ert-deftest dsh-bridge-view-ticker-survives-view-kill ()
  "Killing one ticking DSH-View keeps the shared elapsed ticker for the
survivors; killing the last one leaves the timer to its next tick.
The kill hook runs while the dying buffer is still live and visible, so
its scan can only keep the timer, never cancel it: the last ticking
view's timer survives the kill and the tick that finds nothing ticking
cancels it."
  (let* ((record (dsh-bridge-test--view-turn
                  1 1000 (list (dsh-bridge-test--view-segment "tick" 1000 1))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list record)))
         (dsh-bridge--session-status '(("s1" running . 1000)))
         (dsh-bridge--view-ticker-timer nil)
         (w2 (split-window))
         (w1 (selected-window)))
    (cl-letf (((symbol-function 'dsh-bridge--view-turns-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--apply-session-directory) #'ignore))
      ;; Real `dsh-bridge--view-fill' wiring: mode, state, and the local
      ;; kill hook that re-evaluates the shared ticker.  The displayed turn
      ;; is open, which is what makes the header tick.
      (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
        (dsh-bridge--view-fill "s1" record)
        (set-window-buffer w1 (current-buffer)))
      (with-current-buffer (get-buffer-create "*dsh-bridge-output-2*")
        (dsh-bridge--view-fill "s1" record)
        (set-window-buffer w2 (current-buffer))))
    (unwind-protect
        (progn
          (dsh-bridge--view-ticker-ensure)
          (should (timerp dsh-bridge--view-ticker-timer))
          ;; Kill one view: the hook's scan still sees the dying buffer, so
          ;; the survivor's ticker is kept, and the next tick re-arms it.
          (kill-buffer "*dsh-bridge-output-2*")
          (should (timerp dsh-bridge--view-ticker-timer))
          (dsh-bridge--view-ticker-tick)
          (should (timerp dsh-bridge--view-ticker-timer))
          ;; Kill the last ticking view: the hook's scan sees only the dying
          ;; buffer, so the timer outlives the kill until the next tick
          ;; finds nothing ticking and cancels it.
          (kill-buffer dsh-bridge-view-buffer-name)
          (should (timerp dsh-bridge--view-ticker-timer))
          (dsh-bridge--view-ticker-tick)
          (should-not (timerp dsh-bridge--view-ticker-timer)))
      (when (timerp dsh-bridge--view-ticker-timer)
        (cancel-timer dsh-bridge--view-ticker-timer))
      (dolist (b (list dsh-bridge-view-buffer-name "*dsh-bridge-output-2*"))
        (when (buffer-live-p (get-buffer b))
          (kill-buffer b)))
      (when (window-live-p w2)
        (delete-window w2)))))

;;; Ask-user questions: registry, awaiting glyph, and the question buffer.

(ert-deftest dsh-bridge-ask-user-arrive-and-glyph ()
  "An ask-user frame records a pending question, lights the awaiting glyph, and
spells out 'awaiting your answer' in the shown view header.  It creates no
question buffer — that is deferred to `dsh-bridge-answer' — and a repeat frame
for the same question id (the plugin's reconnect replay) refreshes the stored
copy silently instead of duplicating the registry entry."
  (let ((dsh-bridge--pending-questions nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (messages 0))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) (cl-incf messages)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ;; An arriving ask is asynchronous: it must not create, select,
              ;; or display any buffer, let alone move the user out of the
              ;; current one.
              ((symbol-function 'pop-to-buffer)
               (lambda (&rest _) (ert-fail "an arriving ask must not pop"))))
      (dsh-bridge--ask-user-arrive "s1" "q1" '(( (id . "q1") (question . "Go?") )))
      (dsh-bridge--ask-user-arrive "s1" "q1" '(( (id . "q1") (question . "Go? v2") ))))
    (should (equal messages 1))
    (should (equal (cdr (assoc "s1" dsh-bridge--pending-questions))
                   '("q1" ((id . "q1") (question . "Go? v2")))))
    (should-not (dsh-bridge--question-find-buffer "q1"))
    (let ((dsh-bridge-status-indicator 'emoji))
      (should (string= (dsh-bridge--status-glyph "s1") "💬")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (should (string-match-p "awaiting answer" (dsh-bridge--view-header-line))))
    ;; The user opened the question buffer (the `a' path) and then the turn
    ;; ended without a resolved frame: the defensive clear banners the live
    ;; buffer it finds, and only that one.
    (let ((pending (cdr (assoc "s1" dsh-bridge--pending-questions))))
      (dsh-bridge--question-buffer "s1" (car pending) (cdr pending)))
    (dsh-bridge-test--notification-turn-complete "s1")
    (with-current-buffer (dsh-bridge--question-find-buffer "q1")
      (should dsh-bridge--question-resolution)
      (should (string-match-p "no longer pending" (buffer-string))))
    (when (buffer-live-p (get-buffer dsh-bridge-view-buffer-name))
      (kill-buffer dsh-bridge-view-buffer-name))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-ask-user-arrive-message-names-current-binding ()
  "The arrival message names the key the current buffer actually binds
`dsh-bridge-answer' to, and falls back to \"M-x dsh-bridge-answer\" where the
command is unbound — the frame is handled from an arbitrary buffer."
  (let ((dsh-bridge--pending-questions nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (msg nil))
    (cl-letf (((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args))))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--view-await-refresh) #'ignore))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (dsh-bridge--ask-user-arrive "s1" "q1" '(((id . "q1") (question . "Go?"))))
        (should (string-match-p "(press a to answer)" msg)))
      (with-temp-buffer
        (fundamental-mode)
        (dsh-bridge--ask-user-arrive "s1" "q2" '(((id . "q2") (question . "Go?"))))
        (should (string-match-p "(press M-x dsh-bridge-answer to answer)" msg)))))
  (when (dsh-bridge--question-find-buffer "q1")
    (kill-buffer (dsh-bridge--question-find-buffer "q1")))
  (when (dsh-bridge--question-find-buffer "q2")
    (kill-buffer (dsh-bridge--question-find-buffer "q2"))))

(ert-deftest dsh-bridge-ask-user-arrive-replaces-superseded-request ()
  "One ask per session: a new request id replaces the stored one and announces
itself; a resolved frame naming the superseded id leaves the live ask alone;
resolving the live id retires the session's entry."
  (let ((dsh-bridge--pending-questions nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (messages 0))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) (cl-incf messages)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore))
      (dsh-bridge--ask-user-arrive "s1" "q1" '(((id . "q1") (question . "First?"))))
      (should (equal (cadr (assoc "s1" dsh-bridge--pending-questions)) "q1"))
      (dsh-bridge--ask-user-arrive "s1" "q2" '(((id . "q2") (question . "Second?"))))
      (should (equal messages 2))
      (should (equal (cdr (assoc "s1" dsh-bridge--pending-questions))
                     '("q2" ((id . "q2") (question . "Second?")))))
      (dsh-bridge--ask-user-resolved "s1" "q1" "answered")
      (should (equal (cadr (assoc "s1" dsh-bridge--pending-questions)) "q2"))
      (dsh-bridge--ask-user-resolved "s1" "q2" "answered")
      (should-not (assoc "s1" dsh-bridge--pending-questions)))))

(ert-deftest dsh-bridge-ask-user-resolved ()
  "A resolved frame retires the pending question and banners the question buffer.
The banner stands on its own line, the resolved buffer no longer claims the
session is waiting for an answer, and nothing jumps: the user did not act."
  (let ((dsh-bridge--pending-questions nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--exit-to-view)
               (lambda (&rest _) (ert-fail "a resolved-elsewhere frame must not jump"))))
      (dsh-bridge--ask-user-arrive "s1" "q1" '(( (id . "q1") (question . "Go?") )))
      ;; The user had opened the buffer (the `a' path) before it resolved
      ;; elsewhere; that open buffer is what gets bannered.
      (let ((pending (cdr (assoc "s1" dsh-bridge--pending-questions))))
        (dsh-bridge--question-buffer "s1" (car pending) (cdr pending)))
      (dsh-bridge--ask-user-resolved "s1" "q1" "answered"))
    (with-current-buffer (get-buffer "*dsh-bridge-question: T*")
      (should dsh-bridge--question-resolution)
      (should (string-match-p
               "\\`Query answered elsewhere (not in this buffer)\\.\n"
               (buffer-string)))
      (should-not (string-match-p "is waiting for your answer" (buffer-string))))
    (when (buffer-live-p (get-buffer "*dsh-bridge-question: T*"))
      (kill-buffer "*dsh-bridge-question: T*"))))

(ert-deftest dsh-bridge-ask-user-resolved-after-local-submit ()
  "A resolved frame that outruns the submit POST's own response banners the
buffer with what this buffer did — the answer was sent here, not elsewhere —
and the late response settling afterwards does not banner a second time."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (exited nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      ;; The POST is in flight: the host's resolved frame can outrun the
      ;; response, so the stub emits the frame before the request returns.
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p _payload)
                   (dsh-bridge--ask-user-resolved "s1" "q1" "answered")
                   (list nil "{\"accepted\":true}" 200)))
                ((symbol-function 'dsh-bridge--view-for-session)
                 (lambda (session-id) (cons 'view session-id)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (buffer &optional _window) (setq exited buffer))))
        (dsh-bridge--question-submit)
        (should dsh-bridge--question-resolution)
        (should-not (string-match-p "answered elsewhere" (buffer-string)))
        (should (string-match-p "\\`Your answer was sent\\.\n" (buffer-string)))
        (should-not (string-match-p "is waiting for your answer" (buffer-string)))
        ;; A re-render of the resolved buffer keeps the banner and the header out.
        (dsh-bridge--question-render)
        (should (string-match-p "\\`Your answer was sent\\.\n" (buffer-string)))
        (should-not (string-match-p "is waiting for your answer" (buffer-string)))
        ;; The response settling afterwards must not banner again, and now
        ;; performs the explicit exit to the session's view.
        (should (equal (how-many "Your answer was sent\\." (point-min) (point-max)) 1))
        (should (equal exited '(view . "s1")))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-ask-user-resolved-cancelled ()
  "A resolved frame with outcome \"cancelled\" banners the question buffer as
cancelled — not \"answered elsewhere\" — and retires the pending question
without jumping."
  (let ((dsh-bridge--pending-questions nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--exit-to-view)
               (lambda (&rest _) (ert-fail "a cancelled frame must not jump"))))
      (dsh-bridge--ask-user-arrive "s1" "q1" '(( (id . "q1") (question . "Go?") )))
      (let ((pending (cdr (assoc "s1" dsh-bridge--pending-questions))))
        (dsh-bridge--question-buffer "s1" (car pending) (cdr pending)))
      (dsh-bridge--ask-user-resolved "s1" "q1" "cancelled")
      (should (null dsh-bridge--pending-questions)))
    (with-current-buffer (get-buffer "*dsh-bridge-question: T*")
      (should dsh-bridge--question-resolution)
      (should (string-match-p
               "\\`Query cancelled\\.\n"
               (buffer-string)))
      (should-not (string-match-p "answered elsewhere" (buffer-string)))
      (should-not (string-match-p "is waiting for your answer" (buffer-string))))
    (when (buffer-live-p (get-buffer "*dsh-bridge-question: T*"))
      (kill-buffer "*dsh-bridge-question: T*"))))

(defun dsh-bridge-test--pending-ask (session question)
  "A `dsh-bridge--pending-questions' registry with one QUESTION for SESSION."
  (list (cons session
              (cons "q1"
                    (list (list (cons 'id "q1") (cons 'question question)))))))

(defun dsh-bridge-test--answer-note-text (session)
  "The recorded answered-note text for SESSION, or nil."
  (plist-get (cdr (assoc session dsh-bridge--view-answer-notes)) :text))

(ert-deftest dsh-bridge-view-awaiting-tail ()
  "While SESSION-ID has a pending ask-user question, a running turn's tail
reads as the awaiting note instead of `(continuing...)', naming the live
`dsh-bridge-answer' binding without repeating the question text; completion
drops the tail."
  (let* ((open (dsh-bridge-test--view-turn 7 7000000
                (list (dsh-bridge-test--view-segment "progress" 7001000 1))))
         (done (dsh-bridge-test--view-turn 7 7000000
                (list (dsh-bridge-test--view-segment "progress" 7001000 1))
                8000000 "completed")))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((dsh-bridge--pending-questions
             (dsh-bridge-test--pending-ask "s1" "Approve this plan?")))
        (let ((rendered (dsh-bridge-test--view-turn-render open "s1")))
          (should (string-prefix-p "progress\n\n" rendered))
          (should (string-match-p "Awaiting response: press a" rendered))
          ;; The question text itself belongs to the question buffer.
          (should-not (string-match-p "Approve this plan?" rendered))
          (should-not (string-match-p "(continuing\\.\\.\\.)" rendered))
          (should (text-property-any 0 (length rendered)
                                     'face 'dsh-bridge-view-awaiting-face rendered)))
        ;; The same turn without a pending ask keeps the continuing marker.
        (let ((dsh-bridge--pending-questions nil))
          (should (string-match-p "(continuing\\.\\.\\.)"
                                  (dsh-bridge-test--view-turn-render open "s1")))))
      ;; A completed turn shows no tail even while a question is pending.
      (let ((dsh-bridge--pending-questions
             (dsh-bridge-test--pending-ask "s1" "Approve this plan?")))
        (should (equal (dsh-bridge-test--view-turn-render done "s1") "progress\n\n"))))))

(ert-deftest dsh-bridge-view-awaiting-note-variants ()
  "The awaiting note names the answer key and, for a batch, the question count;
the question text itself is left to the question buffer."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (setq-local dsh-bridge--view-content-session "s1")
    ;; One question: the key alone, quoted from the view's own map, so it is
    ;; the real `a' binding; the note's text properties are not asserted.
    (let ((dsh-bridge--pending-questions
           (dsh-bridge-test--pending-ask "s1" "Approve this plan?")))
      (should (equal (substring-no-properties (dsh-bridge--view-awaiting-note "s1"))
                     "(Awaiting response: press a to view and answer)")))
    ;; Several questions under one ask: the count tells the user what to expect.
    (let ((dsh-bridge--pending-questions
           (list (cons "s1"
                       (cons "q1"
                             (list (list (cons 'id "q1") (cons 'question "One?"))
                                   (list (cons 'id "q2") (cons 'question "Two?"))))))))
      (should (string-match-p "Awaiting response \\[2 questions\\]: press a"
                              (dsh-bridge--view-awaiting-note "s1"))))
    ;; A question whose text is empty or whitespace reads the same.
    (let ((dsh-bridge--pending-questions
           (dsh-bridge-test--pending-ask "s1" "   ")))
      (should (string-match-p "Awaiting response: press a"
                              (dsh-bridge--view-awaiting-note "s1"))))))

(ert-deftest dsh-bridge-view-answer-note-shapes ()
  "The answered note summarizes the wire-shaped answers: selected labels and
custom text in order, a bare phrase when every question was skipped, and the
decline phrase only for a decline.  A multi-select answer may carry both a
custom answer and marked labels, and both are named."
  (let ((dsh-bridge--view-answer-notes nil)
        (dsh-bridge--turns-cache nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--question-session "s1")
      ;; One marked option.
      (dsh-bridge--view-answer-note-record
       (list (list (cons 'id "q1") (cons 'selected ["Go"]))))
      (should (equal (dsh-bridge-test--answer-note-text "s1")
                     "You answered “Go”"))
      ;; A multi-select custom answer supplements its marked labels.
      (dsh-bridge--view-answer-note-record
       (list (list (cons 'id "q1") (cons 'selected ["A" "B"]))
             (list (cons 'id "q2") (cons 'selected []) (cons 'custom "x"))))
      (should (equal (dsh-bridge-test--answer-note-text "s1")
                     "You answered “A, B, x”"))
      ;; Every question skipped is not a decline.
      (dsh-bridge--view-answer-note-record
       (list (list (cons 'id "q1") (cons 'selected []))))
      (should (equal (dsh-bridge-test--answer-note-text "s1") "You answered"))
      ;; A declined ask has no answers at all.
      (dsh-bridge--view-answer-note-record 'none)
      (should (equal (dsh-bridge-test--answer-note-text "s1")
                     "You declined to answer")))))

(ert-deftest dsh-bridge-view-answer-note-tail ()
  "After an ask is answered, a running turn's tail names the answer instead
of `(continuing...)'.  The park's next committed segment, a completed turn,
and the option being off all drop the note."
  (let* ((seg1 (dsh-bridge-test--view-segment "progress" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "more" 7002000 2))
         (open (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (grown (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (done (dsh-bridge-test--view-turn 7 7000000 (list seg1) 8000000 "completed"))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list open)))
         (dsh-bridge--view-answer-notes nil)
         (dsh-bridge--pending-questions nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--question-session "s1")
      (dsh-bridge--view-answer-note-record
       (list (list (cons 'id "q1") (cons 'selected ["Go"]))))
      (let ((rendered (dsh-bridge-test--view-turn-render open "s1")))
        (should (string-prefix-p "progress\n\n" rendered))
        (should (string-match-p "You answered “Go”" rendered))
        (should (string-match-p "continuing…" rendered))
        (should-not (string-match-p "(continuing\\.\\.\\.)" rendered))
        (should (text-property-any 0 (length rendered)
                                   'face 'dsh-bridge-view-answered-face rendered))
        (should (text-property-any 0 (length rendered)
                                   'dsh-bridge-turn-marker t rendered)))
      ;; The recorded segment baseline retires the note on its own, with no
      ;; notification frame: a new segment no longer matches.
      (let ((rendered (dsh-bridge-test--view-turn-render grown "s1")))
        (should-not (string-match-p "You answered" rendered))
        (should (string-match-p "(continuing\\.\\.\\.)" rendered)))
      ;; A completed turn ends cleanly, note or not.
      (should (equal (dsh-bridge-test--view-turn-render done "s1") "progress\n\n"))
      ;; A note recorded before any segment existed shows in the waiting
      ;; placeholder slot, where the turn list has nothing to match against.
      (let ((dsh-bridge--turns-cache nil))
        (dsh-bridge--view-answer-note-record
         (list (list (cons 'id "q1") (cons 'selected ["Go"]))))
        (should (string-match-p "You answered"
                                (dsh-bridge-test--view-turn-suffix 'new "s1"))))
      ;; The option suppresses the note entirely.
      (let ((dsh-bridge-view-answer-echo nil))
        (should (string-match-p "(continuing\\.\\.\\.)"
                                (dsh-bridge-test--view-turn-render open "s1")))))))

(ert-deftest dsh-bridge-view-answer-note-cleared-by-frames ()
  "A turn boundary, a committed reply, a completed turn, and a fresh question
each retire the answered note from the session registry."
  (let ((dsh-bridge--view-answer-notes nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--pending-questions nil))
    (cl-letf (((symbol-function 'run-at-time) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--models-event-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--view-turns-cache-refresh) #'ignore)
              ((symbol-function 'dsh-bridge--turn-complete-act) #'ignore)
              ((symbol-function 'dsh-bridge--ask-user-arrive) #'ignore)
              ((symbol-function 'dsh-bridge--view-await-refresh) #'ignore))
      (cl-labels ((fire (frame)
                    (setq dsh-bridge--view-answer-notes
                          '(("s1" :baseline :unknown :text "You answered")))
                    (dsh-bridge--notification-handle-events (list frame))
                    (should-not (assoc "s1" dsh-bridge--view-answer-notes))))
        (fire '((kind . "turn-start") (sessionId . "s1")))
        (fire '((kind . "replies-changed") (sessionId . "s1")))
        (fire '((kind . "turn-complete") (sessionId . "s1")))
        (fire '((kind . "ask-user") (sessionId . "s1") (questionId . "q1")
                (questions . (((id . "q1") (question . "Q?"))))))))))

(ert-deftest dsh-bridge-view-fill-splices-under-answer-note ()
  "A growing turn still splices while the answered note is active: the note
self-retires on the new segment and the earlier body stays byte-identical."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second" 7002000 2))
         (open (dsh-bridge-test--view-turn 7 7000000 (list seg1)))
         (grown (dsh-bridge-test--view-turn 7 7000000 (list seg1 seg2)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list open)))
         (dsh-bridge--view-answer-notes nil)
         (dsh-bridge--pending-questions nil)
         probe)
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--question-session "s1")
      (setq-local dsh-bridge--view-follow t)
      (dsh-bridge--view-fill "s1" open nil t)
      (dsh-bridge--view-answer-note-record
       (list (list (cons 'id "q1") (cons 'selected ["Go"]))))
      (dsh-bridge--view-fill "s1" open nil t t)
      (should (string-match-p "You answered" (buffer-string)))
      (setq probe (copy-marker 3))
      (goto-char (point-max))
      (dsh-bridge--view-fill "s1" grown nil t t)
      ;; The splice rewrote only the tail: the mid-body marker survived.
      (should (equal (marker-position probe) 3))
      (set-marker probe nil)
      (should (equal (buffer-string)
                     (dsh-bridge-test--view-turn-render grown "s1")))
      (should-not (string-match-p "You answered" (buffer-string))))))

(ert-deftest dsh-bridge-question-answer-note-records-and-clears ()
  "An accepted submit or decline records the view's answered note, naming the
selected label; a submit the host does not accept leaves no note behind."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--view-answer-notes nil)
        (dsh-bridge--turns-cache nil))
    (cl-labels ((answer (qid decline-p body)
                  (with-current-buffer
                      (dsh-bridge--question-buffer
                       "s1" qid
                       (list (list (cons 'id qid) (cons 'question "Go?")
                                   (cons 'options (list (list (cons 'label "Yes")))))))
                    (goto-char (point-min))
                    (re-search-forward "1\\. Yes")
                    (goto-char (line-beginning-position))
                    (dsh-bridge--question-toggle-at-point)
                    (cl-letf (((symbol-function 'dsh-bridge--http)
                               (lambda (_m _p _payload) (list nil body 200)))
                              ((symbol-function 'dsh-bridge--view-for-session)
                               (lambda (session-id)
                                 (get-buffer-create
                                  (format "*dsh-bridge-test-view-%s*" session-id))))
                              ((symbol-function 'dsh-bridge--exit-to-view)
                               (lambda (buffer &optional _window) buffer)))
                      (if decline-p
                          (dsh-bridge--question-decline)
                        (dsh-bridge--question-submit))))))
      (answer "q1" nil "{\"accepted\":true}")
      (should (equal (dsh-bridge-test--answer-note-text "s1")
                     "You answered “Yes”"))
      ;; The optimistic note is dropped when the host did not settle it.
      (answer "q2" nil "{\"accepted\":false,\"reason\":\"not-pending\"}")
      (should-not (assoc "s1" dsh-bridge--view-answer-notes))
      ;; A decline records its own note.
      (answer "q3" t "{\"accepted\":true}")
      (should (equal (dsh-bridge-test--answer-note-text "s1")
                     "You declined to answer")))
    (dolist (qid '("q1" "q2" "q3"))
      (when (dsh-bridge--question-find-buffer qid)
        (kill-buffer (dsh-bridge--question-find-buffer qid))))))

(ert-deftest dsh-bridge-answer-unbound-refuses ()
  "An unbound DSH-Prompt buffer refuses rather than guessing a target.
The command must not guess a last-active session, and a sole pending
question is not read as an implicit target."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--last-resolved-active '("s1" . "T"))
        (dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s2" "Q?"))
        (answered nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge--question-buffer)
                 (lambda (session &rest _) (setq answered session) (current-buffer)))
                ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
        (should-error (dsh-bridge-answer) :type 'user-error))
      (should-not answered))))

(ert-deftest dsh-bridge-answer-pinned-target-does-not-pin ()
  "The pinned target is a mutation target, never an answer target.
An unrelated buffer refuses even when the pinned target is itself the
session with a pending question."
  (let ((dsh-bridge-pinned-target "s9")
        (dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s9" "Q?"))
        (answered nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'dsh-bridge--question-buffer)
                 (lambda (session &rest _) (setq answered session) (current-buffer)))
                ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
        (should-error (dsh-bridge-answer) :type 'user-error))
      (should-not answered))))

(ert-deftest dsh-bridge-answer-unbound-several-pending-refuses ()
  "An unbound buffer refuses when several sessions have pending questions."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--pending-questions
         (append (dsh-bridge-test--pending-ask "s1" "One?")
                 (dsh-bridge-test--pending-ask "s2" "Two?"))))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (should-error (dsh-bridge-answer) :type 'user-error))))

(ert-deftest dsh-bridge-answer-explicit-session-not-widened ()
  "A view buffer's explicit session is respected, not replaced by a guess.
Session s1 has no interaction while s2 does; the command must report s1's
lack rather than answering s2's question."
  (let ((dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s2" "Q?"))
        (answered nil) (msg nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (cl-letf (((symbol-function 'dsh-bridge--question-buffer)
                 (lambda (session &rest _) (setq answered session) (current-buffer)))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge-answer))
      (should-not answered)
      (should (string-match-p "no pending query or approval" msg)))))

(ert-deftest dsh-bridge-answer-unbound-no-pending ()
  "An unbound prompt buffer refuses, naming no session rather than no query.
Nothing pending anywhere does not make any session an answer target."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--pending-questions nil)
        (msg nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (should-error (dsh-bridge-answer) :type 'user-error))
      (should-not msg))))

(ert-deftest dsh-bridge-view-awaiting-ask-frames-refresh-tail ()
  "An ask-user frame flips a following view's running marker to the awaiting
note; its resolution flips it back to `(continuing...)'."
  (when (get-buffer dsh-bridge-sessions-buffer-name)
    (kill-buffer dsh-bridge-sessions-buffer-name))
  (when (get-buffer dsh-bridge-view-buffer-name)
    (kill-buffer dsh-bridge-view-buffer-name))
  (let* ((open (dsh-bridge-test--view-turn 7 7000000
                (list (dsh-bridge-test--view-segment "progress" 7001000 1))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list open)))
         (dsh-bridge--pending-questions nil)
         (dsh-bridge--session-status nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-follow t)
      (dsh-bridge--view-fill "s1" open nil t)
      (should (string-match-p "(continuing\\.\\.\\.)" (buffer-string))))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) nil)))
      (dsh-bridge--notification-handle-events
       '(((kind . "ask-user") (sessionId . "s1") (questionId . "q1")
          (questions . (((id . "q1") (question . "Approve this plan?")))))))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "Awaiting response:" (buffer-string)))
        (should-not (string-match-p "(continuing\\.\\.\\.)" (buffer-string))))
      (dsh-bridge--notification-handle-events
       '(((kind . "ask-user-resolved") (sessionId . "s1") (questionId . "q1")
          (outcome . "answered"))))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "(continuing\\.\\.\\.)" (buffer-string)))))
    (kill-buffer dsh-bridge-view-buffer-name)
    (when (buffer-live-p (get-buffer "*dsh-bridge-question: s1*"))
      (kill-buffer "*dsh-bridge-question: s1*"))))

(ert-deftest dsh-bridge-question-toggle-radio ()
  "Option marking is radio behavior for single-select questions, and reopening
the buffer for the same question keeps the marks (bury-then-return flow)."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (questions '(( (id . "q1") (question . "Go?")
                       (options . (((label . "Yes")) ((label . "No")))) )))
        (buffer nil))
    (setq buffer (dsh-bridge--question-buffer "s1" "q1" questions))
    (with-current-buffer buffer
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (should (equal (cdr (assoc "q1" dsh-bridge--question-selection)) '("Yes")))
      (re-search-forward "2\\. No")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (should (equal (cdr (assoc "q1" dsh-bridge--question-selection)) '("No")))
      ;; A digit key toggles the nth option of the block at point (batch mode
      ;; cannot drive key macros, so the command's key lookup is mocked).
      (cl-letf (((symbol-function 'this-command-keys) (lambda () "1")))
        (dsh-bridge--question-toggle-number))
      (should (equal (cdr (assoc "q1" dsh-bridge--question-selection)) '("Yes"))))
    ;; Reopening via `a' finds the same buffer without wiping the marks.
    (should (eq (dsh-bridge--question-buffer "s1" "q1" questions) buffer))
    (with-current-buffer buffer
      (should (equal (cdr (assoc "q1" dsh-bridge--question-selection)) '("Yes")))
      (should (string-match-p "\\[x\\] 1\\. Yes" (buffer-string))))
    (kill-buffer buffer)))

(ert-deftest dsh-bridge-question-validate-and-submit ()
  "Submission POSTs alist-shaped answers to /dsh-bridge/answer — the wire shape
the apiproxy validates (regression: plist-style lists encode as junk JSON).  An
accepted submit banners the buffer as sent and exits to the session's view,
like sending from DSH-Prompt."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (posted nil)
        (exited nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")) ((label . "No")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (should (equal (dsh-bridge--question-validate)
                     (list (list (cons 'id "q1") (cons 'selected (vector "Yes"))))))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p payload)
                   (setq posted payload)
                   (list nil "{\"accepted\":true}" 200)))
                ((symbol-function 'dsh-bridge--view-for-session)
                 (lambda (session-id) (cons 'view session-id)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (buffer &optional window) (setq exited (list buffer window)))))
        (dsh-bridge--question-submit))
      (should (equal (alist-get 'questionId posted) "q1"))
      (should (equal (alist-get 'sessionId posted) "s1"))
      (should (equal (json-encode (list (cons 'answers (alist-get 'answers posted))))
                     "{\"answers\":[{\"id\":\"q1\",\"selected\":[\"Yes\"]}]}"))
      ;; An accepted submit retires the buffer and exits to its session's view,
      ;; carrying the window the answer was typed in.
      (should dsh-bridge--question-resolution)
      (should (string-match-p "Your answer was sent\\." (buffer-string)))
      (should (equal (car exited) '(view . "s1")))
      (should (window-live-p (cadr exited))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-submit-unanswered-refuses ()
  "A submit with a question still unanswered refuses with a `user-error'
and posts nothing."
  (let ((posted nil))
    (with-current-buffer
        (dsh-bridge--question-buffer
         "s1" "q1"
         '(((id . "q1") (question . "Go?")
            (options . (((label . "Yes")) ((label . "No")))))
           ((id . "q2") (question . "Also?")
            (options . (((label . "Yes")) ((label . "No")))))))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (should-not (dsh-bridge--question-validate))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (&rest _) (setq posted t))))
        (should-error (dsh-bridge--question-submit) :type 'user-error))
      (should-not posted)
      (should-not dsh-bridge--question-sent))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-decline-shows-view ()
  "An accepted decline banners the buffer and exits to the session's view too:
cancelling the tool call resumes the model exactly as answering does."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (posted nil)
        (exited nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p payload)
                   (setq posted payload)
                   (list nil "{\"accepted\":true}" 200)))
                ((symbol-function 'dsh-bridge--view-for-session)
                 (lambda (session-id) (cons 'view session-id)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (buffer &optional _window) (setq exited buffer))))
        (dsh-bridge--question-decline))
      (should (equal (alist-get 'cancelled posted) t))
      (should dsh-bridge--question-resolution)
      (should (string-match-p "You declined to answer" (buffer-string)))
      (should (equal exited '(view . "s1"))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-not-pending-stays-put ()
  "A submit the host reports as already resolved banners where it is: the
user's action did not settle the question, so no jump happens."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (exited nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p _payload)
                   (list nil "{\"accepted\":false,\"reason\":\"not-pending\"}" 200)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (&rest _) (setq exited t))))
        (dsh-bridge--question-submit))
      (should dsh-bridge--question-resolution)
      (should (string-match-p "Query already resolved" (buffer-string)))
      (should-not exited))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-submit-transport-error ()
  "A submit whose POST never completes echoes the transport error, stays
open (nothing was settled), drops the optimistic answered note, and does not
exit to the view."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--view-answer-notes nil)
        (dsh-bridge--turns-cache nil)
        (exited nil)
        (msg nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p _payload)
                   (list '(:error "connection refused") nil nil)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (&rest _) (setq exited t)))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge--question-submit))
      (should-not dsh-bridge--question-resolution)
      (should (string-match-p "request failed: connection refused" msg))
      (should-not (assoc "s1" dsh-bridge--view-answer-notes))
      (should-not exited))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-submit-not-accepted-generic-reason ()
  "A submit the host answers 200 without accepting (a reason other than
not-pending) echoes 'answer not accepted: REASON', stays open, and drops the
optimistic answered note."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--view-answer-notes nil)
        (dsh-bridge--turns-cache nil)
        (exited nil)
        (msg nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p _payload)
                   (list nil "{\"accepted\":false,\"reason\":\"answers malformed\"}" 200)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (&rest _) (setq exited t)))
                ((symbol-function 'message)
                 (lambda (&rest args) (setq msg (apply #'format args)))))
        (dsh-bridge--question-submit))
      (should-not dsh-bridge--question-resolution)
      (should (string-match-p "answer not accepted: answers malformed" msg))
      (should-not (assoc "s1" dsh-bridge--view-answer-notes))
      (should-not exited))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-decline-not-pending-stays-put ()
  "A decline the host reports as already resolved banners where it is —
the user's action did not settle the question — and drops the optimistic
answered note."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--view-answer-notes nil)
        (dsh-bridge--turns-cache nil)
        (exited nil))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (cl-letf (((symbol-function 'dsh-bridge--http)
                 (lambda (_m _p _payload)
                   (list nil "{\"accepted\":false,\"reason\":\"not-pending\"}" 200)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (&rest _) (setq exited t))))
        (dsh-bridge--question-decline))
      (should dsh-bridge--question-resolution)
      (should (string-match-p "Query already resolved" (buffer-string)))
      (should-not (assoc "s1" dsh-bridge--view-answer-notes))
      (should-not exited))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-custom-wire-shape ()
  "A single-select custom answer travels with an empty `selected' array and a
`custom' string; a multi-select custom answer may accompany marked options —
the two shapes the apiproxy's `matchesQuestions' accepts."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    ;; Single-select: a custom answer supersedes the marks.
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")) ((label . "No")))) )))
      (goto-char (point-min))
      (re-search-forward "c\\. Type a custom answer")
      (goto-char (line-beginning-position))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "because reasons")))
        (dsh-bridge--question-toggle-at-point))
      (should (equal (json-encode (list (cons 'answers (dsh-bridge--question-validate))))
                     "{\"answers\":[{\"id\":\"q1\",\"selected\":[],\"custom\":\"because reasons\"}]}")))
    ;; Multi-select: marks and custom travel together.
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q2"
          '(( (id . "q2") (question . "Pick?") (multiSelect . t)
              (options . (((label . "A")) ((label . "B")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. A")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "and C")))
        (dsh-bridge--question-custom-answer "q2"))
      (should (equal (json-encode (list (cons 'answers (dsh-bridge--question-validate))))
                     "{\"answers\":[{\"id\":\"q2\",\"selected\":[\"A\"],\"custom\":\"and C\"}]}")))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))
    (when (dsh-bridge--question-find-buffer "q2")
      (kill-buffer (dsh-bridge--question-find-buffer "q2")))))

(ert-deftest dsh-bridge-question-skip ()
  "Skipping settles a question with an empty selection and clears its marks;
unskipping leaves the question unsettled again."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (dsh-bridge--question-skip)
      (should (null (cdr (assoc "q1" dsh-bridge--question-selection))))
      (should (string-match-p "Question 1 of 1 — skipped" (buffer-string)))
      (should (equal (json-encode (list (cons 'answers (dsh-bridge--question-validate))))
                     "{\"answers\":[{\"id\":\"q1\",\"selected\":[]}]}"))
      (dsh-bridge--question-skip)
      (should (null (dsh-bridge--question-validate))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-renders-detail ()
  "A plan-review question's `detail' (the reviewed artifact) is rendered."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Execute this plan?")
              (detail . "## Plan\n\n1. Do the thing")
              (intent . ((kind . "plan-review") (approve . "Approve")))
              (options . (((label . "Approve")) ((label . "Refuse")))) )))
      (should (string-match-p "## Plan" (buffer-string)))
      (should (string-match-p "1\\. Do the thing" (buffer-string))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-render-explains-keys ()
  "The question buffer itself explains how to work it — which key selects an
option, where a custom answer is typed, and how to submit — instead of leaving
that to the mode docstring."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (should (string-match-p "Mark an option with RET" (buffer-string)))
      (should (string-match-p "read in the minibuffer" (buffer-string)))
      (should (string-match-p "Session \"T\" is waiting for your answer"
                              (buffer-string)))
      (should (string-match-p "C-c C-c submits" (buffer-string)))
      (should (string-match-p "C-c C-k declines" (buffer-string))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-custom-row-is-an-action ()
  "The custom-answer row reads as an action, not a checkbox: it carries no
`[ ]' bracket (which would suggest it must be marked before typing), says the
text is read via RET/`c', and once answered shows the stored text together with
how to edit or clear it."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?") (options . (((label . "Yes")))) )))
      (should (string-match-p "^      c\\. Type a custom answer" (buffer-string)))
      (should (string-match-p "RET here or `c'" (buffer-string)))
      (should-not (string-match-p "\\[.\\] c\\." (buffer-string)))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "because reasons")))
        (dsh-bridge--question-custom-answer "q1"))
      (should (string-match-p "Custom answer: because reasons" (buffer-string)))
      (should (string-match-p "RET to edit; empty clears" (buffer-string)))
      (should-not (string-match-p "\\[.\\] c\\." (buffer-string))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-fontification ()
  "The ask-user buffer faces its structure: heading, question text, furniture,
option labels, the selected mark, and the skip suffix.  Each face is set as
the `face' property, which is the whole contract here: these buffers carry no
`font-lock-defaults', so `font-lock-face' is never consulted."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (header . "Group") (question . "Go?")
              (options . (((label . "Yes") (description . "sure"))
                          ((label . "No")))) )))
      (dolist (face '(dsh-bridge-question-heading-face
                      dsh-bridge-question-text-face
                      dsh-bridge-question-furniture-face
                      dsh-bridge-question-option-face))
        (should (text-property-any (point-min) (point-max) 'face face))
        ;; The buffer's own structural faces are `face'-only: with no
        ;; `font-lock-defaults' a `font-lock-face' copy would only take effect
        ;; if someone turned Font Lock on, which is not this buffer's contract.
        (should-not (text-property-any (point-min) (point-max)
                                       'font-lock-face face)))
      ;; The help prose takes the furniture face as a block, but
      ;; `substitute-command-keys' has already faced its key specs; the
      ;; block pass must leave those alone (see
      ;; `dsh-bridge--question-add-face').
      (should (text-property-any (point-min) (point-max)
                                 'face 'help-key-binding))
      ;; Marking an option faces the mark inside its box, and the label, as
      ;; selected; the bracket around the mark stays furniture.
      (goto-char (point-min))
      (re-search-forward "1\\. Yes")
      (goto-char (line-beginning-position))
      (dsh-bridge--question-toggle-at-point)
      (should (string-match-p "\\[x\\] 1\\. Yes" (buffer-string)))
      (goto-char (point-min))
      (should (re-search-forward "\\[x\\]" nil t))
      (should (eq (get-text-property (match-beginning 0) 'face)
                  'dsh-bridge-question-furniture-face))
      (should (eq (get-text-property (1+ (match-beginning 0)) 'face)
                  'dsh-bridge-question-selected-face))
      ;; The label right after the box is selected too.
      (should (eq (get-text-property (+ 4 (match-end 0)) 'face)
                  'dsh-bridge-question-selected-face))
      ;; Skipping faces the suffix.
      (dsh-bridge--question-skip)
      (goto-char (point-min))
      (should (re-search-forward "— skipped" nil t))
      (should (eq (get-text-property (match-beginning 0) 'face)
                  'dsh-bridge-question-skip-face)))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-detail-fontification ()
  "The `detail' block carries the detail face, and — when markdown-mode is
installed — is fontified as Markdown over that block face."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Execute?")
              (detail . "## Plan\n\nSome **bold** step")
              (intent . ((kind . "plan-review") (approve . "Approve")))
              (options . (((label . "Approve")))) )))
      (should (text-property-any (point-min) (point-max)
                                 'face 'dsh-bridge-question-detail-face))
      (when (require 'markdown-mode nil t)
        (goto-char (point-min))
        (should (re-search-forward "^## Plan" nil t))
        ;; Markdown's own heading face wins over the block fallback.
        (should-not (eq (get-text-property (match-beginning 0) 'face)
                        'dsh-bridge-question-detail-face))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(ert-deftest dsh-bridge-question-row-affordance ()
  "Option and custom rows are mouse targets: `mouse-face', a `help-echo', and a
keymap whose mouse-1 binding toggles the row under the click."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (with-current-buffer
        (dsh-bridge--question-buffer "s1" "q1"
          '(( (id . "q1") (question . "Go?")
              (options . (((label . "Yes")) ((label . "No")))) )))
      (goto-char (point-min))
      (should (re-search-forward "^  \\[ \\] 1\\. Yes" nil t))
      (let ((row (line-beginning-position)))
        (should (eq (get-text-property row 'mouse-face) 'highlight))
        (should (string-match-p "toggle" (get-text-property row 'help-echo)))
        (should (eq (lookup-key (get-text-property row 'keymap) [mouse-1])
                    #'dsh-bridge--question-click))
        ;; A synthetic click event at the row toggles it.  The posn window must
        ;; actually show this buffer, as it would for a real click.
        (save-window-excursion
          (set-window-buffer (selected-window) (current-buffer))
          (dsh-bridge--question-click
           (list 'mouse-1 (list (selected-window) row)))))
      (should (equal (cdr (assoc "q1" dsh-bridge--question-selection)) '("Yes"))))
    (when (dsh-bridge--question-find-buffer "q1")
      (kill-buffer (dsh-bridge--question-find-buffer "q1")))))

(defmacro dsh-bridge-test--with-question (questions &rest body)
  "Run BODY in a fresh DSH-Question buffer rendering QUESTIONS.
The buffer answers request id \"q1\" for session \"s1\" (title \"T\") and is
killed afterwards."
  (declare (indent 1))
  `(let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
     (unwind-protect
	 (with-current-buffer (dsh-bridge--question-buffer "s1" "q1" ,questions)
	   ,@body)
       (when (dsh-bridge--question-find-buffer "q1")
	 (kill-buffer (dsh-bridge--question-find-buffer "q1"))))))

(defun dsh-bridge-test--goto-question (qid)
  "Move point to the first line of question QID's block."
  (goto-char (car (dsh-bridge--question-block-bounds qid)))
  (when (eq (char-after) ?\n) (forward-char 1)))

(defun dsh-bridge-test--property-spans (prop start end)
  "Return the (START END VALUE) spans carrying PROP between START and END."
  (let ((pos start)
	spans)
    (while (< pos end)
      (let ((value (get-text-property pos prop))
	    (next (or (next-single-property-change pos prop nil end) end)))
	(when value (push (list pos next value) spans))
	(setq pos next)))
    (nreverse spans)))

(defun dsh-bridge-test--assert-question-properties (qid labels custom skipped)
  "Assert the text-property shape of question QID's block.
LABELS is the expected option labels in order, CUSTOM non-nil when the custom
row carries a typed answer, and SKIPPED non-nil when the title line shows the
skip suffix.  Every character of the block must carry the question id: that
run is what the patch functions locate a block by, and plain `insert' inherits
no text properties."
  (let* ((block (dsh-bridge--question-block-bounds qid))
	 (start (car block))
	 (end (cdr block))
	 (options (dsh-bridge-test--property-spans 'dsh-bridge-option start end))
	 (customs (dsh-bridge-test--property-spans
		   'dsh-bridge-option-custom start end))
	 (controls (dsh-bridge-test--property-spans
		    'dsh-bridge-question-controls start end))
	 (skips (dsh-bridge-test--property-spans
		 'dsh-bridge-question-skip start end)))
    (should block)
    (when block
      (let ((ids (dsh-bridge-test--property-spans
		  'dsh-bridge-question-id start end)))
	(should (equal (length ids) 1))
	(should (equal (nth 0 (car ids)) start))
	(should (equal (nth 1 (car ids)) end)))
      (should (equal (mapcar (lambda (span) (nth 2 span)) options) labels))
      (should (equal (length customs) 1))
      (should (eq (nth 2 (car customs)) t))
      (should (equal (length controls) 1))
      ;; The controls span is exactly the option rows plus the custom row; the
      ;; separating newlines carry the block id but none of the row properties.
      (should (equal (nth 0 (car controls))
		     (if options (nth 0 (car options)) (nth 0 (car customs)))))
      ;; The controls region runs one past the custom row's end: its trailing
      ;; newline is part of it, so a patch's delete and reinsert match.
      (should (equal (nth 1 (car controls)) (1+ (nth 1 (car customs)))))
      (should (equal (length skips) (if skipped 1 0)))
      (when skipped
	(should (equal (nth 2 (car skips)) qid))))))

(ert-deftest dsh-bridge-question-toggle-preserves-detail ()
  "An option toggle rewrites only the controls region: a marker and an overlay
inside the `detail' keep their positions, and the detail is painted once."
  (let ((painted 0))
    (cl-letf (((symbol-function 'dsh-bridge--question-fontify-detail)
	       (lambda (detail) (cl-incf painted) detail)))
      (dsh-bridge-test--with-question
	  '(((id . "q1") (question . "Execute this plan?")
	     (detail . "## Plan\n\n1. Do the thing\n2. And another")
	     (intent . ((kind . "plan-review") (approve . "Approve")))
	     (options . (((label . "Approve")) ((label . "Refuse"))))))
	(should (= painted 1))
	(goto-char (point-min))
	(search-forward "1. Do the thing")
	(let ((marker (copy-marker (point)))
	      (overlay (make-overlay (line-beginning-position)
				     (line-end-position)))
	      (mpos (point))
	      (ostart (line-beginning-position)))
	  (goto-char (point-min))
	  (search-forward "1. Approve")
	  (goto-char (line-beginning-position))
	  (dsh-bridge--question-toggle-at-point)
	  (should (equal (cdr (assoc "q1" dsh-bridge--question-selection))
			 '("Approve")))
	  (should (string-match-p "\\[x\\] 1\\. Approve" (buffer-string)))
	  (should (= (marker-position marker) mpos))
	  (should (= (overlay-start overlay) ostart))
	  (should (eq (overlay-buffer overlay) (current-buffer)))
	  (should (= painted 1)))))))

(ert-deftest dsh-bridge-question-edits-are-not-undoable ()
  "Toggles, skips and custom answers leave no undo entries and no modified
flag: the read-only buffer is a projection of its state, not a document."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "Go?")
	 (options . (((label . "Yes")) ((label . "No"))))))
    (should-not (buffer-modified-p))
    (should (or (null buffer-undo-list) (eq buffer-undo-list t)))
    (goto-char (point-min))
    (search-forward "1. Yes")
    (goto-char (line-beginning-position))
    (dsh-bridge--question-toggle-at-point)
    (dsh-bridge--question-skip)
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "text")))
      (dsh-bridge--question-custom-answer "q1"))
    (should-not (buffer-modified-p))
    (should (or (null buffer-undo-list) (eq buffer-undo-list t)))))

(ert-deftest dsh-bridge-question-property-map ()
  "The locator properties survive every in-place operation.
A block is one contiguous `dsh-bridge-question-id' run; its controls region is
the option rows plus the custom row; the skip suffix exists exactly while the
question is skipped."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "Go?")
	 (options . (((label . "Yes")) ((label . "No"))))))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") nil nil)
    (dsh-bridge--question-toggle-option "q1" "Yes")
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") nil nil)
    (dsh-bridge-test--goto-question "q1")
    (dsh-bridge--question-skip)
    (should (member "q1" dsh-bridge--question-skipped))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") nil t)
    (dsh-bridge--question-skip)
    (should-not (member "q1" dsh-bridge--question-skipped))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") nil nil)
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "because")))
      (dsh-bridge--question-custom-answer "q1"))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") t nil)
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
      (dsh-bridge--question-custom-answer "q1"))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") nil nil)))

(ert-deftest dsh-bridge-question-radio-toggle-in-place ()
  "A radio pick rewrites only its own question's controls; the other block's
text and properties are untouched, and the previous mark is cleared."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "First?")
	 (options . (((label . "A")) ((label . "B")))))
	((id . "q2") (question . "Second?")
	 (options . (((label . "C"))))))
    (dsh-bridge--question-toggle-option "q1" "A")
    (let* ((block (dsh-bridge--question-block-bounds "q2"))
	   (before (buffer-substring-no-properties (car block) (cdr block)))
	   (ids (dsh-bridge-test--property-spans
		 'dsh-bridge-question-id (car block) (cdr block))))
      (dsh-bridge--question-toggle-option "q1" "B")
      (should (string-match-p "\\[ \\] 1\\. A" (buffer-string)))
      (should (string-match-p "\\[x\\] 2\\. B" (buffer-string)))
      (let ((block (dsh-bridge--question-block-bounds "q2")))
	(should (equal (buffer-substring-no-properties (car block) (cdr block))
		       before))
	(should (equal (dsh-bridge-test--property-spans
			'dsh-bridge-question-id (car block) (cdr block))
		       ids))))))

(ert-deftest dsh-bridge-question-patch-keeps-point ()
  "A toggle keeps point on the row it was on, at its column: a marker placed
in the regenerated region would collapse to the region start."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "Go?")
	 (options . (((label . "Yes")) ((label . "No")) ((label . "Maybe"))))))
    (goto-char (point-min))
    (search-forward "2. No")
    (forward-char -1)
    (let ((line (line-number-at-pos))
	  (column (current-column)))
      (dsh-bridge--question-toggle-at-point)
      (should (= (line-number-at-pos) line))
      (should (= (current-column) column))
      (should (equal (cdr (assoc "q1" dsh-bridge--question-selection))
		     '("No"))))))

(ert-deftest dsh-bridge-question-skip-patch-and-rescind ()
  "Skipping adds the suffix and clears marks; unskipping removes it; a pick or
a custom answer on a skipped question rescinds the skip."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "Go?") (options . (((label . "Yes"))))))
    (dsh-bridge--question-toggle-option "q1" "Yes")
    (dsh-bridge-test--goto-question "q1")
    (dsh-bridge--question-skip)
    (should (member "q1" dsh-bridge--question-skipped))
    (should (string-match-p "Question 1 of 1 — skipped" (buffer-string)))
    (should (string-match-p "\\[ \\] 1\\. Yes" (buffer-string)))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes") nil t)
    (dsh-bridge--question-skip)
    (should-not (member "q1" dsh-bridge--question-skipped))
    (should-not (string-match-p "— skipped" (buffer-string)))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes") nil nil)
    ;; A pick rescinds the skip.
    (dsh-bridge--question-skip)
    (should (string-match-p "— skipped" (buffer-string)))
    (dsh-bridge--question-toggle-option "q1" "Yes")
    (should-not (member "q1" dsh-bridge--question-skipped))
    (should-not (string-match-p "— skipped" (buffer-string)))
    (should (string-match-p "\\[x\\] 1\\. Yes" (buffer-string)))
    ;; A custom answer rescinds it too.
    (dsh-bridge-test--goto-question "q1")
    (dsh-bridge--question-skip)
    (should (string-match-p "— skipped" (buffer-string)))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "because")))
      (dsh-bridge--question-custom-answer "q1"))
    (should-not (string-match-p "— skipped" (buffer-string)))
    (should (string-match-p "Custom answer: because" (buffer-string)))))

(ert-deftest dsh-bridge-question-skip-second-block ()
  "Skipping a later question puts the suffix on its own title line.
Every block but the first begins on the separator newline that follows the
previous block, so the title line cannot be found by the block start alone."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "First?") (options . (((label . "A")))))
	((id . "q2") (question . "Second?") (options . (((label . "B"))))))
    (dsh-bridge-test--goto-question "q2")
    (dsh-bridge--question-skip)
    (should (string-match-p "^Question 2 of 2 — skipped$" (buffer-string)))
    (should (string-match-p "^Question 1 of 2$" (buffer-string)))
    (dsh-bridge-test--assert-question-properties "q2" '("B") nil t)
    (dsh-bridge--question-skip)
    (should (string-match-p "^Question 2 of 2$" (buffer-string)))
    (should-not (string-match-p "— skipped" (buffer-string)))))

(ert-deftest dsh-bridge-question-custom-patch-clears-single-select ()
  "A single-select custom answer rewrites the custom row and clears the mark
in place."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "Go?")
	 (options . (((label . "Yes")) ((label . "No"))))))
    (dsh-bridge--question-toggle-option "q1" "Yes")
    (should (string-match-p "\\[x\\] 1\\. Yes" (buffer-string)))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "because")))
      (dsh-bridge--question-custom-answer "q1"))
    (should (string-match-p "\\[ \\] 1\\. Yes" (buffer-string)))
    (should (string-match-p "Custom answer: because" (buffer-string)))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") t nil)))

(ert-deftest dsh-bridge-question-resolve-patches-header ()
  "A resolved frame banners the header line in place: the key-help paragraph,
the options, and the `detail' survive, and the detail is not repainted."
  (let ((painted 0))
    (cl-letf (((symbol-function 'dsh-bridge--question-fontify-detail)
	       (lambda (detail) (cl-incf painted) detail)))
      (dsh-bridge-test--with-question
	  '(((id . "q1") (question . "Execute?")
	     (detail . "## Plan\n\nStep one")
	     (intent . ((kind . "plan-review") (approve . "Approve")))
	     (options . (((label . "Approve"))))))
	(should (= painted 1))
	(dsh-bridge--question-mark-resolved "q1" 'sent)
	(should (equal dsh-bridge--question-resolution
		       "Your answer was sent."))
	(should (string-match-p "\\`Your answer was sent\\.\n" (buffer-string)))
	(should-not (string-match-p "is waiting for your answer"
				    (buffer-string)))
	(should (string-match-p "Step one" (buffer-string)))
	(should (string-match-p "C-c C-c submits" (buffer-string)))
	(should (string-match-p "1\\. Approve" (buffer-string)))
	(should (= painted 1))))))

(ert-deftest dsh-bridge-question-patch-falls-back-to-render ()
  "A patch that cannot locate its region rebuilds the buffer instead of
corrupting it."
  (dsh-bridge-test--with-question
      '(((id . "q1") (question . "Go?")
	 (options . (((label . "Yes")) ((label . "No"))))))
    ;; Remove the property the patch locates the controls region by.
    (let ((inhibit-read-only t))
      (remove-text-properties (point-min) (point-max)
			      '(dsh-bridge-question-controls nil)))
    (dsh-bridge--question-toggle-option "q1" "Yes")
    (should (equal (cdr (assoc "q1" dsh-bridge--question-selection))
		   '("Yes")))
    (should (string-match-p "\\[x\\] 1\\. Yes" (buffer-string)))
    (dsh-bridge-test--assert-question-properties "q1" '("Yes" "No") nil nil)))

;;; Session report (DSH-Describe)

(defun dsh-bridge-test--describe-report (id &optional extra)
  "A canned `/session' report alist for ID, with EXTRA taking precedence."
  (append
   extra
   (list (cons 'sessionId id)
         (cons 'live t)
         (cons 'running nil)
         (cons 'basis "observation")
         (cons 'missing nil)
         (cons 'title (format "Title %s" id))
         (cons 'cwd "/tmp")
         (cons 'workspace "tmp")
         (cons 'createdAt 1700000000000)
         (cons 'lastActive 1700000100000)
         (cons 'lastPromptAt 1700000050000)
         (cons 'isSeeded nil)
         (cons 'agentPreset "default")
         (cons 'model (list (cons 'provider "p") (cons 'model "m")))
         (cons 'modelName "Model M")
         (cons 'permissions
               (list (cons 'currentValue "workspace-write")
                     (cons 'options
                           (list (list (cons 'value "workspace-write")
                                       (cons 'name "Workspace write")
                                       (cons 'description "Can edit."))))))
         (cons 'stats
               (list (cons 'turns 12) (cons 'steps 48)
                     (cons 'llmMs 133400) (cons 'toolMs 5701550)
                     (cons 'ttftMs 35728) (cons 'ttftSteps 44)
                     (cons 'decodeMs 104000) (cons 'decodeTokens 12345)))
         (cons 'tokens
               (list (cons 'uncachedInputTokens 45678) (cons 'outputTokens 12345)
                     (cons 'cacheReadTokens 1234567) (cons 'cacheWriteTokens 23456)))
         (cons 'context
               (list (cons 'pressureTokens 120000) (cons 'projectedTokens 123456)
                     (cons 'contextWindow 200000)))
         (cons 'breakdown
               (list (cons 'systemTokens 3000) (cons 'toolsTokens 12000)
                     (cons 'messageTokens 108000))))))

(defmacro dsh-bridge-test--with-describe (extra &rest body)
  "Run BODY with `dsh-bridge--request' returning a canned report plus EXTRA.
The report echoes the id named in the request path, so following a
parent-session link describes the parent."
  (declare (indent 1))
  `(let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "cached") (live . t)
                                        (cwd . "/tmp"))))
         (dsh-bridge--session-plan nil)
         (dsh-bridge--session-goal nil)
         (dsh-bridge--session-context nil))
     (unwind-protect
         (cl-letf (((symbol-function 'dsh-bridge--request)
                    (lambda (_method path &rest _)
                      (let ((id (if (string-match "sessionId=\\([^&]+\\)" path)
                                    (match-string 1 path)
                                  "s1")))
                        (cons 200 (dsh-bridge-test--describe-report id ,extra))))))
           ,@body)
       (when (get-buffer dsh-bridge-describe-buffer-name)
         (kill-buffer dsh-bridge-describe-buffer-name)))))

(ert-deftest dsh-bridge-describe-mode-basics ()
  "DSH-Describe is a read-only help-mode buffer with the bridge keys."
  (with-temp-buffer
    (dsh-bridge-describe-mode)
    (should buffer-read-only)
    (should (derived-mode-p 'help-mode))
    (should (eq major-mode 'dsh-bridge-describe-mode)))
  (should (eq (lookup-key dsh-bridge-describe-mode-map (kbd "f"))
              #'dsh-bridge--describe-open-view))
  (should (eq (lookup-key dsh-bridge-describe-mode-map (kbd "o"))
              #'dsh-bridge--describe-open-prompt))
  (should (eq (lookup-key dsh-bridge-describe-mode-map (kbd "D")) #'revert-buffer))
  ;; Help mode's own keys remain reachable.
  (should (eq (lookup-key dsh-bridge-describe-mode-map (kbd "l")) #'help-go-back))
  (should (eq (lookup-key dsh-bridge-describe-mode-map (kbd "r")) #'help-go-forward)))

(ert-deftest dsh-bridge-describe-session-renders-report ()
  "The report renders the identity, stats, tokens, and context sections."
  (dsh-bridge-test--with-describe nil
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should (derived-mode-p 'help-mode))
      (should buffer-read-only)
      (should (equal dsh-bridge--describe-session "s1"))
      (let ((text (buffer-string)))
        (should (string-match-p "DSH session Title s1" text))
        (should (string-match-p "Turns / steps\\s-+12/48" text))
        (should (string-match-p "2m 13\\.4s" text))
        (should (string-match-p "Tool time\\s-+1h 35m" text))
        (should (string-match-p "Cache hit\\s-+96\\.4%" text))
        (should (string-match-p "118\\.7 tok/s" text))
        (should (string-match-p "Next request\\s-+123,456 / 200,000 (61\\.7%)" text))
        (should (string-match-p "Workspace write" text))
        (should (string-match-p "Model M" text)))
      ;; Sections are help-mode pages; the form feed stays in the buffer so
      ;; `n'/`p' page navigation works, but its `^L' glyph is display-hidden.
      (should (string-match-p "\f" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "\f" nil t))
      (should (equal (get-text-property (1- (point)) 'display) ""))
      ;; The delimiter's own line is the single blank line between sections:
      ;; exactly one newline separates the previous row from the form feed.
      (should (string-match-p "\n\f\n" (buffer-string)))
      (should-not (string-match-p "\n\n\f" (buffer-string)))
      (should (next-button (point-min))))))

(ert-deftest dsh-bridge-describe-session-buffer-session ()
  "The describe buffer's affinity is the described session."
  (dsh-bridge-test--with-describe nil
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should (equal (dsh-bridge--effective-session) "s1")))))

(ert-deftest dsh-bridge-describe-session-seeds-plan-goal ()
  "The describe fetch seeds the plan/goal caches from the same report.
A view or prompt opened next then reads the seeded caches through,
instead of re-fetching the identical report."
  (dsh-bridge-test--with-describe
   '((plan . ((active . t)))
     (goal . ((goal . ((id . "g") (revision . 1)
                       (objective . "ship") (phase . "active")))
              (roundsStarted . 0))))
   (dsh-bridge-describe-session "s1")
   (should (eq (alist-get 'active (cdr (assoc "s1" dsh-bridge--session-plan))) t))
   (should (equal (alist-get 'objective
                             (alist-get 'goal (cdr (assoc "s1" dsh-bridge--session-goal))))
                  "ship"))
   ;; The seed counts as the read-through seed: no second fetch.
   (let ((calls 0))
     (cl-letf (((symbol-function 'dsh-bridge--request)
                (lambda (&rest _) (setq calls (1+ calls)) (cons 500 nil))))
       (dsh-bridge--plan-goal-refresh "s1" t)
       (should (= calls 0))))))

(ert-deftest dsh-bridge-describe-session-parent-xref-navigates ()
  "A parent-session xref describes the parent, and `l' returns."
  (dsh-bridge-test--with-describe '((parentSession . "parent"))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (goto-char (point-min))
      (search-forward "parent")
      (push-button (match-beginning 0))
      (should (equal dsh-bridge--describe-session "parent"))
      (help-go-back)
      (should (equal dsh-bridge--describe-session "s1")))))

(ert-deftest dsh-bridge-describe-session-leaves-help-buffer-alone ()
  "Rendering from a non-help buffer does not touch *Help*."
  (let ((help (get-buffer "*Help*"))
		(before (and (get-buffer "*Help*")
					 (with-current-buffer "*Help*" (buffer-string)))))
	(dsh-bridge-test--with-describe nil
	  (with-temp-buffer
		(dsh-bridge-describe-session "s1"))
	  (if help
		  (should (equal (with-current-buffer "*Help*" (buffer-string)) before))
		(should (not (get-buffer "*Help*")))))))

(ert-deftest dsh-bridge-describe-session-transport-failure-degrades ()
  "A transport failure names its own reason, not a duplicated label."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "cached title") (live . t)))))
	(unwind-protect
		(cl-letf (((symbol-function 'dsh-bridge--request)
				   (lambda (&rest _) (cons nil nil))))
		  (dsh-bridge-describe-session "s1")
		  (with-current-buffer dsh-bridge-describe-buffer-name
			(let ((text (buffer-string)))
			  (should (string-match-p
					   "Report unavailable: request failed or timed out" text))
			  (should (string-match-p "DSH session cached title" text)))))
	  (when (get-buffer dsh-bridge-describe-buffer-name)
		(kill-buffer dsh-bridge-describe-buffer-name)))))

(ert-deftest dsh-bridge-describe-session-failure-resolves-id-safely ()
  "A failed nil-target fetch does not borrow the last-active record's id.
The recorded id names a session the host may not have resolved this time,
so the report shows `(unknown)' and `g' retries with no target instead of
pinning the retry to that id."
  (let ((dsh-bridge--sessions-cache nil)
		(dsh-bridge--last-resolved-active '("s9" . "last active")))
	(unwind-protect
		(cl-letf (((symbol-function 'dsh-bridge--request)
				   (lambda (&rest _) (cons nil nil))))
		  (dsh-bridge-describe-session)
		  (with-current-buffer dsh-bridge-describe-buffer-name
			(should (not dsh-bridge--describe-session))
			(should (string-match-p "\\((unknown)\\)" (buffer-string)))))
	  (when (get-buffer dsh-bridge-describe-buffer-name)
		(kill-buffer dsh-bridge-describe-buffer-name)))))

(ert-deftest dsh-bridge-describe-session-revert-refetches ()
  "`g' re-fetches the report and preserves point."
  (let ((dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil)
        (dsh-bridge--session-context nil)
        (titles '("first" "second")))
    (unwind-protect
        (cl-letf (((symbol-function 'dsh-bridge--request)
                   (lambda (&rest _)
                     (cons 200
                           (dsh-bridge-test--describe-report
                            "s1" (list (cons 'title (pop titles))))))))
          (dsh-bridge-describe-session "s1")
          (with-current-buffer dsh-bridge-describe-buffer-name
            (should (string-match-p "DSH session first" (buffer-string)))
            (goto-char (point-min))
            (forward-line 3)
            (let ((point (point)))
              (revert-buffer)
              (should (string-match-p "DSH session second" (buffer-string)))
              (should (= (point) point)))))
      (when (get-buffer dsh-bridge-describe-buffer-name)
        (kill-buffer dsh-bridge-describe-buffer-name)))))

(ert-deftest dsh-bridge-describe-session-failure-degrades ()
  "A failed request still opens the report with the cached facts and reason.
No section can be filled without a report, so the Stats/Tokens/Context
headings are omitted rather than rendered empty."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "cached title") (live . t)))))
    (unwind-protect
        (cl-letf (((symbol-function 'dsh-bridge--request)
                   (lambda (&rest _) (cons 500 '((error . "boom"))))))
          (dsh-bridge-describe-session "s1")
          (with-current-buffer dsh-bridge-describe-buffer-name
            (let ((text (buffer-string)))
              (should (string-match-p "Report unavailable: HTTP 500: boom" text))
              (should (string-match-p "DSH session cached title" text))
              (should (string-match-p "Id\\s-+s1" text))
              (dolist (section '("Stats" "Tokens" "Context"))
                (should-not (string-match-p
                             (concat "\f\n" section "\n") text))))))
      (when (get-buffer dsh-bridge-describe-buffer-name)
        (kill-buffer dsh-bridge-describe-buffer-name)))))

(ert-deftest dsh-bridge-describe-session-omits-unavailable-sections ()
  "A section is omitted when the report carries no data for it.
A report with none of stats/tokens/context renders only the identity
rows; one with stats alone renders the Stats section and no other."
  (dsh-bridge-test--with-describe
      '((stats . nil) (tokens . nil) (context . nil) (breakdown . nil))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (let ((text (buffer-string)))
        (should (string-match-p "DSH session Title s1" text))
        (should (string-match-p "Id\\s-+s1" text))
        (dolist (section '("Stats" "Tokens" "Context"))
          (should-not (string-match-p (concat "\f\n" section "\n") text))))))
  (dsh-bridge-test--with-describe
      '((tokens . nil) (context . nil) (breakdown . nil))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (let ((text (buffer-string)))
        (should (string-match-p "\f\nStats\n" text))
        (should-not (string-match-p "\f\nTokens\n" text))
        (should-not (string-match-p "\f\nContext\n" text))))))

(ert-deftest dsh-bridge-describe-plan-row ()
  "describe renders the Plan mode row, with a queued direction or missing."
  (dsh-bridge-test--with-describe '((plan . ((active . t) (pending . :false))))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should (string-match-p "Plan mode\\s-+on (queued off)" (buffer-string)))))
  (dsh-bridge-test--with-describe '((plan . ((active . nil) (pending . t))))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should (string-match-p "Plan mode\\s-+off (queued on)" (buffer-string)))))
  (dsh-bridge-test--with-describe '((plan . nil) (missing . ("plan")))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should (string-match-p "Plan mode\\s-+—" (buffer-string))))))

(ert-deftest dsh-bridge-describe-goal-section ()
  "describe renders a Goal section (complete included) and omits it without a goal."
  (dsh-bridge-test--with-describe
      '((goal . ((goal . ((id . "g1") (revision . 3) (objective . "Fix the flaky test")
                         (phase . "active")
                         (blockedReason . ((code . "wait") (message . "on review")))
                         (maxGoalRounds . 10)))
                 (roundsStarted . 2) (createdAt . 1700000000000) (updatedAt . 1700000001000)
                 (activation . "disarmed"))))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (let ((text (buffer-string)))
        (should (string-match-p "\f\nGoal\n" text))
        (should (string-match-p "Objective\\s-+Fix the flaky test" text))
        (should (string-match-p "Phase\\s-+active" text))
        (should (string-match-p "Rounds\\s-+2/10" text))
        (should (string-match-p "Blocked\\s-+wait: on review" text))
        (should (string-match-p "Armed\\s-+disarmed" text)))))
  (dsh-bridge-test--with-describe
      '((goal . ((goal . ((id . "g2") (revision . 4) (objective . "Done")
                         (phase . "complete") (maxGoalRounds . 3)))
                 (roundsStarted . 3) (createdAt . 1) (updatedAt . 2))))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should (string-match-p "\f\nGoal\n" (buffer-string)))
      (should (string-match-p "Phase\\s-+complete" (buffer-string)))))
  (dsh-bridge-test--with-describe '((goal . nil))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (should-not (string-match-p "\f\nGoal\n" (buffer-string))))))

;;; Plan and goal commands

(defun dsh-bridge-test--goal-section (phase activation &optional objective)
  "A canned goal section in PHASE with ACTIVATION and OBJECTIVE."
  (list (cons 'goal (list (cons 'id "g1") (cons 'revision 1)
                          (cons 'objective (or objective "ship"))
                          (cons 'phase phase) (cons 'maxGoalRounds 5)))
        (cons 'roundsStarted 0) (cons 'createdAt 1) (cons 'updatedAt 2)
        (cons 'activation activation)))

(ert-deftest dsh-bridge-toggle-plan-mode-marshals ()
  "The plan toggle reads fresh state, maps pending to direction, and POSTs."
  (let ((dsh-bridge--session-plan '(("s1" (active . t) (pending . :false))))
        (calls nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((ok . t) (outcome . "committed"))))))
      (dsh-bridge-toggle-plan-mode)
      (should (equal (car calls) '("POST" "/plan-mode" ((sessionId . "s1") (active . t)))))))
  ;; A numeric prefix sets explicitly instead of toggling.
  (let ((dsh-bridge--session-plan '(("s1" (active . t))))
        (calls nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((ok . t) (outcome . "committed"))))))
      (dsh-bridge-toggle-plan-mode -1)
      ;; The `json-false' marker, not nil: json.el encodes nil as null,
      ;; which the host's boolean check rejects; pin the wire shape.
      (should (equal (car calls)
                     (list "POST" "/plan-mode"
                           (list (cons 'sessionId "s1")
                                 (cons 'active json-false)))))
      (should (string-match-p "\"active\":false"
                              (json-encode (nth 2 (car calls)))))))
  ;; A missing plan section is refused, and nothing is sent.
  (let ((dsh-bridge--session-plan nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil)
        (posted nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (setq posted t) (cons 200 nil))))
      (should-error (dsh-bridge-toggle-plan-mode) :type 'user-error)
      (should-not posted)))
  ;; A failed fresh read refuses rather than toggling the stale cache.
  (let ((dsh-bridge--session-plan '(("s1" (active . t))))
        (dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil)
        (posted nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method &rest _)
                 (when (equal method "POST") (setq posted t))
                 (cons 500 nil))))
      (should-error (dsh-bridge-toggle-plan-mode) :type 'user-error)
      (should-not posted))))

(ert-deftest dsh-bridge-set-goal-marshals ()
  "set-goal marshals the objective, skips a no-op, and reads a cap on prefix."
  (let ((section (dsh-bridge-test--goal-section "active" "armed" "old")))
    (let ((calls nil))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--session-goal) (lambda (_id) section))
                ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
                ((symbol-function 'read-string) (lambda (&rest _) "new"))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (push (list method path payload) calls)
                   (cons 200 '((ok . t) (operation . "updated") (objective . "new"))))))
        (dsh-bridge-set-goal)
        (should (equal (car calls) '("POST" "/goal/set" ((sessionId . "s1") (objective . "new")))))))
    ;; An unchanged objective with no cap change sends nothing.
    (let ((posted nil))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--session-goal) (lambda (_id) section))
                ((symbol-function 'read-string) (lambda (&rest _) "old"))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (&rest _) (setq posted t) (cons 200 nil))))
        (dsh-bridge-set-goal)
        (should-not posted)))
    ;; A prefix argument reads and sends the round cap.
    (let ((calls nil))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--session-goal) (lambda (_id) section))
                ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
                ((symbol-function 'read-string) (lambda (&rest _) "old"))
                ((symbol-function 'read-number) (lambda (&rest _) 20))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (push (list method path payload) calls)
                   (cons 200 '((ok . t) (operation . "updated") (objective . "old"))))))
        (dsh-bridge-set-goal 4)
        (should (equal (car calls) '("POST" "/goal/set" ((sessionId . "s1") (objective . "old") (maxGoalRounds . 20)))))))
    ;; Empty input re-prompts rather than sending an empty objective.
    (let ((calls nil)
          (responses '("" "new")))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--session-goal) (lambda (_id) section))
                ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
                ((symbol-function 'read-string) (lambda (&rest _) (pop responses)))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (push (list method path payload) calls)
                   (cons 200 '((ok . t) (operation . "updated") (objective . "new"))))))
        (dsh-bridge-set-goal)
        (should (equal (cdr (assq 'objective (nth 2 (car calls)))) "new"))))
    ;; A failed fresh read refuses rather than editing the stale goal.
    (let ((dsh-bridge--session-goal (list (cons "s1" section)))
          (dsh-bridge--focus nil)
          (dsh-bridge--dispatcher-roster nil)
          (posted nil))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method &rest _)
                   (when (equal method "POST") (setq posted t))
                   (cons 500 nil))))
        (should-error (dsh-bridge-set-goal) :type 'user-error)
        (should-not posted)))))

(ert-deftest dsh-bridge-set-goal-creates-without-an-existing-goal ()
  "set-goal creates a goal for a session that has none."
  (let ((calls nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--session-goal) (lambda (_id) nil))
              ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
              ((symbol-function 'read-string) (lambda (&rest _) "first"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((ok . t) (operation . "created") (objective . "first"))))))
      (dsh-bridge-set-goal)
      (should (equal (car calls)
                     '("POST" "/goal/set" ((sessionId . "s1") (objective . "first"))))))))

(ert-deftest dsh-bridge-goal-command-marshals ()
  "pause, resume, and clear POST their operation for the target session.
The command never pre-checks a cached goal, so only clear reads one, and
only to refuse when the session has no goal at all."
  (dolist (case '(("pause" . dsh-bridge-pause-goal)
                  ("resume" . dsh-bridge-resume-goal)
                  ("clear" . dsh-bridge-clear-goal)))
    (let ((calls nil))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--session-goal)
                 (lambda (_id) (dsh-bridge-test--goal-section "active" "armed")))
                ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (push (list method path payload) calls)
                   (cons 200 '((ok . t))))))
        (funcall (cdr case))
        (should (equal (car calls)
                       (list "POST" (concat "/goal/" (car case)) '((sessionId . "s1")))))))))

(ert-deftest dsh-bridge-goal-command-refusals ()
  "A goal command refuses without a session, and without a current goal.
The host owns the no-goal refusal for pause/resume (404 `GOAL_NOT_FOUND',
surfaced as a `user-error' rather than acted on from a cache); clear
refuses earlier, since it will not offer to clear a goal that is not there."
  (with-temp-buffer
    (let ((dsh-bridge-pinned-target nil))
      (should-error (dsh-bridge-pause-goal) :type 'user-error)))
  (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
            ((symbol-function 'dsh-bridge--request)
             (lambda (&rest _) (cons 404 '((error . "no current goal")
                                           (code . "GOAL_NOT_FOUND"))))))
    (should-error (dsh-bridge-pause-goal) :type 'user-error)
    (should-error (dsh-bridge-resume-goal) :type 'user-error))
  (let ((posted nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--session-goal) (lambda (_id) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (setq posted t) (cons 200 nil))))
      (should-error (dsh-bridge-clear-goal) :type 'user-error)
      (should-not posted))))

(ert-deftest dsh-bridge-toggle-plan-mode-uses-pinned-target ()
  "From an unrelated buffer, a mutation verb acts on the pinned target.
The dispatcher's state-changing verbs no longer require a bridge buffer:
the user-pinned default is an explicit target."
  (let ((dsh-bridge-pinned-target "s1")
        (dsh-bridge--session-plan '(("s1" . ((active . nil)))))
        (dsh-bridge--session-goal nil)
        (calls nil))
    (cl-letf (((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((outcome . "committed"))))))
      (with-temp-buffer
        (dsh-bridge-toggle-plan-mode))
      ;; The cached plan says inactive, so the toggle queues plan mode on.
      (should (equal (car calls)
                     (list "POST" "/plan-mode"
                           '((sessionId . "s1") (active . t))))))))

(ert-deftest dsh-bridge-toggle-goal-dispatches ()
  "toggle-goal pauses an armed active goal and resumes anything else.
The activation is a sibling of the goal snapshot, so reading it from the
wrong level would silently turn every toggle into a resume."
  (dolist (case '(("active" "armed" "/goal/pause")
                  ("active" "disarmed" "/goal/resume")
                  ("paused" "armed" "/goal/resume")))
    (let ((calls nil))
      (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
                ((symbol-function 'dsh-bridge--session-goal)
                 (lambda (_id) (dsh-bridge-test--goal-section (nth 0 case) (nth 1 case))))
                ((symbol-function 'dsh-bridge--plan-goal-refresh) (lambda (&rest _) nil))
                ((symbol-function 'dsh-bridge--request)
                 (lambda (method path payload)
                   (push (list method path payload) calls)
                   (cons 200 '((ok . t))))))
        (dsh-bridge-toggle-goal)
        (should (equal (nth 1 (car calls)) (nth 2 case)))))))

(ert-deftest dsh-bridge-effective-session-resolution ()
  "The resolver ladder: the buffer's own binding, then the pinned target.
REQUIRE signals instead of returning nil; NODEFAULT skips the default
fallback; a DSH-Sessions buffer's binding is the row at point."
  (let ((dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (dsh-bridge-describe-mode)
      (setq-local dsh-bridge--describe-session "s1")
      (should (equal (dsh-bridge--effective-session) "s1"))))
  ;; A plain buffer has only the pinned target; REQUIRE accepts it.
  (let ((dsh-bridge-pinned-target "s9"))
    (with-temp-buffer
      (should (equal (dsh-bridge--effective-session) "s9"))
      (should (equal (dsh-bridge--effective-session nil nil t) "s9"))
      (should-not (dsh-bridge--effective-session nil t))))
  ;; With no binding and no default, REQUIRE signals.
  (let ((dsh-bridge-pinned-target nil))
    (with-temp-buffer
      (should-not (dsh-bridge--effective-session))
      (should-error (dsh-bridge--effective-session nil nil t)
                    :type 'user-error)))
  ;; A DSH-Sessions buffer's binding is the row at point, not the default.
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))
                                      ((id . "s2") (title . "U") (live . t))))
        (dsh-bridge-pinned-target "s9"))
    (cl-letf (((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 dsh-bridge--sessions-cache))))
      (unwind-protect
          (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
            (dsh-bridge-sessions-mode)
            (dsh-bridge--list-sessions-in-buffer)
            (should (dsh-bridge--sessions-goto-id "s2"))
            (should (equal (dsh-bridge--effective-session) "s2"))
            (should (equal (dsh-bridge--effective-session nil nil t) "s2")))
        (when (buffer-live-p (get-buffer dsh-bridge-sessions-buffer-name))
          (kill-buffer dsh-bridge-sessions-buffer-name))))))

(ert-deftest dsh-bridge-describe-goal-no-action-buttons ()
  "The Goal section renders its facts without in-buffer action buttons.
Goal mutations live on the transient menu and the header cells, so the
report no longer offers an Actions row."
  (dsh-bridge-test--with-describe
      (list (cons 'goal (dsh-bridge-test--goal-section "active" "armed" "fix it")))
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (goto-char (point-min))
      (should (search-forward "Goal" nil t))
      (should (search-forward "Objective" nil t))
      (should (search-forward "fix it" nil t))
      (should-not (search-forward "Actions" nil t))
      (dolist (label '("edit" "pause" "clear"))
        (goto-char (point-min))
        (should-not (re-search-forward (concat "\\_<" label "\\_>") nil t))))))

(ert-deftest dsh-bridge-menu-plan-goal-state ()
  "The menu checkboxes and shading read the live caches."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (live . t))))
        (dsh-bridge--session-plan '(("s1" . ((active . t)))))
        (dsh-bridge--session-goal
         (list (cons "s1" (dsh-bridge-test--goal-section "active" "armed")))))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1")))
      (should (dsh-bridge--menu-plan-available))
      (should (dsh-bridge--menu-plan-selected))
      (should (dsh-bridge--menu-goal-available))
      (should (dsh-bridge--menu-goal-selected)))
    ;; A cold session keeps the Plan Mode item enabled (the durable
    ;; projection gives the direction) but shades Goal Active (activation
    ;; is process-local).
    (setq dsh-bridge--sessions-cache '(((id . "s1") (live . nil))))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1")))
      (should (dsh-bridge--menu-plan-available))
      (should-not (dsh-bridge--menu-goal-available)))
    ;; A complete goal shades the Goal Active item.
    (setq dsh-bridge--sessions-cache '(((id . "s1") (live . t)))
          dsh-bridge--session-goal
          (list (cons "s1" (dsh-bridge-test--goal-section "complete" "disarmed"))))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1")))
      (should-not (dsh-bridge--menu-goal-available)))))

(ert-deftest dsh-bridge-menu-plan-goal-seed-on-open ()
  "The menu helpers seed an uncached session through the read-through fetch.
A DSH-Sessions buffer has no other seed path, so the items must not stay
shaded until another buffer seeds the session."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (live . t))))
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil)
        (fetches 0))
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (setq fetches (1+ fetches))
                 (cons 200 '((plan . ((active . t))) (goal . nil))))))
      (should (dsh-bridge--menu-plan-available))
      (should (dsh-bridge--menu-plan-selected))
      ;; The goal seeds from the same request; a nil goal shades its item.
      (should-not (dsh-bridge--menu-goal-available))
      ;; Read-through: the evaluations above fetched exactly once.
      (should (= fetches 1)))
    ;; A goal-only entry still seeds the missing plan section: the guard
    ;; requires both entries, so one section alone never satisfies it.
    (setq dsh-bridge--session-plan nil
          dsh-bridge--session-goal
          (list (cons "s1" (dsh-bridge-test--goal-section "active" "armed")))
          fetches 0)
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload)
                 (setq fetches (1+ fetches))
                 (cons 200 '((plan . ((active . t))) (goal . nil))))))
      (should (dsh-bridge--menu-plan-available))
      (should (= fetches 1)))
    ;; A failed seed leaves the items shaded without erroring.
    (setq dsh-bridge--session-plan nil
          dsh-bridge--session-goal nil)
    (cl-letf (((symbol-function 'dsh-bridge--effective-session) (lambda (&rest _) "s1"))
              ((symbol-function 'dsh-bridge--request)
               (lambda (_method _path _payload) (cons 500 nil))))
      (should-not (dsh-bridge--menu-plan-available)))))

(ert-deftest dsh-bridge-tools-menu-installed ()
  "The Tools menu carries the DSH Bridge submenu built by `easy-menu-define'."
  (should (keymapp dsh-bridge-menu))
  (should (easy-menu-item-present-p nil '("Tools") "DSH Bridge"))
  (should (easy-menu-item-present-p dsh-bridge-menu nil "Stop Running Session")))

(ert-deftest dsh-bridge-menu-target-enable-states ()
  "Stop and compact shade by the confirmed target's cached status."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (live . t))))
        (dsh-bridge--session-status nil)
        (dsh-bridge-pinned-target nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil))
    (with-temp-buffer
      ;; No target: neither verb can act.
      (should-not (dsh-bridge--menu-target-running-p))
      (should-not (dsh-bridge--menu-target-idle-p))
      ;; A pinned idle target: compact can act, stop cannot.
      (setq dsh-bridge-pinned-target "s1")
      (should-not (dsh-bridge--menu-target-running-p))
      (should (dsh-bridge--menu-target-idle-p))
      ;; A running target: stop can act, compact cannot.
      (setq dsh-bridge--session-status '(("s1" running . 1000)))
      (should (dsh-bridge--menu-target-running-p))
      (should-not (dsh-bridge--menu-target-idle-p))
      ;; The check is just the status: an archived session that still reads
      ;; idle keeps compact enabled, and the command reports the host's error.
      (setq dsh-bridge--session-status '(("s1" idle))
            dsh-bridge--sessions-cache
            '(((id . "s1") (live . t) (archived . t))))
      (should (dsh-bridge--menu-target-idle-p))
      ;; An advisory dispatcher focus is not a confirmed target.
      (setq dsh-bridge--sessions-cache '(((id . "s1") (live . t)))
            dsh-bridge--focus (cons "s1" 'advisory))
      (should-not (dsh-bridge--confirmed-session t))
      (should-error (dsh-bridge--confirmed-session) :type 'user-error)
      (should-not (dsh-bridge--menu-target-idle-p)))))

(ert-deftest dsh-bridge-menu-session-row-enable-states ()
  "Row verbs shade by the session at point, not by its details."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (live . t) (workspaceId . "w1"))
           ((id . "s2") (live . t) (archived . t))
           ((id . "s3") (live . t)))))
    (with-temp-buffer
      (dsh-bridge-sessions-mode)
      ;; No row in an empty list.
      (should-not (dsh-bridge--menu-row))
      (should-not (dsh-bridge--menu-row-usable-p))
      (let ((inhibit-read-only t))
        (insert (propertize "s1 row" 'tabulated-list-id "s1") "\n")
        (insert (propertize "s2 row" 'tabulated-list-id "s2") "\n")
        (insert (propertize "s3 row" 'tabulated-list-id "s3")))
      (goto-char (point-min))
      (should (equal (alist-get 'id (dsh-bridge--menu-row)) "s1"))
      (should (dsh-bridge--menu-row-usable-p))
      ;; An archived row still exists (View Latest, Rename) but is not
      ;; usable (Visit, Open, Pin, Archive).
      (forward-line 1)
      (should (equal (alist-get 'id (dsh-bridge--menu-row)) "s2"))
      (should-not (dsh-bridge--menu-row-usable-p))
      ;; A row whose id has no cache entry counts as absent.
      (forward-line 1)
      (let ((inhibit-read-only t))
        (delete-region (line-beginning-position) (point-max))
        (insert (propertize "gone row" 'tabulated-list-id "gone")))
      (goto-char (line-beginning-position))
      (should-not (dsh-bridge--menu-row)))))

(ert-deftest dsh-bridge-describe-session-id-is-plain ()
  "The Id row prints the raw id, with no copy button and no help echo."
  (dsh-bridge-test--with-describe nil
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (goto-char (point-min))
      (search-forward "Id")
      (search-forward "s1")
      (should-not (get-text-property (match-beginning 0) 'help-echo))
      (should-not (button-at (match-beginning 0))))))

(ert-deftest dsh-bridge-describe-session-row-buttons-push-no-history ()
  "A row button acts without entering the help xref history.
The report's buttons are plain actions, not help-xref links, so pressing
one must not disturb `l'/`r' navigation."
  (dsh-bridge-test--with-describe nil
    (dsh-bridge-describe-session "s1")
    (with-current-buffer dsh-bridge-describe-buffer-name
      (let ((stack help-xref-stack)
            (item help-xref-stack-item))
        (goto-char (point-min))
        (search-forward "Directory")
        (search-forward "/tmp")
        (should (button-at (match-beginning 0)))
        (cl-letf (((symbol-function 'find-file) #'ignore))
          (push-button (match-beginning 0)))
        (should (eq help-xref-stack-item item))
        (should (equal help-xref-stack stack))))))

(ert-deftest dsh-bridge-describe-session-uses-effective-session ()
  "Called from a DSH-View buffer, the report targets that buffer's session."
  (let ((dsh-bridge--sessions-cache '(((id . "s9") (title . "view session") (live . t))))
        (dsh-bridge--session-plan nil)
        (dsh-bridge--session-goal nil)
        (dsh-bridge--session-context nil)
        (path nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'dsh-bridge--request)
                     (lambda (_method p &rest _)
                       (setq path p)
                       (cons 200 (dsh-bridge-test--describe-report "s9")))))
            (with-temp-buffer
              (dsh-bridge-view-mode)
              (setq-local dsh-bridge--view-content-session "s9")
              (call-interactively #'dsh-bridge-describe-session)))
          (should (equal path "/session?sessionId=s9")))
      (when (get-buffer dsh-bridge-describe-buffer-name)
        (kill-buffer dsh-bridge-describe-buffer-name)))))

(ert-deftest dsh-bridge-describe-session-link-properties ()
  "A header-line session label is a clickable describe link."
  (let ((label (dsh-bridge--session-link "Title" "s1")))
    (should (equal (get-text-property 0 'mouse-face label) 'highlight))
    (should (equal (get-text-property 0 'help-echo label)
                   "mouse-1: describe this session"))
    (should (equal (get-text-property 0 'dsh-bridge-session-id label) "s1"))
    (should (eq (lookup-key (get-text-property 0 'keymap label) [header-line mouse-1])
                #'dsh-bridge-describe-session-at-mouse)))
  ;; A nil session or empty label is left alone.
  (should (equal (dsh-bridge--session-link "Title" nil) "Title"))
  (should (equal (dsh-bridge--session-link "" "s1") "")))

(ert-deftest dsh-bridge-describe-session-at-mouse-describes ()
  "The header-line mouse handler reads the id and describes it."
  (let ((label (dsh-bridge--session-link "Title" "s1"))
		(got nil))
	(cl-letf (((symbol-function 'dsh-bridge-describe-session)
			   (lambda (id) (setq got id))))
	  ;; A real header-line click's position names no buffer point; the id
	  ;; travels on the clicked string, as (STRING . STR-POS).
	  (dsh-bridge-describe-session-at-mouse
	   (list 'mouse-1
			 (list (selected-window) 'header-line '(0 . 0) 0 (cons label 0))))
	  (should (equal got "s1")))))

(ert-deftest dsh-bridge-format-helpers ()
  "The report's number, duration, and time formatters."
  (should (equal (dsh-bridge--format-number 1234567) "1,234,567"))
  (should (equal (dsh-bridge--format-number 0) "0"))
  (should (equal (dsh-bridge--format-number -1234) "-1,234"))
  (should (equal (dsh-bridge--format-number nil) "—"))
  (should (equal (dsh-bridge--format-duration 450) "450ms"))
  (should (equal (dsh-bridge--format-duration 12300) "12.3s"))
  (should (equal (dsh-bridge--format-duration 133400) "2m 13.4s"))
  ;; A value that rounds up across a unit boundary is shown in the larger
  ;; unit, not as "60.0s".
  (should (equal (dsh-bridge--format-duration 59999) "1m 00.0s"))
  ;; The compact style is the live run clock's whole-second form.
  (should (equal (dsh-bridge--format-duration 65000 'compact) "1m 5s"))
  (should (equal (dsh-bridge--format-duration 3600000 'compact) "1h 0m 0s"))
  ;; A float `seconds' must not reach `%', which only takes integers: a
  ;; long-running session's tool time (here 1h 35m) used to signal
  ;; `wrong-type-argument integer-or-marker-p 5701.55' and abort the report.
  (should (equal (dsh-bridge--format-duration 3600000) "1h 0m"))
  (should (equal (dsh-bridge--format-duration 5701550) "1h 35m"))
  (should (equal (dsh-bridge--format-duration nil) "—"))
  (should (equal (dsh-bridge--format-duration -5) "0ms"))
  (should (equal (dsh-bridge--format-time nil) "—")))

(ert-deftest dsh-bridge-describe-entry-points ()
  "The report is reachable from the transient and the view/sessions maps."
  (should (eq (lookup-key dsh-bridge-view-mode-map (kbd "D"))
              #'dsh-bridge-describe-session))
  (should (eq (lookup-key dsh-bridge-sessions-mode-map (kbd "D"))
              #'dsh-bridge-describe-session))
  (should (eq (plist-get (cdr (transient-get-suffix 'dsh-bridge "D")) :command)
              #'dsh-bridge-describe-session))
  (should-not (eq (lookup-key dsh-bridge-prompt-mode-map (kbd "D"))
                  #'dsh-bridge-describe-session)))

(ert-deftest dsh-bridge-describe-auto-refresh-schedules ()
  "A visible report for the completed turn's session schedules a refresh.
Another session, an invisible report, or the option off does not."
  (dsh-bridge-test--with-describe nil
    (dsh-bridge-describe-session "s1")
    (let ((scheduled nil))
      (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                ((symbol-function 'run-at-time)
                 (lambda (_secs _repeat function &rest args)
                   (setq scheduled (cons function args)))))
        (dsh-bridge--describe-maybe-refresh "s1")
        (should scheduled))
      (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                ((symbol-function 'run-at-time)
                 (lambda (&rest _) (ert-fail "scheduled for another session"))))
        (dsh-bridge--describe-maybe-refresh "other"))
      (let ((dsh-bridge-describe-auto-refresh nil))
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                  ((symbol-function 'run-at-time)
                   (lambda (&rest _) (ert-fail "scheduled with the option off"))))
          (dsh-bridge--describe-maybe-refresh "s1"))))))

;;; Attachments

(defun dsh-bridge-test--temp-file (name content)
  "Create a temporary file called NAME holding CONTENT; return its path."
  (let ((file (make-temp-file (concat "dsh-bridge-" name))))
    (with-temp-file file (insert content))
    file))

(defun dsh-bridge-test--kill-prompt-buffer ()
  "Kill every live DSH-Prompt buffer."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (eq major-mode 'dsh-bridge-prompt-mode)
	(kill-buffer buffer))))
  (let ((buffer (get-buffer dsh-bridge-prompt-buffer-name)))
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(ert-deftest dsh-bridge-insert-attachment-tag-roundtrip ()
  "`dsh-bridge--insert-attachment-tag' escapes the path and emits one tag line.
Escaping no longer lives in its own helper, so this drives the command and
checks the round-trip: a path with quotes and backslashes parses back
unchanged, several tags come out in order, and a relative `filename' is
malformed and stays as text."
  (let ((quoted "/tmp/a \"quoted\" \\ file.png")
        (one "/tmp/one.txt")
        (two "/tmp/two.png"))
    ;; The escaped path in the emitted tag round-trips to the original value.
    (with-temp-buffer
      (dsh-bridge--insert-attachment-tag quoted)
      (let ((parsed (dsh-bridge--parse-attachments
                     (concat (buffer-string) "body\n"))))
        (should (equal (cdr parsed) (list (list :path quoted))))
        (should (equal (car parsed) "body\n"))))
    ;; Tags inserted among text are extracted in order and removed.
    (with-temp-buffer
      (insert "lead\n")
      (dsh-bridge--insert-attachment-tag one)
      (insert "middle\n")
      (dsh-bridge--insert-attachment-tag two)
      (insert "tail\n")
      (let ((parsed (dsh-bridge--parse-attachments (buffer-string))))
        (should (equal (cdr parsed)
                       (list (list :path one) (list :path two))))
        (should (equal (car parsed) "lead\nmiddle\ntail\n"))))
    ;; A relative `filename' is not a valid tag and stays as text.
    (let ((parsed (dsh-bridge--parse-attachments
                   "<#attachment filename=\"rel.txt\">\nbody")))
      (should (null (cdr parsed)))
      (should (equal (car parsed) "<#attachment filename=\"rel.txt\">\nbody")))))

(ert-deftest dsh-bridge-attachment-payload-order-and-type ()
  "The wire payload is a vector of path alists in ATTACHMENTS order."
  (let ((payload (dsh-bridge--attachment-payload
                  (list (list :path "/tmp/a.png")
                        (list :path "/tmp/b.txt")
                        (list :path "/tmp/c.png")))))
    ;; A vector, so `json-encode' emits a JSON array: `json-encode-list'
    ;; DWIMs a plain list of plists into an object.
    (should (vectorp payload))
    (should (equal (append payload nil)
                   (list (list (cons 'path "/tmp/a.png"))
                         (list (cons 'path "/tmp/b.txt"))
                         (list (cons 'path "/tmp/c.png")))))))

(ert-deftest dsh-bridge-attach-file-inserts-tag ()
  "`dsh-bridge-attach-file' inserts one tag line per attached file."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "one.txt" "hello")))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
          (with-temp-buffer
            (dsh-bridge-prompt-mode)
            (dsh-bridge-attach-file (list file))
            (should (= (dsh-bridge--attachment-count) 1))
            (should (string-match-p (regexp-quote file) (buffer-string)))))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-attachment-tag-search-recognizes ()
  "The font-lock matcher recognizes exactly the parser's tag shape.
A well-formed tag line matches and leaves group 1 on the tag text; a
relative `filename' and a tag embedded in prose do not."
  (with-temp-buffer
    (insert "<#attachment filename=\"/tmp/one.txt\">\n"
            "<#attachment filename=\"relative.txt\">\n"
            "prose <#attachment filename=\"/tmp/two.txt\">\n"
            "  <#attachment filename=\"/tmp/three.txt\">\n")
    (goto-char (point-min))
    (should (dsh-bridge--attachment-tag-search (point-max)))
    (should (equal (match-string 1) "<#attachment filename=\"/tmp/one.txt\">"))
    (goto-char (match-end 0))
    (should (dsh-bridge--attachment-tag-search (point-max)))
    (should (equal (match-string 1) "<#attachment filename=\"/tmp/three.txt\">"))
    (goto-char (match-end 0))
    (should-not (dsh-bridge--attachment-tag-search (point-max)))))

(ert-deftest dsh-bridge-attachment-tag-font-lock ()
  "An attachment tag is font-locked exactly while it is recognizable.
The highlight carries `rear-nonsticky', so typing after the tag does not
inherit the face, and editing the tag out of shape (or a relative
`filename') drops the highlight."
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (font-lock-mode 1)
    (dsh-bridge--insert-attachment-tag "/tmp/locked.txt")
    (font-lock-ensure)
    (should (eq (get-text-property (point-min) 'face)
                'dsh-bridge-attachment-face))
    (should (get-text-property (point-min) 'rear-nonsticky))
    ;; Text typed at the end of the tag line does not inherit the face.
    (goto-char (1- (point-max)))
    (let ((last-command-event ?Z)) (self-insert-command 1))
    (should-not (get-text-property (1- (point)) 'face))
    ;; A hand-typed tag is highlighted too: the text is the source of truth.
    (erase-buffer)
    (insert "<#attachment filename=\"/tmp/typed.txt\">\n")
    (font-lock-ensure)
    (should (eq (get-text-property (point-min) 'face)
                'dsh-bridge-attachment-face))
    ;; Clobbering the tag clears the highlight on the next fontification.
    (goto-char (point-min))
    (let ((inhibit-read-only t)) (delete-char 1))
    (font-lock-ensure)
    (should-not (text-property-any (point-min) (point-max)
                                   'face 'dsh-bridge-attachment-face))
    ;; A relative filename is not a recognisable tag, so it is not highlighted.
    (erase-buffer)
    (insert "<#attachment filename=\"relative.txt\">\n")
    (font-lock-ensure)
    (should-not (text-property-any (point-min) (point-max)
                                   'face 'dsh-bridge-attachment-face))))

(ert-deftest dsh-bridge-attach-file-refuses-directory ()
  "A directory is not an attachable file."
  (dsh-bridge-test--kill-prompt-buffer)
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (should-error (dsh-bridge-attach-file (list temporary-file-directory))
                  :type 'user-error))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-attach-file-dired-marks ()
  "In Dired, the marked files are all attached."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((first (dsh-bridge-test--temp-file "dired-a.txt" "a"))
        (second (dsh-bridge-test--temp-file "dired-b.txt" "b")))
    (unwind-protect
        (cl-letf (((symbol-function 'dired-get-marked-files)
                   (lambda (&rest _) (list first second)))
                  ((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
          (with-temp-buffer
            (setq major-mode 'dired-mode)
            (call-interactively #'dsh-bridge-attach-file))
          (with-current-buffer dsh-bridge-prompt-buffer-name
            (should (= (dsh-bridge--attachment-count) 2))))
      (delete-file first)
      (delete-file second)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-attach-buffer-file-stages-visiting-file ()
  "`dsh-bridge-attach-buffer-file' attaches the buffer's visited file."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "visited.txt" "x")))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
          (with-temp-buffer
            (setq buffer-file-name file)
            (dsh-bridge-attach-buffer-file))
          (with-current-buffer dsh-bridge-prompt-buffer-name
            (should (= (dsh-bridge--attachment-count) 1))
            (should (string-match-p (regexp-quote file) (buffer-string)))))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-attach-buffer-file-refuses-non-file ()
  "A buffer that visits no file cannot attach one."
  (with-temp-buffer
    (should-error (dsh-bridge-attach-buffer-file) :type 'user-error)))

(ert-deftest dsh-bridge-clear-attachments-removes-tags ()
  "`dsh-bridge-clear-attachments' removes tag lines but keeps the text."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "clear.txt" "x")))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (insert "keep me\n")
          (dsh-bridge--insert-attachment-tag file)
          (dsh-bridge-clear-attachments)
          (should (= (dsh-bridge--attachment-count) 0))
          (should (equal (buffer-string) "keep me\n")))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-send-and-exit-carries-attachments ()
  "A send uploads the tag lines and strips them from the sent text; success
removes them from the kept text."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "shot.png" "pngbytes"))
        (captured nil)
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--prompt-session "s1")
        (dsh-bridge--last-sent nil))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (insert "look at this\n")
          (dsh-bridge--insert-attachment-tag file)
          (cl-letf (((symbol-function 'dsh-bridge-send-text)
                     (lambda (text &optional on-success attachments _mode)
                       (setq captured (list text attachments))
                       (when on-success (funcall on-success "s1"))))
                    ((symbol-function 'dsh-bridge--prompt-exit)
                     (lambda (&rest _) nil)))
            (dsh-bridge-send-and-exit))
          (should (equal (car captured) "look at this\n"))
          (should (equal (cadr captured) (list (list :path file))))
          (should (= (dsh-bridge--attachment-count) 0))
          (should (equal (buffer-string) "look at this\n")))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-send-and-exit-attachment-only ()
  "A prompt with no text but an attachment is allowed."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "only.txt" "x"))
        (captured 'uncalled)
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--prompt-session "s1"))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (dsh-bridge--insert-attachment-tag file)
          (cl-letf (((symbol-function 'dsh-bridge-send-text)
                     (lambda (text &optional on-success _attachments _mode)
                       (setq captured text)
                       (when on-success (funcall on-success "s1"))))
                    ((symbol-function 'dsh-bridge--prompt-exit)
                     (lambda (&rest _) nil)))
            (dsh-bridge-send-and-exit))
          (should (equal captured "")))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-send-and-exit-empty-reports ()
  "Neither text nor attachments sends; the command refuses with a `user-error'."
  (let ((sent nil))
    (with-temp-buffer
      (dsh-bridge-prompt-mode)
      (cl-letf (((symbol-function 'dsh-bridge-send-text)
                 (lambda (&rest _) (setq sent t))))
        (should-error (dsh-bridge-send-and-exit) :type 'user-error))
      (should-not sent))))

(ert-deftest dsh-bridge-send-and-exit-failure-keeps-attachments ()
  "A failed send leaves the tag lines in place for a retry."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "keep.txt" "x"))
        (dsh-bridge-prompt-resend-confirm nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--prompt-session "s1"))
    (unwind-protect
        (with-current-buffer (get-buffer-create dsh-bridge-prompt-buffer-name)
          (dsh-bridge-prompt-mode)
          (insert "text\n")
          (dsh-bridge--insert-attachment-tag file)
          (cl-letf (((symbol-function 'dsh-bridge-send-text)
                     (lambda (&rest _) nil)))
            (dsh-bridge-send-and-exit))
          (should (= (dsh-bridge--attachment-count) 1)))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-attach-file-binds-invoking-session ()
  "Attaching from a session-carrying buffer creates the prompt buffer
bound to the invoking buffer's effective session, not to the default."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "bind.txt" "x"))
        (dsh-bridge-pinned-target nil))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (&rest _) nil)))
          (with-temp-buffer
            (setq major-mode 'dsh-bridge-view-mode)
            (setq dsh-bridge--view-content-session "view-session-42")
            (dsh-bridge-attach-file (list file)))
          (let ((prompt (dsh-bridge--prompt-buffer-bound-to
			 "view-session-42")))
	    (should prompt)
	    (with-current-buffer prompt
	      (should (equal dsh-bridge--prompt-session
			     "view-session-42")))))
      (delete-file file)
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-send-text-skips-history-for-attachment-only ()
  "An attachment-only send records no history entry and leaves
`dsh-bridge--last-sent' alone; a text send still records both."
  (let ((dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--prompt-history nil)
        (dsh-bridge--last-sent nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
               (lambda (_m _p _pl) (list nil "{\"sessionId\":\"s1\"}" 200)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'message) #'ignore))
      (dsh-bridge-test--with-prompt-session "s1"
        (dsh-bridge-send-text "" nil '((:path "/tmp/x.png")))
        (should (null dsh-bridge--prompt-history))
        (should (null dsh-bridge--last-sent))
        (dsh-bridge-send-text "hello"))
      (should (equal (cdr (assoc "s1" dsh-bridge--prompt-history)) '("hello")))
      (should (equal (caar dsh-bridge--last-sent) "s1")))))

(ert-deftest dsh-bridge-prompt-header-attachment-count ()
  "The header never carries an attachment count; the buffer's tags show it."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((file (dsh-bridge-test--temp-file "hdr.txt" "x"))
        (dsh-bridge--sessions-cache nil)
        (dsh-bridge--session-status nil))
    (unwind-protect
        (with-temp-buffer
          (dsh-bridge-prompt-mode)
          (insert "text\n")
          (should-not (string-match-p "📎" (dsh-bridge--prompt-header-line)))
          (dsh-bridge--insert-attachment-tag file)
          (should-not (string-match-p "📎" (dsh-bridge--prompt-header-line))))
      (delete-file file))))

;;; Approval requests

(defun dsh-bridge-test--pending-approval-registry (session approval &optional plist)
  "A `dsh-bridge--pending-approvals' registry with one APPROVAL for SESSION."
  (list (cons session
              (list (cons approval
                          (or plist
                              (list :tool-name "bash"
                                    :call-id "c1"
                                    :reason "escalate sandbox to danger-full-access: need /etc"
                                    :detail '((name . "bash")
                                              (arguments . "{\"command\":\"true\"}")))))))))

(defun dsh-bridge-test--kill-approval-display ()
  "Kill the shared read-only approval display buffer, if any."
  (when (get-buffer dsh-bridge-approval-buffer-name)
    (kill-buffer (get-buffer dsh-bridge-approval-buffer-name))))

(ert-deftest dsh-bridge-approval-arrive-and-glyph ()
  "An approval frame records a pending approval, lights the awaiting glyph, and
spells out \"awaiting approval\" in the shown view header; a repeat frame for
the same approval id (the host's reconnect replay) refreshes the stored copy
silently; the defensive turn-complete clear drops the registry."
  (let ((dsh-bridge--pending-approvals nil)
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (messages 0))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) (cl-incf messages)))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--view-await-refresh) #'ignore))
      (dsh-bridge--approval-arrive "s1" "a1" (list :tool-name "bash" :call-id "c1"
                                                   :reason "first" :detail nil))
      (dsh-bridge--approval-arrive "s1" "a1" (list :tool-name "bash" :call-id "c1"
                                                   :reason "second" :detail nil)))
    (should (equal messages 1))
    (should (equal (length (cdr (assoc "s1" dsh-bridge--pending-approvals))) 1))
    (should (equal (plist-get (cdadr (assoc "s1" dsh-bridge--pending-approvals))
                              :reason)
                   "second"))
    ;; Approvals share the ask-user "asking" state: there is no separate
    ;; approval glyph, so a parked approval lights the same indicator.
    (let ((dsh-bridge-status-indicator 'emoji))
      (should (string= (dsh-bridge--status-glyph "s1") "💬")))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (should (string-match-p "awaiting approval" (dsh-bridge--view-header-line))))
    (dsh-bridge-test--notification-turn-complete "s1")
    (should-not dsh-bridge--pending-approvals)
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-approval-body-renders-tool-reason-and-detail ()
  "The approval body names the tool, the asker's reason, and the pending tool
call's arguments (pretty-printed JSON)."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge-approval-answer 'all))
    (let ((body (dsh-bridge--approval-body
                 "s1"
                 (list :tool-name "bash"
                       :call-id "c1"
                       :reason "escalate sandbox to danger-full-access: need /etc/shadow"
                       :detail '((name . "bash")
                                 (arguments . "{\"command\":\"cat /etc/shadow\"}"))))))
      (should (string-match-p "requests approval" body))
      (should (string-match-p "Tool: bash" body))
      (should (string-match-p "need /etc/shadow" body))
      (should (string-match-p "cat /etc/shadow" body))
      ;; The arguments are pretty-printed rather than shown as one long line.
      (should (string-match-p "{\n  \"command\": \"cat /etc/shadow\"\n}" body))
      (should-not (string-match-p "Approval answering is disabled" body)))))

(ert-deftest dsh-bridge-approval-notify-only-shows-and-refuses ()
  "With `dsh-bridge-approval-answer' at `notify-only' the details still render
with a note that answering is disabled, `dsh-bridge-answer' displays them
instead of prompting, and `dsh-bridge--approval-decide' refuses to POST."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge-approval-answer 'notify-only)
        (dsh-bridge--pending-approvals
         (dsh-bridge-test--pending-approval-registry "s1" "a1"))
        (posted nil) (prompted nil) (shown nil))
    (let ((body (dsh-bridge--approval-body
                 "s1" (list :tool-name "bash" :reason "r" :detail nil))))
      (should (string-match-p "Approval answering is disabled" body)))
    (cl-letf (((symbol-function 'dsh-bridge--approval-show)
               (lambda (session _plist) (setq shown session)))
              ((symbol-function 'dsh-bridge--approval-prompt)
               (lambda (&rest _) (setq prompted t)))
              ((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (setq posted t) (list nil "{\"accepted\":true}" 200))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-answer))
      (should (equal shown "s1"))
      (should-not prompted)
      (should-error (dsh-bridge--approval-decide "s1" "a1" "allowed-once" "x")
                    :type 'user-error))
    (should-not posted)))

(ert-deftest dsh-bridge-approval-show-renders-read-only ()
  "The display-only path fills the shared buffer with the request details,
leaves it read-only, and displays it from the top."
  (let ((dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (unwind-protect
        (save-window-excursion
          (dsh-bridge--approval-show
           "s1" (list :tool-name "bash" :reason "need /etc/shadow" :detail nil))
          (with-current-buffer dsh-bridge-approval-buffer-name
            (should (eq major-mode 'special-mode))
            (should buffer-read-only)
            (should (= (point) (point-min)))
            (should (string-match-p "Tool: bash" (buffer-string)))
            (should (string-match-p "need /etc/shadow" (buffer-string)))))
      (dsh-bridge-test--kill-approval-display))))

(ert-deftest dsh-bridge-approval-prompt-shows-details ()
  "The decision prompt shows the request's details immediately, alongside the
three labelled choices."
  (let ((dsh-bridge-approval-answer 'all)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (captured nil))
    (cl-letf (((symbol-function 'read-multiple-choice)
               (lambda (&rest args) (setq captured args) nil)))
      (dsh-bridge--approval-prompt
       "s1" "a1" (list :tool-name "bash" :reason "need it" :detail nil)))
    (should (string-match-p "\\`Approve bash\\? " (nth 0 captured)))
    (should (string-match-p "Tool: bash" (nth 2 captured)))
    (should (eq (nth 3 captured) t))
    (should (equal (mapcar #'car (nth 1 captured)) '(?y ?n ?c)))))

(ert-deftest dsh-bridge-approval-prompt-posts-wire-payloads ()
  "Each decision offered by the prompt POSTs `/dsh-bridge/approval' with the
approval id, session id, and matching decision string, notes the outcome for
the view, and exits to the session's view.  A prompt dismissed without a
choice POSTs nothing."
  (dolist (case '((?y "allowed-once" "You allowed this operation once.")
                  (?n "rejected" "You rejected this operation.")
                  (?c "cancelled" "You cancelled this request.")))
    (let ((dsh-bridge-approval-answer 'all)
          (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
          (dsh-bridge--view-answer-notes nil)
          (payloads nil)
          (exited nil))
      (cl-letf (((symbol-function 'read-multiple-choice)
                 (lambda (&rest _) (list (nth 0 case) "name" "desc")))
                ((symbol-function 'dsh-bridge--http)
                 (lambda (_m path payload)
                   (push (cons path payload) payloads)
                   (list nil "{\"accepted\":true}" 200)))
                ((symbol-function 'dsh-bridge--view-for-session)
                 (lambda (session-id) (cons 'view session-id)))
                ((symbol-function 'dsh-bridge--exit-to-view)
                 (lambda (buffer &optional _window) (setq exited buffer)))
                ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
                ((symbol-function 'dsh-bridge--view-await-refresh) #'ignore))
        (dsh-bridge--approval-prompt
         "s1" "a1"
         (list :tool-name "bash" :call-id "c1" :reason "r" :detail nil)))
      (should (equal (car (car payloads)) "/approval"))
      (should (equal (cdr (assq 'decision (cdr (car payloads)))) (nth 1 case)))
      (should (equal (cdr (assq 'approvalId (cdr (car payloads)))) "a1"))
      (should (equal (cdr (assq 'sessionId (cdr (car payloads)))) "s1"))
      (should (equal exited '(view . "s1")))
      (should (equal (plist-get (cdr (assoc "s1" dsh-bridge--view-answer-notes)) :text)
                     (nth 2 case)))))
  ;; A dismissed prompt (RET, or a quit that returns) decides nothing.
  (let ((dsh-bridge-approval-answer 'all)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (posted nil))
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--http)
               (lambda (&rest _) (setq posted t) (list nil "{}" 200))))
      (dsh-bridge--approval-prompt "s1" "a1" (list :tool-name "bash" :detail nil)))
    (should-not posted)))

(ert-deftest dsh-bridge-approval-answered-from-view-keeps-window ()
  "Answering an approval prompted from the DSH-View leaves the view on screen.
The approval prompt reads the minibuffer without switching buffers, so the
exit after the decision runs with the view itself as the old buffer; it must
not quit that window or bury the view."
  (let ((config (current-window-configuration))
        (view (get-buffer-create dsh-bridge-view-buffer-name))
        (dsh-bridge-approval-answer 'all)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--pending-approvals
         (dsh-bridge-test--pending-approval-registry "s1" "a1"))
        (dsh-bridge--view-answer-notes nil)
        (dsh-bridge--turns-cache
         (dsh-bridge-test--view-cache
          (list (dsh-bridge-test--view-turn
                 1 1000 (list (dsh-bridge-test--view-segment "reply" 1100 1)))))))
    (unwind-protect
        (progn
          (with-current-buffer view
            (dsh-bridge-view-mode)
            (dsh-bridge--view-fill
             "s1" (car (dsh-bridge--turns-cache-turns "s1")) nil t t))
          (delete-other-windows)
          (set-window-buffer (selected-window) view)
          (set-buffer view)
          (cl-letf (((symbol-function 'read-multiple-choice)
                     (lambda (&rest _) '(?y "allow once" "desc")))
                    ((symbol-function 'dsh-bridge--http)
                     (lambda (&rest _) (list nil "{\"accepted\":true}" 200)))
                    ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
                    ((symbol-function 'dsh-bridge--session-turns)
                     (lambda (&rest _)
                       (dsh-bridge-test--turns-response-alist
                        (dsh-bridge--turns-cache-turns "s1")))))
            (dsh-bridge--approval-prompt
             "s1" "a1" (list :tool-name "bash" :reason "r" :detail nil)))
          (should (buffer-live-p view))
          (should (get-buffer-window view))
          (should (eq (window-buffer) view))
          (should (eq (current-buffer) view))
          (should (= (length (window-list)) 1)))
      (set-window-configuration config)
      (when (buffer-live-p view) (kill-buffer view)))))

(ert-deftest dsh-bridge-approval-decide-survives-raced-resolved-frame ()
  "The host's `approval-resolved' frame can outrun the decision POST's own
response; the decision still reports its own outcome, exits to the view, and
retires the pending approval exactly once."
  (let ((dsh-bridge--pending-approvals
         (dsh-bridge-test--pending-approval-registry "s1" "a1"))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--view-answer-notes nil)
        (exited nil) (reported nil))
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (setq reported (apply #'format fmt args))))
              ((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--view-await-refresh) #'ignore)
              ((symbol-function 'read-multiple-choice)
               (lambda (&rest _) '(?y "yes" "allow")))
              ((symbol-function 'dsh-bridge--view-for-session)
               (lambda (session-id) (cons 'view session-id)))
              ((symbol-function 'dsh-bridge--exit-to-view)
               (lambda (buffer &optional _window) (setq exited buffer)))
              ((symbol-function 'dsh-bridge--http)
               (lambda (&rest _)
                 (dsh-bridge--approval-resolved "s1" "a1" "allowed-once")
                 (list nil "{\"accepted\":true}" 200))))
      (dsh-bridge--approval-prompt "s1" "a1" (list :tool-name "bash" :detail nil)))
    (should-not dsh-bridge--pending-approvals)
    (should (equal reported "dsh-bridge: You allowed this operation once."))
    (should (equal exited '(view . "s1")))))

(ert-deftest dsh-bridge-approval-resolved-retires-without-jumping ()
  "An `approval-resolved' frame retires the pending approval and refreshes the
status and view, without moving the user's windows."
  (let ((dsh-bridge--pending-approvals
         (dsh-bridge-test--pending-approval-registry "s1" "a1"))
        (rendered 0) (refreshed 0))
    (cl-letf (((symbol-function 'dsh-bridge--status-event-render)
               (lambda (_id) (cl-incf rendered)))
              ((symbol-function 'dsh-bridge--view-await-refresh)
               (lambda (_id) (cl-incf refreshed)))
              ((symbol-function 'dsh-bridge--exit-to-view)
               (lambda (&rest _) (ert-fail "a resolved frame must not jump"))))
      (dsh-bridge--approval-resolved "s1" "a1" "rejected"))
    (should-not dsh-bridge--pending-approvals)
    (should (equal rendered 1))
    (should (equal refreshed 1))
    ;; A late duplicate frame for the same approval is a harmless no-op.
    (cl-letf (((symbol-function 'dsh-bridge--status-event-render) #'ignore)
              ((symbol-function 'dsh-bridge--view-await-refresh) #'ignore))
      (dsh-bridge--approval-resolved "s1" "a1" "cancelled"))
    (should-not dsh-bridge--pending-approvals)))

(ert-deftest dsh-bridge-answer-targeting-approval ()
  "An unbound buffer never prompts for an approval, however many are pending;
a view's explicit session is respected even when another session has the only
pending approval."
  (let ((dsh-bridge-pinned-target nil))
    ;; Exactly one pending approval, but no session at hand: refuse.
    (let ((dsh-bridge--pending-questions nil)
          (dsh-bridge--pending-approvals
           (dsh-bridge-test--pending-approval-registry "s1" "a1"))
          (prompted nil))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (cl-letf (((symbol-function 'dsh-bridge--approval-prompt)
                   (lambda (session approval-id _plist)
                     (setq prompted (list session approval-id)))))
          (should-error (dsh-bridge-answer) :type 'user-error))
        (should-not prompted)))
    ;; Several pending approvals: still no session to answer for.
    (let ((dsh-bridge--pending-questions nil)
          (dsh-bridge--pending-approvals
           (append (dsh-bridge-test--pending-approval-registry "s1" "a1")
                   (dsh-bridge-test--pending-approval-registry "s2" "a2"))))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (should-error (dsh-bridge-answer) :type 'user-error)))
    ;; An explicit view session that has nothing pending reports that, not a
    ;; guess at another session's approval.
    (let ((dsh-bridge--pending-questions nil)
          (dsh-bridge--pending-approvals
           (dsh-bridge-test--pending-approval-registry "s2" "a2"))
          (prompted nil) (msg nil))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (cl-letf (((symbol-function 'dsh-bridge--approval-prompt)
                   (lambda (&rest _) (setq prompted t)))
                  ((symbol-function 'message)
                   (lambda (&rest args) (setq msg (apply #'format args)))))
          (dsh-bridge-answer))
        (should-not prompted)
        (should (string-match-p "no pending query or approval" msg))))))

(ert-deftest dsh-bridge-answer-prefers-question-over-approval ()
  "A session with both registries populated answers the query, not the
approval; an unbound buffer refuses, so the union is never guessed at."
  (let ((dsh-bridge-pinned-target nil))
    ;; Same session: the query wins.
    (let ((dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s1" "Q?"))
          (dsh-bridge--pending-approvals
           (dsh-bridge-test--pending-approval-registry "s1" "a1"))
          (opened nil) (prompted nil))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (b &rest _) (setq opened b)))
                  ((symbol-function 'dsh-bridge--approval-prompt)
                   (lambda (&rest _) (setq prompted t))))
          (dsh-bridge-answer))
        (should (eq (buffer-local-value 'major-mode opened) 'dsh-bridge-question-mode))
        (should-not prompted))
      (when (dsh-bridge--question-find-buffer "q1")
        (kill-buffer (dsh-bridge--question-find-buffer "q1"))))
    ;; One query and one approval in different sessions: an unbound
    ;; buffer refuses rather than guessing across the union.
    (let ((dsh-bridge--pending-questions (dsh-bridge-test--pending-ask "s1" "Q?"))
          (dsh-bridge--pending-approvals
           (dsh-bridge-test--pending-approval-registry "s2" "a2")))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (should-error (dsh-bridge-answer) :type 'user-error)))))

(ert-deftest dsh-bridge-visit-session-pending-approval ()
  "A pending approval sends RET to the answer buffer, before any resume/fetch."
  (let ((approved nil) (ensured nil) (fetched nil)
        (dsh-bridge--pending-approvals
         (dsh-bridge-test--pending-approval-registry "s1" "a1")))
    (cl-letf (((symbol-function 'dsh-bridge--answer-session)
               (lambda (id) (setq approved id)))
              ((symbol-function 'dsh-bridge--ensure-session-live)
               (lambda (_id) (setq ensured t) t))
              ((symbol-function 'dsh-bridge--session-turns)
               (lambda (_id) (setq fetched t) nil)))
      (dsh-bridge-test--visit-session "s1"))
    (should (equal approved "s1"))
    (should-not ensured)
    (should-not fetched)))

(ert-deftest dsh-bridge-view-awaiting-approval-tail ()
  "While a session has a pending approval, a running turn's tail reads as the
approval awaiting note naming the tool and the live `dsh-bridge-answer'
binding; completion drops the tail."
  (let* ((open (dsh-bridge-test--view-turn 7 7000000
                (list (dsh-bridge-test--view-segment "progress" 7001000 1))))
         (done (dsh-bridge-test--view-turn 7 7000000
                (list (dsh-bridge-test--view-segment "progress" 7001000 1))
                8000000 "completed"))
         (dsh-bridge--view-answer-notes nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (let ((dsh-bridge--pending-questions nil)
            (dsh-bridge--pending-approvals
             (dsh-bridge-test--pending-approval-registry "s1" "a1")))
        (let ((rendered (dsh-bridge-test--view-turn-render open "s1")))
          (should (string-prefix-p "progress\n\n" rendered))
          (should (string-match-p "Awaiting approval for bash: press a to review" rendered))
          (should-not (string-match-p "(continuing\\.\\.\\.)" rendered))
          (should (text-property-any 0 (length rendered)
                                     'face 'dsh-bridge-view-awaiting-face rendered)))
        (should (equal (dsh-bridge-test--view-turn-render done "s1") "progress\n\n"))))))

(ert-deftest dsh-bridge-view-awaiting-approval-frames-refresh-tail ()
  "An `approval' frame flips a following view's running marker to the approval
awaiting note; an `approval-resolved' frame flips it back."
  (when (get-buffer dsh-bridge-view-buffer-name)
    (kill-buffer dsh-bridge-view-buffer-name))
  (let* ((open (dsh-bridge-test--view-turn 7 7000000
                (list (dsh-bridge-test--view-segment "progress" 7001000 1))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list open)))
         (dsh-bridge--pending-questions nil)
         (dsh-bridge--pending-approvals nil)
         (dsh-bridge--view-answer-notes nil)
         (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
         (dsh-bridge--session-status nil))
    (with-current-buffer (get-buffer-create dsh-bridge-view-buffer-name)
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      (setq-local dsh-bridge--view-follow t)
      (dsh-bridge--view-fill "s1" open nil t)
      (should (string-match-p "(continuing\\.\\.\\.)" (buffer-string))))
    (cl-letf (((symbol-function 'message) (lambda (&rest _) nil)))
      (dsh-bridge--notification-handle-events
       '(((kind . "approval") (sessionId . "s1") (approvalId . "a1")
          (toolName . "bash") (reason . "escalate"))))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "Awaiting approval for bash" (buffer-string)))
        (should-not (string-match-p "(continuing\\.\\.\\.)" (buffer-string))))
      (dsh-bridge--notification-handle-events
       '(((kind . "approval-resolved") (sessionId . "s1") (approvalId . "a1")
          (outcome . "allowed-once"))))
      (with-current-buffer dsh-bridge-view-buffer-name
        (should (string-match-p "(continuing\\.\\.\\.)" (buffer-string)))))
    (kill-buffer dsh-bridge-view-buffer-name)))

(ert-deftest dsh-bridge-notifications-answer-posture ()
  "The SSE notification request marks `answer=0' exactly when
`dsh-bridge-approval-answer' is `notify-only', so the host knows not to claim
approvals for an Emacs that will not decide them."
  (let ((dsh-bridge-url "http://127.0.0.1:9")
        (dsh-bridge--notifications-process nil)
        (sent nil))
    (cl-letf (((symbol-function 'make-network-process) (lambda (&rest _) 'fake-proc))
              ((symbol-function 'process-send-string)
               (lambda (_proc string) (setq sent string))))
      (let ((dsh-bridge-approval-answer 'all))
        (dsh-bridge--notifications-connect "tok"))
      (should-not (string-match-p "answer=0" sent))
      (should (string-match-p "token=tok " sent))
      (setq sent nil)
      (let ((dsh-bridge-approval-answer 'notify-only))
        (dsh-bridge--notifications-connect "tok"))
      (should (string-match-p "token=tok&answer=0" sent)))))

(ert-deftest dsh-bridge-approval-answer-set-restarts-unless-paused ()
  "Changing the answering posture reconnects a running listener (the host
reads the posture at subscribe time) and leaves a paused one alone."
  (let ((old (default-value 'dsh-bridge-approval-answer)))
    (unwind-protect
        (progn
          (let ((dsh-bridge--notifications-process 'fake-proc) (restarted 0))
            (cl-letf (((symbol-function 'dsh-bridge-notifications-stop)
                       (lambda () (cl-incf restarted)))
                      ((symbol-function 'dsh-bridge-notifications-start)
                       (lambda (&optional _) (cl-incf restarted))))
              (dsh-bridge--approval-answer-set 'dsh-bridge-approval-answer 'notify-only)
              (should (eq (default-value 'dsh-bridge-approval-answer) 'notify-only))
              (should (equal restarted 2))))
          (let ((dsh-bridge--notifications-process 'paused) (restarted 0))
            (cl-letf (((symbol-function 'dsh-bridge-notifications-stop)
                       (lambda () (cl-incf restarted)))
                      ((symbol-function 'dsh-bridge-notifications-start)
                       (lambda (&optional _) (cl-incf restarted))))
              (dsh-bridge--approval-answer-set 'dsh-bridge-approval-answer 'all)
              (should (equal restarted 0)))))
      (set-default 'dsh-bridge-approval-answer old))))

;;; Changed files (the DSH-View footer)

(ert-deftest dsh-bridge-view-changed-files-footer ()
  "A turn that changed files renders a footer after its body: a visit button
per file.  A completed turn with no changes stays clean, and the footer is
opt-out."
  (let* ((files (list (dsh-bridge-test--view-file "src/a.ts" "write")
                      (dsh-bridge-test--view-file "src/b.ts" "edit")))
         (changed (dsh-bridge-test--view-turn
                   7 7000000
                   (list (dsh-bridge-test--view-segment "done" 7001000 1))
                   7002000 nil files))
         (plain (dsh-bridge-test--view-turn
                 7 7000000
                 (list (dsh-bridge-test--view-segment "done" 7001000 1))
                 7002000))
         (expected "Changed files: a.ts b.ts"))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (let ((suffix (dsh-bridge--view-changed-files changed)))
        (should (equal (substring-no-properties suffix) expected))
        ;; A live text button sits at each basename; the button's `path'
        ;; property keeps the full path for the visit action.
        (with-temp-buffer
          (insert suffix)
          (goto-char (point-min))
          (dolist (file '(("a.ts" . "src/a.ts") ("b.ts" . "src/b.ts")))
            (should (search-forward (car file) nil t))
            (let ((button (button-at (match-beginning 0))))
              (should button)
              (should (equal (button-get button 'path) (cdr file)))))))
      ;; A completed turn composes body + blank line + footer, and the
      ;; footer is terminal suffix too: the marker property bounds it so a
      ;; later splice can replace it.
      (let ((render (dsh-bridge-test--view-turn-render changed "s1")))
        (should (equal render (concat "done\n\n" expected)))
        (should (text-property-any 0 (length render)
                                   'dsh-bridge-turn-marker t render)))
      ;; No changes: no footer, and the completed turn renders cleanly.
      (should (null (dsh-bridge--view-changed-files plain)))
      (should (equal (dsh-bridge-test--view-turn-suffix plain "s1") ""))
      ;; The option turns the footer off.
      (let ((dsh-bridge-view-changed-files nil))
        (should (null (dsh-bridge--view-changed-files changed)))
        (should (equal (dsh-bridge-test--view-turn-suffix changed "s1") ""))))))

(ert-deftest dsh-bridge-view-changed-files-open-turn-order ()
  "For an open turn the footer sits between the body and the terminal
furniture, and the marker stays last; the awaiting note still wins the
furniture slot.  A completed turn shows no awaiting note even while one is
pending (the note belongs to a later, open turn)."
  (let* ((seg (dsh-bridge-test--view-segment "progress" 7001000 1))
         (files (list (dsh-bridge-test--view-file "src/a.ts")))
         (open (dsh-bridge-test--view-turn 7 7000000 (list seg) nil nil files))
         (done (dsh-bridge-test--view-turn 7 7000000 (list seg) 8000000 nil files))
         (footer (substring-no-properties (dsh-bridge--view-changed-files open))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1")
      ;; Open turn: body, footer, marker.
      (let ((suffix (dsh-bridge-test--view-turn-suffix open "s1")))
        (should (equal (substring-no-properties suffix)
                       (concat footer "\n\n(continuing...)")))
        (should (text-property-any 0 (length suffix)
                                   'dsh-bridge-turn-marker t suffix)))
      ;; A pending question replaces only the marker, after the footer.
      (let ((dsh-bridge--pending-questions
             (dsh-bridge-test--pending-ask "s1" "Approve?")))
        (let ((suffix (dsh-bridge-test--view-turn-suffix open "s1")))
          (should (equal (substring-no-properties suffix)
                         (concat footer
                                 "\n\n(Awaiting response: press a to view and answer)")))
          (should (text-property-any 0 (length suffix)
                                     'face 'dsh-bridge-view-awaiting-face suffix))
          (should-not (string-match-p "(continuing" suffix))))
      ;; A completed turn drops the awaiting note but keeps the footer.
      (let ((dsh-bridge--pending-questions
             (dsh-bridge-test--pending-ask "s1" "Approve?")))
        (should (equal (substring-no-properties (dsh-bridge-test--view-turn-suffix done "s1"))
                       footer))))))

(ert-deftest dsh-bridge-view-changed-files-buttons ()
  "The footer's button visits the file named by its `path' property."
  (let* ((files (list (dsh-bridge-test--view-file "src/a.ts" "write")))
         (turn (dsh-bridge-test--view-turn
                7 7000000
                (list (dsh-bridge-test--view-segment "done" 7001000 1))
                7002000 nil files))
         (opened nil)
         (suffix (dsh-bridge--view-changed-files turn)))
    (with-temp-buffer
      (setq default-directory "/tmp/")
      (insert suffix)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'find-file) (lambda (file) (setq opened file))))
        (search-forward "a.ts")
        (button-activate (button-at (match-beginning 0)))))
    (should (equal opened "/tmp/src/a.ts"))))

(ert-deftest dsh-bridge-view-changed-files-default-directory ()
  "Rendering sets the view's `default-directory' to the session cwd, so the
footer's visit button resolves a relative path against it at click time."
  (let* ((files (list (dsh-bridge-test--view-file "src/a.ts")))
         (turn (dsh-bridge-test--view-turn
                7 7000000
                (list (dsh-bridge-test--view-segment "done" 7001000 1))
                7002000 nil files))
         (opened nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" turn "/tmp/dsh-session" t)
      (should (equal default-directory "/tmp/dsh-session/"))
      (cl-letf (((symbol-function 'find-file) (lambda (file) (setq opened file))))
        (goto-char (point-min))
        (search-forward "a.ts")
        (button-activate (button-at (match-beginning 0))))
      (should (equal opened "/tmp/dsh-session/src/a.ts")))))

(ert-deftest dsh-bridge-view-changed-files-splice ()
  "An incremental fill replaces the footer with the grown turn's list,
leaving a mid-body point alone."
  (let* ((seg1 (dsh-bridge-test--view-segment "first" 7001000 1))
         (seg2 (dsh-bridge-test--view-segment "second" 7002000 2))
         (one (dsh-bridge-test--view-turn
               7 7000000 (list seg1) nil nil
               (list (dsh-bridge-test--view-file "src/a.ts"))))
         (two (dsh-bridge-test--view-turn
               7 7000000 (list seg1 seg2) nil nil
               (list (dsh-bridge-test--view-file "src/a.ts")
                     (dsh-bridge-test--view-file "src/b.ts"))))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (goto-char 3)
      (dsh-bridge--view-fill "s1" two nil t t)
      (should (equal (buffer-string)
                     (dsh-bridge-test--view-turn-render two "s1")))
      (should (equal (point) 3))
      (let ((prov dsh-bridge--view-provenance))
        (should (equal (plist-get prov :length) 2))
        (should (equal (plist-get prov :first) '(1 . 7001000)))
        (should (equal (plist-get prov :last) '(2 . 7002000)))))))

(ert-deftest dsh-bridge-view-changed-files-only-splice ()
  "A body made only of the footer still splices when text arrives.
The footer's marker then covers the whole buffer, which
`previous-single-property-change' reports as no change; the splice must
recognize that run explicitly instead of appending after the footer."
  (let* ((file (dsh-bridge-test--view-file "src/a.ts"))
         (one (dsh-bridge-test--view-turn
               7 7000000 nil 7003000 "completed" (list file)))
         (two (dsh-bridge-test--view-turn
               7 7000000
               (list (dsh-bridge-test--view-segment "reply" 7001000 1))
               7003000 "completed" (list file)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (should (equal (buffer-string) "Changed files: a.ts"))
      (dsh-bridge--view-fill "s1" two nil t t)
      (should (equal (substring-no-properties (buffer-string))
                     (substring-no-properties
                      (dsh-bridge-test--view-turn-render two "s1"))))
      (should (equal (point) (point-max))))))

(ert-deftest dsh-bridge-view-changed-files-pushed-turn ()
  "A pushed turn renders the changed-files footer from its `/turns' record."
  (dsh-bridge-test--with-receive
    (let ((buf (dsh-bridge--display-received
                (alist-get 'entries dsh-bridge-test--receive-response))))
      (should buf)
      (with-current-buffer buf
        (should (equal dsh-bridge--view-turn 2))
        (should (string-match-p "Changed files: a.ts" (buffer-string)))))))

(ert-deftest dsh-bridge-turns-cache-files-field ()
  "The `/turns' JSON `files' field survives parsing and is stashed in the turn
cache — the footer's attribution source."
  (let* ((json (concat "{\"sessionId\":\"s1\",\"epoch\":0,"
                       "\"turns\":[{\"turn\":2,\"startedAt\":1000,"
                       "\"endedAt\":2000,\"reason\":\"completed\","
                       "\"segments\":[{\"text\":\"done\",\"time\":1500,\"step\":1}],"
                       "\"files\":[{\"path\":\"src/a.ts\",\"op\":\"write\"}]}]}"))
         (dsh-bridge--turns-cache nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (_m _p _payload)
                 (cons 200 (dsh-bridge--parse-json-body json)))))
      (dsh-bridge--turns-cache-fetch "s1"))
    (let* ((turn (car (dsh-bridge--turns-cache-turns "s1")))
           (file (car (alist-get 'files turn))))
      (should (equal (alist-get 'path file) "src/a.ts"))
      (should (equal (alist-get 'op file) "write")))))

;;; Tool bars

(defun dsh-bridge-test--tool-bar-commands (map)
  "The ordered command list of tool-bar MAP, separators skipped."
  (let (commands)
    (dolist (item (cdr map))
      (when (and (consp item)
                 (consp (cdr item))
                 (eq (car (cdr item)) 'menu-item))
        (push (nth 2 (cdr item)) commands)))
    (nreverse commands)))

(ert-deftest dsh-bridge-view-tool-bar ()
  "DSH-View installs a buffer-local tool bar with the expected commands."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (should (local-variable-p 'tool-bar-map))
    (should (keymapp tool-bar-map))
    (should (equal (dsh-bridge-test--tool-bar-commands tool-bar-map)
                   '(dsh-bridge-view-previous-reply dsh-bridge-view-next-reply
                     dsh-bridge-reply dsh-bridge-stop-session
                     dsh-bridge-list-sessions revert-buffer quit-window)))
    ;; From-menu items are keyed by the menu label.
    (should (eq (lookup-key tool-bar-map [Reply]) #'dsh-bridge-reply))))

(ert-deftest dsh-bridge-prompt-tool-bar ()
  "DSH-Prompt installs a buffer-local tool bar with the expected commands."
  (with-temp-buffer
    (dsh-bridge-prompt-mode)
    (should (local-variable-p 'tool-bar-map))
    (should (keymapp tool-bar-map))
    (should (equal (dsh-bridge-test--tool-bar-commands tool-bar-map)
                   '(dsh-bridge-send-and-exit
                     dsh-bridge-attach-file dsh-bridge-prompt-stop-or-erase
                     dsh-bridge-list-sessions quit-window)))
    (should (eq (lookup-key tool-bar-map [Send]) #'dsh-bridge-send-and-exit))))

(ert-deftest dsh-bridge-sessions-tool-bar ()
  "DSH-Sessions installs a buffer-local tool bar with the expected commands."
  (with-temp-buffer
    (dsh-bridge-sessions-mode)
    (should (local-variable-p 'tool-bar-map))
    (should (keymapp tool-bar-map))
    (should (equal (dsh-bridge-test--tool-bar-commands tool-bar-map)
                   '(dsh-bridge-visit-session dsh-bridge-open-session
                     dsh-bridge-create-session dsh-bridge-stop-session
                     dsh-bridge-archive-session dsh-bridge-describe-session
                     revert-buffer quit-window)))
    (should (eq (lookup-key tool-bar-map [Archive\ Session])
                #'dsh-bridge-archive-session))))

(ert-deftest dsh-bridge-describe-tool-bar ()
  "DSH-Describe installs a buffer-local tool bar with the expected commands."
  (with-temp-buffer
    (dsh-bridge-describe-mode)
    (should (local-variable-p 'tool-bar-map))
    (should (keymapp tool-bar-map))
    (should (equal (dsh-bridge-test--tool-bar-commands tool-bar-map)
                   '(dsh-bridge--describe-open-view dsh-bridge--describe-open-prompt
                     revert-buffer quit-window)))
    (should (eq (lookup-key tool-bar-map [Latest\ Turn])
                #'dsh-bridge--describe-open-view))))

(ert-deftest dsh-bridge-tool-bar-other-modes-default ()
  "Question buffers keep the global tool bar."
  (dolist (mode '(dsh-bridge-question-mode))
    (with-temp-buffer
      (funcall mode)
      (should-not (local-variable-p 'tool-bar-map)))))

;;; Compaction

(ert-deftest dsh-bridge-compact-marshals-args ()
  "Compact confirms, then POSTs the view's shown session to /sessions/compact.
The POST is asynchronous: the command reports nothing until the callback
carries the host's settle."
  (let ((calls nil) (callback nil) (msg nil)
        (dsh-bridge--session-context nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (method path payload cb)
                 (push (list method path payload) calls)
                 (setq callback cb)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session))
      (should-not msg)
      (funcall callback
               (cons 200 (list (cons 'ok t)
			       (cons 'text "Compacted 2 history items (~9k tokens).")))))
    (let ((compact (cadr (assoc "/sessions/compact"
                                (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should compact)
      (should (equal (car compact) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr compact))) "s1")))
    (should (string-match-p "Compacted 2 history items" msg))))

(ert-deftest dsh-bridge-compact-running-refuses ()
  "A running session is refused locally without contacting the host."
  (let ((called nil)
        (dsh-bridge--session-status '(("s1" running . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (setq called t) (cons 200 nil)))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (&rest _) (setq called t))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-error (dsh-bridge-compact-session) :type 'user-error)))
    (should-not called)))

(ert-deftest dsh-bridge-compact-pending-ask-refuses ()
  "A session waiting on an ask-user answer is refused locally."
  (let ((called nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--pending-questions '(("s1" "q1" (id . "q1"))))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (setq called t) (cons 200 nil)))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (&rest _) (setq called t))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-error (dsh-bridge-compact-session) :type 'user-error)))
    (should-not called)))

(ert-deftest dsh-bridge-compact-pending-approval-refuses ()
  "A session waiting on an approval is refused locally."
  (let ((called nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--pending-approvals '(("s1" ("a1" . nil))))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (setq called t) (cons 200 nil)))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (&rest _) (setq called t))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-error (dsh-bridge-compact-session) :type 'user-error)))
    (should-not called)))

(ert-deftest dsh-bridge-compact-waking-queue-refuses ()
  "Input queued to start a new turn blocks compaction locally."
  (let ((called nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (method _path _payload)
                 (if (equal method "GET")
                     (cons 200 '((queued . 2) (steering . 0)))
                   (setq called t) (cons 200 nil))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (&rest _) (setq called t))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-error (dsh-bridge-compact-session) :type 'user-error)))
    (should-not called)))

(ert-deftest dsh-bridge-compact-aborts-on-no ()
  "Declining the confirmation sends no compact request; it refuses instead."
  (let ((calls nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (method path payload _callback)
                 (push (list method path payload) calls))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (should-error (dsh-bridge-compact-session) :type 'user-error)))
    (should-not (assoc "/sessions/compact"
                       (mapcar (lambda (c) (cadr c)) calls)))))

(ert-deftest dsh-bridge-compact-noop-echo ()
  "A 200 no-op is final feedback, not an error."
  (let ((callback nil) (msg nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload cb) (setq callback cb)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session))
      (funcall callback
               (cons 200 (list (cons 'ok t) (cons 'text "No compactable history yet.")))))
    (should (string-match-p "No compactable history yet" msg))))

(ert-deftest dsh-bridge-compact-route-errors ()
  "Route failures surface the matching message, including version skew."
  ;; A 409 carries the harness's own busy/cancelled text.
  (let ((callback nil) (msg nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload cb) (setq callback cb)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session))
      (funcall callback
               (cons 409 (list (cons 'error "a compaction is already in progress")))))
    (should (string-match-p "already in progress" msg)))
  ;; 404 while live means the installed plugin predates the route.
  (let ((callback nil) (msg nil)
        (dsh-bridge--session-status '(("s1" idle . 1000)))
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload cb) (setq callback cb)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session))
      (funcall callback (cons 404 (list (cons 'error "unknown")))))
    (should (string-match-p "does not support compaction" msg)))
  ;; 501 means this profile has no compaction command.
  (let ((callback nil) (msg nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload cb) (setq callback cb)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session))
      (funcall callback (cons 501 (list (cons 'error "no compaction command")))))
    (should (string-match-p "no compaction command" msg))))

(ert-deftest dsh-bridge-compact-transport-failure ()
  "A transport failure (nil status) reports plainly, never as \"dsh-bridge: nil\"."
  (let ((callback nil) (msg nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload cb) (setq callback cb)))
              ((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args)))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session))
      (funcall callback (cons nil nil)))
    (should (string-match-p "request failed" msg))
    (should-not (string-match-p "dsh-bridge: nil\\b" msg))))

(ert-deftest dsh-bridge-compact-confirmation-names-context ()
  "The confirmation folds in the cached context occupancy when known, and
names no session label: a title can be arbitrarily long, and the command
always acts on the session at hand."
  (let ((prompt nil)
        (dsh-bridge--session-context '(("s1" . (45000 . 100000))))
        (dsh-bridge--session-status nil)
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--pending-approvals nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "A very long session title") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload _callback) nil))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session)))
    (should (equal prompt "Compact session (45% of context used)?"))
    (should-not (string-match-p "A very long session title" prompt))))

(ert-deftest dsh-bridge-compact-confirmation-bare ()
  "The confirmation omits the context clause when occupancy is unknown."
  (let ((prompt nil)
        (dsh-bridge--session-context nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--pending-questions nil)
        (dsh-bridge--pending-approvals nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (&rest _) (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method _path _payload _callback) nil))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (setq-local dsh-bridge--view-content-session "s1")
        (dsh-bridge-compact-session)))
    (should (equal prompt "Compact session?"))))

(ert-deftest dsh-bridge-compact-sessions-row-target ()
  "In DSH-Sessions the compact targets the row under point."
  (let ((calls nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache
         '(((id . "s1") (title . "T") (live . t) (lastActive . 1000)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--fetch-sessions)
               (lambda () (cons 200 dsh-bridge--sessions-cache)))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (method path payload _callback)
                 (push (list method path payload) calls)))
              ((symbol-function 'message) #'ignore))
      (unwind-protect
          (with-current-buffer (get-buffer-create dsh-bridge-sessions-buffer-name)
            (dsh-bridge-sessions-mode)
            (dsh-bridge--list-sessions-in-buffer)
            (should (dsh-bridge--sessions-goto-id "s1"))
            (dsh-bridge-compact-session))
        (when (buffer-live-p (get-buffer dsh-bridge-sessions-buffer-name))
          (kill-buffer dsh-bridge-sessions-buffer-name))))
    (let ((compact (cadr (assoc "/sessions/compact"
                                (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should compact)
      (should (equal (car compact) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr compact))) "s1")))))

(ert-deftest dsh-bridge-compact-prompt-target ()
  "In DSH-Prompt the compact targets the buffer's bound session."
  (let ((calls nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (method path payload _callback)
                 (push (list method path payload) calls)))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (dsh-bridge-prompt-mode)
        (setq-local dsh-bridge--prompt-session "s1")
        (dsh-bridge-compact-session)))
    (let ((compact (cadr (assoc "/sessions/compact"
                                (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should compact)
      (should (equal (car compact) "POST"))
      (should (equal (cdr (assoc 'sessionId (caddr compact))) "s1")))))

(ert-deftest dsh-bridge-compact-pinned-target ()
  "A buffer naming no session compacts the pinned target instead."
  (let ((calls nil)
        (dsh-bridge-pinned-target "s1")
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'dsh-bridge--request)
               (lambda (method path payload)
                 (push (list method path payload) calls)
                 (cons 200 '((queued . 0) (steering . 0)))))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (method path payload _callback)
                 (push (list method path payload) calls)))
              ((symbol-function 'message) #'ignore))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (dsh-bridge-compact-session)))
    (let ((compact (cadr (assoc "/sessions/compact"
                                (mapcar (lambda (c) (list (cadr c) c)) calls)))))
      (should compact)
      (should (equal (cdr (assoc 'sessionId (caddr compact))) "s1")))))

(ert-deftest dsh-bridge-compact-no-target-refuses ()
  "With no session at hand the command refuses and sends nothing."
  (let ((called nil) (dsh-bridge-pinned-target nil)
        (dsh-bridge--focus nil)
        (dsh-bridge--dispatcher-roster nil))
    (cl-letf (((symbol-function 'dsh-bridge--request)
               (lambda (&rest args) (setq called args) (cons 200 nil)))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (&rest args) (setq called args))))
      (with-temp-buffer
        (dsh-bridge-view-mode)
        (should-error (dsh-bridge-compact-session) :type 'user-error)))
    (should-not called)))

;;; Compaction SSE frames

(defun dsh-bridge-test--frame-feedback (frame &optional displayed)
  "Run compaction FRAME through the notification dispatch, capturing the
message and the deferred `/turns' refetch count.  DISPLAYED is what
`dsh-bridge--view-displayed-p' reports.  Returns (MSG . REFETCHES); a nil
MSG means nothing was echoed."
  (let ((msg nil) (refetches 0)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-compacting nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'message)
               (lambda (&rest args) (setq msg (apply #'format args))))
              ((symbol-function 'run-at-time)
               (lambda (_secs _rep fn &rest _args)
                 (when (eq fn #'dsh-bridge--turns-changed)
                   (setq refetches (1+ refetches)))))
              ((symbol-function 'dsh-bridge--view-displayed-p) (lambda (_id) displayed)))
      (dsh-bridge--notification-handle-events (list frame)))
    (cons msg refetches)))

(ert-deftest dsh-bridge-compaction-manual-start-messages ()
  "A manual compaction's start frame messages in flight, even with no view
showing the session: this is the feedback the user asked for."
  (let ((out (dsh-bridge-test--frame-feedback
              '((kind . "compaction") (sessionId . "s1") (phase . "start")
                (sourceCommandId . "cmd-1")))))
    (should (equal (car out) "dsh-bridge: compacting session context..."))
    (should (= (cdr out) 0))))

(ert-deftest dsh-bridge-compaction-manual-end-suppressed ()
  "A manual compaction's end frame shows no message even with a view showing
the session — the POST echo already carried the outcome — but still
schedules the refetch."
  (let ((out (dsh-bridge-test--frame-feedback
              '((kind . "compaction") (sessionId . "s1") (phase . "end")
                (sourceCommandId . "cmd-1") (tokensReclaimed . 42)) t)))
    (should (null (car out)))
    (should (= (cdr out) 1))))

(ert-deftest dsh-bridge-compaction-auto-end-messages ()
  "An automatic compaction's end frame messages the reclaimed count while a
view shows the session it is about."
  (let ((out (dsh-bridge-test--frame-feedback
              '((kind . "compaction") (sessionId . "s1") (phase . "end")
                (tokensReclaimed . 42)) t)))
    (should (equal (car out)
                   "dsh-bridge: session compacted (42 tokens reclaimed)"))
    (should (= (cdr out) 1))))

(ert-deftest dsh-bridge-compaction-auto-end-plain ()
  "An end frame with neither an error nor a token count still reports, with
the package's usual prefix."
  (let ((out (dsh-bridge-test--frame-feedback
              '((kind . "compaction") (sessionId . "s1") (phase . "end")) t)))
    (should (equal (car out) "dsh-bridge: session compacted"))
    (should (= (cdr out) 1))))

(ert-deftest dsh-bridge-compaction-auto-end-unseen-silent ()
  "An automatic end frame for a session no view is showing stays silent —
the message names no session, so it would not say which one finished — but
still refetches."
  (let ((out (dsh-bridge-test--frame-feedback
              '((kind . "compaction") (sessionId . "s1") (phase . "end")
                (tokensReclaimed . 42)))))
    (should (null (car out)))
    (should (= (cdr out) 1))))

(ert-deftest dsh-bridge-compaction-auto-start-silent ()
  "An automatic start frame echoes nothing, whether or not a view shows the
session: the header line's `compacting' cell is the in-flight feedback."
  (dolist (displayed '(nil t))
    (let ((out (dsh-bridge-test--frame-feedback
                '((kind . "compaction") (sessionId . "s1") (phase . "start"))
                displayed)))
      (should (null (car out)))
      ;; A start edge has nothing to refetch: the end edge will carry that.
      (should (= (cdr out) 0)))))

(ert-deftest dsh-bridge-compaction-error-beats-tokens ()
  "An error end frame renders the error, never a token count."
  (let ((out (dsh-bridge-test--frame-feedback
              '((kind . "compaction") (sessionId . "s1") (phase . "end")
                (error . "persistence failed") (tokensReclaimed . 0)) t)))
    (should (string-match-p "persistence failed" (car out)))
    (should-not (string-match-p "0 tokens" (car out)))
    (should (= (cdr out) 1))))

(ert-deftest dsh-bridge-compaction-toggles-inflight ()
  "A compaction start frame marks the session in flight; its end clears it.
A repeated start, or a start for a second session, adds no duplicate entry.
State is captured directly (not via `dsh-bridge-test--frame-feedback', whose
own binding would shadow the surrounding let)."
  (let ((dsh-bridge--sessions-compacting nil)
        (dsh-bridge--session-status nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t)))))
    (cl-letf (((symbol-function 'message) (lambda (&rest _args) nil))
              ((symbol-function 'run-at-time) (lambda (&rest _args) nil))
              ((symbol-function 'dsh-bridge--view-displayed-p) (lambda (_id) nil)))
      (dsh-bridge--notification-handle-events
       (list '((kind . "compaction") (sessionId . "s1") (phase . "start")
               (sourceCommandId . "c"))))
      (should (equal dsh-bridge--sessions-compacting '("s1")))
      (should (dsh-bridge--header-compacting-cell "s1"))
      (dsh-bridge--notification-handle-events
       (list '((kind . "compaction") (sessionId . "s1") (phase . "start")
               (sourceCommandId . "c"))
             '((kind . "compaction") (sessionId . "s2") (phase . "start")
               (sourceCommandId . "c"))))
      (should (= (length dsh-bridge--sessions-compacting) 2))
      (should (member "s1" dsh-bridge--sessions-compacting))
      (should (member "s2" dsh-bridge--sessions-compacting))
      (dsh-bridge--notification-handle-events
       (list '((kind . "compaction") (sessionId . "s1") (phase . "end")
               (sourceCommandId . "c") (tokensReclaimed . 9))))
      (should (equal dsh-bridge--sessions-compacting '("s2")))
      (should-not (dsh-bridge--header-compacting-cell "s1"))
      (dsh-bridge--notification-handle-events
       (list '((kind . "compaction") (sessionId . "s2") (phase . "end")
               (sourceCommandId . "c") (tokensReclaimed . 9))))
      (should (null dsh-bridge--sessions-compacting))
      (should (null (dsh-bridge--header-compacting-cell "s2"))))))

(ert-deftest dsh-bridge-compaction-header-cell ()
  "The header compaction cell renders only while the session is compacting,
and never for a frame that names no session."
  (let ((dsh-bridge--sessions-compacting nil))
    (should (null (dsh-bridge--header-compacting-cell "s1")))
    (should (null (dsh-bridge--header-compacting-cell nil)))
    (push "s1" dsh-bridge--sessions-compacting)
    (let ((cell (dsh-bridge--header-compacting-cell "s1")))
      (should (consp cell))
      (should (string-match-p "compacting" (car cell)))
      (should (get-text-property 0 'face (car cell))))
    (setq dsh-bridge--sessions-compacting nil)
    (should (null (dsh-bridge--header-compacting-cell "s1")))))


;;; In-flight reasoning

(defun dsh-bridge-test--view-inflight-thinking (summary in-flight-id &optional ord step time revision)
  "A transient `thinking' activity entry for SUMMARY with IN-FLIGHT-ID.
It deliberately carries no `seq', matching `GET /turns'."
  (list (cons 'kind "thinking")
        (cons 'inFlight t)
        (cons 'inFlightId in-flight-id)
        (cons 'attemptId "s:1")
        (cons 'revision (or revision 1))
        (cons 'summary summary)
        (cons 'ord (or ord 0))
        (cons 'step (or step 1))
        (cons 'time (or time 1000))))

(defun dsh-bridge-test--view-install-inflight-turn (revision &optional turn-number)
  "Cache and return a turn whose live thinking summary carries REVISION.
Each call changes the transient item's identity, so an incremental fill
must rebuild rather than splice."
  (let* ((live (dsh-bridge-test--view-inflight-thinking
                (format "line %d" revision) "live-1" 0 1 7000100 revision))
         (turn (dsh-bridge-test--view-turn
                (or turn-number 7) 7000000
                (list (dsh-bridge-test--view-segment "reply" 7000050 1))
                nil nil nil (list live))))
    (dsh-bridge--turns-cache-store "s1" (list turn) 0)
    turn))

(ert-deftest dsh-bridge-view-inflight-thinking-render ()
  "A live summary renders as an in-progress line with its own identity.
The committed rendering is unchanged, and a transient line's text property
is the opaque (inflight-thinking ID . ORD) form, not a seq pair."
  (let* ((live (dsh-bridge-test--view-inflight-thinking "live thought" "live-1" 0 1 7000100))
         (open (dsh-bridge-test--view-turn 7 7000000 nil nil nil nil (list live)))
         (committed (dsh-bridge-test--view-thinking "settled thought" 10 0 1 7000200))
         (closed (dsh-bridge-test--view-turn 7 7000000 nil 7000300 "completed" nil (list committed)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity t)
      (should (equal (dsh-bridge-test--view-turn-body open)
                     (concat "\u22ef thinking (in progress): "
                             (dsh-bridge--view-literal "live thought") "\n")))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dsh-bridge--view-render (dsh-bridge--view-turn-items open)))
      (should (equal (get-text-property (point-min) 'dsh-bridge-activity)
                     '(inflight-thinking "live-1" . 0))))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-activity t)
      (should (equal (dsh-bridge-test--view-turn-body closed)
                     (concat "\u22ef thinking: "
                             (dsh-bridge--view-literal "settled thought") "\n")))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dsh-bridge--view-render (dsh-bridge--view-turn-items closed)))
      (should (equal (get-text-property (point-min) 'dsh-bridge-activity)
                     (cons 10 0))))))

(ert-deftest dsh-bridge-view-inflight-item-key ()
  "A transient identity never matches a committed one or another summary.
The summary and revision are part of the key so a coarse refresh cannot
splice a stale live line in place."
  (let* ((live (cons 'thinking
                     (dsh-bridge-test--view-inflight-thinking
                      "first" "live-1" 0 1 1000 2)))
         (updated (cons 'thinking
                        (dsh-bridge-test--view-inflight-thinking
                         "first line" "live-1" 0 1 1000 3)))
         (committed (cons 'thinking
                          (dsh-bridge-test--view-thinking "first" 10 0 1 1000))))
    (should (equal (dsh-bridge--view-item-key live)
                   '(inflight-thinking "live-1" 0 2 "first")))
    (should-not (equal (dsh-bridge--view-item-key live)
                       (dsh-bridge--view-item-key committed)))
    (should-not (equal (dsh-bridge--view-item-key live)
                       (dsh-bridge--view-item-key updated)))))

(ert-deftest dsh-bridge-view-inflight-summary-refresh-rebuilds ()
  "A coarse live summary update cannot splice; the fill rebuilds whole.
The transient entry is the tail, and its changed key invalidates the
recorded provenance, so the old line is replaced rather than left stale."
  (let* ((first (dsh-bridge-test--view-inflight-thinking
                 "first" "live-1" 0 1 7000100 2))
         (updated (dsh-bridge-test--view-inflight-thinking
                   "first line" "live-1" 0 1 7000100 3))
         (one (dsh-bridge-test--view-turn
               7 7000000 (list (dsh-bridge-test--view-segment "reply" 7000050 1))
               nil nil nil (list first)))
         (two (dsh-bridge-test--view-turn
               7 7000000 (list (dsh-bridge-test--view-segment "reply" 7000050 1))
               nil nil nil (list updated)))
         (dsh-bridge--turns-cache (dsh-bridge-test--view-cache (list two one)))
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill "s1" one nil t)
      (let ((probe (copy-marker 3)))
        (dsh-bridge--view-fill "s1" two nil t t)
        (should (equal (marker-position probe) (point-min)))
        (set-marker probe nil))
      (should (equal (substring-no-properties (buffer-string))
                     (substring-no-properties
                      (dsh-bridge-test--view-turn-render two "s1"))))
      (should-not (string-match-p "thinking (in progress): first\n"
                                  (buffer-string))))))

(ert-deftest dsh-bridge-view-fill-rebuild-preserves-a-body-reader ()
  "An incremental rebuild leaves a reader in the body in place.
`--view-follow-refill' is the live path; a changed in-flight summary
forces the rebuild.  Only a reader on the tail (including the terminal
furniture) chases the new tail."
  (let* ((dsh-bridge--turns-cache nil)
         (dsh-bridge-view-activity t))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (dsh-bridge--view-fill
       "s1" (dsh-bridge-test--view-install-inflight-turn 1) nil t)
      (setq-local dsh-bridge--view-follow t)
      (goto-char 3)
      (dsh-bridge-test--view-install-inflight-turn 2)
      (dsh-bridge--view-follow-refill "s1")
      (should (equal (point) 3))
      (should (string-match-p "line 2" (buffer-string)))
      ;; Point on the terminal furniture chases the rebuilt tail.
      (let ((furniture (dsh-bridge--view-suffix-start)))
        (should furniture)
        (goto-char furniture)
        (dsh-bridge-test--view-install-inflight-turn 3)
        (dsh-bridge--view-follow-refill "s1")
        (should (equal (point) (point-max)))))))

(ert-deftest dsh-bridge-view-fill-rebuild-preserves-a-non-selected-body-reader ()
  "A rebuild restores each displaying window's own point.
`erase-buffer' collapses those points to `point-min'; only a window
parked on the tail chases the rebuilt tail."
  (let* ((dsh-bridge--turns-cache nil)
         (dsh-bridge-view-activity t)
         (view (generate-new-buffer " *dsh-bridge-view-window*"))
         (other (generate-new-buffer " *dsh-bridge-other-window*"))
         (config (current-window-configuration))
         (view-window nil))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) view)
          (with-current-buffer view
            (dsh-bridge-view-mode)
            (dsh-bridge--view-fill
             "s1" (dsh-bridge-test--view-install-inflight-turn 1) nil t)
            (setq-local dsh-bridge--view-follow t)
            (goto-char (point-max)))
          (setq view-window (selected-window))
          (select-window (split-window))
          (set-window-buffer (selected-window) other)
          ;; A reader in the body keeps its place across the rebuild.
          (set-window-point view-window 3)
          (with-current-buffer view
            (dsh-bridge-test--view-install-inflight-turn 2)
            (dsh-bridge--view-follow-refill "s1"))
          (should (equal (window-point view-window) 3))
          ;; A window on the terminal furniture chases the tail.
          (set-window-point
           view-window
           (with-current-buffer view (dsh-bridge--view-suffix-start)))
          (with-current-buffer view
            (dsh-bridge-test--view-install-inflight-turn 3)
            (dsh-bridge--view-follow-refill "s1"))
          (should (equal (window-point view-window)
                         (with-current-buffer view (point-max)))))
      (set-window-configuration config)
      (kill-buffer view)
      (kill-buffer other))))

(ert-deftest dsh-bridge-turns-newest-seq-skips-trailing-live-entry ()
  "The newest committed seq ignores a trailing seq-less live entry."
  (let* ((think (dsh-bridge-test--view-thinking "committed" 10 0 1 1000))
         (live (dsh-bridge-test--view-inflight-thinking "live" "live-1" 0 1 2000))
         (turn (dsh-bridge-test--view-turn 7 1000 nil nil nil nil (list think live))))
    (should (= (dsh-bridge--turns-activity-newest-seq turn) 10))
    (should (null (dsh-bridge--turns-activity-newest-seq
                   (dsh-bridge-test--view-turn
                    7 1000 nil nil nil nil (list live)))))))

(ert-deftest dsh-bridge-turns-live-stale-ordering ()
  "Activity revisions order live snapshots, including abandoned attempts.
A bridge instance change resets the comparison, since revisions are only
meaningful within one instance."
  (let* ((live (dsh-bridge-test--view-inflight-thinking
                "one" "live-1" 0 1 2000 2))
         (committed (dsh-bridge-test--view-thinking "one" 10 0 1 1000))
         (with-live (append (dsh-bridge-test--view-turn
                             7 1000 nil nil nil nil (list committed live))
                            '((activityEpoch . "bridge-1")
                              (activityRevision . 4))))
         (newer-live (append (dsh-bridge-test--view-turn
                              7 1000 nil nil nil nil (list committed live))
                             '((activityEpoch . "bridge-1")
                               (activityRevision . 5))))
         (abandoned (append (dsh-bridge-test--view-turn
                             7 1000 nil nil nil nil (list committed))
                            '((activityEpoch . "bridge-1")
                              (activityRevision . 6))))
         (restarted (append (dsh-bridge-test--view-turn
                             7 1000 nil nil nil nil (list committed))
                            '((activityEpoch . "bridge-2")
                              (activityRevision . 0)))))
    (should (dsh-bridge--turns-record-stale-p with-live newer-live))
    (should-not (dsh-bridge--turns-record-stale-p newer-live with-live))
    (should-not (dsh-bridge--turns-record-stale-p with-live with-live))
    ;; No new committed item is needed to remove an abandoned live line.
    (should-not (dsh-bridge--turns-record-stale-p abandoned with-live))
    (should (dsh-bridge--turns-record-stale-p with-live abandoned))
    ;; A response from another bridge instance cannot be ordered by revision.
    (should-not (dsh-bridge--turns-record-stale-p restarted with-live))))

;;; LaTeX scanning in reply bodies

(defconst dsh-bridge-test--latex-styles
  '(inline-paren display-bracket display-dollar)
  "The default LaTeX delimiter styles used by the scanner tests.")

(defun dsh-bridge-test--latex-collect (insert &optional styles)
  "Scan a scratch buffer populated by INSERT and return its equation spans.
INSERT runs with the buffer current.  STYLES overrides the default
`dsh-bridge-test--latex-styles'.  The optional companion is stubbed out,
so this tests the baseline scanner's span boundaries: each returned span
is (BLOCK-BEG EQN-BEG EQN-END BLOCK-END SPAN TEX DISPLAY), where SPAN is
the delimited text, TEX is the trimmed source between EQN-BEG and
EQN-END, and DISPLAY is the display-math flag."
  (with-temp-buffer
    (let ((dsh-bridge-view-latex t)
          (dsh-bridge-view-latex-delimiters
           (or styles dsh-bridge-test--latex-styles))
          (real-require (symbol-function 'require))
          spans)
      (cl-letf (((symbol-function 'require)
                 (lambda (feature &optional filename noerror)
                   (if (eq feature 'dsh-bridge-extras)
                       feature
                     (funcall real-require feature filename noerror))))
                ((symbol-function 'dsh-bridge-latex-annotate)
                 (lambda (block-beg eqn-beg eqn-end block-end display)
                   (push (list block-beg eqn-beg eqn-end block-end
                               (buffer-substring-no-properties
                                block-beg block-end)
                               (string-trim
                                (buffer-substring-no-properties
                                 eqn-beg eqn-end))
                               display)
                         spans))))
        (funcall insert))
      (nreverse spans))))

(defun dsh-bridge-test--latex-spans (text &optional styles)
  "Scan TEXT as a fence-free region and return its equation spans.
See `dsh-bridge-test--latex-collect' for the span shape."
  (dsh-bridge-test--latex-collect
   (lambda ()
     (insert text)
     (goto-char (point-min))
     (dsh-bridge--latex-tag-equations (point-max)))
   styles))

(defun dsh-bridge-test--latex-segment-spans (text &optional styles)
  "Insert TEXT as one reply segment and return its equation spans.
This goes through `dsh-bridge--view-insert-segment', so it also
exercises the fenced-code isolation that precedes equation scanning."
  (dsh-bridge-test--latex-collect
   (lambda ()
     (dsh-bridge-view-mode)
     (let ((inhibit-read-only t))
       (dsh-bridge--view-insert-segment
        (list (cons 'text text) (cons 'time 1000) (cons 'step 1)))))
   styles))

(defun dsh-bridge-test--latex-sources (text &optional styles)
  "Return the TeX sources of the equations found in TEXT."
  (mapcar (lambda (span) (nth 5 span))
          (dsh-bridge-test--latex-spans text styles)))

(defun dsh-bridge-test--latex-display-flags (text &optional styles)
  "Return the display-math flags of the equations found in TEXT."
  (mapcar (lambda (span) (nth 6 span))
          (dsh-bridge-test--latex-spans text styles)))

(defun dsh-bridge-test--latex-segment-sources (text &optional styles)
  "Return the TeX sources of the equations found in segment TEXT."
  (mapcar (lambda (span) (nth 5 span))
          (dsh-bridge-test--latex-segment-spans text styles)))

(ert-deftest dsh-bridge-view-latex-disabled ()
  (let ((spans nil)
        (dsh-bridge-view-latex nil)
        (dsh-bridge-view-latex-delimiters dsh-bridge-test--latex-styles))
    (with-temp-buffer
      (insert "\\(x\\)")
      (cl-letf (((symbol-function 'dsh-bridge-latex-annotate)
                 (lambda (&rest _) (setq spans t))))
        (dsh-bridge--latex-tag-equations (point-max))))
    (should-not spans))
  ;; Unknown symbols are ignored.
  (should-not (dsh-bridge-test--latex-spans "\\(x\\)" '(unknown-style))))

(ert-deftest dsh-bridge-view-latex-annotator-error-propagates ()
  "An unexpected annotation error surfaces instead of being hidden."
  (with-temp-buffer
    (insert "\\(x\\) and \\(y\\)")
    (goto-char (point-min))
    (let ((dsh-bridge-view-latex t)
          (dsh-bridge-view-latex-delimiters dsh-bridge-test--latex-styles))
      (cl-letf (((symbol-function 'require)
                 (lambda (feature &optional _file _noerror)
                   (and (eq feature 'dsh-bridge-extras) feature)))
                ((symbol-function 'dsh-bridge-latex-annotate)
                 (lambda (&rest _)
                   (error "annotator boom"))))
        (should-error (dsh-bridge--latex-tag-equations (point-max))
                      :type 'error)))
    (should (equal (buffer-string) "\\(x\\) and \\(y\\)"))))

(ert-deftest dsh-bridge-view-latex-span-shape ()
  "A span records the whole delimited text and the inner TeX."
  (let ((span (car (dsh-bridge-test--latex-spans "foo \\(x\\) bar"))))
    (should (equal (nth 4 span) "\\(x\\)"))
    (should (equal (nth 5 span) "x")))
  (should (equal (dsh-bridge-test--latex-sources
                  "a \\(x\\) b\n$$y$$\n\\[z\\]")
                 '("x" "y" "z"))))

(ert-deftest dsh-bridge-view-latex-styles ()
  (should (equal (dsh-bridge-test--latex-sources "\\(x\\)" '(inline-paren))
                 '("x")))
  (should-not (dsh-bridge-test--latex-spans "\\(x\\)" '(display-bracket)))
  (should (equal (dsh-bridge-test--latex-sources "\\[x\\]" '(display-bracket))
                 '("x")))
  (should (equal (dsh-bridge-test--latex-sources "$$x$$" '(display-dollar))
                 '("x")))
  (should (equal (dsh-bridge-test--latex-sources "$x$" '(inline-dollar))
                 '("x")))
  (should-not (dsh-bridge-test--latex-spans "$x$"))
  ;; The removed `display-environment' style is ignored if a saved
  ;; customization still names it.
  (should-not (dsh-bridge-test--latex-spans
               "\\begin{align}x\\end{align}" '(display-environment)))
  ;; Unknown symbols are ignored wherever they appear in the list.
  (should (equal (dsh-bridge-test--latex-sources
                  "\\(x\\)" '(unknown inline-paren))
                 '("x"))))

(ert-deftest dsh-bridge-view-latex-inline ()
  (should (equal (dsh-bridge-test--latex-sources "\\(x\\)") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "\\(\\frac{1}{5}\\)")
                 '("\\frac{1}{5}")))
  ;; Inline math may cross line endings but never a blank line.
  (should (equal (dsh-bridge-test--latex-sources "\\(x\ny\nz\\)")
                 '("x\ny\nz")))
  (should-not (dsh-bridge-test--latex-spans "\\(x\n\ny\\)"))
  ;; A zero-length body is not a span; a whitespace-only body is, as
  ;; DSH's web UI parses it.
  (should-not (dsh-bridge-test--latex-spans "\\(\\)"))
  (should (equal (dsh-bridge-test--latex-sources "\\( \\)") '("")))
  ;; Escape parity applies to opening and closing delimiters.
  (should-not (dsh-bridge-test--latex-spans "\\\\(x\\)"))
  (should-not (dsh-bridge-test--latex-spans "\\(a\\\\)"))
  (should (equal (dsh-bridge-test--latex-sources
                  (concat (make-string 3 ?\\) "(x\\)"))
                 '("x"))))

(ert-deftest dsh-bridge-view-latex-display ()
  (should (equal (dsh-bridge-test--latex-sources "\\[x\\]") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "  \\[x\\]") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "   $$x$$") '("x")))
  (should-not (dsh-bridge-test--latex-spans "    \\[x\\]"))
  (should-not (dsh-bridge-test--latex-spans "x \\[y\\]"))
  (should-not (dsh-bridge-test--latex-spans "\\[x\\] trailing"))
  (should (equal (dsh-bridge-test--latex-sources "\\[x\\]  ") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "\\[x\n\ny\\]")
                 '("x\n\ny")))
  (should-not (dsh-bridge-test--latex-spans "\\[x\\] \\[y\\]"))
  (should-not (dsh-bridge-test--latex-spans "\\[\nx\n\\] trailing"))
  ;; A triple-dollar run is not a display opener; it is inline math.
  (should (equal (dsh-bridge-test--latex-sources "$$$x$$$") '("x")))
  (should (equal (dsh-bridge-test--latex-display-flags "$$$x$$$") '(nil)))
  ;; A dollar form whose closer does not end its line is inline math.
  (should (equal (dsh-bridge-test--latex-sources "$$x$$ trailing") '("x")))
  (should (equal (dsh-bridge-test--latex-display-flags "$$x$$ trailing")
                 '(nil)))
  (should (equal (dsh-bridge-test--latex-sources "$$x$$asdf") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "$$5 and $$10") '("5 and")))
  (should (equal (dsh-bridge-test--latex-sources "$$\nx\n$$ trailing")
                 '("x")))
  ;; Neither form stands alone, so both are inline math.
  (should (equal (dsh-bridge-test--latex-sources "$$x$$ $$y$$")
                 '("x" "y")))
  (should (equal (dsh-bridge-test--latex-display-flags "$$x$$ $$y$$")
                 '(nil nil)))
  ;; The body is TeX: a dollar pair inside a code span still closes the
  ;; form, and the truncated form is inline because the closer has text
  ;; after it.
  (should (equal (dsh-bridge-test--latex-sources "$$\na `$$` b\n$$")
                 '("a `")))
  (should (equal (dsh-bridge-test--latex-display-flags
                  "$$\na `$$` b\n$$")
                 '(nil)))
  (should (equal (dsh-bridge-test--latex-sources "$$a $$ b$$") '("a")))
  (should-not (dsh-bridge-test--latex-spans "$$x"))
  ;; A whitespace-only display body is a span; a zero-length one is not.
  (should (equal (dsh-bridge-test--latex-sources "$$ $$") '("")))
  (should (equal (dsh-bridge-test--latex-sources "$$\n$$") '("")))
  (should (equal (dsh-bridge-test--latex-sources "\\[\n\\]") '("")))
  ;; An opener may end its line; the body continues on later lines.
  (should (equal (dsh-bridge-test--latex-sources "$$\nx\n$$") '("x")))
  (should (equal (dsh-bridge-test--latex-display-flags "$$\nx\n$$") '(t)))
  (should (equal (dsh-bridge-test--latex-sources "\\[\nx\n\\]") '("x")))
  (should-not (dsh-bridge-test--latex-spans "$$$$"))
  (should (equal (dsh-bridge-test--latex-sources "$$100\\$$$")
                 '("100\\$")))
  (should (equal (dsh-bridge-test--latex-sources "\\[x \\\\] y\\]")
                 '("x \\\\] y"))))

(ert-deftest dsh-bridge-view-latex-blockquote ()
  "A block quote prefix does not hide a display equation opener."
  (dolist (text '("> $$\n> x\n> $$"
                  "> \\[\n> x\n> \\]"
                  "> > $$\n> > x\n> > $$"
                  "  > $$x$$"
                  "> $$\n>\n> x\n> $$"))
    (should (equal (dsh-bridge-test--latex-display-flags text) '(t))))
  ;; A body line without the markers still lazily continues the formula.
  (should (equal (dsh-bridge-test--latex-display-flags "> $$\nx\n> $$")
                 '(t)))
  ;; A closer followed by text keeps the span inline.
  (should (equal (dsh-bridge-test--latex-display-flags "> $$x\n> $$ tail")
                 '(nil)))
  ;; Inline math crossing lines inside a block quote is still one span.
  (let ((spans (dsh-bridge-test--latex-spans "> \\(x\n> y\\)")))
    (should (= (length spans) 1))
    (should-not (nth 6 (car spans))))
  ;; A block-quoted blank line ends an inline span.
  (should-not (dsh-bridge-test--latex-spans "> \\(x\n>\n> y\\)")))

(ert-deftest dsh-bridge-view-latex-display-precedes-inline ()
  "A display form beginning a line wins over inline math inside it."
  (let ((spans (dsh-bridge-test--latex-spans "\\[x \\(y\\) z\\]")))
    (should (= (length spans) 1))
    (should (equal (nth 5 (car spans)) "x \\(y\\) z")))
  ;; Inline math between display forms is scanned in position order.
  (should (equal (dsh-bridge-test--latex-sources
                  "\\[x\\]\nand \\(y\\)\n$$z$$")
                 '("x" "y" "z"))))

(ert-deftest dsh-bridge-view-latex-skips-code ()
  ;; Fenced blocks are isolated by `dsh-bridge--view-insert-segment'
  ;; before either scanner runs.
  (dolist (text '("```\n\\(x\\)\n```"
                  "```tex\n\\(x\\)\n```"
                  "~~~\n\\(x\\)\n~~~"
                  "````\n\\(x\\)\n```"))
    (should-not (dsh-bridge-test--latex-segment-spans text)))
  ;; An unclosed fence consumes the rest of the segment.
  (should-not (dsh-bridge-test--latex-segment-spans "```\n\\(x\\)"))
  ;; A closed fence ends the code region.
  (should (equal (dsh-bridge-test--latex-segment-sources
                  "```\nno math\n```\n\\(x\\)")
                 '("x")))
  ;; Indented code and backtick code spans are skipped in the
  ;; fence-free region as well.
  (dolist (text '("    \\(x\\)" "\t\\(x\\)" "`\\(x\\)`" "`` \\(x\\) ``"))
    (should-not (dsh-bridge-test--latex-spans text)))
  ;; An unclosed backtick run is literal; math after it is scanned.
  (should (equal (dsh-bridge-test--latex-sources "`\\(x\\)") '("x")))
  ;; A code span is matched through the scan region, across line ends
  ;; and blank lines: a stray backtick can hide later math, but that is
  ;; the safe failure.
  (should (equal (dsh-bridge-test--latex-sources "`a\n\\(x\\)\nb` \\(y\\)")
                 '("y")))
  (should-not (dsh-bridge-test--latex-sources "`a\n\n\\(x\\)\n\nb`"))
  ;; An escaped backtick is literal and does not open a code span.
  (should (equal (dsh-bridge-test--latex-sources "\\`$x$`" '(inline-dollar))
                 '("x")))
  ;; Display forms are located before code spans are consulted, so a
  ;; line-anchored display form inside a multi-line span is still found
  ;; (an accepted false positive).
  (should (equal (dsh-bridge-test--latex-sources "`a\n$$x$$\nb`")
                 '("x"))))

(ert-deftest dsh-bridge-view-latex-indented-body ()
  "Indentation inside an open equation is not treated as code.
Only a line where an opener may begin is checked for indentation, so an
indented body or closer belongs to the equation."
  ;; Display math commonly indents its body, including environment
  ;; lines inside the delimiters.
  (should (equal (dsh-bridge-test--latex-sources "\\[\n    x\n\\]")
                 '("x")))
  (should (equal (dsh-bridge-test--latex-sources
                  "$$\n\\begin{aligned}\n    a &= b\n\\end{aligned}\n$$")
                 '("\\begin{aligned}\n    a &= b\n\\end{aligned}")))
  ;; The closer's line may be indented too.
  (should (equal (dsh-bridge-test--latex-sources "\\[\nx\n    \\]")
                 '("x")))
  ;; So may a continuation of inline math.
  (should (equal (dsh-bridge-test--latex-sources "\\(a\n    b\\)")
                 '("a\n    b")))
  (should (equal (dsh-bridge-test--latex-sources
                  "$a\n    b$" '(inline-dollar))
                 '("a\n    b")))
  ;; A line that starts at an indented code position still cannot open
  ;; an equation.
  (should-not (dsh-bridge-test--latex-spans "    \\(x\\)"))
  (should-not (dsh-bridge-test--latex-spans "\t\\[x\\]")))

(ert-deftest dsh-bridge-view-latex-scans-containers-and-tables ()
  (should (equal (dsh-bridge-test--latex-sources "> \\(x\\)") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "- \\(x\\)") '("x")))
  (should (equal (dsh-bridge-test--latex-sources
                  "| a | b |\n| --- | --- |\n| $x$ | y |"
                  '(inline-dollar))
                 '("x")))
  ;; The fence isolator does not recognize blockquoted fences.  A
  ;; blockquoted backtick fence still pairs as a code span, hiding its
  ;; math (as on the web); a tilde fence does not pair, so its math is
  ;; scanned.
  (should-not (dsh-bridge-test--latex-segment-sources
               "> ```\n> \\(x\\)\n> ```"))
  (should (equal (dsh-bridge-test--latex-segment-sources
                  "> ~~~\n> \\(x\\)\n> ~~~")
                 '("x"))))

(ert-deftest dsh-bridge-view-latex-inline-dollar ()
  (should-not (dsh-bridge-test--latex-spans "$x$"))
  (should (equal (dsh-bridge-test--latex-sources "$x$" '(inline-dollar))
                 '("x")))
  ;; Single dollars have no currency heuristics: as on the web, `$5$' is
  ;; math and so is the `$...$' in ordinary prose.
  (should (equal (dsh-bridge-test--latex-sources "$5$" '(inline-dollar))
                 '("5")))
  (should (equal (dsh-bridge-test--latex-sources
                  "costs $5 and $10 total" '(inline-dollar))
                 '("5 and")))
  (should (equal (dsh-bridge-test--latex-sources "a$x$ b" '(inline-dollar))
                 '("x")))
  (should (equal (dsh-bridge-test--latex-sources "$ x$" '(inline-dollar))
                 '("x")))
  (should (equal (dsh-bridge-test--latex-sources "$x $" '(inline-dollar))
                 '("x")))
  ;; A whitespace-only body is a span, as it is on the web.
  (should (equal (dsh-bridge-test--latex-sources "$ $" '(inline-dollar))
                 '("")))
  (should (equal (dsh-bridge-test--latex-sources "$x$5" '(inline-dollar))
                 '("x")))
  (should (equal (dsh-bridge-test--latex-sources "$ \\sin(x) $"
                                                 '(inline-dollar))
                 '("\\sin(x)")))
  (should-not (dsh-bridge-test--latex-spans "\\$x\\$" '(inline-dollar)))
  (should-not (dsh-bridge-test--latex-spans "$x\n\ny$" '(inline-dollar)))
  (should (equal (dsh-bridge-test--latex-sources "$x\ny$" '(inline-dollar))
                 '("x\ny")))
  ;; A dollar adjacent to another dollar is a display form, not inline.
  (should-not (dsh-bridge-test--latex-spans "$$x$$" '(inline-dollar)))
  ;; Nor may a two-dollar run close a single-dollar opener.
  (should-not (dsh-bridge-test--latex-spans "$x$$" '(inline-dollar))))

(ert-deftest dsh-bridge-view-latex-inline-dollars ()
  "A mid-line dollar run is inline math, as it is on the web.
The web closes inline math at an equally long dollar run and reserves the
line-start form for display math.  Multi-dollar inline math follows the
`display-dollar' style; a single dollar still follows `inline-dollar'."
  (should (equal (dsh-bridge-test--latex-sources "a $$x$$ b") '("x")))
  (should (equal (dsh-bridge-test--latex-display-flags "a $$x$$ b") '(nil)))
  (should (equal (dsh-bridge-test--latex-display-flags "$$x$$") '(t)))
  (should (equal (dsh-bridge-test--latex-sources "a $$x\ny$$ b") '("x\ny")))
  (should-not (dsh-bridge-test--latex-spans "a $$x\n\ny$$ b"))
  ;; Equal-sized runs close; mixed runs stay literal.
  (should (equal (dsh-bridge-test--latex-sources "a $$$x$$$ b") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "a $$$$x$$$$ b") '("x")))
  (should-not (dsh-bridge-test--latex-spans "a $$x$$$ b"))
  (should-not (dsh-bridge-test--latex-spans "a $$$x$$ b"))
  ;; Escape parity holds.
  (should-not (dsh-bridge-test--latex-spans "a \\$$x\\$$ b"))
  ;; A line-start dollar form with trailing text does not stand alone.
  (should (equal (dsh-bridge-test--latex-display-flags "$$x$$ trailing")
                 '(nil)))
  ;; The multi-dollar inline form belongs to `display-dollar'.
  (should-not (dsh-bridge-test--latex-spans "a $$x$$ b" '(inline-dollar)))
  (should (equal (dsh-bridge-test--latex-sources
                  "a $$x$$ b" '(inline-paren inline-dollar display-dollar))
                 '("x"))))

(ert-deftest dsh-bridge-view-latex-inline-yields-to-display ()
  "Inline math is scanned only between display equations.
A display equation that closes divides the region, so an inline span
cannot pair across it, while a line that merely looks like a display
opener -- one that never closes -- leaves the enclosing span intact."
  ;; A single-dollar opener before the display equation has no closer in
  ;; its gap, so the display equation renders and the dollars stay
  ;; literal.
  (should (equal (dsh-bridge-test--latex-sources
                  "$a\n$$b$$\nc$" '(inline-dollar display-dollar))
                 '("b")))
  (should (equal (dsh-bridge-test--latex-display-flags
                  "$a\n$$b$$\nc$" '(inline-dollar display-dollar))
                 '(t)))
  ;; The same holds for a parenthesized opener.
  (should (equal (dsh-bridge-test--latex-sources "\\(a\n$$b$$\nc\\)")
                 '("b")))
  (should (equal (dsh-bridge-test--latex-display-flags "\\(a\n$$b$$\nc\\)")
                 '(t)))
  ;; A display-looking line that never closes makes no gap, so the
  ;; enclosing inline equation still renders, as it does on the web.
  (should (equal (dsh-bridge-test--latex-sources "\\(a\n  \\[y\n\\)")
                 '("a\n  \\[y")))
  ;; An inline closer may itself start a line: it is a display equation
  ;; only if another closer follows.
  (should (equal (dsh-bridge-test--latex-sources "x $$a\n  $$ b") '("a"))))

(ert-deftest dsh-bridge-view-latex-bare-environments-ignored ()
  "Bare display environments are not a supported delimiter.
DSH's web UI does not parse them, so the scanner leaves them literal."
  (dolist (text '("\\begin{equation}x\\end{equation}"
                  "\\begin{equation}foo\n\\end{equation} asdf"
                  "\\begin{align}\n    a &= b \\\\\n\\end{align}"
                  "\\begin{ALIGN}x\\end{ALIGN}"))
    (should-not (dsh-bridge-test--latex-spans text)))
  ;; A segment of only environment text fails the fast delimiter check,
  ;; so no span search starts.
  (should-not (dsh-bridge-test--latex-segment-spans
               "\\begin{equation}x\\end{equation}"))
  ;; Environment text inside a display delimiter is still content.
  (should (equal (dsh-bridge-test--latex-sources
                  "$$\\begin{align}x\\end{align}$$")
                 '("\\begin{align}x\\end{align}")))
  ;; Literal environment text does not block inline math beside it.
  (should (equal (dsh-bridge-test--latex-sources
                  "\\begin{align}x\\end{align} \\(y\\)")
                 '("y"))))

(ert-deftest dsh-bridge-view-latex-max-span ()
  ;; A closer beyond the per-candidate search limit stays literal.
  (let ((dsh-bridge--latex-max-span 8))
    (should-not (dsh-bridge-test--latex-spans
                 (concat "\\[\n" (make-string 20 ?x) "\n\\]")))
    (should (equal (dsh-bridge-test--latex-sources "\\[x\\]") '("x")))))

(ert-deftest dsh-bridge-view-latex-code-span-exact-runs ()
  (should-not (dsh-bridge-test--latex-spans "`foo``` \\(x\\)`"))
  (should-not (dsh-bridge-test--latex-spans "``foo` \\(x\\)``"))
  (should (equal (dsh-bridge-test--latex-sources
                  "`foo``` \\(x\\)` \\(y\\)")
                 '("y"))))

(ert-deftest dsh-bridge-view-latex-failed-bracket-display-preserves-inline ()
  "A bracket form with a mid-line closer stays literal; inline math survives.
A dollar form instead closes at its first closer, so the same text renders."
  (should (equal (dsh-bridge-test--latex-sources
                  "\\[x\\] trailing \\(y\\)")
                 '("y")))
  (should (equal (dsh-bridge-test--latex-sources
                  "$$x$$ trailing \\(y\\)")
                 '("x" "y"))))

;;; The settled-web fixture corpus from math-view-plan.md

(ert-deftest dsh-bridge-view-latex-web-fixtures ()
  (should (equal (dsh-bridge-test--latex-sources
                  "Inline \\(x\\) and mid \\[ y \\] bar.")
                 '("x")))
  (should-not (dsh-bridge-test--latex-spans "\\[ x \\] trailing"))
  ;; The web reads triple dollars as inline math.
  (should (equal (dsh-bridge-test--latex-sources "$$$\\theta$$$")
                 '("\\theta")))
  ;; The web reads this as inline math "5 and"; the bridge closes the
  ;; display form at the second $$ and renders it as display instead.
  (should (equal (dsh-bridge-test--latex-sources "$$5 and $$10") '("5 and")))
  (should (equal (dsh-bridge-test--latex-sources
                  "costs $5 and $10 total" '(inline-dollar))
                 '("5 and")))
  (should (equal (dsh-bridge-test--latex-sources "prose\n$$x$$") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "  \\[x\\]") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "   $$x$$") '("x")))
  (should-not (dsh-bridge-test--latex-spans "    \\[x\\]"))
  (should (equal (dsh-bridge-test--latex-sources "\\[x\n\\]") '("x")))
  (should (equal (dsh-bridge-test--latex-sources "\\(x\ny\\)") '("x\ny")))
  (should-not (dsh-bridge-test--latex-spans "\\(x\n\ny\\)"))
  (should-not (dsh-bridge-test--latex-spans "\\[x"))
  (should-not (dsh-bridge-test--latex-spans "$$x"))
  ;; The web parses whitespace-only math as a node; only a zero-length
  ;; body stays literal here.
  (should (equal (dsh-bridge-test--latex-sources "$$\n$$") '("")))
  ;; A dollar form ignores what follows its closer, where the web falls
  ;; back to inline math; the bridge renders it as display instead.
  (should (equal (dsh-bridge-test--latex-sources "$$x$$ trailing") '("x")))
  ;; The trailing form is inline math, not a second display block.
  (should (equal (dsh-bridge-test--latex-sources "$$x$$ $$y$$")
                 '("x" "y")))
  (should-not (dsh-bridge-test--latex-spans "\\(\\)"))
  (should-not (dsh-bridge-test--latex-spans "\\\\(x\\)"))
  ;; Container and table math is scanned, as on the web.
  (should (equal (dsh-bridge-test--latex-sources "> \\(x\\)") '("x")))
  (should (equal (dsh-bridge-test--latex-sources
                  "| a | b |\n| --- | --- |\n| \\(x\\) |")
                 '("x")))
  ;; Sources are trimmed, but the full delimited span is recorded.
  (let ((span (car (dsh-bridge-test--latex-spans "\\[\n  x  \n\\]"))))
    (should (equal (nth 5 span) "x"))
    (should (equal (nth 4 span) "\\[\n  x  \n\\]"))))

;;; Multi-buffer DSH-View policy

(ert-deftest dsh-bridge-view-policy-default-is-reuse-idle ()
  "The default DSH-View buffer policy is `reuse-idle'."
  (should (eq (default-value 'dsh-bridge-view-buffer-policy) 'reuse-idle)))

(ert-deftest dsh-bridge-view-policy-reuses-existing-view ()
  "Every policy reuses a view already showing the target session."
  (dsh-bridge-test--kill-view-buffer)
  (let ((view (generate-new-buffer "*DSH-View: existing*")))
    (with-current-buffer view
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1"))
    (unwind-protect
	(dolist (policy '(single per-session reuse-idle))
	  (let ((dsh-bridge-view-buffer-policy policy))
	    (should (eq (dsh-bridge--view-buffer "s1") view))
	    (should (equal (buffer-name view) "*DSH-View: existing*"))))
      (dsh-bridge-test--kill-view-buffer))))

(ert-deftest dsh-bridge-view-policy-shared-name-not-preserved ()
  "Under a non-single policy, a shared-name view is renamed for its session."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'per-session)
	(dsh-bridge--sessions-cache nil)
	(shared (get-buffer-create dsh-bridge-view-buffer-name)))
    (unwind-protect
	(progn
	  (with-current-buffer shared
	    (dsh-bridge-view-mode)
	    (setq-local dsh-bridge--view-content-session "s1"))
	  (should (eq (dsh-bridge--view-buffer "s1") shared))
	  (should (equal (buffer-name shared) "*DSH-View: s1*")))
      (dsh-bridge-test--kill-view-buffer))))

(ert-deftest dsh-bridge-view-policy-single-shared-and-preferred ()
  "Under `single' a missing view retargets the shared buffer, while an
existing session-named view of the target is preferred."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'single)
	(turn (dsh-bridge-test--view-turn
	       1 1000 (list (dsh-bridge-test--view-segment "reply")) 2000)))
    ;; Create the session-named view first, so the shared buffer is the
    ;; more recently created (and thus more recently listed) one.
    (let ((dedicated (generate-new-buffer "*DSH-View: four*")))
      (with-current-buffer dedicated
	(dsh-bridge-view-mode)
	(setq-local dsh-bridge--view-content-session "s4"))
      (let ((shared (dsh-bridge--view-buffer "s1")))
	(should (equal (buffer-name shared) dsh-bridge-view-buffer-name))
	(with-current-buffer shared
	  (dsh-bridge--view-fill "s1" turn nil t t))
	(should (eq (dsh-bridge--view-buffer "s2") shared))
	(with-current-buffer shared
	  (dsh-bridge--view-fill "s2" turn nil t t)
	  (should (equal dsh-bridge--view-content-session "s2")))
	(should (equal (buffer-name shared) dsh-bridge-view-buffer-name))
	;; An existing session-named view of the target wins over the shared
	;; one, whatever buffer order says.
	(with-current-buffer shared
	  (dsh-bridge--view-fill "s4" turn nil t t))
	(should (eq (dsh-bridge--view-buffer "s4") dedicated))
	(with-current-buffer shared
	  (should (equal dsh-bridge--view-content-session "s4"))))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-policy-per-session ()
  "`per-session' creates and retains one session-named view per session,
leaving shared and parked views of other sessions untouched."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'per-session)
	(dsh-bridge--sessions-cache nil)
	(shared (get-buffer-create dsh-bridge-view-buffer-name))
	(parked (generate-new-buffer "*parked-s9*"))
	(turn (dsh-bridge-test--view-turn
	       1 1000 (list (dsh-bridge-test--view-segment "reply")) 2000)))
    (with-current-buffer shared
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s9"))
    (with-current-buffer parked
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s8"))
    (let ((first (dsh-bridge--view-buffer "s1")))
      (should-not (eq first shared))
      (should-not (eq first parked))
      (should (string-prefix-p "*DSH-View: s1" (buffer-name first)))
      (with-current-buffer first
	(dsh-bridge--view-fill "s1" turn nil t t))
      ;; Reopening reuses that session's own view.
      (should (eq (dsh-bridge--view-buffer "s1") first))
      ;; A second session gets its own view; the first is untouched.
      (let ((second (dsh-bridge--view-buffer "s2")))
	(should-not (eq second first))
	(should (string-prefix-p "*DSH-View: s2" (buffer-name second)))))
    (with-current-buffer shared
      (should (equal (buffer-name shared) dsh-bridge-view-buffer-name))
      (should (equal dsh-bridge--view-content-session "s9")))
    (with-current-buffer parked
      (should (equal dsh-bridge--view-content-session "s8"))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-policy-reuse-idle-reuses-parked ()
  "A hidden idle view of another session is retargeted and renamed when
`reuse-idle' needs a view for a session that has none."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'reuse-idle)
	(dsh-bridge--sessions-cache nil)
	(turn (dsh-bridge-test--view-turn
	       1 1000 (list (dsh-bridge-test--view-segment "reply")) 2000)))
    (let ((parked (dsh-bridge--view-new "s9")))
      (let ((result (dsh-bridge--view-for-session
		     "s1" (list (cons 'sessionId "s1")
				(cons 'turns (list turn))))))
	(should (eq result parked))
	(should (equal (buffer-name parked) "*DSH-View: s1*"))
	(with-current-buffer parked
	  (should (equal dsh-bridge--view-content-session "s1"))
	  (should (string-match-p "reply" (buffer-string)))))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-policy-reuse-idle-renames-shared-parked ()
  "A shared-name parked view is retargeted and renamed under `reuse-idle'."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'reuse-idle)
	(dsh-bridge--sessions-cache nil)
	(shared (get-buffer-create dsh-bridge-view-buffer-name)))
    (unwind-protect
	(progn
	  (with-current-buffer shared
	    (dsh-bridge-view-mode)
	    (setq-local dsh-bridge--view-content-session "s9"))
	  (should (eq (dsh-bridge--view-buffer "s1") shared))
	  (should (equal (buffer-name shared) "*DSH-View: s1*")))
      (dsh-bridge-test--kill-view-buffer))))

(ert-deftest dsh-bridge-view-policy-reuse-idle-preserves-manual-name ()
  "A parked view the user renamed is reused without renaming it again."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'reuse-idle)
	(dsh-bridge--sessions-cache nil)
	(turn (dsh-bridge-test--view-turn
	       1 1000 (list (dsh-bridge-test--view-segment "reply")) 2000)))
    (let ((parked (dsh-bridge--view-new "s9")))
      (with-current-buffer parked
	(rename-buffer "my-view" t))
      (let ((result (dsh-bridge--view-for-session
		     "s1" (list (cons 'sessionId "s1")
				(cons 'turns (list turn))))))
	(should (eq result parked))
	(should (equal (buffer-name parked) "my-view"))
	(with-current-buffer parked
	  (should (equal dsh-bridge--view-content-session "s1"))))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-policy-reuse-idle-protects-views ()
  "Turn-following, waiting, displayed, question-blocked, and
approval-blocked views are never retargeted; a hidden idle view is reused
once it is no longer protected."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'reuse-idle)
	(dsh-bridge--sessions-cache nil))
    (dolist (case '(follow waiting question approval))
      (let ((dsh-bridge--pending-questions nil)
	    (dsh-bridge--pending-approvals nil)
	    (view (generate-new-buffer "*protected-view*")))
	(with-current-buffer view
	  (dsh-bridge-view-mode)
	  (setq-local dsh-bridge--view-content-session "s9"))
	(pcase case
	  ('follow
	   (with-current-buffer view
	     (setq-local dsh-bridge--view-follow t)))
	  ('waiting
	   (with-current-buffer view
	     (setq-local dsh-bridge--view-waiting t)))
	  ('question
	   (push (cons "s9" nil) dsh-bridge--pending-questions))
	  ('approval
	   (push (cons "s9" nil) dsh-bridge--pending-approvals)))
	(let ((result (dsh-bridge--view-buffer "s1")))
	  (should-not (eq result view))
	  (should (string-prefix-p "*DSH-View:" (buffer-name result))))
	(dsh-bridge-test--kill-view-buffer)))
    ;; A view displayed in a window is protected even when otherwise idle.
    (let* ((view (generate-new-buffer "*displayed-view*"))
	   (window (selected-window))
	   (old (window-buffer)))
      (unwind-protect
	  (progn
	    (with-current-buffer view
	      (dsh-bridge-view-mode)
	      (setq-local dsh-bridge--view-content-session "s9"))
	    (set-window-buffer window view)
	    (let ((result (dsh-bridge--view-buffer "s1")))
	      (should-not (eq result view))
	      (should (string-prefix-p "*DSH-View:" (buffer-name result)))))
	(set-window-buffer window old)))
    ;; Unprotecting the follow state makes the view eligible for reuse.
    (dsh-bridge-test--kill-view-buffer)
    (let ((view (generate-new-buffer "*follow-then-idle*")))
      (with-current-buffer view
	(dsh-bridge-view-mode)
	(setq-local dsh-bridge--view-content-session "s9")
	(setq-local dsh-bridge--view-follow t))
      (let ((other (dsh-bridge--view-buffer "s1")))
	(should-not (eq other view))
	(kill-buffer other))
      (with-current-buffer view
	(setq-local dsh-bridge--view-follow nil))
      (should (eq (dsh-bridge--view-buffer "s2") view))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-policy-reuse-idle-no-parked ()
  "With no parked view, `reuse-idle' creates a session-named view."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'reuse-idle)
	(dsh-bridge--sessions-cache nil))
    (let ((view (dsh-bridge--view-buffer "s1")))
      (should (string-prefix-p "*DSH-View: s1" (buffer-name view)))
      (should-not (equal (buffer-name view) dsh-bridge-view-buffer-name))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-dedicated-promotes-shared ()
  "A dedicated view acquisition bypasses `single' and promotes an
existing shared view of the target rather than duplicating it."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'single)
	(dsh-bridge--sessions-cache nil)
	(turn (dsh-bridge-test--view-turn
	       1 1000 (list (dsh-bridge-test--view-segment "reply")) 2000)))
    (let ((shared (dsh-bridge--view-buffer "s1")))
      (with-current-buffer shared
	(dsh-bridge--view-fill "s1" turn nil t t))
      (let ((other (dsh-bridge--view-buffer "s2" t)))
	(should-not (eq other shared))
	(should (string-prefix-p "*DSH-View: s2" (buffer-name other))))
      (let ((promoted (dsh-bridge--view-buffer "s1" t)))
	(should (eq promoted shared))
	(should (string-prefix-p "*DSH-View: s1" (buffer-name promoted)))
	(should-not (equal (buffer-name promoted)
			   dsh-bridge-view-buffer-name))))
  (dsh-bridge-test--kill-view-buffer)))

(ert-deftest dsh-bridge-fetch-prefix-prompts-and-dedicates ()
  "C-u on fetch reads a session (current as default) and uses a dedicated view."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'single)
	(dsh-bridge-pinned-target "s1")
	(dsh-bridge--sessions-cache nil)
	(dsh-bridge--turns-cache nil)
	(dsh-bridge--status-revision nil)
	(dsh-bridge--session-status nil)
	(dsh-bridge--last-resolved-active nil)
	(asked nil) (default nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
	       (lambda (&rest _)
		 (list nil "{\"sessionId\":\"s1\",\"turns\":[]}" 200)))
	      ((symbol-function 'pop-to-buffer) #'ignore)
	      ((symbol-function 'dsh-bridge--read-session-id)
	       (lambda (prompt &optional def)
		 (setq asked prompt default def)
		 "s1")))
      (let ((current-prefix-arg '(4)))
	(call-interactively #'dsh-bridge-fetch)))
    (should asked)
    (should (equal default "s1"))
    (let ((view (dsh-bridge--session-view "s1")))
      (should view)
      (should (string-prefix-p "*DSH-View: s1" (buffer-name view)))
      (should-not (equal (buffer-name view) dsh-bridge-view-buffer-name))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-peek-session-prefix-dedicates-row ()
  "C-u f in DSH-Sessions uses the row's session with a dedicated view,
without prompting for another session."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge-view-buffer-policy 'single)
	(dsh-bridge--sessions-cache nil)
	(dsh-bridge--turns-cache nil)
	(dsh-bridge--status-revision nil)
	(dsh-bridge--session-status nil)
	(dsh-bridge--last-resolved-active nil))
    (cl-letf (((symbol-function 'dsh-bridge--http)
	       (lambda (&rest _)
		 (list nil "{\"sessionId\":\"s1\",\"turns\":[]}" 200)))
	      ((symbol-function 'pop-to-buffer) #'ignore)
	      ((symbol-function 'dsh-bridge--session-at-point)
	       (lambda () "s1"))
	      ((symbol-function 'dsh-bridge--read-session-id)
	       (lambda (&rest _) (ert-fail "must not prompt"))))
      (with-temp-buffer
	(dsh-bridge-sessions-mode)
	(dsh-bridge-peek-session '(4))))
    (let ((view (dsh-bridge--session-view "s1")))
      (should view)
      (should (string-prefix-p "*DSH-View: s1" (buffer-name view)))
      (should-not (equal (buffer-name view)
			 dsh-bridge-view-buffer-name))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-view-names-use-session-labels ()
  "Session-named views take their label at creation; duplicate and
untitled sessions still get distinct valid names."
  (dsh-bridge-test--kill-view-buffer)
  (let ((dsh-bridge--sessions-cache
	 '(((id . "s1") (title . "Old") (live . t))
	   ((id . "abcdef123456") (title . "Same") (live . t))
	   ((id . "abcdef999999") (title . "Same") (live . t))
	   ((id . "untitled")))))
    (let ((view (dsh-bridge--view-new "s1")))
      (should (equal (buffer-name view) "*DSH-View: Old*")))
    (let ((one (dsh-bridge--view-new "abcdef123456"))
	  (two (dsh-bridge--view-new "abcdef999999"))
	  (untitled (dsh-bridge--view-new "untitled")))
      (should (equal (buffer-name one) "*DSH-View: Same*"))
      (should (equal (buffer-name two) "*DSH-View: Same*<2>"))
      (should-not (equal (buffer-name one) (buffer-name two)))
      (should (equal (buffer-name untitled)
		     "*DSH-View: [Untitled Session]*"))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-sessions-changed-refreshes-view-title-without-sessions-buffer ()
  "A view's displayed session label refreshes from a sessions-changed
nudge with no sessions buffer open; its buffer name stays stable."
  (dsh-bridge-test--kill-view-buffer)
  (let ((sessions (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p sessions) (kill-buffer sessions)))
  (let* ((dsh-bridge--sessions-cache '(((id . "s1") (title . "Old") (live . t))))
	 (view (dsh-bridge--view-new "s1"))
	 (dsh-bridge--session-status nil)
	 (dsh-bridge--last-resolved-active nil)
	 (dsh-bridge--sessions-changed-timer nil)
	 (timers nil))
    (cl-letf (((symbol-function 'run-at-time)
	       (lambda (_secs _repeat fn &rest args)
		 (push (cons fn args) timers)
		 'fake-timer))
	      ((symbol-function 'dsh-bridge--request)
	       (lambda (_method _path _payload)
		 (cons 200 (list (cons 'sessions
				       '(((id . "s1") (title . "New")
					  (live . t)))))))))
      (dsh-bridge--notification-sessions-changed)
      (should (= (length timers) 1))
      (let ((timer (car timers)))
	(apply (car timer) (cdr timer)))
      (should (equal (dsh-bridge--session-label "s1") "New"))
      (with-current-buffer view
	(should (string-match-p " New" (dsh-bridge--view-header-line))))
      (should (equal (buffer-name view) "*DSH-View: Old*"))))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-sessions-changed-debounces-without-buffers ()
  "A sessions-changed nudge still debounces; the refresh then skips fetching
when no sessions, view, or prompt buffer is open."
  (dsh-bridge-test--kill-view-buffer)
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((sessions (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p sessions) (kill-buffer sessions)))
  (let ((dsh-bridge--sessions-changed-timer nil)
	(timers nil)
	(fetched nil))
    (cl-letf (((symbol-function 'run-at-time)
	       (lambda (_secs _repeat fn &rest args)
		 (push (cons fn args) timers)
		 'fake-timer))
	      ((symbol-function 'dsh-bridge--fetch-sessions)
	       (lambda () (setq fetched t) (cons 200 nil))))
      (dsh-bridge--notification-sessions-changed)
      (should (= (length timers) 1))
      (let ((timer (car timers)))
	(apply (car timer) (cdr timer)))
      (should-not fetched)))
  (dsh-bridge-test--kill-view-buffer))

(ert-deftest dsh-bridge-sessions-changed-coalesces-without-postponing ()
  "Frames in a burst share one refresh; a frame during it starts the next."
  (dsh-bridge-test--kill-view-buffer)
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((sessions (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p sessions) (kill-buffer sessions)))
  (let* ((dsh-bridge--sessions-cache '(((id . "s1") (title . "Old") (live . t))))
	 (dsh-bridge--session-status nil)
	 (dsh-bridge--last-resolved-active nil)
	 (dsh-bridge--sessions-changed-timer nil)
	 (view (dsh-bridge--view-new "s1"))
	 (timers nil)
	 (fetches 0))
    (cl-letf (((symbol-function 'run-at-time)
	       (lambda (_secs _repeat fn &rest args)
		 (push (cons fn args) timers)
		 'fake-timer))
	      ((symbol-function 'dsh-bridge--request)
	       (lambda (&rest _)
		 (setq fetches (1+ fetches))
		 (when (= fetches 1)
		   ;; A frame can arrive while the synchronous fetch waits.
		   (dsh-bridge--notification-sessions-changed))
		 (cons 200 (list (cons 'sessions
				       '(((id . "s1") (title . "New")
					  (live . t)))))))))
      (dsh-bridge--notification-sessions-changed)
      (dsh-bridge--notification-sessions-changed)
      (should (= (length timers) 1))
      (let ((timer (car timers)))
	(apply (car timer) (cdr timer)))
      (should (= fetches 1))
      (should (= (length timers) 2))))
  (dsh-bridge-test--kill-view-buffer))

;;; Multi-buffer DSH-Prompt state and naming

(ert-deftest dsh-bridge-prompt-open-leaves-other-draft ()
  "Opening another session with a modified draft leaves that draft alone
and starts a separate buffer, without asking."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore)
	    ((symbol-function 'y-or-n-p)
	     (lambda (&rest _) (error "should not ask"))))
    (let ((first (dsh-bridge--prompt-buffer "s1")))
      (let ((second (with-current-buffer first
		      (insert "draft one")
		      (set-buffer-modified-p t)
		      (dsh-bridge--prompt-buffer "s2"))))
	(should-not (eq first second))
	(should (equal (buffer-name first) "*DSH-Prompt: s1*"))
	(should (equal (buffer-name second) "*DSH-Prompt: s2*"))
	 (with-current-buffer first
	   (should (equal (buffer-string) "draft one"))
	   (should (equal dsh-bridge--prompt-session "s1"))
	   (should (buffer-modified-p)))
	 (with-current-buffer second
	   (should (equal dsh-bridge--prompt-session "s2"))
	   (should (equal (buffer-string) ""))))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-open-leaves-stashed-draft ()
  "A draft stashed behind a history walk is not discarded when another
session is opened."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore)
	    ((symbol-function 'y-or-n-p)
	     (lambda (&rest _) (error "should not ask"))))
    (let ((first (dsh-bridge--prompt-buffer "s1")))
      (let ((second (with-current-buffer first
		      (insert "history text")
		      (set-buffer-modified-p nil)
		      (dsh-bridge-test--install-walk
		       "s1" 0 '(((id . "m1"))) "hidden draft")
		      (dsh-bridge--prompt-buffer "s2"))))
	(should-not (eq first second))
	(with-current-buffer first
	  (should (equal (buffer-string) "history text"))
	  (should (equal (plist-get dsh-bridge--prompt-walk :draft)
			 "hidden draft"))
	  (should (equal (plist-get dsh-bridge--prompt-walk :index)
			 0))
	  (should (null (buffer-modified-p))))
	(with-current-buffer second
	  (should (equal dsh-bridge--prompt-session "s2"))))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-reopen-restores-stashed-draft ()
  "Reopening the same session restores a stashed draft and ends the walk."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore))
    (let ((buf (dsh-bridge--prompt-buffer "s1")))
      (with-current-buffer buf
	(insert "history text")
	(set-buffer-modified-p nil)
	(dsh-bridge-test--install-walk "s1" 0 nil "hidden draft"))
      (should (eq (dsh-bridge--prompt-buffer "s1") buf))
      (with-current-buffer buf
	(should (equal (buffer-string) "hidden draft"))
	(should (buffer-modified-p))
	(should (null dsh-bridge--prompt-walk)))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-stashed-draft-is-precious ()
  "A walk's hidden non-empty stash counts as a draft and is restored on
reopening."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore))
    (let ((buf (get-buffer-create dsh-bridge-prompt-buffer-name)))
      (with-current-buffer buf
	(dsh-bridge-prompt-mode)
	(setq-local dsh-bridge--prompt-session "s1")
	(insert "history text")
	(set-buffer-modified-p nil)
	(dsh-bridge-test--install-walk "s1" 0 nil "hidden draft")
	(should (dsh-bridge--prompt-draft-p)))
      (should (eq (dsh-bridge--prompt-buffer "s1") buf))
      (with-current-buffer buf
	(should (equal (buffer-string) "hidden draft"))
	(should (buffer-modified-p))
	(should (null dsh-bridge--prompt-walk)))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-reuses-pristine-history ()
  "A pristine history view with no unsent text is reusable and retargeted,
with its old history text erased."
  (dsh-bridge-test--kill-prompt-buffer)
  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore))
    (let ((buf (dsh-bridge--prompt-buffer "s1")))
      (with-current-buffer buf
	(insert "history text")
	(set-buffer-modified-p nil)
	(dsh-bridge-test--install-walk "s1" 0 nil nil))
      (let ((reused (dsh-bridge--prompt-buffer "s2")))
	(should (eq reused buf))
	(with-current-buffer reused
	  (should (equal (buffer-string) ""))
	  (should (equal dsh-bridge--prompt-session "s2"))
	  (should (null dsh-bridge--prompt-walk))))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-set-session-switches-to-existing ()
  "`C-c C-b' with a stashed draft and an existing target buffer switches
to that buffer and leaves the current buffer untouched."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((current (generate-new-buffer "*current-s1*"))
	(target (generate-new-buffer "*target-s2*")))
    (unwind-protect
	(progn
	  (with-current-buffer current
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "history")
	    (set-buffer-modified-p nil)
	    (dsh-bridge-test--install-walk "s1" 0 nil "stash"))
	  (with-current-buffer target
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s2")
	    (insert "target draft"))
	  (let ((switched nil))
	    (cl-letf (((symbol-function 'pop-to-buffer)
		       (lambda (buffer &rest _) (setq switched buffer)))
		      ((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		       #'ignore))
	      (with-current-buffer current
		(dsh-bridge-set-prompt-session "s2")))
	    (should (eq switched target))
	    (with-current-buffer current
	      (should (equal (buffer-string) "history"))
	      (should (equal dsh-bridge--prompt-session "s1"))
	      (should (equal (plist-get dsh-bridge--prompt-walk :draft)
			     "stash"))
	      (should (equal (plist-get dsh-bridge--prompt-walk :index)
			     0)))))
      (kill-buffer current)
      (kill-buffer target))))

(ert-deftest dsh-bridge-prompt-set-session-keeps-current-draft ()
  "`C-c C-b' with a stashed draft and no target buffer keeps the draft in
its buffer and opens a prompt buffer for the target session."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((buf (generate-new-buffer "*current-s1*")))
    (unwind-protect
	(progn
	  (with-current-buffer buf
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "history")
	    (set-buffer-modified-p nil)
	    (dsh-bridge-test--install-walk "s1" 0 nil "stash"))
	  (let ((opened nil))
	    (cl-letf (((symbol-function 'pop-to-buffer)
		       (lambda (buffer &rest _) (setq opened buffer)))
		      ((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		       #'ignore))
	      (with-current-buffer buf
		(dsh-bridge-set-prompt-session "s2")))
	    (should (buffer-live-p opened))
	    (should-not (eq opened buf))
	    (with-current-buffer opened
	      (should (equal dsh-bridge--prompt-session "s2"))
	      (should (equal (buffer-string) ""))))
	  (with-current-buffer buf
	    (should (equal dsh-bridge--prompt-session "s1"))
	    (should (equal (buffer-string) "history"))
	    (should (equal (plist-get dsh-bridge--prompt-walk :draft)
			   "stash"))
	    (should (equal (plist-get dsh-bridge--prompt-walk :index)
			   0))
	    (should-not (buffer-modified-p))))
      (kill-buffer buf))))

(ert-deftest dsh-bridge-prompt-send-resets-only-sender ()
  "Sending from one prompt buffer resets only that buffer; a peer prompt
buffer resolving to the same session keeps its walk and stash."
  (dsh-bridge-test--kill-prompt-buffer)
  (let* ((dsh-bridge-pinned-target "s1")
	 (dsh-bridge--prompt-history nil)
	 (dsh-bridge--last-sent nil)
	 (dsh-bridge--session-status nil)
	 (dsh-bridge--sessions-cache nil)
	 (peer (generate-new-buffer "*follow-pin-peer*"))
	 (sender (generate-new-buffer "*sender-s1*")))
    (unwind-protect
	(progn
	  (with-current-buffer peer
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "peer history")
	    (set-buffer-modified-p nil)
	    (dsh-bridge-test--install-walk
	     "s1" 1 '(((id . "p"))) "peer stash"))
	  (with-current-buffer sender
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "hello")
	    (dsh-bridge-test--install-walk
	     "s1" 1 '(((id . "s"))) "sender stash")
	    (cl-letf (((symbol-function 'dsh-bridge--http)
		       (lambda (&rest _)
			 (list nil "{\"sessionId\":\"s1\"}" 200)))
		      ((symbol-function 'message) #'ignore))
	      (dsh-bridge-send-text "hello")))
	  (with-current-buffer sender
	    (should (null dsh-bridge--prompt-walk)))
	  (with-current-buffer peer
	    (should (equal (plist-get dsh-bridge--prompt-walk :index)
			   1))
	    (should (equal (plist-get dsh-bridge--prompt-walk :draft)
			   "peer stash"))
	    (should (equal (plist-get dsh-bridge--prompt-walk :pending)
			   '(((id . "p")))))
	    (should (equal (buffer-string) "peer history")))
	  (should (equal (cdr (assoc "s1" dsh-bridge--prompt-history))
			 (list "hello"))))
      (kill-buffer peer)
      (kill-buffer sender))))

(ert-deftest dsh-bridge-lazy-send-adopts-session ()
  "A target-less send adopts the host-reported session even when another
explicit prompt buffer already holds that session."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((peer (generate-new-buffer "*explicit-s1*"))
	(sender nil)
	(exit-buffer nil))
    (unwind-protect
	(progn
	  (with-current-buffer peer
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "peer draft")
	    (set-buffer-modified-p t))
	  (setq sender (get-buffer-create dsh-bridge-prompt-buffer-name))
	  (with-current-buffer sender
	    (dsh-bridge-prompt-mode)
	    (insert "hello"))
	  (let ((dsh-bridge-pinned-target nil)
		(dsh-bridge-prompt-resend-confirm nil)
		(dsh-bridge--last-sent nil)
		(dsh-bridge--session-status nil)
		(dsh-bridge--sessions-cache nil)
		(dsh-bridge--session-models nil)
		(dsh-bridge--session-context nil))
	    (cl-letf (((symbol-function 'dsh-bridge--http)
		       (lambda (&rest _)
			 (list nil "{\"sessionId\":\"s1\"}" 200)))
		      ((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		       #'ignore)
		      ((symbol-function 'dsh-bridge--prompt-exit)
		       (lambda (&rest _)
			 (setq exit-buffer (current-buffer))))
		      ((symbol-function 'message) #'ignore))
	      (with-current-buffer sender
		(dsh-bridge-send-and-exit))))
	  (should (eq exit-buffer sender))
	  (with-current-buffer sender
	    (should (equal dsh-bridge--prompt-session "s1")))
	  (with-current-buffer peer
	    (should (equal dsh-bridge--prompt-session "s1"))
	    (should (equal (buffer-string) "peer draft"))
	    (should (buffer-modified-p))))
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-prompt-pending-invalidation-restores-draft ()
  "Invalidating pending walks normalizes a hidden stash back into the
buffer, so the draft survives and is not reused for another session."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((peer (generate-new-buffer "*peer-walk*"))
	(current (generate-new-buffer "*current-buffer*")))
    (unwind-protect
	(progn
	  (with-current-buffer peer
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "history")
	    (set-buffer-modified-p nil)
	    (dsh-bridge-test--install-walk
	     "s1" 0 '(((id . "m1"))) "hidden"))
	  (with-current-buffer current
	    (dsh-bridge--prompt-pending-invalidate-others "s1"))
	  (with-current-buffer peer
	    (should (equal (buffer-string) "hidden"))
	    (should (buffer-modified-p))
	    (should (null dsh-bridge--prompt-walk)))
	  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		     #'ignore))
	    (let ((other (dsh-bridge--prompt-buffer "s2")))
	      (should-not (eq other peer))
	      (with-current-buffer peer
		(should (equal (buffer-string) "hidden"))))))
      (kill-buffer peer)
      (kill-buffer current))
    (dsh-bridge-test--kill-prompt-buffer)))

(ert-deftest dsh-bridge-prompt-pending-invalidation-keeps-edited-draft ()
  "An edited history entry survives pending-queue invalidation as the
visible active draft."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((peer (generate-new-buffer "*peer-edited*"))
	(current (generate-new-buffer "*current-buffer*")))
    (unwind-protect
	(progn
	  (with-current-buffer peer
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "edited")
	    (set-buffer-modified-p t)
	    (dsh-bridge-test--install-walk "s1" 0 '(((id . "m1"))) "stash"))
	  (with-current-buffer current
	    (dsh-bridge--prompt-pending-invalidate-others "s1"))
	  (with-current-buffer peer
	    (should (equal (buffer-string) "edited"))
	    (should (buffer-modified-p))
	    (should (null dsh-bridge--prompt-walk))))
      (kill-buffer peer)
      (kill-buffer current))))

(ert-deftest dsh-bridge-prompt-pending-refresh-does-not-bind ()
  "A pending refresh updates the caches for every at-draft prompt buffer
targeting the session without writing a session into either buffer."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge-pinned-target "s1")
	(dsh-bridge--prompt-history nil)
	(dsh-bridge--prompt-pending nil)
	(dsh-bridge--session-queue-counts nil)
	(dsh-bridge--prompt-pending-timers nil)
	(requests 0)
	(follow (generate-new-buffer "*follow-pin-draft*"))
	(explicit (generate-new-buffer "*explicit-s1-draft*")))
    (unwind-protect
	(progn
	  (with-current-buffer follow
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session nil)
	    (insert "follow draft"))
	  (with-current-buffer explicit
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "explicit draft"))
	  (cl-letf (((symbol-function 'dsh-bridge--request)
		     (lambda (&rest _)
		       (setq requests (1+ requests))
		       (cons 200 (list (cons 'sessionId "s1")
				       (cons 'prompts (list "new" "old"))
				       (cons 'pending nil))))))
	    (dsh-bridge--prompt-pending-refresh "s1"))
	  (should (= requests 1))
	  (with-current-buffer follow
	    (should-not dsh-bridge--prompt-session)
	    (should-not dsh-bridge--prompt-walk)
	    (should (equal (buffer-string) "follow draft")))
	  (with-current-buffer explicit
	    (should (equal dsh-bridge--prompt-session "s1"))
	    (should-not dsh-bridge--prompt-walk)
	    (should (equal (buffer-string) "explicit draft"))))
      (kill-buffer follow)
      (kill-buffer explicit)))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-send-stays-in-buffer ()
  "`C-c C-s' sends the prompt but leaves the buffer current and unmodified.
Unlike `dsh-bridge-send-and-exit', no view is opened and the buffer is
not buried."
  (dsh-bridge-test--kill-prompt-buffer)
  (dsh-bridge-test--kill-view-buffer)
  (let ((buf (generate-new-buffer "*send-stay-s1*"))
	(dsh-bridge--session-status nil)
	(dsh-bridge--sessions-cache nil)
	(dsh-bridge-prompt-resend-confirm nil)
	(dsh-bridge--last-sent nil)
	(sent nil)
	(exited nil))
    (unwind-protect
	(progn
	  (with-current-buffer buf
	    (dsh-bridge-prompt-mode)
	    (setq-local dsh-bridge--prompt-session "s1")
	    (insert "hello")
	    (cl-letf (((symbol-function 'dsh-bridge--http)
		       (lambda (&rest _)
			 (setq sent t)
			 (list nil "{\"sessionId\":\"s1\"}" 200)))
		      ((symbol-function 'dsh-bridge--prompt-exit)
		       (lambda (&rest _) (setq exited t)))
		      ((symbol-function 'message) #'ignore))
	      (dsh-bridge-send))
	    (should sent)
	    (should-not exited)
	    (should (eq (current-buffer) buf))
	    (should (equal (buffer-string) "hello"))
	    (should-not (buffer-modified-p))
	    (should (equal dsh-bridge--prompt-session "s1"))))
      (kill-buffer buf)
      (dsh-bridge-test--kill-prompt-buffer)
      (dsh-bridge-test--kill-view-buffer))))

(ert-deftest dsh-bridge-prompt-auto-name-follows-binding ()
  "An automatically named prompt buffer is renamed for a new binding,
while a user-chosen name is kept."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge--sessions-cache
	 '(((id . "s1") (title . "One") (live . t))
	   ((id . "s2") (title . "Two") (live . t)))))
    (let ((buf (get-buffer-create "*DSH-Prompt: One*")))
      (with-current-buffer buf
	(dsh-bridge-prompt-mode)
	(setq-local dsh-bridge--prompt-session "s1")
	(setq-local dsh-bridge--auto-name (buffer-name)))
      (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore))
	(with-current-buffer buf
	  (dsh-bridge--prompt-bind-session "s2")))
      (should (equal (buffer-name buf) "*DSH-Prompt: Two*"))
      (with-current-buffer buf
	(should (equal dsh-bridge--auto-name (buffer-name buf)))
	(rename-buffer "my-prompt" t))
      ;; A user-chosen name survives a rebind.
      (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata) #'ignore))
	(with-current-buffer buf
	  (dsh-bridge--prompt-bind-session "s1")))
      (should (equal (buffer-name buf) "my-prompt"))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-auto-name-collision-stable-on-reopen ()
  "Reopening an auto-named prompt buffer does not add another collision suffix."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dummy (get-buffer-create "*DSH-Prompt: s2*"))
	(canonical (get-buffer-create dsh-bridge-prompt-buffer-name)))
    (unwind-protect
	(progn
	  (with-current-buffer canonical
	    (dsh-bridge-prompt-mode)
	    (insert "follow draft")
	    (set-buffer-modified-p t))
	  (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		     #'ignore))
	    (let ((second (dsh-bridge--prompt-buffer "s2")))
	      (should (string-prefix-p "*DSH-Prompt: s2*<"
				       (buffer-name second)))
	      (should (eq (dsh-bridge--prompt-buffer "s2") second))
	      (should (string-prefix-p "*DSH-Prompt: s2*<"
				       (buffer-name second))))))
      (when (buffer-live-p dummy) (kill-buffer dummy))
      (dsh-bridge-test--kill-prompt-buffer))))

(ert-deftest dsh-bridge-prompt-bound-walk-survives-pin-change ()
  "A bound prompt buffer's walk and stash are unaffected by a pin change."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge--sessions-cache
	 '(((id . "s1") (title . "One") (live . t) (cwd . "/w/s1"))
	   ((id . "s2") (title . "Two") (live . t) (cwd . "/w/s2"))))
	(dsh-bridge-pinned-target nil))
    (let ((buf (get-buffer-create dsh-bridge-prompt-buffer-name)))
      (with-current-buffer buf
	(dsh-bridge-prompt-mode)
	(setq-local dsh-bridge--prompt-session "s1")
	(insert "history")
	(set-buffer-modified-p nil)
	(dsh-bridge-test--install-walk "s1" 1 nil "hidden"))
      (dsh-bridge--set-pinned-target "s2")
      (should (equal (buffer-name buf) dsh-bridge-prompt-buffer-name))
      (with-current-buffer buf
	(should (equal dsh-bridge--prompt-session "s1"))
	(should (equal (plist-get dsh-bridge--prompt-walk :draft)
		       "hidden"))
	(should (equal (plist-get dsh-bridge--prompt-walk :index)
		       1))
	(should (equal (buffer-string) "history")))))
  (dsh-bridge-test--kill-prompt-buffer))

(ert-deftest dsh-bridge-prompt-unbound-rebind-reclaims-canonical ()
  "An automatically named prompt buffer returns to the canonical name when
rebound to nil, and stops carrying an automatic name."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((dsh-bridge--sessions-cache
	 '(((id . "s1") (title . "One") (live . t)))))
    (let ((buf (get-buffer-create "*DSH-Prompt: One*")))
      (unwind-protect
	  (progn
	    (with-current-buffer buf
	      (dsh-bridge-prompt-mode)
	      (setq-local dsh-bridge--prompt-session "s1")
	      (setq-local dsh-bridge--auto-name (buffer-name)))
	    (cl-letf (((symbol-function 'dsh-bridge--refresh-prompt-metadata)
		       #'ignore))
	      (with-current-buffer buf
		(dsh-bridge--prompt-bind-session nil)))
	    (should (equal (buffer-name buf)
			   dsh-bridge-prompt-buffer-name))
	    (with-current-buffer buf
	      (should-not dsh-bridge--prompt-session)
	      (should-not dsh-bridge--auto-name)))
	(dsh-bridge-test--kill-prompt-buffer)))))

(ert-deftest dsh-bridge-sessions-changed-refreshes-prompt-title-without-sessions-buffer ()
  "A prompt buffer's displayed session label refreshes from a
sessions-changed nudge with no sessions buffer open; its name stays stable."
  (dsh-bridge-test--kill-prompt-buffer)
  (let ((sessions (get-buffer dsh-bridge-sessions-buffer-name)))
    (when (buffer-live-p sessions) (kill-buffer sessions)))
  (let* ((dsh-bridge--sessions-cache '(((id . "s1") (title . "Old") (live . t))))
	 (prompt (generate-new-buffer "*DSH-Prompt: Old*"))
	 (dsh-bridge--session-status nil)
	 (dsh-bridge--last-resolved-active nil)
	 (dsh-bridge--sessions-changed-timer nil)
	 (timers nil))
    (with-current-buffer prompt
      (dsh-bridge-prompt-mode)
      (setq-local dsh-bridge--prompt-session "s1")
      (setq-local dsh-bridge--auto-name (buffer-name)))
    (cl-letf (((symbol-function 'run-at-time)
	       (lambda (_secs _repeat fn &rest args)
		 (push (cons fn args) timers)
		 'fake-timer))
	      ((symbol-function 'dsh-bridge--request)
	       (lambda (_method _path _payload)
		 (cons 200 (list (cons 'sessions
				       '(((id . "s1") (title . "New")
					  (live . t)))))))))
      (dsh-bridge--notification-sessions-changed)
      (should (= (length timers) 1))
      (let ((timer (car timers)))
	(apply (car timer) (cdr timer)))
      (should (equal (dsh-bridge--session-label "s1") "New"))
      (with-current-buffer prompt
	(should (string-match-p " New" (dsh-bridge--prompt-header-line))))
      (should (equal (buffer-name prompt) "*DSH-Prompt: Old*"))))
  (dsh-bridge-test--kill-prompt-buffer))

(provide 'dsh-bridge-tests)
;;; dsh-bridge-tests.el ends here
