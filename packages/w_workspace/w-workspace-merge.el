;;; w-workspace-merge.el --- merge duplicate perspectives of one folder -*- lexical-binding: t; -*-

;;; Commentary:

;; Two live perspectives that resolve to one folder are duplicates.  Merging moves
;; the buffers of the others into the kept one and removes them.  No buffer is
;; closed.  Nothing moves until the user answers yes (FR-17 to FR-21).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'persp-mode)
(require 'w-workspace-project)
(require 'w-workspace-session)

(defun w-workspace-merge-groups ()
  "Return the duplicate groups: live perspective names, one list per folder.
Only folders with two or more perspectives are returned (FR-17)."
  (let ((groups nil))
    (dolist (cell (w-workspace-session-live-folders))
      (let ((group (seq-find (lambda (g) (w-workspace-same-folder-p (car g) (car cell)))
                             groups)))
        (if group
            (setcdr group (append (cdr group) (list (cdr cell))))
          (push (cons (car cell) (list (cdr cell))) groups))))
    (mapcar #'cdr (seq-filter (lambda (g) (cdr (cdr g))) groups))))

(defun w-workspace-merge--file-count (persp)
  "Number of live file-visiting buffers in PERSP."
  (seq-count (lambda (buf) (and (buffer-live-p buf) (buffer-file-name buf)))
             (persp-buffers persp)))

(defun w-workspace-merge-plan (names)
  "Plan for merging the duplicate perspectives NAMES.
Return a plist: :kept (the perspective with the most file buffers; the first one
on a tie), :removed (the others) and :moves (buffers that will move)."
  (let* ((persps (delq nil (mapcar (lambda (name) (persp-get-by-name name *persp-hash* nil))
                                   names)))
         (kept (seq-reduce (lambda (best persp)
                             (if (> (w-workspace-merge--file-count persp)
                                    (w-workspace-merge--file-count best))
                                 persp
                               best))
                           (cdr persps)
                           (car persps)))
         (removed (remq kept persps))
         (moves (cl-loop for persp in removed
                         sum (seq-count (lambda (buf) (not (memq buf (persp-buffers kept))))
                                        (persp-buffers persp)))))
    (list :kept kept :removed removed :moves moves)))

(defun w-workspace-merge--apply (plan)
  "Carry out PLAN: move buffers into the kept perspective, then remove the others."
  (let* ((kept (plist-get plan :kept))
         (removed (plist-get plan :removed))
         (current (get-current-persp)))
    (dolist (persp removed)
      (dolist (buf (copy-sequence (persp-buffers persp)))
        (when (and (buffer-live-p buf) (not (memq buf (persp-buffers kept))))
          (persp-add-buffer buf kept nil nil))))
    ;; persp-mode leaves no current perspective when the current one is killed,
    ;; so move to the kept one first (checked in the spike).
    (when (memq current removed)
      (persp-switch (persp-name kept)))
    (dolist (persp removed)
      (persp-kill (persp-name persp) t))
    (w-workspace-session-save (persp-name kept))))

(defun w-workspace-merge-duplicates ()
  "Merge perspectives that share a folder into one, asking before each merge.
Each question names the perspectives, how many buffers will move and which
window layout will be dropped (FR-18)."
  (interactive)
  (let ((groups (w-workspace-merge-groups))
        (merged 0))
    (if (null groups)
        (message "[w-workspace] No duplicate perspectives")
      (dolist (names groups)
        (let* ((plan (w-workspace-merge-plan names))
               (kept (plist-get plan :kept))
               (removed (plist-get plan :removed)))
          (when (y-or-n-p (format "Merge %s into %s? %d buffer(s) move; the window layout of %s is dropped. "
                                  (mapconcat #'persp-name removed ", ")
                                  (persp-name kept)
                                  (plist-get plan :moves)
                                  (mapconcat #'persp-name removed ", ")))
            (w-workspace-merge--apply plan)
            (setq merged (1+ merged)))))
      (message "[w-workspace] Merged %d group(s)" merged))))

(provide 'w-workspace-merge)

;;; w-workspace-merge.el ends here
