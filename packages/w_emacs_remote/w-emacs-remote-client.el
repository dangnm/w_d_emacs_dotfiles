;;; w-emacs-remote-client.el --- Client side  -*- lexical-binding: t; -*-

;;; Commentary:

;; Connects to a server on 127.0.0.1. In milestone M4 the port will be the
;; local end of an SSH tunnel. Each connection keeps a queue of decoded
;; messages. The wait helpers take the first message of a given type, which M0
;; needs for hello and ping. Once a handler is set (M1, the mirror), each
;; message goes to the handler as it arrives.

;;; Code:

(require 'seq)
(require 'w-emacs-remote-protocol)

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
  "Say bye on PROC, then close it."
  (when (process-live-p proc)
    (process-send-string
     proc (w-emacs-remote-protocol-encode
           (w-emacs-remote-protocol-bye "client closed")))
    (delete-process proc)))

(provide 'w-emacs-remote-client)
;;; w-emacs-remote-client.el ends here
