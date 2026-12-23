;;; w-workspace-panes.el --- code-reader panes in a project layout -*- lexical-binding: t; -*-

;;; Commentary:

;; A code-reader explanation and its diagram are not files, so the layout file
;; does not hold them.  This file records which explanation was on screen when a
;; layout was saved, in a second file beside the layout, and reopens it on restore.
;;
;; code-reader shows a saved explanation from its own cache without asking Claude,
;; so reopening is free.  Only code-reader's commands are called; its code is not
;; changed.  A file with no saved explanation is not reopened, and its window keeps
;; *scratch* (see REQUIREMENTS.md FR-27 and ARCHITECTURE.md section 5.4).

;;; Code:

(require 'seq)
(require 'w-workspace-project)
(require 'w-workspace-store)

(declare-function code-reader-session-view-of "code-reader-session" (buffer))
(declare-function code-reader-session-view-for "code-reader-session" (buffer))
(declare-function code-reader-view-file "code-reader-session" (view))
(declare-function code-reader-view-explanation-buffer "code-reader-session" (view))
(declare-function code-reader-cache-find "code-reader-cache" (view))
(declare-function code-reader-open "code-reader-commands" ())
(declare-function code-reader-show-diagram "code-reader-commands" ())
(declare-function code-reader-diagram-toggle-split "code-reader-diagram" ())
(defvar code-reader-diagram--picture)

(defun w-workspace-panes-file (root)
  "The file that holds the code-reader panes of ROOT's layout."
  (concat (file-name-sans-extension (w-workspace-store-file root)) "-panes.eld"))

(defun w-workspace-panes-code-reader-name-p (name)
  "Non-nil when NAME is the name of a code-reader buffer.
That covers the explanation, the diagram and the question box.  Such a buffer
is never a file, so the layout does not save it."
  (string-prefix-p "*code-reader" name))

(defun w-workspace-panes--diagram-name (file)
  "Name of the diagram buffer that code-reader makes for FILE."
  (format "*code-reader diagram: %s*" (file-name-nondirectory file)))

(defun w-workspace-panes--buffer-names (tree)
  "Names of the buffers in the window state TREE, in order."
  (cond
   ((and (consp tree) (eq (car tree) 'buffer) (stringp (cadr tree)))
    (list (cadr tree)))
   ((consp tree)
    (append (w-workspace-panes--buffer-names (car tree))
            (w-workspace-panes--buffer-names (cdr tree))))))

(defun w-workspace-panes--explanation-p (buf)
  "Non-nil when BUF is the explanation pane of a code-reader view."
  (and (fboundp 'code-reader-session-view-of)
       (let ((view (code-reader-session-view-of buf)))
         (and view (eq buf (code-reader-view-explanation-buffer view))))))

(defun w-workspace-panes-on-screen (window-state root)
  "Code-reader explanations in WINDOW-STATE that belong to files inside ROOT.
WINDOW-STATE is the window state persp-mode saves for a perspective.  Each pane
is a plist (:file FILE :diagram BOOL), where BOOL says whether the diagram was
in the window state too.  code-reader keeps one pair of panes on screen, so
only the first one is reopened."
  (let ((names (w-workspace-panes--buffer-names window-state))
        (panes nil))
    (dolist (name names)
      (let ((buf (get-buffer name)))
        (when (and buf (w-workspace-panes--explanation-p buf))
          (let ((file (code-reader-view-file (code-reader-session-view-of buf))))
            (when (and (stringp file) (w-workspace-inside-p file root))
              (push (list :file file
                          :diagram (and (member (w-workspace-panes--diagram-name file) names) t))
                    panes))))))
    (nreverse panes)))

(defun w-workspace-panes-write (root panes)
  "Write PANES, the code-reader panes of ROOT's layout, beside the layout file."
  (w-workspace-store-write
   (w-workspace-panes-file root)
   (lambda (tmp)
     (with-temp-file tmp
       (prin1 panes (current-buffer))))))

(defun w-workspace-panes-read (root)
  "The code-reader panes saved for ROOT's layout, or nil when there are none.
A file that cannot be read gives nil: the panes are an extra, and a bad file
must not stop the layout from loading."
  (let ((file (w-workspace-panes-file root)))
    (when (file-exists-p file)
      (condition-case nil
          (let ((value (with-temp-buffer
                         (insert-file-contents file)
                         (read (current-buffer)))))
            (seq-filter (lambda (pane) (and (consp pane) (stringp (plist-get pane :file))))
                        (and (listp value) value)))
        (error nil)))))

(defun w-workspace-panes--code-reader-ready-p ()
  "Non-nil when the code-reader functions this file calls are defined."
  (and (fboundp 'code-reader-open)
       (fboundp 'code-reader-cache-find)
       (fboundp 'code-reader-session-view-for)
       (fboundp 'code-reader-show-diagram)))

(defun w-workspace-panes--split-when-drawn (name tries)
  "Split the picture NAME below its explanation, once the picture is drawn.
This is what code-reader's `m' key does to a picture that replaced the
explanation.
A diagram is drawn when its render ends, so this polls without blocking, and
gives up after TRIES polls."
  (let ((picture (get-buffer name)))
    (cond
     ((not (fboundp 'code-reader-diagram-toggle-split)) nil)
     ((and picture
           (buffer-local-value 'code-reader-diagram--picture picture))
      (let ((window (get-buffer-window picture t)))
        (when window
          (with-selected-window window
            (code-reader-diagram-toggle-split)))))
     ((> tries 0)
      (run-at-time 0.2 nil #'w-workspace-panes--split-when-drawn name (1- tries))))))

(defun w-workspace-panes-reopen (root)
  "Reopen the code-reader explanation on screen when ROOT's layout was saved.
The explanation comes from code-reader's saved copy, so Claude is not asked.  A
file with no saved explanation is not reopened, and its window keeps *scratch*.
code-reader builds its own two-pane layout here, so other windows of the layout
may be replaced."
  (let* ((pane (car (w-workspace-panes-read root)))
         (file (plist-get pane :file))
         (buf (and file (find-buffer-visiting file))))
    (when (and buf
               (or (w-workspace-panes--code-reader-ready-p)
                   (and (require 'code-reader nil t)
                        (w-workspace-panes--code-reader-ready-p))))
      (condition-case err
          (when (code-reader-cache-find (code-reader-session-view-for buf))
            (with-current-buffer buf
              (code-reader-open))
            (when (plist-get pane :diagram)
              (with-current-buffer buf
                (code-reader-show-diagram))
              ;; The explanation was above the diagram when saved.  The diagram
              ;; replaces the explanation here, so the split is made again.
              (w-workspace-panes--split-when-drawn
               (w-workspace-panes--diagram-name file) 300)))
        (error
         (message "[w-workspace] Could not reopen the code-reader panes of %s: %s"
                  (file-name-nondirectory file) (error-message-string err)))))))

(provide 'w-workspace-panes)

;;; w-workspace-panes.el ends here
