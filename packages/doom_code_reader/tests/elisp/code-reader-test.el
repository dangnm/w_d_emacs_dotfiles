;;; code-reader-test.el --- ERT tests for Code Reader -*- lexical-binding: t; -*-

;;; Commentary:

;; Run from the package root:
;;   emacs -Q --batch -L doom/code-reader -L tests/elisp \
;;     -l tests/elisp/code-reader-test.el -f ert-run-tests-batch-and-exit
;;
;; The unit and window tests need no engine.  The end-to-end test starts the
;; real engine with tests/fixtures/fake_claude.py and is skipped when either is
;; missing.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'touch-screen)
(require 'code-reader)

;; The tests expect no model unless they set one. A DOOM_CODE_READER_MODEL exported in the
;; shell would change that, so it is removed from this Emacs's environment for the run.
(setq process-environment
      (cl-remove-if (lambda (entry) (string-prefix-p "DOOM_CODE_READER_MODEL=" entry))
                    process-environment))

;;; Helpers

(defconst code-reader-test--key (make-string 64 ?a)
  "A well-formed explanation key, as the engine sends it.")

(defun code-reader-test--result (id sections &rest extra)
  "Return a protocol `result' event with request ID and SECTIONS.
EXTRA is a plist that overrides the defaults.  The document is built from
SECTIONS, with the summary and lists the defaults name, as the engine would."
  (append extra
          (list :type "result"
                :id id
                :task "explain_file"
                :cache_hit :false
                :explanation_key code-reader-test--key
                :summary "T\u00f3m t\u1eaft."
                :sections sections
                :document (code-reader-test--document sections)
                :dependencies (list "dep-one")
                :data_flow nil
                :notes (list "a note")
                :warnings (list (list :code "context_truncated"
                                      :message "context was cut"
                                      :section_id nil)))))

(defun code-reader-test--section (id start end title text)
  "Return a protocol section plist."
  (list :id id :source_start start :source_end end :title title :explanation text))

(defun code-reader-test--body (text)
  "Return TEXT indented the way the engine indents the body of a heading."
  (mapconcat (lambda (line) (if (string-empty-p line) "" (concat "  " line)))
             (split-string text "\n") "\n"))

(defun code-reader-test--line-question-org (question &optional indent)
  "Return a question about one line, as the engine writes it.
QUESTION is (LINE TEXT ANSWER CREATED).  The question is indented INDENT, which is four spaces
under the line's item by default.  Its answer is in an :ANSWER: drawer, indented six."
  (let ((indent (or indent "    ")))
    (format "%sQuestion about line %d (asked %s, 0123456789abcdef): %s\n%s:ANSWER:\n%s\n%s:END:\n"
            indent (nth 0 question) (nth 3 question) (nth 1 question)
            indent
            (mapconcat (lambda (line) (if (string-empty-p line) "" (concat "      " line)))
                       (split-string (nth 2 question) "\n") "\n")
            indent)))

(defun code-reader-test--section-org (section)
  "Return the Org heading, drawer, text and questions of protocol SECTION."
  (let* ((start (plist-get section :source_start))
         (end (plist-get section :source_end))
         (title (plist-get section :title))
         (org (format "* Lines %d–%d%s\n  :PROPERTIES:\n  :KIND: section\n  :SECTION_ID: %s\n  :LINES: %d-%d\n  :END:\n%s\n"
                      start end
                      (if (and (stringp title) (not (string-empty-p title)))
                          (format " · %s" title)
                        "")
                      (plist-get section :id) start end
                      (code-reader-test--body (plist-get section :explanation)))))
    ;; A detail explanation is a subsection, written before the questions.  Each item is
    ;; (LINE EXPLANATION), as the engine writes it: the number, then the explanation.  A
    ;; question about a line (see :line-followups) follows that line's item.
    (let* ((detail (plist-get section :detail))
           (questions (plist-get section :line-followups))
           (items (mapconcat (lambda (item)
                               (concat (format "  - %d\n    %s\n" (nth 0 item) (nth 1 item))
                                       (mapconcat #'code-reader-test--line-question-org
                                                  (seq-filter (lambda (q) (= (nth 0 q) (nth 0 item)))
                                                              questions)
                                                  "")))
                             detail ""))
           (orphans (mapconcat (lambda (q) (code-reader-test--line-question-org q "  "))
                               (seq-remove (lambda (q) (assoc (nth 0 q) detail)) questions)
                               "")))
      (when (or detail questions)
        (setq org (concat org "** Detail explanation\n  :PROPERTIES:\n  :KIND: detail\n  :END:\n"
                          items orphans "\n"))))
    (dolist (followup (plist-get section :followups))
      (setq org (concat org
                        (format "** Question: %s\n  :PROPERTIES:\n  :KIND: question\n  :CREATED: %s\n  :END:\n%s\n"
                                (plist-get followup :question)
                                (or (plist-get followup :created_at) "2026-11-22T10:00:00")
                                (code-reader-test--body (plist-get followup :answer))))))
    org))

(defun code-reader-test--document (sections)
  "Return the Org text the engine would send for SECTIONS and the default lists."
  (concat "#+TITLE: sample.el\n#+STARTUP: overview\n#+OPTIONS: ^:nil\n\n"
          "* Summary\n  :PROPERTIES:\n  :KIND: summary\n  :END:\n  T\u00f3m t\u1eaft.\n\n"
          (mapconcat #'code-reader-test--section-org sections "")
          "* Dependencies\n  :PROPERTIES:\n  :KIND: dependencies\n  :END:\n  - dep-one\n\n"
          "* Notes\n  :PROPERTIES:\n  :KIND: notes\n  :END:\n  - a note\n\n"
          "* Warnings\n  :PROPERTIES:\n  :KIND: warnings\n  :END:\n  - [context_truncated] context was cut\n\n"))

(defun code-reader-test--with-changed-files (document files base)
  "Return DOCUMENT with a Changed files group for FILES compared with BASE, before Notes.
The group is written as the engine writes it."
  (let ((group (concat (format "* Changed files · compared with %s\n  :PROPERTIES:\n  :KIND: changed_files\n  :BASE: %s\n  :END:\n"
                               base base)
                       (mapconcat (lambda (file)
                                    (format "  - %s\n    - %s\n"
                                            (file-name-nondirectory file) file))
                                  files "")
                       "\n"))
        (at (string-match "^\\* Notes$" document)))
    (concat (substring document 0 at) group (substring document at))))

(defun code-reader-test--with-changed-file (project relative)
  "Make PROJECT's file RELATIVE, with one line of text, and return its absolute name."
  (let ((file (expand-file-name relative project)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert "(message \"changed\")\n"))
    file))

(defun code-reader-test--with-changed-files-in-pane (view files)
  "Give VIEW a Changed files group for FILES, and draw the explanation again."
  (setf (code-reader-view-document view)
        (code-reader-test--with-changed-files (code-reader-view-document view) files "main"))
  (code-reader-ui-render view))

(defun code-reader-test--kill-file-buffer (file)
  "Kill the buffer visiting FILE, if there is one."
  (let ((buffer (find-buffer-visiting file)))
    (when buffer (kill-buffer buffer))))

(defun code-reader-test--with-followup (sections id question answer)
  "Return SECTIONS with QUESTION and ANSWER nested under the section with ID."
  (mapcar (lambda (section)
            (if (equal (plist-get section :id) id)
                (append section (list :followups (list (list :question question :answer answer
                                                             :created_at "2026-11-22T10:00:00"))))
              section))
          sections))

(defun code-reader-test--replace-explanation (sections id text)
  "Return SECTIONS with the explanation of the section ID replaced by TEXT."
  (mapcar (lambda (section)
            (if (equal (plist-get section :id) id)
                (let ((copy (copy-sequence section)))
                  (plist-put copy :explanation text)
                  copy)
              section))
          sections))

(defun code-reader-test--text-pos (string)
  "Return the position where STRING starts in the current buffer, or nil."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward string nil t)
      (match-beginning 0))))

(defun code-reader-test--source-buffer (line-count &optional file)
  "Return a fresh emacs-lisp buffer with LINE-COUNT lines, visiting FILE."
  (let ((buffer (generate-new-buffer " *code-reader-src*")))
    (with-current-buffer buffer
      (emacs-lisp-mode)
      (dotimes (i line-count)
        (insert (format "line %03d\n" (1+ i))))
      (setq buffer-file-name (or file "/nonexistent-project/src/sample.el")))
    buffer))

(defun code-reader-test--line-pos (buffer line)
  "Return the start position of absolute LINE in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- line))
      (point))))

(defun code-reader-test--heading-pos (view id)
  "Return the explanation-buffer position where section ID starts in VIEW.
`text-property-any' compares with `eq', so the ids are compared with `equal' here."
  (with-current-buffer (code-reader-view-explanation-buffer view)
    (let ((pos (point-min))
          (found nil))
      (while (and (not found) (< pos (point-max)))
        (if (equal (get-text-property pos 'code-reader-section-id) id)
            (setq found pos)
          (setq pos (or (next-single-property-change pos 'code-reader-section-id
                                                     nil (point-max))
                        (point-max)))))
      found)))

(defun code-reader-test--wait (predicate seconds)
  "Run the event loop until PREDICATE returns non-nil or SECONDS pass.  Return its value."
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate))
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall predicate)))

(defconst code-reader-test--window-sections
  (list (code-reader-test--section "w-s1" 1 10 "Intro" "Intro text.")
        (code-reader-test--section "w-s2" 11 30 "Setup" "Setup text.")
        (code-reader-test--section "w-s3" 31 31 "Tiny" "Tiny text.")
        (code-reader-test--section "w-s4" 32 60 "Body" "Body text.")
        (code-reader-test--section "w-s5" 40 45 "Nested" "Nested text.")
        (code-reader-test--section "w-s6" 101 150 "Tail" "Tail text."))
  "Sections used by the window tests.  Section w-s5 is nested inside w-s4.")

(defmacro code-reader-test--with-panes (line-count sections &rest body)
  "Run BODY with a source buffer of LINE-COUNT lines and SECTIONS shown in two panes.
Binds `view', `source', `src-win' and `exp-win'."
  (declare (indent 2))
  `(let* ((source (code-reader-test--source-buffer ,line-count))
          (view (code-reader-session-view-for source))
          (saved-config (current-window-configuration)))
     (unwind-protect
         (progn
           (setf (code-reader-view-pending-id view) "pane-1"
                 (code-reader-view-status view) 'queued)
           (code-reader-session-handle-event
            (code-reader-test--result "pane-1" ,sections))
           (code-reader-ui-open view)
           (let ((src-win (code-reader-ui-source-window view))
                 (exp-win (code-reader-ui-explanation-window view)))
             (ignore src-win exp-win)
             ,@body))
       (set-window-configuration saved-config)
       (code-reader-session-dispose view)
       (kill-buffer source))))

;;; Transport framing and encoding

(ert-deftest code-reader-test-framing-split-chunks ()
  "A JSON line split over several chunks is decoded once it is complete."
  (let* ((pending "")
         (lines nil))
    (dolist (chunk '("{\"type\":\"po" "ng\",\"proto" "col\":1}\n{\"ty"))
      (let ((split (code-reader-transport-decode-chunk pending chunk)))
        (setq lines (append lines (car split))
              pending (cdr split))))
    (should (equal lines '("{\"type\":\"pong\",\"protocol\":1}")))
    (should (equal pending "{\"ty"))
    (let ((rest (code-reader-transport-decode-chunk pending "pe\":\"bye\"}\n")))
      (should (equal (car rest) '("{\"type\":\"bye\"}")))
      (should (equal (cdr rest) "")))))

(ert-deftest code-reader-test-framing-multiple-objects-per-chunk ()
  "A chunk holding several objects yields one line per object and keeps the tail."
  (let* ((chunk "{\"type\":\"progress\",\"id\":\"a\"}\n\n{\"type\":\"cancel_ack\"}\n{\"type\":\"bye\"")
         (split (code-reader-transport-decode-chunk "" chunk)))
    (should (equal (length (car split)) 3))
    (should (equal (cdr split) "{\"type\":\"bye\""))
    (let ((messages (delq nil (mapcar #'code-reader-transport-parse-line (car split)))))
      (should (equal (mapcar (lambda (m) (plist-get m :type)) messages)
                     '("progress" "cancel_ack"))))))

(ert-deftest code-reader-test-parse-line-decodes-json-values ()
  "Parsing maps null to nil, false to :false, arrays to lists and UTF-8 text correctly."
  (let ((message (code-reader-transport-parse-line
                  "{\"type\":\"result\",\"model\":null,\"cache_hit\":false,\"notes\":[\"x\"],\"summary\":\"T\\u00f3m t\\u1eaft\"}")))
    (should (equal (plist-get message :type) "result"))
    (should (null (plist-get message :model)))
    (should (eq (plist-get message :cache_hit) :false))
    (should (equal (plist-get message :notes) '("x")))
    (should (equal (plist-get message :summary) "T\u00f3m t\u1eaft")))
  (should (null (code-reader-transport-parse-line "   ")))
  (should (null (code-reader-transport-parse-line "not json"))))

(ert-deftest code-reader-test-encode-nil-as-null ()
  "Outgoing nil values become JSON null, not an empty object; false and true stay typed."
  (let* ((line (code-reader-transport-encode
                (list :type "explain" :symbol nil :model nil :use_cache :false
                      :target (list :start_line 1 :end_line 2))))
         (parsed (json-parse-string line :object-type 'plist :null-object nil
                                    :false-object :false)))
    (should (string-match-p "\"symbol\":null" line))
    (should (string-match-p "\"use_cache\":false" line))
    (should (null (plist-get parsed :symbol)))
    (should (equal (plist-get (plist-get parsed :target) :end_line) 2))))

;;; Pure section lookup

(ert-deftest code-reader-test-section-at-line-prefers-smallest-span ()
  "Among containing sections the smallest span wins, then the lower start."
  (let ((sections (list (list :id "outer" :start-line 32 :end-line 60)
                        (list :id "inner" :start-line 40 :end-line 45)
                        (list :id "single" :start-line 31 :end-line 31))))
    (should (equal (plist-get (code-reader-highlight-section-at-line sections 42) :id) "inner"))
    (should (equal (plist-get (code-reader-highlight-section-at-line sections 35) :id) "outer"))
    (should (equal (plist-get (code-reader-highlight-section-at-line sections 31) :id) "single"))
    (should (null (code-reader-highlight-section-at-line sections 70)))
    (let ((ties (list (list :id "late" :start-line 5 :end-line 7)
                      (list :id "early" :start-line 3 :end-line 5))))
      (should (equal (plist-get (code-reader-highlight-section-at-line ties 5) :id) "early")))))

(ert-deftest code-reader-test-nearest-section ()
  "Without a containing section, the nearest one is chosen; ties go to the lower start."
  (let ((sections (list (list :id "a" :start-line 32 :end-line 60)
                        (list :id "b" :start-line 101 :end-line 150))))
    (should (equal (plist-get (code-reader-highlight-nearest-section sections 70) :id) "a"))
    (should (equal (plist-get (code-reader-highlight-nearest-section sections 62) :id) "a"))
    (should (equal (plist-get (code-reader-highlight-nearest-section sections 95) :id) "b"))
    (should (null (code-reader-highlight-nearest-section nil 5))))
  (let ((tie (list (list :id "first" :start-line 10 :end-line 12)
                   (list :id "second" :start-line 16 :end-line 18))))
    (should (equal (plist-get (code-reader-highlight-nearest-section tie 14) :id) "first"))))

;;; Section mapping with markers

(ert-deftest code-reader-test-section-markers-follow-edits-above ()
  "Sections keep their text after an insertion above them, through markers."
  (let* ((source (code-reader-test--source-buffer 40))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "map-1")
          (code-reader-session-handle-event
           (code-reader-test--result
            "map-1" (list (code-reader-test--section "map-1-s1" 10 12 "Mid" "Mid text."))))
          (let ((before (car (code-reader-session-live-sections view))))
            (should (equal (plist-get before :start-line) 10))
            (should (equal (plist-get before :end-line) 12))
            (with-current-buffer source
              (save-excursion
                (goto-char (point-min))
                (insert "new first line\nnew second line\n")))
            (let ((after (car (code-reader-session-live-sections view))))
              (should (equal (plist-get after :start-line) 12))
              (should (equal (plist-get after :end-line) 14))
              (with-current-buffer source
                (goto-char (code-reader-test--line-pos source 12))
                (should (equal (buffer-substring-no-properties
                                (line-beginning-position)
                                (line-end-position))
                               "line 010")))
              (should (equal (plist-get after :id) "map-1-s1")))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-result-drops-invalid-sections ()
  "Sections whose range is not inside the file are not mapped to markers."
  (let* ((source (code-reader-test--source-buffer 5))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "inv-1")
          (code-reader-session-handle-event
           (code-reader-test--result
            "inv-1"
            (list (code-reader-test--section "inv-1-s1" 2 3 "ok" "ok")
                  (code-reader-test--section "inv-1-s2" 4 2 "reversed" "bad"))))
          (should (= (length (code-reader-view-sections view)) 1))
          (should (equal (plist-get (car (code-reader-view-sections view)) :id) "inv-1-s1")))
      (code-reader-session-dispose view)
      (kill-buffer source))))

;;; Stale detection

(ert-deftest code-reader-test-edits-do-not-expire-the-explanation ()
  "An edit leaves a ready explanation in place, with no stale notice, until it is refreshed."
  (let* ((source (code-reader-test--source-buffer 8))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-status view) 'ready)
          (with-current-buffer source
            (goto-char (point-min))
            (insert "changed\n"))
          (should (eq (code-reader-view-status view) 'ready))
          (should-not (string-match-p "stale" (code-reader-ui-header-string view))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

;;; Request building

(ert-deftest code-reader-test-request-widened-absolute-lines ()
  "The request carries the whole widened buffer and absolute line numbers."
  (let* ((dir (make-temp-file "code-reader-req-" t))
         (file (expand-file-name "lisp/foo.el" dir))
         (buffer nil))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" dir) t)
          (make-directory (file-name-directory file) t)
          (with-temp-file file
            (dotimes (i 10) (insert (format "(defun f%d () %d)\n" i i))))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (narrow-to-region (code-reader-test--line-pos buffer 4)
                              (code-reader-test--line-pos buffer 7))
            (goto-char (point-min))
            (let* ((request (code-reader-session-build-request
                             :id "req-1" :task "explain_block"
                             :start-line 4 :end-line 6 :point-pos (point)
                             :use-cache nil))
                   (content (plist-get request :content)))
              (should (equal (plist-get request :type) "explain"))
              (should (equal (plist-get request :id) "req-1"))
              (should (equal (plist-get request :task) "explain_block"))
              (should (string-match-p "f0 " content))
              (should (string-match-p "f9 " content))
              (should (equal (plist-get request :target) '(:start_line 4 :end_line 6)))
              (should (= (plist-get request :point_line) 4))
              (should (equal (plist-get request :language) "emacs-lisp-mode"))
              (should (equal (file-truename (plist-get request :file))
                             (file-truename file)))
              (should (equal (file-truename (plist-get request :project_root))
                             (file-truename dir)))
              (should (eq (plist-get request :use_cache) :false))
              (should (equal (plist-get request :explain_language) code-reader-explain-language))
              (should (equal (plist-get request :timeout) code-reader-timeout))
              (should (eq (plist-get request :model) nil))
              (let ((line (code-reader-transport-encode request)))
                (should (string-match-p "\"model\":null" line))
                (should (string-match-p "\"use_cache\":false" line))))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (widen))
        (kill-buffer buffer))
      (delete-directory dir t))))

(ert-deftest code-reader-test-project-root-prefers-git-marker ()
  "Without projectile, the project root is the nearest directory holding .git."
  (let* ((dir (make-temp-file "code-reader-root-" t))
         (sub (expand-file-name "a/b" dir)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" dir) t)
          (make-directory sub t)
          (let ((root (code-reader-session-project-root (expand-file-name "f.el" sub))))
            (should (equal (file-truename root) (file-truename (file-name-as-directory dir))))))
      (delete-directory dir t))))

;;; Explain targets

(ert-deftest code-reader-test-defun-lines-on-opening-and-body-lines ()
  "The function containing point gives its first and last lines."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun a ()\n  1)\n\n(defun b ()\n  (+ 1\n     2))\n\n(message \"x\")\n")
    (goto-char (point-min))
    (search-forward "(defun b")
    (beginning-of-line)
    (should (equal (code-reader-commands--defun-lines) '(4 . 6)))
    (forward-line 1)
    (should (equal (code-reader-commands--defun-lines) '(4 . 6)))
    (goto-char (point-min))
    (should (equal (code-reader-commands--defun-lines) '(1 . 2)))
    (goto-char (point-min))
    (forward-line 2)
    (should (null (code-reader-commands--defun-lines)))
    (goto-char (point-min))
    (forward-line 6)
    (should (null (code-reader-commands--defun-lines)))))

(ert-deftest code-reader-test-explain-block-excludes-column-zero-end ()
  "A region that ends at column 0 leaves that last line out of the target."
  (let ((captured nil)
        (transient-mark-mode t)
        (source (code-reader-test--source-buffer 10)))
    (unwind-protect
        (with-current-buffer source
          (cl-letf (((symbol-function 'code-reader-commands--explain)
                     (lambda (task start end _note) (setq captured (list task start end)))))
            (goto-char (code-reader-test--line-pos source 2))
            (set-mark (point))
            (activate-mark)
            (goto-char (code-reader-test--line-pos source 5))
            (code-reader-explain-block)
            (should (equal captured '("explain_block" 2 4)))
            (goto-char (code-reader-test--line-pos source 5))
            (end-of-line)
            (set-mark (code-reader-test--line-pos source 2))
            (activate-mark)
            (code-reader-explain-block)
            (should (equal (cdr captured) '(2 5)))))
      (kill-buffer source))))

(ert-deftest code-reader-test-explain-block-needs-a-region ()
  "Explaining a block without an active region is a user error."
  (let ((transient-mark-mode t)
        (source (code-reader-test--source-buffer 3)))
    (unwind-protect
        (with-current-buffer source
          (deactivate-mark)
          (should-error (code-reader-explain-block) :type 'user-error))
      (kill-buffer source))))

;;; Rendering

(ert-deftest code-reader-test-render-canned-result ()
  "A canned result renders its summary, section headings with properties and lists."
  (let* ((source (code-reader-test--source-buffer 12))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "rend-1"
                (code-reader-view-status view) 'queued
                (code-reader-view-task view) "explain_block")
          (code-reader-session-handle-event
           (code-reader-test--result
            "rend-1"
            (list (code-reader-test--section "rend-1-s1" 3 5 "Gán giá trị" "First explanation.")
                  (code-reader-test--section "rend-1-s2" 9 9 "Second" "Second explanation."))))
          (should (eq (code-reader-view-status view) 'ready))
          (let ((buffer (code-reader-view-explanation-buffer view)))
            (with-current-buffer buffer
              (should (derived-mode-p 'code-reader-explanation-mode))
              (should (string-match-p "T\u00f3m t\u1eaft" (buffer-string)))
              (should (string-match-p "Lines 3–5 · Gán giá trị" (buffer-string)))
              (should (string-match-p "Lines 9–9 · Second" (buffer-string)))
              (should (string-match-p "First explanation\\." (buffer-string)))
              (should (string-match-p "Dependencies" (buffer-string)))
              (should (string-match-p "\\[context_truncated\\] context was cut" (buffer-string)))
              (let ((heading (code-reader-test--heading-pos view "rend-1-s1")))
                (should heading)
                (goto-char heading)
                (should (looking-at "\\* Lines 3–5 · Gán giá trị"))
                (should (markerp (plist-get (car (code-reader-view-sections view)) :exp-start))))
              (should (string-match-p "ready" header-line-format))
              (should (string-match-p "explain_block\\|block" header-line-format)))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-active-highlight-covers-one-section ()
  "Highlighting one section does not spill into the sections rendered after it."
  (let* ((source (code-reader-test--source-buffer 12))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "hl-1"
                (code-reader-view-status view) 'queued
                (code-reader-view-task view) "explain_file")
          (code-reader-session-handle-event
           (code-reader-test--result
            "hl-1"
            (list (code-reader-test--section "hl-1-s1" 1 3 "First" "First explanation.")
                  (code-reader-test--section "hl-1-s2" 5 8 "Second" "Second explanation.")
                  (code-reader-test--section "hl-1-s3" 10 11 "Third" "Third explanation."))))
          (let* ((sections (code-reader-view-sections view))
                 (first (nth 0 sections))
                 (second (nth 1 sections))
                 (buffer (code-reader-view-explanation-buffer view)))
            (should (<= (marker-position (plist-get first :exp-end))
                        (marker-position (plist-get second :exp-start))))
            (code-reader-sync--highlight-active view first)
            (with-current-buffer buffer
              (should code-reader-highlight--active-marks)
              (should (cl-every (lambda (ov)
                                  (< (overlay-start ov) (marker-position (plist-get second :exp-start))))
                                code-reader-highlight--active-marks)))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-key-guide-shows-on-entering-explanation ()
  "Moving from the source pane into the explanation pane shows the key guide below it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (progn
          (select-window src-win)
          (setq code-reader-guide--last-window src-win)
          (select-window exp-win)
          (code-reader-guide--post-command)
          (should code-reader-guide--shown)
          (should (eq (window-buffer (code-reader-chat-panel-window))
                      (get-buffer code-reader-guide-buffer-name)))
          (should (= (nth 1 (window-edges (code-reader-chat-panel-window)))
                     (nth 3 (window-edges exp-win))))
          (should (string-match-p "jump to the source"
                                  (with-current-buffer (window-buffer (code-reader-chat-panel-window))
                                    (buffer-string)))))
      (code-reader-guide-hide))))

(ert-deftest code-reader-test-key-guide-hides-on-any-key-in-the-explanation ()
  "Any key typed in the explanation hides the guide, even one that leaves the cursor where it was."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (progn
          (select-window src-win)
          (setq code-reader-guide--last-window src-win)
          (select-window exp-win)
          (code-reader-guide--post-command)
          (should code-reader-guide--shown)
          ;; A key that does not move the cursor, such as m with no picture on screen.
          (code-reader-guide--post-command)
          (should-not code-reader-guide--shown)
          (should-not (code-reader-chat-panel-window)))
      (code-reader-guide-hide))))

(ert-deftest code-reader-test-key-guide-hides-while-moving-inside-explanation ()
  "A command in the explanation pane hides the guide; re-entering shows it again."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (progn
          (select-window src-win)
          (setq code-reader-guide--last-window src-win)
          (select-window exp-win)
          (code-reader-guide--post-command)
          (should code-reader-guide--shown)
          ;; Moving the cursor inside the explanation pane hides it.
          (with-current-buffer (window-buffer exp-win) (goto-char (point-min)))
          (code-reader-guide--post-command)
          (should-not code-reader-guide--shown)
          ;; Back to the source, then into the explanation again.
          (select-window src-win)
          (code-reader-guide--post-command)
          (select-window exp-win)
          (code-reader-guide--post-command)
          (should code-reader-guide--shown)
          ;; Leaving for the source hides it.
          (select-window src-win)
          (code-reader-guide--post-command)
          (should-not code-reader-guide--shown))
      (code-reader-guide-hide))))

(ert-deftest code-reader-test-layout-installs-the-key-guide ()
  "Opening the layout installs the post-command hooks in both panes."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (progn
          (code-reader-commands--show view)
          (dolist (buffer (list source (code-reader-view-explanation-buffer view)))
            (with-current-buffer buffer
              (should (memq #'code-reader-guide--post-command post-command-hook))
              (should (memq #'code-reader-sync--post-command post-command-hook)))))
      ;; Opening the layout installs the global scroll hook.  Remove it so that
      ;; the tests that run after this one do not get scroll events.
      (remove-hook 'window-scroll-functions #'code-reader-sync--on-window-scroll))))

(ert-deftest code-reader-test-cursor-sync-runs-when-the-source-hook-is-shadowed ()
  "Cursor sync still runs when the source buffer's local `post-command-hook' omits the global value."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer source
      (setq-local post-command-hook (list #'ignore)))
    (code-reader-commands--install-pane-hooks view)
    (unwind-protect
        (progn
          (with-current-buffer source
            (goto-char (code-reader-test--line-pos source 42))
            (run-hooks 'post-command-hook))
          (should (timerp (code-reader-view-point-timer view)))
          (should (= (code-reader-view-last-point view)
                     (with-current-buffer source (point)))))
      (when (timerp (code-reader-view-point-timer view))
        (cancel-timer (code-reader-view-point-timer view))))))

(ert-deftest code-reader-test-key-guide-table-lists-the-keys ()
  "The key guide is a table with a Go to / Actions header and the pane's keys."
  (let ((text (mapconcat #'substring-no-properties (code-reader-guide--lines) "\n")))
    (should (string-match-p "Go to.*Actions" text))
    (should (string-match-p "RET / click: jump to the source" text))
    (should (string-match-p ", v / click: show the diagram on this line" text))
    (should (string-match-p ", g: refresh the explanation" text))
    (should (string-match-p ", c: cancel the running request" text))
    (should (string-match-p ", r: refresh this section" text))
    (should (string-match-p ", t / , q: toggle the pane / close the reader" text))
    (should (string-match-p ", p: copy the cache file path" text))
    (should (string-match-p ", d: delete the question or answer at point" text))
    (should (string-match-p ", s: explain this section in detail" text))
    (should (string-match-p ", o: export the explanations to a zip" text))
    (should (string-match-p ", i: import explanations from a zip" text))
    (should (= (length (code-reader-guide--lines)) (+ 2 (length code-reader-guide-rows))))
    ;; The whole table fits in the bottom panel.
    (should (<= (length (code-reader-guide--lines)) code-reader-chat-lines))))

(ert-deftest code-reader-test-comma-is-the-leader-in-both-panes ()
  "The comma opens the key menu in the explanation pane and in a picture."
  (should (eq (lookup-key code-reader-explanation-mode-map ",") #'code-reader-guide-leader))
  (should (eq (lookup-key code-reader-diagram-mode-map ",") #'code-reader-diagram-leader)))

(ert-deftest code-reader-test-explanation-letters-are-under-the-comma ()
  "Each letter key of the explanation pane is in its leader map, and none is bound on its own,
so that evil's motion keys keep their letters."
  (dolist (pair '(("a" . code-reader-chat-focus) ("v" . code-reader-diagram-show-at-point)
                  ("g" . code-reader-refresh) ("r" . code-reader-refresh-section)
                  ("c" . code-reader-cancel) ("t" . code-reader-toggle-panel)
                  ("q" . code-reader-close) ("p" . code-reader-copy-cache-path)
                  ("d" . code-reader-delete-question) ("D" . code-reader-explain-detail)
                  ("s" . code-reader-explain-section-detail) ("S" . code-reader-summarize-questions)
                  ("C" . code-reader-collapse-all) ("m" . code-reader-diagram-toggle-split)
                  ("o" . code-reader-export-cache) ("i" . code-reader-import-cache)
                  ("h" . code-reader-sync-go-to-source) ("j" . code-reader-chat-go-to-box)))
    (should (eq (lookup-key code-reader-explanation-leader-map (car pair)) (cdr pair)))
    (should-not (eq (lookup-key code-reader-explanation-mode-map (car pair)) (cdr pair)))))

(ert-deftest code-reader-test-picture-letters-are-under-the-comma ()
  "Each letter key of a picture is in its leader map, and none is bound on its own."
  (dolist (pair '(("q" . code-reader-diagram-back) ("e" . code-reader-diagram-open-source)
                  ("a" . code-reader-diagram-ask) ("c" . code-reader-diagram-change)
                  ("x" . code-reader-diagram-export-github) ("D" . code-reader-diagram-toggle-diff)
                  ("m" . code-reader-diagram-toggle-split) ("o" . code-reader-export-cache)
                  ("i" . code-reader-import-cache) ("h" . code-reader-diagram-go-to-source)))
    (should (eq (lookup-key code-reader-diagram-leader-map (car pair)) (cdr pair)))
    (should-not (eq (lookup-key code-reader-diagram-mode-map (car pair)) (cdr pair)))))

(ert-deftest code-reader-test-comma-shows-the-explanation-key-guide-and-arms-the-letters ()
  "The comma in the explanation pane shows the key guide, and the key after it is read from the leader map."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (select-window exp-win)
    (unwind-protect
        (progn
          (code-reader-guide-leader)
          (should code-reader-guide--shown)
          (should (eq (lookup-key overriding-terminal-local-map "v")
                      #'code-reader-diagram-show-at-point)))
      (setq overriding-terminal-local-map nil))))

(ert-deftest code-reader-test-comma-in-a-picture-shows-its-keys-and-arms-the-letters ()
  "The comma in a picture shows its key table, and the key after it is read from the leader map."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,_window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (code-reader-diagram-leader)
                  (should (window-live-p code-reader-diagram--keys-window))
                  (should (eq (lookup-key overriding-terminal-local-map "x")
                              #'code-reader-diagram-export-github)))
              (setq overriding-terminal-local-map nil)
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-copy-cache-path-shows-and-copies-the-path ()
  "The p key shows the explanation's cache file, and copies its path to the kill ring and clipboard."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((copied nil)
          (path "/tmp/cache/dotfiles-3f9a2c/lisp/sample.el/whole-file-English-abcd1234.org"))
      (setf (code-reader-view-cache-path view) path)
      (cl-letf (((symbol-function 'code-reader-commands--copy-to-clipboard)
                 (lambda (text) (setq copied text))))
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (code-reader-copy-cache-path)))
      (should (equal (car kill-ring) path))
      (should (equal copied path)))
    (setf (code-reader-view-cache-path view) nil)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-error (code-reader-copy-cache-path) :type 'user-error))))

(ert-deftest code-reader-test-chat-box-sits-under-the-explanation ()
  "The bottom panel, which holds the question box, sits directly below the explanation when shown."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (should-not (code-reader-chat--window view))
    (code-reader-chat-show view exp-win)
    (let ((panel (code-reader-chat--window view)))
      (should (window-live-p panel))
      (should (= (nth 1 (window-edges panel)) (nth 3 (window-edges exp-win))))
      (should (eq (window-buffer panel) (code-reader-chat--buffer-of view)))
      ;; The key table must fit the panel, or it would be cut off.
      (should (<= (code-reader-guide--height) code-reader-chat-lines))
      (code-reader-ui-hide-panel view)
      (should-not (code-reader-chat--window view))
      (should-not (window-live-p panel)))))

(ert-deftest code-reader-test-window-moves-skip-the-panel ()
  "SPC w j from the explanation goes to the picture below the panel, not into the panel.
Moving back up from the picture skips the panel too.  `, j' still reaches the panel."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((code-reader-chat-lines 3)
          (picture-buffer (get-buffer-create " *code-reader-test picture*")))
      (unwind-protect
          (let ((picture (split-window exp-win nil 'below)))
            (set-window-buffer picture picture-buffer)
            ;; Layout, top to bottom: explanation, panel, picture.
            (code-reader-chat-show view exp-win)
            (let ((panel (code-reader-chat-panel-window)))
              (should (window-live-p panel))
              (should (eq (window-buffer panel) (code-reader-chat--buffer-of view)))
              (select-window exp-win)
              (windmove-down)
              (should (eq (selected-window) picture))
              (select-window picture)
              (windmove-up)
              (should (eq (selected-window) exp-win))
              (select-window exp-win)
              (code-reader-chat-go-to-box)
              (should (eq (selected-window) panel))))
        (code-reader-chat-hide view)
        (kill-buffer picture-buffer)))))

(ert-deftest code-reader-test-key-table-is-shown-only-while-the-cursor-is-in-the-explanation ()
  "The bottom panel shows the key table on entering the explanation, and goes away once the
cursor moves in it.  Then the explanation takes the whole column again."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setq code-reader-guide--last-window src-win)
    (select-window exp-win)
    (code-reader-guide--post-command)
    (should code-reader-guide--shown)
    (should (eq (window-buffer (code-reader-chat--window view))
                (get-buffer code-reader-guide-buffer-name)))
    (with-current-buffer (window-buffer exp-win) (goto-char (point-min)))
    (code-reader-guide--post-command)
    (should-not code-reader-guide--shown)
    (should-not (code-reader-chat-panel-window))
    (should (= (nth 3 (window-edges exp-win)) (nth 3 (window-edges src-win))))))

(ert-deftest code-reader-test-leaving-the-panel-hides-it ()
  "Selecting the explanation again, after the question box was used, hides the panel."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-commands--install-pane-hooks view)
    (code-reader-chat-focus)
    (should (code-reader-chat-panel-window))
    (select-window exp-win)
    (code-reader-guide--post-command)
    (should-not (code-reader-chat-panel-window))
    (should (= (nth 3 (window-edges exp-win)) (nth 3 (window-edges src-win))))))

(ert-deftest code-reader-test-selecting-the-panel-shows-the-question-box ()
  "Selecting the panel while the key table is in it clears the table and shows the
question box, and what is typed in the box is not moved by the hook."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-commands--install-pane-hooks view)
    (setq code-reader-guide--last-window src-win)
    (select-window exp-win)
    (code-reader-guide--post-command)
    (should code-reader-guide--shown)
    (select-window (code-reader-chat-panel-window))
    (code-reader-guide--post-command)
    (let ((box (code-reader-chat--buffer-of view)))
      (should-not code-reader-guide--shown)
      (should (eq (window-buffer (code-reader-chat-panel-window)) box))
      (should (eq (current-buffer) box))
      (with-current-buffer box (insert "abc") (goto-char (point-min)))
      (code-reader-guide--post-command)
      (should (= (with-current-buffer box (point)) (point-min)))
      (should (equal (with-current-buffer box (buffer-string)) "abc")))))

(ert-deftest code-reader-test-chat-header-names-the-highlighted-section ()
  "The question box says which lines the next question is about."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (should (string-match-p "About lines 11–30 · Setup"
                            (with-current-buffer (code-reader-chat--buffer-of view) header-line-format)))))

(ert-deftest code-reader-test-chat-sends-all-typed-text-wherever-point-is ()
  "Text typed in the box survives a redraw, and is sent whole even when point is at its start."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect)
                     (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send)
                     (lambda (request) (setq sent request))))
            (with-current-buffer (code-reader-chat--buffer-of view)
              (insert "what is DISTINCT?")
              (code-reader-chat-refresh view)
              (should (equal (code-reader-chat--input-text) "what is DISTINCT?"))
              (goto-char (point-min))
              (insert "Q: ")
              (code-reader-chat-send)
              (should (equal (plist-get sent :question) "Q: what is DISTINCT?"))
              (should (equal (code-reader-chat--input-text) ""))))
        (setq code-reader-chat--pending nil)))))

(ert-deftest code-reader-test-chat-question-is-a-follow-up-with-its-own-view ()
  "A question becomes a follow_up request for the section's lines, on a view of its own."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let* ((section (code-reader-session-section-by-id view "w-s2"))
           (request (code-reader-chat--request view section "Why?" "chat-1"))
           (target (plist-get request :target)))
      (should (equal (plist-get request :task) "follow_up"))
      (should (equal (plist-get request :question) "Why?"))
      (should (string-suffix-p "#chat-chat-1" (plist-get request :view)))
      (should (equal (plist-get target :start_line) 11))
      (should (equal (plist-get target :end_line) 30)))))

(ert-deftest code-reader-test-chat-answer-is-nested-under-its-section ()
  "An answer is a question nested under the section it was asked about."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setq code-reader-chat--pending (list (cons "chat-a" view)))
    (should-not (code-reader-chat-handle-event (list :type "result" :id "other-id")))
    (should (code-reader-chat-handle-event
             (code-reader-test--result
              "chat-a"
              (code-reader-test--with-followup code-reader-test--window-sections "w-s2"
                                               "Why?" "Because the tests say so.")
              :task "follow_up" :question "Why?" :answer "Because the tests say so."
              :target (list :start_line 11 :end_line 30))))
    (should-not code-reader-chat--pending)
    (should (equal (plist-get (code-reader-session-section-by-id view "w-s2") :id) "w-s2"))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "\\*\\* Question: Why\\?" (buffer-string)))
      (should (string-match-p "Because the tests say so\\." (buffer-string)))
      ;; The section is opened so the new question is in view. Its answer stays folded.
      (should-not (invisible-p (code-reader-test--text-pos "** Question: Why?")))
      (should (invisible-p (code-reader-test--text-pos "Because the tests say so."))))))

(ert-deftest code-reader-test-answer-keeps-the-cursor-where-it-was ()
  "An answer redraws the explanation, and the cursor stays on the line it was on."
  (let ((sections (list (code-reader-test--section "k-s1" 1 10 "One" "a1\na2\na3")
                        (code-reader-test--section "k-s2" 11 20 "Two" "b1\nb2\nb3"))))
    (code-reader-test--with-panes 30 sections
      (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "k-s2"))
      ;; The reader opens the second section and puts the cursor on its second line.
      (with-selected-window exp-win
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (goto-char (code-reader-test--heading-pos view "k-s2"))
          (org-cycle)
          (goto-char (code-reader-test--text-pos "b2"))
          (set-window-point exp-win (point))))
      (set-window-start exp-win (code-reader-test--heading-pos view "k-s1") t)
      ;; The question is about the section the cursor is in.
      (setq code-reader-chat--pending (list (cons "chat-k" view)))
      (should (code-reader-chat-handle-event
               (code-reader-test--result
                "chat-k"
                (code-reader-test--with-followup sections "k-s2" "Why?" "Because.")
                :task "follow_up" :question "Why?" :answer "Because."
                :target (list :start_line 11 :end_line 20))))
      ;; The cursor is still on its line, and in view after a real redisplay.
      (should (equal (code-reader-test--line-at exp-win (window-point exp-win)) "  b2"))
      (should (code-reader-ui--point-in-window-p (window-point exp-win) exp-win)))))

(ert-deftest code-reader-test-chat-focus-moves-to-the-question-box ()
  "The `, a' key in the explanation pane moves to the question box."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (select-window exp-win)
    (code-reader-chat-focus)
    (should (eq (selected-window) (code-reader-chat--window view)))))

(ert-deftest code-reader-test-chat-go-to-box-keeps-the-subject ()
  "The comma then j moves to the question box, and keeps the subject the box is set to."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer (code-reader-chat--ensure-buffer view)
      (setq code-reader-chat--subject (list :changed-files t)))
    (select-window exp-win)
    (code-reader-chat-go-to-box)
    (should (eq (selected-window) (code-reader-chat--window view)))
    (with-current-buffer (code-reader-chat--buffer-of view)
      (should (equal code-reader-chat--subject (list :changed-files t))))))

(ert-deftest code-reader-test-chat-send-sends-the-question-and-clears-the-box ()
  "RET in the question box sends the question about the highlighted section, then clears the box."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect)
                     (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send)
                     (lambda (request) (setq sent request))))
            (with-current-buffer (code-reader-chat--buffer-of view)
              (goto-char (point-max))
              (insert "Explain more about this?")
              (code-reader-chat-send)
              (should (equal (plist-get sent :task) "follow_up"))
              (should (equal (plist-get sent :question) "Explain more about this?"))
              (should (= (length code-reader-chat--pending) 1))
              (should (equal (code-reader-chat--input-text) ""))))
        (setq code-reader-chat--pending nil)))))

(ert-deftest code-reader-test-jump-from-explanation-moves-the-source-window ()
  "A jump started in the explanation pane moves the source window, not only the buffer point."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-point src-win (code-reader-test--line-pos source 150))
    (select-window exp-win)
    (code-reader-sync-jump view "w-s2")
    (should (eq (selected-window) exp-win))
    (should (= (with-current-buffer source (line-number-at-pos (window-point src-win) t)) 11))
    (should (= (with-current-buffer source (line-number-at-pos (point) t)) 11))
    (should (<= (window-start src-win) (code-reader-test--line-pos source 11)))))

(ert-deftest code-reader-test-active-section-is-a-fringe-bar-not-a-background ()
  "The active section is one fringe bar per line, and no overlay changes the text's face."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (let* ((buffer (code-reader-view-explanation-buffer view))
           (marks (buffer-local-value 'code-reader-highlight--active-marks buffer)))
      (should (> (length marks) 0))
      (dolist (ov marks)
        (should-not (overlay-get ov 'face))
        (should (eq (car (get-text-property 0 'display (overlay-get ov 'before-string))) 'left-fringe))))))

(ert-deftest code-reader-test-redraw-keeps-one-set-of-marks ()
  "Redrawing the explanation keeps one set of marks on the active section, and none are left behind."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (let* ((buffer (code-reader-view-explanation-buffer view))
           (count (length (buffer-local-value 'code-reader-highlight--active-marks buffer))))
      (code-reader-ui-render view t)
      (should (= (length (buffer-local-value 'code-reader-highlight--active-marks buffer)) count))
      (should (= (length (with-current-buffer buffer
                           (cl-remove-if-not (lambda (ov) (overlay-get ov 'code-reader))
                                             (overlays-in (point-min) (point-max)))))
                 count)))))

(ert-deftest code-reader-test-clearing-the-active-marks-removes-them ()
  "Clearing the active section removes every mark from the explanation buffer."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (let ((buffer (code-reader-view-explanation-buffer view)))
      (code-reader-highlight-clear-active buffer)
      (should-not (buffer-local-value 'code-reader-highlight--active-marks buffer))
      (should-not (with-current-buffer buffer
                    (cl-some (lambda (ov) (overlay-get ov 'code-reader))
                             (overlays-in (point-min) (point-max))))))))

(ert-deftest code-reader-test-leaving-the-panes-clears-the-source-marks ()
  "Hiding or closing the explanation removes the fringe bars from the source buffer."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync-jump view "w-s2")
    (should (buffer-local-value 'code-reader-highlight--source-marks source))
    (code-reader-ui-hide-panel view)
    (should-not (buffer-local-value 'code-reader-highlight--source-marks source))
    (code-reader-ui-open view)
    (code-reader-sync-jump view "w-s2")
    (should (buffer-local-value 'code-reader-highlight--source-marks source))
    (code-reader-ui-close view)
    (should-not (buffer-local-value 'code-reader-highlight--source-marks source))))

(ert-deftest code-reader-test-entering-the-explanation-does-not-move-the-source ()
  "Showing the key guide on entering the explanation does not scroll the source.
A genuine scroll of the explanation still does."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync-jump view "w-s2")
    ;; The explanation is scrolled to another section, and the scroll sync follows it.
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s4"))
    (code-reader-sync-explanation-scrolled view)
    (let ((source-start (window-start src-win)))
      (setq code-reader-guide--last-window src-win)
      (select-window exp-win)
      (code-reader-guide--post-command)
      (should code-reader-guide--shown)
      (code-reader-sync-explanation-scrolled view)
      (should (= (window-start src-win) source-start))
      ;; A genuine scroll of the explanation moves the source to the section at its top.
      (set-window-start exp-win (code-reader-test--heading-pos view "w-s6"))
      (code-reader-sync-explanation-scrolled view)
      (should (= (window-start src-win) (code-reader-test--line-pos source 101))))
    (code-reader-guide-hide)))

(ert-deftest code-reader-test-entering-the-explanation-puts-the-cursor-on-the-highlighted-section ()
  "Moving from the source into the explanation puts the cursor on the highlighted section.
The key guide shows for that move, and the next key typed in the explanation hides it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((src-win (code-reader-ui-source-window view)))
      (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
      (set-window-point exp-win (code-reader-test--heading-pos view "w-s1"))
      (setq code-reader-guide--last-window src-win)
      (select-window exp-win)
      (code-reader-guide--post-command)
      (should (= (window-point exp-win) (code-reader-test--heading-pos view "w-s2")))
      (should code-reader-guide--shown)
      ;; The next command, in the explanation pane, hides the guide.
      (code-reader-guide--post-command)
      (should-not code-reader-guide--shown))
    (code-reader-guide-hide)))

(ert-deftest code-reader-test-clicking-into-the-explanation-keeps-the-click-point ()
  "A click that enters the explanation keeps the cursor where it was pressed."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((src-win (code-reader-ui-source-window view))
          (pressed (code-reader-test--heading-pos view "w-s1")))
      (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
      (set-window-point exp-win pressed)
      (setq code-reader-guide--last-window src-win)
      (select-window exp-win)
      (let ((last-command-event (list 'mouse-1 (list exp-win 1 '(1 . 1) 0))))
        (code-reader-guide--post-command))
      (should (= (window-point exp-win) pressed)))
    (code-reader-guide-hide)))

(ert-deftest code-reader-test-entering-the-explanation-scrolls-to-a-highlighted-section-out-of-view ()
  "When the highlighted section is out of view, entering the explanation shows it at the top.
Sections are folded to one line each, so thirty of them are more than the pane shows."
  (let ((many (cl-loop for i from 1 to 30
                       collect (code-reader-test--section (format "m-s%d" i) (* 2 i) (* 2 i)
                                                          (format "Title %d" i) "Text."))))
    (code-reader-test--with-panes 100 many
      (let ((src-win (code-reader-ui-source-window view)))
        (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "m-s30"))
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (set-window-start exp-win (point-min) t)
          (set-window-point exp-win (point-min)))
        (setq code-reader-guide--last-window src-win)
        (select-window exp-win)
        (code-reader-guide--post-command)
        (should (= (window-start exp-win) (code-reader-test--heading-pos view "m-s30")))
        (should (= (window-point exp-win) (code-reader-test--heading-pos view "m-s30"))))
      (code-reader-guide-hide))))

;;; Saved explanations

(defun code-reader-test--saved-file (project-root state key model)
  "Write a saved whole-file explanation of lisp/sample.el, where the engine writes it.
It goes under PROJECT-ROOT's folder in STATE's cache, in the file's path, in the folder
of the file's content (its blob id, as the file is on disk now), with KEY and MODEL in
its header.  Return its path."
  (let* ((file (expand-file-name "lisp/sample.el" project-root))
         (blob (with-temp-buffer
                 (insert-file-contents file)
                 (code-reader-cache--blob (buffer-string))))
         (folder (expand-file-name blob
                                   (expand-file-name "lisp/sample.el"
                                                     (expand-file-name (code-reader-cache-project-folder project-root)
                                                                       (expand-file-name "cache/" state)))))
         (path (expand-file-name (format "whole-file-English-%s.org" (substring key 0 8)) folder)))
    (make-directory folder t)
    (with-temp-file path
      (insert (format "#+TITLE: lisp/sample.el\n#+PROJECT: %s\n#+KEY: %s\n#+MODEL: %s\n"
                      project-root key model)
              "#+STARTUP: overview\n#+OPTIONS: ^:nil\n\n"
              "* Summary\n  :PROPERTIES:\n  :KIND: summary\n  :END:\n  A saved summary.\n\n"
              "* Lines 1–2 · Greet\n  :PROPERTIES:\n  :KIND: section\n  :SECTION_ID: saved-s1\n"
              "  :LINES: 1-2\n  :END:\n  A saved explanation.\n\n"))
    path))

(defmacro code-reader-test--with-saved-project (model-var &rest body)
  "Run BODY in a project with a source file, and a state directory that holds a saved explanation.
Binds `root', `file', `state', `key', `saved' (the saved file's path) and `buffer',
where the saved explanation's header names MODEL-VAR's value."
  (declare (indent 1))
  `(let* ((tmp (file-name-as-directory (make-temp-file "cr-saved-" t)))
          (root (directory-file-name (file-truename (expand-file-name "project" tmp))))
          (file (expand-file-name "lisp/sample.el" root))
          (state (file-name-as-directory (expand-file-name "state" tmp)))
          (key (make-string 64 ?b))
          (code-reader-state-directory state)
          (code-reader-explain-language "English")
          (code-reader-model nil)
          (buffer nil)
          (view nil)
          (saved-config (current-window-configuration))
          (sync-hook-present (memq #'code-reader-sync--on-window-scroll window-scroll-functions)))
     (unwind-protect
         (progn
           (make-directory (expand-file-name ".git" root) t)
           (make-directory (file-name-directory file) t)
           (with-temp-file file (insert "(defun a ())\n(defun b ())\n"))
           (let ((saved (code-reader-test--saved-file root state key ,model-var)))
             (setq buffer (find-file-noselect file))
             ,@body))
       (set-window-configuration saved-config)
       ;; Opening the pane installs the scroll sync for the whole session; take it back out,
       ;; so that the tests that follow see the scroll hook exactly as they did before.
       (unless sync-hook-present
         (remove-hook 'window-scroll-functions #'code-reader-sync--on-window-scroll))
       (when view (code-reader-session-dispose view))
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (delete-directory tmp t))))

(ert-deftest code-reader-test-cache-project-folder-matches-the-engine ()
  "The folder name is the one the engine gives the same project (`project_folder' in cache.py)."
  (should (equal (code-reader-cache-project-folder "/home/me/dotfiles") "dotfiles-ff7dbe"))
  (should (equal (code-reader-cache-project-folder "/Users/x/My Project!") "My-Project-8e8f06")))

(ert-deftest code-reader-test-open-shows-a-saved-explanation-and-only-syncs-it ()
  "Opening a file whose explanation is saved shows it at once.  The engine is asked
only to sync the explanation's Changed files list with the store, never to explain."
  (code-reader-test--with-saved-project "default"
    (let ((sent nil))
      (cl-letf (((symbol-function 'code-reader-transport-connect)
                 (lambda (callback) (funcall callback nil)))
                ((symbol-function 'code-reader--send)
                 (lambda (request) (push request sent))))
        (with-current-buffer buffer (code-reader-open)))
      (setq view (code-reader-session-view-of buffer))
      (should (eq (code-reader-view-status view) 'cached))
      (should (equal (code-reader-view-explanation-key view) key))
      (should (equal (code-reader-view-cache-path view) saved))
      (should (equal (plist-get (car (code-reader-view-sections view)) :id) "saved-s1"))
      (should (equal (code-reader-view-task view) "explain_file"))
      (should (equal (mapcar (lambda (request) (plist-get request :task)) sent) '("sync_changed")))
      (should (equal (plist-get (car sent) :explanation_key) key))
      (should (equal (plist-get (car sent) :content) ""))
      (setq code-reader-session--sync-requests nil))))

(defun code-reader-test--sync-ids ()
  "Return the ids of the syncs the engine has not answered yet."
  (mapcar #'car code-reader-session--sync-requests))

(ert-deftest code-reader-test-open-of-a-file-already-shown-syncs-it-and-explains-nothing ()
  "Opening again a file whose explanation is on screen syncs its list, and explains nothing.
A file whose explanation is still being written is left alone."
  (code-reader-test--with-saved-project "default"
    (cl-letf (((symbol-function 'code-reader-transport-connect)
               (lambda (callback) (funcall callback nil)))
              ((symbol-function 'code-reader--send) #'ignore))
      (with-current-buffer buffer (code-reader-open)))
    (setq view (code-reader-session-view-of buffer))
    (setq code-reader-session--sync-requests nil)
    (let ((sent nil))
      (cl-letf (((symbol-function 'code-reader-transport-connect)
                 (lambda (callback) (funcall callback nil)))
                ((symbol-function 'code-reader--send)
                 (lambda (request) (push request sent)))
                ((symbol-function 'code-reader-explain-file)
                 (lambda () (error "The file must not be explained again"))))
        (with-current-buffer buffer (code-reader-open))
        (should (equal (mapcar (lambda (request) (plist-get request :task)) sent) '("sync_changed")))
        (setq sent nil)
        (setf (code-reader-view-status view) 'running)
        (with-current-buffer buffer (code-reader-open))
        (should-not sent)))
    (setq code-reader-session--sync-requests nil)))

(ert-deftest code-reader-test-sync-needs-an-explanation-to-sync ()
  "A view with no explanation yet sends no sync."
  (let ((sent nil))
    (cl-letf (((symbol-function 'code-reader-transport-connect)
               (lambda (callback) (funcall callback nil)))
              ((symbol-function 'code-reader--send)
               (lambda (request) (push request sent))))
      (code-reader-session-sync-changed
       (code-reader-view--create :file "/nonexistent/x.el" :project-root "/nonexistent"
                                 :source-buffer (current-buffer))))
    (should-not sent)
    (should-not code-reader-session--sync-requests)))

(ert-deftest code-reader-test-sync-is-only-for-a-whole-file-explanation ()
  "An explanation of part of the file has no Changed files list, so no sync is sent for it."
  (let ((sent nil))
    (cl-letf (((symbol-function 'code-reader-transport-connect)
               (lambda (callback) (funcall callback nil)))
              ((symbol-function 'code-reader--send)
               (lambda (request) (push request sent))))
      (code-reader-session-sync-changed
       (code-reader-view--create :file "/nonexistent/x.el" :project-root "/nonexistent"
                                 :source-buffer (current-buffer)
                                 :explanation-key (make-string 64 ?c)
                                 :cache-path "/nonexistent/lines-1-2-English-cccccccc.org")))
    (should-not sent)
    (should-not code-reader-session--sync-requests)))

(ert-deftest code-reader-test-a-sync-result-that-changed-the-list-is-drawn-again ()
  "A sync result whose document differs from the one shown replaces it, and is drawn."
  (code-reader-test--with-saved-project "default"
    (cl-letf (((symbol-function 'code-reader-transport-connect)
               (lambda (callback) (funcall callback nil)))
              ((symbol-function 'code-reader--send) #'ignore))
      (with-current-buffer buffer (code-reader-open)))
    (setq view (code-reader-session-view-of buffer))
    (let ((id (car (code-reader-test--sync-ids)))
          (document (code-reader-test--with-changed-files (code-reader-view-document view)
                                                          '("lisp/changed.el") "main")))
      (code-reader-session-handle-event
       (list :type "result" :id id :task "sync_changed" :explanation_key key :cache_path saved
             :document document :sections (code-reader-cache-sections document)))
      (should-not code-reader-session--sync-requests)
      (should (equal (code-reader-view-document view) document))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (string-match-p "^  - changed\\.el$" (buffer-string)))))))

(ert-deftest code-reader-test-a-sync-result-that-changed-nothing-is-not-drawn-again ()
  "A sync whose document is the one already shown leaves the explanation alone."
  (code-reader-test--with-saved-project "default"
    (cl-letf (((symbol-function 'code-reader-transport-connect)
               (lambda (callback) (funcall callback nil)))
              ((symbol-function 'code-reader--send) #'ignore))
      (with-current-buffer buffer (code-reader-open)))
    (setq view (code-reader-session-view-of buffer))
    (let* ((id (car (code-reader-test--sync-ids)))
           (shown (code-reader-view-document view))
           (drawn 0))
      (cl-letf (((symbol-function 'code-reader-ui-render)
                 (lambda (&rest _) (setq drawn (1+ drawn)))))
        (code-reader-session-handle-event
         (list :type "result" :id id :task "sync_changed" :explanation_key key :cache_path saved
               :document shown :sections (code-reader-cache-sections shown))))
      (should-not code-reader-session--sync-requests)
      (should (= drawn 0))
      (should (eq (code-reader-view-document view) shown)))))

(ert-deftest code-reader-test-an-edited-file-has-no-saved-explanation-until-the-engine-makes-one ()
  "An edit gives the text another blob id, so the explanation saved for the old text is not shown."
  (code-reader-test--with-saved-project "default"
    (setq view (code-reader-session-view-for buffer))
    (should (code-reader-cache-find view))
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert ";; an edit\n"))
    (should-not (code-reader-cache-find view))))

(ert-deftest code-reader-test-a-saved-explanation-made-with-another-model-is-not-shown ()
  "A saved explanation made with another model is not shown, so the engine makes a new one."
  (code-reader-test--with-saved-project "sonnet"
    (setq view (code-reader-session-view-for buffer))
    (with-current-buffer buffer
      (should-not (code-reader-cache-find view)))))

;;; Deleting a question

(ert-deftest code-reader-test-d-deletes-the-question-at-point-after-a-yes-or-no ()
  "`, d' asks yes or no.  No sends nothing.  Yes asks the engine to delete the question, and the
answer leaves the pane once the engine has done it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((answered (code-reader-test--with-followup code-reader-test--window-sections
                                                     "w-s2" "Why?" "Because.")))
      (code-reader-session-apply-result view (code-reader-test--result "pane-1" answered))
      (code-reader-ui-render view))
    (should (equal (lookup-key code-reader-explanation-leader-map "d") #'code-reader-delete-question))
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (code-reader-test--text-pos "** Question: Why?"))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-delete-question)))
      (should-not sent)
      (should (string-match-p "\\*\\* Question: Why\\?" (with-current-buffer (code-reader-view-explanation-buffer view)
                                                         (buffer-string))))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (code-reader-test--text-pos "** Question: Why?"))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-delete-question)))
      (should (equal (plist-get sent :task) "delete_question"))
      (should (equal (plist-get sent :question_at) "2026-11-22T10:00:00"))
      (should (equal (plist-get sent :explanation_key) code-reader-test--key))
      (should (= (length code-reader-session--delete-requests) 1))
      (code-reader-session-handle-event
       (code-reader-test--result (plist-get sent :id) code-reader-test--window-sections
                                 :task "delete_question"))
      (should-not code-reader-session--delete-requests)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should-not (string-match-p "Why\\?" (buffer-string)))
        (should (string-match-p "Setup text\\." (buffer-string)))))))

(ert-deftest code-reader-test-d-outside-a-question-says-so-and-asks-nothing ()
  "d on a section heading, or on text that is not a question, is refused without asking."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--heading-pos view "w-s2"))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
        (should-error (code-reader-delete-question) :type 'user-error)))))

;;; Summarising questions

(defconst code-reader-test--summary-sections
  (list (append (code-reader-test--section "sm-s1" 1 2 "Greet" "Greets.")
                (list :detail (list (list 1 "Starts greet.") (list 2 "The docstring."))
                      :line-followups (list (list 1 "Why one?" "Because line one." "2026-11-22T10:01:00")
                                            (list 1 "And why not two?" "Because two is a docstring."
                                                  "2026-11-22T10:02:00")))))
  "A section with two questions about line 1, which the summary tests replace.")

(ert-deftest code-reader-test-S-is-bound-and-the-key-guide-lists-it ()
  "`, S' summarises the questions about the highlighted line or section, and the key guide says so."
  (should (eq (lookup-key code-reader-explanation-leader-map "S") #'code-reader-summarize-questions))
  (let ((text (mapconcat #'substring-no-properties (code-reader-guide--lines) "\n")))
    (should (string-match-p ", S: summarise the questions about this line or section" text))))

(ert-deftest code-reader-test-S-asks-yes-or-no-and-sends-nothing-on-no ()
  "S asks before it replaces the questions, and a no sends nothing."
  (code-reader-test--with-panes 200 code-reader-test--summary-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let ((sent nil) (asked nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                  ((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) nil)))
          (code-reader-summarize-questions)))
      (should (string-match-p "Replace the questions about line 1" asked))
      (should-not sent)
      (should-not code-reader-session--summary-requests))))

(ert-deftest code-reader-test-S-on-a-line-sends_its_questions-and-takes-the-result ()
  "S on a line with its detail on screen sends the summary for that line, and the result replaces its questions."
  (code-reader-test--with-panes 200 code-reader-test--summary-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-summarize-questions)))
      (should (equal (plist-get sent :task) "summarize_questions"))
      (should (= (plist-get sent :line) 1))
      (should (equal (plist-get sent :explanation_key) code-reader-test--key))
      (should (= (length code-reader-session--summary-requests) 1))
      (code-reader-session-handle-event
       (code-reader-test--result
        (plist-get sent :id)
        (list (append (code-reader-test--section "sm-s1" 1 2 "Greet" "Greets.")
                      (list :detail (list (list 1 "Starts greet.") (list 2 "The docstring."))
                            :line-followups (list (list 1 "Why one and two?" "Because they greet."
                                                        "2026-11-22T10:03:00")))))
        :task "summarize_questions" :removed 2))
      (should-not code-reader-session--summary-requests)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (string-match-p "Why one and two\\?" (buffer-string)))
        (should-not (string-match-p "And why not two\\?" (buffer-string)))))))

(ert-deftest code-reader-test-a-refused-summary-is-reported-and-forgotten ()
  "A summary that the engine refuses says why, and the pending request is forgotten."
  (code-reader-test--with-panes 200 code-reader-test--summary-sections
    (code-reader-ui-render view nil nil t)
    (let ((section (code-reader-session-section-by-id view "sm-s1"))
          (sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-session-summarize-questions view section nil)))
      (should (equal (plist-get sent :task) "summarize_questions"))
      (should-not (plist-get sent :line))
      (code-reader-session-handle-event
       (list :type "error" :id (plist-get sent :id) :code "bad_request"
             :message "there are fewer than two questions to summarise here"))
      (should-not code-reader-session--summary-requests))))

(defconst code-reader-test--summary-section-sections
  (list (append (code-reader-test--section "sm-s2" 1 2 "Greet" "Greets.")
                (list :followups (list (list :question "Why greet?" :answer "To say hello."
                                             :created_at "2026-11-22T10:01:00")
                                       (list :question "Who calls it?" :answer "Nobody yet."
                                             :created_at "2026-11-22T10:02:00")))))
  "A section with two questions about the whole section, which a section summary replaces.")

(defun code-reader-test--summary-result (id sections created answer-text)
  "Return the result event of a summary with request ID, SECTIONS and its CREATED time, for the section 1-2."
  (code-reader-test--result id sections :task "summarize_questions" :removed 2 :created_at created
                            :target (list :start_line 1 :end_line 2)
                            :answer answer-text))

(ert-deftest code-reader-test-a-line-summary-puts-point-on-it-and-opens-its-answer ()
  "After a summary of a line's questions, point is on the new question and its answer is in view, though the detail was folded."
  (code-reader-test--with-panes 200 code-reader-test--summary-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-summarize-questions)))
      (code-reader-session-handle-event
       (code-reader-test--result
        (plist-get sent :id)
        (list (append (code-reader-test--section "sm-s1" 1 2 "Greet" "Greets.")
                      (list :detail (list (list 1 "Starts greet.") (list 2 "The docstring."))
                            :line-followups (list (list 1 "Why one and two?" "Because they greet."
                                                        "2026-11-22T10:03:00")))))
        :task "summarize_questions" :removed 2 :created_at "2026-11-22T10:03:00"
        :target (list :start_line 1 :end_line 2)))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (looking-at "^ +Question about line 1 (asked 2026-11-22T10:03:00"))
        (should (= (window-point (code-reader-ui-explanation-window view)) (point)))
        (save-excursion
          (search-forward "Because they greet." nil t)
          (should-not (invisible-p (match-beginning 0))))))))

(ert-deftest code-reader-test-a-section-summary-puts-point-on-its-heading-and-shows-its-answer ()
  "After a summary of the section's questions, point is on the new question's heading and its answer is in view."
  (code-reader-test--with-panes 200 code-reader-test--summary-section-sections
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-session-summarize-questions view (code-reader-session-section-by-id view "sm-s2") nil)))
      (code-reader-session-handle-event
       (code-reader-test--summary-result
        (plist-get sent :id)
        (list (append (code-reader-test--section "sm-s2" 1 2 "Greet" "Greets.")
                      (list :followups (list (list :question "Why greet, and who calls it?"
                                                   :answer "To say hello, and nobody calls it yet."
                                                   :created_at "2026-11-22T10:03:00")))))
        "2026-11-22T10:03:00" nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (looking-at "^\*\* Question: Why greet, and who calls it\\?"))
        (should (= (window-point (code-reader-ui-explanation-window view)) (point)))
        (save-excursion
          (search-forward "To say hello, and nobody calls it yet." nil t)
          (should-not (invisible-p (match-beginning 0))))))))

(ert-deftest code-reader-test-a-summary-progress-keeps-it-pending-until-the-result ()
  "Progress for a summary is not a failure: the request stays pending, and the result still puts point on the new question."
  (code-reader-test--with-panes 200 code-reader-test--summary-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-summarize-questions)))
      (code-reader-session-handle-event
       (list :type "progress" :id (plist-get sent :id) :phase "running" :elapsed_ms 500 :output_chars 0))
      (should (= (length code-reader-session--summary-requests) 1))
      (code-reader-session-handle-event
       (code-reader-test--result
        (plist-get sent :id)
        (list (append (code-reader-test--section "sm-s1" 1 2 "Greet" "Greets.")
                      (list :detail (list (list 1 "Starts greet.") (list 2 "The docstring."))
                            :line-followups (list (list 1 "Why one and two?" "Because they greet."
                                                        "2026-11-22T10:03:00")))))
        :task "summarize_questions" :removed 2 :created_at "2026-11-22T10:03:00"
        :target (list :start_line 1 :end_line 2)))
      (should-not code-reader-session--summary-requests)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (looking-at "^ +Question about line 1 (asked 2026-11-22T10:03:00"))
        (should (= (window-point (code-reader-ui-explanation-window view)) (point)))))))

;;; Detail explanation

(defconst code-reader-test--detail-sections
  (list (append (code-reader-test--section "dt-s1" 1 2 "Greet" "Greets.")
                (list :detail (list (list 1 "Starts greet.")
                                    (list 2 "The docstring."))))
        (code-reader-test--section "dt-s2" 4 5 "Add" "Adds."))
  "Sections for the detail tests.  The first has a detail explanation; the second has none.")

(ert-deftest code-reader-test-D-and-s-are-bound-and-the-key-guide-lists-them ()
  "`, D' explains the whole file in detail, `, s' explains the highlighted section in detail, and the key guide says so."
  (should (eq (lookup-key code-reader-explanation-leader-map "D") #'code-reader-explain-detail))
  (should (eq (lookup-key code-reader-explanation-leader-map "s") #'code-reader-explain-section-detail))
  (let ((text (mapconcat #'substring-no-properties (code-reader-guide--lines) "\n")))
    (should (string-match-p ", D: explain the whole file in detail" text))
    (should (string-match-p ", s: explain this section in detail" text))))

(ert-deftest code-reader-test-D-asks-yes-or-no-and-sends-nothing-on-no ()
  "D asks before it explains the whole file, and a no starts nothing."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((sent nil) (asked nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                    ((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) nil)))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (code-reader-explain-detail))
            (should (string-match-p "Explain every line of the file in detail" asked))
            (should-not sent)
            (should-not code-reader-session--detail-requests)
            (should-not (code-reader-view-detail view)))
        (setq code-reader-session--detail-requests nil)))))

(ert-deftest code-reader-test-D-without-an-explanation-says-so-and-does-not-ask ()
  "D needs an explanation first, so it says so before it asks anything."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setf (code-reader-view-explanation-key view) nil)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should-error (code-reader-explain-detail) :type 'user-error)))))

(ert-deftest code-reader-test-s-explains-only-the-highlighted-section-in-detail ()
  "s sends one explain_detail_section request for the highlighted section's lines alone, without asking."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                    ((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (code-reader-explain-section-detail))
            (should (equal (plist-get sent :task) "explain_detail_section"))
            (should (equal (plist-get sent :explanation_key) code-reader-test--key))
            (should (= (plist-get (plist-get sent :target) :start_line) 1))
            (should (= (plist-get (plist-get sent :target) :end_line) 2))
            (should (string-match-p "#detail-" (plist-get sent :view)))
            (should (= (length code-reader-session--detail-requests) 1)))
        (setq code-reader-session--detail-requests nil)))))

(ert-deftest code-reader-test-evil-snipe-leaves-s-to-the-explanation-pane ()
  "evil-snipe takes s and S in normal and motion state, so the explanation pane turns it off.
Skipped when evil-snipe is not installed."
  (skip-unless (locate-library "evil-snipe"))
  (require 'evil-snipe)
  (unwind-protect
      (progn
        (evil-snipe-mode 1)
        (with-temp-buffer
          (code-reader-explanation-mode)
          (should-not evil-snipe-local-mode)
          (should-not evil-snipe-override-local-mode)))
    (evil-snipe-mode -1)))

(ert-deftest code-reader-test-evil-snipe-leaves-the-comma-to-the-picture ()
  "evil-snipe takes , in motion state, so the picture turns it off: the comma opens the key table.
Skipped when evil-snipe is not installed."
  (skip-unless (locate-library "evil-snipe"))
  (require 'evil-snipe)
  (unwind-protect
      (progn
        (evil-snipe-mode 1)
        (let* ((view (code-reader-view--create :file "/nonexistent/sample.el"))
               (diagram (code-reader-diagram--buffer view)))
          (unwind-protect
              (with-current-buffer diagram
                (turn-on-evil-snipe-override-mode)
                (should-not evil-snipe-override-local-mode)
                (evil-local-mode 1)
                (evil-motion-state)
                (should (eq (key-binding ",") #'code-reader-diagram-leader)))
            (kill-buffer diagram))))
    (evil-snipe-mode -1)))

(ert-deftest code-reader-test-TAB-folds-and-opens-a-detail-item-from-anywhere-on-its-line ()
  "TAB on a detail item folds and opens it wherever point is on the item's line, not only at its start.
Org's own TAB works only from the start of a list item's line, so a line number with several digits
could not be opened."
  (code-reader-test--with-panes 200 code-reader-test--long-detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 100)))
    (code-reader-sync--run-point view)
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (+ (code-reader-test--text-pos "  - 100\n") 6))
        (should-not (invisible-p (code-reader-test--text-pos "Explains line 100.")))
        (code-reader-explanation-tab)
        (should (invisible-p (code-reader-test--text-pos "Explains line 100.")))
        (should (= (point) (+ (code-reader-test--text-pos "  - 100\n") 6)))
        (code-reader-explanation-tab)
        (should-not (invisible-p (code-reader-test--text-pos "Explains line 100.")))))))

(ert-deftest code-reader-test-TAB-is-bound-to-the-explanation-tab-command ()
  "TAB in the explanation pane runs the command that handles detail items, under evil too."
  (should (eq (lookup-key code-reader-explanation-mode-map (kbd "TAB")) #'code-reader-explanation-tab)))

(ert-deftest code-reader-test-TAB-on-a-line-question-folds-and-opens-its-answer ()
  "TAB on the question about a line folds its answer, and TAB again opens it.  The items after it stay in view."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (+ (code-reader-test--text-pos "Question about line 1 (asked") 10))
        (should-not (invisible-p (code-reader-test--text-pos "Because line one.")))
        (code-reader-explanation-tab)
        (should (invisible-p (code-reader-test--text-pos "Because line one.")))
        (should-not (invisible-p (code-reader-test--text-pos "Question about line 1 (asked")))
        (should-not (invisible-p (code-reader-test--text-pos "The docstring.")))
        (code-reader-explanation-tab)
        (should-not (invisible-p (code-reader-test--text-pos "Because line one.")))))))

(ert-deftest code-reader-test-TAB-on-the-answer-text-folds-the-answer ()
  "TAB anywhere in a line question's answer folds that answer."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (+ (code-reader-test--text-pos "Because line one.") 4))
        (code-reader-explanation-tab)
        (should (invisible-p (code-reader-test--text-pos "Because line one.")))
        (should-not (invisible-p (code-reader-test--text-pos "The docstring.")))))))

(ert-deftest code-reader-test-the-tab-key-event-also-runs-the-explanation-tab ()
  "A Tab key that arrives as the tab event, not as TAB, runs the same command."
  (should (eq (lookup-key code-reader-explanation-mode-map [tab]) #'code-reader-explanation-tab)))

(ert-deftest code-reader-test-RET-opens-a-folded-detail-item-and-then-jumps ()
  "RET on a folded detail item opens it, without moving the source; RET on the open item jumps."
  (code-reader-test--with-panes 200 code-reader-test--long-detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (+ (code-reader-test--text-pos "  - 100\n") 6))
        (code-reader-explanation-tab)
        (should (invisible-p (code-reader-test--text-pos "Explains line 100.")))
        (code-reader-sync-jump-at-point)
        (should-not (invisible-p (code-reader-test--text-pos "Explains line 100.")))
        (should (= (with-current-buffer source (line-number-at-pos (point) t)) 1))
        (code-reader-sync-jump-at-point)
        (should (= (with-current-buffer source (line-number-at-pos (point) t)) 100))))))

(ert-deftest code-reader-test-C-is-bound-and-the-key-guide-lists-it ()
  "`, C' collapses every section of the explanation, and the key guide lists it."
  (should (eq (lookup-key code-reader-explanation-leader-map "C") #'code-reader-collapse-all))
  (let ((text (mapconcat #'substring-no-properties (code-reader-guide--lines) "\n")))
    (should (string-match-p ", C: collapse all sections" text))))

(ert-deftest code-reader-test-C-collapses-every-section-and-its-detail ()
  "C folds every section, with its text, questions and detail explanation, so only the headings show.
The point moves to a heading when the text under it was folded away."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "Starts greet."))
      (should-not (invisible-p (code-reader-test--text-pos "Starts greet.")))
      (code-reader-collapse-all)
      (should (invisible-p (code-reader-test--text-pos "Starts greet.")))
      (should (invisible-p (code-reader-test--text-pos "Greets.")))
      (should-not (invisible-p (code-reader-test--heading-pos view "dt-s1")))
      (should-not (invisible-p (point)))
      (should (= (point) (code-reader-test--heading-pos view "dt-s1"))))))

(ert-deftest code-reader-test-collapsed-sections-stay-collapsed-on-redraw ()
  "A redraw after C keeps every section and detail folded."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (code-reader-collapse-all))
    (code-reader-ui-render view t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (invisible-p (code-reader-test--text-pos "Starts greet.")))
      (should (invisible-p (code-reader-test--text-pos "Greets."))))))

(ert-deftest code-reader-test-the-source-cursor-opens-a-collapsed-detail-again ()
  "After C, moving the source cursor into a section with a detail opens it again, as it always does."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (code-reader-collapse-all))
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "The docstring."))))))

(ert-deftest code-reader-test-s-needs-a-highlighted-section ()
  "s says so when no section is highlighted, and starts nothing."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-error (code-reader-explain-section-detail) :type 'user-error))
    (should-not code-reader-session--detail-requests)))

(ert-deftest code-reader-test-detail-request-covers-the-whole-file-on-its-own-view ()
  "D sends one explain_detail request for the whole file, naming the explanation, on a view of its own."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                    ((symbol-function 'y-or-n-p) (lambda (_prompt) t)))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (code-reader-explain-detail))
            (should (equal (plist-get sent :task) "explain_detail"))
            (should (equal (plist-get sent :explanation_key) code-reader-test--key))
            (should (= (plist-get (plist-get sent :target) :start_line) 1))
            (should (= (plist-get (plist-get sent :target) :end_line)
                       (cdr (code-reader-session-whole-file-lines source))))
            (should (string-match-p "#detail-" (plist-get sent :view)))
            (should (= (length code-reader-session--detail-requests) 1)))
        (setq code-reader-session--detail-requests nil)))))

(ert-deftest code-reader-test-detail-needs-an-explanation-and-is-not-started-twice ()
  "D says so when there is no explanation, and does not start a second detail while one runs."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((key (code-reader-view-explanation-key view)))
      (setf (code-reader-view-explanation-key view) nil)
      (should-error (code-reader-session-explain-detail view) :type 'user-error)
      (setf (code-reader-view-explanation-key view) key))
    (unwind-protect
        (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (_callback) nil)))
          (code-reader-session-explain-detail view)
          (should-error (code-reader-session-explain-detail view) :type 'user-error)
          (should (= (length code-reader-session--detail-requests) 1)))
      (setq code-reader-session--detail-requests nil))))

(ert-deftest code-reader-test-detail-progress-shows-in-the-header-and-the-result-opens-the-details ()
  "Progress shows how many calls are done.  The result puts the detail subsections in, opened."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (push (cons "dt-1" view) code-reader-session--detail-requests)
    (code-reader-session-handle-event
     (list :type "progress" :id "dt-1" :phase "running" :elapsed_ms 1000 :output_chars 10
           :steps (list :done 2 :total 5)))
    (should (equal (plist-get (code-reader-view-detail view) :done) 2))
    (should (equal (plist-get (code-reader-view-detail view) :total) 5))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "Detail explanation running: 2 of 5 pieces done" header-line-format)))
    (code-reader-session-handle-event
     (code-reader-test--result "dt-1" code-reader-test--detail-sections :task "explain_detail"))
    (should-not code-reader-session--detail-requests)
    (should-not (code-reader-view-detail view))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "^\\*\\* Detail explanation$" (buffer-string)))
      (should-not (invisible-p (code-reader-test--text-pos "Starts greet.")))
      (should (string-match-p "Adds\\." (buffer-string))))))

(ert-deftest code-reader-test-detail-stays-folded-until-opened-and-keeps-its-state-on-redraw ()
  "A detail explanation starts folded under its section.  TAB opens it, and a redraw keeps it open."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    ;; TAB is pressed in the explanation window, which org-cycle recentres.
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (invisible-p (code-reader-test--text-pos "Starts greet.")))
        (goto-char (code-reader-test--text-pos "Detail explanation"))
        (org-cycle)
        (should-not (invisible-p (code-reader-test--text-pos "Starts greet.")))))
    (code-reader-ui-render view t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "Starts greet."))))))

(ert-deftest code-reader-test-d-on-a-detail-explanation-is-not-a-question ()
  "d on a detail explanation is refused: only questions can be deleted."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "Detail explanation"))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
        (should-error (code-reader-delete-question) :type 'user-error)))))

(ert-deftest code-reader-test-cancel-stops-a-running-detail ()
  "c cancels a detail explanation that runs for the view, and tells the engine."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (push (cons "dt-2" view) code-reader-session--detail-requests)
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connected-p) (lambda () t))
                    ((symbol-function 'code-reader--send) (lambda (request) (push request sent))))
            (should (code-reader-session-cancel view)))
        (setq code-reader-session--detail-requests nil))
      (should (equal (plist-get (car sent) :type) "cancel"))
      (should (equal (plist-get (car sent) :id) "dt-2")))))

(ert-deftest code-reader-test-detail-error-is-forgotten-and-the-explanation-kept ()
  "An error for a detail explanation stops the wait and keeps the explanation as it was."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (push (cons "dt-3" view) code-reader-session--detail-requests)
    (code-reader-session-handle-event (list :type "error" :id "dt-3" :code "claude_failed" :message "boom"))
    (should-not code-reader-session--detail-requests)
    (should (eq (plist-get (code-reader-view-detail view) :status) 'failed))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "Setup text\\." (buffer-string))))))

(ert-deftest code-reader-test-D-shows-running-at-the-top-of-the-header-at-once ()
  "Pressing D puts the status at the start of the header, before the engine answers."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (_callback) nil))
                  ((symbol-function 'y-or-n-p) (lambda (_prompt) t)))
          (with-current-buffer (code-reader-view-explanation-buffer view)
            (code-reader-explain-detail)
            (should (string-prefix-p " Detail explanation running: starting" header-line-format))))
      (setq code-reader-session--detail-requests nil))))

(ert-deftest code-reader-test-detail-failure-stays-in-the-header-until-the-next-try ()
  "A failed detail explanation says why at the top of the header, until it is tried again."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (_callback) nil))
                  ((symbol-function 'y-or-n-p) (lambda (_prompt) t)))
          (push (cons "dt-4" view) code-reader-session--detail-requests)
          (code-reader-session-handle-event
           (list :type "error" :id "dt-4" :code "bad_request" :message "unsupported task"))
          (should (eq (plist-get (code-reader-view-detail view) :status) 'failed))
          (with-current-buffer (code-reader-view-explanation-buffer view)
            (should (string-match-p "Detail explanation failed: engine is out of date" header-line-format)))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t)))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (code-reader-explain-detail)))
          (should (eq (plist-get (code-reader-view-detail view) :status) 'running)))
      (setq code-reader-session--detail-requests nil))))

;;; Confirmations for commands that replace saved explanations

(ert-deftest code-reader-test-g-asks-yes-or-no-before-it-replaces-the-explanation ()
  "g asks first.  No keeps the saved explanation and asks Claude nothing; yes asks Claude."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setf (code-reader-view-task view) "explain_file")
    (let ((asked nil) (refreshed nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) nil))
                  ((symbol-function 'code-reader-session-refresh) (lambda (_view) (setq refreshed t))))
          (code-reader-refresh)))
      (should (string-match-p "Regenerate the explanation" asked))
      (should-not refreshed))
    (let ((refreshed nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-session-refresh) (lambda (_view) (setq refreshed t))))
          (code-reader-refresh)))
      (should refreshed))))

(ert-deftest code-reader-test-g-with-nothing-to-refresh-asks-nothing ()
  "g on a view that has no explanation yet says so, and does not ask."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setf (code-reader-view-task view) nil)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
        (should-error (code-reader-refresh) :type 'user-error)))))

(ert-deftest code-reader-test-clear-cache-asks-yes-or-no-before-it-deletes-everything ()
  "Clearing the cache asks first.  No sends nothing; yes sends the clear request."
  (let ((sent nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
              ((symbol-function 'code-reader-commands--send-when-connected)
               (lambda (object) (setq sent object))))
      (code-reader-clear-cache))
    (should-not sent)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
              ((symbol-function 'code-reader-commands--send-when-connected)
               (lambda (object) (setq sent object))))
      (code-reader-clear-cache))
    (should (equal sent '(:type "clear_cache")))))

(ert-deftest code-reader-test-r-refreshes-the-highlighted-section ()
  "The `, r' key in the explanation pane is bound to the section refresh."
  (should (eq (lookup-key code-reader-explanation-leader-map "r") #'code-reader-refresh-section)))

(ert-deftest code-reader-test-section-refresh-covers-only-the-highlighted-lines ()
  "A section refresh asks for the highlighted section's lines only, on a view of its own."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s2"))
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect)
                     (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send)
                     (lambda (request) (setq sent request))))
            (code-reader-session-refresh-section view)
            (should (equal (plist-get sent :task) "explain_section"))
            (should (eq (plist-get sent :use_cache) :false))
            (should (= (plist-get (plist-get sent :target) :start_line) 11))
            (should (= (plist-get (plist-get sent :target) :end_line) 30))
            (should (string-match-p "#refresh-" (plist-get sent :view)))
            (should (= (length code-reader-session--section-requests) 1)))
        (setq code-reader-session--section-requests nil)))))

(ert-deftest code-reader-test-section-refresh-needs-a-highlighted-section ()
  "Refreshing with no highlighted section tells the reader what to do."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setf (code-reader-view-active-section-id view) nil)
    (should-error (code-reader-session-refresh-section view) :type 'user-error)))

(ert-deftest code-reader-test-section-refresh-replaces-only-that-explanation ()
  "The new explanation replaces its own section's text in the document, and no other."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setq code-reader-session--section-requests (list (cons "rf-1" view)))
    (should-not (code-reader-session--section-event (list :type "result" :id "other-id")))
    (should (code-reader-session--section-event
             (code-reader-test--result
              "rf-1"
              (code-reader-test--replace-explanation code-reader-test--window-sections "w-s2"
                                                     "A brand new explanation.")
              :explanation "A brand new explanation."
              :target (list :start_line 11 :end_line 30))))
    (should-not code-reader-session--section-requests)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "A brand new explanation\\." (buffer-string)))
      (should-not (string-match-p "Setup text\\." (buffer-string)))
      (should (string-match-p "Intro text\\." (buffer-string))))))

(ert-deftest code-reader-test-section-refresh-clears-only-its-own-questions ()
  "A section refresh resets that section's questions; the other sections keep theirs."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((asked (code-reader-test--with-followup
                  (code-reader-test--with-followup code-reader-test--window-sections
                                                   "w-s2" "Old question?" "An old answer.")
                  "w-s1" "Keep this?" "Kept.")))
      (code-reader-session-apply-result view (code-reader-test--result "pane-1" asked))
      (code-reader-ui-render view)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (string-match-p "Old question\\?" (buffer-string)))))
    (setq code-reader-session--section-requests (list (cons "rf-3" view)))
    (should (code-reader-session--section-event
             (code-reader-test--result
              "rf-3"
              (code-reader-test--replace-explanation
               (code-reader-test--with-followup code-reader-test--window-sections "w-s1" "Keep this?" "Kept.")
               "w-s2" "Fresh explanation.")
              :explanation "Fresh explanation."
              :target (list :start_line 11 :end_line 30))))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (string-match-p "Old question\\?" (buffer-string)))
      (should (string-match-p "Keep this\\?" (buffer-string)))
      (should (string-match-p "Fresh explanation\\." (buffer-string))))))

(ert-deftest code-reader-test-failed-section-refresh-is-forgotten ()
  "An error for a section refresh stops the wait and keeps the old explanation."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setq code-reader-session--section-requests (list (cons "rf-2" view)))
    (should (code-reader-session--section-event
             (list :type "error" :id "rf-2" :code "claude_failed" :message "boom")))
    (should-not code-reader-session--section-requests)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "Setup text\\." (buffer-string))))))

;;; Folding

(ert-deftest code-reader-test-sections-start-folded-and-tab-opens-them ()
  "Each section starts folded to its heading, the summary starts open, and TAB opens a section."
  (let* ((source (code-reader-test--source-buffer 12))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "fold-1"
                (code-reader-view-status view) 'queued)
          (code-reader-session-handle-event
           (code-reader-test--result
            "fold-1" (list (code-reader-test--section "fold-1-s1" 1 3 "First" "First explanation."))))
          (with-current-buffer (code-reader-view-explanation-buffer view)
            (should-not (invisible-p (code-reader-test--text-pos "T\u00f3m t\u1eaft.")))
            (should (invisible-p (code-reader-test--text-pos "First explanation.")))
            (goto-char (code-reader-test--heading-pos view "fold-1-s1"))
            (org-cycle)
            (should-not (invisible-p (code-reader-test--text-pos "First explanation.")))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-redraw-keeps-open-sections-open ()
  "A redraw keeps a section the reader opened open, and the other sections folded."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    ;; TAB is pressed in the explanation window, so that is the window it recentres.
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (code-reader-test--heading-pos view "w-s2"))
        (org-cycle)))
    (code-reader-ui-render view t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "Setup text.")))
      (should (invisible-p (code-reader-test--text-pos "Intro text."))))))

(defun code-reader-test--line-at (window position)
  "Return the text of the line that POSITION is on, in WINDOW's buffer."
  (with-current-buffer (window-buffer window)
    (save-excursion
      (goto-char position)
      (buffer-substring-no-properties (line-beginning-position) (line-end-position)))))

(ert-deftest code-reader-test-redraw-keeps-the-window-top-and-the-cursor ()
  "A redraw keeps the line at the top of the window, and the cursor on its line when it is in view."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    ;; The reader opens the section, then puts the cursor on its text.
    (with-selected-window exp-win
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (code-reader-test--heading-pos view "w-s4"))
        (org-cycle)))
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s4") t)
    (set-window-point exp-win (with-current-buffer (code-reader-view-explanation-buffer view)
                                (code-reader-test--text-pos "Body text.")))
    (let ((cursor-line (code-reader-test--line-at exp-win (window-point exp-win))))
      (code-reader-ui-render view t)
      (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s4")))
      (should (equal (code-reader-test--line-at exp-win (window-point exp-win)) cursor-line)))))

(ert-deftest code-reader-test-cursor-off-screen-goes-to-the-top-line ()
  "A cursor that was off screen is not brought back: a redraw puts it on the top line."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s4") t)
    (set-window-point exp-win (with-current-buffer (code-reader-view-explanation-buffer view)
                                (code-reader-test--text-pos "Intro text.")))
    (code-reader-ui-render view t)
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s4")))
    (should (= (window-point exp-win) (window-start exp-win)))))

(ert-deftest code-reader-test-a-new-explanation-is-placed-at-the-highlighted-section ()
  "After a new explanation arrives, the pane shows the highlighted section, not the source's middle."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync--highlight-active view (code-reader-session-section-by-id view "w-s6"))
    (setf (code-reader-view-pending-id view) "p-2"
          (code-reader-view-status view) 'queued)
    (code-reader-session-handle-event
     (code-reader-test--result "p-2" code-reader-test--window-sections))
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s6")))))

(ert-deftest code-reader-test-moving-the-cursor-brings-its-section-into-the-explanation ()
  "Moving the source cursor to a section out of view scrolls the explanation to that section."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s1") t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 150)))
    (code-reader-sync--run-point view)
    (should (equal (code-reader-view-active-section-id view) "w-s6"))
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s6")))))

(ert-deftest code-reader-test-opening-the-reader-shows-no-question-box ()
  "Opening the reader shows only the explanation; the question box is on screen only while
the cursor is in it, and reopening does not make a panel."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (should-not (code-reader-chat--window view))
    (code-reader-ui-open view)
    (should-not (code-reader-chat--window view))
    (should (buffer-live-p (code-reader-chat--buffer-of view)))))

(ert-deftest code-reader-test-render-error-shows-code-and-message ()
  "An error event renders the error code, its message and the source lines."
  (let* ((source (code-reader-test--source-buffer 6))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "err-1"
                (code-reader-view-status view) 'queued
                (code-reader-view-target view)
                (code-reader-session--make-target source 2 2 (code-reader-test--line-pos source 2)))
          (code-reader-session-handle-event
           (list :type "error" :id "err-1" :code "claude_timeout"
                 :message "Claude did not finish within 180s" :retryable t))
          (should (eq (code-reader-view-status view) 'error))
          (with-current-buffer (code-reader-view-explanation-buffer view)
            (should (string-match-p "Error: claude_timeout" (buffer-string)))
            (should (string-match-p "did not finish within 180s" (buffer-string)))
            (should (string-match-p "line 002" (buffer-string)))
            (should (string-match-p "error: claude_timeout" header-line-format))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-header-names-the-status ()
  "The header names the status and the Claude session."
  (let* ((source (code-reader-test--source-buffer 4))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-status view) 'queued
                (code-reader-view-task view) "explain_file"
                (code-reader-view-claude-session view) "resumed")
          (should (string-match-p "queued" (code-reader-ui-header-string view)))
          (should (string-match-p "Claude: resumed" (code-reader-ui-header-string view))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-stale-event-ignored-without-matching-id ()
  "A result whose id no longer matches the pending request does not overwrite the view."
  (let* ((source (code-reader-test--source-buffer 4))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "current"
                (code-reader-view-status view) 'queued)
          (code-reader-session-handle-event (code-reader-test--result "older" nil))
          (should (eq (code-reader-view-status view) 'queued))
          (should (equal (code-reader-view-pending-id view) "current"))
          (should (null (code-reader-view-last-result view))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

;;; Window layout

(ert-deftest code-reader-test-layout-open-and-close-restores-windows ()
  "Opening shows source, explanation and question box; closing restores the original windows."
  (let* ((source (code-reader-test--source-buffer 5))
         (view (code-reader-session-view-for source)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) source)
          (let ((before (current-window-configuration)))
            (code-reader-ui-open view)
            (should (= (length (window-list)) 2))
            (should (code-reader-ui-explanation-window view))
            (should (eq (window-buffer (code-reader-ui-source-window view)) source))
            (code-reader-ui-hide-panel view)
            (should (= (length (window-list)) 1))
            (code-reader-ui-open view)
            (should (= (length (window-list)) 2))
            (code-reader-ui-close view)
            (should (window-configuration-equal-p before (current-window-configuration)))))
      (code-reader-session-dispose view)
      (kill-buffer source))))

;;; ESC ESC ESC keeps the layout

(ert-deftest code-reader-test-escape-is-remapped-in-each-pane ()
  "The explanation, question box and picture keymaps remap `keyboard-escape-quit'."
  (dolist (map (list code-reader-explanation-mode-map code-reader-chat-mode-map
                     code-reader-diagram-mode-map))
    (should (eq (lookup-key map [remap keyboard-escape-quit])
                #'code-reader-ui-keep-layout-on-escape))))

(ert-deftest code-reader-test-escape-keeps-the-layout-in-the-explanation-pane ()
  "ESC ESC ESC in the explanation pane keeps the source and explanation windows."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (select-window exp-win)
    (execute-kbd-macro "\e\e\e")
    (should (= (length (window-list)) 2))
    (should (window-live-p src-win))
    (should (eq (selected-window) exp-win))))

(ert-deftest code-reader-test-escape-keeps-the-layout-in-the-question-box ()
  "ESC ESC ESC in the question box keeps the explanation and the box in their windows."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((box (generate-new-buffer "*code-reader-chat: sample*")))
      (unwind-protect
          (progn
            (with-current-buffer box (code-reader-chat-mode))
            (let ((box-window (split-window exp-win nil 'below)))
              (set-window-buffer box-window box)
              (select-window box-window)
              (execute-kbd-macro "\e\e\e")
              (should (= (length (window-list)) 3))
              (should (eq (window-buffer box-window) box))))
        (kill-buffer box)))))

(ert-deftest code-reader-test-escape-keeps-the-layout-in-the-diagram ()
  "ESC ESC ESC in the picture keeps the explanation above it and the picture below."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number))))
          (let* ((picture (code-reader-test--diagram-split-window view explanation))
                 (top (code-reader-ui-explanation-window view)))
            (select-window picture)
            (execute-kbd-macro "\e\e\e")
            (should (= (length (window-list)) 2))
            (should (eq (window-buffer top) explanation))
            (should (eq (selected-window) picture))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-escape-clears-the-region-and-keeps-the-layout ()
  "ESC ESC ESC still clears an active region, and the windows stay as they are."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((transient-mark-mode t))
      (select-window exp-win)
      (push-mark (point-min) t t)
      (should (region-active-p))
      (code-reader-ui-keep-layout-on-escape)
      (should-not (region-active-p))
      (should (= (length (window-list)) 2)))))

;;; Pane synchronisation (window level, no timers)

(ert-deftest code-reader-test-sync-source-to-explanation ()
  "Scrolling the source pane puts the section at its middle at the top of the explanation."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-start src-win (code-reader-test--line-pos source 100))
    (code-reader-sync-source-scrolled view)
    (let* ((middle (+ 100 (/ (window-body-height src-win) 2)))
           (expected (code-reader-highlight-nearest-section
                      (code-reader-session-live-sections view) middle)))
      (should (= (window-start exp-win)
                 (code-reader-test--heading-pos view (plist-get expected :id)))))))

(ert-deftest code-reader-test-sync-source-does-not-move-source-point ()
  "Source-driven sync leaves the source point where it was."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (goto-char (code-reader-test--line-pos source 150))
    (let ((point-before (point)))
      (set-window-start src-win (code-reader-test--line-pos source 20))
      (code-reader-sync-source-scrolled view)
      (should (= (point) point-before)))))

(ert-deftest code-reader-test-layout-pieces-do-not-look-like-a-scroll ()
  "Opening the layout (explanation, key guide, question box) records the pane's size, so the
scroll sync does not read the layout as a scroll."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (should (equal (code-reader-view-synced-exp-size view)
                   (code-reader-session-window-size exp-win)))))

(ert-deftest code-reader-test-sync-explanation-to-source ()
  "Scrolling the explanation pane scrolls the source to the section's start, without moving point."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let* ((section (code-reader-session-section-by-id view "w-s2"))
           (heading (code-reader-test--heading-pos view "w-s2")))
      (set-window-start exp-win heading)
      (goto-char (code-reader-test--line-pos source 180))
      (let ((point-before (point)))
        (code-reader-sync-explanation-scrolled view)
        (should (= (point) point-before))
        (should (= (window-start src-win)
                   (code-reader-test--line-pos source (plist-get section :start-line))))
        (should (equal (code-reader-view-sync-target view) "w-s2"))))))

(ert-deftest code-reader-test-sync-skips-unchanged-target ()
  "A source sync that lands in the same section does not move the explanation again."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-start src-win (code-reader-test--line-pos source 110))
    (code-reader-sync-source-scrolled view)
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s6")))
    ;; The reader scrolls the explanation by hand to section w-s1.
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s1"))
    ;; The source moves a little, but its middle is still inside w-s6.
    (set-window-start src-win (code-reader-test--line-pos source 111))
    (code-reader-sync-source-scrolled view)
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s1")))))

(ert-deftest code-reader-test-recursion-guard-blocks-scroll-events ()
  "Scroll events raised while code moves a window are ignored (no reentry).
Scroll events are debounced: a genuine scroll schedules one idle timer."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-start src-win (code-reader-test--line-pos source 100))
    (code-reader-sync-source-scrolled view)
    (should-not code-reader-sync--syncing)
    (should-not (code-reader-view-scroll-timer view))
    ;; While the guard is bound, a scroll event does not schedule anything.
    (let ((code-reader-sync--syncing t))
      (code-reader-sync--on-window-scroll exp-win 1))
    (should-not (code-reader-view-scroll-timer view))
    ;; A genuine scroll schedules exactly one debounced sync.
    (code-reader-sync--on-window-scroll exp-win 1)
    (let ((timer (code-reader-view-scroll-timer view)))
      (should (timerp timer))
      (code-reader-sync--on-window-scroll exp-win 1)
      (should (eq timer (code-reader-view-scroll-timer view))))
    (cancel-timer (code-reader-view-scroll-timer view))
    (setf (code-reader-view-scroll-timer view) nil)))

(ert-deftest code-reader-test-jump-moves-source-point-and-highlights ()
  "Jumping to a section moves the source point to its first line and highlights it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-sync-jump view "w-s2")
    (should (= (with-current-buffer source (line-number-at-pos (point) t)) 11))
    (should (= (window-point src-win) (with-current-buffer source (point))))
    (should (cl-some (lambda (ov) (overlay-get ov 'code-reader)) (with-current-buffer source
                                                                 (overlays-in (point-min) (point-max)))))
    (should (equal (code-reader-view-sync-target view) "w-s2"))))

(ert-deftest code-reader-test-moving-the-cursor-line-by-line-moves-the-explanation-to-its-section ()
  "Moving the source cursor one line at a time moves the explanation when the cursor enters
a new section, even when that section is already in view."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s1") t)
    ;; Premise: w-s2's heading is already on screen, below w-s1's.
    (should (code-reader-ui--point-in-window-p (code-reader-test--heading-pos view "w-s2") exp-win))
    ;; Lines 9 and 10 are in w-s1; line 11 starts w-s2.
    (dolist (line '(9 10 11))
      (with-current-buffer source (goto-char (code-reader-test--line-pos source line)))
      (code-reader-sync--run-point view))
    (should (equal (code-reader-view-active-section-id view) "w-s2"))
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s2")))))

(ert-deftest code-reader-test-a-scroll-caused-by-the-cursor-is-left-to-the-cursor-sync ()
  "When moving the cursor scrolls the source, the cursor's section decides the explanation.
The middle of the scrolled source is not used, because the cursor sync takes the cursor's section."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer source
      (goto-char (code-reader-test--line-pos source 60))
      (code-reader-sync--post-command))
    (set-window-start src-win (code-reader-test--line-pos source 50))
    (code-reader-sync--on-window-scroll src-win 50)
    (should (timerp (code-reader-view-point-timer view)))
    (should-not (code-reader-view-scroll-timer view))))

(ert-deftest code-reader-test-cursor-sync-highlights-section-at-point ()
  "Moving point in the source highlights the containing section, and brings it into view."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer source
      (goto-char (code-reader-test--line-pos source 42)))
    (code-reader-sync--run-point view)
    (should (equal (code-reader-view-active-section-id view) "w-s5"))
    (should (= (window-start exp-win) (code-reader-test--heading-pos view "w-s5")))))

(ert-deftest code-reader-test-explanation-scroll-keeps-cursor-highlight ()
  "Scrolling the explanation moves the source, but the highlight stays on the cursor's section."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 50)))
    (code-reader-sync--run-point view)
    (should (equal (code-reader-view-active-section-id view) "w-s4"))
    (set-window-start exp-win (code-reader-test--heading-pos view "w-s2"))
    (code-reader-sync-explanation-scrolled view)
    (should (equal (code-reader-view-sync-target view) "w-s2"))
    (should (= (window-start src-win)
               (code-reader-test--line-pos source 11)))
    (should (= (with-current-buffer source (point))
               (code-reader-test--line-pos source 50)))
    (should (equal (code-reader-view-active-section-id view) "w-s4"))))

;;; Detail lines in the sync

(defun code-reader-test--active-marks (view)
  "Return the overlays that mark VIEW's active highlight in its explanation buffer."
  (with-current-buffer (code-reader-view-explanation-buffer view)
    code-reader-highlight--active-marks))

(defun code-reader-test--marked-texts (marks)
  "Return the text of the line under each overlay in MARKS, in order."
  (mapcar (lambda (overlay)
            (with-current-buffer (overlay-buffer overlay)
              (save-excursion
                (goto-char (overlay-start overlay))
                (buffer-substring-no-properties (line-beginning-position) (line-end-position)))))
          marks))

(defun code-reader-test--source-mark-lines (source)
  "Return the absolute line numbers marked as the explained range in SOURCE."
  (with-current-buffer source
    (mapcar (lambda (overlay) (line-number-at-pos (overlay-start overlay) t))
            code-reader-highlight--source-marks)))

(ert-deftest code-reader-test-source-cursor-on-a-detail-line-selects-only-that-entry ()
  "With the detail open, the cursor on a line that has a detail entry selects that entry, not its section."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (should (= (code-reader-view-active-detail-line view) 2))
    (should (equal (code-reader-view-active-section-id view) "dt-s1"))
    ;; The bars cover the entry, its item line and explanation, and nothing else.
    (let ((texts (code-reader-test--marked-texts (code-reader-test--active-marks view))))
      (should (= (length texts) 2))
      (should (equal (car texts) "  - 2")))
    ;; The explanation pane is placed at the entry, so the selected line is on screen.
    (should (with-current-buffer (code-reader-view-explanation-buffer view)
              (code-reader-ui--point-in-window-p (code-reader-test--text-pos "  - 2\n") exp-win)))))

(ert-deftest code-reader-test-cursor-into-a-folded-section-opens-its-detail ()
  "Moving the source cursor into a section whose detail explanation is folded opens the detail,
and selects the line under the cursor in it."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    ;; Premise: the section and its detail start folded.
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (invisible-p (code-reader-test--text-pos "The docstring."))))
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "The docstring."))))
    (should (= (code-reader-view-active-detail-line view) 2))
    (should (equal (code-reader-view-active-section-id view) "dt-s1"))
    (should (with-current-buffer (code-reader-view-explanation-buffer view)
              (code-reader-ui--point-in-window-p (code-reader-test--text-pos "  - 2\n") exp-win)))))

(ert-deftest code-reader-test-cursor-into-a-section-without-detail-leaves-it-folded ()
  "A section with no detail explanation is not opened by the cursor."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 4)))
    (code-reader-sync--run-point view)
    (should (equal (code-reader-view-active-section-id view) "dt-s2"))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (invisible-p (code-reader-test--text-pos "Adds."))))))

(ert-deftest code-reader-test-a-detail-opened-by-the-cursor-stays-open-on-redraw ()
  "A detail the cursor opened stays open after the explanation is redrawn, with its line selected."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (code-reader-ui-render view t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "The docstring."))))
    (let ((texts (code-reader-test--marked-texts (code-reader-test--active-marks view))))
      (should (equal (car texts) "  - 2")))))

(ert-deftest code-reader-test-the-cursor-reopens-a-detail-the-reader-closed ()
  "Moving the cursor within a section opens its detail again, even after the reader folded it."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "** Detail explanation"))
      (org-fold-hide-entry))
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "Starts greet.")))
      (should (= (code-reader-view-active-detail-line view) 1)))))

(ert-deftest code-reader-test-explanation-point-on-a-detail-line-marks-only-that-source-line ()
  "Moving point in the explanation onto a detail line marks that one source line, not its section."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "The docstring.")))
    (code-reader-sync--run-explanation-point view)
    (should (= (code-reader-view-active-detail-line view) 2))
    (should (equal (code-reader-view-active-section-id view) "dt-s1"))
    (should (equal (code-reader-test--source-mark-lines source) '(2)))
    (should (code-reader-ui--point-in-window-p (code-reader-test--line-pos source 2) src-win))))

(ert-deftest code-reader-test-explanation-point-off-the-detail-leaves-the-source-alone ()
  "Point on a section's own text, rather than on a detail line, does not change the source marks."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "Greets.")))
    (code-reader-sync--run-explanation-point view)
    (should-not (code-reader-view-active-detail-line view))
    (should-not (code-reader-test--source-mark-lines source))))

(ert-deftest code-reader-test-explanation-scroll-on-a-detail-line-marks-only-that-line ()
  "Scrolling the explanation while its point is on a detail line marks only that source line."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (set-window-start exp-win (code-reader-test--heading-pos view "dt-s1"))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (set-window-point exp-win (code-reader-test--text-pos "The docstring.")))
    (code-reader-sync-explanation-scrolled view)
    (should (equal (code-reader-test--source-mark-lines source) '(2)))))

(ert-deftest code-reader-test-RET-on-a-detail-line-jumps-to-that-line-only ()
  "RET on a detail line moves the source point to that line and marks only that line."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "The docstring."))
      (code-reader-sync-jump-at-point))
    (should (= (with-current-buffer source (line-number-at-pos (point) t)) 2))
    (should (= (window-point src-win) (code-reader-test--line-pos source 2)))
    (should (equal (code-reader-test--source-mark-lines source) '(2)))
    (should (= (code-reader-view-active-detail-line view) 2))))

(ert-deftest code-reader-test-redraw-keeps-the-selected-detail-line ()
  "A redraw of the explanation keeps the selected detail line marked, and only that line."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (code-reader-ui-render view t)
    (let ((texts (code-reader-test--marked-texts (code-reader-test--active-marks view))))
      (should (= (length texts) 2))
      (should (equal (car texts) "  - 2")))))

(ert-deftest code-reader-test-explanation-point-moves-are-synced-through-the-pane-hook ()
  "The explanation pane has its own post-command sync, which schedules the detail sync."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (code-reader-commands--install-pane-hooks view)
    (unwind-protect
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (should (memq #'code-reader-sync--explanation-post-command post-command-hook))
          (goto-char (code-reader-test--text-pos "The docstring."))
          (code-reader-sync--explanation-post-command)
          (should (timerp (code-reader-view-explanation-timer view))))
      (when (timerp (code-reader-view-explanation-timer view))
        (cancel-timer (code-reader-view-explanation-timer view))))))

(ert-deftest code-reader-test-entering-the-explanation-lands-on-the-selected-detail-line ()
  "Entering the explanation from the source puts the cursor on the selected detail line."
  (code-reader-test--with-panes 200 code-reader-test--detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (code-reader-sync--run-point view)
    (code-reader-sync-enter-explanation view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (= (point) (code-reader-test--text-pos "  - 2\n"))))))

(ert-deftest code-reader-test-detail-arrival-selects-the-detail-line-under-the-cursor ()
  "When a detail explanation arrives, the detail line under the source cursor is selected at once."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 2)))
    (push (cons "dt-arrive" view) code-reader-session--detail-requests)
    (code-reader-session-handle-event
     (code-reader-test--result "dt-arrive" code-reader-test--detail-sections :task "explain_detail"))
    (should-not code-reader-session--detail-requests)
    (should (= (code-reader-view-active-detail-line view) 2))
    (should (equal (code-reader-view-active-section-id view) "dt-s1"))
    (let ((texts (code-reader-test--marked-texts (code-reader-test--active-marks view))))
      (should (= (length texts) 2))
      (should (equal (car texts) "  - 2")))))

(defconst code-reader-test--long-detail-sections
  (list (append (code-reader-test--section "lg-s1" 1 200 "Long"
                                           (mapconcat (lambda (i) (format "Explanation line %d." i))
                                                      (number-sequence 1 60) "\n"))
                (list :detail (list (list 100 "Explains line 100.")
                                    (list 101 "Explains line 101.")))))
  "One long section whose detail explains a line far below its top, so that centring shows.")

(ert-deftest code-reader-test-selected-detail-line-is-shown-in-the-middle-of-the-explanation ()
  "The detail line under the source cursor is on the middle row of the explanation pane,
so the lines around it are in view too."
  (code-reader-test--with-panes 200 code-reader-test--long-detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 100)))
    (code-reader-sync--run-point view)
    (should (= (code-reader-view-active-detail-line view) 100))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (> (window-start exp-win) (point-min)))
      (should (= (count-screen-lines (window-start exp-win)
                                     (code-reader-test--text-pos "  - 100\n") nil exp-win)
                 (/ (window-body-height exp-win) 2))))))

(ert-deftest code-reader-test-selected-explanation-line-centres-its-source-line ()
  "A detail line the reader points at in the explanation is on the middle row of the source pane."
  (code-reader-test--with-panes 200 code-reader-test--long-detail-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "Explains line 100.")))
    (code-reader-sync--run-explanation-point view)
    (should (= (code-reader-view-active-detail-line view) 100))
    (with-current-buffer source
      (should (> (window-start src-win) (point-min)))
      (should (= (count-screen-lines (window-start src-win)
                                     (code-reader-test--line-pos source 100) nil src-win)
                 (/ (window-body-height src-win) 2))))))

;;; Questions about one line

(defconst code-reader-test--line-question-sections
  (list (append (code-reader-test--section "lq-s1" 1 2 "Greet" "Greets.")
                (list :detail (list (list 1 "Starts greet.") (list 2 "The docstring."))
                      :line-followups (list (list 1 "Why one?" "Because line one." "2026-11-22T10:01:00")))))
  "A section with a question about line 1, and a detail entry for line 2 after that question.")

(ert-deftest code-reader-test-entries-after-a-line-question-are-still-found ()
  "A question about a line sits between that line's entry and the next, and the next entry is still found."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    ;; The cursor on line 1 opens the section and its detail, as it does in use.
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let ((section (code-reader-session-section-by-id view "lq-s1")))
      (should (code-reader-ui-detail-entry-for-line view section 1))
      (should (code-reader-ui-detail-entry-for-line view section 2)))))

(defconst code-reader-test--orphan-question-sections
  (list (append (code-reader-test--section "oq-s1" 1 5 "Lines" "Lines.")
                (list :detail (list (list 1 "First line."))
                      :line-followups (list (list 5 "Why five?" "Because five." "2026-11-22T10:02:00")))))
  "A section whose question is about line 5, which has no detail entry, so the question is written last.")

(ert-deftest code-reader-test-an-entry-does-not-take-in-a-question-about-another-line ()
  "A question about a line with no entry is written after the last entry, and that entry ends before it."
  (code-reader-test--with-panes 200 code-reader-test--orphan-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let* ((section (code-reader-session-section-by-id view "oq-s1"))
           (entry (code-reader-ui-detail-entry-for-line view section 1)))
      (should entry)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (<= (plist-get entry :end) (code-reader-test--text-pos "  Question about line 5")))))))

(ert-deftest code-reader-test-a-line-question-is-in-view-when-its-detail-opens ()
  "Opening the detail shows the question about its line, with the answer folded."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should-not (invisible-p (code-reader-test--text-pos "Question about line 1 (asked")))
      (should-not (invisible-p (code-reader-test--text-pos "Because line one."))))))

(ert-deftest code-reader-test-the-question-at-point-names-its-section-and-its-question ()
  "Point on a question about a line gives its section and its question, so that d can delete it."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (code-reader-test--text-pos "Question about line 1 (asked"))
      (let ((question (code-reader-commands--question-at-point)))
        (should (equal (plist-get question :section) "lq-s1"))
        (should (equal (plist-get question :created) "2026-11-22T10:01:00"))
        (should (equal (plist-get question :text) "Why one?")))
      ;; The answer belongs to the question too.
      (goto-char (code-reader-test--text-pos "Because line one."))
      (should (equal (plist-get (code-reader-commands--question-at-point) :created) "2026-11-22T10:01:00"))
      ;; The next entry is not a question.
      (goto-char (code-reader-test--text-pos "The docstring."))
      (should-not (code-reader-commands--question-at-point)))))

(ert-deftest code-reader-test-a-asks-about-the-highlighted-line-when-it-has-a-visible-entry ()
  "a asks about the highlighted line when its detail entry is on screen, and about the section otherwise."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (should (= (code-reader-chat--line-target view) 1))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (code-reader-collapse-all))
    (should-not (code-reader-chat--line-target view))))

(ert-deftest code-reader-test-a-question-about-a-line-is-sent-as-follow-up-line ()
  "A question about a highlighted line is a follow_up_line request naming the line, and any other is a follow_up."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (let* ((section (code-reader-session-section-by-id view "lq-s1"))
           (by-line (code-reader-chat--request view section "Why?" "chat-1" (code-reader-chat--line-target view)))
           (by-section (code-reader-chat--request view section "Why?" "chat-2" nil)))
      (should (equal (plist-get by-line :task) "follow_up_line"))
      (should (= (plist-get by-line :line) 1))
      (should (= (plist-get (plist-get by-line :target) :start_line) 1))
      (should (= (plist-get (plist-get by-line :target) :end_line) 2))
      (should (equal (plist-get by-section :task) "follow_up"))
      (should-not (plist-get by-section :line)))))

(ert-deftest code-reader-test-the-question-box-names-the-highlighted-line ()
  "The question box says which line the question is about, when a line is highlighted."
  (code-reader-test--with-panes 200 code-reader-test--line-question-sections
    (code-reader-ui-render view nil nil t)
    (with-current-buffer source (goto-char (code-reader-test--line-pos source 1)))
    (code-reader-sync--run-point view)
    (should (string-match-p "About line 1 of lines 1–2" (code-reader-chat--header view)))))

(ert-deftest code-reader-test-the-key-guide-says-a-asks-about-the-line-or-the-section ()
  "The key guide names what a asks about."
  (let ((text (mapconcat #'substring-no-properties (code-reader-guide--lines) "\n")))
    (should (string-match-p "a: ask about the highlighted line or section" text))))

;;; End-to-end (real engine and fake claude)

(ert-deftest code-reader-test-e2e-explain-file-through-engine ()
  "A real engine answers a whole-file explain request with sections covering the file."
  :tags '(e2e)
  (let* ((root code-reader-package-root)
         (engine (expand-file-name "engine/__main__.py" root))
         (fixture (expand-file-name "tests/fixtures/fake_claude.py" root)))
    (skip-unless (file-exists-p engine))
    (skip-unless (file-executable-p fixture))
    (skip-unless (executable-find "python3"))
    (let* ((tmp (file-name-as-directory (make-temp-file "cr-e2e-" t)))
           (socket (expand-file-name "e.sock" tmp))
           (project (expand-file-name "project/" tmp))
           (file (expand-file-name "lisp/sample.el" project))
           (buffer nil)
           (view nil)
           (code-reader-socket-file socket)
           (code-reader-state-directory (expand-file-name "state/" tmp))
           (code-reader-claude-command fixture))
      (skip-unless (< (string-bytes socket) 100))
      (unwind-protect
          (progn
            (make-directory (expand-file-name ".git" project) t)
            (make-directory (file-name-directory file) t)
            (with-temp-file file
              (insert "(defun sample-double (x)\n  \"Double X.\"\n  (* x 2))\n"))
            (setq buffer (find-file-noselect file))
            (setq view (code-reader-session-view-for buffer))
            (with-current-buffer buffer
              (let ((lines (code-reader-session-whole-file-lines buffer)))
                (code-reader-session-explain view "explain_file" (car lines) (cdr lines)
                                             (code-reader-test--line-pos buffer 3))))
            (should (code-reader-test--wait
                     (lambda () (memq (code-reader-view-status view) '(ready cached error)))
                     120))
            (should (eq (code-reader-view-status view) 'ready))
            (should (code-reader-view-sections view))
            (should (plist-get (code-reader-view-last-result view) :summary))
            ;; The fake engine answers with the section that covers the target: the whole
            ;; file, which is four lines here because the text ends with a newline.
            (let ((section (car (code-reader-view-sections view))))
              (should (equal (plist-get section :start-line) 1))
              (should (equal (plist-get section :end-line) 4)))
            ;; The explanation is an Org document, and the cache keeps that document.
            (should (string-match-p "^\\* Lines 1–4" (code-reader-view-document view)))
            (should (directory-files-recursively (expand-file-name "state/cache/" tmp) "\\.org\\'"))
            ;; The engine reports the file it stored the explanation in, and it exists.
            (should (file-exists-p (code-reader-view-cache-path view)))
            ;; Emacs finds the file the engine wrote, by the names it computes itself.
            (should (equal (plist-get (code-reader-cache-find view) :key)
                           (code-reader-view-explanation-key view)))
            ;; A question is nested under its section, in the document and in the cache file.
            (let ((chat-id "e2e-chat"))
              (setq code-reader-chat--pending (list (cons chat-id view)))
              (code-reader--send (code-reader-chat--request view (car (code-reader-view-sections view))
                                                            "What does it do?" chat-id))
              (should (code-reader-test--wait (lambda () (null code-reader-chat--pending)) 120))
              (should (string-match-p "\\*\\* Question: What does it do\\?" (code-reader-view-document view)))
              (let ((cached (car (directory-files-recursively (expand-file-name "state/cache/" tmp)
                                                              "\\.org\\'"))))
                (should (string-match-p "\\*\\* Question: What does it do\\?"
                                      (with-temp-buffer
                                        (insert-file-contents cached)
                                        (buffer-string))))
              ;; A line-by-line detail, from the same engine, is kept in the same file with the question.
              (code-reader-session-explain-detail view)
              (should (code-reader-test--wait
                       (lambda () (string-match-p "Detail explanation" (or (code-reader-view-document view) "")))
                       120))
              (should-not (code-reader-view-detail view))
              (should (string-match-p "^  - 1$" (code-reader-view-document view)))
              (should (string-match-p "\\*\\* Question: What does it do\\?" (code-reader-view-document view)))
              (should (string-match-p "\\*\\* Detail explanation"
                                      (with-temp-buffer
                                        (insert-file-contents cached)
                                        (buffer-string)))))))
        (when view
          (code-reader-session-dispose view))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))
        (when (code-reader-transport-connected-p)
          (code-reader-transport-shutdown)
          (code-reader-test--wait (lambda () (not (code-reader-transport-connected-p))) 5))
        (when (process-live-p code-reader-transport--engine)
          (delete-process code-reader-transport--engine))
        (setq code-reader-transport--engine nil)
        (when (file-directory-p tmp)
          (delete-directory tmp t))))))

(ert-deftest code-reader-test-claude-label-comes-from-the-engine ()
  "The new/resumed label follows the engine's session_resumed flag, not history."
  (should (equal (code-reader-session--claude-label
                  '(:cache_hit t :session_resumed :null)) "cached"))
  (should (equal (code-reader-session--claude-label
                  '(:cache_hit :false :session_resumed t :session_id "s")) "resumed"))
  (should (equal (code-reader-session--claude-label
                  '(:cache_hit :false :session_resumed :false :session_id "s")) "new"))
  (should (equal (code-reader-session--claude-label '(:cache_hit :false)) "unknown")))

(ert-deftest code-reader-test-whole-file-lines-ignore-narrowing ()
  "The whole-file range covers every line, even when the buffer is narrowed."
  (with-temp-buffer
    (insert "a\nb\nc\n")
    (should (equal (code-reader-session-whole-file-lines (current-buffer)) '(1 . 4)))
    (narrow-to-region 1 2)
    (should (equal (code-reader-session-whole-file-lines (current-buffer)) '(1 . 4)))))

(ert-deftest code-reader-test-explain-file-header-label ()
  "The header calls a whole-file explanation a file explanation."
  (should (equal (code-reader-ui--task-label "explain_file") "file"))
  (should (equal (code-reader-ui--task-label "explain_block") "block"))
  (should (equal (code-reader-ui--task-label "explain_function") "function")))

;;; Diagrams (code-reader-diagram.el)

(defun code-reader-test--fake-mmdc (dir body)
  "Write a shell script in DIR that runs BODY as the Mermaid CLI, and return its path."
  (let ((script (expand-file-name "fake-mmdc" dir)))
    (with-temp-file script
      (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes script #o755)
    script))

(defconst code-reader-test--mmdc-writes-png
  "prev=\"\"
out=\"\"
for arg in \"$@\"; do
  if [ \"$prev\" = \"-o\" ]; then out=\"$arg\"; fi
  prev=\"$arg\"
done
printf 'PNG' > \"$out\"
exit 0"
  "Fake mmdc body: writes the bytes PNG to the file after -o.")

(defconst code-reader-test--mmdc-fails
  "echo 'Parse error on line 2' >&2
exit 1"
  "Fake mmdc body: prints a parse error and exits with status 1.")

(ert-deftest code-reader-test-diagram-link-on-line-finds-the-diagram-file ()
  "A line shows the diagram link it holds: a Mermaid file, with or without a description."
  (with-temp-buffer
    (insert "  Diagram: [[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]\n")
    (insert "  No link here.\n")
    (insert "  [[file:notes.org][notes]] [[file:../x.mmd][bad]]\n")
    (insert "  [[file:plain.mmd]]\n")
    (goto-char (point-min))
    (should (equal (code-reader-diagram-link-on-line)
                   '("checkout-url.mmd" . "Sequence diagram of checkoutUrl")))
    (forward-line 1)
    (should-not (code-reader-diagram-link-on-line))
    (forward-line 1)
    (should-not (code-reader-diagram-link-on-line))
    (forward-line 1)
    (should (equal (code-reader-diagram-link-on-line) '("plain.mmd" . "plain.mmd")))))

;;; Showing the explanation and its diagram again (SPC c r r, SPC c r d)

(defconst code-reader-test--changed-diagram-text
  "* Changed files
:PROPERTIES:
:KIND: changed_files
:END:
  - sample.el
    - lisp/sample.el
** Diagrams
*** Flow
:PROPERTIES:
:KIND: changed_answer
:CREATED: 2026-12-22T10:00:00
:DIAGRAM: first-flow.mmd
:END:
Diagram: [[file:first-flow.mmd][First flow]]
*** Later
:PROPERTIES:
:KIND: changed_answer
:CREATED: 2026-12-22T11:00:00
:DIAGRAM: later.mmd
:END:
Diagram: [[file:later.mmd][Later flow]]
"
  "A Changed files list with two diagram answers.  The first diagram is first-flow.mmd.")

(defun code-reader-test--append-changed-files (explanation)
  "Add the Changed files list used by the diagram tests to the end of EXPLANATION."
  (with-current-buffer explanation
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (point-max))
        (insert "\n" code-reader-test--changed-diagram-text)))))

(ert-deftest code-reader-test-first-changed-diagram-is-the-first-link-under-changed-files ()
  "The first diagram link under the Changed files list is returned with its title and line.
A diagram link above the list does not count, and a list with no diagram gives nothing."
  (with-temp-buffer
    (org-mode)
    (insert "* Summary\n[[file:above.mmd][Above]]\n" code-reader-test--changed-diagram-text)
    (goto-char (point-min))
    (let ((link (code-reader-diagram--first-changed-link)))
      (should (equal (car link) "first-flow.mmd"))
      (should (equal (nth 1 link) "First flow"))
      (goto-char (nth 2 link))
      (should (looking-at "Diagram: \\[\\[file:first-flow\\.mmd"))))
  (with-temp-buffer
    (org-mode)
    (insert "* Changed files\n:PROPERTIES:\n:KIND: changed_files\n:END:\n  - a.el\n    - x/a.el\n")
    (goto-char (point-min))
    (should-not (code-reader-diagram--first-changed-link)))
  (with-temp-buffer
    (org-mode)
    (insert "* Summary\n[[file:above.mmd][Above]]\n")
    (goto-char (point-min))
    (should-not (code-reader-diagram--first-changed-link))))

(ert-deftest code-reader-test-show-explanation-moves-the-cursor-into-the-explanation ()
  "SPC c r r from the source shows the explanation in its own window and moves the cursor
there.  Claude is not asked, and a view with no saved explanation sends nothing either."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (setf (code-reader-view-task view) "explain_file")
    (let ((sent nil))
      (cl-letf (((symbol-function 'code-reader-transport-connect)
                 (lambda (callback) (funcall callback nil)))
                ((symbol-function 'code-reader--send)
                 (lambda (request) (push request sent))))
        (select-window src-win)
        (code-reader-show-explanation))
      (should (eq (selected-window) exp-win))
      (should (eq (window-buffer exp-win) (code-reader-view-explanation-buffer view)))
      (should-not sent))))

(ert-deftest code-reader-test-show-diagram-opens-the-first-changed-diagram-when-none-is-open ()
  "SPC c r d from the explanation, with no picture open, draws the first diagram under the
Changed files list, in the explanation's window, and the cursor goes to the picture.
The picture's return place is the explanation."
  (let* ((dir (make-temp-file "cr-show-diagram" t))
         (rendered nil)
         (picture nil))
    (unwind-protect
        (code-reader-test--with-panes 200 code-reader-test--window-sections
          (setf (code-reader-view-task view) "explain_file"
                (code-reader-view-cache-path view)
                (expand-file-name "whole-file-English-abc.org" dir))
          (with-temp-file (expand-file-name "first-flow.mmd" dir) (insert "sequenceDiagram\n"))
          (code-reader-test--append-changed-files (code-reader-view-explanation-buffer view))
          (cl-letf (((symbol-function 'code-reader-diagram--render)
                     (lambda (source _scale callback)
                       (setq rendered source)
                       (funcall callback nil "stub"))))
            (select-window exp-win)
            (code-reader-show-diagram))
          (setq picture (code-reader-diagram--existing-buffer view))
          (should picture)
          (should (equal rendered (expand-file-name "first-flow.mmd" dir)))
          (should (eq (window-buffer (selected-window)) picture))
          (should (equal (buffer-local-value 'code-reader-diagram--title picture) "First flow"))
          (should (eq (car (buffer-local-value 'code-reader-diagram--return picture))
                      (code-reader-view-explanation-buffer view))))
      (when (buffer-live-p picture) (kill-buffer picture))
      (delete-directory dir t))))

(ert-deftest code-reader-test-show-diagram-in-a-picture-draws-the-same-file-again ()
  "SPC c r d in the picture draws the same diagram again from its file, and the cursor
stays in the picture."
  (let* ((dir (make-temp-file "cr-show-diagram" t))
         (renders nil)
         (picture nil))
    (unwind-protect
        (code-reader-test--with-panes 200 code-reader-test--window-sections
          (setf (code-reader-view-task view) "explain_file"
                (code-reader-view-cache-path view)
                (expand-file-name "whole-file-English-abc.org" dir))
          (with-temp-file (expand-file-name "first-flow.mmd" dir) (insert "sequenceDiagram\n"))
          (code-reader-test--append-changed-files (code-reader-view-explanation-buffer view))
          (cl-letf (((symbol-function 'code-reader-diagram--render)
                     (lambda (source _scale callback)
                       (push source renders)
                       (funcall callback nil "stub"))))
            (select-window exp-win)
            (code-reader-show-diagram)
            (setq picture (code-reader-diagram--existing-buffer view))
            (code-reader-show-diagram))
          (should (equal renders (list (expand-file-name "first-flow.mmd" dir)
                                       (expand-file-name "first-flow.mmd" dir))))
          (should (eq (current-buffer) picture))
          (should (eq (window-buffer (selected-window)) picture)))
      (when (buffer-live-p picture) (kill-buffer picture))
      (delete-directory dir t))))

(ert-deftest code-reader-test-show-diagram-keeps-the-zoom-of-the-open-picture ()
  "SPC c r d from the explanation moves the cursor to the picture that is open, and keeps
its zoom.  SPC c r d in the picture keeps the zoom too.  Each draws the same file again."
  (let* ((dir (make-temp-file "cr-show-diagram" t))
         (picture-file (expand-file-name "picture.png" dir))
         (source (expand-file-name "first-flow.mmd" dir))
         (renders 0))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture-file)
          (with-temp-file source (insert "sequenceDiagram\n    A->>B: hi\n"))
          (pcase-let ((`(,explanation ,view ,window ,diagram)
                       (code-reader-test--diagram-on-screen picture-file source)))
            (unwind-protect
                (let ((explanation-window (split-window window nil 'left)))
                  (set-window-buffer explanation-window explanation)
                  (push view code-reader-session--views)
                  (with-current-buffer diagram
                    (setq code-reader-diagram--zoom 2.0))
                  (cl-letf (((symbol-function 'code-reader-diagram--render)
                             (lambda (_source _scale callback)
                               (cl-incf renders)
                               (funcall callback picture-file nil))))
                    (select-window explanation-window)
                    (code-reader-show-diagram)
                    (should (eq (selected-window) window))
                    (should (eq (window-buffer window) diagram))
                    (should (= (buffer-local-value 'code-reader-diagram--zoom diagram) 2.0))
                    (code-reader-show-diagram)
                    (should (eq (selected-window) window))
                    (should (= (buffer-local-value 'code-reader-diagram--zoom diagram) 2.0))
                    (should (= renders 2))))
              (setq code-reader-session--views (delq view code-reader-session--views))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(defun code-reader-test--follow-layout (dir picture-file with-diagram)
  "Show a picture of an old explanation in the only window, with a new explanation above it.
The new explanation's Changed files list links to first-flow.mmd in DIR when WITH-DIAGRAM.
Return (OLD-EXPLANATION OLD-VIEW PICTURE-WINDOW OLD-DIAGRAM NEW-VIEW NEW-EXPLANATION
EXPLANATION-WINDOW)."
  (pcase-let ((`(,old-explanation ,old-view ,picture-window ,old-diagram)
               (code-reader-test--diagram-on-screen picture-file (expand-file-name "old.mmd" dir))))
    (let* ((new-explanation (generate-new-buffer " *cr-new-explanation*"))
           (new-view (code-reader-view--create :file "/nonexistent/new.el"
                                               :cache-path (expand-file-name "whole-file-English-new.org" dir)
                                               :explanation-buffer new-explanation))
           (explanation-window (split-window picture-window nil 'above)))
      (with-current-buffer new-explanation
        (org-mode)
        (insert "* Summary\n")
        (when with-diagram
          (code-reader-test--append-changed-files new-explanation)))
      (set-window-buffer explanation-window new-explanation)
      (list old-explanation old-view picture-window old-diagram
            new-view new-explanation explanation-window))))

(ert-deftest code-reader-test-follow-draws-the-new-explanations-first-diagram-keeping-zoom-and-place ()
  "A picture of another explanation is drawn again from the first Changed files diagram of the
explanation shown beside it.  It keeps the zoom and the place it had.  The cursor stays in the
explanation, and `, q' goes back to that explanation."
  (let* ((dir (make-temp-file "cr-follow" t))
         (picture-file (expand-file-name "picture.png" dir))
         (renders nil))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture-file)
          (with-temp-file (expand-file-name "first-flow.mmd" dir)
            (insert "sequenceDiagram\n    A->>B: hi\n"))
          ;; A wide picture, so that the view can be moved across it.  Vertical scroll is
          ;; not set in batch, where there is no display, so only the horizontal place is checked.
          (cl-letf (((symbol-function 'code-reader-diagram--measure)
                     (lambda (_picture _scale) (cons (cons 4000 3000) 1.0)))
                    ((symbol-function 'code-reader-diagram--render)
                     (lambda (source _scale callback)
                       (push source renders)
                       (funcall callback picture-file nil))))
            (pcase-let ((`(,old-explanation ,old-view ,picture-window ,old-diagram
                           ,new-view ,new-explanation ,explanation-window)
                         (code-reader-test--follow-layout dir picture-file t)))
              (unwind-protect
                  (progn
                    (with-current-buffer old-diagram
                      (setq code-reader-diagram--zoom 2.0))
                    (code-reader-diagram--redraw old-diagram picture-window)
                    (set-window-hscroll picture-window 3)
                    (should (buffer-local-value 'code-reader-diagram--size old-diagram))
                    (should (= (window-hscroll picture-window) 3))
                    (select-window explanation-window)
                    (code-reader-diagram-follow new-view)
                    (let ((new-diagram (code-reader-diagram--buffer new-view)))
                      (should (eq (window-buffer picture-window) new-diagram))
                      (should (member (expand-file-name "first-flow.mmd" dir) renders))
                      (should (eq (buffer-local-value 'code-reader-diagram--view new-diagram) new-view))
                      (should (= (buffer-local-value 'code-reader-diagram--zoom new-diagram) 2.0))
                      (should (= (window-hscroll picture-window) 3))
                      (should (eq (selected-window) explanation-window))
                      (should (eq (car (buffer-local-value 'code-reader-diagram--return new-diagram))
                                  new-explanation))))
                (when (get-buffer (code-reader-diagram--buffer-name new-view))
                  (kill-buffer (code-reader-diagram--buffer-name new-view)))
                (code-reader-test--cleanup-diagram-on-screen old-explanation old-view)
                (when (buffer-live-p new-explanation) (kill-buffer new-explanation))))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-follow-leaves-the-picture-alone-when-the-explanation-has-no-diagram ()
  "An explanation whose Changed files list has no diagram does not replace the picture beside it."
  (let* ((dir (make-temp-file "cr-follow" t))
         (picture-file (expand-file-name "picture.png" dir))
         (renders nil))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture-file)
          (cl-letf (((symbol-function 'code-reader-diagram--render)
                     (lambda (source _scale callback)
                       (push source renders)
                       (funcall callback picture-file nil))))
            (pcase-let ((`(,old-explanation ,old-view ,picture-window ,old-diagram
                           ,new-view ,new-explanation ,_explanation-window)
                         (code-reader-test--follow-layout dir picture-file nil)))
              (unwind-protect
                  (progn
                    (code-reader-diagram-follow new-view)
                    (should (eq (window-buffer picture-window) old-diagram))
                    (should-not renders))
                (code-reader-test--cleanup-diagram-on-screen old-explanation old-view)
                (when (buffer-live-p new-explanation) (kill-buffer new-explanation))))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-follow-does-nothing-for-its-own-picture-or-a-hidden-explanation ()
  "A picture is not replaced by the explanation it already shows, nor by an explanation that
is not on screen."
  (let* ((dir (make-temp-file "cr-follow" t))
         (picture-file (expand-file-name "picture.png" dir))
         (renders nil))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture-file)
          (with-temp-file (expand-file-name "first-flow.mmd" dir)
            (insert "sequenceDiagram\n    A->>B: hi\n"))
          (cl-letf (((symbol-function 'code-reader-diagram--render)
                     (lambda (source _scale callback)
                       (push source renders)
                       (funcall callback picture-file nil))))
            (pcase-let ((`(,old-explanation ,old-view ,picture-window ,old-diagram
                           ,new-view ,new-explanation ,explanation-window)
                         (code-reader-test--follow-layout dir picture-file t)))
              (unwind-protect
                  (progn
                    (code-reader-diagram-follow old-view)
                    (should (eq (window-buffer picture-window) old-diagram))
                    (delete-window explanation-window)
                    (code-reader-diagram-follow new-view)
                    (should (eq (window-buffer picture-window) old-diagram))
                    (should-not renders))
                (code-reader-test--cleanup-diagram-on-screen old-explanation old-view)
                (when (buffer-live-p new-explanation) (kill-buffer new-explanation))))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-carried-picture-is-not-drawn-over-an-explanation ()
  "A late picture that replaces another picture does nothing once its window shows an explanation."
  (let* ((explanation (generate-new-buffer " *cr-carry-guard*"))
         (view (code-reader-view--create :file "/nonexistent/guard.el"
                                         :explanation-buffer explanation))
         (window (progn (delete-other-windows) (selected-window)))
         (picture-file (make-temp-file "cr-carry" nil ".png")))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture-file)
          (set-window-buffer window explanation)
          (code-reader-diagram--show view "Guard" "/nonexistent/guard.mmd" (list explanation 1 1)
                                     window picture-file nil 'carry)
          (should (eq (window-buffer window) explanation))
          (should-not (get-buffer (code-reader-diagram--buffer-name view))))
      (when (get-buffer (code-reader-diagram--buffer-name view))
        (kill-buffer (code-reader-diagram--buffer-name view)))
      (kill-buffer explanation)
      (delete-file picture-file))))

(ert-deftest code-reader-test-showing-another-explanation-moves-the-picture-to-its-first-diagram ()
  "Showing a file's explanation (as SPC c r r does) moves a picture of another explanation to
that file's first Changed files diagram, at the zoom the picture had."
  (require 'code-reader-commands)
  (let* ((dir (make-temp-file "cr-follow-show" t))
         (picture-file (expand-file-name "picture.png" dir))
         (renders nil)
         (old-explanation nil)
         (old-diagram nil))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture-file)
          (with-temp-file (expand-file-name "first-flow.mmd" dir) (insert "sequenceDiagram\n"))
          (cl-letf (((symbol-function 'code-reader-diagram--measure)
                     (lambda (_picture _scale) (cons (cons 4000 3000) 1.0)))
                    ((symbol-function 'code-reader-diagram--render)
                     (lambda (source _scale callback)
                       (push source renders)
                       (funcall callback picture-file nil))))
            (code-reader-test--with-panes 200 code-reader-test--window-sections
              (setf (code-reader-view-cache-path view)
                    (expand-file-name "whole-file-English-abc.org" dir))
              (with-current-buffer (code-reader-view-explanation-buffer view)
                (code-reader-test--append-changed-files (current-buffer)))
              (setq old-explanation (generate-new-buffer " *cr-old-explanation*"))
              (let* ((old-view (code-reader-view--create :file "/nonexistent/old.el"
                                                         :explanation-buffer old-explanation))
                     (picture-window (split-window exp-win nil 'below)))
                (code-reader-diagram--show old-view "Old" "/nonexistent/old.mmd"
                                           (list old-explanation 1 1) picture-window picture-file nil)
                (setq old-diagram (code-reader-diagram--buffer old-view))
                (with-current-buffer old-diagram
                  (setq code-reader-diagram--zoom 2.0))
                (select-window exp-win)
                (code-reader-commands--show view)
                (should (eq (window-buffer picture-window) (code-reader-diagram--buffer view)))
                (should (= (buffer-local-value 'code-reader-diagram--zoom
                                               (code-reader-diagram--buffer view))
                           2.0))
                (should (member (expand-file-name "first-flow.mmd" dir) renders))
                (should (eq (selected-window) exp-win)))))
          (when (buffer-live-p old-diagram) (kill-buffer old-diagram)))
      (when (buffer-live-p old-explanation) (kill-buffer old-explanation))
      (delete-directory dir t))))

(ert-deftest code-reader-test-explanation-load-runs-the-loaded-functions-for-an-explanation-only ()
  "The loaded functions run when a whole-file explanation arrives, and not for an answer to a question."
  (let ((loaded nil))
    (let ((code-reader-session-loaded-functions (list (lambda (view) (push view loaded)))))
      (code-reader-test--with-panes 200 code-reader-test--window-sections
        (should (equal loaded (list view)))
        (setf (code-reader-view-pending-id view) "ask-1"
              (code-reader-view-status view) 'queued)
        (code-reader-session-handle-event
         (code-reader-test--result "ask-1" code-reader-test--window-sections :task "follow_up"))
        (should (equal loaded (list view)))))))

(ert-deftest code-reader-test-diagram-source-must-exist-beside-the-explanation ()
  "A diagram is looked up in the folder of the saved explanation, and only when it exists."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (view (code-reader-view--create :cache-path (expand-file-name "whole-file-English-abc.org" dir))))
    (unwind-protect
        (progn
          (should-error (code-reader-diagram--source-file view "gone.mmd") :type 'user-error)
          (with-temp-file (expand-file-name "here.mmd" dir) (insert "sequenceDiagram\n"))
          (should (equal (code-reader-diagram--source-file view "here.mmd")
                         (expand-file-name "here.mmd" dir)))
          (should-error (code-reader-diagram--source-file (code-reader-view--create) "here.mmd")
                        :type 'user-error))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-picture-name-follows-the-source ()
  "A picture is named by its source, its scale and the render arguments."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (source (expand-file-name "a.mmd" dir)))
    (unwind-protect
        (progn
          (with-temp-file source (insert "sequenceDiagram\n    A->>B: hi\n"))
          (let ((first (code-reader-diagram--render-file source 2)))
            (should (string-prefix-p (expand-file-name "render" dir) first))
            (should (string-suffix-p ".png" first))
            (should (equal first (code-reader-diagram--render-file source 2)))
            (should-not (equal first (code-reader-diagram--render-file source 4)))
            (with-temp-file source (insert "sequenceDiagram\n    A->>C: hi\n"))
            (should-not (equal first (code-reader-diagram--render-file source 2)))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-render-runs-the-cli-and-reuses-the-picture ()
  "Rendering runs the Mermaid CLI in a process, keeps the picture, and does not run it again."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (code-reader-mermaid-command (code-reader-test--fake-mmdc dir code-reader-test--mmdc-writes-png))
         (source (expand-file-name "a.mmd" dir))
         (result nil)
         (done nil))
    (unwind-protect
        (progn
          (with-temp-file source (insert "sequenceDiagram\n    A->>B: hi\n"))
          (code-reader-diagram--render source 2
                                       (lambda (picture error-text)
                                         (setq result (cons picture error-text) done t)))
          (should (code-reader-test--wait (lambda () done) 20))
          (should (file-exists-p (car result)))
          (should-not (cdr result))
          (should (equal (with-temp-buffer (insert-file-contents-literally (car result)) (buffer-string))
                         "PNG"))
          (let (again)
            (code-reader-diagram--render source 2 (lambda (picture _error) (setq again picture)))
            (should (equal again (car result)))))
      (delete-directory dir t))))

(defconst code-reader-test--mmdc-refuses-semicolons
  "input=\"\"
out=\"\"
prev=\"\"
for arg in \"$@\"; do
  if [ \"$prev\" = \"-i\" ]; then input=\"$arg\"; fi
  if [ \"$prev\" = \"-o\" ]; then out=\"$arg\"; fi
  prev=\"$arg\"
done
if grep -v '^%%' \"$input\" | sed 's/#[A-Za-z0-9_]*;//g' | grep -q ';'; then
  echo 'Parse error on line 2: a semicolon ends the statement' >&2
  exit 1
fi
printf 'PNG' > \"$out\"
exit 0"
  "Fake mmdc body: fails like Mermaid on a semicolon outside a %% comment, else writes PNG.
An entity code such as #59; or #quot; is a legal character reference, so its semicolon does not count.")

(ert-deftest code-reader-test-diagram-mermaid-text-escapes-semicolons-outside-comments ()
  "A semicolon outside a %% comment is written as the entity #59;, and the comments are left alone."
  (should (equal (code-reader-diagram--mermaid-text
                  "sequenceDiagram\n    Note over P: a; b\n%% jump {\"element\":\"a; b\"}\n")
                 "sequenceDiagram\n    Note over P: a#59; b\n%% jump {\"element\":\"a; b\"}\n")))

(ert-deftest code-reader-test-diagram-mermaid-text-keeps-an-entity-code-already-there ()
  "An entity code such as #59; is not escaped again, so it does not become #59#59;."
  (should (equal (code-reader-diagram--mermaid-text "    Note over P: a#59; b; c\n")
                 "    Note over P: a#59; b#59; c\n")))

(ert-deftest code-reader-test-diagram-mermaid-text-keeps-a-named-entity-semicolon ()
  "A named entity such as #quot; keeps its semicolon, and a plain semicolon is still escaped."
  (should (equal (code-reader-diagram--mermaid-text "    Note over P: say #quot;hi#quot; then; go\n")
                 "    Note over P: say #quot;hi#quot; then#59; go\n")))

(ert-deftest code-reader-test-diagram-mermaid-text-keeps-a-colour-semicolon ()
  "A colour such as #fff; in a style line keeps its semicolon, so the colour still applies."
  (should (equal (code-reader-diagram--mermaid-text "    style A fill:#fff;\n")
                 "    style A fill:#fff;\n")))

(ert-deftest code-reader-test-diagram-mermaid-text-writes-back-an-earlier-escaped-entity ()
  "A code that an earlier escape made into #quot#59; is written back as #quot;."
  (should (equal (code-reader-diagram--mermaid-text "    Note over P: say #quot#59;hi#quot#59;\n")
                 "    Note over P: say #quot;hi#quot;\n")))

(ert-deftest code-reader-test-diagram-mermaid-text-quotes-an-arrow-label-with-a-bracket-or-at-sign ()
  "An unquoted arrow label with a bracket or an @ is written in quotes, so Mermaid can read it.
A plain label and a label already in quotes are kept, and so is a comment."
  (should (equal (code-reader-diagram--mermaid-text
                  (concat "    L e13@-->|14. [13] Submit through| C\n"
                          "    S -->|13. Submit with the return URL| C\n"
                          "    C -->|\"15. Already quoted [x]\"| R\n"
                          "%% jump {\"label\":\"|[x]|\"}\n"))
                 (concat "    L e13@-->|\"14. [13] Submit through\"| C\n"
                         "    S -->|13. Submit with the return URL| C\n"
                         "    C -->|\"15. Already quoted [x]\"| R\n"
                         "%% jump {\"label\":\"|[x]|\"}\n"))))

(ert-deftest code-reader-test-diagram-mermaid-text-quotes-a-label-and-escapes-its-quotes-and-semicolons ()
  "A label in quotes keeps the straight quotes as #quot; and its semicolon as #59;."
  (should (equal (code-reader-diagram--mermaid-text "    A -->|say \"hi\" [x]; now| B\n")
                 "    A -->|\"say #quot;hi#quot; [x]#59; now\"| B\n"))
  (should (equal (code-reader-diagram--mermaid-text "    D -->|\"1. Starts (button \"Save\")\"| E\n")
                 "    D -->|\"1. Starts (button #quot;Save#quot;)\"| E\n")))

(ert-deftest code-reader-test-diagram-render-escapes-semicolons-before-drawing ()
  "A diagram saved with a semicolon in a label is drawn from a copy with the semicolon escaped.
The saved file keeps its text."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (code-reader-mermaid-command (code-reader-test--fake-mmdc dir code-reader-test--mmdc-refuses-semicolons))
         (source (expand-file-name "flow.mmd" dir))
         (result nil)
         (done nil))
    (unwind-protect
        (progn
          (with-temp-file source (insert "sequenceDiagram\n    Note over P: Terminates TLS; no upstream call\n"))
          (code-reader-diagram--render source 2
                                       (lambda (picture error-text)
                                         (setq result (cons picture error-text) done t)))
          (should (code-reader-test--wait (lambda () done) 20))
          (should-not (cdr result))
          (should (file-exists-p (car result)))
          (should (string-match-p "TLS; no upstream"
                                  (with-temp-buffer (insert-file-contents source) (buffer-string)))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-remote-source-sends-the-escaped-text-with-its-checksum ()
  "A remote client gets the escaped Mermaid text, and its checksum is the checksum of that text."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (source (expand-file-name "flow.mmd" dir))
         (view (code-reader-view--create :file "/nonexistent/sample.el"))
         (buffer (code-reader-diagram--buffer view)))
    (unwind-protect
        (progn
          (with-temp-file source (insert "sequenceDiagram\n    Note over P: Terminates TLS; no upstream call\n"))
          (with-current-buffer buffer
            (setq code-reader-diagram--source source))
          (let* ((sent (code-reader-diagram--remote-source buffer))
                 (text (plist-get sent :text)))
            (should (string-match-p "TLS#59; no upstream" text))
            (should (equal (plist-get sent :key)
                           (secure-hash 'sha256 (encode-coding-string text 'utf-8))))))
      (kill-buffer buffer)
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-render-reports-the-cli-message-on-failure ()
  "A failed render gives the Mermaid CLI's message and leaves no picture behind."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (code-reader-mermaid-command (code-reader-test--fake-mmdc dir code-reader-test--mmdc-fails))
         (source (expand-file-name "bad.mmd" dir))
         (result nil)
         (done nil))
    (unwind-protect
        (progn
          (with-temp-file source (insert "Caller -> Service\n"))
          (code-reader-diagram--render source 2
                                       (lambda (picture error-text)
                                         (setq result (cons picture error-text) done t)))
          (should (code-reader-test--wait (lambda () done) 20))
          (should-not (car result))
          (should (string-match-p "Parse error on line 2" (cdr result)))
          (should-not (file-exists-p (code-reader-diagram--render-file source 2))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-back-restores-the-explanation-where-it-was ()
  "q in a diagram puts the explanation back in its window, at the same point and scroll."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (window (selected-window))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number)))
            (goto-char (point-min))
            (forward-line 120))
          (set-window-buffer window explanation)
          (set-window-start window (with-current-buffer explanation
                                     (save-excursion (goto-char (point-min)) (forward-line 100) (point))) t)
          (set-window-point window (with-current-buffer explanation (point)))
          (let ((point (window-point window))
                (start (window-start window)))
            (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                                       (list explanation point start) window nil "Parse error")
            (should (eq (window-buffer window) (code-reader-diagram--buffer view)))
            (with-current-buffer (code-reader-diagram--buffer view)
              (should (string-match-p "Parse error" (buffer-string))))
            (with-selected-window window
              (code-reader-diagram-back))
            (should (eq (window-buffer window) explanation))
            (should (= (window-point window) point))
            (should (= (window-start window) start))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-picture-q-goes-back-like-comma-q ()
  "q in a picture closes its pane and shows the explanation, as , q does.
Plain q is quit-window in special mode, which would show another buffer in the picture's window."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number))))
          (let ((picture (code-reader-test--diagram-split-window view explanation)))
            (should (eq (window-buffer picture) (code-reader-diagram--buffer view)))
            (select-window picture)
            (execute-kbd-macro "q")
            (should (= (length (window-list)) 1))
            (should (eq (window-buffer (selected-window)) explanation))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-diagram-show-at-point-renders-and-shows-the-picture ()
  "v on a diagram line renders the file beside the explanation and shows it in the pane."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (code-reader-mermaid-command (code-reader-test--fake-mmdc dir code-reader-test--mmdc-writes-png))
         (explanation (generate-new-buffer " *cr-explanation*"))
         (cache-path (expand-file-name "whole-file-English-abc.org" dir))
         (view (code-reader-view--create :file "/nonexistent/sample.el"
                                         :explanation-buffer explanation
                                         :cache-path cache-path))
         (code-reader-session--views (list view))
         (window (selected-window)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-temp-file (expand-file-name "checkout-url.mmd" dir)
            (insert "sequenceDiagram\n    A->>B: checkoutUrl\n"))
          (with-current-buffer explanation
            (insert "** Question: draw it?\n  Diagram: [[file:checkout-url.mmd][Sequence of checkoutUrl]]\n")
            (goto-char (point-min))
            (forward-line 1))
          (set-window-buffer window explanation)
          (with-selected-window window
            (code-reader-diagram-show-at-point))
          (should (code-reader-test--wait
                   (lambda () (eq (window-buffer window) (code-reader-diagram--buffer view)))
                   20))
          (with-current-buffer (code-reader-diagram--buffer view)
            (should (derived-mode-p 'code-reader-diagram-mode))
            (should (equal header-line-format " Sequence of checkoutUrl    zoom 100%")))
          (with-selected-window window
            (code-reader-diagram-back))
          (should (eq (window-buffer window) explanation)))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows)
      (delete-directory dir t))))

(ert-deftest code-reader-test-mouse-click-on-a-diagram-line-shows-the-diagram ()
  "A click on a line with a diagram link shows the diagram, as v does.
A click on any other line still jumps to the source."
  (code-reader-test--with-panes 200
      (code-reader-test--replace-explanation
       code-reader-test--window-sections "w-s1"
       "Intro explained.\n  Diagram: [[file:checkout-url.mmd][Sequence of checkoutUrl]]\n")
    (code-reader-ui-render view nil nil t)
    (let ((shown nil)
          (jumped nil))
      (cl-letf (((symbol-function 'code-reader-diagram-show-at-point)
                 (lambda ()
                   (setq shown (buffer-substring-no-properties
                                (line-beginning-position) (line-end-position)))))
                ((symbol-function 'code-reader-sync-jump-at-point)
                 (lambda () (setq jumped t))))
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (code-reader-sync-mouse-jump
           (list 'mouse-1 (list exp-win (code-reader-test--text-pos "  Diagram:") '(0 . 0) 0))))
        (should (string-match-p "Diagram: \\[\\[file:checkout-url\\.mmd\\]" shown))
        (should-not jumped)
        (setq shown nil)
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (code-reader-sync-mouse-jump
           (list 'mouse-1 (list exp-win (code-reader-test--text-pos "Intro explained.") '(0 . 0) 0))))
        (should-not shown)
        (should jumped)))))

(ert-deftest code-reader-test-clicking-the-text-of-a-diagram-link-shows-the-diagram ()
  "A click on the text of a diagram link shows the diagram, not Org's file opener.
Org would open the file from the explanation's default folder, which is not where
the diagram is, so the link text is not a file link here."
  (code-reader-test--with-panes 200
      (code-reader-test--replace-explanation
       code-reader-test--window-sections "w-s1"
       "Intro explained.\n  Diagram: [[file:checkout-url.mmd][Sequence of checkoutUrl]]\n")
    (code-reader-ui-render view nil nil t)
    (let ((shown 0))
      (cl-letf (((symbol-function 'code-reader-diagram-show-at-point)
                 (lambda () (setq shown (1+ shown)))))
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (goto-char (code-reader-test--text-pos "Sequence of checkoutUrl"))
          (org-open-at-point))
        (should (= shown 1))
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (org-open-at-mouse
           (list 'mouse-2 (list exp-win (code-reader-test--text-pos "Sequence of checkoutUrl")
                                '(0 . 0) 0))))
        (should (= shown 2))
        (with-current-buffer (code-reader-view-explanation-buffer view)
          (goto-char (code-reader-test--text-pos "Intro explained."))
          (should-not (code-reader-diagram--open-link-at-point)))
        (should (= shown 2))))))

(defconst code-reader-test--export-source
  "flowchart TD\n A[\"Application server\"] --> D[\"[5] POST pay-runs\"]\n%% jump {\"element\":\"D\",\"file\":\"config/egress-stub/presets/crezco/default.json\",\"line\":54,\"number\":5}\n"
  "A flowchart with one code link, as the engine writes it.")

(ert-deftest code-reader-test-diagram-export-github-links-each-element-to-its-diff ()
  "A linked element gets a click line to its file's diff, with the anchor GitHub uses."
  (let* ((dir (make-temp-file "cr-export" t))
         (source (expand-file-name "d.mmd" dir)))
    (unwind-protect
        (progn
          (with-temp-file source (insert code-reader-test--export-source))
          (should (equal (code-reader-diagram--github-markdown source "EH-POC" "agent-sandbox" "3499")
                         (concat "```mermaid\n"
                                 "flowchart TD\n A[\"Application server\"] --> D[\"[5] POST pay-runs\"]\n"
                                 "%% jump {\"element\":\"D\",\"file\":\"config/egress-stub/presets/crezco/default.json\",\"line\":54,\"number\":5}\n"
                                 "click D href \"https://github.com/EH-POC/agent-sandbox/pull/3499/changes#diff-d3c9fc7a71581245a4b991eb662f0f4976111cecbb85c22eb6c8cade5e686d95\" \"Open default.json diff\"\n"
                                 "```\n"))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-export-github-adds-no-click-to-a-sequence-diagram ()
  "Mermaid rejects click in a sequence diagram, so that diagram is copied without links."
  (let* ((dir (make-temp-file "cr-export" t))
         (source (expand-file-name "s.mmd" dir)))
    (unwind-protect
        (progn
          (with-temp-file source
            (insert "sequenceDiagram\n  participant P\n  P->>P: go\n"
                    "%% jump {\"element\":\"P\",\"file\":\"cmd/proxy.go\",\"line\":3,\"number\":1}\n"))
          (should-not (string-match-p "^click " (code-reader-diagram--github-markdown
                                                 source "EH-POC" "agent-sandbox" "3499"))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-export-github-finds-a-flowchart-after-its-directive ()
  "A flowchart is still a flowchart when a directive or comment line comes before its type.
The engine writes a %%{init} line for the ELK layout above the flowchart line."
  (should (code-reader-diagram--github-flowchart-p
           "%%{init: {\"flowchart\": {\"defaultRenderer\": \"elk\"}}}%%\nflowchart LR\n A-->B\n"))
  (should (code-reader-diagram--github-flowchart-p "%% a note\n\ngraph TD\n A-->B\n"))
  (should (code-reader-diagram--github-flowchart-p "flowchart TD\n A-->B\n"))
  (should-not (code-reader-diagram--github-flowchart-p
               "%%{init: {}}%%\nsequenceDiagram\n  Alice->>Bob: flowchart\n"))
  (should-not (code-reader-diagram--github-flowchart-p "sequenceDiagram\n  P->>P: graph\n"))
  (let* ((dir (make-temp-file "cr-export" t))
         (source (expand-file-name "d.mmd" dir)))
    (unwind-protect
        (progn
          (with-temp-file source
            (insert "%%{init: {\"flowchart\": {\"defaultRenderer\": \"elk\"}}}%%\n"
                    code-reader-test--export-source))
          (should (string-match-p "^click D href \"https://github.com/EH-POC/agent-sandbox/pull/3499/changes#diff-"
                                  (code-reader-diagram--github-markdown
                                   source "EH-POC" "agent-sandbox" "3499"))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-export-github-reads-the-commit-and-the-repository ()
  "The commit comes from the folder of a Changed files diagram; the repository from an SSH or HTTPS origin."
  (should (equal (code-reader-diagram--commit-in-path
                  "/cache/commits/f00c75305bf610daf9d25ac1d99d2cd2ca80dd1c/crezco-echo-flow-2.mmd")
                 "f00c75305bf610daf9d25ac1d99d2cd2ca80dd1c"))
  (should-not (code-reader-diagram--commit-in-path "/cache/cmd/proxy.go/abc/flow.mmd"))
  (should (equal (code-reader-diagram--github-repo-from-url "git@github.com:EH-POC/agent-sandbox.git")
                 '("EH-POC" . "agent-sandbox")))
  (should (equal (code-reader-diagram--github-repo-from-url "https://github.com/EH-POC/agent-sandbox")
                 '("EH-POC" . "agent-sandbox")))
  (should-not (code-reader-diagram--github-repo-from-url "git@gitlab.com:team/app.git")))

(defun code-reader-test--fake-gh (dir name body)
  "Write a fake GitHub CLI called NAME in DIR, running the shell BODY, and return its path."
  (let ((path (expand-file-name name dir)))
    (with-temp-file path (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes path #o755)
    path))

(ert-deftest code-reader-test-diagram-export-github-finds-the-pull-request-of-the-commit ()
  "The pull request is the open one when there is one, else the first listed; none or a failure gives nil."
  (let ((dir (make-temp-file "cr-gh" t))
        (api "[ \"$2\" = \"repos/EH-POC/agent-sandbox/commits/abc/pulls\" ] || exit 2\n"))
    (unwind-protect
        (progn
          (let ((code-reader-diagram-gh-program
                 (code-reader-test--fake-gh dir "open-first" (concat api "echo 'closed 3499'\necho 'open 3500'"))))
            (should (equal (code-reader-diagram--pull-request-number "EH-POC" "agent-sandbox" "abc") "3500")))
          (let ((code-reader-diagram-gh-program
                 (code-reader-test--fake-gh dir "closed-only" (concat api "echo 'closed 3499'"))))
            (should (equal (code-reader-diagram--pull-request-number "EH-POC" "agent-sandbox" "abc") "3499")))
          (let ((code-reader-diagram-gh-program
                 (code-reader-test--fake-gh dir "none" (concat api "true"))))
            (should-not (code-reader-diagram--pull-request-number "EH-POC" "agent-sandbox" "abc")))
          (let ((code-reader-diagram-gh-program
                 (code-reader-test--fake-gh dir "fails" "exit 1")))
            (should-not (code-reader-diagram--pull-request-number "EH-POC" "agent-sandbox" "abc"))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-export-github-asks-for-a-number-and-refuses-none ()
  "The typed number is returned trimmed, and an empty answer is refused."
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) " 42 ")))
    (should (equal (code-reader-diagram--ask-pull-request "f00c75305bf610daf9d25ac1d99d2cd2ca80dd1c") "42")))
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
    (should-error (code-reader-diagram--ask-pull-request "f00c75305bf610daf9d25ac1d99d2cd2ca80dd1c")
                  :type 'user-error)))

(ert-deftest code-reader-test-diagram-export-github-copies-the-block-with-the-pull-request-number ()
  "x copies the block to the kill ring and the clipboard, with the number the lookup found."
  (let* ((dir (make-temp-file "cr-export" t))
         (folder (expand-file-name "commits/f00c75305bf610daf9d25ac1d99d2cd2ca80dd1c" dir))
         (source (expand-file-name "crezco-echo-flow-2.mmd" folder))
         (copied nil)
         (kill-ring nil))
    (unwind-protect
        (progn
          (make-directory folder t)
          (with-temp-file source (insert code-reader-test--export-source))
          (let ((view (code-reader-view--create :project-root dir)))
            (cl-letf (((symbol-function 'code-reader-diagram--github-repo)
                       (lambda (_root) '("EH-POC" . "agent-sandbox")))
                      ((symbol-function 'code-reader-diagram--pull-request-number)
                       (lambda (owner repo sha)
                         (and (equal owner "EH-POC") (equal repo "agent-sandbox")
                              (equal sha "f00c75305bf610daf9d25ac1d99d2cd2ca80dd1c")
                              "3499")))
                      ((symbol-function 'code-reader-commands--copy-to-clipboard)
                       (lambda (text) (setq copied text))))
              (with-temp-buffer
                (code-reader-diagram-mode)
                (setq-local code-reader-diagram--source source)
                (setq-local code-reader-diagram--view view)
                (code-reader-diagram-export-github))))
          (should (string-prefix-p "```mermaid\n" (car kill-ring)))
          (should (equal copied (car kill-ring)))
          (should (string-match-p "pull/3499/changes#diff-d3c9fc7a" copied)))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-export-github-is-bound-to-x-and-in-the-key-table ()
  "`, x' copies the diagram for GitHub in the picture, and the key table lists it."
  (should (eq (lookup-key code-reader-diagram-leader-map "x") #'code-reader-diagram-export-github))
  (should (cl-some (lambda (row)
                     (cl-some (lambda (cell) (and cell (equal (car cell) ", x")))
                              (list (car row) (cdr row))))
                   code-reader-diagram-guide-rows)))

(ert-deftest code-reader-test-diagram-export-github-is-after-the-comma-in-motion-state ()
  "Under evil, the comma opens the picture's keys in motion state, and x is not bound on its own."
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (let* ((view (code-reader-view--create :file "/nonexistent/sample.el"))
         (diagram (code-reader-diagram--buffer view)))
    (unwind-protect
        (with-current-buffer diagram
          (evil-local-mode 1)
          (evil-motion-state)
          (should (eq (key-binding ",") #'code-reader-diagram-leader))
          (should-not (eq (key-binding "x") #'code-reader-diagram-export-github)))
      (kill-buffer diagram))))

(ert-deftest code-reader-test-diagram-keys-are-bound ()
  "`, v' shows a diagram in the explanation; in the picture `, q' goes back, + and - zoom, h j k l move, `, e' opens the source."
  (should (eq (lookup-key code-reader-explanation-leader-map "v") #'code-reader-diagram-show-at-point))
  (should (eq (lookup-key code-reader-diagram-leader-map "q") #'code-reader-diagram-back))
  (should (eq (lookup-key code-reader-diagram-leader-map "e") #'code-reader-diagram-open-source))
  (should (eq (lookup-key code-reader-diagram-mode-map "+") #'code-reader-diagram-zoom-in))
  (should (eq (lookup-key code-reader-diagram-mode-map "-") #'code-reader-diagram-zoom-out))
  (should (eq (lookup-key code-reader-diagram-mode-map "h") #'code-reader-diagram-pan-left))
  (should (eq (lookup-key code-reader-diagram-mode-map "j") #'code-reader-diagram-pan-down))
  (should (eq (lookup-key code-reader-diagram-mode-map "k") #'code-reader-diagram-pan-up))
  (should (eq (lookup-key code-reader-diagram-mode-map "l") #'code-reader-diagram-pan-right))
  (should (eq (lookup-key code-reader-explanation-leader-map "q") #'code-reader-close))
  (should (eq (lookup-key code-reader-diagram-leader-map "m") #'code-reader-diagram-toggle-split))
  (should (eq (lookup-key code-reader-explanation-leader-map "m") #'code-reader-diagram-toggle-split))
  (should (string-match-p ", m: split with the explanation"
                          (mapconcat #'identity (code-reader-diagram--key-lines) "\n"))))

(ert-deftest code-reader-test-diagram-takes-the-key-guide-panel-away ()
  "A picture in the explanation pane hides the key guide, and the picture's buffer runs the guide's hook."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (progn
          (select-window src-win)
          (setq code-reader-guide--last-window src-win)
          (select-window exp-win)
          (code-reader-guide--post-command)
          (should (code-reader-chat-panel-window))
          (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                                     (list (code-reader-view-explanation-buffer view)
                                           (window-point exp-win) (window-start exp-win))
                                     exp-win nil "Parse error")
          (should-not (code-reader-chat-panel-window))
          (should-not code-reader-guide--shown)
          (should (memq #'code-reader-guide--post-command
                        (buffer-local-value 'post-command-hook (code-reader-diagram--buffer view)))))
      (code-reader-guide-hide)
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view))))))

(ert-deftest code-reader-test-diagram-key-guide-hides-when-the-cursor-moves-to-the-picture ()
  "In a split, the key guide shown for the explanation goes when the cursor moves to the picture."
  ;; The batch frame has 25 lines, and the split leaves the explanation about 8, which is
  ;; too short for the 9-line panel.  A shorter panel shows the same thing, so use one.
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (let ((explanation (code-reader-view-explanation-buffer view))
              (code-reader-chat-lines 3))
          (select-window exp-win)
          (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                                     (list explanation (window-point exp-win) (window-start exp-win))
                                     exp-win nil "Parse error")
          (code-reader-diagram-toggle-split)
          (let ((top (code-reader-ui-explanation-window view))
                (picture (code-reader-diagram--window view)))
            (should (and top picture))
            ;; The cursor comes into the explanation from the source, as it does in use.
            (select-window src-win)
            (setq code-reader-guide--last-window src-win)
            (select-window top)
            (code-reader-guide--post-command)
            (should (code-reader-chat-panel-window))
            ;; Then the cursor moves into the picture, and the command's hooks run there.
            (select-window picture)
            (with-current-buffer (window-buffer picture)
              (run-hooks 'post-command-hook))
            (should-not (code-reader-chat-panel-window))
            (should-not code-reader-guide--shown)))
      (code-reader-guide-hide)
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view))))))

(ert-deftest code-reader-test-diagram-key-table-goes-at-the-next-key ()
  "The key table under a picture goes at the next key typed in the picture."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (let ((explanation (code-reader-view-explanation-buffer view)))
          (select-window exp-win)
          (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                                     (list explanation (window-point exp-win) (window-start exp-win))
                                     exp-win nil "Parse error")
          (should (get-buffer-window-list (code-reader-diagram--keys-buffer) nil nil))
          (with-current-buffer (window-buffer (selected-window))
            (run-hooks 'pre-command-hook))
          (should-not (get-buffer-window-list (code-reader-diagram--keys-buffer) nil nil)))
      (code-reader-guide-hide)
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view))))))

(ert-deftest code-reader-test-diagram-key-table-of-a-split-goes-at-the-next-key-in-the-explanation ()
  "In a split the key table is under the picture, and a key typed in the explanation takes it away."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (let ((explanation (code-reader-view-explanation-buffer view)))
          (select-window exp-win)
          (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                                     (list explanation (window-point exp-win) (window-start exp-win))
                                     exp-win nil "Parse error")
          (code-reader-diagram-toggle-split)
          (let* ((top (code-reader-ui-explanation-window view))
                 (picture (code-reader-diagram--window view))
                 (keys (car (get-buffer-window-list (code-reader-diagram--keys-buffer) nil nil))))
            (should (and top picture keys))
            (should (eq (window-in-direction 'below picture) keys))
            (with-current-buffer explanation
              (run-hooks 'pre-command-hook))
            (should-not (get-buffer-window-list (code-reader-diagram--keys-buffer) nil nil))
            (should (eq (window-buffer top) explanation))
            (should (eq (window-in-direction 'below top) picture))))
      (code-reader-guide-hide)
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view))))))

(ert-deftest code-reader-test-diagram-key-table-leaves-another-buffer-in-its-window ()
  "The key table goes at the next key, but a question box in the same window stays."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (unwind-protect
        (let ((explanation (code-reader-view-explanation-buffer view))
              (box (generate-new-buffer " *cr-box*")))
          (select-window exp-win)
          (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                                     (list explanation (window-point exp-win) (window-start exp-win))
                                     exp-win nil "Parse error")
          (let ((strip (car (get-buffer-window-list (code-reader-diagram--keys-buffer) nil nil))))
            (should strip)
            (set-window-buffer strip box)
            (with-current-buffer (window-buffer (selected-window))
              (run-hooks 'pre-command-hook))
            (should (window-live-p strip))
            (should (eq (window-buffer strip) box)))
          (kill-buffer box))
      (code-reader-guide-hide)
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view))))))

(defun code-reader-test--diagram-line (buffer line)
  "Return the position at the start of LINE (counted from 1) in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- line))
      (point))))

(defun code-reader-test--diagram-split-window (view explanation)
  "Show VIEW's diagram in the selected window, split with the explanation above it.
The explanation's window starts at line 101 and its point is at line 104.
Return the window of the diagram."
  (let ((window (selected-window)))
    (set-window-buffer window explanation)
    (set-window-start window (code-reader-test--diagram-line explanation 101) t)
    (set-window-point window (code-reader-test--diagram-line explanation 104))
    (code-reader-diagram--show view "Sample" "/nonexistent/sample.mmd"
                               (list explanation (window-point window) (window-start window))
                               window nil "Parse error")
    ;; The diagram window is selected now, as it is after v, so m runs in it.
    (code-reader-diagram-toggle-split)
    (code-reader-diagram--window view)))

(ert-deftest code-reader-test-diagram-m-splits-the-pane-with-the-explanation-above ()
  "m in the diagram puts the explanation above the picture, at the place it had."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number))))
          (let* ((picture (code-reader-test--diagram-split-window view explanation))
                 (top (code-reader-ui-explanation-window view)))
            (should picture)
            (should top)
            (should (eq (window-in-direction 'below top) picture))
            (should (eq (selected-window) picture))
            (should (eq (window-buffer top) explanation))
            (should (= (window-start top) (code-reader-test--diagram-line explanation 101)))
            (should (= (window-point top) (code-reader-test--diagram-line explanation 104)))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-diagram-m-in-the-picture-shows-the-picture-alone-and-back ()
  "m in the picture half shows the picture alone; m again splits it, with the explanation where it was."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number))))
          (let ((picture (code-reader-test--diagram-split-window view explanation)))
            (with-selected-window picture
              (code-reader-diagram-toggle-split))
            (should-not (code-reader-ui-explanation-window view))
            (should (eq (window-buffer picture) (code-reader-diagram--buffer view)))
            (should (eq (selected-window) picture))
            (with-selected-window picture
              (code-reader-diagram-toggle-split))
            (let ((top (code-reader-ui-explanation-window view)))
              (should top)
              (should (eq (window-in-direction 'below top) (code-reader-diagram--window view)))
              (should (= (window-point top) (code-reader-test--diagram-line explanation 104))))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-diagram-m-in-the-explanation-half-closes-the-picture-and-its-keys ()
  "m in the explanation half of a split shows the explanation alone, and the picture's key table goes with it."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number))))
          (code-reader-test--diagram-split-window view explanation)
          (let ((top (code-reader-ui-explanation-window view)))
            (with-selected-window top
              (code-reader-diagram-toggle-split))
            (should-not (code-reader-diagram--window view))
            (should (eq (selected-window) top))
            (should (eq (window-buffer top) explanation))
            (should (= 1 (length (window-list nil 'no-minibuf))))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-diagram-m-in-the-full-explanation-does-nothing ()
  "m in the explanation with no picture on screen changes nothing."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view))
         (window (selected-window)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer window explanation)
          (with-selected-window window
            (code-reader-diagram-toggle-split))
          (should (eq (window-buffer window) explanation))
          (should (= 1 (length (window-list nil 'no-minibuf)))))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-diagram-q-in-a-split-closes-the-picture-pane ()
  "q in the picture half of a split closes that half, and the explanation fills the column."
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (code-reader-session--views (list view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer explanation
            (dotimes (number 300)
              (insert (format "explanation line %03d\n" number))))
          (let ((picture (code-reader-test--diagram-split-window view explanation)))
            (with-selected-window picture
              (code-reader-diagram-back))
            (should-not (code-reader-diagram--window view))
            (let ((top (code-reader-ui-explanation-window view)))
              (should top)
              (should (eq (selected-window) top))
              (should (= 1 (length (window-list nil 'no-minibuf))))
              (should (= (window-point top) (code-reader-test--diagram-line explanation 104))))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows))))

(ert-deftest code-reader-test-diagram-v-in-a-split-shows-the-picture-below-the-explanation ()
  "v in the explanation half of a split draws the new picture in the half below, and the explanation stays."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (code-reader-mermaid-command (code-reader-test--fake-mmdc dir code-reader-test--mmdc-writes-png))
         (explanation (generate-new-buffer " *cr-explanation*"))
         (cache-path (expand-file-name "whole-file-English-abc.org" dir))
         (view (code-reader-view--create :file "/nonexistent/sample.el"
                                         :explanation-buffer explanation
                                         :cache-path cache-path))
         (code-reader-session--views (list view))
         (window (selected-window)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-temp-file (expand-file-name "first.mmd" dir)
            (insert "sequenceDiagram\n    A->>B: first\n"))
          (with-temp-file (expand-file-name "second.mmd" dir)
            (insert "sequenceDiagram\n    A->>B: second\n"))
          (with-current-buffer explanation
            (insert "** Question: first?\n  Diagram: [[file:first.mmd][First diagram]]\n"
                    "** Question: second?\n  Diagram: [[file:second.mmd][Second diagram]]\n"))
          (set-window-buffer window explanation)
          (with-selected-window window
            (set-window-point window (code-reader-test--diagram-line explanation 2))
            (code-reader-diagram-show-at-point))
          (should (code-reader-test--wait
                   (lambda () (eq (window-buffer window) (code-reader-diagram--buffer view)))
                   20))
          (with-selected-window window
            (code-reader-diagram-toggle-split))
          (let ((top (code-reader-ui-explanation-window view))
                (picture (code-reader-diagram--window view)))
            (should (and top picture))
            (with-selected-window top
              (set-window-point top (code-reader-test--diagram-line explanation 4))
              (code-reader-diagram-show-at-point))
            (should (code-reader-test--wait
                     (lambda ()
                       (string-match-p "Second diagram"
                                       (format "%s" (with-current-buffer (code-reader-diagram--buffer view)
                                                      header-line-format))))
                     20))
            (should (eq (window-buffer top) explanation))
            (should (eq (window-in-direction 'below top) (code-reader-diagram--window view)))
            (should (eq (code-reader-diagram--window view) picture))))
      (when (buffer-live-p (code-reader-diagram--buffer view))
        (kill-buffer (code-reader-diagram--buffer view)))
      (kill-buffer explanation)
      (delete-other-windows)
      (delete-directory dir t))))

(defconst code-reader-test--png-base64
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
  "A one-pixel PNG, so that Emacs can read its size.")

(defun code-reader-test--write-picture (file)
  "Write a one-pixel PNG to FILE."
  (let ((coding-system-for-write 'binary))
    (write-region (base64-decode-string code-reader-test--png-base64) nil file nil 'silent)))

(defun code-reader-test--diagram-on-screen (picture &optional source)
  "Show PICTURE as a diagram in the only window.
SOURCE is the diagram's Mermaid file, when the test needs one.
Return (EXPLANATION VIEW WINDOW DIAGRAM-BUFFER)."
  (delete-other-windows)
  (let* ((explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :explanation-buffer explanation))
         (window (selected-window)))
    (set-window-buffer window explanation)
    (code-reader-diagram--show view "Sample" (or source "/nonexistent/sample.mmd") (list explanation 1 1)
                               window picture nil)
    (list explanation view window (code-reader-diagram--buffer view))))

(defun code-reader-test--cleanup-diagram-on-screen (explanation view)
  "Kill the explanation and the diagram of VIEW, and leave one window."
  (when (buffer-live-p (code-reader-diagram--buffer view))
    (kill-buffer (code-reader-diagram--buffer view)))
  (kill-buffer explanation)
  (delete-other-windows))

(ert-deftest code-reader-test-diagram-key-table-sits-under-the-picture-and-q-removes-it ()
  "A diagram shows its key table under the picture; q takes the table away with the picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (let ((strip (with-current-buffer diagram code-reader-diagram--keys-window)))
                  (should (window-live-p strip))
                  (should (> (nth 1 (window-edges strip)) (nth 1 (window-edges window))))
                  ;; The strip must start at the first row of the table, not at its end.
                  (should (= (window-start strip) (with-current-buffer (window-buffer strip) (point-min))))
                  (let ((keys (with-current-buffer (window-buffer strip) (buffer-string))))
                    (should (string-match-p "q: quit the diagram" keys))
                    (should (string-match-p "\\+ / wheel up: zoom in" keys))
                    (should (string-match-p "- / wheel down: zoom out" keys))
                    (should (string-match-p "h j k l / drag: move the picture" keys)))
                  (with-selected-window window
                    (code-reader-diagram-back))
                  (should-not (window-live-p strip))
                  (should (eq (window-buffer window) explanation)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-zoom-keys-change-the-header-within-limits ()
  "+ and - zoom the picture by steps, and stop at the smallest and largest zoom."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (should (equal header-line-format " Sample    zoom 100%"))
                  (with-selected-window window (code-reader-diagram-zoom-in))
                  (should (equal header-line-format " Sample    zoom 125%"))
                  (with-selected-window window (code-reader-diagram-zoom-out))
                  (with-selected-window window (code-reader-diagram-zoom-out))
                  (should (equal header-line-format " Sample    zoom 80%"))
                  (dotimes (_ 30) (with-selected-window window (code-reader-diagram-zoom-out)))
                  (should (= code-reader-diagram--zoom code-reader-diagram-zoom-min))
                  (should (equal header-line-format " Sample    zoom 20%"))
                  (dotimes (_ 60) (with-selected-window window (code-reader-diagram-zoom-in)))
                  (should (= code-reader-diagram--zoom code-reader-diagram-zoom-max))
                  (should (equal header-line-format " Sample    zoom 800%")))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(defconst code-reader-test--answers-org
  "* Lines 1-2 Greet
:PROPERTIES:
:KIND: section
:SECTION_ID: s1
:LINES: 1-2
:END:
  Says hello.
** Question: How does it flow?
:PROPERTIES:
:KIND: question
:CREATED: 2026-12-15T10:00:00.000001+00:00
:END:
  It shows the flow.
*** Diagram: [[file:flow.mmd][Flow]]
:PROPERTIES:
:KIND: diagram
:DIAGRAM: flow.mmd
:END:
**** Question: Who calls it?
:PROPERTIES:
:KIND: diagram_question
:CREATED: 2026-12-15T10:05:00.000001+00:00
:END:
  The caller answers.
** Question: Other?
:PROPERTIES:
:KIND: question
:CREATED: 2026-12-15T10:09:00.000001+00:00
:END:
  Other answer.
*** Diagram: [[file:other.mmd][Other]]
:PROPERTIES:
:KIND: diagram
:DIAGRAM: other.mmd
:END:
"
  "An explanation with two diagrams.  The question about flow.mmd asked last is nested under its node.")

(ert-deftest code-reader-test-diagram-last-answer-is-the-latest-question-about-the-picture ()
  "The answer to the last question about a diagram is found, also when it is nested under the diagram's node."
  (with-temp-buffer
    (org-mode)
    (insert code-reader-test--answers-org)
    (goto-char (point-min))
    (should (equal (code-reader-diagram--last-answer-point "flow.mmd")
                   (save-excursion (search-forward "The caller answers.") (line-beginning-position))))
    (should (equal (code-reader-diagram--last-answer-point "other.mmd")
                   (save-excursion (search-forward "Other answer.") (line-beginning-position))))
    (should-not (code-reader-diagram--last-answer-point "missing.mmd"))))

(ert-deftest code-reader-test-diagram-moves-in-a-split-put-the-explanation-at-the-last-answer ()
  "In a split, zoom and pan put the explanation's point at the last answer about the picture.
The focus stays on the picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram)
                       (code-reader-test--diagram-on-screen picture "/nonexistent/flow.mmd")))
            (unwind-protect
                (progn
                  (with-current-buffer explanation
                    (org-mode)
                    (insert code-reader-test--answers-org)
                    (goto-char (point-min)))
                  (with-selected-window window
                    (code-reader-diagram-toggle-split))
                  (let ((top (code-reader-ui-explanation-window view))
                        (picture-window (code-reader-diagram--window view))
                        (answer (with-current-buffer explanation
                                  (save-excursion (goto-char (point-min))
                                                  (search-forward "The caller answers.")
                                                  (line-beginning-position)))))
                    (should (and top picture-window))
                    (with-selected-window picture-window
                      (with-current-buffer explanation (goto-char (point-min)))
                      (code-reader-diagram-zoom-in)
                      (should (eq (selected-window) picture-window))
                      (should (= (with-current-buffer explanation (point)) answer))
                      (with-current-buffer explanation (goto-char (point-min)))
                      (code-reader-diagram-pan-right)
                      (should (eq (selected-window) picture-window))
                      (should (= (with-current-buffer explanation (point)) answer)))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-drag-in-a-split-puts-the-explanation-at-the-last-answer ()
  "In a split, dragging the picture puts the explanation's point at the last answer about it.
The focus stays on the picture, as it does for zoom and pan."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram)
                       (code-reader-test--diagram-on-screen picture "/nonexistent/flow.mmd")))
            (unwind-protect
                (progn
                  (with-current-buffer explanation
                    (org-mode)
                    (insert code-reader-test--answers-org)
                    (goto-char (point-min)))
                  (with-selected-window window
                    (code-reader-diagram-toggle-split))
                  (let ((picture-window (code-reader-diagram--window view))
                        (answer (with-current-buffer explanation
                                  (save-excursion (goto-char (point-min))
                                                  (search-forward "The caller answers.")
                                                  (line-beginning-position)))))
                    (should picture-window)
                    (with-selected-window picture-window
                      ;; A picture larger than the pane, so that the drag has a view to move.
                      (with-current-buffer diagram
                        (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                        (code-reader-diagram--zoom-by 1.0))
                      (with-current-buffer explanation (goto-char (point-min)))
                      (let ((start (list picture-window 1 (cons 50 5) 0 nil 1
                                         (cons 0 0) (cons 0 0) (cons 50 5) (cons 100 50)))
                            (end (list picture-window 1 (cons 40 5) 0 nil 1
                                       (cons 0 0) (cons 0 0) (cons 40 5) (cons 100 50))))
                        ;; The held button moves, then is let go: Emacs reports that as drag-mouse-1.
                        (let ((unread-command-events (list (list 'mouse-movement end)
                                                           (list 'drag-mouse-1 start end))))
                          (code-reader-diagram-drag-start (list 'down-mouse-1 start))))
                      (should (eq (selected-window) picture-window))
                      (should (= (with-current-buffer explanation (point)) answer)))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-a-click-on-the-picture-moves-the-cursor-into-it ()
  "A press or a click on the picture moves the cursor there, from the explanation beside it.
The click counts whether or not an image is under the pointer, so a click on the blank
part of the picture buffer moves the cursor too."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram)
                       (code-reader-test--diagram-on-screen picture "/nonexistent/flow.mmd")))
            (unwind-protect
                (progn
                  (with-selected-window window
                    (code-reader-diagram-toggle-split))
                  (let ((picture-window (code-reader-diagram--window view))
                        (explanation-window (get-buffer-window explanation)))
                    (should picture-window)
                    (should explanation-window)
                    ;; A blank click: no image under the pointer.
                    (let ((blank (list picture-window 1 (cons 50 5) 0 nil 1
                                       (cons 0 0) nil nil (cons 100 50))))
                      ;; The press, then its release with no move: a click on the blank part.
                      (select-window explanation-window)
                      (let ((unread-command-events (list (list 'mouse-1 blank)))
                            (clicked nil))
                        (cl-letf (((symbol-function 'code-reader-diagram-click)
                                   (lambda (event) (setq clicked event))))
                          (code-reader-diagram-drag-start (list 'down-mouse-1 blank)))
                        (should (equal clicked (list 'mouse-1 blank))))
                      (should (eq (selected-window) picture-window)))
                    ;; A click on the image itself.
                    (let ((on-image (list picture-window 1 (cons 50 5) 0 nil 1
                                          (cons 0 0) (cons 0 0) (cons 50 5) (cons 100 50))))
                      (select-window explanation-window)
                      (code-reader-diagram-click (list 'mouse-1 on-image))
                      (should (eq (selected-window) picture-window)))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-moves-in-the-full-view-leave-the-explanation-alone ()
  "In the full diagram view the explanation is not on screen, so a picture move does not move it."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram)
                       (code-reader-test--diagram-on-screen picture "/nonexistent/flow.mmd")))
            (unwind-protect
                (progn
                  (with-current-buffer explanation
                    (org-mode)
                    (insert code-reader-test--answers-org)
                    (goto-char (point-min)))
                  (with-selected-window window
                    (code-reader-diagram-pan-right))
                  (should (= (with-current-buffer explanation (point)) (point-min))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-pan-moves-the-view-and-stops-at-the-edges ()
  "h, j, k and l move the view of a picture larger than the pane, and stop at its edges."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  ;; Pretend the picture is much larger than the pane, as a tall diagram would be.
                  (setq code-reader-diagram--size (cons 4000 3000))
                  (with-selected-window window
                    (code-reader-diagram-pan-right)
                    (should (= (window-hscroll window) code-reader-diagram-pan-columns))
                    (code-reader-diagram-pan-left)
                    (code-reader-diagram-pan-left)
                    (should (= (window-hscroll window) 0))
                    ;; Emacs applies a vertical scroll only when it draws, and batch Emacs does
                    ;; not draw, so the value the code asks for is recorded instead.
                    (let (vscrolls)
                      (cl-letf (((symbol-function 'set-window-vscroll)
                                 (lambda (_window vscroll &optional _pixels _preserve)
                                   (push vscroll vscrolls))))
                        (code-reader-diagram-pan-down)
                        (code-reader-diagram-pan-up)
                        (code-reader-diagram-pan-up))
                      (should (equal (reverse vscrolls)
                                     (list code-reader-diagram-pan-pixels 0 0))))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-scroll-arithmetic-keeps-the-view-on-the-picture ()
  "A zoom keeps the point under the pointer, a drag moves the view the other way, and the view stops at the edges."
  ;; Zooming from 1000 to 2000 wide enlarges the point 150 across by 150: the view moves 150 right.
  (let ((view (code-reader-diagram--anchored-scroll 50 0 '(150 . 50) '(1000 . 500) '(2000 . 1000))))
    (should (= (car view) 200))
    (should (= (cdr view) 50)))
  ;; Dragging left and up moves the picture left and up, so the view moves right and down.
  (should (equal (code-reader-diagram--dragged-scroll '(0 . 100) '(50 . 50) '(40 . 40))
                 '(10 . 110)))
  (delete-other-windows)
  (let ((window (selected-window)))
    ;; A picture that fits the window does not move.
    (should (equal (code-reader-diagram--clamp-scroll '(10 . 10) window 500 500) '(0 . 0)))
    ;; Negative offsets stop at the top left, and large ones at the bottom right.
    (should (equal (code-reader-diagram--clamp-scroll '(4000 . 3000) window -20 -5) '(0 . 0)))
    (should (= (cdr (code-reader-diagram--clamp-scroll '(4000 . 3000) window 0 100000))
               (- 3000 (window-body-height window t))))))

(ert-deftest code-reader-test-diagram-wheel-zooms-and-a-drag-moves-the-picture ()
  "The wheel zooms the picture under the pointer, and a press-and-drag moves its view."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  ;; A picture much larger than the pane, so that it can be zoomed and moved.
                  (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                  (code-reader-diagram--zoom-by 1.0)
                  (let ((at (lambda (type x offset)
                              ;; A wheel or mouse event at X in the window, over the picture at OFFSET.
                              (list type (list window 1 (cons x 5) 0 nil 1
                                               (cons 0 0) (cons 0 0) (cons offset 5) (cons 100 50))))))
                    (code-reader-diagram-wheel-zoom-in (funcall at 'wheel-up 20 0))
                    (should (= code-reader-diagram--zoom code-reader-diagram-wheel-zoom-step))
                    ;; The point at the pointer's offset 0 is the top left, so the view stays there.
                    (should (= (window-hscroll window) 0))
                    (code-reader-diagram-wheel-zoom-in (funcall at 'wheel-up 20 40))
                    (should (> (window-hscroll window) 0))
                    (code-reader-diagram-wheel-zoom-out (funcall at 'wheel-down 20 40))
                    (code-reader-diagram-wheel-zoom-out (funcall at 'wheel-down 20 0))
                    (should (< (abs (- code-reader-diagram--zoom 1.0)) 0.0001))
                    ;; A drag to the left moves the picture left, so the view moves right.
                    (code-reader-diagram--zoom-by 2.0)
                    (set-window-hscroll window 0)
                    (let ((start (list window 1 (cons 50 5) 0 nil 1 (cons 0 0) (cons 0 0) (cons 50 5) (cons 100 50)))
                          (end (list window 1 (cons 40 5) 0 nil 1 (cons 0 0) (cons 0 0) (cons 40 5) (cons 100 50))))
                      (let ((unread-command-events (list (list 'mouse-movement end)
                                                         (list 'drag-mouse-1 start end))))
                        (code-reader-diagram-drag-start (list 'down-mouse-1 start)))
                      (should (= (window-hscroll window) 10)))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-held-button-moves-the-picture-before-release ()
  "On the desktop a held mouse-1 moves the picture at each move, not only when it is let go.
The events are scripted: each time the command asks for the next event, the moves so far
must already be on screen."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                  (code-reader-diagram--zoom-by 1.0)
                  (code-reader-diagram--zoom-by 2.0)
                  (set-window-hscroll window 0)
                  (let* ((at (lambda (x)
                               (list window 1 (cons x 5) 0 nil 1
                                     (cons 0 0) (cons 0 0) (cons x 5) (cons 100 50))))
                         (events (list (list 'mouse-movement (funcall at 40))
                                       (list 'mouse-movement (funcall at 30))
                                       (list 'drag-mouse-1 (funcall at 50) (funcall at 30))))
                         (seen nil)
                         (clicked nil))
                    (cl-letf (((symbol-function 'read-event)
                               (lambda (&rest _)
                                 (push (window-hscroll window) seen)
                                 (or (pop events) (error "No more events"))))
                              ((symbol-function 'code-reader-diagram-click)
                               (lambda (event) (setq clicked event))))
                      (code-reader-diagram-drag-start (list 'down-mouse-1 (funcall at 50))))
                    ;; Before the first move, and before the second, the view already shows the
                    ;; moves so far: the picture moves while the button is held.
                    (should (equal (nreverse seen) '(0 10 20)))
                    ;; The button was moved before it was let go, so the release is not a click.
                    (should-not clicked)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-moves-after-the-button-is-let-go-do-not-move-the-picture ()
  "A drag ends when the button is let go, which Emacs reports as drag-mouse-1.
Moves of the pointer after that are not read by the press, so they do not move the picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                  (code-reader-diagram--zoom-by 1.0)
                  (code-reader-diagram--zoom-by 2.0)
                  (set-window-hscroll window 0)
                  (let* ((at (lambda (x)
                               (list window 1 (cons x 5) 0 nil 1
                                     (cons 0 0) (cons 0 0) (cons x 5) (cons 100 50))))
                         (start (funcall at 50))
                         (end (funcall at 40))
                         (unread-command-events
                          (list (list 'mouse-movement end)
                                (list 'drag-mouse-1 start end)
                                (list 'mouse-movement (funcall at 10)))))
                    (code-reader-diagram-drag-start (list 'down-mouse-1 start))
                    ;; The move before the release panned the picture by 10 pixels; the move after
                    ;; it was not read.
                    (should (= (window-hscroll window) 10))
                    (should (equal unread-command-events
                                   (list (list 'mouse-movement (funcall at 10)))))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-android-keeps-the-drag-at-release ()
  "On Android the press does not read the moves; the drag at the release moves the picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                  (code-reader-diagram--zoom-by 1.0)
                  (code-reader-diagram--zoom-by 2.0)
                  (set-window-hscroll window 0)
                  (let* ((at (lambda (x)
                               (list window 1 (cons x 5) 0 nil 1
                                     (cons 0 0) (cons 0 0) (cons x 5) (cons 100 50))))
                         (start (funcall at 50))
                         (end (funcall at 40))
                         (release (list 'mouse-1 end))
                         (unread-command-events (list release)))
                    (let ((system-type 'android))
                      (code-reader-diagram-drag-start (list 'down-mouse-1 start)))
                    ;; The press left the events to Emacs: none was read, and the view did not move.
                    (should (equal unread-command-events (list release)))
                    (should (= (window-hscroll window) 0))
                    (code-reader-diagram-drag (list 'drag-mouse-1 start end))
                    (should (= (window-hscroll window) 10))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-pointer-follow-is-for-desktop-systems-only ()
  "A held mouse-1 moves the picture on macOS, Linux and Windows, and not on Android."
  (dolist (type '(darwin gnu/linux windows-nt))
    (let ((system-type type))
      (should (code-reader-diagram--follows-pointer-p))))
  (let ((system-type 'android))
    (should-not (code-reader-diagram--follows-pointer-p))))

(defun code-reader-test--touch (kind window x y)
  "Send a touch of KIND (begin, update or end) at X and Y in WINDOW, through touch-screen.el.
Return what Emacs throws for it: an event, `returned' when it throws none, or nil."
  (let* ((posn (posn-at-x-y x y window))
         (event (pcase kind
                  ('begin `(touchscreen-begin (1 . ,posn)))
                  ('update `(touchscreen-update ((1 . ,posn))))
                  ('end `(touchscreen-end (1 . ,posn) nil)))))
    (catch 'input-event
      (touch-screen-handle-touch event nil)
      'returned)))

(defun code-reader-test--reset-touch ()
  "Forget a touch that touch-screen.el is still tracking, so that each test starts clean."
  (when (timerp touch-screen-current-timer)
    (cancel-timer touch-screen-current-timer))
  (setq touch-screen-current-timer nil
        touch-screen-current-tool nil
        touch-screen-aux-tool nil))

(ert-deftest code-reader-test-diagram-a-finger-moves-the-picture-as-it-moves ()
  "A finger that moves on the picture moves it on every move, and lifting ends it with no drag.
A finger that does not move is still a click on the picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                ;; The batch frame has no window system, and the glyph under a touch is only for mouse tracking.
                (cl-letf (((symbol-function 'remember-mouse-glyph) #'ignore))
                  (with-current-buffer diagram
                    ;; Zoomed to twice the pane's width, so that the view can move both ways.
                    (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                    (code-reader-diagram--zoom-by 2.0))
                  (with-current-buffer diagram
                    (code-reader-diagram--scroll-to window 40 50))
                  (code-reader-test--reset-touch)
                  (let* ((from (posn-x-y (posn-at-x-y 5 5 window)))
                         (to (posn-x-y (posn-at-x-y 35 12 window)))
                         (thrown (list (code-reader-test--touch 'begin window 5 5)
                                       (code-reader-test--touch 'update window 15 5)
                                       (code-reader-test--touch 'update window 25 5)
                                       (code-reader-test--touch 'update window 35 5)
                                       (code-reader-test--touch 'update window 35 12)
                                       (code-reader-test--touch 'end window 35 12)))
                         (moves (cl-subseq thrown 1 5)))
                    ;; The press throws nothing, so it is not a mouse drag.
                    (should (eq (nth 0 thrown) 'returned))
                    ;; Each move is a scroll event from the pane the touch began in.
                    (should (cl-every (lambda (ev)
                                        (and (eq (car ev) 'touchscreen-scroll) (eq (nth 1 ev) window)))
                                      moves))
                    ;; The scrolls add up to how far the finger went, the other way: a finger moving right
                    ;; gives negative scrolls, so the picture moves right with the finger.
                    (should (= (apply #'+ (mapcar (lambda (ev) (nth 2 ev)) moves)) (- (car from) (car to))))
                    (should (= (apply #'+ (mapcar (lambda (ev) (nth 3 ev)) moves)) (- (cdr from) (cdr to))))
                    ;; Lifting throws no mouse event: the picture is not dragged once at the end.
                    (should-not (cl-find-if (lambda (ev) (memq (car-safe ev) '(down-mouse-1 drag-mouse-1 mouse-1)))
                                            thrown))
                    ;; Applying the scrolls moves the view the other way from the finger.  Emacs keeps a
                    ;; vertical scroll within the picture's first line, one pixel high in batch, so the view
                    ;; asked for is checked for the vertical; the window itself is checked for the horizontal.
                    (let ((vpx0 (window-vscroll window t))
                          (asked nil)
                          (scroll-to (symbol-function 'code-reader-diagram--scroll-to)))
                      (cl-letf (((symbol-function 'code-reader-diagram--scroll-to)
                                 (lambda (win hpx vpx)
                                   (push (cons hpx vpx) asked)
                                   (funcall scroll-to win hpx vpx))))
                        (dolist (ev moves) (code-reader-diagram-touch-scroll ev)))
                      (should (equal (car asked)
                                     (cons (+ 40 (- (car from) (car to)))
                                           (+ vpx0 (- (cdr from) (cdr to)))))))
                    (should (= (window-hscroll window) (+ 40 (- (car from) (car to))))))
                  ;; A finger that does not move is a click, as it was before the picture took touches.
                  (code-reader-test--reset-touch)
                  (should (eq (code-reader-test--touch 'begin window 5 5) 'returned))
                  (should (eq (car-safe (code-reader-test--touch 'end window 5 5)) 'mouse-1))
                  (code-reader-test--reset-touch))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-picture-window-keeps-its-touches-in-the-report ()
  "The picture's window is listed for the app's report, so a fast drag on it stays with Emacs.
The explanation beside it is not listed, and nothing is listed once the picture is gone."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (progn
                  (should (memq #'code-reader-diagram--keep-touch-windows
                                doom-android-auto-focus-keep-touch-functions))
                  (should (equal (code-reader-diagram--keep-touch-windows) (list window)))
                  (should-not (memq explanation
                                    (mapcar #'window-buffer (code-reader-diagram--keep-touch-windows)))))
              (code-reader-test--cleanup-diagram-on-screen explanation view))
            (should-not (code-reader-diagram--keep-touch-windows))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-a-long-press-on-the-picture-does-nothing ()
  "A finger held still on the picture selects nothing and beeps nothing, and its later moves do nothing."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (cl-letf (((symbol-function 'remember-mouse-glyph) #'ignore))
                  (with-current-buffer diagram
                    (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                    (code-reader-diagram--zoom-by 2.0))
                  (code-reader-test--reset-touch)
                  (should (eq (code-reader-test--touch 'begin window 5 5) 'returned))
                  ;; The hold timer fires: touch-screen.el throws the hold, which the picture runs.
                  (let ((hold (catch 'input-event (touch-screen-handle-timeout t))))
                    (should (eq (car hold) 'touchscreen-hold))
                    (code-reader-diagram-touch-hold hold))
                  (should (eq (nth 3 touch-screen-current-tool) 'command-inhibit))
                  (should (eq (code-reader-test--touch 'update window 25 5) 'returned))
                  (should-not (code-reader-test--touch 'end window 25 5))
                  (with-current-buffer diagram
                    (should-not (region-active-p)))
                  (code-reader-test--reset-touch))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-touch-keys-are-bound-and-the-press-is-not-a-mouse-drag ()
  "The picture binds the touch scroll and hold, and its press is ignored for touch."
  (should (eq (lookup-key code-reader-diagram-mode-map [touchscreen-scroll])
              #'code-reader-diagram-touch-scroll))
  (should (eq (lookup-key code-reader-diagram-mode-map [touchscreen-hold])
              #'code-reader-diagram-touch-hold))
  (should (eq (lookup-key code-reader-diagram-mode-map [down-mouse-1])
              #'code-reader-diagram-drag-start))
  (should (get 'code-reader-diagram-drag-start 'ignored-mouse-command)))

(ert-deftest code-reader-test-diagram-a-finger-moved-past-the-edge-stops-at-it ()
  "A touch scroll past the picture's top left leaves the view at the top left."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (progn
                  (with-current-buffer diagram
                    (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                    (code-reader-diagram--zoom-by 2.0))
                  (with-current-buffer diagram
                    (code-reader-diagram--scroll-to window 0 0))
                  ;; The finger moves right and down, so the picture would move past its top left.
                  (code-reader-diagram-touch-scroll (list 'touchscreen-scroll window -100 -100))
                  (should (= (window-hscroll window) 0))
                  (should (= (window-vscroll window t) 0)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-view-stays-inside-the-picture-when-it-is-drawn-again ()
  "A picture drawn again for a narrower pane keeps its view inside the picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                  (code-reader-diagram--zoom-by 2.0)
                  ;; Scrolled far right in the full-width pane, where that is allowed.
                  (set-window-hscroll window 60)
                  (let ((other (split-window-right)))
                    (set-window-buffer other explanation)
                    (code-reader-diagram--redraw diagram window)
                    (should (<= (window-hscroll window)
                                (max 0 (- (car code-reader-diagram--size)
                                          (window-body-width window t)))))
                    (delete-window other)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-is-drawn-again-when-its-pane-changes-size ()
  "A pane that changes size draws its picture again, for the new width."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (with-current-buffer diagram
                  (setq code-reader-diagram--logical (cons 4000.0 3000.0))
                  (code-reader-diagram--zoom-by 2.0)
                  (set-window-hscroll window 60)
                  (let ((other (split-window-right)))
                    (set-window-buffer other explanation)
                    (code-reader-diagram--refit (selected-frame))
                    (should (= (car code-reader-diagram--size)
                               (round (* 2.0 (window-body-width window t)))))
                    (should (<= (window-hscroll window)
                                (max 0 (- (car code-reader-diagram--size)
                                          (window-body-width window t)))))
                    (delete-window other)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-scale-follows-the-zoom-within-the-pixel-limit ()
  "The render scale grows with the zoom, and a large diagram gets a smaller scale."
  (let ((diagram (generate-new-buffer " *cr-diagram-scale*"))
        (code-reader-diagram-scale 2)
        (code-reader-diagram-max-pixels 16000000))
    (unwind-protect
        (with-current-buffer diagram
          (code-reader-diagram-mode)
          (setq code-reader-diagram--logical (cons 1000.0 1000.0))
          (setq code-reader-diagram--zoom 1.0)
          (should (= (code-reader-diagram--wanted-scale) 2))
          (setq code-reader-diagram--zoom 1.25)
          (should (= (code-reader-diagram--wanted-scale) 3))
          (setq code-reader-diagram--zoom 2.0)
          (should (= (code-reader-diagram--wanted-scale) 4))
          ;; At scale 4 a 1000 x 1000 diagram is 16 million pixels, which is the limit.
          (setq code-reader-diagram--zoom 8.0)
          (should (= (code-reader-diagram--wanted-scale) 4)))
      (kill-buffer diagram))))

(ert-deftest code-reader-test-diagram-svg-viewbox-gives-the-size-in-whole-pixels ()
  "The size of a diagram is the viewBox of its root element, rounded up.  A marker's viewBox is not used."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (svg (expand-file-name "flow.svg" dir)))
    (unwind-protect
        (progn
          (with-temp-file svg
            (insert "<svg id=\"diagram\" width=\"100%\" viewBox=\"-8 -8 4966.2 943\">\n"
                    "<defs><marker id=\"arrow\" viewBox=\"0 0 10 10\"></marker></defs></svg>\n"))
          (should (equal (code-reader-diagram--svg-viewbox-size svg) '(4967 . 943)))
          (should-not (code-reader-diagram--svg-viewbox-size (expand-file-name "missing.svg" dir))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-app-picture-is-measured-by-its-svg ()
  "A picture that the app drew smaller than asked is measured by the SVG beside it."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "0123.ppm" dir)))
    (unwind-protect
        (progn
          (with-temp-file picture (insert "P6\n"))
          (with-temp-file (expand-file-name "0123.svg" dir)
            (insert "<svg viewBox=\"0 0 4966 943\"></svg>"))
          ;; Batch Emacs cannot measure a picture, so the size the app drew is set here.
          (cl-letf (((symbol-function 'code-reader-diagram--picture-size)
                     (lambda (_picture) (cons 9182 1743))))
            (let ((measure (code-reader-diagram--measure picture 2)))
              (should (equal (car measure) '(4966 . 943)))
              (should (< (abs (- (cdr measure) (/ 9182.0 4966))) 1e-6)))
            ;; Without an SVG, a picture is taken to be drawn at the scale asked for.
            (let ((measure (code-reader-diagram--measure (expand-file-name "plain.png" dir) 2)))
              (should (equal (car measure) (cons 4591.0 871.5)))
              (should (= (cdr measure) 2)))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-large-picture-is-shown-at-the-scale-the-app-drew ()
  "A large diagram that the app drew at a smaller scale is shown at that scale, with its own size."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "0123.ppm" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (with-temp-file (expand-file-name "0123.svg" dir)
            (insert "<svg viewBox=\"0 0 4966 943\"></svg>"))
          (cl-letf (((symbol-function 'code-reader-diagram--picture-size)
                     (lambda (_picture) (cons 9182 1743))))
            (pcase-let ((`(,explanation ,view ,_window ,diagram)
                         (code-reader-test--diagram-on-screen picture)))
              (unwind-protect
                  (with-current-buffer diagram
                    (should (equal code-reader-diagram--logical '(4966 . 943)))
                    (should (< (abs (- code-reader-diagram--scale (/ 9182.0 4966))) 1e-6)))
                (code-reader-test--cleanup-diagram-on-screen explanation view)))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-zoom-does-not-render-past-the-largest-scale ()
  "A zoom gains nothing past the largest scale that fits the pixel limit, so it is not rendered."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (source (expand-file-name "big.mmd" dir))
         (picture (expand-file-name "big.ppm" dir))
         (requested nil)
         (diagram (generate-new-buffer " *cr-diagram-large*"))
         (code-reader-diagram-scale 2)
         (code-reader-diagram-max-pixels 16000000))
    (unwind-protect
        (progn
          (with-temp-file source (insert "flowchart LR\n  A --> B\n"))
          (with-current-buffer diagram
            (code-reader-diagram-mode)
            (setq code-reader-diagram--source source
                  code-reader-diagram--picture picture
                  code-reader-diagram--logical (cons 4966.0 943.0))
            (setq code-reader-diagram--scale (code-reader-diagram--largest-scale))
            (cl-letf (((symbol-function 'code-reader-diagram--render)
                       (lambda (_source scale _callback) (push scale requested))))
              (setq code-reader-diagram--zoom 1.0)
              (code-reader-diagram--sharpen)
              (setq code-reader-diagram--zoom 2.0)
              (code-reader-diagram--sharpen)
              (should-not requested)
              ;; A small diagram has room for the zoom's scale, so it is rendered.
              (setq code-reader-diagram--logical (cons 1000.0 1000.0)
                    code-reader-diagram--scale 2)
              (code-reader-diagram--sharpen)
              (should (equal requested '(4))))))
      (kill-buffer diagram)
      (delete-directory dir t))))

(defun code-reader-test--mmdc-copies-png (log picture)
  "Fake mmdc body: append its arguments to LOG, and copy PICTURE to the file after -o."
  (format "echo \"$@\" >> %s
prev=\"\"
out=\"\"
for arg in \"$@\"; do
  if [ \"$prev\" = \"-o\" ]; then out=\"$arg\"; fi
  prev=\"$arg\"
done
cp %s \"$out\"
exit 0"
          (shell-quote-argument log) (shell-quote-argument picture)))

(ert-deftest code-reader-test-diagram-zoom-draws-a-sharper-picture-in-the-background ()
  "Zooming in renders the diagram at the scale the zoom needs, then shows that picture."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (code-reader-state-directory dir)
         (log (expand-file-name "mmdc.log" dir))
         (base (expand-file-name "base.png" dir))
         (source (expand-file-name "a.mmd" dir))
         (code-reader-mermaid-command
          (code-reader-test--fake-mmdc dir (code-reader-test--mmdc-copies-png log base))))
    (unwind-protect
        (progn
          (code-reader-test--write-picture base)
          (with-temp-file source (insert "sequenceDiagram\n    A->>B: hi\n"))
          (pcase-let ((`(,explanation ,view ,window ,diagram)
                       (code-reader-test--diagram-on-screen base source)))
            (unwind-protect
                (progn
                  ;; Batch Emacs cannot measure a picture (that needs a window system), so the
                  ;; size is set here as the GUI would measure the one-pixel picture at scale 2.
                  (with-current-buffer diagram
                    (setq code-reader-diagram--logical (cons 0.5 0.5))
                    (with-selected-window window
                      (code-reader-diagram-zoom-in)
                      (code-reader-diagram-zoom-in)
                      (code-reader-diagram-zoom-in)))
                  ;; Zoom 1.95 needs scale 4, which replaces the picture once it is rendered.
                  (should (code-reader-test--wait
                           (lambda ()
                             (with-current-buffer diagram (eql code-reader-diagram--scale 4)))
                           20))
                  (should (string-match-p "-s 4" (with-temp-buffer
                                                   (insert-file-contents log)
                                                   (buffer-string))))
                  (with-current-buffer diagram
                    (should (equal header-line-format " Sample    zoom 195%"))
                    (should-not code-reader-diagram--pending)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-jump-lines-are-read-as-code-links ()
  "The `%% jump' lines of a diagram file are its code links; other lines are ignored."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (source (expand-file-name "flow.mmd" dir)))
    (unwind-protect
        (progn
          (with-temp-file source
            (insert "sequenceDiagram\n    participant Caller\n"
                    "%% jump {\"element\":\"Caller\",\"file\":\"lisp/sample.el\",\"line\":1,\"number\":1}\n"
                    "%% jump not json\n"
                    "%% jump {\"element\":\"Caller\"}\n"))
          (should (equal (code-reader-diagram--links source)
                         '((:element "Caller" :file "lisp/sample.el" :line 1 :number 1 :approximate nil)))))
      (delete-directory dir t))))

(defconst code-reader-test--svg-fixture
  "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 200 120\">
<style>.actor { fill: #eee; }</style>
<g class=\"actor actor-top\"><rect x=\"10\" y=\"10\" width=\"60\" height=\"30\"/><text class=\"actor actor-box\" x=\"40\" y=\"28\">Caller</text></g>
<g class=\"actor actor-top\"><rect x=\"120\" y=\"10\" width=\"60\" height=\"30\"/><text class=\"actor actor-box\" x=\"150\" y=\"28\">Service</text></g>
<text class=\"messageText\" x=\"50\" y=\"58\">checkoutUrl()</text>
<line class=\"messageLine0\" x1=\"40\" y1=\"64\" x2=\"150\" y2=\"64\"/>
<g id=\"mermaid-1-flowchart-A-0\" class=\"node\" transform=\"translate(100, 90)\"><rect x=\"-10\" y=\"-8\" width=\"20\" height=\"16\"/></g>
</svg>
"
  "A small SVG, drawn as Mermaid draws a sequence diagram and a flowchart node.")

(defun code-reader-test--click-map ()
  "Return the click map of the fixture SVG, for links to Caller, the message, node A and Gateway."
  (let ((svg (make-temp-file "cr-svg" nil ".svg")))
    (unwind-protect
        (progn
          (with-temp-file svg (insert code-reader-test--svg-fixture))
          (code-reader-diagram--build-map
           svg (list (list :element "Caller" :file "lisp/sample.el" :line 1)
                     (list :element "checkoutUrl()" :file "lisp/sample.el" :line 5)
                     (list :element "A" :file "lisp/sample.el" :line 2)
                     (list :element "Gateway" :file "lisp/sample.el" :line 3))))
      (delete-file svg))))

(ert-deftest code-reader-test-diagram-click-map-finds-the-parts-of-a-sequence-and-a-node ()
  "The map keeps the links whose element is in the picture, and the picture's viewBox."
  (let* ((map (code-reader-test--click-map))
         (hits (mapcar (lambda (hit) (plist-get (car hit) :element)) (plist-get map :hits))))
    (should (equal (plist-get map :viewbox) '(0 0 200 120)))
    (should (equal hits '("Caller" "checkoutUrl()" "A")))))

(ert-deftest code-reader-test-diagram-click-picks-the-element-under-the-pointer ()
  "A click on a participant, a message or a node finds its link; empty space finds none.
The picture is 400 by 240 pixels, so the SVG is drawn at twice its size."
  (let ((map (code-reader-test--click-map)))
    (cl-flet ((element-at (x y)
                (plist-get (code-reader-diagram--link-at map x y 400 240) :element)))
      (should (equal (element-at 100 60) "Caller"))
      (should (equal (element-at 200 128) "checkoutUrl()"))
      (should (equal (element-at 200 180) "A"))
      ;; Three pixels outside the Caller box, which is within the tolerance.
      (should (equal (element-at 17 50) "Caller"))
      (should-not (element-at 10 10)))))

(ert-deftest code-reader-test-diagram-svg-with-html-labels-still-gives-its-parts ()
  "Mermaid's HTML labels can hold <br> and &nbsp;, which XML does not know; the parts are still found."
  (let ((svg (make-temp-file "cr-svg" nil ".svg")))
    (unwind-protect
        (progn
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 50\">"
                    "<g id=\"mermaid-2-flowchart-B-0\" class=\"node\" transform=\"translate(50, 25)\">"
                    "<rect x=\"-20\" y=\"-10\" width=\"40\" height=\"20\"/>"
                    "<foreignObject x=\"-18\" y=\"-8\" width=\"36\" height=\"16\">"
                    "<div>first<br>second&nbsp;line</div></foreignObject></g></svg>"))
          (let* ((map (code-reader-diagram--build-map
                       svg (list (list :element "B" :file "lisp/sample.el" :line 1))))
                 ;; The node is in the middle of the 100 by 50 picture, drawn 200 by 100 pixels.
                 (hit (code-reader-diagram--link-at map 100 50 200 100)))
            (should (equal (plist-get hit :element) "B"))))
      (delete-file svg))))

(ert-deftest code-reader-test-parse-xml-gives-the-tree-that-libxml-gives ()
  "The Elisp parser builds (TAG ATTRS . CHILDREN) nodes, decodes entities, and skips comments and the DOCTYPE."
  (let* ((root (code-reader-diagram--parse-xml
                "<?xml version=\"1.0\"?><!DOCTYPE svg><svg viewBox=\"0 0 10 5\"><!-- note --><g id=\"a&amp;b\" class='x'><text>say &quot;hi&quot; &#65;</text><rect x=\"1\"/></g></svg>"))
         (group (nth 2 root)))
    (should (eq (car root) 'svg))
    (should (equal (nth 1 root) '((viewBox . "0 0 10 5"))))
    (should (eq (car group) 'g))
    (should (equal (cdr (assq 'id (nth 1 group))) "a&b"))
    (should (equal (cdr (assq 'class (nth 1 group))) "x"))
    (should (equal (code-reader-diagram--text-of (nth 2 group)) "say \"hi\" A"))
    (should (equal (nth 3 group) '(rect ((x . "1")))))))

(ert-deftest code-reader-test-parse-xml-reads-void-tags-and-cdata ()
  "A void HTML tag such as <br> needs no end tag, and CDATA is text as it is."
  (let ((root (code-reader-diagram--parse-xml "<div>one<br>two<![CDATA[<&>]]>three</div>")))
    (should (equal (cddr root) '("one" (br nil) "two" "<&>" "three")))))

(defconst code-reader-test--mermaid-11-svg
  "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 200 200\"><g id=\"root-0\" data-et=\"participant\" data-id=\"Caller\"><rect x=\"10\" y=\"10\" width=\"60\" height=\"30\" class=\"actor actor-top\"/><text x=\"40\" y=\"28\" class=\"actor actor-box\"><tspan x=\"40\" dy=\"0\">Caller</tspan></text></g><g class=\"node default\" id=\"diagram-flowchart-B-1\" transform=\"translate(100, 150)\"><rect x=\"-20\" y=\"-10\" width=\"40\" height=\"20\"/><g class=\"label\"><foreignObject width=\"30\" height=\"16\"><div xmlns=\"http://www.w3.org/1999/xhtml\"><span class=\"nodeLabel\"><p>Gateway &quot;checkout&quot;</p></span></div></foreignObject></g></g></svg>"
  "A part of an SVG that Mermaid 11 draws in the app: a participant whose label is a tspan, and a flowchart node
with an HTML label that holds &quot;.")

(ert-deftest code-reader-test-diagram-click-map-reads-the-svg-that-the-app-draws ()
  "The SVG that the Android app draws gives a click map, though Emacs has no libxml there."
  (let ((svg (make-temp-file "cr-svg" nil ".svg")))
    (unwind-protect
        (progn
          (with-temp-file svg (insert code-reader-test--mermaid-11-svg))
          (let* ((map (code-reader-diagram--build-map
                       svg (list (list :element "Caller" :file "lisp/sample.el" :line 1)
                                 (list :element "B" :file "lisp/sample.el" :line 2))))
                 (hits (mapcar (lambda (hit) (plist-get (car hit) :element)) (plist-get map :hits))))
            (should (equal hits '("Caller" "B")))
            ;; The picture is 400 by 400 pixels, so the SVG is drawn at twice its size.
            (should (equal (plist-get (code-reader-diagram--link-at map 80 50 400 400) :element) "Caller"))
            (should (equal (plist-get (code-reader-diagram--link-at map 200 300 400 400) :element) "B"))))
      (delete-file svg))))

(ert-deftest code-reader-test-diagram-jump-shows-the-linked-line-in-the-left-window ()
  "A click opens the linked line in the window left of the diagram, in this file or
in another file of the project, and the diagram keeps the focus."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-jump" t)))
         (here (expand-file-name "a.el" dir))
         (other (expand-file-name "lisp/b.el" dir)))
    (make-directory (file-name-directory other) t)
    (with-temp-file here (insert "one\ntwo\nthree\n"))
    (with-temp-file other (insert "alpha\nbeta\ngamma\ndelta\nepsilon\n"))
    (let* ((explanation (generate-new-buffer " *cr-explanation*"))
           (source (find-file-noselect here))
           (view (code-reader-view--create :file here :project-root dir
                                           :source-buffer source :explanation-buffer explanation)))
      (unwind-protect
          (progn
            (delete-other-windows)
            (let* ((left (selected-window))
                   (right (split-window left nil 'right)))
              (set-window-buffer left source)
              (set-window-buffer right explanation)
              (with-selected-window right
                (code-reader-diagram--jump view right "a.el" 2 nil))
              (should (eq (window-buffer left) source))
              (should (= (window-point left)
                         (with-current-buffer source
                           (save-excursion (goto-char (point-min)) (forward-line 1) (point)))))
              ;; The diagram has the focus, and the jump must leave it there.
              (select-window right)
              (code-reader-diagram--jump view right "lisp/b.el" 4 "Service")
              (should (equal (buffer-file-name (window-buffer left)) other))
              (should (= (window-point left)
                         (with-current-buffer (window-buffer left)
                           (save-excursion (goto-char (point-min)) (forward-line 3) (point)))))
              (should (eq (selected-window) right))))
        (dolist (buffer (list explanation source (get-file-buffer other)))
          (when (buffer-live-p buffer)
            (kill-buffer buffer)))
        (delete-other-windows)
        (delete-directory dir t)))))

(ert-deftest code-reader-test-diagram-jump-uses-the-window-that-already-shows-the-file ()
  "A jump opens a file that is already on screen in its own window, even to the right
of the picture.  The window left of the picture is used only for a file no window shows."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-jump-shown" t)))
         (here (expand-file-name "a.el" dir))
         (windows (current-window-configuration)))
    (with-temp-file here (insert "one\ntwo\nthree\n"))
    (let* ((explanation (generate-new-buffer " *cr-explanation*"))
           (source (find-file-noselect here))
           (view (code-reader-view--create :file here :project-root dir
                                           :source-buffer source :explanation-buffer explanation))
           (picture (code-reader-diagram--buffer view)))
      (unwind-protect
          (progn
            (delete-other-windows)
            (let* ((left (selected-window))
                   (middle (split-window left nil 'right))
                   (right (split-window middle nil 'right)))
              (set-window-buffer left explanation)
              (set-window-buffer middle picture)
              (set-window-buffer right source)
              (with-selected-window middle
                (code-reader-diagram--jump view middle "a.el" 2 nil))
              (should (= (length (window-list nil 'no-minibuf)) 3))
              (should (eq (window-buffer left) explanation))
              (should (eq (window-buffer middle) picture))
              (should (= (window-point right)
                         (with-current-buffer source
                           (save-excursion (goto-char (point-min)) (forward-line 1) (point)))))))
        (set-window-configuration windows)
        (kill-buffer picture)
        (kill-buffer explanation)
        (kill-buffer source)
        (delete-directory dir t)))))

(ert-deftest code-reader-test-diagram-jump-changes-the-source-pane-beside-the-explanation ()
  "A jump from the picture changes the code window beside the explanation, wherever it is.
The explanation above the picture switches to the jumped file, and no window is added."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-jump-pane" t)))
         (here (expand-file-name "a.el" dir))
         (there (expand-file-name "b.el" dir))
         (windows (current-window-configuration)))
    (with-temp-file here (insert "one\ntwo\nthree\n"))
    (with-temp-file there (insert "alpha\nbeta\ngamma\n"))
    (let* ((source (find-file-noselect here))
           (view (code-reader-session-view-for source))
           (picture (code-reader-diagram--buffer view)))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-open) #'ignore))
            (delete-other-windows)
            (let* ((top-left (selected-window))
                   (right (split-window top-left nil 'right))
                   (bottom-left (split-window top-left nil 'below)))
              (set-window-buffer top-left (code-reader-ui-explanation-buffer view))
              (set-window-buffer bottom-left picture)
              (set-window-buffer right source)
              (with-selected-window bottom-left
                (code-reader-diagram--jump view bottom-left "b.el" 2 nil))
              (should (= (length (window-list nil 'no-minibuf)) 3))
              (should (eq (window-buffer right) (get-file-buffer there)))
              (should (eq (window-buffer bottom-left) picture))
              (should (eq (window-buffer top-left)
                          (code-reader-view-explanation-buffer
                           (code-reader-session-view-of (get-file-buffer there)))))))
        (set-window-configuration windows)
        (let ((jumped (get-file-buffer there)))
          (when jumped
            (let ((jumped-view (code-reader-session-view-of jumped)))
              (when jumped-view (code-reader-session-dispose jumped-view)))))
        (code-reader-session-dispose view)
        (kill-buffer picture)
        (dolist (buffer (list (get-file-buffer there) source))
          (when (buffer-live-p buffer) (kill-buffer buffer)))
        (delete-directory dir t)))))

(ert-deftest code-reader-test-diagram-jump-leaves-an-explanation-or-picture-window-alone ()
  "With no source on screen, a jump does not show the file in the explanation's window
or in the picture's.  It opens a new window instead."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-jump-keep" t)))
         (here (expand-file-name "a.el" dir))
         (there (expand-file-name "b.el" dir))
         (windows (current-window-configuration)))
    (with-temp-file here (insert "one\ntwo\nthree\n"))
    (with-temp-file there (insert "alpha\nbeta\ngamma\n"))
    (let* ((view (code-reader-view--create :file here :project-root dir
                                           :source-buffer (find-file-noselect here)))
           (picture (code-reader-diagram--buffer view)))
      (setf (code-reader-view-explanation-buffer view)
            (generate-new-buffer " *cr-explanation*"))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (code-reader-explanation-mode))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-open) #'ignore))
            (delete-other-windows)
            (let* ((left (selected-window))
                   (right (split-window left nil 'right)))
              (set-window-buffer left (code-reader-view-explanation-buffer view))
              (set-window-buffer right picture)
              (with-selected-window right
                (code-reader-diagram--jump view right "b.el" 2 nil))
              (should (= (length (window-list nil 'no-minibuf)) 3))
              (should (eq (window-buffer right) picture))
              (should (get-buffer-window (get-file-buffer there)))))
        (set-window-configuration windows)
        (let ((jumped (get-file-buffer there)))
          (when jumped
            (let ((jumped-view (code-reader-session-view-of jumped)))
              (when jumped-view (code-reader-session-dispose jumped-view)))))
        (kill-buffer picture)
        (kill-buffer (code-reader-view-explanation-buffer view))
        (when (get-file-buffer there) (kill-buffer (get-file-buffer there)))
        (when (get-file-buffer here) (kill-buffer (get-file-buffer here)))
        (delete-directory dir t)))))

(ert-deftest code-reader-test-comma-h-in-the-explanation-goes-to-the-source-wherever-it-is ()
  "`, h' in the explanation selects the source window, even when it is not to the left."
  (should (eq (lookup-key code-reader-explanation-leader-map "h")
              #'code-reader-sync-go-to-source))
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((explanation (code-reader-view-explanation-buffer view)))
      (delete-other-windows)
      (set-window-buffer (selected-window) explanation)
      (set-window-buffer (split-window-right) source)
      (select-window (get-buffer-window explanation))
      (with-current-buffer explanation (code-reader-sync-go-to-source))
      (should (eq (window-buffer (selected-window)) source)))))

(ert-deftest code-reader-test-comma-h-in-the-picture-goes-to-its-source ()
  "`, h' in the picture selects the window of the picture's source, wherever it is."
  (should (eq (lookup-key code-reader-diagram-leader-map "h")
              #'code-reader-diagram-go-to-source))
  (let* ((windows (current-window-configuration))
         (source (generate-new-buffer " *cr-source*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :source-buffer source))
         (picture (code-reader-diagram--buffer view)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) picture)
          (set-window-buffer (split-window-right) source)
          (with-current-buffer picture (code-reader-diagram-go-to-source))
          (should (eq (window-buffer (selected-window)) source)))
      (set-window-configuration windows)
      (kill-buffer picture)
      (kill-buffer source))))

(ert-deftest code-reader-test-diagram-approximate-jump-says-so ()
  "A link made for an arrow with no line of its own says that it points at the class's line."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-jump" t)))
         (file (expand-file-name "a.el" dir)))
    (with-temp-file file (insert "one\ntwo\nthree\n"))
    (let* ((explanation (generate-new-buffer " *cr-explanation*"))
           (source (find-file-noselect file))
           (view (code-reader-view--create :file file :project-root dir
                                           :source-buffer source :explanation-buffer explanation)))
      (unwind-protect
          (progn
            (delete-other-windows)
            (let* ((left (selected-window))
                   (right (split-window left nil 'right)))
              (set-window-buffer left source)
              (set-window-buffer right explanation)
              (select-window right)
              (let (said)
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args) (setq said (apply #'format fmt args)))))
                  (code-reader-diagram--jump view right "a.el" 2 "url" t))
                (should (string-match-p "approximate" said)))))
        (kill-buffer explanation)
        (kill-buffer source)
        (delete-other-windows)
        (delete-directory dir t)))))

(defun code-reader-test--picture-layout (source-buffer pane-buffer)
  "Make the layout of a picture jump: SOURCE-BUFFER on the left, PANE-BUFFER above
the picture on the right, and the picture below it.  Return (LEFT PANE PICTURE)."
  (delete-other-windows)
  (let* ((left (selected-window))
         (pane (split-window left nil 'right))
         (picture (split-window pane nil 'below)))
    (set-window-buffer left source-buffer)
    (set-window-buffer pane pane-buffer)
    (set-window-buffer picture (get-buffer-create " *cr-picture*"))
    (list left pane picture)))

(ert-deftest code-reader-test-picture-jump-shows-the-new-files-explanation-and-asks-the-engine ()
  "A jump from the picture puts the explanation of the file it opens in the pane above
the picture.  A file with no saved explanation is explained by the engine, as
`code-reader-open' does for it."
  (require 'code-reader-commands)
  (let* ((dir (file-name-as-directory (make-temp-file "cr-picture" t)))
         (first (expand-file-name "a.el" dir))
         (second (expand-file-name "lisp/b.el" dir))
         (connects 0)
         (view nil)
         (sync-hook-present (memq #'code-reader-sync--on-window-scroll window-scroll-functions))
         (saved-config (current-window-configuration)))
    (make-directory (expand-file-name ".git" dir) t)
    (make-directory (file-name-directory second) t)
    (with-temp-file first (insert "one\ntwo\n"))
    (with-temp-file second (insert "alpha\nbeta\n"))
    (let* ((source (find-file-noselect first))
           (old-view (code-reader-view--create :file first :project-root dir
                                               :source-buffer source))
           (old-explanation (code-reader-ui-explanation-buffer old-view)))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-commands--check-environment) #'ignore)
                    ((symbol-function 'code-reader-transport-connect)
                     (lambda (_callback) (cl-incf connects))))
            (pcase-let ((`(,left ,pane ,picture)
                         (code-reader-test--picture-layout source old-explanation)))
              (select-window picture)
              (code-reader-diagram--jump old-view picture "lisp/b.el" 2 nil)
              (setq view (code-reader-session-view-of (get-file-buffer second)))
              (should (eq (window-buffer left) (get-file-buffer second)))
              (should (eq (window-buffer pane) (code-reader-view-explanation-buffer view)))
              (should (= connects 1))
              (should (eq (code-reader-view-status view) 'queued))
              (should (equal (code-reader-view-task view) "explain_file"))
              ;; The picture keeps the focus, as after any jump.
              (should (eq (selected-window) picture))))
        (set-window-configuration saved-config)
        (unless sync-hook-present
          (remove-hook 'window-scroll-functions #'code-reader-sync--on-window-scroll))
        (when view (code-reader-session-dispose view))
        (dolist (buffer (list old-explanation source (get-file-buffer second)))
          (when (buffer-live-p buffer)
            (kill-buffer buffer)))
        (delete-directory dir t)))))

(ert-deftest code-reader-test-picture-jump-shows-a-saved-explanation-and-only-syncs-it ()
  "A jump to a file whose explanation is saved shows that explanation in the pane.  The
engine is asked only to sync its Changed files list, and never to explain the file."
  (require 'code-reader-commands)
  (code-reader-test--with-saved-project "default"
    (make-directory (expand-file-name ".git" root) t)
    (let ((other (expand-file-name "a.el" root))
          (sent nil))
      (with-temp-file other (insert "one\ntwo\n"))
      (let* ((source (find-file-noselect other))
             (old-view (code-reader-view--create :file other :project-root (file-name-as-directory root)
                                                 :source-buffer source))
             (old-explanation (code-reader-ui-explanation-buffer old-view)))
        (unwind-protect
            (cl-letf (((symbol-function 'code-reader-transport-connect)
                       (lambda (callback) (funcall callback nil)))
                      ((symbol-function 'code-reader--send)
                       (lambda (request) (push request sent))))
              (pcase-let ((`(,_left ,pane ,picture)
                           (code-reader-test--picture-layout source old-explanation)))
                (select-window picture)
                (code-reader-diagram--jump old-view picture "lisp/sample.el" 1 nil)
                (setq view (code-reader-session-view-of buffer))
                (should (eq (code-reader-view-status view) 'cached))
                (should (eq (window-buffer pane) (code-reader-view-explanation-buffer view)))
                (should (equal (mapcar (lambda (request) (plist-get request :task)) sent)
                               '("sync_changed")))))
          (setq code-reader-session--sync-requests nil)
          (when (buffer-live-p old-explanation) (kill-buffer old-explanation))
          (when (buffer-live-p source) (kill-buffer source)))))))

(ert-deftest code-reader-test-picture-jump-only-opens-the-code-when-no-explanation-shows ()
  "With no explanation on screen, a jump from the picture opens the code and nothing else."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-picture" t)))
         (first (expand-file-name "a.el" dir))
         (second (expand-file-name "lisp/b.el" dir))
         (saved-config (current-window-configuration)))
    (make-directory (expand-file-name ".git" dir) t)
    (make-directory (file-name-directory second) t)
    (with-temp-file first (insert "one\ntwo\n"))
    (with-temp-file second (insert "alpha\nbeta\n"))
    (let* ((source (find-file-noselect first))
           (other (generate-new-buffer " *cr-other*"))
           (view (code-reader-view--create :file first :project-root dir :source-buffer source)))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-open)
                     (lambda () (error "The explanation must not open")))
                    ((symbol-function 'code-reader-transport-connect)
                     (lambda (_callback) (error "The engine must not start"))))
            (pcase-let ((`(,left ,pane ,picture)
                         (code-reader-test--picture-layout source other)))
              (select-window picture)
              (code-reader-diagram--jump view picture "lisp/b.el" 1 nil)
              (should (equal (buffer-file-name (window-buffer left)) second))
              (should (eq (window-buffer pane) other))))
        (set-window-configuration saved-config)
        (dolist (buffer (list other source (get-file-buffer second)))
          (when (buffer-live-p buffer)
            (kill-buffer buffer)))
        (delete-directory dir t)))))

(ert-deftest code-reader-test-diagram-mouse-click-opens-the-code ()
  "A click on the picture is bound to the jump, and the picture's parts are clickable."
  (should (eq (lookup-key code-reader-diagram-mode-map [mouse-1]) #'code-reader-diagram-click))
  (should (cl-find "click" code-reader-diagram-guide-rows
                   :key (lambda (row) (car (car row)))
                   :test #'equal)))

(ert-deftest code-reader-test-diagram-label-without-its-number-is-the-element ()
  "A label with its number in front, as the diagram draws it, is still the element."
  (should (equal (code-reader-diagram--label "[3] Caller") "Caller"))
  (should (equal (code-reader-diagram--label "  [12]   checkoutUrl()  ") "checkoutUrl()"))
  (should (equal (code-reader-diagram--label "Service") "Service")))

(ert-deftest code-reader-test-diagram-numbered-labels-still-match-their-element ()
  "The click map finds a part whose label shows its number, as the diagram draws it."
  (let ((svg (make-temp-file "cr-svg" nil ".svg"))
        (numbered (replace-regexp-in-string ">Caller<" ">[1] Caller<"
                                            code-reader-test--svg-fixture t t)))
    (unwind-protect
        (progn
          (with-temp-file svg (insert numbered))
          (let* ((map (code-reader-diagram--build-map
                       svg (list (list :element "Caller" :file "lisp/sample.el" :line 1 :number 1))))
                 (hits (plist-get map :hits)))
            (should (= (length hits) 1))
            (should (equal (plist-get (car (car hits)) :number) 1))))
      (delete-file svg))))

(ert-deftest code-reader-test-diagram-typed-numbers-open-the-code-of-that-part ()
  "Typing a number opens the code of the part with that number.  A number that a longer
number starts with waits for the next digit, RET opens what was typed, and DEL takes a digit back."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (explanation (generate-new-buffer " *cr-explanation*"))
         (view (code-reader-view--create :file "/nonexistent/sample.el" :project-root dir
                                         :explanation-buffer explanation))
         (diagram (code-reader-diagram--buffer view))
         (opened nil))
    (unwind-protect
        (cl-letf (((symbol-function 'code-reader-diagram--jump)
                   (lambda (_view _window file line element &optional _approximate)
                     (setq opened (list file line element)))))
          (should (eq (lookup-key code-reader-diagram-mode-map "3") #'code-reader-diagram-type-digit))
          (with-current-buffer diagram
            (setq code-reader-diagram--links
                  '((:element "Caller" :file "lisp/a.el" :line 1 :number 1)
                    (:element "Service" :file "lisp/b.el" :line 2 :number 3)
                    (:element "checkoutUrl()" :file "lisp/c.el" :line 4 :number 12)))
            ;; 3 is not the start of any longer number, so it opens at once.
            (let ((last-command-event ?3))
              (code-reader-diagram-type-digit))
            (should (equal opened '("lisp/b.el" 2 "Service")))
            (setq opened nil)
            ;; 1 waits, because 12 starts with 1.
            (let ((last-command-event ?1))
              (code-reader-diagram-type-digit))
            (should-not opened)
            (should (equal code-reader-diagram--typed "1"))
            (code-reader-diagram-delete-digit)
            (should (equal code-reader-diagram--typed ""))
            (let ((last-command-event ?1))
              (code-reader-diagram-type-digit))
            (let ((last-command-event ?2))
              (code-reader-diagram-type-digit))
            (should (equal opened '("lisp/c.el" 4 "checkoutUrl()")))
            (setq opened nil)
            ;; RET opens the number typed, even when a longer number exists.
            (let ((last-command-event ?1))
              (code-reader-diagram-type-digit))
            (code-reader-diagram-open-typed)
            (should (equal opened '("lisp/a.el" 1 "Caller")))
            (setq opened nil)
            ;; No part is numbered 7, so nothing opens and the number starts again.
            (let ((last-command-event ?7))
              (code-reader-diagram-type-digit))
            (should-not opened)
            (should (equal code-reader-diagram--typed ""))))
      (kill-buffer diagram)
      (kill-buffer explanation)
      (delete-directory dir t))))

(ert-deftest code-reader-test-diagram-c-asks-to-change-the-diagram ()
  "In the picture, `, c' is bound to the ask that changes the diagram."
  (should (eq (lookup-key code-reader-diagram-leader-map "c") #'code-reader-diagram-change))
  (should (cl-find ", c" code-reader-diagram-guide-rows
                   :key (lambda (row) (car (car row)))
                   :test #'equal)))

(ert-deftest code-reader-test-diagram-c-is-after-the-comma-in-motion-state ()
  "Under evil, the comma opens the picture's keys in motion state, and c is not bound on its own."
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (let* ((view (code-reader-view--create :file "/nonexistent/sample.el"))
         (diagram (code-reader-diagram--buffer view)))
    (unwind-protect
        (with-current-buffer diagram
          (evil-local-mode 1)
          (evil-motion-state)
          (should (eq (key-binding ",") #'code-reader-diagram-leader))
          (should-not (eq (key-binding "c") #'code-reader-diagram-change)))
      (kill-buffer diagram))))

(ert-deftest code-reader-test-chat-header-names-the-diagram-it-changes ()
  "The question box of a diagram says which diagram the question changes."
  (should (string-match-p "Change the diagram x.mmd"
                          (code-reader-chat--subject-header (list :diagram "x.mmd" :after #'ignore))))
  (should (string-match-p "RET sends"
                          (code-reader-chat--subject-header (list :diagram "x.mmd" :after #'ignore)))))

(ert-deftest code-reader-test-chat-change-request-names-the-diagram-and-explanation ()
  "A change request names the diagram file and the explanation it changes, with a view of its own."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-change" t)))
         (file (expand-file-name "a.el" dir))
         (key (make-string 64 ?a)))
    (with-temp-file file (insert "one\ntwo\n"))
    (let* ((source (find-file-noselect file))
           (view (code-reader-view--create :file file :project-root dir
                                           :source-buffer source :explanation-key key)))
      (unwind-protect
          (let ((request (code-reader-chat--modify-request view (list :diagram "x.mmd") "Add a retry" "c-9")))
            (should (equal (plist-get request :task) "modify_diagram"))
            (should (equal (plist-get request :diagram) "x.mmd"))
            (should (equal (plist-get request :question) "Add a retry"))
            (should (equal (plist-get request :explanation_key) key))
            (should (string-suffix-p "#change-c-9" (plist-get request :view))))
        (kill-buffer source)
        (delete-directory dir t)))))

(ert-deftest code-reader-test-chat-answer-to-a-change-goes-to-the-diagram ()
  "The answer to a change is given to the diagram that asked, and the box forgets the change."
  (let* ((view (code-reader-view--create))
         (seen nil)
         (subject (list :diagram "x.mmd" :after (lambda (event) (setq seen event))))
         (code-reader-chat--pending (list (cons "c-1" view)))
         (code-reader-chat--subjects (list (cons "c-1" subject))))
    (cl-letf (((symbol-function 'code-reader-chat--on-answer) (lambda (_view _event) nil)))
      (should (code-reader-chat-handle-event (list :id "c-1" :type "result" :answer "Added a retry.")))
      (should (equal (plist-get seen :answer) "Added a retry."))
      (should-not code-reader-chat--subjects)
      (should-not code-reader-chat--pending))))

(ert-deftest code-reader-test-diagram-change_after_a_closed_diagram_does_nothing ()
  "An answer that comes after the diagram was closed draws nothing and does not fail."
  (let ((buffer (generate-new-buffer " *cr-diagram-gone*")))
    (kill-buffer buffer)
    (should-not (code-reader-diagram--after-change buffer (list :answer "Done." :diagrams nil)))))

(ert-deftest code-reader-test-diagram-a-asks-about-the-diagram ()
  "In the picture, `, a' is bound to the question about the diagram, and the key table lists it."
  (should (eq (lookup-key code-reader-diagram-leader-map "a") #'code-reader-diagram-ask))
  (should (cl-find ", a" code-reader-diagram-guide-rows
                   :key (lambda (row) (car (cdr row)))
                   :test #'equal))
  (should (string-match-p ", c: ask to change the diagram +| , a: ask about the diagram"
                          (mapconcat #'identity (code-reader-diagram--key-lines) "\n"))))

(ert-deftest code-reader-test-diagram-a-is-after-the-comma-in-motion-state ()
  "Under evil, the comma opens the picture's keys in motion state, and a is not bound on its own.
a is not bound in visual state either, so it does not ask about a selection."
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (let* ((view (code-reader-view--create :file "/nonexistent/sample.el"))
         (diagram (code-reader-diagram--buffer view)))
    (unwind-protect
        (with-current-buffer diagram
          (evil-local-mode 1)
          (evil-motion-state)
          (should (eq (key-binding ",") #'code-reader-diagram-leader))
          (should-not (eq (key-binding "a") #'code-reader-diagram-ask))
          (should-not (eq (key-binding "c") #'code-reader-diagram-change))
          (evil-visual-state)
          (should-not (eq (key-binding "a") #'code-reader-diagram-ask)))
      (kill-buffer diagram))))

(ert-deftest code-reader-test-diagram-a-opens-a-question-box-and-c-still-opens-a-change-box ()
  "a shows a question box in the key table's strip, and c shows the change box in the same place."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (progn
                  (setf (code-reader-view-explanation-key view) code-reader-test--key)
                  (with-current-buffer diagram
                    (code-reader-diagram-ask))
                  (let ((box (code-reader-chat--buffer-of view)))
                    (should (eq (window-buffer (with-current-buffer diagram code-reader-diagram--keys-window)) box))
                    (should (string-match-p "Question about diagram sample.mmd. The diagram is not changed."
                                            (with-current-buffer box header-line-format)))
                    (should (equal (plist-get (code-reader-chat--subject view) :kind) "question"))
                    ;; The diagram stays in its window.
                    (should (eq (window-buffer window) diagram)))
                  (with-current-buffer diagram
                    (code-reader-diagram-change))
                  (let ((box (code-reader-chat--buffer-of view)))
                    (should (eq (window-buffer (with-current-buffer diagram code-reader-diagram--keys-window)) box))
                    (should (string-match-p "Change the diagram sample.mmd" (with-current-buffer box header-line-format)))
                    (should (equal (plist-get (code-reader-chat--subject view) :kind) "change"))))
              (when (buffer-live-p (code-reader-chat--buffer-of view))
                (kill-buffer (code-reader-chat--buffer-of view)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-chat-box-backspace-is-bound-to-the-close-command ()
  "DEL and backspace in a question box run `code-reader-chat-backspace', also in evil insert state."
  (should (eq (lookup-key code-reader-chat-mode-map (kbd "DEL")) #'code-reader-chat-backspace))
  (should (eq (lookup-key code-reader-chat-mode-map (kbd "<backspace>")) #'code-reader-chat-backspace))
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (with-temp-buffer
    (code-reader-chat-mode)
    (evil-local-mode 1)
    (evil-insert-state)
    (should (eq (key-binding (kbd "DEL")) #'code-reader-chat-backspace))
    (should (eq (key-binding (kbd "<backspace>")) #'code-reader-chat-backspace))))

(ert-deftest code-reader-test-backspace-in-an-empty-box-closes-the-explanation-box ()
  "In the explanation's question box, the first backspace on an empty box says so.
A second one in a row closes the box: the panel goes away and the explanation has the focus."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-chat-focus)
    (let ((box (code-reader-chat--buffer-of view))
          (shown nil))
      (should (eq (selected-window) (code-reader-chat-panel-window)))
      (should (= (with-current-buffer box (point-min)) (with-current-buffer box (point-max))))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args) (setq shown (apply #'format format args)))))
        (let ((last-command nil))
          (with-current-buffer box (code-reader-chat-backspace)))
        (should (equal shown "Beginning of buffer"))
        (should (eq (selected-window) (code-reader-chat-panel-window)))
        (let ((last-command 'code-reader-chat-backspace))
          (with-current-buffer box (code-reader-chat-backspace))))
      (should-not (code-reader-chat-panel-window))
      (should (eq (selected-window) exp-win)))))

(ert-deftest code-reader-test-backspace-that-empties-the-box-does-not-close-it ()
  "Deleting the last letter does not close the box.  Two backspaces on the empty box after it do."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-chat-focus)
    (let ((box (code-reader-chat--buffer-of view))
          (previous nil))
      (with-current-buffer box (insert "a"))
      (cl-flet ((press ()
                  (let ((last-command previous))
                    (with-current-buffer box (code-reader-chat-backspace)))
                  (setq previous 'code-reader-chat-backspace)))
        (press)
        (should (equal (with-current-buffer box (buffer-string)) ""))
        (should (code-reader-chat-panel-window))
        (press)
        (should (code-reader-chat-panel-window))
        (press)
        (should-not (code-reader-chat-panel-window))))))

(ert-deftest code-reader-test-backspace-in-an-empty-diagram-box-brings-the-key-table-back ()
  "In a diagram's question box, two backspaces on an empty box show the key table again.
The picture keeps the focus, and the box is not killed."
  (let* ((dir (make-temp-file "cr-diagram" t))
         (picture (expand-file-name "picture.png" dir)))
    (unwind-protect
        (progn
          (code-reader-test--write-picture picture)
          (pcase-let ((`(,explanation ,view ,window ,diagram) (code-reader-test--diagram-on-screen picture)))
            (unwind-protect
                (progn
                  (setf (code-reader-view-explanation-key view) code-reader-test--key)
                  (with-current-buffer diagram
                    (code-reader-diagram-ask))
                  (let* ((box (code-reader-chat--buffer-of view))
                         (strip (with-current-buffer diagram code-reader-diagram--keys-window)))
                    (should (eq (window-buffer strip) box))
                    (should (= (with-current-buffer box (point-min)) (with-current-buffer box (point-max))))
                    (let ((last-command nil))
                      (with-current-buffer box (code-reader-chat-backspace)))
                    (should (eq (window-buffer strip) box))
                    (let ((last-command 'code-reader-chat-backspace))
                      (with-current-buffer box (code-reader-chat-backspace)))
                    (should (eq (window-buffer strip)
                                (with-current-buffer diagram (code-reader-diagram--keys-buffer))))
                    (should (eq (selected-window) window))
                    (should (eq (window-buffer window) diagram))))
              (when (buffer-live-p (code-reader-chat--buffer-of view))
                (kill-buffer (code-reader-chat--buffer-of view)))
              (code-reader-test--cleanup-diagram-on-screen explanation view))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-chat-question-header-says-the-diagram-is-not-changed ()
  "The question box of a question about a diagram says that the diagram is not changed."
  (let ((header (code-reader-chat--subject-header (list :diagram "x.mmd" :kind "question" :after #'ignore))))
    (should (string-match-p "Question about diagram x.mmd. The diagram is not changed." header))
    (should (string-match-p "RET sends" header))
    (should-not (string-match-p "Change the diagram" header))))

(ert-deftest code-reader-test-chat-diagram-question-request-has-the-change-fields ()
  "A question about a diagram sends the fields of the change request, with the task diagram_question."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-question" t)))
         (file (expand-file-name "a.el" dir))
         (key (make-string 64 ?a)))
    (with-temp-file file (insert "one\ntwo\n"))
    (let* ((source (find-file-noselect file))
           (view (code-reader-view--create :file file :project-root dir
                                           :source-buffer source :explanation-key key)))
      (unwind-protect
          (let* ((change (code-reader-chat--modify-request view (list :diagram "x.mmd") "Add a retry" "c-9"))
                 (question (code-reader-chat--question-request
                            view (list :diagram "x.mmd" :kind "question") "Why a retry?" "q-9")))
            (should (equal (plist-get change :task) "modify_diagram"))
            (should (equal (plist-get question :task) "diagram_question"))
            (should (equal (plist-get question :diagram) "x.mmd"))
            (should (equal (plist-get question :file) file))
            (should (equal (plist-get question :question) "Why a retry?"))
            (should (equal (plist-get question :explanation_key) key))
            (should (equal (plist-get question :id) "q-9"))
            (should (string-suffix-p "#diagram-question-q-9" (plist-get question :view)))
            ;; Every field of the change request is in the question request, with the same value.
            (should (equal (cl-loop for k in question by #'cddr collect k)
                           (cl-loop for k in change by #'cddr collect k)))
            (dolist (field (cl-loop for k in change by #'cddr collect k))
              (unless (memq field '(:id :task :view :question))
                (should (equal (plist-get question field) (plist-get change field))))))
        (kill-buffer source)
        (delete-directory dir t)))))

(ert-deftest code-reader-test-chat-diagram-box-sends-by-its-kind ()
  "RET in a diagram's box sends diagram_question for a question, and modify_diagram for a change."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-send" t)))
         (file (expand-file-name "a.el" dir))
         (key (make-string 64 ?a)))
    (with-temp-file file (insert "one\ntwo\n"))
    (let* ((source (find-file-noselect file))
           (view (code-reader-view--create :file file :project-root dir
                                           :source-buffer source :explanation-key key))
           (sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
            (dolist (case '(("question" . "diagram_question") (nil . "modify_diagram")))
              (with-current-buffer (code-reader-chat--ensure-buffer view)
                (erase-buffer)
                (insert "Why a retry?")
                (setq code-reader-chat--subject (list :diagram "x.mmd" :kind (car case)))
                (code-reader-chat-send))
              (should (equal (plist-get sent :task) (cdr case)))
              (should (equal (plist-get sent :diagram) "x.mmd"))
              (should (equal (plist-get sent :question) "Why a retry?"))
              (setq code-reader-chat--pending nil
                    code-reader-chat--subjects nil)))
        (when (buffer-live-p (code-reader-view-chat-buffer view))
          (kill-buffer (code-reader-view-chat-buffer view)))
        (kill-buffer source)
        (delete-directory dir t)))))

(ert-deftest code-reader-test-diagram-question-answer-is-added-to-the-explanation ()
  "The answer to a question about a diagram is shown in the explanation, and the diagram's after is told."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let* ((seen nil)
           (subject (list :diagram "x.mmd" :kind "question" :after (lambda (event) (setq seen event))))
           (document (concat (code-reader-test--document code-reader-test--window-sections)
                             "* Diagram question\n  :PROPERTIES:\n  :KIND: question\n  :END:\n"
                             "  The retry is for timeouts.\n\n")))
      (push (cons "dq-1" view) code-reader-chat--pending)
      (push (cons "dq-1" subject) code-reader-chat--subjects)
      (code-reader-session-handle-event
       (list :type "result" :id "dq-1" :task "diagram_question"
             :explanation_key code-reader-test--key
             :sections code-reader-test--window-sections
             :document document))
      (should (equal (code-reader-view-explanation-key view) code-reader-test--key))
      (should (string-match-p "The retry is for timeouts." (code-reader-view-document view)))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (save-excursion (goto-char (point-min))
                                (search-forward "The retry is for timeouts." nil t))))
      (should (equal (plist-get seen :task) "diagram_question"))
      (should-not code-reader-chat--pending)
      (should-not code-reader-chat--subjects))))

(ert-deftest code-reader-test-diagram-question-answer-is-announced-and-the-picture-kept ()
  "The answer to a question about a diagram is announced in the message log, and the picture is not drawn again."
  (cl-letf (((symbol-function 'code-reader-diagram--reopen)
             (lambda (_buffer) (error "A question must not redraw the diagram"))))
    (let ((inhibit-message t))
      (code-reader-diagram--after-question nil (list :answer "Yes."))))
  (with-current-buffer (messages-buffer)
    (should (string-match-p "Code Reader: answer added under the diagram\n\\'" (buffer-string)))))

;;; Changed files

(ert-deftest code-reader-test-RET-on-a-changed-file-shows-it-in-the-source-pane ()
  "RET on a file of the Changed files list shows that file in the source pane.
It works on the file's name and on the full path nested under it.  The
explanation stays on the file it explains."
  (let* ((project (file-name-as-directory (make-temp-file "code-reader-project" t)))
         (file (code-reader-test--with-changed-file project "lisp/changed.el")))
    (unwind-protect
        (code-reader-test--with-panes 200 code-reader-test--window-sections
          (setf (code-reader-view-project-root view) project)
          (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
          (dolist (line '("^  - changed\\.el$" "^    - lisp/changed\\.el$"))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (goto-char (point-min))
              (re-search-forward line)
              (code-reader-sync-jump-at-point))
            (should (equal (buffer-file-name (window-buffer src-win)) file)))
          (should (eq (window-buffer exp-win) (code-reader-view-explanation-buffer view))))
      (code-reader-test--kill-file-buffer file)
      (delete-directory project t))))

(ert-deftest code-reader-test-an-earlier-changed-file-item-is-its-own-path ()
  "A Changed files item with no path nested under it is the path itself, as an
explanation written before the names were shown has it."
  (with-temp-buffer
    (code-reader-explanation-mode)
    (let ((inhibit-read-only t))
      (insert "* Changed files\n  :PROPERTIES:\n  :KIND: changed_files\n  :END:\n"
              "  - lisp/old.el\n  - new.el\n    - lisp/other/new.el\n"))
    (goto-char (point-min))
    (re-search-forward "^  - lisp/old\\.el$")
    (should (equal (code-reader-ui-changed-file-at-point) "lisp/old.el"))
    (re-search-forward "^  - new\\.el$")
    (should (equal (code-reader-ui-changed-file-at-point) "lisp/other/new.el"))))

(ert-deftest code-reader-test-a-section-jump-after-a-changed-file-puts-the-explained-file-back ()
  "After a changed file took the source pane, a jump to a section shows the explained file again."
  (let* ((project (file-name-as-directory (make-temp-file "code-reader-project" t)))
         (file (code-reader-test--with-changed-file project "lisp/changed.el")))
    (unwind-protect
        (code-reader-test--with-panes 200 code-reader-test--window-sections
          (setf (code-reader-view-project-root view) project)
          (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
          (code-reader-sync-show-file view "lisp/changed.el")
          (should (equal (buffer-file-name (window-buffer src-win)) file))
          (code-reader-sync-jump view "w-s2")
          (should (eq (window-buffer src-win) source)))
      (code-reader-test--kill-file-buffer file)
      (delete-directory project t))))

(ert-deftest code-reader-test-s-on-the-changed-files-list-works-it-out-again-and-asks-nothing ()
  "s with point on the Changed files list sends one changed_files request, and no section is detailed."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                    ((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (goto-char (point-min))
              (re-search-forward "^  - changed\\.el$")
              (code-reader-explain-section-detail))
            (should (equal (plist-get sent :task) "changed_files"))
            (should (equal (plist-get sent :explanation_key) code-reader-test--key))
            (should (= (length code-reader-session--changed-requests) 1))
            (should-not code-reader-session--detail-requests))
        (setq code-reader-session--changed-requests nil)))))

(ert-deftest code-reader-test-a-changed-files-result-redraws-the-list ()
  "The result of a changed_files refresh replaces the list in the explanation pane."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (push (cons "c-result" view) code-reader-session--changed-requests)
    (code-reader-session-handle-event
     (list :type "result" :id "c-result" :task "changed_files"
           :explanation_key code-reader-test--key
           :sections code-reader-test--window-sections
           :document (code-reader-test--with-changed-files
                      (code-reader-test--document code-reader-test--window-sections) '("lisp/new.el") "main")))
    (should-not code-reader-session--changed-requests)
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (should (string-match-p "^  - new\\.el$" (buffer-string)))
      (should (string-match-p "^    - lisp/new\\.el$" (buffer-string)))
      (should-not (string-match-p "lisp/changed\\.el" (buffer-string))))))

(defun code-reader-test--changed-path-shown-p (view path)
  "Return non-nil when the path nested under the Changed files item for PATH is shown."
  (with-current-buffer (code-reader-view-explanation-buffer view)
    (save-excursion
      (goto-char (point-min))
      (re-search-forward (format "^    - %s$" (regexp-quote path)))
      (not (invisible-p (line-beginning-position))))))

(defun code-reader-test--changed-group-shown-p (view)
  "Return non-nil when the text under VIEW's Changed files heading is shown."
  (with-current-buffer (code-reader-view-explanation-buffer view)
    (save-excursion
      (goto-char (code-reader-ui--changed-files-heading))
      (code-reader-ui--body-shown-p))))

(defun code-reader-test--open-changed-item (view name)
  "Open the Changed files item NAME in VIEW's explanation with TAB, as the reader does.
TAB runs in the explanation window, which is where the reader's point is."
  (let ((window (code-reader-ui-explanation-window view)))
    (with-selected-window window
      (goto-char (point-min))
      (re-search-forward (format "^  - %s$" (regexp-quote name)))
      (code-reader-explanation-tab))))

(ert-deftest code-reader-test-a-new-changed-files-list-is-shown-with-its-files-folded ()
  "A Changed files list that is added is shown, and each file's path is folded under its name."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (should (code-reader-test--changed-group-shown-p view))
    (should-not (code-reader-test--changed-path-shown-p view "lisp/changed.el"))))

(ert-deftest code-reader-test-a-first-explanation-with-the-changed-files-shows-them-folded ()
  "The first explanation of a file shows its Changed files list at once, each file's path folded."
  (let* ((source (code-reader-test--source-buffer 200))
         (view (code-reader-session-view-for source))
         (saved-config (current-window-configuration)))
    (unwind-protect
        (progn
          (setf (code-reader-view-pending-id view) "first-1"
                (code-reader-view-status view) 'queued)
          (code-reader-session-handle-event
           (code-reader-test--result
            "first-1" code-reader-test--window-sections
            :document (code-reader-test--with-changed-files
                       (code-reader-test--document code-reader-test--window-sections)
                       '("lisp/changed.el") "main")))
          (code-reader-ui-open view)
          (should (code-reader-test--changed-group-shown-p view))
          (should-not (code-reader-test--changed-path-shown-p view "lisp/changed.el")))
      (set-window-configuration saved-config)
      (code-reader-session-dispose view)
      (kill-buffer source))))

(ert-deftest code-reader-test-TAB-on-a-changed-file-opens-its-path ()
  "TAB on a file of the Changed files list shows the path folded under it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (should (code-reader-test--changed-path-shown-p view "lisp/changed.el"))))

(ert-deftest code-reader-test-a-plain-redraw-keeps-an-opened-changed-file-open ()
  "A redraw that does not work the list out again keeps a path that TAB opened."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (code-reader-ui-render view t)
    (should (code-reader-test--changed-group-shown-p view))
    (should (code-reader-test--changed-path-shown-p view "lisp/changed.el"))))

(ert-deftest code-reader-test-a-changed-files-list-worked-out-again-folds-every-path ()
  "When the Changed files list is worked out again, every path folds again, even one TAB
opened.  The list stays shown, and a cursor on a file's name stays on that name."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (point-min))
      (re-search-forward "^  - changed\\.el$")
      (set-window-point exp-win (point)))
    (push (cons "c-fold" view) code-reader-session--changed-requests)
    (code-reader-session-handle-event
     (list :type "result" :id "c-fold" :task "changed_files"
           :explanation_key code-reader-test--key
           :sections code-reader-test--window-sections
           :document (code-reader-test--with-changed-files
                      (code-reader-test--document code-reader-test--window-sections)
                      '("lisp/changed.el") "main")))
    (should (code-reader-test--changed-group-shown-p view))
    (should-not (code-reader-test--changed-path-shown-p view "lisp/changed.el"))
    (with-current-buffer (window-buffer exp-win)
      (should (equal (save-excursion
                       (goto-char (window-point exp-win))
                       (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
                     "  - changed.el")))))

(ert-deftest code-reader-test-s-on-an-open-changed-files-list-folds-it-through-its-request ()
  "s on an open file of the Changed files list folds every path again when the result
for the request it sent comes back.  The result carries the request's own id, as the
engine sends it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                    ((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (goto-char (point-min))
              (re-search-forward "^  - changed\\.el$")
              (set-window-point exp-win (point))
              (code-reader-explain-section-detail))
            (should (equal (plist-get sent :task) "changed_files"))
            (code-reader-session-handle-event
             (list :type "result" :id (plist-get sent :id) :task "changed_files"
                   :explanation_key code-reader-test--key
                   :sections code-reader-test--window-sections
                   :document (code-reader-test--with-changed-files
                              (code-reader-test--document code-reader-test--window-sections)
                              '("lisp/changed.el") "main")))
            (should (code-reader-test--changed-group-shown-p view))
            (should-not (code-reader-test--changed-path-shown-p view "lisp/changed.el")))
        (setq code-reader-session--changed-requests nil)))))

(defun code-reader-test--with-changed-answer (document &optional file)
  "Return DOCUMENT with a Diagrams heading and one answer, before Notes.
With FILE, the answer has that diagram, and its link line.  The answer is written as the
engine writes it."
  (let ((answer (concat "** Diagrams\n"
                        "*** Flow of the change\n"
                        "  :PROPERTIES:\n"
                        "  :KIND: changed_answer\n"
                        "  :QUESTION: How do the files relate?\n"
                        (if file (format "  :DIAGRAM: %s\n" file) "")
                        "  :CREATED: 2026-12-08T10:00:00\n"
                        "  :END:\n"
                        "  The change adds a retry.\n\n"
                        (if file
                            (format "  Diagram: [[file:%s][Flow of the change]]\n\n" file)
                          ""))))
    (let ((at (string-match "^\\* Notes$" document)))
      (concat (substring document 0 at) answer (substring document at)))))

(defun code-reader-test--deliver-changed-answer (view id diagrams)
  "Deliver the answer ID to VIEW's Changed files list, with DIAGRAMS, as the engine sends it.
The question is first recorded as in flight, as the question box records it."
  (push (cons id view) code-reader-chat--pending)
  (push (cons id (list :changed-files t)) code-reader-chat--subjects)
  (code-reader-session-handle-event
   (list :type "result" :id id :task "changed_question"
         :explanation_key code-reader-test--key
         :sections code-reader-test--window-sections
         :document (code-reader-test--with-changed-answer
                    (code-reader-test--with-changed-files
                     (code-reader-test--document code-reader-test--window-sections)
                     '("lisp/changed.el") "main")
                    (and diagrams "flow.mmd"))
         :diagrams diagrams)))

(defun code-reader-test--answer-shown-p (view)
  "Return non-nil when the text of the answer under VIEW's Changed files list is shown."
  (with-current-buffer (code-reader-view-explanation-buffer view)
    (save-excursion
      (goto-char (point-min))
      (re-search-forward "^\\*\\*\\* Flow of the change$")
      (code-reader-ui--body-shown-p))))

(defun code-reader-test--fold-answer (view)
  "Fold the answer under VIEW's Changed files list, as TAB does on its heading."
  (with-current-buffer (code-reader-view-explanation-buffer view)
    (goto-char (point-min))
    (re-search-forward "^\\*\\*\\* Flow of the change$")
    (org-fold-hide-entry)))

(ert-deftest code-reader-test-a-on-the-changed-files-list-asks-about-the-change ()
  "a on the Changed files list, or under it, opens the question box about the whole change."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (point-min))
      (re-search-forward "^  - changed\\.el$")
      (code-reader-chat-focus))
    (should (equal (code-reader-chat--subject view) (list :changed-files t)))
    (should (equal (code-reader-chat--target-key view) (list 'changed-files)))))

(ert-deftest code-reader-test-a-elsewhere-asks-about-the-section-as-before ()
  "a outside the Changed files list asks about the section, as it did before."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (point-min))
      (re-search-forward "^\\* Lines")
      (code-reader-chat-focus))
    (should-not (code-reader-chat--subject view))))

(ert-deftest code-reader-test-a-question-about-the-change-is-sent-as-changed-question ()
  "RET in the question box of the Changed files list sends the question for the whole change."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (let ((sent nil))
      (unwind-protect
          (cl-letf (((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                    ((symbol-function 'code-reader--send) (lambda (request) (setq sent request)))
                    ((symbol-function 'y-or-n-p) (lambda (_prompt) (error "must not ask"))))
            (with-current-buffer (code-reader-view-explanation-buffer view)
              (goto-char (point-min))
              (re-search-forward "^  - changed\\.el$")
              (code-reader-chat-focus))
            (with-current-buffer (code-reader-chat--buffer-of view)
              (erase-buffer)
              (insert "How do the files relate?")
              (code-reader-chat-send))
            (should (equal (plist-get sent :task) "changed_question"))
            (should (equal (plist-get sent :question) "How do the files relate?"))
            (should (equal (plist-get sent :explanation_key) code-reader-test--key))
            (should (equal (plist-get sent :content) ""))
            (should (= (length code-reader-chat--pending) 1)))
        (setq code-reader-chat--pending nil
              code-reader-chat--subjects nil)))))

(ert-deftest code-reader-test-a-changed-answer-with-a-diagram-folds-every-file-and-shows-the-diagram ()
  "An answer with a new diagram folds every file of the list, and the answer is shown under it.
The diagram's link line is in view, so v can open it."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (should (code-reader-test--changed-path-shown-p view "lisp/changed.el"))
    (code-reader-test--deliver-changed-answer view "q-diagram"
                                              (list (list :file "flow.mmd" :title "Flow of the change")))
    (should (code-reader-test--changed-group-shown-p view))
    (should-not (code-reader-test--changed-path-shown-p view "lisp/changed.el"))
    (should (code-reader-test--answer-shown-p view))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (point-min))
      (re-search-forward "Diagram: \\[\\[file:flow\\.mmd\\]")
      (should-not (invisible-p (line-beginning-position))))))

(ert-deftest code-reader-test-a-changed-answer-without-a-diagram-leaves-the-files-as-they-were ()
  "An answer without a diagram is shown under the list, and the files stay as the reader left them."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (code-reader-test--deliver-changed-answer view "q-text" nil)
    (should (code-reader-test--changed-path-shown-p view "lisp/changed.el"))
    (should (code-reader-test--answer-shown-p view))))

(ert-deftest code-reader-test-an-answer-closed-by-the-reader-stays-closed-on-a-redraw ()
  "A diagram's answer that the reader folds stays folded when the explanation is drawn again."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--deliver-changed-answer view "q-closed"
                                              (list (list :file "flow.mmd" :title "Flow of the change")))
    (should (code-reader-test--answer-shown-p view))
    (code-reader-test--fold-answer view)
    (code-reader-ui-render view t)
    (should-not (code-reader-test--answer-shown-p view))))

(ert-deftest code-reader-test-the-answer-is-under-the-list-but-its-text-is-not-a-file ()
  "Point in an answer under the list is in the list's section, but not on one of its files."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--deliver-changed-answer view "q-where"
                                              (list (list :file "flow.mmd" :title "Flow of the change")))
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (goto-char (point-min))
      (re-search-forward "The change adds a retry")
      (should (code-reader-ui-in-changed-section-p))
      (should-not (code-reader-ui-in-changed-files-p)))))

(ert-deftest code-reader-test-d-on-a-question-under-a-diagram-deletes-it-after-a-yes-or-no ()
  "d on a question under a diagram's node asks yes or no.  No sends nothing.  Yes asks the
engine to delete that question, named by its time and its diagram, and it leaves the pane."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert code-reader-test--answers-org)))
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (point-min))
        (search-forward "Who calls it?")
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-delete-question)))
      (should-not sent)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (string-match-p "Who calls it\\?" (buffer-string))))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (point-min))
        (search-forward "Who calls it?")
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-delete-question)))
      (should (equal (plist-get sent :task) "delete_diagram_question"))
      (should (equal (plist-get sent :question_at) "2026-12-15T10:05:00.000001+00:00"))
      (should (equal (plist-get sent :diagram) "flow.mmd"))
      (should (equal (plist-get sent :explanation_key) code-reader-test--key))
      (should (= (length code-reader-session--delete-requests) 1))
      (code-reader-session-handle-event
       (list :type "result" :id (plist-get sent :id) :task "delete_diagram_question"
             :explanation_key code-reader-test--key
             :sections code-reader-test--window-sections
             :document (string-replace
                        "**** Question: Who calls it?\n:PROPERTIES:\n:KIND: diagram_question\n:CREATED: 2026-12-15T10:05:00.000001+00:00\n:END:\n  The caller answers.\n"
                        "" code-reader-test--answers-org)))
      (should-not code-reader-session--delete-requests)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should-not (string-match-p "Who calls it" (buffer-string)))
        (should (string-match-p "Flow" (buffer-string)))))))

(ert-deftest code-reader-test-d-on-a-changed-answer-deletes-it-after-a-yes-or-no ()
  "d on an answer under the Changed files list asks yes or no.  No sends nothing.  Yes asks the
engine to delete the answer and its diagram, and the answer leaves the pane once it is done."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--deliver-changed-answer view "q-del"
                                              (list (list :file "flow.mmd" :title "Flow of the change")))
    (should (code-reader-test--answer-shown-p view))
    (let ((sent nil))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (point-min))
        (re-search-forward "^\\*\\*\\* Flow of the change$")
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-delete-question)))
      (should-not sent)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should (string-match-p "^\\*\\*\\* Flow of the change$" (buffer-string))))
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (goto-char (point-min))
        (re-search-forward "^\\*\\*\\* Flow of the change$")
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) t))
                  ((symbol-function 'code-reader-transport-connect) (lambda (callback) (funcall callback nil)))
                  ((symbol-function 'code-reader--send) (lambda (request) (setq sent request))))
          (code-reader-delete-question)))
      (should (equal (plist-get sent :task) "delete_changed_answer"))
      (should (equal (plist-get sent :question_at) "2026-12-08T10:00:00"))
      (should (equal (plist-get sent :diagram) "flow.mmd"))
      (should (equal (plist-get sent :explanation_key) code-reader-test--key))
      (should (= (length code-reader-session--delete-requests) 1))
      (code-reader-session-handle-event
       (list :type "result" :id (plist-get sent :id) :task "delete_changed_answer"
             :explanation_key code-reader-test--key
             :sections code-reader-test--window-sections
             :document (code-reader-test--with-changed-files
                        (code-reader-test--document code-reader-test--window-sections)
                        '("lisp/changed.el") "main")))
      (should-not code-reader-session--delete-requests)
      (with-current-buffer (code-reader-view-explanation-buffer view)
        (should-not (string-match-p "Flow of the change" (buffer-string)))
        (should-not (string-match-p "\\*\\* Diagrams" (buffer-string)))
        (should (string-match-p "^  - changed\\.el$" (buffer-string)))))))

(defun code-reader-test--tab-at (view regexp)
  "Put point on the first line of VIEW's explanation that matches REGEXP, and press TAB there."
  (let ((window (code-reader-ui-explanation-window view)))
    (with-selected-window window
      (goto-char (point-min))
      (re-search-forward regexp)
      (beginning-of-line)
      (code-reader-explanation-tab))))

(ert-deftest code-reader-test-unfolding-the-changed-files-folds-their-paths-again ()
  "TAB on the Changed files heading folds the list, and unfolding it shows the files folded
under their names, as they are when the list is worked out.  The paths stay folded."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (code-reader-test--with-changed-files-in-pane view '("lisp/changed.el"))
    (code-reader-test--open-changed-item view "changed.el")
    (should (code-reader-test--changed-path-shown-p view "lisp/changed.el"))
    (code-reader-test--tab-at view "^\\* Changed files")
    (should-not (code-reader-test--changed-group-shown-p view))
    (code-reader-test--tab-at view "^\\* Changed files")
    (should (code-reader-test--changed-group-shown-p view))
    (should-not (code-reader-test--changed-path-shown-p view "lisp/changed.el"))))

(ert-deftest code-reader-test-api-model-names-select-the-api-backend ()
  (should (code-reader-transport-api-model-p "anthropic/claude-opus-4-6"))
  (should (code-reader-transport-api-model-p "litellm/openai/gpt-6.1-sol"))
  (should-not (code-reader-transport-api-model-p "claude-opus-4-6"))
  (should-not (code-reader-transport-api-model-p nil)))

(ert-deftest code-reader-test-effective-model-prefers-the-setting-then-the-environment ()
  (let ((code-reader-model "openai/gpt-6.1-sol")
        (process-environment (cons "DOOM_CODE_READER_MODEL=gemini/gemini-3.1-flash-lite"
                                   process-environment)))
    (should (equal (code-reader-effective-model) "openai/gpt-6.1-sol")))
  (let ((code-reader-model nil)
        (process-environment (cons "DOOM_CODE_READER_MODEL=gemini/gemini-3.1-flash-lite"
                                   process-environment)))
    (should (equal (code-reader-effective-model) "gemini/gemini-3.1-flash-lite")))
  (let ((code-reader-model nil)
        (process-environment (cons "DOOM_CODE_READER_MODEL=" process-environment)))
    (should-not (code-reader-effective-model))))

(ert-deftest code-reader-test-a-missing-claude-cli-is-not-reported-for-an-api-model ()
  (let ((messages nil)
        (code-reader-session--views nil)
        (code-reader-session--engine-info nil))
    (cl-letf (((symbol-function 'message)
               (lambda (format-string &rest args)
                 (push (apply #'format format-string args) messages)))
              ((symbol-function 'code-reader--log) (lambda (&rest _) nil)))
      (let ((code-reader-model "gemini/gemini-3.1-flash-lite"))
        (code-reader-session--on-pong
         (list :engine_version "x" :protocol 1 :claude_error "claude not probed")))
      (should-not messages)
      (let ((code-reader-model "claude-opus-4-6"))
        (code-reader-session--on-pong
         (list :engine_version "x" :protocol 1 :claude_error "claude not probed")))
      (should (equal messages '("Code Reader: claude not probed"))))))

(ert-deftest code-reader-test-api-model-needs-no-claude-cli ()
  (let ((code-reader-model "gemini/gemini-3.1-flash-lite")
        (code-reader-claude-command "/nonexistent/claude-for-test")
        (code-reader-python-command (or (executable-find "python3") "python3")))
    (should-not (condition-case nil
                    (progn (code-reader-commands--check-environment) nil)
                  (user-error t)))))

(ert-deftest code-reader-test-python-uses-the-user-venv-when-the-setting-is-the-default ()
  (let* ((dir (make-temp-file "cr-venv-" t))
         (venv (expand-file-name "bin/python" dir))
         (code-reader-transport-user-venv-python venv)
         (code-reader-python-command "python3"))
    (unwind-protect
        (progn
          (make-directory (file-name-directory venv) t)
          (with-temp-file venv (insert "#!/bin/sh\n"))
          (set-file-modes venv #o755)
          (should (equal (code-reader-transport-python) venv)))
      (delete-directory dir t))))

(ert-deftest code-reader-test-python-keeps-a-python-the-reader-was-set-to ()
  (let* ((dir (make-temp-file "cr-venv-" t))
         (venv (expand-file-name "bin/python" dir))
         (code-reader-transport-user-venv-python venv)
         (code-reader-python-command "/usr/bin/python3"))
    (unwind-protect
        (progn
          (make-directory (file-name-directory venv) t)
          (with-temp-file venv (insert "#!/bin/sh\n"))
          (set-file-modes venv #o755)
          (should (equal (code-reader-transport-python) "/usr/bin/python3")))
      (delete-directory dir t))))

(ert-deftest code-reader-test-python-is-python3-without-a-user-venv ()
  (let ((code-reader-transport-user-venv-python "/nonexistent/code-reader-venv/bin/python")
        (code-reader-python-command "python3"))
    (should (equal (code-reader-transport-python) "python3"))))

(ert-deftest code-reader-test-question-status-shows-the-steps-taken ()
  (should (equal (code-reader-chat--progress-text
                  (list :elapsed_ms 42000 :steps (list :turns 3 :tool_calls 9)))
                 "asking Claude… 42s · 3 model turns · 9 reads and searches"))
  (should (equal (code-reader-chat--progress-text (list :elapsed_ms 5400))
                 "asking Claude… 5s")))

;;; Diagrams drawn by the Android app (code-reader-diagram-renderer 'app)

(defun code-reader-test--wait-for (done &optional seconds)
  "Run timers until DONE returns non-nil, or SECONDS (default 5) pass."
  (let ((deadline (+ (float-time) (or seconds 5))))
    (while (and (not (funcall done)) (< (float-time) deadline))
      (sit-for 0.05))
    (funcall done)))

(ert-deftest code-reader-test-diagram-renderer-auto-follows-the-system ()
  "Automatic chooses the app on Android and the Mermaid CLI elsewhere."
  (let ((code-reader-diagram-renderer 'auto))
    (let ((system-type 'android))
      (should (eq (code-reader-diagram--backend) 'app)))
    (let ((system-type 'gnu/linux))
      (should (eq (code-reader-diagram--backend) 'mmdc)))
    (let ((code-reader-diagram-renderer 'mmdc)
          (system-type 'android))
      (should (eq (code-reader-diagram--backend) 'mmdc)))))

(ert-deftest code-reader-test-diagram-image-type-follows-the-file-name ()
  "A PPM is shown as a PBM image, which Emacs reads without a library; other pictures as PNG."
  (should (eq (code-reader-diagram--image-type "/cache/render/abc.ppm") 'pbm))
  (should (eq (code-reader-diagram--image-type "/cache/render/abc.png") 'png)))

(ert-deftest code-reader-test-diagram-app-writes-a-request-and-returns-the-picture ()
  "The app renders from a request file, and the picture it writes is returned to the callback."
  (let* ((root (make-temp-file "code-reader-app" t))
         (code-reader-state-directory root)
         (code-reader-diagram-renderer 'app)
         (code-reader-diagram-scale 2)
         (source (expand-file-name "flow.mmd" root))
         (result nil))
    (unwind-protect
        (progn
          (with-temp-file source
            (insert "flowchart LR\n  A --> B\n"))
          (code-reader-diagram--render source 2 (lambda (picture error) (setq result (list picture error))))
          (let* ((key (code-reader-diagram--app-key source 2))
                 (request (expand-file-name (concat key ".req") (expand-file-name "render/requests" root))))
            (should (file-exists-p request))
            (should (equal (with-temp-buffer
                             (insert-file-contents request)
                             (buffer-string))
                           "2\nflowchart LR\n  A --> B\n"))
            (should-not result)
            ;; The app draws the picture under the same key.
            (let ((picture (expand-file-name (concat key ".ppm") (expand-file-name "render" root))))
              (with-temp-file picture (insert "P6\n1 1\n255\n"))
              (should (code-reader-test--wait-for (lambda () result)))
              (should (equal (car result) picture))
              (should-not (cadr result)))))
      (delete-directory root t))))

(ert-deftest code-reader-test-diagram-app-reports-the-app-error ()
  "An error the app leaves for a diagram is shown, with its text."
  (let* ((root (make-temp-file "code-reader-app" t))
         (code-reader-state-directory root)
         (code-reader-diagram-renderer 'app)
         (source (expand-file-name "bad.mmd" root))
         (result nil))
    (unwind-protect
        (progn
          (with-temp-file source (insert "not a diagram\n"))
          (code-reader-diagram--render source 2 (lambda (picture error) (setq result (list picture error))))
          (let* ((key (code-reader-diagram--app-key source 2))
                 (error-file (expand-file-name (concat key ".err") (expand-file-name "render" root))))
            (make-directory (file-name-directory error-file) t)
            (with-temp-file error-file (insert "Parse error on line 1\n"))
            (should (code-reader-test--wait-for (lambda () result)))
            (should-not (car result))
            (should (equal (cadr result) "Parse error on line 1"))))
      (delete-directory root t))))

(ert-deftest code-reader-test-diagram-app-gives-up-after-the-timeout ()
  "When the app never answers, the callback gets a timeout message instead of waiting forever."
  (let* ((root (make-temp-file "code-reader-app" t))
         (code-reader-state-directory root)
         (code-reader-diagram-renderer 'app)
         (code-reader-diagram--app-timeout 0.2)
         (source (expand-file-name "slow.mmd" root))
         (result nil))
    (unwind-protect
        (progn
          (with-temp-file source (insert "flowchart LR\n  A --> B\n"))
          (code-reader-diagram--render source 2 (lambda (picture error) (setq result (list picture error))))
          (should (code-reader-test--wait-for (lambda () result) 3))
          (should-not (car result))
          (should (string-match-p "did not draw" (cadr result))))
      (delete-directory root t))))

;;; Diagrams sent to a remote client (code-reader-diagram--remote-*)

(ert-deftest code-reader-test-remote-hooks-are-installed ()
  (should (eq w-emacs-remote-diagram-source-function #'code-reader-diagram--remote-source))
  (should (eq w-emacs-remote-diagram-render-function #'code-reader-diagram--remote-render)))

(ert-deftest code-reader-test-remote-source-is-the-mermaid-text-and-its-checksum ()
  (let* ((dir (make-temp-file "cr-remote-src" t))
         (source (expand-file-name "flow.mmd" dir))
         (text "graph TD\n  A-->B\n"))
    (unwind-protect
        (progn
          (with-temp-file source (insert text))
          (with-temp-buffer
            (code-reader-diagram-mode)
            (setq code-reader-diagram--source source)
            (let ((result (code-reader-diagram--remote-source (current-buffer))))
              (should (equal (plist-get result :name) "flow.mmd"))
              (should (equal (plist-get result :text) text))
              (should (equal (plist-get result :key) (secure-hash 'sha256 text))))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-remote-source-is-nil-outside-a-diagram ()
  (with-temp-buffer
    (setq code-reader-diagram--source "/nonexistent/flow.mmd")
    (should-not (code-reader-diagram--remote-source (current-buffer))))
  (with-temp-buffer
    (code-reader-diagram-mode)
    (setq code-reader-diagram--source "/nonexistent/flow.mmd")
    (should-not (code-reader-diagram--remote-source (current-buffer)))))

(ert-deftest code-reader-test-remote-render-caches-the-text-under-its-checksum ()
  (let* ((dir (make-temp-file "cr-remote-render" t))
         (code-reader-state-directory dir)
         (text "graph TD\n  A-->B\n")
         (key (secure-hash 'sha256 text))
         (drawn nil)
         (result nil))
    (unwind-protect
        (cl-letf (((symbol-function 'code-reader-diagram--render)
                   (lambda (source _scale callback)
                     (setq drawn source)
                     (funcall callback "/tmp/picture.ppm" nil))))
          (code-reader-diagram--remote-render
           text "flow.mmd" key
           (lambda (picture problem) (setq result (list picture problem))))
          (should (equal result '("/tmp/picture.ppm" nil)))
          (should (equal drawn (expand-file-name
                                (concat key ".mmd")
                                (expand-file-name "remote-diagrams" dir))))
          (should (equal (with-temp-buffer
                           (insert-file-contents-literally drawn)
                           (buffer-string))
                         text)))
      (delete-directory dir t))))

(ert-deftest code-reader-test-remote-render-refuses-text-that-does-not-match ()
  (let ((problem nil) (drawn nil))
    (cl-letf (((symbol-function 'code-reader-diagram--render)
               (lambda (&rest _) (setq drawn t))))
      (code-reader-diagram--remote-render
       "graph TD\n" "flow.mmd" (make-string 64 ?0)
       (lambda (_picture text) (setq problem text))))
    (should-not drawn)
    (should (string-match-p "checksum" problem))))

(ert-deftest code-reader-test-remote-render-reports-a-missing-renderer ()
  "A client with no renderer gets the reason as its problem, not a silent failure."
  (let* ((dir (make-temp-file "cr-remote-missing" t))
         (code-reader-state-directory dir)
         (text "graph TD\n  A-->B\n")
         (key (secure-hash 'sha256 (encode-coding-string text 'utf-8)))
         (picture :unset)
         (problem nil))
    (unwind-protect
        (cl-letf (((symbol-function 'code-reader-diagram--render)
                   (lambda (&rest _) (user-error "Code Reader: mmdc was not found"))))
          (code-reader-diagram--remote-render
           text "flow.mmd" key
           (lambda (pic text) (setq picture pic problem text))))
      (delete-directory dir t))
    (should-not picture)
    (should (string-match-p "mmdc was not found" problem))))

(ert-deftest code-reader-test-remote-loader-installs-the-hooks ()
  "Requiring `code-reader-remote' is enough for w_emacs_remote to offer diagrams."
  (require 'code-reader-remote)
  (should (eq w-emacs-remote-diagram-source-function #'code-reader-diagram--remote-source))
  (should (eq w-emacs-remote-diagram-render-function #'code-reader-diagram--remote-render)))

;;; Diff with the main branch (D in the diagram view)

(defun code-reader-test--git (dir &rest args)
  "Run git ARGS in DIR with a fixed identity.  Fail the test when git fails."
  (let ((process-environment
         (append '("GIT_AUTHOR_NAME=Test" "GIT_AUTHOR_EMAIL=test@example.invalid"
                   "GIT_COMMITTER_NAME=Test" "GIT_COMMITTER_EMAIL=test@example.invalid")
                 process-environment)))
    (should (eql 0 (apply #'call-process "git" nil nil nil "-C" dir
                          "-c" "commit.gpgsign=false" args)))))

(defun code-reader-test--commit-file (dir name text)
  "Write TEXT to NAME in DIR, and commit it."
  (with-temp-file (expand-file-name name dir) (insert text))
  (code-reader-test--git dir "add" name)
  (code-reader-test--git dir "commit" "-q" "-m" (concat "add " name)))

(defun code-reader-test--diff-marks (buffer)
  "Return the diff overlays of BUFFER."
  (with-current-buffer buffer
    (cl-remove-if-not (lambda (overlay) (overlay-get overlay 'code-reader-diff))
                      (overlays-in (point-min) (point-max)))))

(ert-deftest code-reader-test-diff-parse-reads-added-and-removed-lines ()
  "A zero-context diff gives the new lines added, and the removed lines above them."
  (let ((text (concat "diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n"
                      "@@ -4,0 +5,2 @@\n+a\n+b\n"
                      "@@ -10,2 +12,1 @@\n-old1\n-old2\n+new\n"
                      "@@ -20 +22,0 @@\n-gone\n"
                      "@@ -1,2 +0,0 @@\n-x\n-y\n")))
    (should (equal (code-reader-diff-parse text)
                   '((5 6 12) . ((12 "old1" "old2") (23 "gone") (1 "x" "y")))))))

(ert-deftest code-reader-test-diff-base-branch-is-the-remote-default-then-main-or-master ()
  "The main branch is the remote's default, else a local master, unless set by hand."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-base-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (let ((remote (expand-file-name "remote" dir))
              (clone (expand-file-name "clone" dir))
              (solo (expand-file-name "solo" dir)))
          (make-directory remote)
          (code-reader-test--git remote "init" "-q" "-b" "staging")
          (code-reader-test--commit-file remote "a.txt" "x\n")
          (code-reader-test--git dir "clone" "-q" remote clone)
          (should (equal (code-reader-diff-base-branch (file-name-as-directory clone)) "staging"))
          (let ((code-reader-diff-base "release"))
            (should (equal (code-reader-diff-base-branch (file-name-as-directory clone))
                           "release")))
          (make-directory solo)
          (code-reader-test--git solo "init" "-q" "-b" "master")
          (code-reader-test--commit-file solo "a.txt" "x\n")
          (should (equal (code-reader-diff-base-branch (file-name-as-directory solo)) "master")))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-toggle-marks-the-changes-and-unmarks-them ()
  "The toggle marks lines added and removed against main, and a second press unmarks them."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (let ((file (expand-file-name "a.txt" dir)))
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\ntwo\nthree\n")
          (code-reader-test--git dir "checkout" "-q" "-b" "feature")
          (with-temp-file file (insert "one\nTWO\nthree\nfour\n"))
          (let ((buffer (find-file-noselect file)))
            (unwind-protect
                (progn
                  (should (code-reader-diff-toggle buffer))
                  (let* ((marks (code-reader-test--diff-marks buffer))
                         (added (cl-remove-if-not
                                 (lambda (overlay) (eq (overlay-get overlay 'face) 'diff-added))
                                 marks))
                         (removed (cl-remove-if-not
                                   (lambda (overlay) (overlay-get overlay 'before-string))
                                   marks)))
                    (should (equal (with-current-buffer buffer
                                     (sort (mapcar (lambda (overlay)
                                                     (line-number-at-pos (overlay-start overlay)))
                                                   added)
                                           #'<))
                                   '(2 4)))
                    (should (= (length removed) 1))
                    (should (= (with-current-buffer buffer
                                 (line-number-at-pos (overlay-start (car removed))))
                               2))
                    (should (string-match-p "two" (overlay-get (car removed) 'before-string))))
                  (should-not (code-reader-diff-toggle buffer))
                  (should-not (code-reader-test--diff-marks buffer))
                  (should (equal (with-current-buffer buffer (buffer-string))
                                 "one\nTWO\nthree\nfour\n")))
              (kill-buffer buffer))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-section-kind-follows-the-lines-of-a-section ()
  "A section is added when one of its lines was added, and removed when lines were only removed in it.
A removal belongs to the section whose first line is the line below it."
  (should (eq (code-reader-diff-section-kind 1 5 '((3) . nil)) 'added))
  (should (eq (code-reader-diff-section-kind 1 5 '(nil . ((2 . ("x"))))) 'removed))
  (should-not (code-reader-diff-section-kind 1 5 '(nil . ((7 . ("x"))))))
  (should (eq (code-reader-diff-section-kind 1 5 '((9) . ((2 . ("x"))))) 'removed))
  (should (eq (code-reader-diff-section-kind 1 5 '((3) . ((3 . ("x"))))) 'added))
  (should-not (code-reader-diff-section-kind 1 5 '(nil . ((6 . ("x"))))))
  (should (eq (code-reader-diff-section-kind 6 8 '(nil . ((6 . ("x"))))) 'removed)))

(ert-deftest code-reader-test-changed-sections-are-coloured-while-the-marks-are-shown ()
  "Section headings with an added line are green while the source shows its diff marks.
Hiding the marks plain-colours them again, and a second colouring does not stack."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (let ((file (expand-file-name "a.txt" dir)))
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\ntwo\nthree\n")
          (code-reader-test--git dir "checkout" "-q" "-b" "feature")
          (with-temp-file file (insert "one\nTWO\nthree\nfour\n"))
          (let* ((source (find-file-noselect file))
                 (explanation (generate-new-buffer " *cr-explanation*"))
                 (view (code-reader-view--create :source-buffer source
                                                 :explanation-buffer explanation))
                 (marked (lambda ()
                           (with-current-buffer explanation
                             (sort (mapcar (lambda (overlay)
                                             (cons (line-number-at-pos (overlay-start overlay))
                                                   (overlay-get overlay 'face)))
                                           (cl-remove-if-not
                                            (lambda (overlay)
                                              (overlay-get overlay 'code-reader-diff-section))
                                            (overlays-in (point-min) (point-max))))
                                   (lambda (a b) (< (car a) (car b))))))))
            (unwind-protect
                (progn
                  ;; Changed lines 2 and 4 fall in the first two sections, not the third.
                  (with-current-buffer explanation
                    (insert "* Lines 1–2 · first\nbody\n* Lines 3–4 · second\nbody\n* Lines 5–6 · third\nbody\n"))
                  (should (code-reader-diff-toggle source))
                  (code-reader-ui-mark-changed-sections view)
                  (should (equal (funcall marked)
                                 '((1 . code-reader-diff-section-added)
                                   (3 . code-reader-diff-section-added))))
                  (code-reader-ui-mark-changed-sections view)
                  (should (= (length (funcall marked)) 2))
                  (should-not (code-reader-diff-toggle source))
                  (code-reader-ui-mark-changed-sections view)
                  (should-not (funcall marked)))
              (kill-buffer source)
              (kill-buffer explanation))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-redraw-colours-the-changed-sections-again ()
  "A redraw of the explanation colours its changed section again while the source shows its marks."
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (let ((explanation (code-reader-view-explanation-buffer view)))
      (with-current-buffer source
        (setq-local code-reader-diff--shown t
                    code-reader-diff--changes '((15) . nil)))
      (code-reader-ui-render view t)
      (let ((marked (with-current-buffer explanation
                      (mapcar (lambda (overlay)
                                (cons (buffer-substring-no-properties
                                       (overlay-start overlay) (overlay-end overlay))
                                      (overlay-get overlay 'face)))
                              (cl-remove-if-not (lambda (overlay)
                                                  (overlay-get overlay 'code-reader-diff-section))
                                                (overlays-in (point-min) (point-max)))))))
        ;; Only Setup (lines 11 to 30) holds the added line 15.
        (should (= (length marked) 1))
        (should (string-match-p "Lines 11–30" (car (car marked))))
        (should (eq (cdr (car marked)) 'code-reader-diff-section-added)))
      (with-current-buffer source
        (setq-local code-reader-diff--shown nil
                    code-reader-diff--changes nil))
      (code-reader-ui-render view t)
      (should-not (with-current-buffer explanation
                    (cl-remove-if-not (lambda (overlay)
                                        (overlay-get overlay 'code-reader-diff-section))
                                      (overlays-in (point-min) (point-max))))))))

(ert-deftest code-reader-test-diff-marks-nothing-for-an-unchanged-file ()
  "A file with no change against main gets no marks, and no error."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (progn
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\n")
          (code-reader-test--git dir "checkout" "-q" "-b" "feature")
          (let ((buffer (find-file-noselect (expand-file-name "a.txt" dir))))
            (unwind-protect
                (progn
                  (should-not (code-reader-diff-toggle buffer))
                  (should-not (code-reader-test--diff-marks buffer)))
              (kill-buffer buffer))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-toggle-leaves-untracked-and-unsaved-files-alone ()
  "A file that git does not track is not marked, and unsaved edits are refused."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (progn
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\n")
          (with-temp-file (expand-file-name "new.txt" dir) (insert "fresh\n"))
          (let ((untracked (find-file-noselect (expand-file-name "new.txt" dir)))
                (tracked (find-file-noselect (expand-file-name "a.txt" dir))))
            (unwind-protect
                (progn
                  (should-not (code-reader-diff-toggle untracked))
                  (should-not (code-reader-test--diff-marks untracked))
                  (with-current-buffer tracked (goto-char (point-max)) (insert "unsaved\n"))
                  (should-error (code-reader-diff-toggle tracked) :type 'user-error)
                  (should-not (code-reader-test--diff-marks tracked)))
              (with-current-buffer tracked (set-buffer-modified-p nil))
              (kill-buffer untracked)
              (kill-buffer tracked))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-toggle-refuses-a-buffer-that-is-behind-the-disk ()
  "A buffer whose file changed on disk is refused, since its lines would not match the marks."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (let ((file (expand-file-name "a.txt" dir)))
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\ntwo\nthree\n")
          (code-reader-test--git dir "checkout" "-q" "-b" "feature")
          (with-temp-file file (insert "one\nTWO\nthree\nfour\n"))
          (let ((buffer (find-file-noselect file)))
            (unwind-protect
                (progn
                  ;; Another checkout changes the file; the buffer keeps the text it had.
                  (with-temp-file file (insert "zero\none\nTWO\nthree\nfour\n"))
                  (set-file-times file (time-add (current-time) 2))
                  (should-error (code-reader-diff-toggle buffer) :type 'user-error)
                  (should-not (code-reader-test--diff-marks buffer))
                  ;; Once the buffer is reverted to the disk, the marks are drawn.
                  (with-current-buffer buffer (revert-buffer t t))
                  (should (code-reader-diff-toggle buffer))
                  (should (code-reader-test--diff-marks buffer)))
              (kill-buffer buffer))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-toggle-asks-for-the-base-when-there-is-no-main ()
  "With no origin, main or master, the toggle says which variable to set."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (progn
          (code-reader-test--git dir "init" "-q" "-b" "trunk")
          (code-reader-test--commit-file dir "a.txt" "one\n")
          (let ((buffer (find-file-noselect (expand-file-name "a.txt" dir))))
            (unwind-protect
                (should-error (code-reader-diff-toggle buffer) :type 'user-error)
              (kill-buffer buffer))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-key-is-bound-to-D-and-in-the-key-table ()
  "`, D' toggles the diff in the picture, and the key table lists it."
  (should (eq (lookup-key code-reader-diagram-leader-map "D") #'code-reader-diagram-toggle-diff))
  (should (cl-some (lambda (row)
                     (cl-some (lambda (cell) (and cell (equal (car cell) ", D")))
                              (list (car row) (cdr row))))
                   code-reader-diagram-guide-rows)))

(ert-deftest code-reader-test-diff-unchanged-lines-take-the-default-colour ()
  "With the marks on, unchanged lines use the theme's default colour, and changed lines keep theirs."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-plain-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (let ((file (expand-file-name "a.txt" dir)))
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\ntwo\nthree\n")
          (code-reader-test--git dir "checkout" "-q" "-b" "feature")
          (with-temp-file file (insert "one\nTWO\nthree\n"))
          (let ((buffer (find-file-noselect file)))
            (unwind-protect
                (cl-letf (((symbol-function 'face-foreground)
                           (lambda (face &rest _) (and (eq face 'default) "#ffffff"))))
                  (should (code-reader-diff-toggle buffer))
                  (with-current-buffer buffer
                    (goto-char (point-min))
                    (should (equal (get-char-property (point) 'face) '(:foreground "#ffffff")))
                    (forward-line 1)
                    (should (eq (get-char-property (point) 'face) 'diff-added))
                    (forward-line 1)
                    (should (equal (get-char-property (point) 'face) '(:foreground "#ffffff"))))
                  (should-not (code-reader-diff-toggle buffer))
                  (should-not (code-reader-test--diff-marks buffer)))
              (kill-buffer buffer))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-unchanged-lines-are-left-alone-without-a-default-colour ()
  "A theme with no real default colour gets no plain-text marks, but the changes are still marked."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-nocolour-" t)))
         (code-reader-diff-base nil))
    (unwind-protect
        (let ((file (expand-file-name "a.txt" dir)))
          (code-reader-test--git dir "init" "-q" "-b" "main")
          (code-reader-test--commit-file dir "a.txt" "one\ntwo\nthree\n")
          (code-reader-test--git dir "checkout" "-q" "-b" "feature")
          (with-temp-file file (insert "one\nTWO\nthree\n"))
          (let ((buffer (find-file-noselect file)))
            (unwind-protect
                (cl-letf (((symbol-function 'face-foreground) (lambda (&rest _) "unspecified-fg")))
                  (should (code-reader-diff-toggle buffer))
                  (let ((marks (code-reader-test--diff-marks buffer)))
                    (should-not (cl-some (lambda (overlay) (consp (overlay-get overlay 'face)))
                                         marks))
                    (should (cl-some (lambda (overlay) (eq (overlay-get overlay 'face) 'diff-added))
                                     marks))))
              (kill-buffer buffer))))
      (delete-directory dir t))))

(defun code-reader-test--changed-files (dir names)
  "Commit each of NAMES in DIR on main, then change each one on a feature branch."
  (code-reader-test--git dir "init" "-q" "-b" "main")
  (dolist (name names)
    (code-reader-test--commit-file dir name "one\ntwo\nthree\n"))
  (code-reader-test--git dir "checkout" "-q" "-b" "feature")
  (dolist (name names)
    (with-temp-file (expand-file-name name dir) (insert "one\nTWO\nthree\n"))))

(ert-deftest code-reader-test-diff-key-marks-the-explained-file-in-any-window ()
  "D in the picture marks the explained file, even when its window is right of the picture.
The explanation's own buffer gets no marks."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-" t)))
         (code-reader-diff-base nil)
         (windows (current-window-configuration))
         (code nil)
         (view nil)
         (picture nil))
    (unwind-protect
        (progn
          (code-reader-test--changed-files dir '("a.txt"))
          ;; Visit the file once it exists, so the buffer matches the disk.
          (setq code (find-file-noselect (expand-file-name "a.txt" dir)))
          (setq view (code-reader-session-view-for code)
                picture (code-reader-diagram--buffer view))
          (code-reader-ui-explanation-buffer view)
          (delete-other-windows)
          (set-window-buffer (selected-window) picture)
          (set-window-buffer (split-window-right) code)
          (with-current-buffer picture (code-reader-diagram-toggle-diff))
          (should (code-reader-test--diff-marks code))
          (should-not (code-reader-test--diff-marks (code-reader-view-explanation-buffer view))))
      (set-window-configuration windows)
      (when view (code-reader-session-dispose view))
      (when (buffer-live-p picture) (kill-buffer picture))
      (when (buffer-live-p code)
        (with-current-buffer code (set-buffer-modified-p nil))
        (kill-buffer code))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-key-follows-the-explanation-on-screen ()
  "After a jump, the explanation above the picture is the jumped file's, and D marks that file.
The picture's own file, which the explanation no longer shows, gets no marks."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-follow-" t)))
         (code-reader-diff-base nil)
         (windows (current-window-configuration))
         (a nil) (b nil) (picture-view nil) (shown-view nil) (picture nil))
    (unwind-protect
        (progn
          (code-reader-test--changed-files dir '("a.txt" "b.txt"))
          (setq a (find-file-noselect (expand-file-name "a.txt" dir))
                b (find-file-noselect (expand-file-name "b.txt" dir))
                picture-view (code-reader-session-view-for a)
                shown-view (code-reader-session-view-for b)
                picture (code-reader-diagram--buffer picture-view))
          (code-reader-ui-explanation-buffer shown-view)
          (delete-other-windows)
          (set-window-buffer (selected-window) (code-reader-view-explanation-buffer shown-view))
          (let ((below (split-window-below)))
            (set-window-buffer below picture)
            (select-window below)
            (with-current-buffer picture (code-reader-diagram-toggle-diff)))
          (should (code-reader-test--diff-marks b))
          (should-not (code-reader-test--diff-marks a)))
      (set-window-configuration windows)
      (when shown-view (code-reader-session-dispose shown-view))
      (when picture-view (code-reader-session-dispose picture-view))
      (when (buffer-live-p picture) (kill-buffer picture))
      (dolist (buffer (list a b))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory dir t))))

(defun code-reader-test--typed-number-jump (picture number file line)
  "Type NUMBER in PICTURE and press RET, with one link numbered NUMBER that opens FILE at LINE."
  (with-current-buffer picture
    (setq-local code-reader-diagram--links (list (list :number number :file file :line line)))
    (setq-local code-reader-diagram--typed (number-to-string number))
    (code-reader-diagram-open-typed)))

(ert-deftest code-reader-test-diff-key-marks-the-file-last-opened-by-number ()
  "With no explanation on screen, D marks the file that a typed number opened, not the picture's file."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-number-" t)))
         (code-reader-diff-base nil)
         (windows (current-window-configuration))
         (a nil) (b nil) (picture-view nil) (picture nil))
    (unwind-protect
        (progn
          (code-reader-test--changed-files dir '("a.txt" "b.txt"))
          (setq a (find-file-noselect (expand-file-name "a.txt" dir))
                b (find-file-noselect (expand-file-name "b.txt" dir))
                picture-view (code-reader-session-view-for a)
                picture (code-reader-diagram--buffer picture-view))
          (delete-other-windows)
          (set-window-buffer (selected-window) a)
          (let ((right (split-window-right)))
            (set-window-buffer right picture)
            (select-window right))
          (code-reader-test--typed-number-jump picture 2 "b.txt" 2)
          (should (get-buffer-window b))
          (with-current-buffer picture (code-reader-diagram-toggle-diff))
          (should (code-reader-test--diff-marks b))
          (should-not (code-reader-test--diff-marks a)))
      (set-window-configuration windows)
      (when picture-view (code-reader-session-dispose picture-view))
      (when (buffer-live-p picture) (kill-buffer picture))
      (dolist (buffer (list a b))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-key-shows-the-marked-file-when-no-window-has-it ()
  "D shows the file it marks when no window shows it, as a jump does."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-diff-hidden-" t)))
         (code-reader-diff-base nil)
         (windows (current-window-configuration))
         (scratch (generate-new-buffer "cr-diff-scratch"))
         (a nil) (b nil) (picture-view nil) (picture nil))
    (unwind-protect
        (progn
          (code-reader-test--changed-files dir '("a.txt" "b.txt"))
          (setq a (find-file-noselect (expand-file-name "a.txt" dir))
                b (find-file-noselect (expand-file-name "b.txt" dir))
                picture-view (code-reader-session-view-for a)
                picture (code-reader-diagram--buffer picture-view))
          (delete-other-windows)
          (set-window-buffer (selected-window) a)
          (let ((right (split-window-right)))
            (set-window-buffer right picture)
            (select-window right))
          (code-reader-test--typed-number-jump picture 2 "b.txt" 2)
          ;; The window that showed the jumped file now shows something else.
          (set-window-buffer (get-buffer-window b) scratch)
          (should-not (get-buffer-window b))
          (with-current-buffer picture (code-reader-diagram-toggle-diff))
          (should (code-reader-test--diff-marks b))
          (should (get-buffer-window b))
          (should-not (code-reader-test--diff-marks a)))
      (set-window-configuration windows)
      (when picture-view (code-reader-session-dispose picture-view))
      (when (buffer-live-p picture) (kill-buffer picture))
      (when (buffer-live-p scratch) (kill-buffer scratch))
      (dolist (buffer (list a b))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory dir t))))

(ert-deftest code-reader-test-diff-key-refuses-when-the-explained-file-is-not-open ()
  "D says so when the explained file has no open buffer.  A window to the left is not used."
  (let ((windows (current-window-configuration))
        (scratch (generate-new-buffer "cr-diff-scratch"))
        (picture (code-reader-diagram--buffer
                  (code-reader-view--create :file "/nonexistent/sample.el"))))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) scratch)
          (set-window-buffer (split-window-right) picture)
          (should-error (with-current-buffer picture (code-reader-diagram-toggle-diff))
                        :type 'user-error))
      (set-window-configuration windows)
      (kill-buffer picture)
      (kill-buffer scratch))))

(ert-deftest code-reader-test-diff-is-after-the-comma-in-motion-state ()
  "Under evil, the comma opens the picture's keys in motion state, and D is not bound on its own."
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (let* ((view (code-reader-view--create :file "/nonexistent/sample.el"))
         (diagram (code-reader-diagram--buffer view)))
    (unwind-protect
        (with-current-buffer diagram
          (evil-local-mode 1)
          (evil-motion-state)
          (should (eq (key-binding ",") #'code-reader-diagram-leader))
          (should-not (eq (key-binding "D") #'code-reader-diagram-toggle-diff)))
      (kill-buffer diagram))))

;;; Export and import: o and i in the picture, the messages, and the KEY_PARTS header

(defun code-reader-test--run-cache-command (command &rest args)
  "Call COMMAND in a picture of a view of /nonexistent/project/, with its prompts answered.
ARGS is a plist: :path is what read-file-name returns, and :yes what y-or-n-p
returns (t by default).  Return (SENT PROMPTS): the request plists that were sent,
and the arguments of each read-file-name call, the last one first."
  (let* ((view (code-reader-view--create :file "/nonexistent/project/lisp/sample.el"
                                         :project-root "/nonexistent/project/"))
         (diagram (code-reader-diagram--buffer view))
         (path (plist-get args :path))
         (yes (if (plist-member args :yes) (plist-get args :yes) t))
         (sent nil)
         (prompts nil))
    (unwind-protect
        (with-current-buffer diagram
          (cl-letf (((symbol-function 'code-reader-commands--send-when-connected)
                     (lambda (object) (push object sent)))
                    ((symbol-function 'read-file-name)
                     (lambda (&rest prompt-args) (push prompt-args prompts) path))
                    ((symbol-function 'y-or-n-p) (lambda (_prompt) yes)))
            (funcall command)))
      (kill-buffer diagram))
    (list (nreverse sent) prompts)))

(ert-deftest code-reader-test-picture-o-and-i-are-bound-to-export-and-import ()
  "In the picture, `, o' exports the saved explanations and `, i' imports them."
  (should (eq (lookup-key code-reader-diagram-leader-map "o") #'code-reader-export-cache))
  (should (eq (lookup-key code-reader-diagram-leader-map "i") #'code-reader-import-cache)))

(ert-deftest code-reader-test-picture-o-and-i-are-after-the-comma-in-motion-state ()
  "Under evil, the comma opens the picture's keys in motion state, and o and i are not bound on their own."
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (let* ((view (code-reader-view--create :file "/nonexistent/sample.el"))
         (diagram (code-reader-diagram--buffer view)))
    (unwind-protect
        (with-current-buffer diagram
          (evil-local-mode 1)
          (evil-motion-state)
          (should (eq (key-binding ",") #'code-reader-diagram-leader))
          (should-not (eq (key-binding "o") #'code-reader-export-cache))
          (should-not (eq (key-binding "i") #'code-reader-import-cache)))
      (kill-buffer diagram))))

(ert-deftest code-reader-test-picture-key-table-lists-export-and-import ()
  "The key table under the picture shows o and i with what they do."
  (let ((table (mapconcat #'identity (code-reader-diagram--key-lines) "\n")))
    (should (string-match-p "export saved explanations" table))
    (should (string-match-p "import explanations" table))))

(ert-deftest code-reader-test-explanation-o-and-i-are-bound-to-export-and-import ()
  "In the explanation pane, `, o' exports the saved explanations and `, i' imports them."
  (should (eq (lookup-key code-reader-explanation-leader-map "o") #'code-reader-export-cache))
  (should (eq (lookup-key code-reader-explanation-leader-map "i") #'code-reader-import-cache)))

(ert-deftest code-reader-test-explanation-o-and-i-are-after-the-comma-in-motion-state ()
  "Under evil, the comma opens the explanation's keys in motion state, and o and i are not bound on their own."
  (skip-unless (locate-library "evil"))
  (require 'evil)
  (code-reader-test--with-panes 200 code-reader-test--window-sections
    (with-current-buffer (code-reader-view-explanation-buffer view)
      (evil-local-mode 1)
      (evil-motion-state)
      (should (eq (key-binding ",") #'code-reader-guide-leader))
      (should-not (eq (key-binding "o") #'code-reader-export-cache))
      (should-not (eq (key-binding "i") #'code-reader-import-cache)))))

(ert-deftest code-reader-test-explanation-export-uses-the-panes-project ()
  "Export from the explanation pane sends the project of the view that owns the pane."
  (let ((dir (file-name-as-directory (make-temp-file "cr-export-" t)))
        (sent nil))
    (unwind-protect
        (code-reader-test--with-panes 200 code-reader-test--window-sections
          (with-current-buffer (code-reader-view-explanation-buffer view)
            (cl-letf (((symbol-function 'code-reader-commands--send-when-connected)
                       (lambda (object) (push object sent)))
                      ((symbol-function 'read-file-name)
                       (lambda (&rest _) (expand-file-name "saved.zip" dir))))
              (code-reader-export-cache)))
          (should (equal sent
                         (list (list :type "export_cache"
                                     :project_root (directory-file-name
                                                    (code-reader-view-project-root view))
                                     :path (expand-file-name "saved.zip" dir))))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-export-sends-the-project-and-the-zip-path ()
  "Export sends the picture's project root and the chosen file, adding .zip when it is missing."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-export-" t)))
         (result (code-reader-test--run-cache-command #'code-reader-export-cache
                                                      :path (expand-file-name "saved" dir))))
    (unwind-protect
        (progn
          (should (equal (car result)
                         (list (list :type "export_cache" :project_root "/nonexistent/project"
                                     :path (expand-file-name "saved.zip" dir)))))
          (should (equal (nth 2 (car (nth 1 result)))
                         (expand-file-name "project_explanations.zip" "~"))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-export-to-a-folder-uses-the-default-file-name ()
  "A folder chosen for export, with or without its trailing slash, gets the default file name."
  (let ((dir (file-name-as-directory (make-temp-file "cr-export-" t))))
    (unwind-protect
        (dolist (chosen (list dir (directory-file-name dir)))
          (should (equal (car (code-reader-test--run-cache-command #'code-reader-export-cache
                                                                   :path chosen))
                         (list (list :type "export_cache" :project_root "/nonexistent/project"
                                     :path (expand-file-name "project_explanations.zip" dir))))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-export-to-a-missing-folder-is-refused ()
  "A file in a folder that does not exist is refused before anything is sent."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-export-" t)))
         (missing (expand-file-name "no-such-folder/" dir)))
    (unwind-protect
        (should-error (code-reader-test--run-cache-command #'code-reader-export-cache
                                                           :path (expand-file-name "saved" missing))
                      :type 'user-error)
      (delete-directory dir t))))

(ert-deftest code-reader-test-export-asks-before-replacing-a-file ()
  "An existing zip is replaced only when the reader says yes; a no sends nothing."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-export-" t)))
         (path (expand-file-name "saved.zip" dir)))
    (unwind-protect
        (progn
          (with-temp-file path (insert "old"))
          (should-not (car (code-reader-test--run-cache-command #'code-reader-export-cache
                                                                :path path :yes nil)))
          (should (equal (car (code-reader-test--run-cache-command #'code-reader-export-cache
                                                                   :path path :yes t))
                         (list (list :type "export_cache" :project_root "/nonexistent/project"
                                     :path path)))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-import-needs-an-existing-file-and-asks-first ()
  "Import reads an existing file, and sends it only when the reader says yes."
  (let* ((dir (file-name-as-directory (make-temp-file "cr-import-" t)))
         (path (expand-file-name "saved.zip" dir)))
    (unwind-protect
        (progn
          (with-temp-file path (insert "zip"))
          (let ((result (code-reader-test--run-cache-command #'code-reader-import-cache :path path)))
            (should (equal (car result)
                           (list (list :type "import_cache" :project_root "/nonexistent/project"
                                       :path path))))
            (should (eq (nth 3 (car (nth 1 result))) t)))
          (should-not (car (code-reader-test--run-cache-command #'code-reader-import-cache
                                                                :path path :yes nil))))
      (delete-directory dir t))))

(ert-deftest code-reader-test-export-result-says-where-the-zip-went ()
  "A written export reports its counts and the file."
  (should (equal (code-reader-session--cache-exported-text
                  (list :type "cache_exported" :project_root "/p" :path "/tmp/x.zip"
                        :explanations 3 :diagrams 2 :written t))
                 "Code Reader: exported 3 explanations and 2 diagrams to /tmp/x.zip")))

(ert-deftest code-reader-test-export-result-says-when-nothing-was-saved ()
  "An export with nothing in it says so, and names no file."
  (should (string-match-p
           "nothing was exported"
           (code-reader-session--cache-exported-text
            (list :type "cache_exported" :project_root "/p" :path "/tmp/x.zip"
                  :explanations 0 :diagrams 0 :written :false)))))

(ert-deftest code-reader-test-import-result-gives-counts-and-says-to-reopen ()
  "An import reports what it added, what was already there, what was skipped, and to reopen a file."
  (should (equal (code-reader-session--cache-imported-text
                  (list :type "cache_imported" :project_root "/p" :path "/tmp/x.zip"
                        :explanations 4 :present 1 :skipped 0 :keys_rebuilt 2 :keys_kept 2
                        :diagrams 6 :answers 1 :warnings nil))
                 "Code Reader: imported 4 explanations and 6 diagrams (1 already here, 0 skipped); reopen a file to see its explanation")))

(ert-deftest code-reader-test-import-result-shows-the-first-warning ()
  "A warning count and the first warning are added to the import report."
  (should (string-suffix-p
           "; 2 warning(s), first: one"
           (code-reader-session--cache-imported-text
            (list :type "cache_imported" :project_root "/p" :path "/tmp/x.zip"
                  :explanations 1 :present 0 :skipped 1 :keys_rebuilt 0 :keys_kept 1
                  :diagrams 0 :answers 0 :warnings '("one" "two"))))))

(ert-deftest code-reader-test-cache-events-reach-their-handlers ()
  "The engine's export and import replies are dispatched to their handlers."
  (let ((seen nil))
    (cl-letf (((symbol-function 'code-reader-session--on-cache-exported)
               (lambda (event) (push (cons 'exported (plist-get event :path)) seen)))
              ((symbol-function 'code-reader-session--on-cache-imported)
               (lambda (event) (push (cons 'imported (plist-get event :present)) seen))))
      (code-reader-session--dispatch (list :type "cache_exported" :path "/tmp/x.zip"))
      (code-reader-session--dispatch (list :type "cache_imported" :present 2)))
    (should (equal (reverse seen) '((exported . "/tmp/x.zip") (imported . 2))))))

(ert-deftest code-reader-test-key-parts-line-is-kept-but-not-shown ()
  "The #+KEY_PARTS: header line stays in the explanation text, but is invisible in the pane."
  (let* ((view (code-reader-view--create
                :file "/nonexistent/sample.el"
                :document (concat "#+TITLE: sample.el\n#+KEY: abc\n"
                                  "#+KEY_PARTS: {\"task\":\"explain_file\"}\n\n"
                                  "* Summary\n  :PROPERTIES:\n  :KIND: summary\n  :END:\n  Text.\n")))
         (buffer (code-reader-ui-explanation-buffer view)))
    (unwind-protect
        (with-current-buffer buffer
          (let ((inhibit-read-only t))
            (erase-buffer)
            (code-reader-ui--insert-body view))
          (should (string-match-p "^#\\+KEY_PARTS: {" (buffer-string)))
          (goto-char (point-min))
          (re-search-forward "^#\\+KEY_PARTS:" nil t)
          (let ((line (match-beginning 0)))
            (should (invisible-p line))
            (should (eq (get-char-property line 'invisible) 'code-reader-key-parts)))
          (goto-char (point-min))
          (re-search-forward "^#\\+KEY:" nil t)
          (should-not (invisible-p (match-beginning 0)))
          (goto-char (point-min))
          (re-search-forward "^\\* Summary" nil t)
          (should-not (invisible-p (match-beginning 0))))
      (kill-buffer buffer))))

(ert-deftest code-reader-test-open-file-switches-a-fundamental-buffer-to-its-mode ()
  "A file already open in fundamental-mode gets its own mode when Code Reader opens it.
Emacs keeps the mode of a buffer that already exists, so the buffer is switched in
place and its text is kept."
  (let* ((dir (make-temp-file "code-reader-open-" t))
         (file (expand-file-name "sample.el" dir))
         (buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert "(defun sample () 1)\n"))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer (fundamental-mode))
          (should (eq buffer (code-reader-ui-open-file file)))
          (with-current-buffer buffer
            (should (eq major-mode 'emacs-lisp-mode))
            (should (equal (buffer-string) "(defun sample () 1)\n"))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory dir t))))

(ert-deftest code-reader-test-open-file-leaves-a-buffer-in-another-mode-alone ()
  "A file already open in a mode other than fundamental-mode keeps that mode."
  (let* ((dir (make-temp-file "code-reader-open-" t))
         (file (expand-file-name "sample.el" dir))
         (buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert "(defun sample () 1)\n"))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer (text-mode))
          (code-reader-ui-open-file file)
          (with-current-buffer buffer
            (should (eq major-mode 'text-mode))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory dir t))))

(provide 'code-reader-test)
;;; code-reader-test.el ends here
