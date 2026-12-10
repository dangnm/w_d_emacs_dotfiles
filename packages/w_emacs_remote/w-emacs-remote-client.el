;;; w-emacs-remote-client.el --- Client side  -*- lexical-binding: t; -*-

;;; Commentary:

;; Connects to a server on 127.0.0.1. With M4 the port is the local end of an
;; SSH tunnel (6.2): ssh runs with -L, and this file starts it and waits for
;; the forwarded port to accept. Each connection keeps a queue of decoded
;; messages. The wait helpers take the first message of a given type, which M0
;; needs for hello and ping. Once a handler is set (M1, the mirror), each
;; message goes to the handler as it arrives.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'w-emacs-remote-protocol)
(require 'w-emacs-remote-platform)

(defconst w-emacs-remote-client-name "w_emacs_remote client"
  "Client name sent in hello.")

(defun w-emacs-remote-client--enqueue (proc message)
  "Pass MESSAGE from PROC to its handler, or queue it if there is none."
  (let ((handler (process-get proc 'w-emacs-remote-handler)))
    (if handler
        (funcall handler message)
      (process-put proc 'w-emacs-remote-inbox
                   (append (process-get proc 'w-emacs-remote-inbox)
                           (list message))))))

(defun w-emacs-remote-client--acknowledge (proc)
  "Tell the server how many characters of its messages PROC has read."
  (when (process-live-p proc)
    (process-send-string
     proc (w-emacs-remote-protocol-encode
           (w-emacs-remote-protocol-ack
            (or (process-get proc 'w-emacs-remote-received) 0))))))

(defun w-emacs-remote-client--filter (proc chunk)
  "Split CHUNK into lines, handle each message, and acknowledge it."
  (condition-case err
      (let ((split (w-emacs-remote-protocol-split
                    (process-get proc 'w-emacs-remote-pending) chunk)))
        (process-put proc 'w-emacs-remote-pending (cdr split))
        (process-put proc 'w-emacs-remote-received
                     (+ (or (process-get proc 'w-emacs-remote-received) 0)
                        (length chunk)))
        (dolist (line (car split))
          (unless (string= line "")
            (w-emacs-remote-client--enqueue
             proc (w-emacs-remote-protocol-decode line))))
        (w-emacs-remote-client--acknowledge proc))
    (w-emacs-remote-protocol-error
     (process-put proc 'w-emacs-remote-error (cadr err))
     (delete-process proc))))

(defun w-emacs-remote-client--sentinel (proc event)
  "Record how PROC ended, from EVENT. A handler, if set, is told with a bye."
  (unless (process-live-p proc)
    (let ((reason (string-trim event)))
      (process-put proc 'w-emacs-remote-closed reason)
      (let ((handler (process-get proc 'w-emacs-remote-handler)))
        (when handler
          (funcall handler
                   (w-emacs-remote-protocol-bye
                    (format "connection closed: %s" reason))))))))

(defun w-emacs-remote-client-open (port)
  "Connect to 127.0.0.1 on PORT and return the connection process."
  (let ((proc (make-network-process
               :name "w-emacs-remote-client"
               :host "127.0.0.1"
               :service port
               :noquery t)))
    (set-process-coding-system proc 'utf-8 'utf-8)
    (process-put proc 'w-emacs-remote-pending "")
    (process-put proc 'w-emacs-remote-inbox nil)
    (set-process-filter proc #'w-emacs-remote-client--filter)
    (set-process-sentinel proc #'w-emacs-remote-client--sentinel)
    proc))

(defun w-emacs-remote-client-try-open (port)
  "Return a connection to 127.0.0.1 on PORT, or nil if nothing accepts yet."
  (condition-case nil
      (w-emacs-remote-client-open port)
    (file-error nil)))

(defun w-emacs-remote-client-try-open-listening (port)
  "Return a connection to 127.0.0.1 on PORT if something listens there, or nil.
The check connects without blocking Emacs first. A blocking connect to a port
that nothing listens on yet froze Windows Emacs while ssh was still starting."
  (and (w-emacs-remote-platform-port-open-p "127.0.0.1" port 0.5)
       (w-emacs-remote-client-try-open port)))

(defun w-emacs-remote-client-free-port ()
  "Return a loopback port that nothing is using now, for the tunnel's end."
  (let* ((probe (make-network-process :name "w-emacs-remote-port"
                                      :server t :host "127.0.0.1"
                                      :service t :noquery t))
         (port (process-contact probe :service)))
    (delete-process probe)
    port))

(defun w-emacs-remote-client-ssh-args (program host user ssh-port identity
                                               local-port remote-port)
  "Return the argument list that starts an ssh tunnel (6.2).
PROGRAM is the full path of ssh. The tunnel listens on 127.0.0.1 only,
LOCAL-PORT, and forwards to REMOTE-PORT on the Mac's loopback. BatchMode stops
ssh from asking for a password. StrictHostKeyChecking=accept-new trusts a new
host key on first use, and still refuses a changed one (9). The list goes to
make-process, never through a shell. A name that starts with \"-\" is refused."
  (unless (and (w-emacs-remote-platform-valid-name-p host)
               (w-emacs-remote-platform-valid-name-p user))
    (signal 'w-emacs-remote-fatal
            (list "host or user is not a valid name")))
  (append (list program "-N" "-T"
                "-o" "BatchMode=yes"
                "-o" "ExitOnForwardFailure=yes"
                "-o" "StrictHostKeyChecking=accept-new"
                "-o" "ConnectTimeout=10"
                "-o" "ServerAliveInterval=15"
                "-o" "ServerAliveCountMax=3"
                "-p" (number-to-string ssh-port))
          (and identity (list "-i" identity))
          (list "-l" user
                "-L" (format "127.0.0.1:%d:127.0.0.1:%d" local-port remote-port)
                host)))

(defun w-emacs-remote-client-start-tunnel (args)
  "Start the ssh tunnel with ARGS, whose first item is the full program path.
Its stderr goes to a buffer that `w-emacs-remote-client-stderr' reads."
  (let* ((stderr (generate-new-buffer " *w-emacs-remote ssh*"))
         (proc (make-process :name "w-emacs-remote-ssh"
                             :command args
                             :connection-type 'pipe
                             :buffer nil
                             :stderr stderr
                             :noquery t)))
    (process-put proc 'w-emacs-remote-stderr stderr)
    proc))

(defun w-emacs-remote-client-stderr (proc)
  "Return the last three lines of ssh stderr for PROC, joined, or \"\"."
  (let ((buffer (process-get proc 'w-emacs-remote-stderr)))
    (if (and buffer (buffer-live-p buffer))
        (with-current-buffer buffer
          (string-join
           (last (split-string (buffer-string) "\n" t "[ \t\r]+") 3)
           "; "))
      "")))

(defun w-emacs-remote-client-stop-tunnel (tunnel)
  "Stop TUNNEL: a process, or the local port of a detached tunnel."
  (if (integerp tunnel)
      (w-emacs-remote-client-stop-detached-tunnel tunnel)
    (let ((buffer (process-get tunnel 'w-emacs-remote-stderr)))
      (when (process-live-p tunnel)
        (delete-process tunnel))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun w-emacs-remote-client-ssh-log-path ()
  "Return the ssh log file as a full path with Windows slashes.
ssh does not expand a leading ~ in the -E option on Windows, so the path must
be full before it is given to ssh or PowerShell."
  (convert-standard-filename
   (expand-file-name (locate-user-emacs-file "w-emacs-remote-ssh.log"))))

(defvar w-emacs-remote-ssh-log-file (w-emacs-remote-client-ssh-log-path)
  "Log that a detached ssh tunnel writes (ssh -E). Its last lines say why ssh
stopped.")

(defun w-emacs-remote-client-detached-p ()
  "Return non-nil if the tunnel should start through PowerShell on Windows.
Emacs started ssh with pipes on Windows, and Emacs froze after the connection
started. PowerShell's Start-Process starts ssh with its output in files, so
Emacs keeps no pipe to it."
  (eq system-type 'windows-nt))

(defun w-emacs-remote-client-ps-quote (text)
  "Return TEXT as a PowerShell single-quoted string."
  (concat "'" (replace-regexp-in-string "'" "''" text t t) "'"))

(defun w-emacs-remote-client-start-command (program params log)
  "Return the PowerShell command that starts PROGRAM hidden with PARAMS.
Its standard output goes to LOG.out and its error output to LOG.err. LOG itself is
ssh's own log (ssh -E), so PowerShell must not write to it: both would open the
same file, and the second open failed with a broken pipe."
  (format (concat "Start-Process -WindowStyle Hidden -FilePath %s "
                  "-ArgumentList %s -RedirectStandardOutput %s "
                  "-RedirectStandardError %s -ErrorAction Stop")
          (w-emacs-remote-client-ps-quote program)
          (w-emacs-remote-client-ps-quote params)
          (w-emacs-remote-client-ps-quote (concat log ".out"))
          (w-emacs-remote-client-ps-quote (concat log ".err"))))

(defun w-emacs-remote-client-ssh-logs ()
  "Return the files a detached ssh writes: its -E log, then PowerShell's error file."
  (list w-emacs-remote-ssh-log-file
        (concat w-emacs-remote-ssh-log-file ".err")))

(defun w-emacs-remote-client-shell-quote (arg)
  "Return ARG for a Windows command line, in double quotes if it has a space."
  (if (string-match-p "[ \t]" arg)
      (concat "\"" arg "\"")
    arg))

(defun w-emacs-remote-client-start-detached-tunnel (args)
  "Start the ssh tunnel with ARGS through PowerShell on Windows, hidden.
ARGS is the list from `w-emacs-remote-client-ssh-args'. ssh writes its log to
`w-emacs-remote-ssh-log-file', which is cleared first. Signal a fatal error if
the shell cannot start ssh."
  (dolist (file (w-emacs-remote-client-ssh-logs))
    (ignore-errors (delete-file file)))
  (ignore-errors (delete-file (concat w-emacs-remote-ssh-log-file ".out")))
  (let* ((params (mapconcat #'w-emacs-remote-client-shell-quote
                            (append (cdr args)
                                    (list "-E" w-emacs-remote-ssh-log-file))
                            " "))
         (command (w-emacs-remote-client-start-command
                   (car args) params w-emacs-remote-ssh-log-file))
         ;; No output destination: ssh inherits PowerShell's handles, and Emacs
         ;; waits for a captured pipe to close, which a running tunnel never does.
         (status (condition-case nil
                     (call-process (or (executable-find "powershell.exe")
                                       "powershell.exe")
                                   nil nil nil
                                   "-NoProfile" "-NonInteractive"
                                   "-EncodedCommand"
                                   (base64-encode-string
                                    (encode-coding-string
                                     (format "try { %s } catch { exit 1 }" command)
                                     'utf-16le)
                                    t))
                   (error -1))))
    (unless (eql status 0)
      (signal 'w-emacs-remote-fatal
              (list (format "could not start ssh through PowerShell (status %s)"
                            status))))))

(defun w-emacs-remote-client-log-tail (files)
  "Return the last three non-empty lines of FILES joined by \"; \", or \"\".
FILES is a file name or a list of them. Missing files count as empty."
  (let ((text (mapconcat (lambda (file)
                           (if (file-readable-p file)
                               (with-temp-buffer
                                 (insert-file-contents file)
                                 (buffer-string))
                             ""))
                         (if (listp files) files (list files))
                         "\n")))
    (string-join (last (split-string text "\n" t "[ \t\r]+") 3) "; ")))

(defun w-emacs-remote-client-wait-for-detached-tunnel (local-port timeout)
  "Return a connection to LOCAL-PORT once the detached tunnel accepts it.
Signal `w-emacs-remote-fatal' when ssh's log shows a login, host key, or name
problem, and a user-error when TIMEOUT seconds pass first."
  (let ((deadline (+ (float-time) timeout))
        (attempts 0)
        conn)
    (while (and (not conn) (< (float-time) deadline))
      (setq attempts (1+ attempts))
      (setq conn (w-emacs-remote-client-try-open-listening local-port))
      (unless conn
        (let ((tail (w-emacs-remote-client-log-tail
                     (w-emacs-remote-client-ssh-logs))))
          (when (w-emacs-remote-client-fatal-stderr-p tail)
            (signal 'w-emacs-remote-fatal
                    (list (format "ssh stopped: %s" tail)))))
        (sit-for 0.1)))
    (if conn
        (progn
          conn)
      (user-error "w_emacs_remote: ssh did not open the tunnel within %s s: %s"
                  timeout
                  (w-emacs-remote-client-log-tail
                   (w-emacs-remote-client-ssh-logs))))))

(defun w-emacs-remote-client-ssh-pids-on-port (port netstat-output)
  "Return the IDs of the processes listening on 127.0.0.1 PORT in NETSTAT-OUTPUT."
  (let ((regexp (format "127\\.0\\.0\\.1:%d[ \t]+[^\n]*LISTENING[ \t]+\\([0-9]+\\)"
                        port))
        (start 0)
        (pids nil))
    (while (string-match regexp netstat-output start)
      (push (match-string 1 netstat-output) pids)
      (setq start (match-end 0)))
    (delete-dups (nreverse pids))))

(defun w-emacs-remote-client-stop-detached-tunnel (port)
  "Stop the ssh that listens on PORT. Only processes named ssh.exe are stopped."
  (let ((netstat (with-temp-buffer
                   (call-process "netstat" nil t nil "-ano" "-p" "tcp")
                   (buffer-string))))
    (dolist (pid (w-emacs-remote-client-ssh-pids-on-port port netstat))
      (let ((task (with-temp-buffer
                    (call-process "tasklist" nil t nil
                                  "/FI" (format "PID eq %s" pid)
                                  "/FO" "CSV" "/NH")
                    (buffer-string))))
        (when (string-match-p "ssh\\.exe" task)
          (call-process "taskkill" nil nil nil "/PID" pid "/F"))))))

(defun w-emacs-remote-client-fatal-stderr-p (text)
  "Return non-nil if ssh TEXT says a retry will not help (9): a login,
host key, or name problem."
  (string-match-p (concat "Permission denied\\|Host key verification failed"
                          "\\|REMOTE HOST IDENTIFICATION HAS CHANGED"
                          "\\|Could not resolve hostname"
                          "\\|Too many authentication failures")
                  text))

(defun w-emacs-remote-client-wait-for-tunnel (tunnel local-port timeout)
  "Return a connection to LOCAL-PORT once TUNNEL forwards it.
Signal `w-emacs-remote-fatal' when ssh's stderr shows a login, host key, or
name problem. Signal a user-error when ssh exits or TIMEOUT seconds pass first.
Both messages carry the last lines of ssh's stderr."
  (let ((deadline (+ (float-time) timeout))
        conn)
    (while (and (not conn)
                (process-live-p tunnel)
                (< (float-time) deadline))
      (setq conn (w-emacs-remote-client-try-open-listening local-port))
      (unless conn
        (accept-process-output nil 0.1)))
    (cond
     (conn conn)
     ((process-live-p tunnel)
      (user-error "w_emacs_remote: ssh did not open the tunnel within %s s"
                  timeout))
     (t
      ;; Let Emacs read ssh's last stderr lines before the tail is taken.
      (accept-process-output nil 0.1)
      (let* ((tail (w-emacs-remote-client-stderr tunnel))
             (detail (if (string-empty-p tail) "no message" tail)))
        (signal (if (w-emacs-remote-client-fatal-stderr-p tail)
                    'w-emacs-remote-fatal
                  'user-error)
                (list (format "ssh stopped (exit %s): %s"
                              (process-exit-status tunnel) detail))))))))

(defun w-emacs-remote-client-set-handler (proc handler)
  "Pass each later message from PROC to HANDLER, a function of one message.
Messages already queued are handed over first, in order."
  (let ((queued (process-get proc 'w-emacs-remote-inbox)))
    (process-put proc 'w-emacs-remote-inbox nil)
    (process-put proc 'w-emacs-remote-handler handler)
    (dolist (message queued)
      (funcall handler message))))

(defun w-emacs-remote-client--take (proc type)
  "Remove and return the first queued message of TYPE on PROC, or nil."
  (let* ((inbox (process-get proc 'w-emacs-remote-inbox))
         (found (seq-find (lambda (message)
                            (equal (plist-get message :type) type))
                          inbox)))
    (when found
      (process-put proc 'w-emacs-remote-inbox (delq found inbox))
      found)))

(defun w-emacs-remote-client--await (proc type &optional timeout)
  "Wait for a message of TYPE from PROC, and return it.
Signal an error instead if the server says bye, the protocol breaks, the
connection closes, or TIMEOUT seconds (default 5) pass first."
  (let ((deadline (+ (float-time) (or timeout 5)))
        message)
    (while (not (setq message (w-emacs-remote-client--take proc type)))
      (let ((bye (w-emacs-remote-client--take proc "bye")))
        (when bye
          (error "server closed while waiting for %s: %s"
                 type (plist-get bye :reason))))
      (let ((problem (process-get proc 'w-emacs-remote-error)))
        (when problem
          (error "protocol error from server: %s" problem)))
      (unless (process-live-p proc)
        (error "connection closed while waiting for %s" type))
      (when (> (float-time) deadline)
        (error "timed out waiting for %s" type))
      (accept-process-output proc 0.1))
    message))

(defun w-emacs-remote-client-hello (proc &optional columns rows features)
  "Send hello on PROC and return the server's welcome message.
COLUMNS and ROWS default to 80 and 24. FEATURES is the list of features this
client can show (see `w-emacs-remote-protocol-hello')."
  (process-send-string
   proc (w-emacs-remote-protocol-encode
         (w-emacs-remote-protocol-hello w-emacs-remote-client-name
                                        (or columns 80) (or rows 24)
                                        features)))
  (w-emacs-remote-client--await proc "welcome"))

(defun w-emacs-remote-client-ping (proc)
  "Send a ping on PROC and return the round trip time in seconds."
  (let* ((sent (float-time))
         (stamp (round (* sent 1000000))))
    (process-send-string
     proc (w-emacs-remote-protocol-encode
           (w-emacs-remote-protocol-ping stamp)))
    (let ((pong (w-emacs-remote-client--await proc "pong")))
      (unless (eql (plist-get pong :timestamp) stamp)
        (error "pong timestamp %S does not match ping %S"
               (plist-get pong :timestamp) stamp))
      (- (float-time) sent))))

(defun w-emacs-remote-client-close (proc)
  "Say bye on PROC, then close it. The server may have closed its end already,
so a failed send is ignored."
  (when (process-live-p proc)
    (ignore-errors
      (process-send-string
       proc (w-emacs-remote-protocol-encode
             (w-emacs-remote-protocol-bye "client closed"))))
    (delete-process proc)))

(provide 'w-emacs-remote-client)
;;; w-emacs-remote-client.el ends here
