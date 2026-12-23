;;; w-workspace-project.el --- folder identity, project candidates and labels -*- lexical-binding: t; -*-

;;; Commentary:

;; Pure helpers for w-workspace.  A project item is one real folder.  Two paths
;; that resolve to the same folder are one item.  Different folders are different
;; items, even when they hold the same repository.  See REQUIREMENTS.md FR-1 to
;; FR-5 and ARCHITECTURE.md section 3.1.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'projectile)

(defun w-workspace-ignores-case-p ()
  "Non-nil when folder names are compared without regard to case."
  (and (memq system-type '(darwin windows-nt)) t))

(defun w-workspace-key (path)
  "Return the folder identity of PATH: its real path, without a trailing slash."
  (directory-file-name
   (file-truename (directory-file-name (expand-file-name path)))))

(defun w-workspace-compare-form (key)
  "KEY as it is compared.  Lower case where folder names ignore case."
  (if (w-workspace-ignores-case-p) (downcase key) key))

(defun w-workspace-same-folder-p (a b)
  "Non-nil when paths A and B are the same folder."
  (string= (w-workspace-compare-form (w-workspace-key a))
           (w-workspace-compare-form (w-workspace-key b))))

(defun w-workspace-inside-p (path root)
  "Non-nil when PATH is ROOT or lies inside it."
  (string-prefix-p (file-name-as-directory (w-workspace-compare-form (w-workspace-key root)))
                   (file-name-as-directory (w-workspace-compare-form (w-workspace-key path)))))

(defun w-workspace-dedupe (paths)
  "Return the folder keys of PATHS, one per folder.  The first occurrence is kept."
  (let ((seen (make-hash-table :test 'equal))
        (out nil))
    (dolist (path paths)
      (let* ((key (w-workspace-key path))
             (form (w-workspace-compare-form key)))
        (unless (gethash form seen)
          (puthash form t seen)
          (push key out))))
    (nreverse out)))

(defun w-workspace-candidates ()
  "Folder keys offered by `w-workspace-switch'.
They are the projects `SPC p p' offers today (projectile's relevant known
projects) plus the current project, one per folder, and only folders that exist."
  (let* ((known (projectile-relevant-known-projects))
         (current (ignore-errors (projectile-project-root)))
         (keys (seq-filter #'file-directory-p
                           (mapcar #'w-workspace-key (delq nil (append known (list current)))))))
    (w-workspace-dedupe keys)))

(defun w-workspace--components (key)
  "The components of KEY, outermost first, without empty parts."
  (seq-remove #'string-empty-p (split-string key "[/\\\\]")))

(defun w-workspace--label (components depth)
  "The last DEPTH of COMPONENTS, joined with slashes."
  (string-join (last components depth) "/"))

(defun w-workspace-labels (keys)
  "Return an alist (KEY . LABEL) with a label unique among KEYS.
A label is the folder name.  Items that share a label each get one more parent
folder, until every label is unique (FR-4).  A label stops growing when it
reaches the full path."
  (let ((rows (mapcar (lambda (key) (list key (w-workspace--components key) 1)) keys)))
    (cl-loop
     (let* ((labels (mapcar (lambda (row) (w-workspace--label (nth 1 row) (nth 2 row))) rows))
            (shared (seq-filter (lambda (label)
                                  (> (seq-count (lambda (other) (equal other label)) labels) 1))
                                labels))
            (grew nil))
       (when (null shared) (cl-return))
       (cl-loop for row in rows
                for label in labels
                when (and (member label shared)
                          (< (nth 2 row) (length (nth 1 row))))
                do (progn (setf (nth 2 row) (1+ (nth 2 row)))
                          (setq grew t)))
       (unless grew (cl-return))))
    (mapcar (lambda (row) (cons (nth 0 row) (w-workspace--label (nth 1 row) (nth 2 row))))
            rows)))

(provide 'w-workspace-project)

;;; w-workspace-project.el ends here
