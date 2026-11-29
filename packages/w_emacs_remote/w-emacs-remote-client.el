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

(defvar w-emacs-remote-trace-file (locate-user-emacs-file "w-emacs-remote-trace.log")
  "File that records each client step, so that a freeze can be traced to its
last line. Set it to nil to stop recording.")

(defun w-emacs-remote-trace (format-string &rest args)
  "Append a timestamped line made from FORMAT-STRING and ARGS to the trace file.
Messages are not shown, and errors are ignored, so tracing does not disturb
the client. The file holds step names and sizes only, never screen content."
  (when w-emacs-remote-trace-file
    (ignore-errors
      (let ((inhibit-message t))
        (append-to-file
         (concat (format-time-string "%T.%3N ")
                 (apply #'format format-string args) "\n")
         nil w-emacs-remote-trace-file)))))

(defun w-emacs-remote-client--enqueue (proc message)
  "Pass MESSAGE from PROC to its handler, or queue it if there is none."
  (let ((handler (process-get proc 'w-emacs-remote-handler)))
    (if handler
        (funcall handler message)
      (process-put proc 'w-emacs-remote-inbox
                   (append (process-get proc 'w-emacs-remote-inbox)
                           (list message))))))

(defun w-emacs-remote-client--filter (proc chunk)
  "Split CHUNK from the server into lines, and handle each message."
  (condition-case err
      (let ((split (w-emacs-remote-protocol-split
                    (process-get proc 'w-emacs-remote-pending) chunk)))
        (process-put proc 'w-emacs-remote-pending (cdr split))
        (dolist (line (car split))
          (unless (string= line "")
            (w-emacs-remote-client--enqueue
             proc (w-emacs-remote-protocol-decode line)))))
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
  (w-emacs-remote-trace "start ssh tunnel")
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

(defun w-emacs-remote-client-stop-tunnel (proc)
  "Stop the tunnel PROC and forget its stderr buffer."
  (w-emacs-remote-trace "stop tunnel")
  (let ((buffer (process-get proc 'w-emacs-remote-stderr)))
    (when (process-live-p proc)
      (delete-process proc))
    (when (buffer-live-p buffer)
      (kill-buffer buffer))))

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
      (setq conn (w-emacs-remote-client-try-open local-port))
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

(defun w-emacs-remote-client-hello (proc &optional columns rows)
  "Send hello on PROC and return the server's welcome message.
COLUMNS and ROWS default to 80 and 24."
  (process-send-string
   proc (w-emacs-remote-protocol-encode
         (w-emacs-remote-protocol-hello w-emacs-remote-client-name
                                        (or columns 80) (or rows 24))))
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
  (w-emacs-remote-trace "close connection (live %s)" (process-live-p proc))
  (when (process-live-p proc)
    (ignore-errors
      (process-send-string
       proc (w-emacs-remote-protocol-encode
             (w-emacs-remote-protocol-bye "client closed"))))
    (delete-process proc)))

(provide 'w-emacs-remote-client)
;;; w-emacs-remote-client.el ends here
