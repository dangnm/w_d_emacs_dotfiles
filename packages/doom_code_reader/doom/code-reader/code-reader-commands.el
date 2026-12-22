;;; code-reader-commands.el --- Interactive commands for Code Reader -*- lexical-binding: t; -*-

;;; Commentary:

;; The interactive commands.  Autoloads for them are declared in code-reader.el,
;; so that loading the feature the first time pulls in the whole package.
;; Key bindings are left to the user's configuration.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'code-reader-transport)
(require 'code-reader-session)
(require 'code-reader-ui)
(require 'code-reader-chat)
(require 'code-reader-sync)
(require 'code-reader-cache)
(require 'code-reader-diagram)

;; Customization variables are defined in code-reader.el.
(defvar code-reader-python-command)
(defvar code-reader-explain-language)

(defconst code-reader-commands-function-max-lines 400
  "Functions longer than this are not explained whole.")

(defconst code-reader-commands-window-radius 30
  "Lines before and after point used when no suitable function is found.")

;;; Helpers

(defun code-reader-commands--show (view)
  "Make sure VIEW's two panes are visible and the scroll sync is installed.
A picture pane that shows another explanation then shows VIEW's first diagram."
  (code-reader-sync-setup)
  (code-reader-ui-open view)
  (code-reader-commands--install-pane-hooks view)
  (code-reader-diagram-follow view))

(defun code-reader-commands--install-pane-hooks (view)
  "Run the cursor sync and the key guide after each command, in VIEW's two panes.
The hooks are buffer-local, not global: a buffer whose local `post-command-hook'
does not include `t' never runs the global value, so a global hook can be
skipped in the source buffer, which is where point moves."
  (dolist (buffer (list (code-reader-view-source-buffer view)
                        (code-reader-view-explanation-buffer view)))
    (with-current-buffer buffer
      (add-hook 'post-command-hook #'code-reader-sync--post-command nil t)
      ;; Each function checks which pane it runs in, so both panes get both.
      (add-hook 'post-command-hook #'code-reader-sync--explanation-post-command nil t)
      (add-hook 'post-command-hook #'code-reader-guide--post-command nil t)))
  ;; The bottom panel shows the key table or the question box.  Selecting the panel
  ;; runs its hook in whichever of the two buffers the panel showed, so both need it.
  (dolist (buffer (list (code-reader-chat--ensure-buffer view) (code-reader-guide--buffer)))
    (with-current-buffer buffer
      (add-hook 'post-command-hook #'code-reader-guide--post-command nil t))))

(defun code-reader-commands--existing-view ()
  "Return the view for the current buffer, which must already exist."
  (or (code-reader-session-view-of (current-buffer))
      (user-error "Code Reader: no explanation here; run code-reader-open first")))

(defun code-reader-commands--view-here ()
  "Return the view for the current buffer, creating one for a file buffer."
  (or (code-reader-session-view-of (current-buffer))
      (if buffer-file-name
          (code-reader-session-view-for (current-buffer))
        (user-error "Code Reader: this buffer is not visiting a file"))))

(defun code-reader-commands--check-environment ()
  "Signal a readable user error when the Python command is missing, or the claude
command is missing for a model that the Claude CLI answers."
  (unless (executable-find (code-reader-transport-python))
    (user-error "Code Reader: cannot find %s; set `code-reader-python-command'"
                (code-reader-transport-python)))
  (unless (code-reader-transport-api-model-p (code-reader-effective-model))
    (let ((claude (code-reader-transport-claude-bin)))
      (unless (or (file-executable-p claude) (executable-find claude))
        (user-error "Code Reader: cannot find the claude CLI; %s"
                    "set `code-reader-claude-command'")))))

(defun code-reader-commands--send-when-connected (object)
  "Send OBJECT to the engine, connecting first when needed."
  (code-reader-transport-connect
   (lambda (error-message)
     (if error-message
         (message "Code Reader: %s" error-message)
       (condition-case err
           (code-reader--send object)
         (error (message "Code Reader: %s" (error-message-string err))))))))

(defun code-reader-commands--explain (task start-line end-line note)
  "Request an explanation of TASK for START-LINE..END-LINE in this file buffer.
NOTE, when non-nil, is shown in the header.  The request uses point.
A saved whole-file explanation is shown from its file, then brought up to date
with the changed files store, which the engine does.  The engine explains a new
file (g), and answers questions."
  (unless buffer-file-name
    (user-error "Code Reader: this buffer is not visiting a file"))
  (let* ((view (code-reader-session-view-for (current-buffer)))
         (saved (and (equal task "explain_file") (code-reader-cache-find view))))
    (unless saved
      (code-reader-commands--check-environment))
    (code-reader-commands--show view)
    (if saved
        (progn
          (code-reader-session-show-cached view (code-reader-cache-event saved))
          (code-reader-session-sync-changed view))
      (code-reader-session-explain view task start-line end-line (point)
                                   :note note))))

(defun code-reader-commands--defun-lines ()
  "Return (START-LINE . END-LINE) of the function containing point, or nil.
Uses `beginning-of-defun' and `end-of-defun' inside `save-excursion'.
Moving to the end of the line first makes point count as inside its own
defun, even on the opening line, where `beginning-of-defun' would otherwise
go to the previous defun."
  (save-excursion
    (let ((origin (point)))
      (condition-case nil
          (progn
            (end-of-line)
            (when (beginning-of-defun)
              (let ((beg (point)))
                (end-of-defun)
                (when (and (bolp) (> (point) beg))
                  (backward-char))
                (let ((end (point)))
                  (when (and (<= beg origin) (<= origin end))
                    (cons (line-number-at-pos beg t)
                          (line-number-at-pos end t)))))))
        (error nil)))))

;;; Public commands

;;;###autoload
(defun code-reader-open ()
  "Open the two-pane Code Reader view for the current file.
The first time a file is opened, its whole content is explained.  Later opens
keep the explanation already on screen, and bring its Changed files list up to
date with the store; press `, g' to regenerate the explanation."
  (interactive)
  (let ((view (code-reader-commands--view-here)))
    (code-reader-commands--show view)
    (cond ((memq (code-reader-view-status view) '(queued running)) nil)
          ((code-reader-view-task view) (code-reader-session-sync-changed view))
          (t (code-reader-explain-file)))))

;;; Showing the explanation and its diagram again (SPC c r r, SPC c r d)

(defun code-reader-commands--current-view ()
  "Return the view of the reader buffer that is current, or nil.
A source or explanation buffer has its own view.  A picture has the view of the
explanation beside it, or its own view."
  (or (code-reader-session-view-of (current-buffer))
      (and (derived-mode-p 'code-reader-diagram-mode)
           (code-reader-diagram--explained-view))))

(defun code-reader-commands--newest-view ()
  "Return the newest view whose explanation buffer is live, or nil."
  (cl-find-if (lambda (view)
                (buffer-live-p (code-reader-view-explanation-buffer view)))
              code-reader-session--views))

(defun code-reader-commands--explanation-window (view)
  "Return VIEW's explanation window, opening the two panes first when it is hidden."
  (or (code-reader-ui-explanation-window view)
      (progn
        (code-reader-commands--show view)
        (code-reader-ui-explanation-window view))))

(defun code-reader-commands--return-from (window)
  "Return the place that `, q' goes back to: the explanation shown in WINDOW, and its point and start."
  (list (window-buffer window) (window-point window) (window-start window)))

(defun code-reader-commands--reopen (view)
  "Show VIEW's explanation again, in its own buffer, and move the cursor into it.
Claude is not asked again.  The Changed files list is brought up to date from the
store, as `code-reader-open' does for an explanation on screen.  A file with no
explanation yet is explained, as `code-reader-open' does."
  (let ((source (code-reader-view-source-buffer view)))
    (if (buffer-live-p source)
        (with-current-buffer source (code-reader-open))
      (code-reader-commands--show view)
      (when (code-reader-view-task view)
        (code-reader-session-sync-changed view))))
  (select-window (code-reader-commands--explanation-window view)))

;;;###autoload
(defun code-reader-show-explanation ()
  "Show the explanation again in its own buffer, and move the cursor there (SPC c r r).
Works from the source file, the explanation, or a picture.  The explanation is
reloaded, not written again: Claude is not asked, and its Changed files list is
brought up to date from the store.  A file with no explanation yet is explained."
  (interactive)
  (let ((view (or (code-reader-commands--current-view)
                  (and buffer-file-name (code-reader-session-view-for (current-buffer)))
                  (code-reader-commands--newest-view)
                  (user-error "Code Reader: there is no explanation yet; open a source file first"))))
    (code-reader-commands--reopen view)))

(defun code-reader-commands--draw-picture (picture window return)
  "Draw PICTURE's diagram again, from its file, in WINDOW, and move the cursor there.
PICTURE is a diagram buffer.  RETURN is what `, q' goes back to; nil keeps the one the
picture has, which is where the explanation was before the picture.  The zoom of
the picture is kept."
  (pcase-let ((`(,view ,title ,source ,kept-return)
               (with-current-buffer picture
                 (list code-reader-diagram--view code-reader-diagram--title
                       code-reader-diagram--source code-reader-diagram--return))))
    (unless (and view source)
      (user-error "Code Reader: that picture has no diagram to draw"))
    (message "Code Reader: rendering %s..." (file-name-nondirectory source))
    (code-reader-diagram--render-into view title source (or return kept-return) window t)))

(defun code-reader-commands--show-first-diagram (view)
  "Go to VIEW's explanation, and draw the first diagram of its Changed files list.
The cursor goes to the link in the explanation, and then to the picture."
  (let* ((explanation (code-reader-view-explanation-buffer view))
         (link (and (buffer-live-p explanation)
                    (with-current-buffer explanation
                      (code-reader-diagram--first-changed-link)))))
    (unless link
      (user-error (if (buffer-live-p explanation)
                      "Code Reader: the Changed files list has no diagram"
                    "Code Reader: there is no explanation yet")))
    (pcase-let ((`(,file ,title ,position) link))
      (let* ((source (code-reader-diagram--source-file view file))
             (window (code-reader-commands--explanation-window view)))
        (with-current-buffer explanation
          (goto-char position)
          (org-reveal))
        (set-window-point window position)
        (message "Code Reader: rendering %s..." file)
        (code-reader-diagram--render-into view title source
                                          (code-reader-commands--return-from window)
                                          (or (code-reader-diagram--window view) window))))))

;;;###autoload
(defun code-reader-show-diagram ()
  "Show the diagram of this explanation, and move the cursor to it (SPC c r d).
In a picture, the same diagram is drawn again from its file.  Elsewhere, the
picture of the explanation is drawn again when one exists.  When none exists, the
explanation is shown and its first diagram, under the Changed files list, is drawn."
  (interactive)
  (if (derived-mode-p 'code-reader-diagram-mode)
      (code-reader-commands--draw-picture (current-buffer) (selected-window) nil)
    (let* ((view (or (code-reader-commands--current-view)
                     (and (not buffer-file-name) (code-reader-commands--newest-view))
                     (user-error (if buffer-file-name
                                     "Code Reader: this file has no explanation yet; press SPC c r r"
                                   "Code Reader: there is no explanation yet"))))
           (picture (code-reader-diagram--existing-buffer view)))
      (cond ((not (and picture (buffer-local-value 'code-reader-diagram--source picture)))
             (code-reader-commands--show-first-diagram view))
            ((code-reader-diagram--window view)
             (code-reader-commands--draw-picture picture (code-reader-diagram--window view) nil))
            (t
             (let ((window (code-reader-commands--explanation-window view)))
               (code-reader-commands--draw-picture
                picture window (code-reader-commands--return-from window))))))))

;;;###autoload
(defun code-reader-explain-file ()
  "Explain the whole current file with Claude, in the explanation pane.
The explanation covers every line, so scroll the source to find the part you
need.  A saved explanation of the file is shown without starting the engine; press
`, g' to explain the file again."
  (interactive)
  (let ((lines (code-reader-session-whole-file-lines (current-buffer))))
    (code-reader-commands--explain "explain_file" (car lines) (cdr lines) nil)))

;;;###autoload
(defun code-reader-explain-block ()
  "Explain the active region with Claude.
The region is taken by lines.  When it ends at column 0, that line is left out."
  (interactive)
  (unless (use-region-p)
    (user-error "Code Reader: select a region first"))
  (let* ((beg (region-beginning))
         (end (region-end))
         (start-line (line-number-at-pos beg t))
         (end-line (line-number-at-pos end t)))
    (when (and (> end-line start-line)
               (save-excursion (goto-char end) (bolp)))
      (setq end-line (1- end-line)))
    (code-reader-commands--explain "explain_block" start-line end-line nil)))

;;;###autoload
(defun code-reader-explain-function ()
  "Explain the function around point with Claude.
When point is not inside a function of at most
`code-reader-commands-function-max-lines' lines, explain the window of
`code-reader-commands-window-radius' lines before and after point instead, and
say so in the header."
  (interactive)
  (let* ((bounds (code-reader-commands--defun-lines))
         (length (and bounds (1+ (- (cdr bounds) (car bounds))))))
    (if (and length (<= length code-reader-commands-function-max-lines))
        (code-reader-commands--explain "explain_function"
                                       (car bounds) (cdr bounds) nil)
      (let* ((line (line-number-at-pos nil t))
             (total (line-number-at-pos (point-max) t))
             (start (max 1 (- line code-reader-commands-window-radius)))
             (end (min total (+ line code-reader-commands-window-radius))))
        (code-reader-commands--explain
         "explain_function" start end
         (format "no enclosing function of %d lines or fewer; explaining %d–%d"
                 code-reader-commands-function-max-lines start end))))))

(defun code-reader-cancel ()
  "Cancel the explanation request running for this view."
  (interactive)
  (unless (code-reader-session-cancel (code-reader-commands--existing-view))
    (message "Code Reader: nothing is running")))

(defun code-reader-commands--refresh-prompt (view)
  "Return the yes-or-no question that asks before VIEW's explanation is replaced."
  (let ((path (code-reader-view-cache-path view)))
    (format "Regenerate the explanation of %s? %s is replaced, and Claude is asked again. "
            (file-name-nondirectory (code-reader-view-file view))
            (if path (format "The saved file %s" path) "The explanation"))))

(defun code-reader-refresh ()
  "Explain this view's file again, bypassing the saved explanation and the engine cache.
The saved file is replaced, so this asks first.  Questions asked about lines that
the file still has are kept."
  (interactive)
  (let ((view (code-reader-commands--existing-view)))
    (unless (code-reader-view-task view)
      (user-error "Code Reader: nothing to refresh yet"))
    (if (y-or-n-p (code-reader-commands--refresh-prompt view))
        (code-reader-session-refresh view)
      (message "Code Reader: explanation kept"))))

(defun code-reader-refresh-section ()
  "Explain the highlighted section again, and leave the rest of the explanation as it is."
  (interactive)
  (code-reader-session-refresh-section (code-reader-commands--existing-view)))

(defun code-reader-collapse-all ()
  "Collapse every section of the explanation in this pane, so that only the headings show.
Nothing is saved, and the source is not changed.  Moving the cursor in the source into a
section that has a detail explanation opens that detail again."
  (interactive)
  (code-reader-ui-collapse-all (code-reader-commands--existing-view)))

(defun code-reader-explain-detail ()
  "Explain the whole file in detail, after asking yes or no.
Every lines group gets a \"Detail explanation\" subsection, with one entry per line
of code, read from the top down.  Claude is asked for a few dozen lines at a time,
and several calls run together, so this takes several minutes.  The details already
shown are replaced; the questions and the rest of the explanation are kept.  `, c'
cancels it."
  (interactive)
  (let ((view (code-reader-commands--existing-view)))
    ;; The checks come first, so that a question is never asked about something that cannot run.
    (code-reader-session-check-detail-start view)
    (if (y-or-n-p (concat "Explain every line of the file in detail? Claude is asked in pieces "
                          "of a few dozen lines, so this takes several minutes. "
                          "The details already shown are replaced. "))
        (code-reader-session-explain-detail view)
      (message "Code Reader: detail explanation not started"))))

(defun code-reader-explain-section-detail ()
  "Explain the highlighted section in detail, line by line.
Only that section's lines are asked about, and the rest of the explanation is kept.
It starts without a question, because it is only one section's worth of calls.  `, c'
cancels it.  With point on the Changed files list, it works that list out
again from git, and asks Claude nothing."
  (interactive)
  (let ((view (code-reader-commands--existing-view)))
    (if (code-reader-ui-in-changed-files-p)
        (code-reader-session-refresh-changed-files view)
      (code-reader-session-explain-detail view (code-reader-session-highlighted-section view)))))

(defun code-reader-copy-cache-path ()
  "Show the cache file of the explanation on screen, and copy its path.
The path goes to the kill ring and to the system clipboard, so it can be pasted
elsewhere.  The file is the explanation as an Org document."
  (interactive)
  (let* ((view (code-reader-commands--existing-view))
         (path (code-reader-view-cache-path view)))
    (unless path
      (user-error "Code Reader: this explanation has no cache file"))
    (kill-new path)
    (code-reader-commands--copy-to-clipboard path)
    (message "Code Reader: %s (copied)" path)))

(defun code-reader-commands--copy-to-clipboard (text)
  "Put TEXT on the system clipboard: through the window system, or with pbcopy."
  (cond ((display-graphic-p) (gui-set-selection 'CLIPBOARD text))
        ((executable-find "pbcopy")
         (with-temp-buffer
           (insert text)
           (call-process-region (point-min) (point-max) "pbcopy")))))

(defun code-reader-commands--heading-question-at-point ()
  "Return the question whose heading is at point, or nil.
That is a \"** Question:\" heading of the explanation, returned as (:created :text :section),
or a question under a diagram's node (KIND diagram_question), returned as (:created :text
:diagram), where DIAGRAM is the diagram's file name.  CREATED is the question's CREATED
time, which identifies it to the engine."
  (save-excursion
    (condition-case nil
        (progn
          (org-back-to-heading t)
          (let ((kind (org-entry-get nil "KIND")))
            (when (member kind '("question" "diagram_question"))
              (let ((created (org-entry-get nil "CREATED"))
                    (heading (org-get-heading t t t t)))
                (org-up-heading-safe)
                (when created
                  (if (equal kind "question")
                      (list :created created
                            :text (string-trim (replace-regexp-in-string "\\`Question: *" "" heading))
                            :section (org-entry-get nil "SECTION_ID"))
                    (let ((diagram (org-entry-get nil "DIAGRAM")))
                      (when (and diagram (not (string-empty-p diagram)))
                        (list :created created
                              :text (string-trim (replace-regexp-in-string "\\`Question: *" "" heading))
                              :diagram diagram)))))))))
      (error nil))))

(defconst code-reader-commands--line-question-regexp
  "^[ \t][ \t]+Question about line [0-9]+ (asked \\([^,]+\\), \\([0-9a-f]*\\)): \\(.*\\)$"
  "Matches the first line of a question about a line, written under that line's detail entry.")

(defun code-reader-commands--line-question-at-point ()
  "Return a plist (:created :text :section) for the question about a line at point, or nil.
Point is in such a question when it is on its first line or on its answer.  The walk up
stops at the entry's item or at a heading, so a question of another line is not taken."
  (save-excursion
    (beginning-of-line)
    (catch 'found
      (while t
        (cond
         ((looking-at code-reader-commands--line-question-regexp)
          (let ((created (match-string-no-properties 1))
                (text (string-trim (match-string-no-properties 3))))
            (throw 'found
                   (list :created created
                         :text text
                         :section (save-excursion
                                    (org-back-to-heading t)
                                    (while (and (> (org-current-level) 1) (org-up-heading-safe)))
                                    (org-entry-get nil "SECTION_ID"))))))
         ((or (looking-at "^  - [0-9]") (looking-at "^\\*"))
          (throw 'found nil)))
        (when (bobp) (throw 'found nil))
        (forward-line -1)))))

(defun code-reader-commands--question-at-point ()
  "Return a plist (:created :text :section) for the question at point, or nil.
That is a \"** Question:\" heading, or a question about a line of the detail explanation."
  (or (code-reader-commands--heading-question-at-point)
      (code-reader-commands--line-question-at-point)))

(defun code-reader-delete-question ()
  "Delete the question at point, or the answer under the Changed files list at
point, after asking.  Point must be on a \"** Question:\" heading or in its
text, on a question under a diagram's node, or on an answer's heading or in its
text under the Changed files list.
The answer's diagram file goes with it.  It cannot be undone."
  (interactive)
  (let ((view (code-reader-commands--existing-view))
        (answer (code-reader-ui-changed-answer-at-point)))
    (if answer
        (if (y-or-n-p (format "Delete the answer \"%s\"? It is removed from every saved explanation of this project, with its diagram, and cannot be undone. "
                              (truncate-string-to-width (plist-get answer :title) 60 nil nil "...")))
            (code-reader-session-delete-changed-answer view (plist-get answer :created) (plist-get answer :file))
          (message "Code Reader: answer kept"))
      (let ((question (code-reader-commands--question-at-point)))
        (unless question
          (user-error "Code Reader: point is not on a question or an answer"))
        (if (plist-get question :diagram)
            (if (y-or-n-p (format "Delete the question \"%s\"? It is removed from the saved file, and cannot be undone. "
                                  (truncate-string-to-width (plist-get question :text) 60 nil nil "...")))
                (code-reader-session-delete-diagram-question
                 view (plist-get question :created) (plist-get question :diagram))
              (message "Code Reader: question kept"))
          (let ((section (code-reader-session-section-by-id view (plist-get question :section))))
            (unless section
              (user-error "Code Reader: that question's section is no longer in the explanation"))
            (if (y-or-n-p (format "Delete the question \"%s\"? It is removed from the saved file, and cannot be undone. "
                                  (truncate-string-to-width (plist-get question :text) 60 nil nil "...")))
                (code-reader-session-delete-question view section (plist-get question :created))
              (message "Code Reader: question kept"))))))))

(defun code-reader-summarize-questions ()
  "Replace the questions about the highlighted line, or about the highlighted section, with one question and one answer.
The line is the one the question box would ask about, when its detail entry is on
screen (see `, a'); otherwise the section is used.  Claude writes the summary from
the questions as they are stored.  The questions it replaces are deleted from the
saved file and cannot be undone, so this asks first.  Two or more are needed."
  (interactive)
  (let* ((view (code-reader-commands--existing-view))
         (section (or (code-reader-chat--target view)
                      (user-error "Code Reader: no section is highlighted; move the cursor in the source")))
         (line (code-reader-chat--line-target view))
         (what (if line (format "the questions about line %d" line) "the questions about this section")))
    (if (y-or-n-p (format "Replace %s with one question and one answer? The questions are deleted from the saved file and cannot be undone. " what))
        (code-reader-session-summarize-questions view section line)
      (message "Code Reader: questions kept"))))

(defun code-reader-toggle-panel ()
  "Show or hide the explanation pane.  The explanation is kept while hidden."
  (interactive)
  (let ((view (code-reader-commands--view-here)))
    (if (code-reader-ui-explanation-window view)
        (code-reader-ui-hide-panel view)
      (code-reader-commands--show view))))

(defun code-reader-close ()
  "Close the explanation pane and restore the layout from before it opened."
  (interactive)
  (code-reader-ui-close (code-reader-commands--existing-view)))

(defun code-reader-clear-cache ()
  "Delete every saved explanation, in every project.  This asks first, because it cannot be undone."
  (interactive)
  (if (y-or-n-p "Delete ALL saved explanations, in every project? This cannot be undone. ")
      (code-reader-commands--send-when-connected '(:type "clear_cache"))
    (message "Code Reader: nothing deleted")))

(defun code-reader-reset-session ()
  "Forget the Claude session the engine keeps for the current project."
  (interactive)
  (let ((root (cond ((code-reader-session-view-of (current-buffer))
                     (code-reader-view-project-root
                      (code-reader-session-view-of (current-buffer))))
                    (buffer-file-name
                     (code-reader-session-project-root buffer-file-name))
                    (t (file-name-as-directory
                        (read-directory-name "Project root: " nil nil t))))))
    (code-reader-commands--send-when-connected
     (list :type "reset_session" :project_root (directory-file-name root)))))

(declare-function code-reader-diagram--explained-view "code-reader-diagram" ())

(defun code-reader-commands--cache-project-root ()
  "Return the project root for export and import, without a trailing slash.
A picture uses the explanation it belongs to, an explanation buffer its own
view, a file buffer its project, and any other buffer asks for a directory."
  (let ((view (if (derived-mode-p 'code-reader-diagram-mode)
                  (code-reader-diagram--explained-view)
                (code-reader-session-view-of (current-buffer)))))
    (directory-file-name
     (cond (view (code-reader-view-project-root view))
           (buffer-file-name (code-reader-session-project-root buffer-file-name))
           (t (file-name-as-directory
               (read-directory-name "Project root: " nil nil t)))))))

(defun code-reader-commands--export-file-name (root)
  "Return the default zip file name for the project at ROOT, without a folder."
  (format "%s_explanations.zip" (file-name-nondirectory root)))

(defun code-reader-export-cache ()
  "Save the saved explanations and diagrams of the current project to a zip file.
Ask for the file first.  A folder instead of a file gets the default file name
inside it.  An existing file is replaced only after asking.  Import the file on
another computer with `code-reader-import-cache'."
  (interactive)
  (let* ((root (code-reader-commands--cache-project-root))
         (name (code-reader-commands--export-file-name root))
         (chosen (expand-file-name
                  (read-file-name "Export saved explanations to: " nil
                                  (expand-file-name name "~"))))
         (path (if (or (string-suffix-p "/" chosen) (file-directory-p chosen))
                   (expand-file-name name chosen)
                 chosen)))
    (unless (string-suffix-p ".zip" path t)
      (setq path (concat path ".zip")))
    (unless (file-directory-p (file-name-directory path))
      (user-error "Code Reader: the folder %s does not exist"
                  (abbreviate-file-name (file-name-directory path))))
    (if (and (file-exists-p path)
             (not (y-or-n-p (format "Replace %s? " (abbreviate-file-name path)))))
        (message "Code Reader: nothing exported")
      (code-reader-commands--send-when-connected
       (list :type "export_cache" :project_root root :path path)))))

(defun code-reader-import-cache ()
  "Add the explanations and diagrams of a zip file to the current project.
The file comes from `code-reader-export-cache'.  Existing explanations are
kept, and only the missing ones are added.  Reopen a file to see its
imported explanation."
  (interactive)
  (let* ((root (code-reader-commands--cache-project-root))
         (path (expand-file-name (read-file-name "Import saved explanations from: " nil nil t))))
    (if (y-or-n-p (format "Import %s into %s? Existing explanations are kept; only missing ones are added. "
                          (abbreviate-file-name path) (abbreviate-file-name root)))
        (code-reader-commands--send-when-connected
         (list :type "import_cache" :project_root root :path path))
      (message "Code Reader: nothing imported"))))

(defun code-reader-show-status ()
  "Ask the engine for its status and show it in a buffer."
  (interactive)
  (code-reader-commands--send-when-connected '(:type "status")))

(defun code-reader-set-language (language)
  "Set the language that explanations are written in to LANGUAGE.
Applies to the next explanation requested."
  (interactive
   (list (completing-read (format "Explain in (now %s): " code-reader-explain-language)
                          '("Vietnamese" "English")
                          nil nil nil nil code-reader-explain-language)))
  (let ((chosen (string-trim language)))
    (when (string-empty-p chosen)
      (user-error "Code Reader: the language cannot be empty"))
    (setq code-reader-explain-language chosen)
    (message "Code Reader: explanations will be written in %s" chosen)))

(defun code-reader-shutdown-engine ()
  "Stop the engine: send `shutdown' if connected, else stop our own process."
  (interactive)
  (message "Code Reader: %s" (code-reader-transport-shutdown)))

(provide 'code-reader-commands)
;;; code-reader-commands.el ends here
