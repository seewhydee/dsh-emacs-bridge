;;; dsh-bridge-extras-tests.el --- ERT tests for the DSH item inspector  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Chong Yidong <cyd@stupidchicken.com>

;; This file is part of dsh-emacs-bridge.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'dsh-bridge-extras)

(defun dsh-bridge-extras-tests--page (text &optional _next total _more)
  "Build one complete text payload for TEXT, with optional TOTAL bytes."
  (list (cons 'text text)
        (cons 'totalBytes (or total (string-bytes text)))))

(defun dsh-bridge-extras-tests--thinking-response (&optional text)
  "Build a thinking item containing TEXT."
  `((kind . "thinking") (sessionId . "s1") (turn . 3) (epoch . 2) (cursor . 20)
    (cwd . "/work") (seq . 4) (ord . 0) (step . 1) (time . 1000)
    (parts . ((reasoning . ,(dsh-bridge-extras-tests--page
                             (or text "complete reasoning\n")))))))

(defun dsh-bridge-extras-tests--tool-response (&optional orphan)
  "Build a logical tool item, or an orphan result when ORPHAN is non-nil."
  `((kind . ,(if orphan "tool-result" "tool"))
    (sessionId . "s1") (turn . 3) (epoch . 2) (cursor . 20) (cwd . "/work")
    (callId . "c1") (name . "edit") (step . 1)
    (settlement . ,(if orphan "orphan" "settled"))
    ,@(if orphan
          '((isError . :json-false)
            (content . ((blocks . []) (textBlocks . 1) (omittedBlocks . 0))))
        '((result . ((isError . :json-false)
                     (content . ((blocks . []) (textBlocks . 1) (omittedBlocks . 0)))))))
    (files . (((path . "/work/f.txt") (absolute . "/work/f.txt")
               (pathSource . "recorded") (status . "applied")
               (diff . ,(dsh-bridge-extras-tests--page
                         "File: /work/f.txt\n-old\n+new\n")))))
    (parts . (,@(unless orphan
                  `((arguments . ,(dsh-bridge-extras-tests--page
                                   "{\"file_path\":\"f.txt\"}"))))
              (result . ,(dsh-bridge-extras-tests--page "done\n"))))))

(defun dsh-bridge-extras-tests--file (absolute diff)
  "Build one file-change entry at ABSOLUTE with rendered DIFF page."
  (list (cons 'path absolute) (cons 'absolute absolute)
        (cons 'pathSource "recorded") (cons 'status "applied")
        (cons 'diff diff)))

(defun dsh-bridge-extras-tests--view (session turn lines)
  "Create a DSH-View buffer for SESSION at TURN showing LINES.
LINES is a list of (TEXT . ACTIVITY-KEY)."
  (let ((buffer (generate-new-buffer "*test-dsh-view*")))
    (with-current-buffer buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session session
                  dsh-bridge--view-turn turn
                  dsh-bridge--view-activity (and lines t))
      (let ((inhibit-read-only t))
        (dolist (line lines)
          (insert (propertize (car line) 'dsh-bridge-activity (cdr line)) "\n"))))
    buffer))

(defun dsh-bridge-extras-tests--turn (turn activity)
  "Build a completed turn record for TURN with ACTIVITY entries."
  `((turn . ,turn)
    (segments)
    (activity . ,activity)
    (endedAt . ,(* 1000 turn))
    (reason . ((kind . "completed")))))

(defmacro dsh-bridge-extras-tests--with-requests (responder &rest body)
  "Run BODY with async requests answered synchronously by RESPONDER.
RESPONDER receives the path and returns (STATUS . ALIST).  Return the
list of requests in invocation order."
  (declare (indent 1))
  `(let ((requests nil))
     (cl-letf (((symbol-function 'dsh-bridge--request-async)
                (lambda (method path payload callback)
                  (push (list method path payload) requests)
                  (funcall callback (funcall ,responder path)))))
       (prog1 (progn ,@body)
         (setq requests (nreverse requests))))
     requests))

(defmacro dsh-bridge-extras-tests--with-item (response &rest body)
  "Run BODY in a fresh inspector buffer containing RESPONSE."
  (declare (indent 1))
  `(let ((buffer (generate-new-buffer "*test-dsh-item*")))
     (unwind-protect
         (with-current-buffer buffer
           (dsh-bridge-extras-mode)
           (setq dsh-bridge-extras--session "s1"
                 dsh-bridge-extras--turn 3
                 dsh-bridge-extras--selector '(:kind thinking :seq 4 :ord 0)
                 dsh-bridge-extras--generation 1)
           (dsh-bridge-extras--handle-item (cons 200 ,response))
           ,@body)
       (kill-buffer buffer))))

(ert-deftest dsh-bridge-extras-mode-wraps-long-lines ()
  "The inspector wraps long content rather than truncating it."
  (with-temp-buffer
    (dsh-bridge-extras-mode)
    (should visual-line-mode)
    (should word-wrap)
    (should-not truncate-lines)))

(ert-deftest dsh-bridge-extras-identity-at-point-selects-one-item ()
  "View activity identities map to thinking, logical tool, and orphan selectors."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t))
      (insert (propertize "think\n" 'dsh-bridge-activity '(4 . 1))
              (propertize "call\n" 'dsh-bridge-activity "c1")
              (propertize "orphan\n" 'dsh-bridge-activity '(tool-result . "c2"))))
    (goto-char (point-min))
    (should (equal (dsh-bridge-extras--identity-at-point)
                   '(:kind thinking :seq 4 :ord 1)))
    (forward-line 1)
    (should (equal (dsh-bridge-extras--identity-at-point)
                   '(:kind tool :call-id "c1")))
    (forward-line 1)
    (should (equal (dsh-bridge-extras--identity-at-point)
                   '(:kind tool-result :call-id "c2")))))

(ert-deftest dsh-bridge-extras-inspect-requires-an-activity-item ()
  "Session-only and ordinary-reply contexts never fall back to a turn inspector."
  (with-temp-buffer
    (should-error (dsh-bridge-extras-inspect-item) :type 'user-error))
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (setq-local dsh-bridge--view-content-session "s1"
                dsh-bridge--view-turn 3)
    (should-error (dsh-bridge-extras-inspect-item) :type 'user-error)))

(ert-deftest dsh-bridge-extras-inspect-thinking-fetches-only-that-block ()
  "RET's thinking target fetches one concrete block, never an index or latest turn."
  (let ((dsh-bridge--sessions-cache nil))
    (with-temp-buffer
    (dsh-bridge-view-mode)
    (setq-local dsh-bridge--view-content-session "s1"
                dsh-bridge--view-turn 3)
    (let ((inhibit-read-only t)
          (requests nil))
      (insert (propertize "thinking\n" 'dsh-bridge-activity '(4 . 0)))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer)))
        (setq requests
              (dsh-bridge-extras-tests--with-requests
                  (lambda (_path) (cons 200 (dsh-bridge-extras-tests--thinking-response)))
                (dsh-bridge-extras-inspect-item))))
      (unwind-protect
          (with-current-buffer dsh-bridge-extras-buffer-name
            (should (= (length requests) 1))
            (let ((path (cadr (car requests))))
              (should (string-match-p "/details/item?" path))
              (should (string-match-p "turn=3" path))
              (should (string-match-p "kind=thinking" path))
              (should (string-match-p "seq=4" path))
              (should (string-match-p "ord=0" path))
              (should-not (string-match-p "latest\\|epoch=\\|cursor=" path)))
            (should (equal (dsh-bridge-extras-session) "s1"))
            (should (equal (dsh-bridge--effective-session) "s1"))
            (should (equal (buffer-string)
                           (concat "Thinking — step 1\n"
                                   "Session      s1   Turn 3\n"
                                   "Directory    /work\n"
                                   "Observation  epoch 2, cursor 20\n\n"
                                   "complete reasoning\n")))
            (should-not (alist-get 'entries dsh-bridge-extras--item))
            (should buffer-read-only)
            (should-not (buffer-modified-p)))
        (kill-buffer dsh-bridge-extras-buffer-name))))))

(ert-deftest dsh-bridge-extras-header-shows-session-label ()
  "The header shows the session title, its raw id, and a describe button."
  (let ((dsh-bridge--sessions-cache
         '(((id . "s1") (title . "Review session") (live . t)))))
    (dsh-bridge-extras-tests--with-item
        (dsh-bridge-extras-tests--thinking-response)
      (should (string-match-p "^Session      Review session   Turn 3$"
                              (buffer-string)))
      (should (string-match-p "^Id           s1$" (buffer-string)))
      (goto-char (point-min))
      (search-forward "Review session")
      (let ((position (match-beginning 0))
            (button (button-at (match-beginning 0))))
        (should button)
        (should (equal (button-get button 'dsh-bridge-session-id) "s1"))
        (let (described)
          (cl-letf (((symbol-function 'dsh-bridge-describe-session)
                     (lambda (session) (setq described session))))
            (push-button position)
            (should (equal described "s1"))))))))

(ert-deftest dsh-bridge-extras-menu-and-keys ()
  "The inspector publishes the DSH Bridge menu and its session keys."
  (with-temp-buffer
    (dsh-bridge-extras-mode)
    (should (eq (lookup-key dsh-bridge-extras-mode-map (kbd "f"))
                #'dsh-bridge-extras-show-in-view))
    (should (eq (lookup-key dsh-bridge-extras-mode-map (kbd "RET"))
                #'dsh-bridge-extras-enter))
    (should (eq (lookup-key dsh-bridge-extras-mode-map (kbd "D"))
                #'dsh-bridge-extras-describe-session))
    (should (eq (lookup-key dsh-bridge-extras-mode-map (kbd "r"))
                #'dsh-bridge-extras-open-prompt))
    (should (eq (lookup-key dsh-bridge-extras-mode-map (kbd "l"))
                #'dsh-bridge-list-sessions))
    (let ((menu (lookup-key dsh-bridge-extras-mode-map [menu-bar]))
          found)
      (should (keymapp menu))
      (map-keymap (lambda (_key value)
                    (when (and (consp value)
                               (equal (nth 1 value) "DSH Bridge"))
                      (setq found t)))
                  menu)
      (should found))))

(ert-deftest dsh-bridge-extras-menu-enable-states ()
  "Show-in-view shades without a view; Refresh shades while in flight."
  (with-temp-buffer
    (dsh-bridge-extras-mode)
    (setq-local dsh-bridge-extras--session "s1")
    ;; No item and no view: neither item can act.
    (should-not (dsh-bridge-extras--menu-refresh-p))
    (should-not (dsh-bridge-extras--menu-show-in-view-p))
    (setq-local dsh-bridge-extras--selector (list :kind "thinking"))
    (should (dsh-bridge-extras--menu-refresh-p))
    (setq-local dsh-bridge-extras--inflight t)
    (should-not (dsh-bridge-extras--menu-refresh-p))
    ;; A DSH-View showing the session enables Show in DSH-View.
    (setq-local dsh-bridge-extras--inflight nil)
    (let ((view (get-buffer-create " *dsh-bridge-test-view*")))
      (unwind-protect
          (progn
            (with-current-buffer view
              (dsh-bridge-view-mode)
              (setq-local dsh-bridge--view-content-session "s1"))
            (should (dsh-bridge-extras--menu-show-in-view-p)))
        (kill-buffer view)))))

(ert-deftest dsh-bridge-extras-show-in-view-finds-activity-kinds ()
  "Show-in-view reaches thinking, tool, and orphan lines in the view."
  (let ((view (dsh-bridge-extras-tests--view
               "show-kinds" 3
               '(("thinking" . (4 . 0))
                 ("tool" . "c1")
                 ("orphan" . (tool-result . "c2"))))))
    (unwind-protect
        (dolist (case '(((:kind thinking :seq 4 :ord 0) . 1)
                        ((:kind tool :call-id "c1") . 2)
                        ((:kind tool-result :call-id "c2") . 3)))
          (with-temp-buffer
            (dsh-bridge-extras-mode)
            (setq-local dsh-bridge-extras--session "show-kinds"
                        dsh-bridge-extras--turn 3
                        dsh-bridge-extras--selector (car case))
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (buffer &rest _) (set-buffer buffer))))
              (dsh-bridge-extras-show-in-view)))
          (with-current-buffer view
            (should (= (line-number-at-pos) (cdr case)))))
      (kill-buffer view))))

(ert-deftest dsh-bridge-extras-show-in-view-refills-cached-turn ()
  "Show-in-view enables activity and switches to the item's cached turn."
  (let* ((thinking '((kind . "thinking") (seq . 4) (ord . 0)
                     (step . 1) (summary . "cached thought")))
         (turn3 (dsh-bridge-extras-tests--turn 3 (list thinking)))
         (turn4 (dsh-bridge-extras-tests--turn 4 nil))
         (view (dsh-bridge-extras-tests--view "show-refill" 4 nil))
         (dsh-bridge--turns-cache
          (list (cons "show-refill" (cons nil (list turn4 turn3))))))
    (unwind-protect
        (progn
          (with-temp-buffer
            (dsh-bridge-extras-mode)
            (setq-local dsh-bridge-extras--session "show-refill"
                        dsh-bridge-extras--turn 3
                        dsh-bridge-extras--selector '(:kind thinking :seq 4 :ord 0))
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (buffer &rest _) (set-buffer buffer))))
              (dsh-bridge-extras-show-in-view)))
          (with-current-buffer view
            (should (equal dsh-bridge--view-turn 3))
            (should (eq dsh-bridge--view-activity t))
            (should (= (line-number-at-pos) 1))
            (should (string-match-p "cached thought" (buffer-string)))))
      (kill-buffer view))))

(ert-deftest dsh-bridge-extras-show-in-view-reports-without-a-view ()
  "Show-in-view never opens or resumes a missing DSH-View."
  (let (said)
    (with-temp-buffer
      (dsh-bridge-extras-mode)
      (setq-local dsh-bridge-extras--session "show-missing"
                  dsh-bridge-extras--turn 3
                  dsh-bridge-extras--selector '(:kind thinking :seq 4 :ord 0))
      (cl-letf (((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (setq said (apply #'format format-string args)))))
        (dsh-bridge-extras-show-in-view)))
    (should (string-match-p "no DSH-View buffer" said))))

(ert-deftest dsh-bridge-extras-session-resolves-effective-session ()
  "The inspector's item session is the shared session resolution."
  (let ((dsh-bridge-pinned-target "pinned"))
    (with-temp-buffer
      (dsh-bridge-extras-mode)
      (setq-local dsh-bridge-extras--session "s1")
      (should (equal (dsh-bridge-extras-session) "s1"))
      (should (equal (dsh-bridge--effective-session) "s1"))
      (should (equal (dsh-bridge--effective-session nil t) "s1"))))
  ;; Outside the inspector, the accessor has nothing to report.
  (with-temp-buffer
    (should-not (dsh-bridge-extras-session))))

(ert-deftest dsh-bridge-extras-dispatcher-focuses-inspector-session ()
  "The dispatcher's focus follows the inspector's item session."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--dispatcher-roster 'ok)
        (dsh-bridge--focus nil)
        (transient--original-buffer nil))
    (with-temp-buffer
      (dsh-bridge-extras-mode)
      (setq-local dsh-bridge-extras--session "s1")
      (dsh-bridge--dispatcher-init nil)
      (should (equal (car dsh-bridge--focus) "s1"))
      (should (eq (cdr dsh-bridge--focus) 'buffer))
      (should (equal (dsh-bridge--focus-session) "s1")))))

(ert-deftest dsh-bridge-extras-tool-item-groups-call-result-and-diff ()
  "A logical tool item shows its own arguments, result, and diff only."
  (dsh-bridge-extras-tests--with-item (dsh-bridge-extras-tests--tool-response)
    (let ((text (buffer-string)))
      (should (string-match-p "^edit$" text))
      (should (string-match-p "^Arguments$" text))
      (should (string-match-p "\"file_path\": \"f.txt\"" text))
      (should (string-match-p "^Result$" text))
      (should (string-match-p "^done$" text))
      (should (string-match-p "^Changed files$" text))
      (should (string-match-p "^-old$" text))
      (should (string-match-p "^+new$" text))
      (should-not (string-match-p "Thinking\\|Tool calls\\|entries" text)))))

(ert-deftest dsh-bridge-extras-orphan-item-has-no-arguments ()
  "An orphan result never borrows a call's arguments."
  (dsh-bridge-extras-tests--with-item (dsh-bridge-extras-tests--tool-response t)
    (should (string-match-p "result (orphan)" (buffer-string)))
    (should (string-match-p "No call arguments (orphan tool result)\\."
                            (buffer-string)))
    (should (string-match-p "^Result$" (buffer-string)))
    (should-not (string-match-p "^Arguments$" (buffer-string)))))

(ert-deftest dsh-bridge-extras-tool-status-and-file-truncation-are-visible ()
  "Errors and host-reported omitted file changes remain visible."
  (dsh-bridge-extras-tests--with-item
      (let ((response (dsh-bridge-extras-tests--tool-response)))
        (setf (alist-get 'isError (alist-get 'result response)) t
              (alist-get 'droppedFiles response) 2)
        response)
    (should (string-match-p "Tool reported an error" (buffer-string)))
    (should (string-match-p "2 durable file change(s) omitted" (buffer-string)))))

(ert-deftest dsh-bridge-extras-pending-tool-is-labelled ()
  "A pending invocation shows its arguments and pending state, with no result."
  (dsh-bridge-extras-tests--with-item
      (let ((response (dsh-bridge-extras-tests--tool-response)))
        (setf (alist-get 'settlement response) "pending"
              (alist-get 'result response) nil
              (alist-get 'result (alist-get 'parts response)) nil
              (alist-get 'files response) nil)
        response)
    (should (string-match-p "^edit (pending)$" (buffer-string)))
    (should (string-match-p "^Arguments$" (buffer-string)))
    (should-not (string-match-p "^Result$" (buffer-string)))))

(ert-deftest dsh-bridge-extras-diff-refresh-keeps-point ()
  "A refresh after a changed diff keeps point at the same line."
  (dsh-bridge-extras-tests--with-item
      (let ((response (dsh-bridge-extras-tests--tool-response)))
        (setf (alist-get 'diff (car (alist-get 'files response)))
              (dsh-bridge-extras-tests--page "File: /work/f.txt\n-old\n"))
        response)
    (goto-char (point-min))
    (search-forward "-old")
    (let ((line (line-number-at-pos)))
      (dsh-bridge-extras-tests--with-requests
          (lambda (_path)
            (cons 200 (let ((response (dsh-bridge-extras-tests--tool-response)))
                        (setf (alist-get 'diff (car (alist-get 'files response)))
                              (dsh-bridge-extras-tests--page
                               "File: /work/f.txt\n-old\n+new\n"))
                        response)))
        (dsh-bridge-extras-refresh))
      (should (= (line-number-at-pos) line))
      (should (string-match-p "^+new$" (buffer-string))))))

(ert-deftest dsh-bridge-extras-deferred-item-prompts-then-loads-full ()
  "A deferred item asks once, then requests and renders the complete item."
  (let ((requests nil)
        (callback nil)
        (deferred (dsh-bridge-extras-tests--thinking-response "complete reasoning")))
    (setf (alist-get 'deferred deferred) t
          (alist-get 'totalBytes deferred) 300000
          (alist-get 'text (alist-get 'reasoning (alist-get 'parts deferred))) ""
          (alist-get 'totalBytes (alist-get 'reasoning (alist-get 'parts deferred))) 300000)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method path _payload done)
                 (push path requests)
                 (setq callback done))))
      (dsh-bridge-extras-tests--with-item deferred
        (should (= (length requests) 1))
        (should (string-match-p "full=1" (car requests)))
        (should-not (string-match-p "part=\\|byteOffset=\\|epoch=\\|cursor="
                                    (car requests)))
        (funcall callback
                 (cons 200 (dsh-bridge-extras-tests--thinking-response
                            "complete reasoning")))
        (should (string-match-p "complete reasoning" (buffer-string)))
        (should-not (string-match-p "not loaded" (buffer-string)))
        (should dsh-bridge-extras--full-loaded)))))

(ert-deftest dsh-bridge-extras-deferred-item-declined-keeps-notice ()
  "Declining the full load leaves the size notice and sends no request."
  (let ((requests nil)
        (deferred (dsh-bridge-extras-tests--thinking-response "large")))
    (setf (alist-get 'deferred deferred) t
          (alist-get 'totalBytes deferred) 300000
          (alist-get 'text (alist-get 'reasoning (alist-get 'parts deferred))) "")
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil))
              ((symbol-function 'dsh-bridge--request-async)
               (lambda (_method path _payload _done) (push path requests))))
      (dsh-bridge-extras-tests--with-item deferred
        (should-not requests)
        (should (string-match-p "not loaded" (buffer-string)))
        (should-not (string-match-p "reasoning" (buffer-string)))))))

(ert-deftest dsh-bridge-extras-refresh-full-loaded-requests-full ()
  "A refresh after a full load bypasses the confirmation probe."
  (dsh-bridge-extras-tests--with-item
      (dsh-bridge-extras-tests--thinking-response "short")
    (setq dsh-bridge-extras--full-loaded t)
    (let ((requests
           (dsh-bridge-extras-tests--with-requests
               (lambda (_path)
                 (cons 200 (dsh-bridge-extras-tests--thinking-response "short")))
             (dsh-bridge-extras-refresh))))
      (should (= (length requests) 1))
      (should (string-match-p "full=1" (cadr (car requests)))))))

(ert-deftest dsh-bridge-extras-refresh-re-resolves-the-same-item ()
  "Manual refresh uses no stale observation and resets the loaded content."
  (dsh-bridge-extras-tests--with-item (dsh-bridge-extras-tests--thinking-response "old")
    (let ((requests
           (dsh-bridge-extras-tests--with-requests
               (lambda (_path)
                 (cons 200 (dsh-bridge-extras-tests--thinking-response "new")))
             (dsh-bridge-extras-refresh))))
      (should (= (length requests) 1))
      (should (string-match-p "kind=thinking" (cadr (car requests))))
      (should-not (string-match-p "epoch=\\|cursor=" (cadr (car requests)))))
    (should (string-match-p "new" (buffer-string)))
    (should-not (string-match-p "old" (buffer-string)))))

(ert-deftest dsh-bridge-extras-failed-refresh-preserves-item ()
  "A failed refresh keeps the last successful item visible."
  (dsh-bridge-extras-tests--with-item (dsh-bridge-extras-tests--thinking-response "kept")
    (dsh-bridge-extras-tests--with-requests
        (lambda (_path) (cons 503 '((error . "down"))))
      (dsh-bridge-extras-refresh))
    (should (string-match-p "kept" (buffer-string)))
    (should (string-match-p "down" (buffer-string)))))

(ert-deftest dsh-bridge-extras-late-response-cannot-replace-new-item ()
  "A response from an earlier item generation is ignored."
  (let ((callbacks nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1"
                  dsh-bridge--view-turn 3)
      (let ((inhibit-read-only t))
        (insert (propertize "thinking\n" 'dsh-bridge-activity '(4 . 0))))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer))
                ((symbol-function 'dsh-bridge--request-async)
                 (lambda (_method _path _payload callback)
                   (push callback callbacks))))
        (dsh-bridge-extras-inspect-item)
        (dsh-bridge-extras-inspect-item))
      (unwind-protect
          (with-current-buffer dsh-bridge-extras-buffer-name
            (let ((old (nth 1 callbacks))
                  (new (nth 0 callbacks)))
              (funcall old (cons 200 (dsh-bridge-extras-tests--thinking-response "old")))
              (should-not (string-match-p "old" (buffer-string)))
              (funcall new (cons 200 (dsh-bridge-extras-tests--thinking-response "new")))
              (should (string-match-p "new" (buffer-string)))))
        (kill-buffer dsh-bridge-extras-buffer-name)))))

(ert-deftest dsh-bridge-extras-killed-buffer-callback-is-inert ()
  "Completing a request after its inspector dies has no effect."
  (let ((callback nil)
        (buffer nil))
    (with-temp-buffer
      (dsh-bridge-view-mode)
      (setq-local dsh-bridge--view-content-session "s1"
                  dsh-bridge--view-turn 3)
      (let ((inhibit-read-only t))
        (insert (propertize "thinking\n" 'dsh-bridge-activity '(4 . 0))))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (target &rest _) (setq buffer target)))
                ((symbol-function 'dsh-bridge--request-async)
                 (lambda (_method _path _payload done) (setq callback done))))
        (dsh-bridge-extras-inspect-item)))
    (kill-buffer buffer)
    (should-not (funcall callback
                         (cons 200 (dsh-bridge-extras-tests--thinking-response))))))

(ert-deftest dsh-bridge-extras-json-is-pretty-printed ()
  "Valid JSON gets a readable presentation; invalid text stays verbatim."
  (with-temp-buffer
    (dsh-bridge-extras--insert-json "{\"b\":1,\"a\":[2]}")
    (should (string-match-p "\"b\": 1" (buffer-string)))
    (should-not (string-match-p "\\[raw\\]" (buffer-string))))
  (with-temp-buffer
    (dsh-bridge-extras--insert-json "not JSON")
    (should (equal (buffer-string) "not JSON\n"))))

(ert-deftest dsh-bridge-extras-diff-text-uses-diff-faces ()
  "Rendered diff lines are fontified without becoming an appliable patch."
  (with-temp-buffer
    (dsh-bridge-extras-mode)
    (let ((inhibit-read-only t))
      (dsh-bridge-extras--insert-diff-text "-old\n+new\n context\n" nil))
    (goto-char (point-min))
    (search-forward "-old")
    (should (eq (get-text-property (1- (point)) 'face)
                (if (facep 'diff-removed) 'diff-removed 'shadow)))
    (search-forward "+new")
    (should (eq (get-text-property (1- (point)) 'face)
                (if (facep 'diff-added) 'diff-added 'highlight)))))

(ert-deftest dsh-bridge-extras-file-lines-are-buttons ()
  "A changed-file line is a button reachable by mouse and RET."
  (dsh-bridge-extras-tests--with-item (dsh-bridge-extras-tests--tool-response)
    (goto-char (point-min))
    (search-forward "/work/f.txt")
    (let* ((position (match-beginning 0))
           (button (button-at position))
           (visited nil))
      (should button)
      (should (equal (button-get button 'path) "/work/f.txt"))
      (cl-letf (((symbol-function 'find-file)
                 (lambda (path &optional _wildcards) (setq visited path))))
        (push-button position)
        (should (equal visited "/work/f.txt"))))
    (goto-char (match-beginning 0))
    (let ((visited nil))
      (cl-letf (((symbol-function 'find-file)
                 (lambda (path &optional _wildcards) (setq visited path))))
        (dsh-bridge-extras-enter)
        (should (equal visited "/work/f.txt"))))))

(ert-deftest dsh-bridge-extras-markdown-unavailable-returns-nil ()
  "No Markdown installation means no error and verbatim caller fallback."
  (cl-letf (((symbol-function 'require)
             (lambda (feature &optional _file noerror)
               (if (eq feature 'markdown-mode) nil
                 (or noerror (signal 'file-missing (list feature)))))))
    (should-not (dsh-bridge-extras--fontify-markdown "**hi**"))))

(ert-deftest dsh-bridge-extras-markdown-transfers-only-faces ()
  "Markdown properties cannot inject keymaps, display, or invisibility."
  (cl-letf (((symbol-function 'require)
             (lambda (feature &optional _file noerror)
               (if (eq feature 'markdown-mode) t
                 (or noerror (signal 'file-missing (list feature))))))
            ((symbol-function 'gfm-mode) (lambda () (setq major-mode 'gfm-mode)))
            ((symbol-function 'font-lock-ensure)
             (lambda (&optional _beg _end)
               (add-text-properties (point-min) (point-max)
                                    '(face bold keymap (keymap (x . y))
                                      display "hidden" invisibility t read-only t)))))
    (let ((result (dsh-bridge-extras--fontify-markdown "hello")))
      (should (eq (get-text-property 0 'face result) 'bold))
      (should-not (get-text-property 0 'keymap result))
      (should-not (get-text-property 0 'display result))
      (should-not (get-text-property 0 'invisibility result))
      (should-not (get-text-property 0 'read-only result)))))

(ert-deftest dsh-bridge-extras-markdown-large-text-skips-fontification ()
  "Text over the byte bound is unfontified, not truncated."
  (let ((dsh-bridge-extras-markdown-byte-limit 4))
    (should-not (dsh-bridge-extras--fontify-markdown "longer than four"))))


;;; In-flight reasoning

(defun dsh-bridge-extras-tests--inflight-response (&optional text)
  "Build a live thinking item containing TEXT (no committed seq)."
  `((kind . "thinking") (sessionId . "s1") (turn . 3) (epoch . 2) (cursor . 20)
    (cwd . "/work") (inFlight . t) (inFlightId . "live-1") (attemptId . "s:1")
    (revision . 3) (ord . 0) (step . 1) (time . 1000)
    (parts . ((reasoning . ,(dsh-bridge-extras-tests--page
                             (or text "live reasoning\n")))))))

(ert-deftest dsh-bridge-extras-inflight-selector-mapping ()
  "A transient DSH-View property maps to an inFlightId query and back.
The id is carried as a string and no seq is ever invented."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (let ((inhibit-read-only t))
      (insert (propertize "live\n" 'dsh-bridge-activity
                          '(inflight-thinking "live-1" . 0))))
    (goto-char (point-min))
    (let ((selector (dsh-bridge-extras--identity-at-point)))
      (should (equal selector
                     '(:kind thinking :in-flight-id "live-1" :ord 0)))
      (should (equal (dsh-bridge-extras--selector-params selector)
                     '(("kind" . "thinking")
                       ("inFlightId" . "live-1")
                       ("ord" . "0"))))
      (should (equal (dsh-bridge-extras--activity-key selector)
                     '(inflight-thinking "live-1" . 0)))
      (let ((path (dsh-bridge-extras--item-path "s1" 3 selector)))
        (should (string-match-p "inFlightId=live-1" path))
        (should-not (string-match-p "seq=" path))))))

(ert-deftest dsh-bridge-extras-inflight-title-and-truncation ()
  "A live item is titled in progress and labels a truncated snapshot."
  (let ((live (dsh-bridge-extras-tests--inflight-response "retained text")))
    (setf (alist-get 'truncated live) t
          (alist-get 'totalBytes live) 1024)
    (with-temp-buffer
      (dsh-bridge-extras-mode)
      (setq dsh-bridge-extras--session "s1"
            dsh-bridge-extras--turn 3
            dsh-bridge-extras--selector '(:kind thinking :in-flight-id "live-1" :ord 0))
      (dsh-bridge-extras--handle-item (cons 200 live))
      (let ((text (buffer-string)))
        (should (string-match-p "^Thinking (in progress) — step 1$" text))
        (should (string-match-p "Stream       revision 3" text))
        (should (string-match-p "Showing 1k retained by the host" text))
        (should (string-match-p "later in-flight text was discarded" text))
        (should (string-match-p "retained text" text))
        (should-not (string-match-p "\\bseq\\b" text))))))

(ert-deftest dsh-bridge-extras-inflight-refresh-and-revert ()
  "Refresh and revert both issue fresh snapshot requests.
`revert-buffer' goes through the mode's wrapper, which ignores its args."
  (let ((buffer (generate-new-buffer "*test-dsh-live*")))
    (unwind-protect
        (with-current-buffer buffer
          (dsh-bridge-extras-mode)
          (setq dsh-bridge-extras--session "s1"
                dsh-bridge-extras--turn 3
                dsh-bridge-extras--selector '(:kind thinking :in-flight-id "live-1" :ord 0)
                dsh-bridge-extras--generation 1)
          (dsh-bridge-extras--handle-item
           (cons 200 (dsh-bridge-extras-tests--inflight-response "first")))
          ;; No request arrives without an explicit refresh.
          (should-not dsh-bridge-extras--inflight)
          (let ((requests
                 (dsh-bridge-extras-tests--with-requests
                     (lambda (_path)
                       (cons 200 (dsh-bridge-extras-tests--inflight-response "second")))
                   (dsh-bridge-extras-refresh))))
            (should (= (length requests) 1))
            (should (string-match-p "inFlightId=live-1" (cadr (car requests))))
            (should (string-match-p "second" (buffer-string)))
            (should-not (string-match-p "first" (buffer-string))))
          (let ((requests
                 (dsh-bridge-extras-tests--with-requests
                     (lambda (_path)
                       (cons 200 (dsh-bridge-extras-tests--inflight-response "third")))
                   (revert-buffer nil t))))
            (should (= (length requests) 1))
            (should (string-match-p "inFlightId=live-1" (cadr (car requests))))
            (should (string-match-p "third" (buffer-string)))))
      (kill-buffer buffer))))

(ert-deftest dsh-bridge-extras-inflight-promotion-follows-settlement ()
  "A committed response promotes the transient selector to seq and its
translated ordinal.  Later refreshes keep using the committed identity."
  (with-temp-buffer
    (dsh-bridge-extras-mode)
    (setq dsh-bridge-extras--session "s1"
          dsh-bridge-extras--turn 3
          dsh-bridge-extras--selector '(:kind thinking :in-flight-id "live-1" :ord 1)
          dsh-bridge-extras--generation 1)
    (dsh-bridge-extras--handle-item
     (cons 200 (dsh-bridge-extras-tests--inflight-response "live")))
    (should-not (alist-get 'seq dsh-bridge-extras--item))
    (dsh-bridge-extras-tests--with-requests
        (lambda (_path)
          (cons 200 (dsh-bridge-extras-tests--thinking-response "committed")))
      (dsh-bridge-extras-refresh))
    (should (equal dsh-bridge-extras--selector '(:kind thinking :seq 4 :ord 0)))
    (let ((requests
           (dsh-bridge-extras-tests--with-requests
               (lambda (_path)
                 (cons 200 (dsh-bridge-extras-tests--thinking-response "committed")))
             (dsh-bridge-extras-refresh))))
      (should (string-match-p "seq=4" (cadr (car requests))))
      (should-not (string-match-p "inFlightId" (cadr (car requests)))))))

(ert-deftest dsh-bridge-extras-inflight-failed-refresh-keeps-snapshot ()
  "An abandoned/failed refresh keeps the last successful live snapshot."
  (with-temp-buffer
    (dsh-bridge-extras-mode)
    (setq dsh-bridge-extras--session "s1"
          dsh-bridge-extras--turn 3
          dsh-bridge-extras--selector '(:kind thinking :in-flight-id "live-1" :ord 0)
          dsh-bridge-extras--generation 1)
    (dsh-bridge-extras--handle-item
     (cons 200 (dsh-bridge-extras-tests--inflight-response "kept live snapshot")))
    (dsh-bridge-extras-tests--with-requests
        (lambda (_path) (cons 409 '((error . "not visible"))))
      (dsh-bridge-extras-refresh))
    (should (string-match-p "kept live snapshot" (buffer-string)))
    (should (string-match-p "not visible" (buffer-string)))
    (should (equal dsh-bridge-extras--selector
                   '(:kind thinking :in-flight-id "live-1" :ord 0)))))

(ert-deftest dsh-bridge-extras-inflight-show-in-view-finds-live-line ()
  "Show-in-view reaches a transient line by its opaque identity."
  (let ((view (dsh-bridge-extras-tests--view
               "show-live" 3
               '(("live" . (inflight-thinking "live-1" . 0))))))
    (unwind-protect
        (with-temp-buffer
          (dsh-bridge-extras-mode)
          (setq-local dsh-bridge-extras--session "show-live"
                      dsh-bridge-extras--turn 3
                      dsh-bridge-extras--selector
                      '(:kind thinking :in-flight-id "live-1" :ord 0))
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (buffer &rest _) (set-buffer buffer))))
            (dsh-bridge-extras-show-in-view)))
      (with-current-buffer view
        (should (= (line-number-at-pos) 1)))
      (kill-buffer view))))

;;; LaTeX spans in DSH-View

(defun dsh-bridge-extras-tests--latex-fill (text)
  "Replace the current buffer with TEXT as one DSH-View reply segment."
  (let ((inhibit-read-only t))
    (erase-buffer))
  (dsh-bridge-view-mode)
  (let ((inhibit-read-only t))
    (dsh-bridge--view-insert-segment
     (list (cons 'text text) (cons 'time 1000) (cons 'step 1)))))

(defun dsh-bridge-extras-tests--latex-spans ()
  "Return (BEG END OVERLAY PLIST) for each LaTeX span in the buffer."
  (let (result)
    (save-excursion
      (goto-char (point-min))
      (while (< (point) (point-max))
        (let ((plist (get-text-property (point) 'dsh-bridge-latex)))
          (if (null plist)
              (goto-char (or (next-single-property-change
                              (point) 'dsh-bridge-latex)
                             (point-max)))
            (let ((end (or (next-single-property-change
                            (point) 'dsh-bridge-latex)
                           (point-max))))
              (push (list (point) end (car (overlays-at (point))) plist)
                    result)
              (goto-char end))))))
    (nreverse result)))

(ert-deftest dsh-bridge-extras-latex-source-kept ()
  "Annotation leaves the source text and its delimiters in the buffer."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "before \\(x\\) after")
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "before \\(x\\) after\n\n"))
    (should (equal (substring-no-properties
                    (filter-buffer-substring (point-min) (point-max)))
                   "before \\(x\\) after\n\n"))
    (let* ((spans (dsh-bridge-extras-tests--latex-spans))
           (span (car spans))
           (beg (nth 0 span))
           (end (nth 1 span))
           (overlay (nth 2 span))
           (plist (nth 3 span)))
      (should (= (length spans) 1))
      (should (equal (buffer-substring-no-properties beg end) "\\(x\\)"))
      (should (equal (plist-get plist :source) "\\(x\\)"))
      (should (equal (plist-get plist :tex) "x"))
      (should (plist-get plist :renderable))
      (should-not (plist-get plist :display))
      (should (overlayp overlay))
      (should (= (overlay-start overlay) beg))
      (should (= (overlay-end overlay) end))
      (should (equal (overlay-get overlay 'help-echo) "\\(x\\)"))
      (should (eq (overlay-get overlay 'mouse-face) 'highlight))
      (should (eq (overlay-get overlay 'keymap)
                  dsh-bridge-extras--latex-keymap))
      (should-not (overlay-get overlay 'display))
      ;; The segment property still covers the whole inserted source.
      (should (equal (get-text-property beg 'dsh-bridge-view-segment)
                     '(1 . 1000)))
      (should (= (next-single-property-change
                  (point-min) 'dsh-bridge-view-segment)
                 (- (point-max) 2)))
      ;; Annotation preserves the insertion point and does not edit text.
      (should (eobp)))))

(ert-deftest dsh-bridge-extras-latex-survives-markdown-unfontification ()
  "Metadata and overlay survive Markdown's managed-property removal.
Markdown mode lists display, keymap, help-echo, and mouse-face as
`font-lock-extra-managed-props' and removes them on refontification."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "before \\(x\\) after")
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (beg (nth 0 span))
           (overlay (nth 2 span))
           (plist (nth 3 span)))
      (overlay-put overlay 'display "IMAGE")
      (let ((font-lock-extra-managed-props
             '(composition display invisible rear-nonsticky
                           keymap help-echo mouse-face)))
        (font-lock-default-unfontify-region (point-min) (point-max)))
      (should (equal (get-text-property beg 'dsh-bridge-latex) plist))
      (should (equal (overlay-get overlay 'display) "IMAGE"))
      (should (equal (overlay-get overlay 'help-echo) "\\(x\\)"))
      (should (eq (overlay-get overlay 'keymap)
                  dsh-bridge-extras--latex-keymap))
      (should (equal (buffer-substring-no-properties (point-min)
                                                     (point-max))
                     "before \\(x\\) after\n\n")))))

(ert-deftest dsh-bridge-extras-latex-display-and-link-skip ()
  "Display math is tagged; links inside math are not navigable tags."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\[x\\]\nsee [a](http://x)")
    (let ((spans (dsh-bridge-extras-tests--latex-spans)))
      (should (= (length spans) 1))
      (should (plist-get (nth 3 (car spans)) :display))
      (let ((link (string-match "a](http" (buffer-string))))
        (should link)
        (should (get-text-property (+ (point-min) link)
                                   'dsh-bridge-view-link)))))
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill
     "A \\([a](b)\\) and [link](http://x).")
    (let ((label (string-match "a](b" (buffer-string)))
          (real (string-match "link](" (buffer-string))))
      (should label)
      (should real)
      (should (dsh-bridge--latex-at-p (+ (point-min) label)))
      (should-not (get-text-property (+ (point-min) label)
                                     'dsh-bridge-view-link))
      (should (get-text-property (+ (point-min) real)
                                 'dsh-bridge-view-link))))
  ;; GFM face navigation skips a link face inside a tagged span.
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "A \\([a](b)\\) and end.")
    (let ((label (string-match "a](b" (buffer-string))))
      (let ((inhibit-read-only t))
        (put-text-property (+ (point-min) label)
                           (1+ (+ (point-min) label))
                           'face 'markdown-link-face))
      (should-not (dsh-bridge--view-next-gfm-link-tag (point-min))))))

(ert-deftest dsh-bridge-extras-latex-multiple-and-source-only ()
  "Each span is tagged separately, including source-only equations."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill
     "\\(a\\) and \\(b \\tag{1}\\) and \\(c\\)")
    (let ((spans (dsh-bridge-extras-tests--latex-spans)))
      (should (= (length spans) 3))
      (should (equal (mapcar (lambda (span) (plist-get (nth 3 span) :tex))
                             spans)
                     '("a" "b \\tag{1}" "c")))
      (should (equal (mapcar (lambda (span)
                               (plist-get (nth 3 span) :renderable))
                             spans)
                     '(t nil t)))
      (let ((ids (mapcar (lambda (span) (plist-get (nth 3 span) :id))
                         spans)))
        (should (= (length (delete-dups (copy-sequence ids))) 3)))
      ;; Source-only spans are never requested, so they are not registered.
      (should (gethash (plist-get (nth 3 (nth 0 spans)) :id)
                       dsh-bridge-extras--latex-registry))
      (should-not (gethash (plist-get (nth 3 (nth 1 spans)) :id)
                           dsh-bridge-extras--latex-registry))
      (should (gethash (plist-get (nth 3 (nth 2 spans)) :id)
                       dsh-bridge-extras--latex-registry))))
  ;; A source over the render cap is tagged but stays visible.
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill
     (concat "\\(" (make-string 4001 ?x) "\\)"))
    (let ((spans (dsh-bridge-extras-tests--latex-spans)))
      (should (= (length spans) 1))
      (should-not (plist-get (nth 3 (car spans)) :renderable))
      (should-not (gethash (plist-get (nth 3 (car spans)) :id)
                           dsh-bridge-extras--latex-registry)))))

(ert-deftest dsh-bridge-extras-latex-gfm-prose-intact ()
  "Prose around a span keeps its text under GFM fontification."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill
     "**bold** text with \\(x\\) and `code`.")
    (when (derived-mode-p 'gfm-view-mode)
      (font-lock-ensure))
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "**bold** text with \\(x\\) and `code`.\n\n"))
    (should (= (length (dsh-bridge-extras-tests--latex-spans)) 1))))

(ert-deftest dsh-bridge-extras-latex-copy-source ()
  "The copy command yields the full delimited span at point."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "see \\(x+1\\) here")
    (goto-char (nth 0 (car (dsh-bridge-extras-tests--latex-spans))))
    (should (eq (key-binding (kbd "C-c C-w"))
                #'dsh-bridge-extras-latex-copy-source))
    (dsh-bridge-extras-latex-copy-source)
    (should (equal (current-kill 0) "\\(x+1\\)"))
    ;; Point anywhere inside the span copies it too.
    (forward-char 1)
    (dsh-bridge-extras-latex-copy-source)
    (should (equal (current-kill 0) "\\(x+1\\)")))
  (with-temp-buffer
    (insert "plain text")
    (goto-char (point-min))
    (should-error (dsh-bridge-extras-latex-copy-source) :type 'user-error)))

(ert-deftest dsh-bridge-extras-latex-apply-is-overlay-only ()
  "Completing a span changes only the overlay's display property."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "before \\(x\\) after")
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (beg (nth 0 span))
           (end (nth 1 span))
           (overlay (nth 2 span))
           (id (plist-get (nth 3 span) :id))
           (text (buffer-string))
           (marker (copy-marker (1+ beg)))
           (tail (1- (point-max))))
      (goto-char tail)
      (should (dsh-bridge-extras--latex-apply id "IMG"))
      (should (equal (buffer-string) text))
      (should (= (overlay-start overlay) beg))
      (should (= (overlay-end overlay) end))
      (should (equal (overlay-get overlay 'display) "IMG"))
      (should (equal (overlay-get overlay 'help-echo) "\\(x\\)"))
      (should (= (marker-position marker) (1+ beg)))
      (should (= (point) tail))
      (should-not (gethash id dsh-bridge-extras--latex-registry))
      ;; A completed span is not applied twice.
      (should-not (dsh-bridge-extras--latex-apply id "AGAIN"))
      (should (equal (overlay-get overlay 'display) "IMG")))))

(ert-deftest dsh-bridge-extras-latex-apply-drops-stale-spans ()
  "A rebuilt or killed buffer never receives a stale render."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
    (let ((id (plist-get (nth 3 (car (dsh-bridge-extras-tests--latex-spans)))
                         :id)))
      (let ((inhibit-read-only t))
        (erase-buffer))
      (should-not (dsh-bridge-extras--latex-apply id "IMG"))))
  (let* ((buffer (generate-new-buffer " *latex stale*"))
         (id (with-current-buffer buffer
               (dsh-bridge-extras-tests--latex-fill "\\(y\\)")
               (plist-get
                (nth 3 (car (dsh-bridge-extras-tests--latex-spans))) :id))))
    (kill-buffer buffer)
    (should-not (dsh-bridge-extras--latex-apply id "IMG"))))

(ert-deftest dsh-bridge-extras-latex-forget-leaves-source ()
  "Forgetting a failed span leaves its source and overlay in place."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (beg (nth 0 span))
           (overlay (nth 2 span))
           (id (plist-get (nth 3 span) :id)))
      (should-not (dsh-bridge-extras--latex-forget id))
      (should (overlayp overlay))
      (should-not (overlay-get overlay 'display))
      (should (equal (buffer-substring-no-properties beg (1+ beg)) "\\"))
      (should-not (gethash id dsh-bridge-extras--latex-registry))
      (should-not (dsh-bridge-extras--latex-apply id "IMG")))))

(defun dsh-bridge-extras-tests--latex-turn (turn text)
  "A completed turn record for TURN containing one TEXT segment."
  (list (cons 'turn turn)
        (cons 'startedAt (* 1000 turn))
        (cons 'segments
              (list (list (cons 'text text)
                          (cons 'time (* 1000 turn))
                          (cons 'step 1))))
        (cons 'endedAt (* 1000 turn))
        (cons 'reason "completed")))

(ert-deftest dsh-bridge-extras-latex-reap-clears-state ()
  "Reaping deletes span overlays and their registry entries."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (id (plist-get (nth 3 span) :id))
           (overlay (nth 2 span)))
      (should (gethash id dsh-bridge-extras--latex-registry))
      (dsh-bridge-extras-latex-reap (current-buffer))
      (should-not (overlay-buffer overlay))
      (should-not (gethash id dsh-bridge-extras--latex-registry))
      (should (equal (buffer-string) "\\(x\\)\n\n")))))

(ert-deftest dsh-bridge-extras-latex-reap-on-kill ()
  "Killing a view buffer drops its span overlays and registry entries."
  (let* ((buffer (generate-new-buffer " *latex kill*"))
         (span (with-current-buffer buffer
                 (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
                 (car (dsh-bridge-extras-tests--latex-spans))))
         (id (plist-get (nth 3 span) :id))
         (overlay (nth 2 span)))
    (should (gethash id dsh-bridge-extras--latex-registry))
    (kill-buffer buffer)
    (should-not (overlay-buffer overlay))
    (should-not (gethash id dsh-bridge-extras--latex-registry))))

(ert-deftest dsh-bridge-extras-latex-reap-on-turn-change ()
  "Showing a different turn reaps the replaced turn's spans."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (dsh-bridge--view-fill
     "s1" (dsh-bridge-extras-tests--latex-turn 1 "old \\(x\\)") nil t)
    (let* ((old-span (car (dsh-bridge-extras-tests--latex-spans)))
           (old-id (plist-get (nth 3 old-span) :id))
           (old-overlay (nth 2 old-span)))
      (should (gethash old-id dsh-bridge-extras--latex-registry))
      (dsh-bridge--view-fill
       "s1" (dsh-bridge-extras-tests--latex-turn 2 "new \\(y\\)") nil t)
      (should-not (overlay-buffer old-overlay))
      (should-not (gethash old-id dsh-bridge-extras--latex-registry))
      (let ((spans (dsh-bridge-extras-tests--latex-spans)))
        (should (= (length spans) 1))
        (should (equal (plist-get (nth 3 (car spans)) :tex) "y"))))))

(ert-deftest dsh-bridge-extras-latex-rebuild-allocates-fresh-ids ()
  "Refilling a segment gives its equations new IDs and overlays."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (first (plist-get (nth 3 span) :id))
           (first-overlay (nth 2 span)))
      (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
      (let ((second (plist-get
                     (nth 3 (car (dsh-bridge-extras-tests--latex-spans)))
                     :id)))
        (should (> second first))
        (should-not (overlay-buffer first-overlay))
        (should-not (dsh-bridge-extras--latex-apply first "OLD"))))))

(ert-deftest dsh-bridge-extras-latex-annotate-cleans-a-new-overlay ()
  "An error after overlay creation still deletes that overlay."
  (let ((before (hash-table-count dsh-bridge-extras--latex-registry)))
    (with-temp-buffer
      (insert "abcdefgh")
      (cl-letf (((symbol-function 'put-text-property)
                 (lambda (&rest _) (error "boom"))))
        (should-error
         (dsh-bridge-extras-latex-annotate
          1 9 (list (list 2 4 nil "x" t)))))
      (should-not (overlays-in (point-min) (point-max)))
      (should-not (text-properties-at 3))
      (should (= (hash-table-count dsh-bridge-extras--latex-registry)
                 before)))))

(ert-deftest dsh-bridge-extras-latex-annotate-rejects-bad-records ()
  "A bad record changes neither text nor presentation."
  (with-temp-buffer
    (insert "abcdefgh")
    (should-error
     (dsh-bridge-extras-latex-annotate
      1 9 (list (list 0 3 nil "ok" t) (list 4 100 nil "bad" t)))
     :type 'dsh-bridge-extras-latex-error)
    (should (equal (buffer-string) "abcdefgh"))
    (should-not (text-properties-at 1))
    (should-not (overlays-at 1))))

(ert-deftest dsh-bridge-extras-latex-missing-companion-leaves-source ()
  "The baseline leaves the segment untagged when the companion is unavailable."
  (with-temp-buffer
    (cl-letf (((symbol-function 'dsh-bridge--latex-ensure-extras)
               (lambda () nil)))
      (dsh-bridge-extras-tests--latex-fill "\\(x\\)"))
    (should (equal (buffer-string) "\\(x\\)\n\n"))
    (should-not (dsh-bridge-extras-tests--latex-spans)))
  ;; A load error is caught the same way.
  (with-temp-buffer
    (cl-letf (((symbol-function 'dsh-bridge--latex-ensure-extras)
               (lambda () (signal 'file-missing '("dsh-bridge-extras")))))
      (dsh-bridge-extras-tests--latex-fill "\\(x\\)"))
    (should (equal (buffer-string) "\\(x\\)\n\n"))))

(ert-deftest dsh-bridge-extras-latex-disabled-keeps-source ()
  "With the option off, no span is tagged."
  (let ((dsh-bridge-view-latex nil))
    (with-temp-buffer
      (dsh-bridge-extras-tests--latex-fill "$$x$$")
      (should (equal (buffer-string) "$$x$$\n\n"))
      (should-not (dsh-bridge-extras-tests--latex-spans)))))

(provide 'dsh-bridge-extras-tests)

;;; dsh-bridge-extras-tests.el ends here
