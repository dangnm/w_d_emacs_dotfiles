;;; w-workspace-session.el --- switch, save and restore project layouts -*- lexical-binding: t; -*-

;;; Commentary:

;; persp-mode glue.  A perspective made for a project folder is named by the
;; folder's key, so the name is its identity.  A perspective made before this
;; package existed (for example a bare "keypay-dev") is matched to the folder
;; that most of its file buffers belong to.  See ARCHITECTURE.md sections 3.3,
;; 3.5 and 5.3.

;;; Code:

;; persp-mode 3.0.9 binds `byte-compile-warnings' while it compiles hooks.  That
;; needs the byte compiler loaded, which Doom does but a plain Emacs may not.
(require 'bytecomp)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'persp-mode)
(require 'projectile)
(require 'w-workspace-project)
(require 'w-workspace-store)
(require 'w-workspace-panes)

(defvar w-workspace--save-root nil
  "Folder key of the layout being saved.
The save filter acts only while this is set.")

;;; Folder of a perspective

(defun w-workspace--folder-of-file (file)
  "Folder key of the project that contains FILE, or nil."
  (let ((root (ignore-errors (projectile-project-root (file-name-directory file)))))
    (and root (w-workspace-key root))))

(defun w-workspace--derived-root (persp)
  "Folder of PERSP when its name does not give one.
The folder must hold more than half of PERSP's file buffers, so a mixed
perspective is not mistaken for a project (FR-21)."
  (let ((total 0)
        (counts nil))
    (dolist (buf (persp-buffers persp))
      (let ((file (and (buffer-live-p buf) (buffer-file-name buf))))
        (when file
          (cl-incf total)
          (let ((root (w-workspace--folder-of-file file)))
            (when root
              (let ((cell (assoc root counts)))
                (if cell
                    (cl-incf (cdr cell))
                  (push (cons root 1) counts))))))))
    (let ((best (car (sort counts (lambda (a b) (> (cdr a) (cdr b)))))))
      (and best (> (* 2 (cdr best)) total) (car best)))))

(defun w-workspace--name-folder (name)
  "Folder key encoded in perspective NAME, or nil."
  (when (and (stringp name)
             (or (file-name-absolute-p name) (string-prefix-p "~" name)))
    (let ((key (w-workspace-key name)))
      (and (file-directory-p key) key))))

(defun w-workspace-session-persp-root (persp)
  "Folder key of PERSP, or nil when PERSP belongs to no folder.
The `none' perspective never belongs to a folder."
  (let ((name (persp-name persp)))
    (unless (equal name persp-nil-name)
      (or (w-workspace--name-folder name)
          (w-workspace--derived-root persp)))))

(defun w-workspace-session-live-folders ()
  "Alist (KEY . PERSP-NAME) for each live perspective that belongs to a folder.
A folder with two perspectives appears twice here."
  (let ((out nil))
    (dolist (name (persp-names))
      (let* ((persp (persp-get-by-name name *persp-hash* nil))
             (root (and persp (w-workspace-session-persp-root persp))))
        (when root
          (push (cons root name) out))))
    (nreverse out)))

(defun w-workspace-session-find (key)
  "Name of the live perspective for the folder KEY, or nil."
  (cdr (seq-find (lambda (cell) (w-workspace-same-folder-p (car cell) key))
                 (w-workspace-session-live-folders))))

;;; Save

(defun w-workspace--buffer-in-layout-p (buf root)
  "Non-nil when BUF belongs in the layout of ROOT.
That is a file or dired buffer inside ROOT."
  (let ((file (buffer-file-name buf)))
    (cond
     (file (w-workspace-inside-p file root))
     ((eq (buffer-local-value 'major-mode buf) 'dired-mode)
      (w-workspace-inside-p (buffer-local-value 'default-directory buf) root))
     (t nil))))

(defun w-workspace-session--save-filter (buf)
  "Persp save filter.  While a layout is being saved, skip buffers outside it.
Otherwise return nil, so persp-mode saves the buffer as it always has
(FR-11, FR-12)."
  (when (and w-workspace--save-root
             (not (w-workspace--buffer-in-layout-p buf w-workspace--save-root)))
    'skip))

(defun w-workspace--write (persp root)
  "Write the layout of PERSP to the layout file of ROOT.
The window layout is captured first, because the saved copy is otherwise stale.
A perspective with no live file or dired buffer in ROOT has nothing worth
saving, so the previous layout file is kept as it is."
  (let ((w-workspace--save-root root)
        (name (persp-name persp)))
    (when (seq-some (lambda (buf)
                      (and (buffer-live-p buf)
                           (w-workspace--buffer-in-layout-p buf root)))
                    (persp-buffers persp))
      (persp-save-state persp)
      (w-workspace-store-write
       (w-workspace-store-file root)
       (lambda (tmp)
         (persp-save-to-file-by-names tmp *persp-hash* (list name))))
      ;; The panes are read from the window state that was just captured.
      (w-workspace-panes-write
       root (w-workspace-panes-on-screen (safe-persp-window-conf persp) root)))))

(defun w-workspace-session-save (name)
  "Save the layout of the perspective NAME to its folder's layout file (FR-10).
A perspective without a folder is not saved.  A perspective whose folder name
is already taken by another perspective is a duplicate.  It is left for
`w-workspace-merge-duplicates'."
  (let* ((persp (persp-get-by-name name *persp-hash* nil))
         (root (and persp (w-workspace-session-persp-root persp))))
    (when root
      (cond
       ((equal name root)
        (w-workspace--write persp root))
       ((not (persp-get-by-name root *persp-hash* nil))
        (persp-rename root persp)
        (w-workspace--write persp root))
       (t nil)))))

(defun w-workspace-session--guarded-save (name)
  "Save NAME's layout.  An error is reported as a message and does not escape."
  (condition-case err
      (w-workspace-session-save name)
    (error
     (message "[w-workspace] Could not save the layout of %s: %s"
              name (error-message-string err)))))

(defun w-workspace-session--before-switch (&rest _)
  "Save the perspective being left, before persp-mode switches away (FR-10).
persp-mode runs this hook before it changes the current perspective, so the
perspective being left is still current here (checked in the spike)."
  (let ((current (get-current-persp)))
    (when current
      (w-workspace-session--guarded-save (persp-name current)))))

;;; Restore

(defun w-workspace--keep-buffer-p (form root)
  "Non-nil when the saved buffer FORM belongs in the layout of ROOT.
FORM is (def-buffer NAME FILE-OR-DIR MODE).  The file must still exist."
  (let ((name (nth 1 form))
        (where (nth 2 form))
        (mode (nth 3 form)))
    (and (stringp name)
         (stringp where)
         (if (eq mode 'dired-mode)
             (and (file-directory-p where) (w-workspace-inside-p where root))
           (and (file-exists-p where) (w-workspace-inside-p where root))))))

(defun w-workspace--missing-file-p (form)
  "Non-nil when the saved buffer FORM is a file that no longer exists."
  (let ((where (nth 2 form))
        (mode (nth 3 form)))
    (and (stringp where)
         (not (eq mode 'dired-mode))
         (not (file-exists-p where)))))

(defun w-workspace--leaf-fallback (name fallback)
  "The buffer a window shows instead of the left-out buffer NAME.
A code-reader pane gets *scratch*.  A source file there would show the same
file twice.  The pane is reopened from its saved copy, or the window stays on
*scratch* (section 5.4).  Every other left-out buffer gets FALLBACK."
  (if (w-workspace-panes-code-reader-name-p name) "*scratch*" fallback))

(defun w-workspace--fix-window-state (tree kept-names fallback)
  "Rewrite the window state TREE so it names only buffers in KEPT-NAMES.
A window whose buffer was left out shows FALLBACK instead (see
`w-workspace--leaf-fallback').  Entries for left-out buffers are removed from
each window's previous-buffer list.  Without this, window restore would reopen
a left-out file from disk, or create an empty buffer for a missing one
(FR-13, FR-14, D7)."
  (cond
   ((and (consp tree) (eq (car tree) 'buffer) (stringp (cadr tree)))
    (if (member (cadr tree) kept-names)
        tree
      (cons 'buffer (cons (w-workspace--leaf-fallback (cadr tree) fallback) (cddr tree)))))
   ((and (consp tree) (eq (car tree) 'prev-buffers))
    (cons 'prev-buffers
          (seq-filter (lambda (entry) (and (consp entry) (member (car entry) kept-names)))
                      (cdr tree))))
   ((consp tree)
    (cons (w-workspace--fix-window-state (car tree) kept-names fallback)
          (w-workspace--fix-window-state (cdr tree) kept-names fallback)))
   (t tree)))

(defun w-workspace--fix-form (form kept-names fallback)
  "Apply `w-workspace--fix-window-state' to a (def-wconf STATE) form.
Other forms are returned unchanged."
  (if (and (consp form) (eq (car form) 'def-wconf))
      (list 'def-wconf (w-workspace--fix-window-state (nth 1 form) kept-names fallback))
    form))

(defun w-workspace--filter-persp (persp-form root)
  "Return (NEW-FORM . MISSING) for the def-persp form PERSP-FORM.
NEW-FORM keeps only the buffers that belong to ROOT and redirects its
windows.  MISSING counts the saved files that no longer exist."
  (let ((name (nth 1 persp-form))
        (buffers (nth 2 persp-form))
        (rest (nthcdr 3 persp-form))
        (missing 0)
        (kept nil))
    (dolist (form buffers)
      (when (and (consp form) (eq (car form) 'def-buffer))
        (cond
         ((w-workspace--keep-buffer-p form root) (push form kept))
         ((w-workspace--missing-file-p form) (cl-incf missing)))))
    (setq kept (nreverse kept))
    (let* ((kept-names (mapcar (lambda (form) (nth 1 form)) kept))
           (file-kept (seq-find (lambda (form) (not (eq (nth 3 form) 'dired-mode))) kept))
           (fallback (cond (file-kept (nth 1 file-kept))
                           (kept (nth 1 (car kept)))
                           (t "*scratch*"))))
      (cons (cons 'def-persp
                  (cons name
                        (cons kept
                              (mapcar (lambda (form)
                                        (w-workspace--fix-form form kept-names fallback))
                                      rest))))
            missing))))

(defun w-workspace--filter-savelist (savelist root)
  "Return (FILTERED . MISSING) for SAVELIST, the saved layout of ROOT."
  (let ((missing 0)
        (forms nil))
    (dolist (persp-form savelist)
      (let ((result (w-workspace--filter-persp persp-form root)))
        (push (car result) forms)
        (cl-incf missing (cdr result))))
    (cons (nreverse forms) missing)))

(defun w-workspace--restore (root)
  "Load the saved layout of ROOT into a new perspective named ROOT.
Return non-nil when the perspective exists afterwards (FR-7).  A saved layout
that keeps no file of ROOT is not loaded, so the project starts with find-file."
  (let ((savelist (w-workspace-store-read (w-workspace-store-file root))))
    (when savelist
      (let ((filtered (w-workspace--filter-savelist savelist root)))
        (when (> (cdr filtered) 0)
          (message "[w-workspace] %d file(s) in the saved layout of %s no longer exist and were skipped"
                   (cdr filtered) root))
        (when (seq-some (lambda (form) (nth 2 form)) (car filtered))
          (condition-case err
              (persp-load-from-file-by-names nil *persp-hash* (list root) (car filtered))
            (error
             (message "[w-workspace] Could not restore the layout of %s: %s"
                      root (error-message-string err))))
          (and (persp-get-by-name root *persp-hash* nil) t))))))

;;; Show

(defun w-workspace--foreign-p (buf root)
  "Non-nil when BUF is a file or dired buffer outside ROOT.
Other buffers, such as shells and magit, are not foreign and are left alone."
  (and (buffer-live-p buf)
       (or (buffer-file-name buf)
           (eq (buffer-local-value 'major-mode buf) 'dired-mode))
       (not (w-workspace--buffer-in-layout-p buf root))))

(defun w-workspace--project-buffer (persp root)
  "A file buffer of PERSP inside ROOT, else a dired buffer there, else nil."
  (let ((own (seq-filter (lambda (buf)
                           (and (buffer-live-p buf)
                                (w-workspace--buffer-in-layout-p buf root)))
                         (persp-buffers persp))))
    (or (seq-find #'buffer-file-name own)
        (car own))))

(defun w-workspace--hide-foreign-files (persp root)
  "Replace each window that shows a file or dired buffer outside ROOT.
The window gets PERSP's own buffer for ROOT, or *scratch* when there is none.
Buffers are not killed or removed from PERSP, so nothing is lost."
  (let ((replacement (or (w-workspace--project-buffer persp root)
                         (get-buffer-create "*scratch*"))))
    (dolist (win (window-list nil 'no-minibuf))
      (when (w-workspace--foreign-p (window-buffer win) root)
        (set-window-buffer win replacement)))))

(defun w-workspace-session--present (root)
  "Show the current perspective, which belongs to ROOT, as the project's layout.
Windows that show another folder's files are replaced first.  If the layout
has no file or dired buffer in ROOT, `projectile-find-file' runs in ROOT, as it
does for a new project, so the user chooses a file of this project (FR-7, D7)."
  (let ((persp (get-current-persp)))
    (w-workspace--hide-foreign-files persp root)
    (unless (w-workspace--project-buffer persp root)
      (let ((default-directory (file-name-as-directory root)))
        (projectile-find-file)))))

;;; Switch

(defun w-workspace-session-activate (key)
  "Switch to the project folder KEY (FR-6 to FR-8).
A live perspective is switched to, and a saved layout is restored, with no
prompt.  Either way the layout is then shown by `w-workspace-session--present':
if it holds no file of the folder, `projectile-find-file' runs in the folder."
  (let ((live (w-workspace-session-find key))
        (current (get-current-persp)))
    (cond
     ;; Already there.  A switch would run the save hook on this perspective, which
     ;; can rename it, and the old name would then be gone.
     ((and live current (equal live (persp-name current))) nil)
     (live (persp-switch live))
     ((w-workspace--restore key)
      (persp-switch key)
      (w-workspace-panes-reopen key))
     (t (persp-switch key)))
    (w-workspace-session--present key)))

(provide 'w-workspace-session)

;;; w-workspace-session.el ends here
