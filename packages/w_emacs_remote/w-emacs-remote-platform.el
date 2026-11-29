;;; w-emacs-remote-platform.el --- Platform  -*- lexical-binding: t; -*-

;;; Commentary:

;; Architecture 6.1 for the first build: which client profile applies, which
;; ssh program starts the tunnel, the name check for host and user, and the
;; preflight that runs before ssh starts. Nothing here starts ssh. The only
;; network use is the TCP probe, and only for an IPv4 address. Emacs never
;; resolves a name: ssh does that in its own process. Subnet and gateway
;; lookups, WSL2 mirrored detection, and discovery come later (M4b).

;;; Code:

(require 'w-emacs-remote-protocol)

(defcustom w-emacs-remote-client-platform 'auto
  "Client profile: auto detects it; macos, windows, wsl2 skip detection."
  :type '(choice (const auto) (const macos) (const windows) (const wsl2))
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-ssh-program nil
  "ssh program that starts the tunnel, or nil for the profile's default."
  :type '(choice (const nil) string)
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-preflight-timeout 3
  "Seconds to wait for the SSH port to accept a TCP connection (6.1)."
  :type 'number
  :group 'w-emacs-remote)

(defun w-emacs-remote-platform-detect (system kernel wsl-distro)
  "Return the client platform for SYSTEM, a `system-type' value.
KERNEL is the text of /proc/sys/kernel/osrelease, or nil. WSL-DISTRO is the
WSL_DISTRO_NAME value, or nil. Return macos, windows, wsl2, wsl1, or unknown.
WSL_DISTRO_NAME is used only when the kernel text cannot be read, because
WSL1 sets it too (6.1)."
  (cond
   ((eq system 'darwin) 'macos)
   ((eq system 'windows-nt) 'windows)
   ((eq system 'gnu/linux)
    (cond
     ((and kernel (string-match-p "WSL2" kernel)) 'wsl2)
     ((and kernel (string-match-p "microsoft" (downcase kernel))) 'wsl1)
     ((and (null kernel) wsl-distro) 'wsl2)
     (t 'unknown)))
   (t 'unknown)))

(defun w-emacs-remote-platform--kernel ()
  "Return the kernel release text on Linux, or nil."
  (when (and (eq system-type 'gnu/linux)
             (file-readable-p "/proc/sys/kernel/osrelease"))
    (with-temp-buffer
      (insert-file-contents "/proc/sys/kernel/osrelease")
      (string-trim (buffer-string)))))

(defun w-emacs-remote-platform-current ()
  "Return the client platform: the override if one is set, else detection."
  (if (memq w-emacs-remote-client-platform '(macos windows wsl2))
      w-emacs-remote-client-platform
    (w-emacs-remote-platform-detect system-type
                                    (w-emacs-remote-platform--kernel)
                                    (getenv "WSL_DISTRO_NAME"))))

(defun w-emacs-remote-platform-check (platform)
  "Return PLATFORM if a profile supports it. Otherwise signal a fatal error
that names the reason (6.1). WSL1 and unknown platforms stop here."
  (pcase platform
    ((or 'macos 'windows 'wsl2) platform)
    ('wsl1 (signal 'w-emacs-remote-fatal
                   (list "WSL1 is not supported. Use WSL2.")))
    (_ (signal 'w-emacs-remote-fatal
               (list (format "platform unknown (system type %s). Set %s"
                             system-type "w-emacs-remote-client-platform"))))))

(defun w-emacs-remote-platform-ssh-program (platform)
  "Return the ssh program name for PLATFORM: the override, else the default."
  (or w-emacs-remote-ssh-program
      (if (and (eq platform 'macos) (file-executable-p "/usr/bin/ssh"))
          "/usr/bin/ssh"
        "ssh")))

(defun w-emacs-remote-platform-find-ssh (platform)
  "Return the full path of PLATFORM's ssh program, or signal a fatal error."
  (let ((program (w-emacs-remote-platform-ssh-program platform)))
    (or (executable-find program)
        (signal 'w-emacs-remote-fatal
                (list (format "ssh program not found: %s" program))))))

(defun w-emacs-remote-platform-valid-name-p (name)
  "Return non-nil if NAME may be a host or user name passed to ssh.
The name must not be empty, must not contain spaces or control characters,
and must not start with \"-\", because ssh would read it as an option (9)."
  (and (stringp name)
       (not (string-empty-p name))
       (not (string-prefix-p "-" name))
       (not (string-match-p "[[:cntrl:][:space:]]" name))))

(defun w-emacs-remote-platform-ip-p (host)
  "Return non-nil if HOST is written as an IPv4 address."
  (string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)\\{3\\}\\'" host))

(defun w-emacs-remote-platform-port-open-p (host port timeout)
  "Return non-nil if HOST, an IP address, accepts TCP on PORT within TIMEOUT.
The connect uses :nowait, so Emacs keeps running while it waits (6.1 step 3)."
  (let* ((state 'pending)
         (proc (make-network-process
                :name "w-emacs-remote-preflight"
                :host host
                :service port
                :nowait t
                :noquery t
                :sentinel (lambda (_proc event)
                            (setq state (if (string-prefix-p "open" event)
                                            'open
                                          'closed)))))
         (deadline (+ (float-time) timeout)))
    (while (and (eq state 'pending) (< (float-time) deadline))
      (accept-process-output proc 0.05))
    ;; Read the result before deleting the process: delete-process calls the
    ;; sentinel again with "deleted", which would turn an open port into closed.
    (let ((open (eq state 'open)))
      (when (process-live-p proc)
        (delete-process proc))
      open)))

(defun w-emacs-remote-platform-preflight (host ssh-port platform)
  "Run the preflight checks for HOST and SSH-PORT on PLATFORM (6.1).
Return the full path of the ssh program. A missing program is a fatal error.
A closed SSH port is a user-error, so a reconnect tries again. The TCP probe
runs only when HOST is an IP address; a name is left to ssh."
  (let ((program (w-emacs-remote-platform-find-ssh platform)))
    (when (and (w-emacs-remote-platform-ip-p host)
               (not (w-emacs-remote-platform-port-open-p
                     host ssh-port w-emacs-remote-preflight-timeout)))
      (user-error (concat "w_emacs_remote: %s:%d did not answer in %s s. "
                          "The Mac may be asleep, Remote Login may be off, "
                          "or a firewall may block the port")
                  host ssh-port w-emacs-remote-preflight-timeout))
    program))

;;; WSL keys

(defvar w-emacs-remote-windows-users-dir "/mnt/c/Users"
  "On WSL, the folder of the Windows user profiles. Keys are copied from there.")

(defun w-emacs-remote-platform-wsl-p ()
  "Return non-nil if this Emacs runs under WSL and can see the Windows profiles."
  (and (memq (w-emacs-remote-platform-current) '(wsl2 wsl1))
       (file-directory-p w-emacs-remote-windows-users-dir)))

(defun w-emacs-remote-platform-windows-ssh-dirs ()
  "Return the .ssh folders of the Windows user profiles that have one."
  (let ((skip '("Public" "Default" "Default User" "All Users" "desktop.ini")))
    (cl-loop for dir in (directory-files w-emacs-remote-windows-users-dir
                                         t "\\`[^.]")
             for ssh = (expand-file-name ".ssh" dir)
             when (and (file-directory-p dir)
                       (not (member (file-name-nondirectory dir) skip))
                       (file-directory-p ssh))
             collect ssh)))

(defun w-emacs-remote-platform-key-candidates (ssh-dir)
  "Return the private keys in SSH-DIR: files that have a matching .pub file."
  (cl-remove-if-not
   (lambda (file)
     (let ((name (file-name-nondirectory file)))
       (and (file-regular-p file)
            (not (string-suffix-p ".pub" name))
            (not (member name '("config" "known_hosts" "known_hosts.old"
                                "authorized_keys")))
            (file-exists-p (concat file ".pub")))))
   (directory-files ssh-dir t "\\`[^.]")))

(defun w-emacs-remote-platform-copy-key (source ssh-dir)
  "Copy the private key SOURCE and its .pub file into SSH-DIR.
The copy gets private-key permissions (ssh refuses keys on the Windows drive).
Return the new private key path."
  (let ((target (expand-file-name (file-name-nondirectory source) ssh-dir)))
    (make-directory ssh-dir t)
    (set-file-modes ssh-dir #o700)
    (copy-file source target t)
    (copy-file (concat source ".pub") (concat target ".pub") t)
    (set-file-modes target #o600)
    target))

(provide 'w-emacs-remote-platform)
;;; w-emacs-remote-platform.el ends here
