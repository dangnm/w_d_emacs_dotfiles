;;; w-emacs-remote-server.el --- Server side  -*- lexical-binding: t; -*-

;;; Commentary:

;; The server listens on 127.0.0.1 only (architecture 5.1). Remote access
;; comes through an SSH local forward, which lands on this port.
;; Milestone M1: after hello, the server sends what a client needs to draw the
;; selected window and the minibuffer (w-emacs-remote-snapshot.el), and queues
;; key messages into the command loop (5.5). Ping and bye work as in M0.

;;; Code:

(require 'cl-lib)
(require 'w-emacs-remote-protocol)
(require 'w-emacs-remote-snapshot)

(defcustom w-emacs-remote-server-port 17853
  "Loopback port the server listens on (architecture D7)."
  :type 'integer
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-name (system-name)
  "Name the server reports in welcome."
  :type 'string
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-update-interval 0.02
  "Seconds to wait after a command before sending a snapshot (architecture 5.2).
Requests inside this interval are coalesced into one snapshot."
  :type 'number
  :group 'w-emacs-remote)

(defvar w-emacs-remote-server--listener nil
  "The listening process while the server runs, otherwise nil.")

(defvar w-emacs-remote-server--clients nil
  "Accepted client processes that are still open.")

(defvar w-emacs-remote-server--served 0
  "Number of clients accepted since the server last started.")

(defvar w-emacs-remote-server--timer nil
  "The pending snapshot timer, or nil.")

(defvar w-emacs-remote-server--hooks
  '((post-command-hook . w-emacs-remote-server--schedule)
    (window-scroll-functions . w-emacs-remote-server--schedule)
    (window-size-change-functions . w-emacs-remote-server--schedule))
  "Hooks that schedule a snapshot while the server listens.")

(defun w-emacs-remote-server--send (proc message)
  "Encode MESSAGE and send it to PROC."
  (process-send-string proc (w-emacs-remote-protocol-encode message)))

(defun w-emacs-remote-server--drop (proc)
  "Forget PROC and close its connection."
  (setq w-emacs-remote-server--clients
        (delq proc w-emacs-remote-server--clients))
  (delete-process proc))

(defun w-emacs-remote-server--refuse (proc reason)
  "Tell PROC why it is being closed, then close it."
  (when (process-live-p proc)
    (w-emacs-remote-server--send proc (w-emacs-remote-protocol-bye reason))
    (w-emacs-remote-server--drop proc)))

(defun w-emacs-remote-server--events-valid-p (wire)
  "Return non-nil if every event in WIRE, a vector, is an integer or a string."
  (cl-every (lambda (event) (or (integerp event) (stringp event)))
            (append wire nil)))

(defun w-emacs-remote-server--inject (wire)
  "Queue the key events in WIRE, a vector, after the ones already queued.
Strings name symbol events such as \"f5\". The command loop reads
`unread-command-events' in order (architecture 5.5, A3)."
  (setq unread-command-events
        (append unread-command-events
                (mapcar (lambda (event)
                          (if (stringp event) (intern event) event))
                        (append wire nil)))))

(defun w-emacs-remote-server--handle (proc message)
  "Act on MESSAGE, a decoded message from PROC."
  (let ((type (plist-get message :type))
        (greeted (process-get proc 'w-emacs-remote-greeted)))
    (cond
     ((and (not greeted) (equal type "hello"))
      (let ((problem (w-emacs-remote-protocol-version-problem
                      (plist-get message :version))))
        (if problem
            (w-emacs-remote-server--refuse proc problem)
          (process-put proc 'w-emacs-remote-greeted t)
          (process-put proc 'w-emacs-remote-sent nil)
          (w-emacs-remote-server--send
           proc (w-emacs-remote-protocol-welcome w-emacs-remote-name))
          (w-emacs-remote-server--schedule))))
     ((not greeted)
      (w-emacs-remote-server--refuse proc "expected hello first"))
     ((equal type "ping")
      (w-emacs-remote-server--send
       proc (w-emacs-remote-protocol-pong (plist-get message :timestamp))))
     ((equal type "key")
      (if (w-emacs-remote-server--events-valid-p (plist-get message :events))
          (w-emacs-remote-server--inject (plist-get message :events))
        (w-emacs-remote-server--refuse proc "bad key event")))
     ((equal type "bye")
      (w-emacs-remote-server--drop proc))
     (t
      (w-emacs-remote-server--refuse
       proc (format "unexpected message type: %s" type))))))

(defun w-emacs-remote-server--filter (proc chunk)
  "Split CHUNK from PROC into lines, and handle each complete line."
  (condition-case err
      (let ((split (w-emacs-remote-protocol-split
                    (process-get proc 'w-emacs-remote-pending) chunk)))
        (process-put proc 'w-emacs-remote-pending (cdr split))
        (dolist (line (car split))
          (when (process-live-p proc)
            (unless (string= line "")
              (w-emacs-remote-server--handle
               proc (w-emacs-remote-protocol-decode line))))))
    (w-emacs-remote-protocol-error
     (w-emacs-remote-server--refuse proc (cadr err)))))

(defun w-emacs-remote-server--sentinel (proc _event)
  "Forget PROC once its connection has ended."
  (unless (process-live-p proc)
    (setq w-emacs-remote-server--clients
          (delq proc w-emacs-remote-server--clients))))

(defun w-emacs-remote-server--accept (_listener client _message)
  "Set up CLIENT, a connection the listener has just accepted."
  (set-process-coding-system client 'utf-8 'utf-8)
  (set-process-query-on-exit-flag client nil)
  (process-put client 'w-emacs-remote-pending "")
  (set-process-filter client #'w-emacs-remote-server--filter)
  (set-process-sentinel client #'w-emacs-remote-server--sentinel)
  (push client w-emacs-remote-server--clients)
  (cl-incf w-emacs-remote-server--served))

;;; Snapshots

(defun w-emacs-remote-server--mirrored-clients ()
  "Return the open clients that have said hello."
  (cl-remove-if-not (lambda (proc)
                      (and (process-live-p proc)
                           (process-get proc 'w-emacs-remote-greeted)))
                    w-emacs-remote-server--clients))

(defun w-emacs-remote-server--schedule (&rest _)
  "Send a snapshot soon, if a client is mirroring.
Calls are coalesced, so a burst of commands makes one snapshot."
  (when (and (not w-emacs-remote-server--timer)
             (w-emacs-remote-server--mirrored-clients))
    (setq w-emacs-remote-server--timer
          (run-at-time w-emacs-remote-update-interval nil
                       #'w-emacs-remote-server--tick))))

(defun w-emacs-remote-server--send-changes (proc snapshot)
  "Send PROC the messages that bring it up to SNAPSHOT."
  (let ((result (w-emacs-remote-snapshot-messages
                 snapshot (process-get proc 'w-emacs-remote-sent))))
    (process-put proc 'w-emacs-remote-sent (cdr result))
    (dolist (message (car result))
      (w-emacs-remote-server--send proc message))))

(defun w-emacs-remote-server--tick ()
  "Take one snapshot and send each mirroring client what changed."
  (setq w-emacs-remote-server--timer nil)
  (let ((clients (w-emacs-remote-server--mirrored-clients)))
    (when clients
      (condition-case err
          (progn
            (redisplay)
            (let ((snapshot (w-emacs-remote-snapshot-take)))
              (dolist (proc clients)
                (w-emacs-remote-server--send-changes proc snapshot))))
        (error
         (message "w_emacs_remote: snapshot failed: %s"
                  (error-message-string err)))))))

;;; Start and stop

(defun w-emacs-remote-server-stop ()
  "Close the listener and every open client, and stop mirroring."
  (interactive)
  (dolist (hook w-emacs-remote-server--hooks)
    (remove-hook (car hook) (cdr hook)))
  (when w-emacs-remote-server--timer
    (cancel-timer w-emacs-remote-server--timer)
    (setq w-emacs-remote-server--timer nil))
  (mapc #'delete-process w-emacs-remote-server--clients)
  (setq w-emacs-remote-server--clients nil)
  (when w-emacs-remote-server--listener
    (delete-process w-emacs-remote-server--listener)
    (setq w-emacs-remote-server--listener nil)))

(defun w-emacs-remote-server-start (&optional port)
  "Listen on 127.0.0.1 at PORT and return the listening process.
PORT defaults to `w-emacs-remote-server-port'. Port 0 picks a free port;
read it back with (process-contact LISTENER :service)."
  (w-emacs-remote-server-stop)
  (setq w-emacs-remote-server--served 0)
  (setq w-emacs-remote-server--listener
        (make-network-process
         :name "w-emacs-remote-server"
         :server t
         :host "127.0.0.1"
         :service (if (eql port 0) t (or port w-emacs-remote-server-port))
         :noquery t
         :log #'w-emacs-remote-server--accept))
  (dolist (hook w-emacs-remote-server--hooks)
    (add-hook (car hook) (cdr hook)))
  w-emacs-remote-server--listener)

(defun w-emacs-remote-server-serve-once (port &optional timeout)
  "Serve on PORT until one client has connected and gone, or TIMEOUT seconds.
Print a \"ready on N\" line once listening, where N is the port in use.
Used by the two-process test in w-emacs-remote-tests.el."
  (let* ((listener (w-emacs-remote-server-start port))
         (deadline (+ (float-time) (or timeout 60))))
    (message "w-emacs-remote-server ready on %d"
             (process-contact listener :service))
    (while (and (< (float-time) deadline)
                (or (= w-emacs-remote-server--served 0)
                    w-emacs-remote-server--clients))
      (accept-process-output nil 0.05))
    (w-emacs-remote-server-stop)))

;;;###autoload
(defun w-emacs-remote-server-listen ()
  "Start mirroring on 127.0.0.1 at `w-emacs-remote-server-port'."
  (interactive)
  (let ((listener (w-emacs-remote-server-start)))
    (message "w_emacs_remote: listening on 127.0.0.1:%d"
             (process-contact listener :service))))

(provide 'w-emacs-remote-server)
;;; w-emacs-remote-server.el ends here
