;;; w-workspace-store.el --- layout files on disk -*- lexical-binding: t; -*-

;;; Commentary:

;; One layout file per project folder, under persp-mode's `persp-save-dir'.  The
;; file name comes from the folder, so no index file is needed.  Writes go to a
;; temporary file that is renamed into place, so a crash cannot leave a half
;; written layout.  See ARCHITECTURE.md section 3.2.

;;; Code:

(require 'seq)
(require 'persp-mode)
(require 'w-workspace-project)

(defun w-workspace-store-directory ()
  "Directory that holds one layout file per project folder (FR-25)."
  (expand-file-name "projects/" persp-save-dir))

(defun w-workspace-store-file (key)
  "Layout file for the folder KEY.
The name is the folder name, with characters outside [A-Za-z0-9._-] replaced,
followed by a short hash of the folder identity.  The same folder always gets
the same file name."
  (let* ((key (w-workspace-key key))
         (base (replace-regexp-in-string "[^A-Za-z0-9._-]" "_" (file-name-nondirectory key)))
         (hash (substring (secure-hash 'sha1 (w-workspace-compare-form key)) 0 10)))
    (expand-file-name (format "%s-%s.eld" base hash) (w-workspace-store-directory))))

(defun w-workspace-store-write (file writer)
  "Write FILE atomically.
WRITER is called with a temporary file name.  The temporary file is then
renamed over FILE.  If WRITER fails, the temporary file is removed and FILE
is left as it was.  If WRITER writes nothing (persp-mode does this for a
layout with nothing to save), FILE is left as it was too."
  (make-directory (file-name-directory file) t)
  (let ((tmp (format "%s.tmp-%d" file (emacs-pid))))
    (unwind-protect
        (progn
          (funcall writer tmp)
          (when (file-exists-p tmp)
            (rename-file tmp file t)))
      (when (file-exists-p tmp)
        (delete-file tmp)))))

(defun w-workspace-store--valid-savelist-p (value)
  "Non-nil when VALUE looks like a persp-mode savelist.
That is a non-empty list of def-persp forms."
  (and (consp value)
       (seq-every-p (lambda (form) (and (consp form) (eq (car form) 'def-persp)))
                    value)))

(defun w-workspace-store-read (file)
  "Return the savelist stored in FILE, or nil when FILE does not exist.
A FILE that cannot be read is renamed to FILE.bad and nil is returned, so
the project opens empty and the bad file is kept (FR-16)."
  (when (file-exists-p file)
    (let ((savelist (condition-case nil
                        (persp-savelist-from-savefile file)
                      (error nil))))
      (if (w-workspace-store--valid-savelist-p savelist)
          savelist
        (let ((bad (concat file ".bad")))
          (rename-file file bad t)
          (message "[w-workspace] The layout file was unreadable; it is kept as %s" bad)
          nil)))))

(provide 'w-workspace-store)

;;; w-workspace-store.el ends here
