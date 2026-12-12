;;; dsh-bridge-extras.el --- Optional DSH-Bridge features  -*- lexical-binding: t; -*-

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

;;; Commentary:

;; This is an optional companion library to `dsh-bridge', bundled with
;; the `dsh-bridge' package.  It is lazily loaded when the following
;; auxiliary features are needed:
;;
;; - DSH-Inspector: in the DSH-View buffer, pressing RET on a thinking
;;   segment or tool-call opens up a DSH-Inspector buffer that shows
;;   the internal contents of that activity.
;;
;; - LaTeX annotation: when LaTeX equations are detected in the
;;   DSH-View buffer, the equations are rendered as SVG.

;;; Code:

(require 'dsh-bridge)
(require 'json)
(require 'url-util)
(require 'button)
(require 'subr-x)

(declare-function markdown-mode "markdown-mode")
(declare-function gfm-mode "markdown-mode")
(declare-function font-lock-ensure "font-lock" (&optional beg end))

(defgroup dsh-bridge-extras nil
  "Extra features for the DSH-Emacs bridge."
  :group 'dsh-bridge)

(defcustom dsh-bridge-inspector-buffer-name "*DSH Inspector*"
  "Name of the buffer for viewing DSH thinking and tool-call activity."
  :type 'string
  :group 'dsh-bridge-extras)

(defcustom dsh-bridge-inspector-markdown-byte-limit 65536
  "Maximum UTF-8 bytes of reasoning text to fontify as Markdown.
Above this bound the text is displayed verbatim, without Markdown
fontification, rather than being truncated or dropped."
  :type 'natnum
  :group 'dsh-bridge-extras)

(defcustom dsh-bridge-inspector-markdown-line-limit 2000
  "Maximum lines of reasoning text to fontify as Markdown."
  :type 'natnum
  :group 'dsh-bridge-extras)

(defcustom dsh-bridge-latex-timeout 8
  "Seconds one LaTeX render batch may take, including retries.
The host's worker deadline is shorter, so a host timeout is normally
reported before this client deadline expires."
  :type 'number
  :group 'dsh-bridge-extras)

(defcustom dsh-bridge-latex-cache-size 512
  "Maximum rendered LaTeX results kept in memory, by count."
  :type 'natnum
  :group 'dsh-bridge-extras)

(defcustom dsh-bridge-latex-cache-bytes (* 16 1024 1024)
  "Maximum bytes of rendered LaTeX SVG kept in memory."
  :type 'natnum
  :group 'dsh-bridge-extras)

(defcustom dsh-bridge-latex-scale 1.0
  "Scale factor applied to rendered LaTeX images.
`g' in DSH-View rebuilds the images after a change; a change is not
applied to images already on screen until then."
  :type 'number
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-heading-face
  '((t :inherit font-lock-keyword-face))
  "Face for the inspector's title line."
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-section-face
  '((t :inherit font-lock-function-name-face))
  "Face for an item subsection heading."
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-file-face
  '((t :inherit link))
  "Face for a file path in the inspector."
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-note-face
  '((t :inherit shadow))
  "Face for inspector metadata and notices."
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-code-face
  '((t :inherit font-lock-string-face))
  "Face for pretty-printed JSON in the inspector."
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-error-face
  '((t :inherit error))
  "Face for failed tool results and inspector errors."
  :group 'dsh-bridge-extras)

(defface dsh-bridge-inspector-pending-face
  '((t :inherit warning))
  "Face for an unsettled tool call."
  :group 'dsh-bridge-extras)

(defvar-keymap dsh-bridge-inspector-mode-map
  :doc "Keymap for `dsh-bridge-inspector-mode'."
  :parent special-mode-map
  "g" #'dsh-bridge-inspector-refresh
  "RET" #'dsh-bridge-inspector-enter
  "f" #'dsh-bridge-inspector-show-in-view
  "D" #'dsh-bridge-inspector-describe-session
  "r" #'dsh-bridge-inspector-open-prompt
  "l" #'dsh-bridge-list-sessions
  "q" #'quit-window)

(defun dsh-bridge--inspector-revert (&rest _)
  "Refresh the inspected item, ignoring `revert-buffer' arguments."
  (dsh-bridge-inspector-refresh))

(define-derived-mode dsh-bridge-inspector-mode special-mode "DSH-Inspector"
  "Major mode for inspecting one DSH activity item.
The buffer is read-only and shows one reasoning block, logical tool
invocation, or orphan result.  Long lines are wrapped by
`visual-line-mode'.  \\[dsh-bridge-inspector-refresh] refreshes that item;
RET activates a file-name button.
\\{dsh-bridge-inspector-mode-map}"
  (setq buffer-read-only t)
  (setq-local revert-buffer-function #'dsh-bridge--inspector-revert)
  (visual-line-mode 1))

(defvar-local dsh-bridge--inspector-session nil
  "The session id containing the inspected item.")

(defvar-local dsh-bridge--inspector-turn nil
  "The concrete turn containing the inspected item.")

(defvar-local dsh-bridge--inspector-selector nil
  "The current item's thinking, tool, or orphan-result selector.")

(defvar-local dsh-bridge--inspector-item nil
  "The last successful item response, or nil.")

(defvar-local dsh-bridge--inspector-epoch nil
  "The observation's surface replacement-generation count.")

(defvar-local dsh-bridge--inspector-cursor nil
  "The observation's terminal log cursor.")

(defvar-local dsh-bridge--inspector-cwd nil
  "The effective working directory reported with the item.")

(defvar-local dsh-bridge--inspector-parts nil
  "Hash table mapping a content-part key to its complete text state.")

(defvar-local dsh-bridge--inspector-full-loaded nil
  "Whether the current item was fetched in full, above the probe threshold.")

(defvar-local dsh-bridge--inspector-status nil
  "A status or error notice to show in the inspector, or nil.")

(defvar-local dsh-bridge--inspector-generation 0
  "Monotonic request generation for this inspector buffer.")

(defvar-local dsh-bridge--inspector-inflight nil
  "A token identifying the current request, or nil.")

;;; Session accessor

(defun dsh-bridge-inspector-session ()
  "Return the session id of the item in the current DSH-Inspector buffer.
Return nil outside `dsh-bridge-inspector-mode'."
  (and (derived-mode-p 'dsh-bridge-inspector-mode)
       dsh-bridge--inspector-session))

;;; Selectors and query paths

(defun dsh-bridge--inspector-property-at-line (property)
  "Return text PROPERTY at point or at the start of the current line."
  (or (get-text-property (point) property)
      (save-excursion
        (beginning-of-line)
        (get-text-property (point) property))))

(defun dsh-bridge--inspector-identity-at-point ()
  "Return the activity selector at point in a DSH-View, or nil."
  (when (derived-mode-p 'dsh-bridge-view-mode)
    (let ((activity (dsh-bridge--inspector-property-at-line 'dsh-bridge-activity)))
      (cond
       ((and (consp activity) (eq (car activity) 'inflight-thinking))
        (list :kind 'thinking
              :in-flight-id (nth 1 activity)
              :ord (cddr activity)))
       ((and (consp activity) (eq (car activity) 'tool-result))
        (list :kind 'tool-result :call-id (cdr activity)))
       ((consp activity)
        (list :kind 'thinking :seq (car activity) :ord (cdr activity)))
       ((stringp activity)
        (list :kind 'tool :call-id activity))))))

(defun dsh-bridge--inspector-query (pairs)
  "Encode PAIRS, a list of (NAME . VALUE), as a query string."
  (mapconcat (lambda (pair)
               (concat (url-hexify-string (car pair)) "="
                       (url-hexify-string (cdr pair))))
             pairs "&"))

(defun dsh-bridge--inspector-selector-params (selector)
  "Return query parameters for item SELECTOR."
  (let ((kind (plist-get selector :kind)))
    (cons (cons "kind" (symbol-name kind))
          (pcase kind
            ('thinking
             (append
              (if-let* ((id (plist-get selector :in-flight-id)))
                  (list (cons "inFlightId" id))
                (list (cons "seq" (number-to-string (plist-get selector :seq)))))
              (list (cons "ord" (number-to-string (plist-get selector :ord))))))
            ((or 'tool 'tool-result)
             (list (cons "callId" (plist-get selector :call-id))))
            (_ (error "Unknown DSH item selector: %S" selector))))))

(defun dsh-bridge--inspector-activity-key (selector)
  "Return the DSH-View activity identity for item SELECTOR, or nil."
  (pcase (plist-get selector :kind)
    ('thinking
     (if-let* ((id (plist-get selector :in-flight-id)))
         (cons 'inflight-thinking (cons id (plist-get selector :ord)))
       (cons (plist-get selector :seq) (plist-get selector :ord))))
    ('tool (plist-get selector :call-id))
    ('tool-result (cons 'tool-result (plist-get selector :call-id)))
    (_ nil)))

(defun dsh-bridge--inspector-item-path (session turn selector &optional full)
  "Return the item route for SESSION, TURN, and SELECTOR.
FULL requests the complete item without the confirmation threshold."
  (concat "/details/item?"
          (dsh-bridge--inspector-query
           (append
            (list (cons "sessionId" session)
                  (cons "turn" (number-to-string turn)))
            (dsh-bridge--inspector-selector-params selector)
            (when full (list (cons "full" "1")))))))

;;; Content-part state

(defun dsh-bridge--inspector-part (key)
  "Return the accumulated state for content-part KEY."
  (and (hash-table-p dsh-bridge--inspector-parts)
       (gethash key dsh-bridge--inspector-parts)))

(defun dsh-bridge--inspector-store-part (key part)
  "Store the complete PART under KEY."
  (puthash key
           (list :text (or (alist-get 'text part) "")
                 :total (alist-get 'totalBytes part))
           dsh-bridge--inspector-parts))

(defun dsh-bridge--inspector-store-initial-parts (response)
  "Initialize the buffer's content parts from item RESPONSE."
  (let ((parts (alist-get 'parts response)))
    (dolist (name '(reasoning arguments result))
      (when-let* ((part (alist-get name parts)))
        (dsh-bridge--inspector-store-part name part)))
    (let ((index 0))
      (dolist (file (append (alist-get 'files response) nil))
        (dsh-bridge--inspector-store-part (list 'diff index) (alist-get 'diff file))
        (setq index (1+ index))))))

;;; Requests

(defun dsh-bridge--inspector-error-message (status alist)
  "Return a user-facing message for failed request STATUS and ALIST."
  (cond
   ((null status) "host unreachable")
   ((numberp status)
    (format "HTTP %s: %s" status
            (or (alist-get 'error alist)
                (alist-get 'reason alist)
                "request failed")))
   (t "request failed")))

(defun dsh-bridge--inspector-handle-deferred (response)
  "Ask whether to load the large item RESPONSE in full."
  (let* ((total (alist-get 'totalBytes response))
         (size (if (numberp total)
                   (file-size-human-readable total)
                 "large"))
         (load (y-or-n-p
                (format "This item contains %s of content; load it all?" size))))
    (if load
        (progn
          (setq dsh-bridge--inspector-status "Loading full item..."
                dsh-bridge--inspector-generation
                (1+ dsh-bridge--inspector-generation))
          (dsh-bridge--inspector-render)
          (dsh-bridge--inspector-request t))
      (setq dsh-bridge--inspector-status
            (format "Large item (%s) not loaded; press g to load." size))
      (dsh-bridge--inspector-render)
      (message "dsh-bridge-extras: large item not loaded"))))

(defun dsh-bridge--inspector-request (&optional full)
  "Fetch the current item, asking for the complete item when FULL is non-nil."
  (when (and dsh-bridge--inspector-session
             (numberp dsh-bridge--inspector-turn)
             dsh-bridge--inspector-selector
             (not dsh-bridge--inspector-inflight))
    (let* ((buffer (current-buffer))
           (generation dsh-bridge--inspector-generation)
           (session dsh-bridge--inspector-session)
           (turn dsh-bridge--inspector-turn)
           (selector dsh-bridge--inspector-selector)
           (request (make-symbol "item-request")))
      (setq dsh-bridge--inspector-inflight request)
      (dsh-bridge--request-async
       "GET" (dsh-bridge--inspector-item-path session turn selector full)
       nil
       (lambda (result)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (and (eq dsh-bridge--inspector-inflight request)
                        (= generation dsh-bridge--inspector-generation)
                        (equal session dsh-bridge--inspector-session)
                        (equal turn dsh-bridge--inspector-turn)
                        (equal selector dsh-bridge--inspector-selector))
               (setq dsh-bridge--inspector-inflight nil)
               (dsh-bridge--inspector-handle-item result)))))))))

(defun dsh-bridge--inspector-handle-item (result)
  "Apply an item RESULT, prompting when the host withheld a large payload."
  (let ((status (car result))
        (response (cdr result)))
    (if (not (eq status 200))
        (progn
          (setq dsh-bridge--inspector-status
                (dsh-bridge--inspector-error-message status response))
          (unless dsh-bridge--inspector-item
            (setq dsh-bridge--inspector-status
                  (format "Could not load this item: %s"
                          dsh-bridge--inspector-status)))
          (message "dsh-bridge-extras: %s" dsh-bridge--inspector-status)
          (dsh-bridge--inspector-render))
      (setq dsh-bridge--inspector-item response
            dsh-bridge--inspector-epoch (alist-get 'epoch response)
            dsh-bridge--inspector-cursor (alist-get 'cursor response)
            dsh-bridge--inspector-cwd (alist-get 'cwd response)
            dsh-bridge--inspector-full-loaded
            (not (eq (alist-get 'deferred response) t))
            dsh-bridge--inspector-parts (make-hash-table :test #'equal)
            dsh-bridge--inspector-status nil)
      ;; A transient selector that has settled is promoted to the committed
      ;; identity only after all the async guards accepted this response.
      (when (and (numberp (alist-get 'seq response))
                 (equal (plist-get dsh-bridge--inspector-selector :kind) 'thinking)
                 (plist-get dsh-bridge--inspector-selector :in-flight-id))
        (setq dsh-bridge--inspector-selector
              (list :kind 'thinking
                    :seq (alist-get 'seq response)
                    :ord (alist-get 'ord response))))
      (dsh-bridge--inspector-store-initial-parts response)
      (when dsh-bridge--inspector-cwd
        (dsh-bridge--apply-session-directory
         dsh-bridge--inspector-session dsh-bridge--inspector-cwd))
      (dsh-bridge--inspector-render)
      (when (eq (alist-get 'deferred response) t)
        (dsh-bridge--inspector-handle-deferred response)))))

;;; Markdown, JSON, and diff presentation

(defun dsh-bridge--inspector-markdown-available-p ()
  "Return non-nil when Markdown mode is installed."
  (and (require 'markdown-mode nil t) t))

(defun dsh-bridge--inspector-line-count (text)
  "Return the number of lines in TEXT."
  (if (string-empty-p text) 0 (1+ (seq-count (lambda (ch) (eq ch ?\n)) text))))

(defun dsh-bridge--inspector-whitelisted-properties (text)
  "Copy TEXT keeping only face and font-lock-face text properties."
  (let ((pos 0)
        (length (length text))
        (pieces nil))
    (while (< pos length)
      (let* ((next (next-property-change pos text))
             (end (or next length))
             (props (text-properties-at pos text))
             (face (plist-get props 'face))
             (lock-face (plist-get props 'font-lock-face))
             (piece (substring-no-properties text pos end)))
        (push (if (or face lock-face)
                  (propertize piece 'face face 'font-lock-face lock-face)
                piece)
              pieces)
        (setq pos end)))
    (apply #'concat (nreverse pieces))))

(defun dsh-bridge--inspector-fontify-markdown (text)
  "Return TEXT Markdown-fontified when possible, else verbatim.
Text over the byte/line bounds is returned unfontified, never truncated."
  (if (or (not (dsh-bridge--inspector-markdown-available-p))
          (> (string-bytes text) dsh-bridge-inspector-markdown-byte-limit)
          (> (dsh-bridge--inspector-line-count text)
             dsh-bridge-inspector-markdown-line-limit))
      nil
    (ignore-errors
      (with-temp-buffer
        (insert text)
        (delay-mode-hooks
          (if (fboundp 'gfm-mode) (gfm-mode) (markdown-mode)))
        (font-lock-ensure)
        (dsh-bridge--inspector-whitelisted-properties (buffer-string))))))

(defun dsh-bridge--inspector-insert-markdown (text)
  "Insert reasoning TEXT, Markdown-fontified when available."
  (insert (or (dsh-bridge--inspector-fontify-markdown text)
              (propertize text 'face 'dsh-bridge-view-thinking-face)))
  (unless (string-suffix-p "\n" text) (insert "\n")))

(defun dsh-bridge--inspector-pretty-json (text)
  "Return TEXT pretty-printed as JSON, or nil when it is not valid JSON."
  (ignore-errors
    (with-temp-buffer
      (insert text)
      (json-pretty-print-buffer)
      (let ((pretty (buffer-string)))
        (unless (string= (string-trim pretty) (string-trim text)) pretty)))))

(defun dsh-bridge--inspector-insert-json (text)
  "Insert arguments TEXT, pretty-printed when valid JSON."
  (let ((pretty (dsh-bridge--inspector-pretty-json text)))
    (if pretty
        (progn
          (insert (propertize (substring-no-properties pretty)
                              'face 'dsh-bridge-inspector-code-face))
          (unless (string-suffix-p "\n" pretty) (insert "\n")))
      (insert text)
      (unless (string-suffix-p "\n" text) (insert "\n")))))

(defun dsh-bridge--inspector-diff-face (line)
  "Return the face for one rendered diff LINE, or nil."
  (cond
   ((string-prefix-p "File: " line) 'dsh-bridge-inspector-file-face)
   ((string-prefix-p "+" line) (if (facep 'diff-added) 'diff-added 'highlight))
   ((string-prefix-p "-" line) (if (facep 'diff-removed) 'diff-removed 'shadow))
   ((string-prefix-p "  " line) 'dsh-bridge-inspector-note-face)
   ((string-prefix-p " " line) (if (facep 'diff-context) 'diff-context 'default))
   (t 'dsh-bridge-inspector-note-face)))

(defun dsh-bridge--inspector-insert-diff-text (text absolute)
  "Insert rendered diff TEXT with diff faces, never as an appliable patch.
ABSOLUTE is the file's host path; the `File: ' line names it as a button."
  (require 'diff-mode nil t)
  (dolist (line (split-string text "\n"))
    (unless (string-empty-p line)
      (if (and absolute (string-prefix-p "File: " line))
          (progn
            (insert (propertize "File: " 'face 'dsh-bridge-inspector-note-face))
            (insert-text-button (substring line 6)
                                'path absolute
                                'action #'dsh-bridge--button-visit
                                'follow-link t
                                'help-echo "mouse-1/RET: visit this file")
            (insert "\n"))
        (let ((face (dsh-bridge--inspector-diff-face line)))
          (insert (if face (propertize line 'face face) line) "\n"))))))

;;; Rendering

(defun dsh-bridge--inspector-item-files ()
  "Return file metadata for the current tool or orphan-result item."
  (append (or (alist-get 'files dsh-bridge--inspector-item)
              (alist-get 'files (alist-get 'result dsh-bridge--inspector-item)))
          nil))

(defun dsh-bridge--inspector-insert-title ()
  "Insert the current item's title and metadata."
  (let* ((item dsh-bridge--inspector-item)
         (kind (and item (intern (or (alist-get 'kind item) ""))))
         (session (dsh-bridge-inspector-session))
         (label (and session
                     (or (dsh-bridge--session-label session nil t) session)))
         (title (pcase kind
                  ('thinking
                   (if (eq (alist-get 'inFlight item) t)
                       (format "Thinking (in progress) — step %s"
                               (or (alist-get 'step item) "?"))
                     (format "Thinking — step %s"
                             (or (alist-get 'step item) "?"))))
                  ('tool (format "%s%s"
                                 (or (alist-get 'name item) "Tool")
                                 (if (equal (alist-get 'settlement item) "pending")
                                     " (pending)" "")))
                  ('tool-result (format "%s result (orphan)"
                                        (or (alist-get 'name item) "Tool")))
                  (_ "DSH Inspector"))))
    (insert (propertize (concat title "\n") 'face 'dsh-bridge-inspector-heading-face))
    (insert (propertize "Session      " 'face 'dsh-bridge-inspector-note-face))
    (if session
        (insert-text-button label
                            'action (lambda (button)
                                      (dsh-bridge-describe-session
                                       (button-get button 'dsh-bridge-session-id)))
                            'dsh-bridge-session-id session
                            'follow-link t
                            'help-echo "mouse-1: describe this session")
      (insert "?"))
    (insert (propertize (format "   Turn %s\n" (or dsh-bridge--inspector-turn "?"))
                        'face 'dsh-bridge-inspector-note-face))
    (when (and session label (not (equal label session)))
      (insert (propertize (format "Id           %s\n" session)
                          'face 'dsh-bridge-inspector-note-face)))
    (when dsh-bridge--inspector-cwd
      (insert (propertize (format "Directory    %s\n" dsh-bridge--inspector-cwd)
                          'face 'dsh-bridge-inspector-note-face)))
    (when (and item dsh-bridge--inspector-epoch dsh-bridge--inspector-cursor)
      (insert (propertize (format "Observation  epoch %s, cursor %s\n"
                                  dsh-bridge--inspector-epoch
                                  dsh-bridge--inspector-cursor)
                          'face 'dsh-bridge-inspector-note-face)))
    (when (and item (numberp (alist-get 'revision item)))
      (insert (propertize (format "Stream       revision %s\n"
                                  (alist-get 'revision item))
                          'face 'dsh-bridge-inspector-note-face)))
    (when (and item (eq (alist-get 'truncated item) t))
      (let ((retained (alist-get 'totalBytes item)))
        (insert (propertize
                 (format "Showing %s retained by the host; later in-flight text was discarded.\n"
                         (if (numberp retained)
                             (file-size-human-readable retained)
                           "a partial snapshot"))
                 'face 'dsh-bridge-inspector-error-face))))
    (when-let* ((status dsh-bridge--inspector-status))
      (insert (propertize (concat status "\n") 'face 'dsh-bridge-inspector-error-face)))
    (insert "\n")))

(defun dsh-bridge--inspector-insert-section (title)
  "Insert an item subsection TITLE."
  (unless (bobp) (insert "\n"))
  (insert (propertize (concat title "\n") 'face 'dsh-bridge-inspector-section-face)))

(defun dsh-bridge--inspector-insert-text-part (key renderer)
  "Insert content-part KEY through RENDERER."
  (when-let* ((state (dsh-bridge--inspector-part key)))
    (funcall renderer (plist-get state :text))))

(defun dsh-bridge--inspector-insert-result-metadata ()
  "Insert non-text result blocks and structured errors for the item."
  (let* ((result (or (alist-get 'result dsh-bridge--inspector-item)
                     dsh-bridge--inspector-item))
         (content (alist-get 'content result)))
    (when (eq (alist-get 'isError result) t)
      (insert (propertize "Tool reported an error.\n"
                          'face 'dsh-bridge-inspector-error-face)))
    (dolist (block (append (alist-get 'blocks content) nil))
      (insert (propertize
               (format "[%s%s%s]\n"
                       (or (alist-get 'type block) "block")
                       (if-let* ((media (alist-get 'mediaType block)))
                           (format " %s" media) "")
                       (if-let* ((bytes (alist-get 'bytes block)))
                           (format " %s bytes" bytes) ""))
               'face 'dsh-bridge-inspector-note-face)))
    (when (> (or (alist-get 'omittedBlocks content) 0) 0)
      (insert (propertize
               (format "(%d block(s) not displayed)\n"
                       (alist-get 'omittedBlocks content))
               'face 'dsh-bridge-inspector-note-face)))
    (when-let* ((error (alist-get 'error result)))
      (insert (propertize
               (format "Error: %s%s\n"
                       (or (alist-get 'name error) "tool")
                       (if-let* ((code (alist-get 'code error)))
                           (format " (%s)" code) ""))
               'face 'dsh-bridge-inspector-error-face))
      (when-let* ((reason (alist-get 'reason error)))
        (unless (string-empty-p reason) (insert reason "\n"))))))

(defun dsh-bridge--inspector-insert-tool-body ()
  "Render the current logical tool or orphan-result item."
  (when (equal (alist-get 'kind dsh-bridge--inspector-item) "tool-result")
    (insert (propertize "No call arguments (orphan tool result).\n"
                        'face 'dsh-bridge-inspector-note-face)))
  (when (dsh-bridge--inspector-part 'arguments)
    (dsh-bridge--inspector-insert-section "Arguments")
    (dsh-bridge--inspector-insert-text-part
     'arguments
     (lambda (text)
       (dsh-bridge--inspector-insert-json text))))
  (when (dsh-bridge--inspector-part 'result)
    (dsh-bridge--inspector-insert-section "Result")
    (dsh-bridge--inspector-insert-text-part
     'result (lambda (text)
               (insert text)
               (unless (string-suffix-p "\n" text) (insert "\n"))))
    (dsh-bridge--inspector-insert-result-metadata))
  (let ((files (dsh-bridge--inspector-item-files))
        (index 0))
    (while (dsh-bridge--inspector-part (list 'diff index))
      (when (= index 0) (dsh-bridge--inspector-insert-section "Changed files"))
      (let* ((key (list 'diff index))
             (file (nth index files))
             (absolute (alist-get 'absolute file)))
        (dsh-bridge--inspector-insert-diff-text
         (plist-get (dsh-bridge--inspector-part key) :text) absolute))
      (setq index (1+ index)))
    (when (> (or (alist-get 'droppedFiles dsh-bridge--inspector-item) 0) 0)
      (insert (propertize
               (format "(%d durable file change(s) omitted by the bridge)\n"
                       (alist-get 'droppedFiles dsh-bridge--inspector-item))
               'face 'dsh-bridge-inspector-note-face)))))

(defun dsh-bridge--inspector-render ()
  "Render the current item from its response and complete content parts."
  (let ((inhibit-read-only t)
        (line (line-number-at-pos)))
    (erase-buffer)
    (dsh-bridge--inspector-insert-title)
    (when (and dsh-bridge--inspector-item
               (or dsh-bridge--inspector-full-loaded
                   (not (eq (alist-get 'deferred dsh-bridge--inspector-item) t))))
      (if (equal (alist-get 'kind dsh-bridge--inspector-item) "thinking")
          (dsh-bridge--inspector-insert-text-part
           'reasoning (lambda (text)
                        (dsh-bridge--inspector-insert-markdown text)))
        (dsh-bridge--inspector-insert-tool-body)))
    (setq buffer-read-only t)
    (goto-char (point-min))
    (forward-line (max 0 (1- line)))
    (set-buffer-modified-p nil)))

;;; Commands

(defun dsh-bridge--inspector-goto-view-item (key)
  "Move point to the DSH-View activity line for KEY.
Return non-nil when the line was found."
  (widen)
  (goto-char (point-min))
  (when-let* ((match (text-property-search-forward
                      'dsh-bridge-activity key #'equal)))
    (goto-char (prop-match-beginning match))
    t))

(defun dsh-bridge-inspector-enter ()
  "Activate the file button at point."
  (interactive)
  (if (button-at (point))
      (push-button (point))
    (user-error "No action at point")))

(defun dsh-bridge-inspector-describe-session ()
  "Show the DSH-Describe report for the inspected item's session."
  (interactive)
  (let ((session (dsh-bridge-inspector-session)))
    (if session
        (dsh-bridge-describe-session session)
      (message "No DSH session for this buffer."))))

(defun dsh-bridge-inspector-open-prompt ()
  "Open a DSH-Prompt buffer for the inspected item's session."
  (interactive)
  (let ((session (dsh-bridge-inspector-session)))
    (if session
        (pop-to-buffer (dsh-bridge--prompt-buffer session)
                       dsh-bridge-prompt-display-action)
      (message "No DSH session for this buffer."))))

(defun dsh-bridge-inspector-show-in-view ()
  "Show the inspected item at its line in a DSH-View buffer.
Reuse a view already showing the session.  When that view shows another
turn, select the item's turn from its cached history.  If no view exists,
report rather than opening or resuming one."
  (interactive)
  (let* ((session dsh-bridge--inspector-session)
         (turn dsh-bridge--inspector-turn)
         (key (and dsh-bridge--inspector-selector
                   (dsh-bridge--inspector-activity-key
                    dsh-bridge--inspector-selector)))
         (views (and session (dsh-bridge--session-views session)))
         (turns (and session (dsh-bridge--turns-cache-turns session))))
    (cond
     ((or (null session) (not (numberp turn)) (null key))
      (message "dsh-bridge-extras: no activity item to show"))
     ((null views)
      (message "dsh-bridge-extras: no DSH-View buffer for this session"))
     (t
      (let* ((buffer
              (or (seq-find (lambda (view)
                              (with-current-buffer view
                                (equal dsh-bridge--view-turn turn)))
                            views)
                  (car views)))
             (index (seq-position
                     turns turn
                     (lambda (record wanted)
                       (equal (alist-get 'turn record) wanted)))))
        (with-current-buffer buffer
          (let ((activity-was-off (null dsh-bridge--view-activity))
                (turn-changed (not (equal dsh-bridge--view-turn turn))))
            (when activity-was-off
              (setq-local dsh-bridge--view-activity t))
            (if (and (or activity-was-off turn-changed)
                     (not (numberp index)))
                (message "dsh-bridge-extras: turn %s is not in this view's cached history"
                         turn)
              (when (or activity-was-off turn-changed)
                (dsh-bridge--view-show-turn index turns))
              (if (and (equal dsh-bridge--view-turn turn)
                       (dsh-bridge--inspector-goto-view-item key))
                  (progn
                    (pop-to-buffer
                     buffer
                     '((display-buffer-reuse-window display-buffer-same-window)))
                    (when (get-buffer-window buffer)
                      (recenter)))
                (message "dsh-bridge-extras: item is not visible in the DSH-View"))))))))))

(defun dsh-bridge-inspect-item ()
  "Inspect only the DSH activity item at point.
A thinking line selects one reasoning block, a tool line selects its
logical invocation and result, and an orphan-result line selects that
result.  Refuse when the current DSH-View line names no activity item."
  (interactive)
  (unless (derived-mode-p 'dsh-bridge-view-mode)
    (user-error "No DSH activity item at point"))
  (let ((selector (dsh-bridge--inspector-identity-at-point))
        (session dsh-bridge--view-content-session)
        (turn dsh-bridge--view-turn))
    (unless (and selector session (numberp turn))
      (user-error "No DSH activity item at point"))
    (let ((buffer (get-buffer-create dsh-bridge-inspector-buffer-name)))
      (with-current-buffer buffer
        (unless (derived-mode-p 'dsh-bridge-inspector-mode)
          (dsh-bridge-inspector-mode))
        (setq dsh-bridge--inspector-generation (1+ dsh-bridge--inspector-generation)
              dsh-bridge--inspector-session session
              dsh-bridge--inspector-turn turn
              dsh-bridge--inspector-selector selector
              dsh-bridge--inspector-item nil
              dsh-bridge--inspector-epoch nil
              dsh-bridge--inspector-cursor nil
              dsh-bridge--inspector-cwd nil
              dsh-bridge--inspector-parts (make-hash-table :test #'equal)
              dsh-bridge--inspector-full-loaded nil
              dsh-bridge--inspector-status "Loading item..."
              dsh-bridge--inspector-inflight nil)
        (dsh-bridge--inspector-render)
        (dsh-bridge--inspector-request))
      (pop-to-buffer buffer)
      buffer)))

(defun dsh-bridge-inspector-refresh ()
  "Re-fetch the current item, preserving it if the refresh fails."
  (interactive)
  (cond
   ((null dsh-bridge--inspector-selector)
    (message "dsh-bridge-extras: no item to refresh"))
   (dsh-bridge--inspector-inflight
    (message "dsh-bridge-extras: a request is already in flight"))
   (t
    (setq dsh-bridge--inspector-generation (1+ dsh-bridge--inspector-generation)
          dsh-bridge--inspector-status "Refreshing item...")
    (dsh-bridge--inspector-render)
    (dsh-bridge--inspector-request dsh-bridge--inspector-full-loaded))))

(defun dsh-bridge--inspector-menu-show-in-view-p ()
  "Whether the inspected item's session has a DSH-View buffer.
Reads the view buffers' bindings only; it does not open or refresh one."
  (and dsh-bridge--inspector-session
       (dsh-bridge--session-views dsh-bridge--inspector-session)))

(defun dsh-bridge--inspector-menu-refresh-p ()
  "Whether the Refresh menu item can re-fetch the current item."
  (and dsh-bridge--inspector-selector
       (not dsh-bridge--inspector-inflight)))

(easy-menu-define dsh-bridge-inspector-menu dsh-bridge-inspector-mode-map
  "Menu bar menu for DSH-Inspector buffers."
  '("DSH Bridge"
    ["Show in DSH-View" dsh-bridge-inspector-show-in-view
     :keys "f"
     :enable (dsh-bridge--inspector-menu-show-in-view-p)
     :help "Move to this item's line in its DSH-View buffer"]
    ["Describe Session" dsh-bridge-inspector-describe-session
     :keys "D"
     :help "Show this item's session report"]
    ["Open Prompt Buffer" dsh-bridge-inspector-open-prompt
     :keys "r"
     :help "Open a DSH-Prompt buffer for this item's session"]
    "---"
    ["Refresh" dsh-bridge-inspector-refresh
     :keys "g"
     :enable (dsh-bridge--inspector-menu-refresh-p)
     :help "Re-fetch this item"]
    "---"
    ["List Sessions" dsh-bridge-list-sessions
     :keys "l"
     :help "Browse DSH sessions"]
    "---"
    ["Quit Window" quit-window
     :keys "q"
     :help "Dismiss this buffer"]))

;;; LaTeX spans in DSH-View

;; DSH-View calls `dsh-bridge-latex-annotate' while it inserts
;; a committed reply segment.  The baseline scanner finds the equation
;; spans; this library tags each with the `dsh-bridge-latex' property
;; (ID, source, TeX, display flag, renderability) and gives it one
;; overlay carrying the source tooltip, mouse face, and copy-source
;; keymap.  The reply text is never edited, so pending and failed
;; equations show their source, region copy and search still see it,
;; and completion only sets the overlay's `display'.  Overlays carry
;; the presentation because Markdown mode's font-lock owns `display',
;; `keymap', `help-echo', and `mouse-face' as
;; `font-lock-extra-managed-props' and removes them on
;; refontification.

(define-error 'dsh-bridge-latex-error
  "LaTeX span annotation failed")

(defvar dsh-bridge--latex-next-id 0
  "Last ID allocated to a DSH-View LaTeX span.
IDs are never reused, so a stale response cannot match a rebuilt span.")

(defvar dsh-bridge--latex-registry (make-hash-table :test #'eql)
  "Map a live span's ID to (OVERLAY . PLIST).")

(defconst dsh-bridge--latex-batch-delay 0.05
  "Idle delay before a queued render batch is sent.")

(defconst dsh-bridge--latex-max-batch 50
  "Most equations sent in one request; the host refuses more.")

(defconst dsh-bridge--latex-max-chars 2500
  "Maximum source length, in characters, of an equation to render.
This is deliberately below the host's own TeX cap, so an over-long
equation stays source instead of being sent and refused.")

(defconst dsh-bridge--latex-max-pending 500
  "Most spans that may wait for rendering.
Beyond this the surplus stays source-only, so a pathological reply cannot
grow the queue without bound.")

(defconst dsh-bridge--latex-max-pending-bytes (* 1024 1024)
  "Most TeX bytes that may wait for rendering.")

(defconst dsh-bridge--latex-max-response-bytes (* 4 1024 1024)
  "Most bytes accepted in one render reply, before JSON parsing.
Matches the host's serialized-response bound.")

(defconst dsh-bridge--latex-max-svg-bytes (* 1024 1024)
  "Most bytes accepted for one rendered SVG.
Matches the host's per-equation bound.")

(defconst dsh-bridge--latex-max-image-px 10000
  "Largest pixel width or height accepted for a rendered image.")

(defconst dsh-bridge--latex-max-geometry 1000000
  "Largest absolute SVG geometry value accepted, in 1/1000 em.")

(defconst dsh-bridge--latex-svg-elements
  '("svg" "defs" "g" "path" "rect" "use" "text")
  "Elements accepted in a rendered SVG.")

(defconst dsh-bridge--latex-svg-attributes
  '("xmlns" "xmlns:xlink" "viewBox" "width" "height" "id" "d" "fill"
    "stroke" "stroke-width" "transform" "x" "y" "href" "xlink:href"
    "font-family" "font-size" "font-style" "font-weight" "fill-rule"
    "clip-rule" "fill-opacity" "stroke-opacity" "stroke-linecap"
    "stroke-linejoin" "stroke-miterlimit")
  "Attributes accepted in a rendered SVG.")

(defconst dsh-bridge--latex-max-attempts 3
  "Most times one batch is sent after a 429 response.")

(defconst dsh-bridge--latex-retry-delay 0.25
  "Seconds of backoff multiplied by the attempt number before a retry.")

(defvar dsh-bridge--latex-queue nil
  "Pending render work; each element is (KEY . ID) with KEY (TEX . DISPLAY).")

(defvar dsh-bridge--latex-queue-bytes 0
  "Total TeX bytes currently in `dsh-bridge--latex-queue'.")

(defvar dsh-bridge--latex-timer nil
  "Timer for the next debounced batch, or nil.")

(defvar dsh-bridge--latex-inflight nil
  "Nil, or (SERIAL START ATTEMPTS PAYLOAD MAP) for the batch on the wire.
MAP maps each request ID to its (KEY . IDS) fan-out cell.")

(defvar dsh-bridge--latex-next-request-id 0
  "Last request ID handed to the host; never reused.")

(defvar dsh-bridge--latex-next-batch 0
  "Last batch serial; a reply for an older serial is ignored.")

(defvar dsh-bridge--latex-cache (make-hash-table :test #'equal)
  "Rendered results keyed by (TEX . DISPLAY).
Each value is a plist with :svg, :view-box, :bytes, and :serial.")

(defvar dsh-bridge--latex-cache-bytes-used 0
  "Total bytes of SVG currently in `dsh-bridge--latex-cache'.")

(defvar dsh-bridge--latex-cache-serial 0
  "Insertion counter used to evict the oldest cached result.")

(defvar dsh-bridge--latex-image-cache (make-hash-table :test #'equal)
  "Rendered image specs keyed by (TEX DISPLAY EM FG).
Each value is a plist with :image, :bytes, and :serial.")

(defvar dsh-bridge--latex-image-cache-bytes-used 0
  "Total estimated bytes of images in `dsh-bridge--latex-image-cache'.")

(defvar dsh-bridge--latex-image-cache-serial 0
  "Insertion counter used to evict the oldest cached image.")

(defvar dsh-bridge--latex-warned nil
  "Non-nil once a LaTeX rendering problem has been reported this session.")

(defvar-keymap dsh-bridge--latex-keymap
  :doc "Keymap on a DSH-View LaTeX span overlay."
  "C-c C-w" #'dsh-bridge-latex-copy-source)

(defun dsh-bridge--latex-strip-quote-prefixes (text depth)
  "Remove up to DEPTH block quote markers from each line of TEXT.
The first line is unchanged, since its markers precede TEXT.  A line
with fewer markers (a lazy continuation) keeps what it has."
  (if (<= depth 0)
      text
    (replace-regexp-in-string
     (concat "\\(\r\n\\|[\n\r]\\)"
             "\\(?:\\(?:[ \t]*>[ \t]?\\)\\{1,"
             (number-to-string depth)
             "\\}\\)")
     "\\1" text)))

(defun dsh-bridge-latex-annotate (block-beg eqn-beg eqn-end block-end
                                  display)
  "Tag the LaTeX span between BLOCK-BEG and BLOCK-END.
BLOCK-BEG through BLOCK-END covers the equation and its delimiters; that
is the text the overlay covers and the copy-source command yields.
EQN-BEG and EQN-END delimit the TeX source inside it, excluding the
delimiters.  The recorded TeX also drops the block quote markers that
begin its continuation lines; the recorded source keeps them.  DISPLAY
non-nil means display math, which selects the renderer's display layout
and centers the image vertically; nil means inline math.

The span gets a `dsh-bridge-latex' property and an overlay with
`help-echo', `mouse-face', and the copy-source keymap.  Renderable spans
are queued for the host renderer; the buffer text is not changed.
Rendering is best effort, so a failure to queue or attach an image
leaves the tagged source visible.

On failure, signal `dsh-bridge-latex-error' after removing any
property and overlay already added."
  (unless (and (integer-or-marker-p block-beg)
               (integer-or-marker-p eqn-beg)
               (integer-or-marker-p eqn-end)
               (integer-or-marker-p block-end)
               (<= (point-min) block-beg)
               (<= block-beg eqn-beg)
               (< eqn-beg eqn-end)
               (<= eqn-end block-end)
               (<= block-end (point-max)))
    (signal 'dsh-bridge-latex-error
            (list "equation span out of range")))
  (add-hook 'kill-buffer-hook #'dsh-bridge-latex-reap nil t)
  (let* ((quote-depth
	  (save-excursion
	    (goto-char block-beg)
	    (beginning-of-line)
	    (let ((end (dsh-bridge--latex-quote-prefix-end)))
	      (if end
		  (how-many ">" (line-beginning-position) end)
		0))))
	 (source (buffer-substring-no-properties block-beg block-end))
	 (tex (string-trim
	       (dsh-bridge--latex-strip-quote-prefixes
		(buffer-substring-no-properties eqn-beg eqn-end)
		quote-depth)))
	 ;; Regexp matching a TeX \\tag control sequence in an
	 ;; equation source.
	 (tag-re "\\\\tag\\(?:\\'\\|[^[:alpha:]]\\)")
	 ;; A whitespace-only body (`$ $') is still a span, as on the web,
	 ;; but the host refuses empty TeX; keep its source instead.
	 (renderable (and (not (string-empty-p tex))
                          (not (let ((case-fold-search nil))
                                 (string-match-p tag-re tex)))
                          (<= (length tex)
                              dsh-bridge--latex-max-chars)))
         (id (setq dsh-bridge--latex-next-id
                   (1+ dsh-bridge--latex-next-id)))
         (plist (list :id id :source source :tex tex
                      :display display :renderable renderable))
         (overlay (make-overlay block-beg block-end))
         (inhibit-read-only t))
    (condition-case err
        (progn
          (overlay-put overlay 'dsh-bridge-latex plist)
          (put-text-property block-beg block-end 'dsh-bridge-latex plist)
          (overlay-put overlay 'help-echo source)
          (overlay-put overlay 'mouse-face 'highlight)
          (overlay-put overlay 'keymap dsh-bridge--latex-keymap)
          ;; A rebuilt view erases the text; do not leave the old
          ;; overlay covering whatever is rendered in its place.
          (overlay-put overlay 'evaporate t)
          ;; Source-only spans are never requested or completed;
          ;; registering them would only retain their state.
          (when renderable
            (puthash id (cons overlay plist)
                     dsh-bridge--latex-registry)
            ;; Rendering is optional: a failure to schedule it must
            ;; leave the tagged source in place, not roll the
            ;; annotation back.
            (ignore-errors
              (when (dsh-bridge--latex-display-supported-p)
                (dsh-bridge--latex-enqueue tex display id))))
          (dsh-bridge--latex-apply-cached id)
          t)
      (error
       (remhash id dsh-bridge--latex-registry)
       (delete-overlay overlay)
       (dsh-bridge--latex-dequeue id)
       (remove-text-properties block-beg block-end
                               (list 'dsh-bridge-latex nil))
       (signal (car err) (cdr err))))))

(defun dsh-bridge-latex-reap ()
  "Discard every LaTeX span overlay and ID for the current buffer.
Called when a DSH-View buffer is rebuilt or killed.  Registry entries
whose overlays have already died are dropped as well."
  (save-restriction
    (widen)
    (let (ids)
      (dolist (overlay (overlays-in (point-min) (point-max)))
        (when-let* ((plist (overlay-get overlay 'dsh-bridge-latex)))
          (push (plist-get plist :id) ids)
          (delete-overlay overlay)))
      (dolist (id ids)
        (remhash id dsh-bridge--latex-registry))))
  (let (doomed)
    (maphash (lambda (id cell)
               (unless (overlay-buffer (car cell))
                 (push id doomed)))
             dsh-bridge--latex-registry)
    (dolist (id doomed)
      (remhash id dsh-bridge--latex-registry)))
  ;; A rebuilt view's queued spans are dead: drop them before they can be
  ;; sent, so repeated rebuilds cannot grow the pending queue.
  (dsh-bridge--latex-prune-queue))

;; Rendering

;; Annotation finds spans; this section turns them into bounded host
;; requests.  One batch is on the wire at a time, identical (TEX DISPLAY)
;; pairs are requested once and fanned out to every span that wants them, and
;; a successful result is kept in a byte- and count-bounded cache.  A
;; transport failure, timeout, or malformed reply leaves the source visible
;; and warns at most once per session: one message per equation would be
;; worse than the fallback it reports.

(defun dsh-bridge--latex-warn-once (format-string &rest args)
  "Report a LaTeX rendering problem once per Emacs session.
FORMAT-STRING and ARGS build the message."
  (unless dsh-bridge--latex-warned
    (setq dsh-bridge--latex-warned t)
    (display-warning 'dsh-bridge-extras
                     (apply #'format format-string args) :warning)))

(defun dsh-bridge--latex-cached (tex display)
  "Return the cached render plist for TEX and DISPLAY, or nil."
  (gethash (cons tex display) dsh-bridge--latex-cache))

(defun dsh-bridge--latex-enqueue (tex display id)
  "Queue span ID's TEX/DISPLAY equation for rendering.
Respect the pending count and byte caps: a span beyond them stays
source-only and is reported once per session."
  (let ((bytes (string-bytes tex)))
    (cond
     ((or (>= (length dsh-bridge--latex-queue)
              dsh-bridge--latex-max-pending)
          (> (+ dsh-bridge--latex-queue-bytes bytes)
             dsh-bridge--latex-max-pending-bytes))
      (dsh-bridge--latex-warn-once
       "LaTeX rendering queue is full; some equations stay as source"))
     (t
      (setq dsh-bridge--latex-queue
            (nconc dsh-bridge--latex-queue
                   (list (cons (cons tex display) id))))
      (setq dsh-bridge--latex-queue-bytes
            (+ dsh-bridge--latex-queue-bytes bytes))
      (dsh-bridge--latex-schedule)))))

(defun dsh-bridge--latex-dequeue (id)
  "Drop ID from the pending render queue, if present."
  (let (kept)
    (dolist (entry dsh-bridge--latex-queue)
      (unless (= (cdr entry) id)
        (push entry kept)))
    (setq dsh-bridge--latex-queue (nreverse kept)))
  (dsh-bridge--latex-recount-queue))

(defun dsh-bridge--latex-recount-queue ()
  "Recompute `dsh-bridge--latex-queue-bytes' after a queue edit."
  (let ((total 0))
    (dolist (entry dsh-bridge--latex-queue)
      (setq total (+ total (string-bytes (car (car entry))))))
    (setq dsh-bridge--latex-queue-bytes total)))

(defun dsh-bridge--latex-prune-queue ()
  "Drop queued spans whose overlay no longer exists.
Called when a DSH-View buffer is rebuilt or killed, so repeated rebuilds
cannot accumulate work for equations that are no longer on screen."
  (let (kept)
    (dolist (entry dsh-bridge--latex-queue)
      (when (dsh-bridge--latex-live-span (cdr entry))
        (push entry kept)))
    (setq dsh-bridge--latex-queue (nreverse kept)))
  (dsh-bridge--latex-recount-queue)
  (when (and dsh-bridge--latex-timer
             (null dsh-bridge--latex-queue)
             (null dsh-bridge--latex-inflight))
    (cancel-timer dsh-bridge--latex-timer)
    (setq dsh-bridge--latex-timer nil)))

(defun dsh-bridge--latex-schedule ()
  "Arrange a batch once the queue has been idle for the debounce delay."
  (unless (or dsh-bridge--latex-timer
              dsh-bridge--latex-inflight
              (null dsh-bridge--latex-queue))
    (setq dsh-bridge--latex-timer
          (run-at-time dsh-bridge--latex-batch-delay nil
                       #'dsh-bridge--latex-flush))))

(defun dsh-bridge--latex-flush ()
  "Send the queued equations, deduplicated and capped to one host batch."
  (setq dsh-bridge--latex-timer nil)
  (when (and (not dsh-bridge--latex-inflight)
             dsh-bridge--latex-queue)
    (let ((entries dsh-bridge--latex-queue)
          (groups nil) (order nil) (deferred nil) (full nil))
      (setq dsh-bridge--latex-queue nil
            dsh-bridge--latex-queue-bytes 0)
      (dolist (entry entries)
        (let ((key (car entry))
              (id (cdr entry)))
          (cond
           ;; A reaped span has nothing left to show.
           ((not (dsh-bridge--latex-live-span id)) nil)
           ;; Already rendered: a rebuild reuses the cache, not the host.
           ((dsh-bridge--latex-cached (car key) (cdr key)) nil)
           (full (push entry deferred))
           (t
            (let ((cell (assoc key groups)))
              (if cell
                  (setcdr cell (cons id (cdr cell)))
                (push (cons key (list id)) groups)
                (push key order)
                (when (>= (length order) dsh-bridge--latex-max-batch)
                  (setq full t))))))))
      (setq dsh-bridge--latex-queue (nreverse deferred))
      (dsh-bridge--latex-recount-queue)
      (if (null groups)
          (dsh-bridge--latex-schedule)
        (dsh-bridge--latex-send (nreverse groups))))))

(defun dsh-bridge--latex-send (groups)
  "Send GROUPS, a list of (KEY . IDS), as one render batch."
  (setq dsh-bridge--latex-next-batch
        (1+ dsh-bridge--latex-next-batch))
  (let ((serial dsh-bridge--latex-next-batch)
        (map nil) (items nil))
    (dolist (cell groups)
      (setq dsh-bridge--latex-next-request-id
            (1+ dsh-bridge--latex-next-request-id))
      (let ((request-id dsh-bridge--latex-next-request-id))
        (push (cons request-id cell) map)
        (push `((id . ,request-id)
                (tex . ,(car (car cell)))
                (display . ,(if (cdr (car cell)) t json-false)))
              items)))
    (let ((payload `((items . ,(nreverse items)))))
      (setq dsh-bridge--latex-inflight
            (list serial (float-time) 1 payload (nreverse map)))
      (dsh-bridge--latex-post
       payload dsh-bridge-latex-timeout
       (lambda (status body)
         (dsh-bridge--latex-settle serial status body))))))

(defun dsh-bridge--latex-remaining ()
  "Seconds left before the in-flight batch's overall deadline."
  (if (null dsh-bridge--latex-inflight)
      0
    (max 0 (- dsh-bridge-latex-timeout
              (- (float-time)
                 (nth 1 dsh-bridge--latex-inflight))))))

(defun dsh-bridge--latex-post (payload timeout callback)
  "POST PAYLOAD to the LaTeX route with TIMEOUT seconds.
CALLBACK receives (HTTP-STATUS BODY) exactly once; STATUS is nil on a
transport failure or when TIMEOUT expires.  The URL process is deleted on
timeout, so a slow render cannot hold the connection open.  A 404 does not
mark the bridge unreachable: an older installed plugin may simply not carry
the route."
  (let* ((url-request-method "POST")
         (url-request-data (encode-coding-string (json-encode payload) 'utf-8))
         (url-request-extra-headers (dsh-bridge--extra-headers payload))
         (settled nil)
         (timer nil)
         (process nil)
         (settle nil))
    ;; A self-referential lexical closure keeps the one-shot settlement in
    ;; one place without a local function macro.
    (setq settle
          (lambda (status body)
            (unless settled
              (setq settled t)
              (when (timerp timer) (cancel-timer timer))
              (funcall callback status body))))
    (setq timer
          (run-at-time timeout nil
                       (lambda ()
                         (funcall settle nil nil)
                         (when (process-live-p process)
                           (delete-process process)))))
    (condition-case nil
        (setq process
              (url-retrieve
               (concat dsh-bridge-url "/latex/render")
               (lambda (_status)
                 (let ((buffer (current-buffer)))
                   (unwind-protect
                       (pcase-let ((`(,http-status . ,body)
                                    (dsh-bridge--parse-response buffer)))
                         (when (eq http-status 401)
                           (dsh-bridge--note-request-failure))
                         (funcall settle http-status body))
                     (kill-buffer buffer))))
               nil t))
      (error (funcall settle nil nil)))
    (when (null process)
      (funcall settle nil nil))))

(defun dsh-bridge--latex-retry ()
  "Resend the in-flight batch after a 429, within its deadline."
  (when dsh-bridge--latex-inflight
    (let* ((state dsh-bridge--latex-inflight)
           (remaining (dsh-bridge--latex-remaining)))
      (if (< remaining 0.5)
          (progn
            (setq dsh-bridge--latex-inflight nil)
            (dsh-bridge--latex-warn-once
             "LaTeX renderer is busy; equations stay as source")
            (dsh-bridge--latex-schedule))
        (dsh-bridge--latex-post
         (nth 3 state) remaining
         (lambda (status body)
           (dsh-bridge--latex-settle (car state) status body)))))))

(defun dsh-bridge--latex-settle (serial status body)
  "Handle the reply to batch SERIAL with HTTP STATUS and BODY."
  (when (and dsh-bridge--latex-inflight
             (= serial (car dsh-bridge--latex-inflight)))
    (let ((state dsh-bridge--latex-inflight))
      (cond
       ((eq status 429)
        (if (< (nth 2 state) dsh-bridge--latex-max-attempts)
            (progn
              (setq dsh-bridge--latex-inflight
                    (list serial (nth 1 state) (1+ (nth 2 state))
                          (nth 3 state) (nth 4 state)))
              (run-at-time (* dsh-bridge--latex-retry-delay
                              (nth 2 state))
                           nil #'dsh-bridge--latex-retry))
          (setq dsh-bridge--latex-inflight nil)
          (dsh-bridge--latex-warn-once
           "LaTeX renderer is busy; equations stay as source")
          (dsh-bridge--latex-schedule)))
       ((not (eq status 200))
        (setq dsh-bridge--latex-inflight nil)
        (dsh-bridge--latex-warn-once
         "LaTeX rendering is unavailable%s; equations stay as source"
         (if status (format " (HTTP %s)" status) ""))
        (dsh-bridge--latex-schedule))
       (t
        (let ((results
               (when (and (stringp body)
                          (<= (string-bytes body)
                              dsh-bridge--latex-max-response-bytes))
                 (dsh-bridge--latex-parse-response body))))
          (setq dsh-bridge--latex-inflight nil)
          (if results
              (dsh-bridge--latex-cache-results (nth 4 state) results)
            (dsh-bridge--latex-warn-once
             "LaTeX renderer returned an invalid or oversized response"))
          (dsh-bridge--latex-schedule)))))))

(defun dsh-bridge--latex-parse-response (body)
  "Parse BODY into an alist of request ID to result, or nil if malformed.
A repeated result ID is ignored after its first occurrence."
  (let ((parsed (ignore-errors
                  (json-parse-string body :object-type 'alist
                                     :array-type 'list
                                     :null-object nil :false-object nil))))
    (when (and (listp parsed) (listp (alist-get 'items parsed)))
      (let ((problem nil) (results nil) (seen nil))
        (dolist (item (alist-get 'items parsed))
          (let ((id (alist-get 'id item))
                (ok (alist-get 'ok item))
                (svg (alist-get 'svg item))
                (view-box (alist-get 'viewBox item)))
            (cond
             ((not (and (integerp id) (>= id 0))) (setq problem t))
             ((eq ok t)
              (unless (and (stringp svg)
                           (<= (string-bytes svg)
                               dsh-bridge--latex-max-svg-bytes)
                           (listp view-box)
                           (= (length view-box) 4)
                           (dsh-bridge--latex-all-numbers-p view-box))
                (setq problem t)))
             ;; JSON false decodes to nil; any other value is malformed.
             ((not (null ok)) (setq problem t))))
          (let ((id (alist-get 'id item)))
            (unless (or problem (memql id seen))
              (push id seen)
              (push (cons id item) results))))
        (unless problem (nreverse results))))))

(defun dsh-bridge--latex-cache-results (map results)
  "Cache successful RESULTS (request ID . item) using MAP's fan-out."
  (dolist (pair results)
    (let ((fanout (cdr (assq (car pair) map))))
      (when (and fanout (eq (alist-get 'ok (cdr pair)) t))
        (dsh-bridge--latex-cache-put
         (car fanout)
         (alist-get 'svg (cdr pair))
         (alist-get 'viewBox (cdr pair)))
        (dolist (id (cdr fanout))
          (dsh-bridge--latex-apply-cached id))))))

(defun dsh-bridge--latex-cache-put (key svg view-box)
  "Cache SVG and VIEW-BOX for KEY, within the cache bounds.
A single result larger than the byte bound is not cached."
  (let ((bytes (string-bytes svg)))
    (when (<= bytes dsh-bridge-latex-cache-bytes)
      (let ((old (gethash key dsh-bridge--latex-cache)))
        (when old
          (setq dsh-bridge--latex-cache-bytes-used
                (- dsh-bridge--latex-cache-bytes-used
                   (plist-get old :bytes)))
          (remhash key dsh-bridge--latex-cache)))
      (setq dsh-bridge--latex-cache-serial
            (1+ dsh-bridge--latex-cache-serial))
      (puthash key
               (list :svg svg :view-box view-box :bytes bytes
                     :serial dsh-bridge--latex-cache-serial)
               dsh-bridge--latex-cache)
      (setq dsh-bridge--latex-cache-bytes-used
            (+ dsh-bridge--latex-cache-bytes-used bytes))
      (dsh-bridge--latex-cache-trim))))

(defun dsh-bridge--latex-cache-trim ()
  "Evict the oldest cached results until both cache bounds hold."
  (while (and (or (> (hash-table-count dsh-bridge--latex-cache)
                     dsh-bridge-latex-cache-size)
                  (> dsh-bridge--latex-cache-bytes-used
                     dsh-bridge-latex-cache-bytes))
              (> (hash-table-count dsh-bridge--latex-cache) 0))
    (let ((oldest nil) (oldest-serial nil))
      (maphash (lambda (key value)
                 (let ((serial (plist-get value :serial)))
                   (when (or (null oldest-serial) (< serial oldest-serial))
                     (setq oldest key oldest-serial serial))))
               dsh-bridge--latex-cache)
      (let ((value (gethash oldest dsh-bridge--latex-cache)))
        (remhash oldest dsh-bridge--latex-cache)
        (setq dsh-bridge--latex-cache-bytes-used
              (- dsh-bridge--latex-cache-bytes-used
                 (plist-get value :bytes)))))))

(defun dsh-bridge-latex-clear-cache ()
  "Discard every cached LaTeX render.
The next view rebuild or render request asks the host again."
  (interactive)
  (clrhash dsh-bridge--latex-cache)
  (clrhash dsh-bridge--latex-image-cache)
  (setq dsh-bridge--latex-cache-bytes-used 0
        dsh-bridge--latex-cache-serial 0
        dsh-bridge--latex-image-cache-bytes-used 0
        dsh-bridge--latex-image-cache-serial 0)
  (message "Cleared the LaTeX render cache"))

(defun dsh-bridge--latex-display-supported-p ()
  "Whether this Emacs can display SVG images on a graphical display."
  (and (display-images-p) (image-type-available-p 'svg)))

(defun dsh-bridge--latex-remapped-foreground ()
  "Return a default foreground colour from the buffer's face remapping."
  (let ((spec (cdr (assq 'default face-remapping-alist)))
        (color nil))
    (cond
     ((and (consp spec) (keywordp (car spec)))
      (setq color (plist-get spec :foreground)))
     ((listp spec)
      (dolist (item spec)
        (cond
         ((and (consp item) (keywordp (car item)))
          (setq color (or (plist-get item :foreground) color)))
         ((facep item)
          (setq color (or (face-attribute item :foreground nil t) color)))))))
    color))

(defun dsh-bridge--latex-foreground (buffer)
  "Return the effective default foreground colour for BUFFER.
Use the frame showing BUFFER when it has one, so a themed frame's colour
wins over the selected frame's."
  (with-current-buffer buffer
    (let* ((window (get-buffer-window buffer t))
           (frame (and (windowp window) (window-frame window))))
      (or (dsh-bridge--latex-remapped-foreground)
          (let ((color (face-attribute 'default :foreground frame t)))
            (and (stringp color)
                 (not (equal color "unspecified-fg"))
                 color))
          "black"))))

(defun dsh-bridge--latex-em-px (buffer)
  "Return the default face's pixel height in BUFFER's window.
Fall back to the selected frame's character height when BUFFER is not
displayed."
  (let ((window (get-buffer-window buffer t)))
    (if (windowp window)
        (max 1 (window-font-height window 'default))
      (max 1 (frame-char-height)))))

(defun dsh-bridge--latex-effective-scale ()
  "Return the configured image scale as a positive float."
  (let ((scale dsh-bridge-latex-scale))
    (if (and (numberp scale) (> scale 0))
        (float scale)
      1.0)))

(defun dsh-bridge--latex-number-string-p (value)
  "Whether VALUE is a plain decimal number string."
  (and (string-match-p
        "\\`[-+]?\\(?:[0-9]+\\(?:\\.[0-9]*\\)?\\|\\.[0-9]+\\)\\(?:[eE][-+]?[0-9]+\\)?\\'"
        value)
       t))

(defun dsh-bridge--latex-all-numbers-p (values)
  "Whether every element of VALUES is a finite number."
  (let ((ok t))
    (dolist (value values)
      (unless (and (numberp value)
                   (<= (abs value) dsh-bridge--latex-max-geometry))
        (setq ok nil)))
    ok))

(defun dsh-bridge--latex-valid-view-box-p (box)
  "Whether BOX is a usable [MIN-X MIN-Y WIDTH HEIGHT] viewBox."
  (and (listp box)
       (= (length box) 4)
       (dsh-bridge--latex-all-numbers-p box)
       (> (nth 2 box) 0)
       (> (nth 3 box) 0)))

(defun dsh-bridge--latex-svg-view-box (svg)
  "Return SVG's root viewBox as four numbers, or nil."
  (let ((case-fold-search nil))
    (when (string-match "\\`<svg[^>]*\\bviewBox=\"\\([^\"]*\\)\"" svg)
      (let ((parts (split-string (match-string 1 svg) "[ \t\n,]+" t))
            (valid t))
        (dolist (part parts)
          (unless (dsh-bridge--latex-number-string-p part)
            (setq valid nil)))
        (when (and (= (length parts) 4) valid)
          (mapcar #'string-to-number parts))))))

(defun dsh-bridge--latex-svg-element-count (svg element)
  "Count opening ELEMENT tags in SVG."
  (let ((start 0) (count 0)
        (case-fold-search nil)
        (regexp (concat "<" (regexp-quote element) "\\b")))
    (while (string-match regexp svg start)
      (setq count (1+ count)
            start (match-end 0)))
    count))

(defun dsh-bridge--latex-svg-elements-ok-p (svg)
  "Whether SVG uses only allowed elements."
  (let ((start 0) (ok t) (case-fold-search nil))
    (while (and ok
                (string-match "<\\([a-zA-Z][a-zA-Z0-9:._-]*\\)" svg start))
      (unless (member (match-string 1 svg)
                      dsh-bridge--latex-svg-elements)
        (setq ok nil))
      (setq start (match-end 0)))
    ok))

(defun dsh-bridge--latex-svg-attributes-ok-p (svg)
  "Whether SVG uses only allowed attributes and safe attribute values."
  (let ((start 0) (ok t) (case-fold-search nil))
    (while (and ok
                (string-match
                 "<\\([a-zA-Z][a-zA-Z0-9:._-]*\\)\\([^>]*\\)>" svg start))
      (let ((attributes (match-string 2 svg))
            (position 0)
            (end (match-end 0)))
        (while (and ok
                    (string-match
                     "\\([a-zA-Z_:][a-zA-Z0-9:._-]*\\)[ \t\n]*=[ \t\n]*\"\\([^\"]*\\)\""
                     attributes position))
          (let ((name (match-string 1 attributes))
                (value (match-string 2 attributes)))
            (unless (and (member name dsh-bridge--latex-svg-attributes)
                         (not (let ((case-fold-search t))
                                (string-match-p
                                 "url(\\|javascript:\\|expression(" value)))
                         (or (not (member name '("href" "xlink:href")))
                             (string-match-p "\\`#[A-Za-z_][A-Za-z0-9_.:-]*\\'" value)))
              (setq ok nil)))
          (setq position (match-end 0)))
        (setq start end)))
    ok))

(defun dsh-bridge--latex-svg-well-formed-p (svg)
  "Whether SVG parses as XML when libxml2 support is available."
  (if (fboundp 'libxml-parse-xml-region)
      (with-temp-buffer
        (insert svg)
        (ignore-errors
          (not (null (libxml-parse-xml-region (point-min) (point-max))))))
    t))

(defun dsh-bridge--latex-svg-valid-p (svg)
  "Whether SVG is a single safe root this client is willing to display."
  (let ((case-fold-search nil))
    (and (stringp svg)
         (<= (string-bytes svg) dsh-bridge--latex-max-svg-bytes)
         (string-match-p "\\`<svg[ \t\n>]" svg)
         (string-match-p "</svg>[ \t\n]*\\'" svg)
         (= (dsh-bridge--latex-svg-element-count svg "svg") 1)
         (let ((case-fold-search t))
           (not (string-match-p "<!DOCTYPE\\|<!ENTITY\\|<\\?" svg)))
         (dsh-bridge--latex-svg-elements-ok-p svg)
         (dsh-bridge--latex-svg-attributes-ok-p svg)
         (dsh-bridge--latex-svg-well-formed-p svg)
         (dsh-bridge--latex-valid-view-box-p
          (dsh-bridge--latex-svg-view-box svg)))))

(defun dsh-bridge--latex-image-size (view-box em-px)
  "Return (WIDTH . HEIGHT) in whole pixels for VIEW-BOX at EM-PX."
  (when (and (dsh-bridge--latex-valid-view-box-p view-box)
             (numberp em-px)
             (> em-px 0))
    (let ((width (round (* (nth 2 view-box) 0.001 em-px)))
          (height (round (* (nth 3 view-box) 0.001 em-px))))
      (when (and (> width 0)
                 (> height 0)
                 (<= width dsh-bridge--latex-max-image-px)
                 (<= height dsh-bridge--latex-max-image-px))
        (cons width height)))))

(defun dsh-bridge--latex-image-ascent (view-box display)
  "Return the image ascent for VIEW-BOX.
DISPLAY math is centred; inline math uses the fraction of the height above
the baseline, clamped to 0..100."
  (if display
      'center
    (let ((height (nth 3 view-box))
          (above (- (nth 1 view-box))))
      (if (and (numberp height) (> height 0))
          (max 0 (min 100 (round (/ (* 100.0 above) height))))
        'center))))

(defun dsh-bridge--latex-prepare-svg (svg width height foreground)
  "Rewrite SVG's root size to WIDTH x HEIGHT and recolour currentColor.
FOREGROUND is used verbatim when it names a colour, else black."
  (let* ((case-fold-search nil)
         (color (if (ignore-errors (color-name-to-rgb foreground))
                    foreground
                  "black"))
         ;; Only paint attribute values are rewritten: a literal
         ;; "currentColor" inside <text> is text, not a colour.
         (prepared (replace-regexp-in-string
                    "\\(fill\\|stroke\\)=\"currentColor\""
                    (concat "\\1=\"" color "\"") svg t)))
    (setq prepared
          (replace-regexp-in-string
           "\\(fill\\|stroke\\)=\"currentcolor\""
           (concat "\\1=\"" color "\"") prepared t))
    (when (string-match "\\`<svg\\([^>]*\\)>" prepared)
      (let* ((attributes (match-string 1 prepared))
             (cleaned (replace-regexp-in-string
                       "\\b\\(width\\|height\\)=\"[^\"]*\"" "" attributes)))
        (setq prepared
              (replace-regexp-in-string
               "\\`<svg[^>]*>"
               (format "<svg%s width=\"%s\" height=\"%s\">"
                       (string-trim-right cleaned) width height)
               prepared t t))))
    prepared))

(defun dsh-bridge--latex-create-image (svg view-box display buffer)
  "Return an image for SVG and VIEW-BOX displayed in BUFFER, or nil.
Sizing uses BUFFER's effective default face and `dsh-bridge-latex-scale'."
  (when (and (dsh-bridge--latex-svg-valid-p svg)
             (dsh-bridge--latex-valid-view-box-p view-box))
    (let* ((box (dsh-bridge--latex-svg-view-box svg))
           (scale (dsh-bridge--latex-effective-scale))
           (size (dsh-bridge--latex-image-size
                  box
                  (* (dsh-bridge--latex-em-px buffer) scale))))
      (when size
        (let ((prepared
               (dsh-bridge--latex-prepare-svg
                svg (car size) (cdr size)
                (dsh-bridge--latex-foreground buffer))))
          (ignore-errors
            (create-image prepared 'svg t
                          :ascent (dsh-bridge--latex-image-ascent
                                   box display))))))))

(defun dsh-bridge--latex-image-cache-trim ()
  "Evict the oldest cached images until both image bounds hold."
  (while (and (or (> (hash-table-count dsh-bridge--latex-image-cache)
                     dsh-bridge-latex-cache-size)
                  (> dsh-bridge--latex-image-cache-bytes-used
                     dsh-bridge-latex-cache-bytes))
              (> (hash-table-count dsh-bridge--latex-image-cache) 0))
    (let ((oldest nil) (oldest-serial nil))
      (maphash (lambda (key value)
                 (let ((serial (plist-get value :serial)))
                   (when (or (null oldest-serial) (< serial oldest-serial))
                     (setq oldest key oldest-serial serial))))
               dsh-bridge--latex-image-cache)
      (let ((value (gethash oldest dsh-bridge--latex-image-cache)))
        (remhash oldest dsh-bridge--latex-image-cache)
        (setq dsh-bridge--latex-image-cache-bytes-used
              (- dsh-bridge--latex-image-cache-bytes-used
                 (plist-get value :bytes)))))))

(defun dsh-bridge--latex-image-cache-put (key image width height)
  "Cache IMAGE with WIDTH and HEIGHT for KEY, within the cache bounds."
  (let ((bytes (* width height 4)))
    (when (<= bytes dsh-bridge-latex-cache-bytes)
      (let ((old (gethash key dsh-bridge--latex-image-cache)))
        (when old
          (setq dsh-bridge--latex-image-cache-bytes-used
                (- dsh-bridge--latex-image-cache-bytes-used
                   (plist-get old :bytes)))
          (remhash key dsh-bridge--latex-image-cache)))
      (setq dsh-bridge--latex-image-cache-serial
            (1+ dsh-bridge--latex-image-cache-serial))
      (puthash key
               (list :image image :bytes bytes
                     :serial dsh-bridge--latex-image-cache-serial)
               dsh-bridge--latex-image-cache)
      (setq dsh-bridge--latex-image-cache-bytes-used
            (+ dsh-bridge--latex-image-cache-bytes-used bytes))
      (dsh-bridge--latex-image-cache-trim))))

(defun dsh-bridge--latex-image-for (tex display buffer)
  "Return an image for TEX/DISPLAY as shown in BUFFER, from the cache if possible."
  (let* ((scale (dsh-bridge--latex-effective-scale))
         (em (* (dsh-bridge--latex-em-px buffer) scale))
         (foreground (dsh-bridge--latex-foreground buffer))
         (key (list tex display em foreground)))
    (or (plist-get (gethash key dsh-bridge--latex-image-cache) :image)
        (when-let* ((raw (dsh-bridge--latex-cached tex display))
                    (image (dsh-bridge--latex-create-image
                            (plist-get raw :svg) (plist-get raw :view-box)
                            display buffer))
                    (size (dsh-bridge--latex-image-size
                           (dsh-bridge--latex-svg-view-box
                            (plist-get raw :svg))
                           em)))
          (dsh-bridge--latex-image-cache-put
           key image (car size) (cdr size))
          image))))

(defun dsh-bridge--latex-apply-cached (id)
  "Attach the cached image for span ID when one is available."
  (ignore-errors
    (when (dsh-bridge--latex-display-supported-p)
      (when-let* ((cell (dsh-bridge--latex-live-span id))
                  (plist (cdr cell))
                  (buffer (overlay-buffer (car cell))))
        (when-let* ((image (dsh-bridge--latex-image-for
                            (plist-get plist :tex)
                            (plist-get plist :display)
                            buffer)))
          (dsh-bridge--latex-apply id image))))))

(defun dsh-bridge--latex-live-span (id)
  "Return the (OVERLAY . PLIST) cell for live span ID, or nil.
A span is live when its overlay still exists and its start still carries
the same ID; a rebuilt or killed buffer leaves a stale overlay behind."
  (let ((cell (gethash id dsh-bridge--latex-registry)))
    (when-let* ((overlay (car-safe cell))
                (buffer (overlay-buffer overlay)))
      (with-current-buffer buffer
        (let ((position (overlay-start overlay)))
          (when (and position
                     (>= position (point-min))
                     (< position (point-max))
                     (equal (plist-get (get-text-property
                                        position 'dsh-bridge-latex)
                                       :id)
                            id))
            cell))))))

(defun dsh-bridge--latex-apply (id display)
  "Show DISPLAY on span ID and forget it.
Return non-nil when the span was still live.  Only the overlay's
`display' property changes, so the buffer text, length, markers, and
point stay put."
  (let ((cell (dsh-bridge--latex-live-span id)))
    (if cell
        (progn
          (overlay-put (car cell) 'display display)
          (remhash id dsh-bridge--latex-registry)
          t)
      (remhash id dsh-bridge--latex-registry))))

(defun dsh-bridge--latex-forget (id)
  "Forget span ID, leaving its source and overlay in place.
Return nil, so a caller can use the result as a failure value."
  (remhash id dsh-bridge--latex-registry)
  nil)

(defun dsh-bridge--latex-plist-at-point ()
  "Return the LaTeX span plist at point, or nil."
  (or (get-text-property (point) 'dsh-bridge-latex)
      (and (> (point) (point-min))
           (get-text-property (1- (point))
                              'dsh-bridge-latex))))

(defun dsh-bridge-latex-copy-source ()
  "Copy the TeX source of the LaTeX span at point.
The full delimited span is copied, including \\(...\\), \\[...\\], or
$$...$$, so it can be pasted back into a document."
  (interactive)
  (let ((source (plist-get (dsh-bridge--latex-plist-at-point)
                           :source)))
    (unless source
      (user-error "No LaTeX source at point"))
    (kill-new source)
    (message "Copied LaTeX source")))

(provide 'dsh-bridge-extras)

;;; dsh-bridge-extras.el ends here
