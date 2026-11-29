;;; w-emacs-remote-history.el --- Saved connections  -*- lexical-binding: t; -*-

;;; Commentary:

;; Saved connections (architecture 6.7), with no UI. An entry is a plist with
;; :host :user :ssh-port :server-port :identity :first-seen :last-connected
;; :connect-count :last-result :last-error. Entries are kept most recent first,
;; with one entry per host, user, and SSH port. The file is JSON. It is written
;; to a temporary file and renamed over the old one. A file that does not parse
;; is moved aside with a .bad suffix, and the list starts empty.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'w-emacs-remote-protocol)

(defcustom w-emacs-remote-history-file
  (locate-user-emacs-file "w-emacs-remote-connections.json")
  "File that stores saved connections: names and key paths, never key content."
  :type 'file
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-history-max 20
  "Most saved connections kept. The least recently used is dropped first."
  :type 'integer
  :group 'w-emacs-remote)

(defvar w-emacs-remote-history--entries :unloaded
  "Entries in memory, most recent first, or :unloaded before the first read.")

(defvar w-emacs-remote-history-found nil
  "The servers the last search found on the LAN, in memory only.
Each is a plist with :host, :name, and :ssh-port. The connect prompt lists them.")

(defun w-emacs-remote-history--key (entry)
  "Return the identity of ENTRY: host, user, and SSH port."
  (list (plist-get entry :host) (plist-get entry :user)
        (plist-get entry :ssh-port)))

(defun w-emacs-remote-history-same-p (a b)
  "Return non-nil if entries A and B are the same connection."
  (equal (w-emacs-remote-history--key a) (w-emacs-remote-history--key b)))

(defun w-emacs-remote-history-label (entry)
  "Return ENTRY as user@host:port, the text shown in the connect prompt."
  (format "%s@%s:%s" (plist-get entry :user) (plist-get entry :host)
          (plist-get entry :ssh-port)))

(defun w-emacs-remote-history-note (entries entry result
                                            &optional error-text now)
  "Return ENTRIES with ENTRY moved to the front and recorded.
RESULT is a short word: \"connecting\", \"ok\", or a failure. ERROR-TEXT is a
short message or nil. NOW is the time in seconds (default: the current time).
A \"connecting\" result adds one to the connect count. \"ok\" sets the last
connected time."
  (let* ((now (or now (floor (float-time))))
         (old (seq-find (lambda (e) (w-emacs-remote-history-same-p e entry))
                        entries))
         (new (list :host (plist-get entry :host)
                    :user (plist-get entry :user)
                    :ssh-port (plist-get entry :ssh-port)
                    :server-port (plist-get entry :server-port)
                    :identity (plist-get entry :identity)
                    :first-seen (or (plist-get old :first-seen) now)
                    :last-connected (if (equal result "ok")
                                        now
                                      (plist-get old :last-connected))
                    :connect-count (+ (or (plist-get old :connect-count) 0)
                                      (if (equal result "connecting") 1 0))
                    :last-result result
                    :last-error error-text))
         (rest (cl-remove-if
                (lambda (e) (w-emacs-remote-history-same-p e entry)) entries)))
    (seq-take (cons new rest) w-emacs-remote-history-max)))

(defun w-emacs-remote-history-forget (entries entry)
  "Return ENTRIES without ENTRY."
  (cl-remove-if (lambda (e) (w-emacs-remote-history-same-p e entry)) entries))

(defun w-emacs-remote-history--valid-p (entry)
  "Return non-nil if ENTRY, read from the file, has the fields we need."
  (and (listp entry)
       (stringp (plist-get entry :host))
       (stringp (plist-get entry :user))
       (integerp (plist-get entry :ssh-port))))

(defun w-emacs-remote-history--json-entry (entry)
  "Return ENTRY as a plist for `json-serialize', with nil written as null."
  (let (out)
    (cl-loop for (key value) on entry by #'cddr
             do (setq out (append out (list key (or value :null)))))
    out))

(defun w-emacs-remote-history--read (file)
  "Return the entries in FILE, or nil if FILE does not exist.
A file that does not parse is renamed to FILE.bad, with a message, and nil is
returned."
  (when (file-exists-p file)
    (condition-case _err
        (let ((data (json-parse-string
                     (with-temp-buffer
                       (insert-file-contents file)
                       (buffer-string))
                     :object-type 'plist :null-object nil :false-object nil)))
          (unless (vectorp data)
            (error "saved connections are not a list"))
          (seq-filter #'w-emacs-remote-history--valid-p (append data nil)))
      (error
       (let ((bad (concat file ".bad")))
         (ignore-errors (rename-file file bad t))
         (message "w_emacs_remote: unreadable connections file moved to %s"
                  bad)
         nil)))))

(defun w-emacs-remote-history--write (file entries)
  "Write ENTRIES to FILE through a temporary file, then rename it over FILE."
  (make-directory (file-name-directory file) t)
  (let ((temp (make-temp-name (concat file "."))))
    (with-temp-file temp
      (insert (json-serialize
               (vconcat (mapcar #'w-emacs-remote-history--json-entry
                                entries)))))
    (rename-file temp file t)))

(defun w-emacs-remote-history-entries ()
  "Return the saved connections, most recent first. Read the file once."
  (when (eq w-emacs-remote-history--entries :unloaded)
    (setq w-emacs-remote-history--entries
          (w-emacs-remote-history--read w-emacs-remote-history-file)))
  w-emacs-remote-history--entries)

(defun w-emacs-remote-history-save ()
  "Write the saved connections to `w-emacs-remote-history-file'.
A failure is reported with a message, not an error."
  (condition-case err
      (w-emacs-remote-history--write w-emacs-remote-history-file
                                     (w-emacs-remote-history-entries))
    (file-error
     (message "w_emacs_remote: could not save connections: %s"
              (error-message-string err)))))

(defun w-emacs-remote-history-record (entry result &optional error-text)
  "Record ENTRY with RESULT, in memory and on disk. Return the new list."
  (setq w-emacs-remote-history--entries
        (w-emacs-remote-history-note (w-emacs-remote-history-entries)
                                     entry result error-text))
  (w-emacs-remote-history-save)
  w-emacs-remote-history--entries)

(defun w-emacs-remote-history-remove (entry)
  "Remove ENTRY from the saved connections, in memory and on disk."
  (setq w-emacs-remote-history--entries
        (w-emacs-remote-history-forget (w-emacs-remote-history-entries) entry))
  (w-emacs-remote-history-save))

(provide 'w-emacs-remote-history)
;;; w-emacs-remote-history.el ends here
