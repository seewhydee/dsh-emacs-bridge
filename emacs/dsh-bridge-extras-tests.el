;;; dsh-bridge-extras-tests.el --- ERT tests for the DSH inspector and LaTeX spans  -*- lexical-binding: t; -*-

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
           (dsh-bridge-inspector-mode)
           (setq dsh-bridge--inspector-session "s1"
                 dsh-bridge--inspector-turn 3
                 dsh-bridge--inspector-selector '(:kind thinking :seq 4 :ord 0)
                 dsh-bridge--inspector-generation 1)
           (dsh-bridge--inspector-handle-item (cons 200 ,response))
           ,@body)
       (kill-buffer buffer))))

(ert-deftest dsh-bridge-extras-mode-wraps-long-lines ()
  "The inspector wraps long content rather than truncating it."
  (with-temp-buffer
    (dsh-bridge-inspector-mode)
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
    (should (equal (dsh-bridge--inspector-identity-at-point)
                   '(:kind thinking :seq 4 :ord 1)))
    (forward-line 1)
    (should (equal (dsh-bridge--inspector-identity-at-point)
                   '(:kind tool :call-id "c1")))
    (forward-line 1)
    (should (equal (dsh-bridge--inspector-identity-at-point)
                   '(:kind tool-result :call-id "c2")))))

(ert-deftest dsh-bridge-extras-inspect-requires-an-activity-item ()
  "Session-only and ordinary-reply contexts never fall back to a turn inspector."
  (with-temp-buffer
    (should-error (dsh-bridge-inspect-item) :type 'user-error))
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (setq-local dsh-bridge--view-content-session "s1"
                dsh-bridge--view-turn 3)
    (should-error (dsh-bridge-inspect-item) :type 'user-error)))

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
                (dsh-bridge-inspect-item))))
      (unwind-protect
          (with-current-buffer dsh-bridge-inspector-buffer-name
            (should (= (length requests) 1))
            (let ((path (cadr (car requests))))
              (should (string-match-p "/details/item?" path))
              (should (string-match-p "turn=3" path))
              (should (string-match-p "kind=thinking" path))
              (should (string-match-p "seq=4" path))
              (should (string-match-p "ord=0" path))
              (should-not (string-match-p "latest\\|epoch=\\|cursor=" path)))
            (should (equal (dsh-bridge-inspector-session) "s1"))
            (should (equal (dsh-bridge--effective-session) "s1"))
            (should (equal (buffer-string)
                           (concat "Thinking — step 1\n"
                                   "Session      s1   Turn 3\n"
                                   "Directory    /work\n"
                                   "Observation  epoch 2, cursor 20\n\n"
                                   "complete reasoning\n")))
            (should-not (alist-get 'entries dsh-bridge--inspector-item))
            (should buffer-read-only)
            (should-not (buffer-modified-p)))
        (kill-buffer dsh-bridge-inspector-buffer-name))))))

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
    (dsh-bridge-inspector-mode)
    (should (eq (lookup-key dsh-bridge-inspector-mode-map (kbd "f"))
                #'dsh-bridge-inspector-show-in-view))
    (should (eq (lookup-key dsh-bridge-inspector-mode-map (kbd "RET"))
                #'dsh-bridge-inspector-enter))
    (should (eq (lookup-key dsh-bridge-inspector-mode-map (kbd "D"))
                #'dsh-bridge-inspector-describe-session))
    (should (eq (lookup-key dsh-bridge-inspector-mode-map (kbd "r"))
                #'dsh-bridge-inspector-open-prompt))
    (should (eq (lookup-key dsh-bridge-inspector-mode-map (kbd "l"))
                #'dsh-bridge-list-sessions))
    (let ((menu (lookup-key dsh-bridge-inspector-mode-map [menu-bar]))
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
    (dsh-bridge-inspector-mode)
    (setq-local dsh-bridge--inspector-session "s1")
    ;; No item and no view: neither item can act.
    (should-not (dsh-bridge--inspector-menu-refresh-p))
    (should-not (dsh-bridge--inspector-menu-show-in-view-p))
    (setq-local dsh-bridge--inspector-selector (list :kind "thinking"))
    (should (dsh-bridge--inspector-menu-refresh-p))
    (setq-local dsh-bridge--inspector-inflight t)
    (should-not (dsh-bridge--inspector-menu-refresh-p))
    ;; A DSH-View showing the session enables Show in DSH-View.
    (setq-local dsh-bridge--inspector-inflight nil)
    (let ((view (get-buffer-create " *dsh-bridge-test-view*")))
      (unwind-protect
          (progn
            (with-current-buffer view
              (dsh-bridge-view-mode)
              (setq-local dsh-bridge--view-content-session "s1"))
            (should (dsh-bridge--inspector-menu-show-in-view-p)))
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
            (dsh-bridge-inspector-mode)
            (setq-local dsh-bridge--inspector-session "show-kinds"
                        dsh-bridge--inspector-turn 3
                        dsh-bridge--inspector-selector (car case))
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (buffer &rest _) (set-buffer buffer))))
              (dsh-bridge-inspector-show-in-view)))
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
            (dsh-bridge-inspector-mode)
            (setq-local dsh-bridge--inspector-session "show-refill"
                        dsh-bridge--inspector-turn 3
                        dsh-bridge--inspector-selector '(:kind thinking :seq 4 :ord 0))
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (buffer &rest _) (set-buffer buffer))))
              (dsh-bridge-inspector-show-in-view)))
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
      (dsh-bridge-inspector-mode)
      (setq-local dsh-bridge--inspector-session "show-missing"
                  dsh-bridge--inspector-turn 3
                  dsh-bridge--inspector-selector '(:kind thinking :seq 4 :ord 0))
      (cl-letf (((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (setq said (apply #'format format-string args)))))
        (dsh-bridge-inspector-show-in-view)))
    (should (string-match-p "no DSH-View buffer" said))))

(ert-deftest dsh-bridge-extras-session-resolves-effective-session ()
  "The inspector's item session is the shared session resolution."
  (let ((dsh-bridge-pinned-target "pinned"))
    (with-temp-buffer
      (dsh-bridge-inspector-mode)
      (setq-local dsh-bridge--inspector-session "s1")
      (should (equal (dsh-bridge-inspector-session) "s1"))
      (should (equal (dsh-bridge--effective-session) "s1"))
      (should (equal (dsh-bridge--effective-session nil t) "s1"))))
  ;; Outside the inspector, the accessor has nothing to report.
  (with-temp-buffer
    (should-not (dsh-bridge-inspector-session))))

(ert-deftest dsh-bridge-extras-dispatcher-focuses-inspector-session ()
  "The dispatcher's focus follows the inspector's item session."
  (let ((dsh-bridge-pinned-target nil)
        (dsh-bridge--sessions-cache '(((id . "s1") (title . "T") (live . t))))
        (dsh-bridge--dispatcher-roster 'ok)
        (dsh-bridge--focus nil)
        (transient--original-buffer nil))
    (with-temp-buffer
      (dsh-bridge-inspector-mode)
      (setq-local dsh-bridge--inspector-session "s1")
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
        (dsh-bridge-inspector-refresh))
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
        (should dsh-bridge--inspector-full-loaded)))))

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
    (setq dsh-bridge--inspector-full-loaded t)
    (let ((requests
           (dsh-bridge-extras-tests--with-requests
               (lambda (_path)
                 (cons 200 (dsh-bridge-extras-tests--thinking-response "short")))
             (dsh-bridge-inspector-refresh))))
      (should (= (length requests) 1))
      (should (string-match-p "full=1" (cadr (car requests)))))))

(ert-deftest dsh-bridge-extras-refresh-re-resolves-the-same-item ()
  "Manual refresh uses no stale observation and resets the loaded content."
  (dsh-bridge-extras-tests--with-item (dsh-bridge-extras-tests--thinking-response "old")
    (let ((requests
           (dsh-bridge-extras-tests--with-requests
               (lambda (_path)
                 (cons 200 (dsh-bridge-extras-tests--thinking-response "new")))
             (dsh-bridge-inspector-refresh))))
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
      (dsh-bridge-inspector-refresh))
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
        (dsh-bridge-inspect-item)
        (dsh-bridge-inspect-item))
      (unwind-protect
          (with-current-buffer dsh-bridge-inspector-buffer-name
            (let ((old (nth 1 callbacks))
                  (new (nth 0 callbacks)))
              (funcall old (cons 200 (dsh-bridge-extras-tests--thinking-response "old")))
              (should-not (string-match-p "old" (buffer-string)))
              (funcall new (cons 200 (dsh-bridge-extras-tests--thinking-response "new")))
              (should (string-match-p "new" (buffer-string)))))
        (kill-buffer dsh-bridge-inspector-buffer-name)))))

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
        (dsh-bridge-inspect-item)))
    (kill-buffer buffer)
    (should-not (funcall callback
                         (cons 200 (dsh-bridge-extras-tests--thinking-response))))))

(ert-deftest dsh-bridge-extras-json-is-pretty-printed ()
  "Valid JSON gets a readable presentation; invalid text stays verbatim."
  (with-temp-buffer
    (dsh-bridge--inspector-insert-json "{\"b\":1,\"a\":[2]}")
    (should (string-match-p "\"b\": 1" (buffer-string)))
    (should-not (string-match-p "\\[raw\\]" (buffer-string))))
  (with-temp-buffer
    (dsh-bridge--inspector-insert-json "not JSON")
    (should (equal (buffer-string) "not JSON\n"))))

(ert-deftest dsh-bridge-extras-diff-text-uses-diff-faces ()
  "Rendered diff lines are fontified without becoming an appliable patch."
  (with-temp-buffer
    (dsh-bridge-inspector-mode)
    (let ((inhibit-read-only t))
      (dsh-bridge--inspector-insert-diff-text "-old\n+new\n context\n" nil))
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
        (dsh-bridge-inspector-enter)
        (should (equal visited "/work/f.txt"))))))

(ert-deftest dsh-bridge-extras-markdown-unavailable-returns-nil ()
  "No Markdown installation means no error and verbatim caller fallback."
  (cl-letf (((symbol-function 'require)
             (lambda (feature &optional _file noerror)
               (if (eq feature 'markdown-mode) nil
                 (or noerror (signal 'file-missing (list feature)))))))
    (should-not (dsh-bridge--inspector-fontify-markdown "**hi**"))))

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
    (let ((result (dsh-bridge--inspector-fontify-markdown "hello")))
      (should (eq (get-text-property 0 'face result) 'bold))
      (should-not (get-text-property 0 'keymap result))
      (should-not (get-text-property 0 'display result))
      (should-not (get-text-property 0 'invisibility result))
      (should-not (get-text-property 0 'read-only result)))))

(ert-deftest dsh-bridge-extras-markdown-large-text-skips-fontification ()
  "Text over the byte bound is unfontified, not truncated."
  (let ((dsh-bridge-inspector-markdown-byte-limit 4))
    (should-not (dsh-bridge--inspector-fontify-markdown "longer than four"))))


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
    (let ((selector (dsh-bridge--inspector-identity-at-point)))
      (should (equal selector
                     '(:kind thinking :in-flight-id "live-1" :ord 0)))
      (should (equal (dsh-bridge--inspector-selector-params selector)
                     '(("kind" . "thinking")
                       ("inFlightId" . "live-1")
                       ("ord" . "0"))))
      (should (equal (dsh-bridge--inspector-activity-key selector)
                     '(inflight-thinking "live-1" . 0)))
      (let ((path (dsh-bridge--inspector-item-path "s1" 3 selector)))
        (should (string-match-p "inFlightId=live-1" path))
        (should-not (string-match-p "seq=" path))))))

(ert-deftest dsh-bridge-extras-inflight-title-and-truncation ()
  "A live item is titled in progress and labels a truncated snapshot."
  (let ((live (dsh-bridge-extras-tests--inflight-response "retained text")))
    (setf (alist-get 'truncated live) t
          (alist-get 'totalBytes live) 1024)
    (with-temp-buffer
      (dsh-bridge-inspector-mode)
      (setq dsh-bridge--inspector-session "s1"
            dsh-bridge--inspector-turn 3
            dsh-bridge--inspector-selector '(:kind thinking :in-flight-id "live-1" :ord 0))
      (dsh-bridge--inspector-handle-item (cons 200 live))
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
          (dsh-bridge-inspector-mode)
          (setq dsh-bridge--inspector-session "s1"
                dsh-bridge--inspector-turn 3
                dsh-bridge--inspector-selector '(:kind thinking :in-flight-id "live-1" :ord 0)
                dsh-bridge--inspector-generation 1)
          (dsh-bridge--inspector-handle-item
           (cons 200 (dsh-bridge-extras-tests--inflight-response "first")))
          ;; No request arrives without an explicit refresh.
          (should-not dsh-bridge--inspector-inflight)
          (let ((requests
                 (dsh-bridge-extras-tests--with-requests
                     (lambda (_path)
                       (cons 200 (dsh-bridge-extras-tests--inflight-response "second")))
                   (dsh-bridge-inspector-refresh))))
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
    (dsh-bridge-inspector-mode)
    (setq dsh-bridge--inspector-session "s1"
          dsh-bridge--inspector-turn 3
          dsh-bridge--inspector-selector '(:kind thinking :in-flight-id "live-1" :ord 1)
          dsh-bridge--inspector-generation 1)
    (dsh-bridge--inspector-handle-item
     (cons 200 (dsh-bridge-extras-tests--inflight-response "live")))
    (should-not (alist-get 'seq dsh-bridge--inspector-item))
    (dsh-bridge-extras-tests--with-requests
        (lambda (_path)
          (cons 200 (dsh-bridge-extras-tests--thinking-response "committed")))
      (dsh-bridge-inspector-refresh))
    (should (equal dsh-bridge--inspector-selector '(:kind thinking :seq 4 :ord 0)))
    (let ((requests
           (dsh-bridge-extras-tests--with-requests
               (lambda (_path)
                 (cons 200 (dsh-bridge-extras-tests--thinking-response "committed")))
             (dsh-bridge-inspector-refresh))))
      (should (string-match-p "seq=4" (cadr (car requests))))
      (should-not (string-match-p "inFlightId" (cadr (car requests)))))))

(ert-deftest dsh-bridge-extras-inflight-failed-refresh-keeps-snapshot ()
  "An abandoned/failed refresh keeps the last successful live snapshot."
  (with-temp-buffer
    (dsh-bridge-inspector-mode)
    (setq dsh-bridge--inspector-session "s1"
          dsh-bridge--inspector-turn 3
          dsh-bridge--inspector-selector '(:kind thinking :in-flight-id "live-1" :ord 0)
          dsh-bridge--inspector-generation 1)
    (dsh-bridge--inspector-handle-item
     (cons 200 (dsh-bridge-extras-tests--inflight-response "kept live snapshot")))
    (dsh-bridge-extras-tests--with-requests
        (lambda (_path) (cons 409 '((error . "not visible"))))
      (dsh-bridge-inspector-refresh))
    (should (string-match-p "kept live snapshot" (buffer-string)))
    (should (string-match-p "not visible" (buffer-string)))
    (should (equal dsh-bridge--inspector-selector
                   '(:kind thinking :in-flight-id "live-1" :ord 0)))))

(ert-deftest dsh-bridge-extras-inflight-show-in-view-finds-live-line ()
  "Show-in-view reaches a transient line by its opaque identity."
  (let ((view (dsh-bridge-extras-tests--view
               "show-live" 3
               '(("live" . (inflight-thinking "live-1" . 0))))))
    (unwind-protect
        (with-temp-buffer
          (dsh-bridge-inspector-mode)
          (setq-local dsh-bridge--inspector-session "show-live"
                      dsh-bridge--inspector-turn 3
                      dsh-bridge--inspector-selector
                      '(:kind thinking :in-flight-id "live-1" :ord 0))
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (buffer &rest _) (set-buffer buffer))))
            (dsh-bridge-inspector-show-in-view)))
      (with-current-buffer view
        (should (= (line-number-at-pos) 1)))
      (kill-buffer view))))

;;; LaTeX spans in DSH-View

(defvar dsh-bridge-extras-tests--latex-support t
  "Whether the fill helper pretends the display can show SVG images.")

(defun dsh-bridge-extras-tests--latex-fill (text &optional schedule keep-cache)
  "Replace the current buffer with TEXT as one DSH-View reply segment.
Unless SCHEDULE is non-nil, suppress the render scheduler so tests that
only inspect annotation never start a request or leave a timer behind.
Unless KEEP-CACHE is non-nil, clear the renderer's queue and caches first
so one test's completed equations cannot leak into the next."
  (unless keep-cache
    (dsh-bridge-extras-tests--latex-reset))
  (let ((inhibit-read-only t))
    (erase-buffer))
  (dsh-bridge-view-mode)
  (let ((insert (lambda ()
                  (let ((inhibit-read-only t))
                    (dsh-bridge--view-insert-segment
                     (list (cons 'text text) (cons 'time 1000)
                           (cons 'step 1)))))))
    (cl-letf (((symbol-function 'dsh-bridge--latex-display-supported-p)
               (lambda () dsh-bridge-extras-tests--latex-support)))
      (if schedule
          (funcall insert)
        (cl-letf (((symbol-function 'dsh-bridge--latex-schedule)
                   #'ignore))
          (funcall insert))))))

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
                  dsh-bridge--latex-keymap))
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
                  dsh-bridge--latex-keymap))
      (should (equal (buffer-substring-no-properties (point-min)
                                                     (point-max))
                     "before \\(x\\) after\n\n")))))

(ert-deftest dsh-bridge-extras-latex-blockquote-source ()
  "Recorded TeX drops the equation's block quote markers."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill
     "> $$\n> \\begin{aligned}\n> a &= b\n> \\end{aligned}$$")
    (let* ((spans (dsh-bridge-extras-tests--latex-spans))
           (plist (nth 3 (car spans))))
      (should (= (length spans) 1))
      (should (plist-get plist :display))
      (should (equal (plist-get plist :source)
                     "$$\n> \\begin{aligned}\n> a &= b\n> \\end{aligned}$$"))
      (should (equal (plist-get plist :tex)
                     "\\begin{aligned}\na &= b\n\\end{aligned}"))))
  ;; Each line loses only its own quote depth; an extra `>' is TeX.
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "> $$\n> a\n> > b\n> $$")
    (should (equal (plist-get (nth 3 (car (dsh-bridge-extras-tests--latex-spans)))
                              :tex)
                   "a\n> b")))
  ;; Nested block quotes lose every marker of their depth.
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "> > $$\n> > x\n> > $$")
    (should (equal (plist-get (nth 3 (car (dsh-bridge-extras-tests--latex-spans)))
                              :tex)
                   "x"))))

(ert-deftest dsh-bridge-extras-latex-blockquote-inline ()
  "Inline math crossing block-quoted lines loses their markers."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "> \\(x\n> y\\)")
    (let ((plist (nth 3 (car (dsh-bridge-extras-tests--latex-spans)))))
      (should-not (plist-get plist :display))
      (should (equal (plist-get plist :source) "\\(x\n> y\\)"))
      (should (equal (plist-get plist :tex) "x\ny")))))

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
                       dsh-bridge--latex-registry))
      (should-not (gethash (plist-get (nth 3 (nth 1 spans)) :id)
                           dsh-bridge--latex-registry))
      (should (gethash (plist-get (nth 3 (nth 2 spans)) :id)
                       dsh-bridge--latex-registry))))
  ;; A source over the render cap is tagged but stays visible.  Widen the
  ;; scanner's span cap just enough to reach the closer of the over-cap
  ;; \(...\) body; the default span cap is smaller than the source-length
  ;; cap.
  (let ((dsh-bridge--latex-max-span
         (+ dsh-bridge--latex-max-chars 4)))
    (with-temp-buffer
      (dsh-bridge-extras-tests--latex-fill
       (concat "\\("
               (make-string (1+ dsh-bridge--latex-max-chars) ?x)
               "\\)"))
      (let ((spans (dsh-bridge-extras-tests--latex-spans)))
        (should (= (length spans) 1))
        (should-not (plist-get (nth 3 (car spans)) :renderable))
        (should-not (gethash (plist-get (nth 3 (car spans)) :id)
                             dsh-bridge--latex-registry))))))

(ert-deftest dsh-bridge-extras-latex-whitespace-only-not-rendered ()
  "A whitespace-only equation is tagged as a span but not requested.
DSH's web UI parses it as math; its trimmed TeX source is empty, which
the host refuses, so it keeps its source like any other source-only
span."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\( \\)")
    (let* ((spans (dsh-bridge-extras-tests--latex-spans))
           (plist (nth 3 (car spans))))
      (should (= (length spans) 1))
      (should (equal (plist-get plist :source) "\\( \\)"))
      (should (equal (plist-get plist :tex) ""))
      (should-not (plist-get plist :renderable))
      (should-not (gethash (plist-get plist :id)
                           dsh-bridge--latex-registry)))))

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

(ert-deftest dsh-bridge-extras-latex-copy-source-command ()
  "The copy command yields the full delimited span at point."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "see \\(x+1\\) here")
    (goto-char (nth 0 (car (dsh-bridge-extras-tests--latex-spans))))
    (should (eq (key-binding (kbd "C-c C-w"))
                #'dsh-bridge-latex-copy-source))
    (dsh-bridge-latex-copy-source)
    (should (equal (current-kill 0) "\\(x+1\\)"))
    ;; Point anywhere inside the span copies it too.
    (forward-char 1)
    (dsh-bridge-latex-copy-source)
    (should (equal (current-kill 0) "\\(x+1\\)")))
  (with-temp-buffer
    (insert "plain text")
    (goto-char (point-min))
    (should-error (dsh-bridge-latex-copy-source) :type 'user-error)))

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
      (should (dsh-bridge--latex-apply id "IMG"))
      (should (equal (buffer-string) text))
      (should (= (overlay-start overlay) beg))
      (should (= (overlay-end overlay) end))
      (should (equal (overlay-get overlay 'display) "IMG"))
      (should (equal (overlay-get overlay 'help-echo) "\\(x\\)"))
      (should (= (marker-position marker) (1+ beg)))
      (should (= (point) tail))
      (should-not (gethash id dsh-bridge--latex-registry))
      ;; A completed span is not applied twice.
      (should-not (dsh-bridge--latex-apply id "AGAIN"))
      (should (equal (overlay-get overlay 'display) "IMG")))))

(ert-deftest dsh-bridge-extras-latex-apply-drops-stale-spans ()
  "A rebuilt or killed buffer never receives a stale render."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
    (let ((id (plist-get (nth 3 (car (dsh-bridge-extras-tests--latex-spans)))
                         :id)))
      (let ((inhibit-read-only t))
        (erase-buffer))
      (should-not (dsh-bridge--latex-apply id "IMG"))))
  (let* ((buffer (generate-new-buffer " *latex stale*"))
         (id (with-current-buffer buffer
               (dsh-bridge-extras-tests--latex-fill "\\(y\\)")
               (plist-get
                (nth 3 (car (dsh-bridge-extras-tests--latex-spans))) :id))))
    (kill-buffer buffer)
    (should-not (dsh-bridge--latex-apply id "IMG"))))

(ert-deftest dsh-bridge-extras-latex-forget-leaves-source ()
  "Forgetting a failed span leaves its source and overlay in place."
  (with-temp-buffer
    (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (beg (nth 0 span))
           (overlay (nth 2 span))
           (id (plist-get (nth 3 span) :id)))
      (should-not (dsh-bridge--latex-forget id))
      (should (overlayp overlay))
      (should-not (overlay-get overlay 'display))
      (should (equal (buffer-substring-no-properties beg (1+ beg)) "\\"))
      (should-not (gethash id dsh-bridge--latex-registry))
      (should-not (dsh-bridge--latex-apply id "IMG")))))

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
      (should (gethash id dsh-bridge--latex-registry))
      (dsh-bridge-latex-reap)
      (should-not (overlay-buffer overlay))
      (should-not (gethash id dsh-bridge--latex-registry))
      (should (equal (buffer-string) "\\(x\\)\n\n")))))

(ert-deftest dsh-bridge-extras-latex-reap-on-kill ()
  "Killing a view buffer drops its span overlays and registry entries."
  (let* ((buffer (generate-new-buffer " *latex kill*"))
         (span (with-current-buffer buffer
                 (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
                 (car (dsh-bridge-extras-tests--latex-spans))))
         (id (plist-get (nth 3 span) :id))
         (overlay (nth 2 span)))
    (should (gethash id dsh-bridge--latex-registry))
    (kill-buffer buffer)
    (should-not (overlay-buffer overlay))
    (should-not (gethash id dsh-bridge--latex-registry))))

(ert-deftest dsh-bridge-extras-latex-reap-on-turn-change ()
  "Showing a different turn reaps the replaced turn's spans."
  (with-temp-buffer
    (dsh-bridge-view-mode)
    (dsh-bridge--view-fill
     "s1" (dsh-bridge-extras-tests--latex-turn 1 "old \\(x\\)") nil t)
    (let* ((old-span (car (dsh-bridge-extras-tests--latex-spans)))
           (old-id (plist-get (nth 3 old-span) :id))
           (old-overlay (nth 2 old-span)))
      (should (gethash old-id dsh-bridge--latex-registry))
      (dsh-bridge--view-fill
       "s1" (dsh-bridge-extras-tests--latex-turn 2 "new \\(y\\)") nil t)
      (should-not (overlay-buffer old-overlay))
      (should-not (gethash old-id dsh-bridge--latex-registry))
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
        (should-not (dsh-bridge--latex-apply first "OLD"))))))

(ert-deftest dsh-bridge-extras-latex-annotate-cleans-a-new-overlay ()
  "An error after overlay creation still deletes that overlay."
  (let ((before (hash-table-count dsh-bridge--latex-registry)))
    (with-temp-buffer
      (insert "abcdefgh")
      (cl-letf (((symbol-function 'put-text-property)
                 (lambda (&rest _) (error "boom"))))
        (should-error
         (dsh-bridge-latex-annotate
          2 3 4 5 nil)))
      (should-not (overlays-in (point-min) (point-max)))
      (should-not (text-properties-at 3))
      (should (= (hash-table-count dsh-bridge--latex-registry)
                 before)))))

(ert-deftest dsh-bridge-extras-latex-annotate-rejects-bad-spans ()
  "A bad span changes neither text nor presentation."
  (with-temp-buffer
    (insert "abcdefgh")
    (should-error
     (dsh-bridge-latex-annotate
      2 4 3 5 nil)
     :type 'dsh-bridge-latex-error)
    (should (equal (buffer-string) "abcdefgh"))
    (should-not (text-properties-at 2))
    (should-not (overlays-at 2))
    ;; An out-of-range end is rejected before anything is created.
    (should-error
     (dsh-bridge-latex-annotate 2 2 100 100 nil)
     :type 'dsh-bridge-latex-error)
    (should-not (overlays-in (point-min) (point-max)))))

(ert-deftest dsh-bridge-extras-latex-missing-companion-leaves-source ()
  "The baseline leaves the segment untagged when the companion is unavailable."
  (with-temp-buffer
    (cl-letf (((symbol-function 'require)
               (lambda (&rest _) nil)))
      (dsh-bridge-extras-tests--latex-fill "\\(x\\)"))
    (should (equal (buffer-string) "\\(x\\)\n\n"))
    (should-not (dsh-bridge-extras-tests--latex-spans))))

(ert-deftest dsh-bridge-extras-latex-load-error-propagates ()
  "A companion that fails to load signals; only absence is tolerated."
  (let ((real-require (symbol-function 'require)))
    (with-temp-buffer
      (cl-letf (((symbol-function 'require)
                 (lambda (feature &optional file noerror)
                   (if (eq feature 'dsh-bridge-extras)
                       (error "dsh-bridge-extras failed to load")
                     (funcall real-require feature file noerror)))))
        (should-error (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
                      :type 'error)))))

(ert-deftest dsh-bridge-extras-latex-render-failure-keeps-source ()
  "A failure to queue a render leaves the span tagged as source."
  (with-temp-buffer
    (cl-letf (((symbol-function 'dsh-bridge--latex-enqueue)
               (lambda (&rest _) (error "enqueue boom"))))
      (dsh-bridge-extras-tests--latex-fill "\\(x\\)"))
    (should (equal (buffer-string) "\\(x\\)\n\n"))
    (let ((span (car (dsh-bridge-extras-tests--latex-spans))))
      (should span)
      (should (equal (plist-get (nth 3 span) :tex) "x")))))

(ert-deftest dsh-bridge-extras-latex-disabled-keeps-source ()
  "With the option off, no span is tagged."
  (let ((dsh-bridge-view-latex nil))
    (with-temp-buffer
      (dsh-bridge-extras-tests--latex-fill "$$x$$")
      (should (equal (buffer-string) "$$x$$\n\n"))
      (should-not (dsh-bridge-extras-tests--latex-spans)))))

(provide 'dsh-bridge-extras-tests)


;;; LaTeX rendering queue

(defun dsh-bridge-extras-tests--latex-reset ()
  "Reset the render queue, in-flight batch, warnings, and cache."
  (when (timerp dsh-bridge--latex-timer)
    (cancel-timer dsh-bridge--latex-timer))
  (setq dsh-bridge--latex-queue nil
        dsh-bridge--latex-queue-bytes 0
        dsh-bridge--latex-timer nil
        dsh-bridge--latex-inflight nil
        dsh-bridge--latex-warned nil
        dsh-bridge--latex-cache-bytes-used 0
        dsh-bridge--latex-image-cache-bytes-used 0)
  (clrhash dsh-bridge--latex-cache)
  (clrhash dsh-bridge--latex-image-cache))

(defun dsh-bridge-extras-tests--latex-response (request-ids &optional svg)
  "Maybe build the JSON body for a successful reply to REQUEST-IDS."
  (json-encode
   `((items . ,(mapcar
                (lambda (id)
                  `((id . ,id) (ok . t)
                    (svg . ,(or svg "<svg/>"))
                    (viewBox . (0 0 10 10))))
                request-ids)))))

(defun dsh-bridge-extras-tests--latex-ids (payload)
  "Return the request IDs in PAYLOAD."
  (mapcar (lambda (item) (alist-get 'id item)) (alist-get 'items payload)))

(ert-deftest dsh-bridge-extras-latex-queue-debounces-and-dedups ()
  "A batch is debounced, one item per equation, and fanned out to spans."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((scheduled nil) (posts nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (delay _repeat function)
                 (setq scheduled (cons delay function))
                 (timer-create)))
              ((symbol-function 'dsh-bridge--latex-post)
               (lambda (payload _timeout callback)
                 (push (cons payload callback) posts))))
      (with-temp-buffer
        (dsh-bridge-extras-tests--latex-fill
         "a \\(x\\) b \\(x\\) c \\(y\\)" t)
        (should (= (length dsh-bridge--latex-queue) 3))
        (should (= (car scheduled) dsh-bridge--latex-batch-delay))
        (should (functionp (cdr scheduled)))
        (dsh-bridge--latex-flush)
        (should (= (length posts) 1))
        (let* ((payload (car (car posts)))
               (callback (cdr (car posts)))
               (items (alist-get 'items payload))
               (map (nth 4 dsh-bridge--latex-inflight)))
          (should (= (length items) 2))
          (should (equal (mapcar (lambda (item) (alist-get 'tex item)) items)
                         '("x" "y")))
          (let* ((rid (alist-get 'id (car items)))
                 (ids (cdr (cdr (assq rid map)))))
            (should (= (length ids) 2)))
          (funcall callback 200
                   (dsh-bridge-extras-tests--latex-response
                    (dsh-bridge-extras-tests--latex-ids payload)))
          (should-not dsh-bridge--latex-inflight)
          (should (equal (plist-get (dsh-bridge--latex-cached "x" nil)
                                    :svg)
                         "<svg/>"))
          (should (dsh-bridge--latex-cached "y" nil)))))))

(ert-deftest dsh-bridge-extras-latex-one-batch-in-flight ()
  "New work waits for the batch on the wire, then schedules itself."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((scheduled nil) (posts nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_delay _repeat function)
                 (setq scheduled function)
                 (timer-create)))
              ((symbol-function 'dsh-bridge--latex-post)
               (lambda (payload _timeout callback)
                 (push (cons payload callback) posts))))
      (with-temp-buffer
        (dsh-bridge-extras-tests--latex-fill "\\(x\\)" t)
        (dsh-bridge--latex-flush)
        (should (= (length posts) 1))
        (setq scheduled nil)
        ;; Keep the second span alive while the first batch settles: a
        ;; killed buffer would (correctly) prune its queued equation.
        (with-temp-buffer
          (dsh-bridge-extras-tests--latex-fill "\\(y\\)" t t)
          (should-not scheduled)
          (should (= (length dsh-bridge--latex-queue) 1))
          (funcall (cdr (car posts)) 200
                   (dsh-bridge-extras-tests--latex-response
                    (dsh-bridge-extras-tests--latex-ids (car (car posts)))))
          (should (functionp scheduled))
          (funcall scheduled)
          (should (= (length posts) 2)))))))

(ert-deftest dsh-bridge-extras-latex-queue-caps ()
  "The pending count and byte caps keep surplus equations as source."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((warnings nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (let ((dsh-bridge--latex-max-pending 2))
        (dsh-bridge--latex-enqueue "a" nil 1)
        (dsh-bridge--latex-enqueue "b" nil 2)
        (dsh-bridge--latex-enqueue "c" nil 3)
        (should (= (length dsh-bridge--latex-queue) 2))
        (should (= (length warnings) 1)))
      (dsh-bridge-extras-tests--latex-reset)
      (let ((dsh-bridge--latex-max-pending-bytes 3))
        (dsh-bridge--latex-enqueue "aa" nil 1)
        (dsh-bridge--latex-enqueue "bb" nil 2)
        (should (= (length dsh-bridge--latex-queue) 1))
        (should (= dsh-bridge--latex-queue-bytes 2))))))

(ert-deftest dsh-bridge-extras-latex-settle-caches-and-ignores-noise ()
  "Only requested, well-formed successes are cached; junk is ignored."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((warnings nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (setq dsh-bridge--latex-inflight
            (list 7 (float-time) 1 nil
                  (list (cons 10 (cons (cons "x" nil) (list 1 3))))))
      (dsh-bridge--latex-settle
       7 200
       (json-encode
        '((items . (((id . 10) (ok . t) (svg . "<svg/>") (viewBox . (0 0 1 1)))
                    ((id . 10) (ok . t) (svg . "<svg/>") (viewBox . (0 0 1 1)))
                    ((id . 99) (ok . t) (svg . "<svg/>") (viewBox . (0 0 1 1))))))))
      (should (dsh-bridge--latex-cached "x" nil))
      (should-not (dsh-bridge--latex-cached "y" nil))
      ;; A requested ID missing from the reply is left source-only.
      (dsh-bridge-extras-tests--latex-reset)
      (setq dsh-bridge--latex-inflight
            (list 9 (float-time) 1 nil
                  (list (cons 10 (cons (cons "z" nil) (list 1))))))
      (dsh-bridge--latex-settle
       9 200
       (json-encode '((items . (((id . 99) (ok . t) (svg . "<svg/>")
                                 (viewBox . (0 0 1 1))))))))
      (should-not (dsh-bridge--latex-cached "z" nil))
      (should-not warnings)
      (should-not dsh-bridge--latex-inflight))))

(ert-deftest dsh-bridge-extras-latex-payload-uses-json-booleans ()
  "Inline and display math reach the host as JSON booleans."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((posts nil))
    (cl-letf (((symbol-function 'dsh-bridge--latex-post)
               (lambda (payload _timeout _callback) (push payload posts)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (with-temp-buffer
        (dsh-bridge-extras-tests--latex-fill "\\(x\\) and\n\\[y\\]")
        (dsh-bridge--latex-flush)
        (should (= (length posts) 1))
        (let ((encoded (json-encode (car posts))))
          (should (string-match-p "\"display\":false" encoded))
          (should (string-match-p "\"display\":true" encoded)))))))

(ert-deftest dsh-bridge-extras-latex-cache-skips-request ()
  "A cached equation is not requested again after a rebuild."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((posts 0))
    (cl-letf (((symbol-function 'dsh-bridge--latex-post)
               (lambda (&rest _) (cl-incf posts)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (dsh-bridge--latex-cache-put (cons "x" nil) "<svg/>" '(0 0 1 1))
      (with-temp-buffer
        (dsh-bridge-extras-tests--latex-fill "\\(x\\)" nil t)
        (dsh-bridge--latex-flush)
        (should (= posts 0))
        (should-not dsh-bridge--latex-queue)))))

(ert-deftest dsh-bridge-extras-latex-settle-rejects-bad-bodies ()
  "A malformed or ill-typed body warns once and caches nothing."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((warnings nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (dolist (body '("{not json"
                      "{\"items\": [{\"id\": 10, \"ok\": true}]}"
                      "{\"items\": [{\"id\": \"ten\", \"ok\": true}]}"))
        (setq dsh-bridge--latex-inflight
              (list 8 (float-time) 1 nil
                    (list (cons 10 (cons (cons "x" nil) (list 1))))))
        (dsh-bridge--latex-settle 8 200 body)
        (should-not dsh-bridge--latex-inflight)
        (should-not (plist-get (dsh-bridge--latex-cached "x" nil) :svg)))
      (should (= (length warnings) 1)))))

(ert-deftest dsh-bridge-extras-latex-settle-ignores-duplicate-ids ()
  "A repeated result ID is processed once; later occurrences are ignored."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((warnings nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (setq dsh-bridge--latex-inflight
            (list 11 (float-time) 1 nil
                  (list (cons 1 (cons (cons "x" nil) (list 1))))))
      (dsh-bridge--latex-settle
       11 200
       (json-encode
        '((items . (((id . 1) (ok . t) (svg . "<first/>") (viewBox . (0 0 1 1)))
                    ((id . 1) (ok . t) (svg . "<second/>") (viewBox . (0 0 1 1))))))))
      (should (equal (plist-get (dsh-bridge--latex-cached "x" nil) :svg)
                     "<first/>"))
      (should-not warnings))))

(ert-deftest dsh-bridge-extras-latex-settle-rejects-oversized-results ()
  "A reply over the body cap, or an SVG over the item cap, is refused."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((warnings nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      ;; The body bound is checked before any JSON parsing.
      (setq dsh-bridge--latex-inflight
            (list 12 (float-time) 1 nil
                  (list (cons 1 (cons (cons "huge" nil) (list 1))))))
      (dsh-bridge--latex-settle
       12 200
       (make-string (1+ dsh-bridge--latex-max-response-bytes) ?x))
      (should-not (dsh-bridge--latex-cached "huge" nil))
      (should (= (length warnings) 1)))
    (dsh-bridge-extras-tests--latex-reset)
    (setq warnings nil)
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (setq dsh-bridge--latex-inflight
            (list 13 (float-time) 1 nil
                  (list (cons 1 (cons (cons "big" nil) (list 1))))))
      (dsh-bridge--latex-settle
       13 200
       (json-encode
        `((items . (((id . 1) (ok . t)
                     (svg . ,(make-string
                              (1+ dsh-bridge--latex-max-svg-bytes) ?x))
                     (viewBox . (0 0 1 1))))))))
      (should-not (dsh-bridge--latex-cached "big" nil))
      (should (= (length warnings) 1)))))

(ert-deftest dsh-bridge-extras-latex-post-settles-once ()
  "A timeout cancels the URL process and a late reply is ignored."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((settles nil) (timeout-fn nil) (url-callback nil)
        (process (make-pipe-process :name "latex-test" :noquery t))
        (buffer (generate-new-buffer " *latex-response*")))
    (unwind-protect
        (cl-letf (((symbol-function 'url-retrieve)
                   (lambda (_url callback &rest _)
                     (setq url-callback callback)
                     process))
                  ((symbol-function 'run-at-time)
                   (lambda (_delay _repeat function)
                     (setq timeout-fn function)
                     (timer-create))))
          (dsh-bridge--latex-post
           '((items . nil)) 8
           (lambda (status body) (push (cons status body) settles)))
          (should-not settles)
          (funcall timeout-fn)
          (should (equal settles '((nil))))
          (should-not (process-live-p process))
          (with-current-buffer buffer
            (setq-local url-http-response-status 200)
            (insert "HTTP/1.1 200 OK\r\n\r\n{\"items\":[]}")
            (funcall url-callback nil))
          (should (equal settles '((nil)))))
      (when (process-live-p process) (delete-process process))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest dsh-bridge-extras-latex-post-does-not-mark-404-unreachable ()
  "A missing math route is not the whole bridge being unreachable."
  (dsh-bridge-extras-tests--latex-reset)
  (dolist (case '((404 . 0) (401 . 1)))
    (let ((status (car case))
          (expected (cdr case))
          (noted 0)
          (settles nil)
          (url-callback nil)
          (buffer (generate-new-buffer " *latex-response*")))
      (unwind-protect
          (cl-letf (((symbol-function 'url-retrieve)
                     (lambda (_url callback &rest _)
                       (setq url-callback callback)
                       'fake-process))
                    ((symbol-function 'run-at-time)
                     (lambda (&rest _) (timer-create)))
                    ((symbol-function 'dsh-bridge--note-request-failure)
                     (lambda () (cl-incf noted))))
            (dsh-bridge--latex-post
             '((items . nil)) 8
             (lambda (s _body) (push s settles)))
            (with-current-buffer buffer
              (setq-local url-http-response-status status)
              (insert (format "HTTP/1.1 %s X\r\n\r\n{\"error\":\"no\"}" status))
              (funcall url-callback nil))
            (should (= noted expected))
            (should (equal settles (list status))))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest dsh-bridge-extras-latex-429-retries-are-bounded ()
  "A 429 retries a bounded number of times, then leaves source."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((retry-fn nil) (posts 0) (warnings nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_delay _repeat function)
                 (setq retry-fn function)
                 (timer-create)))
              ((symbol-function 'dsh-bridge--latex-post)
               (lambda (&rest _) (cl-incf posts)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore)
              ((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings))))
      (setq dsh-bridge--latex-inflight (list 1 (float-time) 1 nil nil))
      (dsh-bridge--latex-settle 1 429 nil)
      (should (= (nth 2 dsh-bridge--latex-inflight) 2))
      (funcall retry-fn)
      (should (= posts 1))
      (dsh-bridge--latex-settle 1 429 nil)
      (funcall retry-fn)
      (should (= posts 2))
      (dsh-bridge--latex-settle 1 429 nil)
      (should-not dsh-bridge--latex-inflight)
      (should (= (length warnings) 1))
      ;; A batch whose deadline has already passed is not retried.
      (dsh-bridge-extras-tests--latex-reset)
      (setq warnings nil)
      (let ((dsh-bridge-latex-timeout 0.1))
        (setq dsh-bridge--latex-inflight
              (list 2 (- (float-time) 1) 1 nil nil))
        (dsh-bridge--latex-settle 2 429 nil)
        ;; The deadline is checked when the backoff timer fires.
        (funcall retry-fn)
        (should-not dsh-bridge--latex-inflight)
        (should (= (length warnings) 1))
        (should (= posts 2))))))

(ert-deftest dsh-bridge-extras-latex-warns-once ()
  "Repeated rendering problems produce one warning per session."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((warnings nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings))))
      (dsh-bridge--latex-warn-once "first")
      (dsh-bridge--latex-warn-once "second")
      (should (= (length warnings) 1)))))

(ert-deftest dsh-bridge-extras-latex-cache-evicts ()
  "The cache honors its count and byte bounds and evicts the oldest."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((dsh-bridge-latex-cache-size 2)
        (dsh-bridge-latex-cache-bytes 1000))
    (dsh-bridge--latex-cache-put (cons "a" nil) "<a/>" '(0 0 1 1))
    (dsh-bridge--latex-cache-put (cons "b" nil) "<b/>" '(0 0 1 1))
    (dsh-bridge--latex-cache-put (cons "c" nil) "<c/>" '(0 0 1 1))
    (should (= (hash-table-count dsh-bridge--latex-cache) 2))
    (should-not (dsh-bridge--latex-cached "a" nil))
    (should (dsh-bridge--latex-cached "c" nil)))
  (dsh-bridge-extras-tests--latex-reset)
  (let ((dsh-bridge-latex-cache-bytes 5))
    (dsh-bridge--latex-cache-put (cons "big" nil) "<big/>" '(0 0 1 1))
    (should-not (dsh-bridge--latex-cached "big" nil))
    (should (= dsh-bridge--latex-cache-bytes-used 0))))

(ert-deftest dsh-bridge-extras-latex-rebuild-prunes-pending ()
  "Killing a view drops its queued equations instead of sending them."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((buffer (generate-new-buffer " *latex prune*")))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (dsh-bridge-extras-tests--latex-fill "a \\(x\\) b \\(y\\)")
            (should (= (length dsh-bridge--latex-queue) 2)))
          (kill-buffer buffer)
          (should-not dsh-bridge--latex-queue)
          (should (= dsh-bridge--latex-queue-bytes 0)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest dsh-bridge-extras-latex-batch-is-capped ()
  "Only one host batch is sent at a time; the rest stays queued."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((posts nil) (texts nil))
    (dotimes (index 51)
      (push (format "\\(x_{%d}\\)" index) texts))
    (cl-letf (((symbol-function 'dsh-bridge--latex-post)
               (lambda (payload _timeout callback)
                 (push (cons payload callback) posts)))
              ((symbol-function 'dsh-bridge--latex-schedule) #'ignore))
      (with-temp-buffer
        (dsh-bridge-extras-tests--latex-fill
         (mapconcat #'identity (nreverse texts) " "))
        (should (= (length dsh-bridge--latex-queue) 51))
        (dsh-bridge--latex-flush)
        (should (= (length posts) 1))
        (should (= (length (alist-get 'items (car (car posts)))) 50))
        (should (= (length dsh-bridge--latex-queue) 1))))))

(defconst dsh-bridge-extras-tests--latex-svg
  (concat "<svg xmlns=\"http://www.w3.org/2000/svg\""
          " viewBox=\"0 -10 1000 100\">"
          "<g fill=\"currentColor\"><path d=\"M0 0\"/></g></svg>")
  "A small sanitized SVG used by the image tests.")

(defun dsh-bridge-extras-tests--latex-svg-with (inner &optional attributes)
  "Wrap INNER in a root SVG with ATTRIBUTES."
  (format (concat "<svg xmlns=\"http://www.w3.org/2000/svg\""
                  " viewBox=\"0 -10 1000 100\"%s>%s</svg>")
          (or attributes "") inner))

(ert-deftest dsh-bridge-extras-latex-image-size-and-ascent ()
  "Sizing rounds to whole pixels; ascent is inline geometry or centre."
  (should (equal (dsh-bridge--latex-image-size
                  '(0 -833.9 3845.1 915.9) 16)
                 (cons 62 15)))
  (should-not (dsh-bridge--latex-image-size '(0 0 0 10) 16))
  (should-not (dsh-bridge--latex-image-size '(0 0 10 10) 0))
  (should-not (dsh-bridge--latex-image-size
               '(0 0 1000000 10) 16))
  (should (= (dsh-bridge--latex-image-ascent '(0 -10 1000 100) nil) 10))
  (should (eq (dsh-bridge--latex-image-ascent '(0 -10 1000 100) t)
              'center))
  (should (= (dsh-bridge--latex-image-ascent '(0 -30 1000 20) nil) 100))
  (should (= (dsh-bridge--latex-image-ascent '(0 10 1000 20) nil) 0)))

(ert-deftest dsh-bridge-extras-latex-svg-validation ()
  "The client rejects markup outside the sanitized SVG vocabulary."
  (let ((valid dsh-bridge-extras-tests--latex-svg))
    (should (dsh-bridge--latex-svg-valid-p valid))
    (should (dsh-bridge--latex-svg-valid-p
             (dsh-bridge-extras-tests--latex-svg-with
              "<text>url(x) javascript: nope</text>")))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (concat "<!DOCTYPE svg>" valid)))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (concat "<?xml-stylesheet href=\"x\"?>" valid)))
    (should (dsh-bridge--latex-svg-valid-p
             (dsh-bridge-extras-tests--latex-svg-with
              (concat "<g><svg width=\"278\" height=\"1200\" x=\"27.5\""
                      " y=\"-350\" viewBox=\"0 -148.6 278 1200\">"
                      "<path d=\"M0 0\"/></svg></g>"))))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (dsh-bridge-extras-tests--latex-svg-with
                  "<svg width=\"1\" height=\"1\" viewBox=\"0 0 1 1\" onload=\"x\"><path d=\"M0 0\"/></svg>")))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (dsh-bridge-extras-tests--latex-svg-with "<script>x</script>")))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (dsh-bridge-extras-tests--latex-svg-with
                  "<path d=\"M0 0\" onload=\"x\"/>")))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (dsh-bridge-extras-tests--latex-svg-with
                  "<g style=\"fill:red\"/>")))
    (should-not (dsh-bridge--latex-svg-valid-p
                 (dsh-bridge-extras-tests--latex-svg-with
                  "<use xlink:href=\"http://example.invalid/x\"/>"
                  " xmlns:xlink=\"http://www.w3.org/1999/xlink\"")))
    (should-not (dsh-bridge--latex-svg-valid-p
                 "<svg xmlns=\"http://www.w3.org/2000/svg\"><g/></svg>"))
    (should-not (dsh-bridge--latex-svg-valid-p
                 "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 0 10\"><g/></svg>"))
    (when (fboundp 'libxml-parse-xml-region)
      (should-not (dsh-bridge--latex-svg-valid-p
                   (dsh-bridge-extras-tests--latex-svg-with
                    "<g><path d=\"M0 0\"/></svg>"))))))

(ert-deftest dsh-bridge-extras-latex-prepares-svg ()
  "Preparation sets the root size and recolours currentColor only."
  (let ((prepared
         (dsh-bridge--latex-prepare-svg
          (dsh-bridge-extras-tests--latex-svg-with
           "<path d=\"M0 0\" fill=\"red\"/><rect fill=\"currentColor\"/>")
          32 4 "#123456")))
    (should (string-match-p "width=\"32\"" prepared))
    (should (string-match-p "height=\"4\"" prepared))
    (should (string-match-p "fill=\"#123456\"" prepared))
    (should (string-match-p "fill=\"red\"" prepared))
    (should-not (string-match-p "fill=\"currentColor\"" prepared))
    (let ((literal
           (dsh-bridge--latex-prepare-svg
            (dsh-bridge-extras-tests--latex-svg-with
             "<text>currentColor</text>")
            8 2 "black")))
      (should (string-match-p ">currentColor<" literal)))
    (let ((resized
           (dsh-bridge--latex-prepare-svg
            (dsh-bridge-extras-tests--latex-svg-with "" " width=\"100\" height=\"200\"")
            7 9 "black")))
      (should (string-match-p "width=\"7\"" resized))
      (should (string-match-p "height=\"9\"" resized))
      (should-not (string-match-p "width=\"100\"" resized)))))

(ert-deftest dsh-bridge-extras-latex-creates-image ()
  "A valid SVG becomes one SVG image with size and ascent."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
             (lambda (_buffer) 16))
            ((symbol-function 'dsh-bridge--latex-foreground)
             (lambda (_buffer) "black")))
    (with-temp-buffer
      (let ((inline (dsh-bridge--latex-create-image
                     dsh-bridge-extras-tests--latex-svg
                     '(0 -10 1000 100) nil (current-buffer)))
            (display (dsh-bridge--latex-create-image
                      dsh-bridge-extras-tests--latex-svg
                      '(0 -10 1000 100) t (current-buffer))))
        (should (imagep inline))
        (should (eq (image-property inline :type) 'svg))
        (should (= (image-property inline :ascent) 10))
        (should (eq (image-property display :ascent) 'center))
        (should (string-match-p "width=\"16\""
                                (image-property inline :data)))
        (should (string-match-p "height=\"2\""
                                (image-property inline :data)))))))

(ert-deftest dsh-bridge-extras-latex-applies-cached-image ()
  "A span whose equation is already cached is completed by annotation."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (dsh-bridge--latex-cache-put
   (cons "x" nil) dsh-bridge-extras-tests--latex-svg '(0 -10 1000 100))
  (with-temp-buffer
    (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
               (lambda (_buffer) 16))
              ((symbol-function 'dsh-bridge--latex-foreground)
               (lambda (_buffer) "black")))
      (dsh-bridge-extras-tests--latex-fill "a \\(x\\) b" nil t))
    (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
           (overlay (nth 2 span))
           (id (plist-get (nth 3 span) :id)))
      (should (imagep (overlay-get overlay 'display)))
      (should-not (gethash id dsh-bridge--latex-registry))
      (should (equal (buffer-substring-no-properties (point-min) (point-max))
                     "a \\(x\\) b\n\n")))))

(ert-deftest dsh-bridge-extras-latex-completion-applies-image ()
  "A successful render completes its live span without touching the text."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (let ((posts nil))
    (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
               (lambda (_buffer) 16))
              ((symbol-function 'dsh-bridge--latex-foreground)
               (lambda (_buffer) "black"))
              ((symbol-function 'dsh-bridge--latex-display-supported-p)
               (lambda () t))
              ((symbol-function 'dsh-bridge--latex-post)
               (lambda (payload _timeout callback)
                 (push (cons payload callback) posts))))
      (with-temp-buffer
        (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
        (dsh-bridge--latex-flush)
        (should (= (length posts) 1))
        (let* ((payload (car (car posts)))
               (callback (cdr (car posts)))
               (request-id (alist-get
                            'id (car (alist-get 'items payload)))))
          (funcall callback
                   200
                   (json-encode
                    `((items . (((id . ,request-id) (ok . t)
                                 (svg . ,dsh-bridge-extras-tests--latex-svg)
                                 (viewBox . (0 -10 1000 100))))))))
          (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
                 (overlay (nth 2 span))
                 (id (plist-get (nth 3 span) :id)))
            (should (imagep (overlay-get overlay 'display)))
            (should-not (gethash id dsh-bridge--latex-registry))))))))

(ert-deftest dsh-bridge-extras-latex-stale-result-keeps-no-image ()
  "A reply for a killed view caches but attaches nothing."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (let ((posts nil)
        (buffer (generate-new-buffer " *latex stale*")))
    (unwind-protect
        (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
                   (lambda (_buffer) 16))
                  ((symbol-function 'dsh-bridge--latex-foreground)
                   (lambda (_buffer) "black"))
                  ((symbol-function 'dsh-bridge--latex-post)
                   (lambda (payload _timeout callback)
                     (push (cons payload callback) posts))))
          (with-current-buffer buffer
            (dsh-bridge-extras-tests--latex-fill "\\(x\\)" nil t))
          (dsh-bridge--latex-flush)
          (let* ((payload (car (car posts)))
                 (callback (cdr (car posts)))
                 (request-id (alist-get
                              'id (car (alist-get 'items payload)))))
            (kill-buffer buffer)
            (funcall callback
                     200
                     (json-encode
                      `((items . (((id . ,request-id) (ok . t)
                                   (svg . ,dsh-bridge-extras-tests--latex-svg)
                                   (viewBox . (0 -10 1000 100))))))))
            (should (plist-get (dsh-bridge--latex-cached "x" nil)
                               :svg))
            (should (= (hash-table-count dsh-bridge--latex-registry)
                       0))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest dsh-bridge-extras-latex-image-cache-tracks-face ()
  "Changing font size or colour produces a new image spec."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (let ((em 16) (foreground "black"))
    (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
               (lambda (_buffer) em))
              ((symbol-function 'dsh-bridge--latex-foreground)
               (lambda (_buffer) foreground)))
      (dsh-bridge--latex-cache-put
       (cons "x" nil) dsh-bridge-extras-tests--latex-svg '(0 -10 1000 100))
      (with-temp-buffer
        (let ((first (dsh-bridge--latex-image-for
                      "x" nil (current-buffer))))
          (setq foreground "white")
          (let ((second (dsh-bridge--latex-image-for
                         "x" nil (current-buffer))))
            (should (imagep first))
            (should-not (eq first second))
            (should (string-match-p "fill=\"black\""
                                    (image-property first :data)))
            (should (string-match-p "fill=\"white\""
                                    (image-property second :data))))
          (setq foreground "black" em 24)
          (should-not (eq (dsh-bridge--latex-image-for
                           "x" nil (current-buffer))
                          first)))))))

(ert-deftest dsh-bridge-extras-latex-image-cache-hit-returns-image ()
  "A repeated lookup returns the image, not its bookkeeping plist."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
             (lambda (_buffer) 16))
            ((symbol-function 'dsh-bridge--latex-foreground)
             (lambda (_buffer) "black")))
    (dsh-bridge--latex-cache-put
     (cons "x" nil) dsh-bridge-extras-tests--latex-svg '(0 -10 1000 100))
    (with-temp-buffer
      (let ((first (dsh-bridge--latex-image-for
                    "x" nil (current-buffer)))
            (second (dsh-bridge--latex-image-for
                     "x" nil (current-buffer))))
        (should (imagep first))
        (should (imagep second))
        (should (eq first second))))))

(ert-deftest dsh-bridge-extras-latex-scale-sizes-image ()
  "The user scale is applied once, in the rewritten root size."
  (skip-unless (image-type-available-p 'svg))
  (dsh-bridge-extras-tests--latex-reset)
  (let ((dsh-bridge-latex-scale 2.0))
    (cl-letf (((symbol-function 'dsh-bridge--latex-em-px)
               (lambda (_buffer) 16))
              ((symbol-function 'dsh-bridge--latex-foreground)
               (lambda (_buffer) "black")))
      (dsh-bridge--latex-cache-put
       (cons "x" nil) dsh-bridge-extras-tests--latex-svg '(0 -10 1000 100))
      (with-temp-buffer
        (let ((image (dsh-bridge--latex-image-for
                      "x" nil (current-buffer))))
          (should (imagep image))
          (should (string-match-p "width=\"32\""
                                  (image-property image :data)))
          (should (string-match-p "height=\"3\""
                                  (image-property image :data))))))))

(ert-deftest dsh-bridge-extras-latex-image-cache-evicts ()
  "The image cache honours its count and byte bounds."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((dsh-bridge-latex-cache-size 1)
        (dsh-bridge-latex-cache-bytes (* 1024 1024)))
    (dsh-bridge--latex-image-cache-put
     (list "a" nil 16 "black") 'a 10 10)
    (dsh-bridge--latex-image-cache-put
     (list "b" nil 16 "black") 'b 10 10)
    (should (= (hash-table-count dsh-bridge--latex-image-cache) 1))
    (should-not (gethash (list "a" nil 16 "black")
                         dsh-bridge--latex-image-cache))
    (should (eq (plist-get (gethash (list "b" nil 16 "black")
                                    dsh-bridge--latex-image-cache)
                           :image)
                'b)))
  (dsh-bridge-extras-tests--latex-reset)
  (let ((dsh-bridge-latex-cache-bytes 100))
    (dsh-bridge--latex-image-cache-put
     (list "a" nil 16 "black") 'a 10 10)
    (should (= (hash-table-count dsh-bridge--latex-image-cache) 0))))

(ert-deftest dsh-bridge-extras-latex-clear-cache-clears-images ()
  "The clear command drops both raw renders and image specs."
  (dsh-bridge-extras-tests--latex-reset)
  (dsh-bridge--latex-cache-put
   (cons "x" nil) dsh-bridge-extras-tests--latex-svg '(0 -10 1000 100))
  (dsh-bridge--latex-image-cache-put
   (list "x" nil 16 "black") 'image 10 10)
  (cl-letf (((symbol-function 'message) #'ignore))
    (dsh-bridge-latex-clear-cache))
  (should (= (hash-table-count dsh-bridge--latex-cache) 0))
  (should (= (hash-table-count dsh-bridge--latex-image-cache) 0))
  (should (= dsh-bridge--latex-image-cache-bytes-used 0)))

(ert-deftest dsh-bridge-extras-latex-foreground-uses-remapping ()
  "A default-face remapping wins over the frame default."
  (with-temp-buffer
    (let ((face-remapping-alist '((default :foreground "red"))))
      (should (equal (dsh-bridge--latex-foreground (current-buffer))
                     "red")))
    (let ((face-remapping-alist '((default (:foreground "blue")))))
      (should (equal (dsh-bridge--latex-foreground (current-buffer))
                     "blue")))
    (let ((face-remapping-alist nil))
      (should (stringp (dsh-bridge--latex-foreground (current-buffer)))))))

(ert-deftest dsh-bridge-extras-latex-unsupported-display-keeps-source ()
  "Without image display the span is tagged but never requested."
  (dsh-bridge-extras-tests--latex-reset)
  (let ((dsh-bridge-extras-tests--latex-support nil))
    (with-temp-buffer
      (dsh-bridge-extras-tests--latex-fill "\\(x\\)")
      (should-not dsh-bridge--latex-queue)
      (let* ((span (car (dsh-bridge-extras-tests--latex-spans)))
             (overlay (nth 2 span))
             (id (plist-get (nth 3 span) :id)))
        (should-not (overlay-get overlay 'display))
        (should (gethash id dsh-bridge--latex-registry))))))

;;; dsh-bridge-extras-tests.el ends here
