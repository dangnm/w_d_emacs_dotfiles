;;; w-workspace.el --- per-project layouts on persp-mode and projectile -*- lexical-binding: t; -*-

;;; Commentary:

;; Entry point.  Load this file, turn on `w-workspace-mode', and bind
;; `w-workspace-switch' to `SPC p p'.  config.org does this in its
;; "Workspace (PERSP MODE) config" section (ARCHITECTURE.md section 9).
;;
;; Requirements are in REQUIREMENTS.md and the design in ARCHITECTURE.md.

;;; Code:

(require 'seq)
(require 'w-workspace-project)
(require 'w-workspace-store)
(require 'w-workspace-session)
(require 'w-workspace-merge)

(defgroup w-workspace nil
  "Per-project layouts on top of persp-mode and projectile."
  :group 'convenience
  :prefix "w-workspace-")

(defcustom w-workspace-save-interval 600
  "Seconds between timer saves of every project layout (D4)."
  :type 'integer
  :group 'w-workspace)

(defvar w-workspace--timer nil
  "Timer that saves every project layout while `w-workspace-mode' is on.")

(defvar w-workspace--saved-autosave-opt nil
  "Value of `persp-auto-save-opt' before `w-workspace-mode' changed it.")

(defun w-workspace-switch ()
  "Choose a project and switch to it, restoring its layout (`SPC p p')."
  (interactive)
  (let ((labels (w-workspace-labels (w-workspace-candidates))))
    (unless labels
      (user-error "No projects known to projectile"))
    (let ((choice (completing-read "Switch to project: " (mapcar #'cdr labels) nil t)))
      (w-workspace-session-activate (car (rassoc choice labels))))))

(defun w-workspace-live-items ()
  "Return (LABEL . PERSP-NAME) for each folder with a live perspective.
One item per folder (FR-1, FR-22).  When duplicate perspectives exist, a
message suggests the merge command (FR-20).  Nothing is merged here."
  (let ((items nil))
    (dolist (cell (w-workspace-session-live-folders))
      (unless (seq-find (lambda (item) (w-workspace-same-folder-p (car item) (car cell))) items)
        (push cell items)))
    (setq items (nreverse items))
    (when (w-workspace-merge-groups)
      (message "[w-workspace] Duplicate perspectives found. Run M-x w-workspace-merge-duplicates."))
    (let ((labels (w-workspace-labels (mapcar #'car items))))
      (mapcar (lambda (cell) (cons (cdr (assoc (car cell) labels)) (cdr cell)))
              items))))

(defun w-workspace-save-all ()
  "Save the layout of every perspective that belongs to a folder."
  (interactive)
  (dolist (name (persp-names))
    (w-workspace-session--guarded-save name)))

(defun w-workspace-switch-live (persp-name)
  "Make the live perspective PERSP-NAME current, unless it already is.
Then show its layout by the same rule as `SPC p p' (see
`w-workspace-session--present').  Used by the `SPC l' list.  A switch to the
current perspective is skipped, because the switch would run the save hook on
it, which can rename it (ARCHITECTURE.md section 5)."
  (unless (equal persp-name (safe-persp-name (get-current-persp)))
    (persp-switch persp-name))
  (let* ((persp (get-current-persp))
         (root (and persp (w-workspace-session-persp-root persp))))
    (when root
      (w-workspace-session--present root))))

(defun w-workspace--enable ()
  "Install the hooks and the timer, and start persp-mode if it is off.
Enabling twice is safe: the first enable is undone before the second."
  (w-workspace--disable)
  (persp-mode 1)
  ;; Per-project files replace persp-mode's single autosave file (D3).
  (setq w-workspace--saved-autosave-opt persp-auto-save-opt)
  (setq persp-auto-save-opt 0)
  (add-hook 'persp-before-switch-functions #'w-workspace-session--before-switch)
  (add-hook 'persp-save-buffer-functions #'w-workspace-session--save-filter)
  (add-hook 'kill-emacs-hook #'w-workspace-save-all)
  (setq w-workspace--timer
        (run-with-timer w-workspace-save-interval w-workspace-save-interval
                        #'w-workspace-save-all)))

(defun w-workspace--disable ()
  "Remove the hooks and the timer, and give back persp-mode's autosave setting."
  (remove-hook 'persp-before-switch-functions #'w-workspace-session--before-switch)
  (remove-hook 'persp-save-buffer-functions #'w-workspace-session--save-filter)
  (remove-hook 'kill-emacs-hook #'w-workspace-save-all)
  (when w-workspace--timer
    (cancel-timer w-workspace--timer)
    (setq w-workspace--timer nil))
  (when w-workspace--saved-autosave-opt
    (setq persp-auto-save-opt w-workspace--saved-autosave-opt)
    (setq w-workspace--saved-autosave-opt nil)))

(define-minor-mode w-workspace-mode
  "Keep one layout per project folder, restored when the project is reopened."
  :global t
  :group 'w-workspace
  (if w-workspace-mode
      (w-workspace--enable)
    (w-workspace--disable)))

(provide 'w-workspace)

;;; w-workspace.el ends here
