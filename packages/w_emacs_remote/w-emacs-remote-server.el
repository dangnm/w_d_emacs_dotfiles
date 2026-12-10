;;; w-emacs-remote-server.el --- Server side  -*- lexical-binding: t; -*-

;;; Commentary:

;; The server listens on 127.0.0.1 only (architecture 5.1). Remote access
;; comes through an SSH local forward, which lands on this port.
;; Milestone M1: after hello, the server sends what a client needs to draw the
;; selected window and the minibuffer (w-emacs-remote-snapshot.el), and queues
;; key messages into the command loop (5.5). Ping and bye work as in M0.
;; Milestone M4: hello and resize carry the client's frame size, and the
;; selected frame is resized to it (5.6, D2). The first size comes back when
;; the last mirroring client leaves. A new client replaces the one connected,
;; and the one replaced stops instead of reconnecting (N6).

;;; Code:

(require 'cl-lib)
(require 'w-emacs-remote-protocol)
(require 'w-emacs-remote-snapshot)
(require 'w-emacs-remote-client)

(defcustom w-emacs-remote-server-port 17853
  "Loopback port the server listens on (architecture D7)."
  :type 'integer
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-name (system-name)
  "Name the server reports in welcome, and advertises for search."
  :type 'string
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-advertise t
  "Advertise this server on the LAN while it listens, so search finds it (D10).
Turning it off hides the server from search. SSH and history are not affected."
  :type 'boolean
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-advertised-ssh-port 22
  "The SSH port that search reports for this server (architecture 6.8)."
  :type 'integer
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-advertised-name "w_emacs_remote server"
  "The name this server shows to search on the LAN.
It is not the computer name, which can contain a person's name. Set it to
the name you want the Mac to show, such as a short label."
  :type 'string
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-dns-sd "/usr/bin/dns-sd"
  "The dns-sd program that advertises the server on macOS."
  :type 'file
  :group 'w-emacs-remote)

(defvar w-emacs-remote-server--advertiser nil
  "The dns-sd process that advertises this server, or nil.")

(defcustom w-emacs-remote-update-interval 0.02
  "Seconds to wait after a command before sending a snapshot (architecture 5.2).
Requests inside this interval are coalesced into one snapshot."
  :type 'number
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-resize-server t
  "Resize this Emacs's frame to the client's size while a client is connected.
The first size is put back when the client leaves (architecture 5.6, D2)."
  :type 'boolean
  :group 'w-emacs-remote)

(defvar w-emacs-remote-server--listener nil
  "The listening process while the server runs, otherwise nil.")

(defvar w-emacs-remote-server--wake-pipe nil
  "The pipe process `w-emacs-remote-server--wake' writes to, or nil.")

(defvar w-emacs-remote-server--saved-size nil
  "(FRAME WIDTH HEIGHT FULLSCREEN) from before a client resized FRAME, or nil.
FULLSCREEN is the frame's `fullscreen' parameter then, such as `maximized'.")

(defvar w-emacs-remote-server--clients nil
  "Accepted client processes that are still open.")

(defvar w-emacs-remote-server--served 0
  "Number of clients accepted since the server last started.")

(defvar w-emacs-remote-server--timer nil
  "The pending snapshot timer, or nil.")


(defconst w-emacs-remote-server--echo-interval 0.1
  "Seconds between checks of the echo area while the server listens.")

(defvar w-emacs-remote-server--echo-timer nil
  "The repeating timer that watches the echo area, or nil.")

(defvar w-emacs-remote-server--echo-seen nil
  "The echo area text and minibuffer activity last seen by the watcher.")

(defvar w-emacs-remote-server--in-tick nil
  "Non-nil while a snapshot is being taken, so that its redisplay does not
schedule another one.")

(defvar w-emacs-remote-server--hooks
  '((post-command-hook . w-emacs-remote-server--schedule)
    (window-scroll-functions . w-emacs-remote-server--schedule)
    (window-size-change-functions . w-emacs-remote-server--schedule)
    ;; A text change made without a command, such as which-key's popup
    ;; appearing after an idle delay, must reach the client too.
    (after-change-functions . w-emacs-remote-server--schedule))
  "Hooks that schedule a snapshot while the server listens.")

(defcustom w-emacs-remote-server-window 32768
  "Most characters the server sends a client before the client acknowledges.
The client acknowledges what it has read. Messages beyond this wait in a queue,
so a client that stops reading cannot block the server's Emacs (flow control).
The socket's buffer must hold this many characters, and it does by default."
  :type 'integer
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-server-stall-timeout 15
  "Seconds a client may hold queued messages with no acknowledgement before a drop."
  :type 'number
  :group 'w-emacs-remote)

(defvar w-emacs-remote-server--watch-timer nil
  "The repeating timer that drops clients which stop reading, or nil.")

(defun w-emacs-remote-server--send-now (proc message)
  "Encode MESSAGE and send it to PROC at once, ahead of anything queued.
Used for the last message to a client, which must not wait."
  (process-send-string proc (w-emacs-remote-protocol-encode message)))

(defun w-emacs-remote-server--in-flight (proc)
  "Return how many characters sent to PROC it has not acknowledged yet."
  (- (or (process-get proc 'w-emacs-remote-flow-sent) 0)
     (or (process-get proc 'w-emacs-remote-flow-acked) 0)))

(defun w-emacs-remote-server--flush (proc)
  "Write queued messages to PROC while the window has room.
A message larger than the window waits until nothing is in flight, then goes
out, so it cannot hold up the queue."
  (let ((queue (process-get proc 'w-emacs-remote-flow-queue)))
    (while (and queue
                (process-live-p proc)
                (let ((in-flight (w-emacs-remote-server--in-flight proc))
                      (size (length (car queue))))
                  (or (zerop in-flight)
                      (<= (+ in-flight size) w-emacs-remote-server-window))))
      (let ((text (pop queue)))
        (process-put proc 'w-emacs-remote-flow-sent
                     (+ (or (process-get proc 'w-emacs-remote-flow-sent) 0)
                        (length text)))
        (process-send-string proc text)))
    (process-put proc 'w-emacs-remote-flow-queue queue)))

(defun w-emacs-remote-server--queue (proc text)
  "Send TEXT, an encoded message, to PROC after what is queued, as allowed."
  (unless (process-get proc 'w-emacs-remote-flow-queue)
    (process-put proc 'w-emacs-remote-flow-progress (float-time)))
  (process-put proc 'w-emacs-remote-flow-queue
               (append (process-get proc 'w-emacs-remote-flow-queue)
                       (list text)))
  (w-emacs-remote-server--flush proc))

(defun w-emacs-remote-server--send (proc message)
  "Encode MESSAGE and send it to PROC, through the flow-control window."
  (w-emacs-remote-server--queue proc (w-emacs-remote-protocol-encode message)))

(defun w-emacs-remote-server--acknowledge (proc received)
  "Record that PROC has read RECEIVED characters, and write what the window allows."
  (let ((sent (or (process-get proc 'w-emacs-remote-flow-sent) 0)))
    (when (and (integerp received)
               (> (min received sent)
                  (or (process-get proc 'w-emacs-remote-flow-acked) 0)))
      (process-put proc 'w-emacs-remote-flow-acked (min received sent))
      (process-put proc 'w-emacs-remote-flow-progress (float-time))
      (w-emacs-remote-server--flush proc))))

(defun w-emacs-remote-server--stalled-p (proc &optional now)
  "Return non-nil if PROC has queued messages and has been silent too long.
NOW is the time to check at; it defaults to the current time."
  (and (process-get proc 'w-emacs-remote-flow-queue)
       (> (- (or now (float-time))
             (or (process-get proc 'w-emacs-remote-flow-progress) 0))
          w-emacs-remote-server-stall-timeout)))

(defun w-emacs-remote-server--watch-clients (&optional now)
  "Drop each client that has stopped reading. NOW is the time to check at."
  (dolist (proc (copy-sequence w-emacs-remote-server--clients))
    (when (w-emacs-remote-server--stalled-p proc now)
      (w-emacs-remote-server--drop proc))))

(defun w-emacs-remote-server--size-valid-p (columns rows)
  "Return non-nil if COLUMNS and ROWS, from a client, are a sane frame size."
  (and (integerp columns) (integerp rows)
       (<= 1 columns 1000) (<= 1 rows 1000)))

(defun w-emacs-remote-server--fit (columns rows)
  "Resize the selected frame to COLUMNS by ROWS, remembering its first state.
A maximized frame is made normal first, because macOS ignores a size change
while the frame is maximized. It is maximized again when the client leaves.
Does nothing when `w-emacs-remote-resize-server' is nil."
  (when w-emacs-remote-resize-server
    (let* ((frame (selected-frame))
           (fullscreen (frame-parameter frame 'fullscreen)))
      (unless w-emacs-remote-server--saved-size
        (setq w-emacs-remote-server--saved-size
              (list frame (frame-width frame) (frame-height frame) fullscreen)))
      (when fullscreen
        (set-frame-parameter frame 'fullscreen nil))
      (set-frame-size frame columns rows))))

(defun w-emacs-remote-server--restore-size ()
  "Put back the frame state that `w-emacs-remote-server--fit' saved, if any.
A frame that was maximized is maximized again, which sets its own size."
  (when w-emacs-remote-server--saved-size
    (pcase-let ((`(,frame ,width ,height ,fullscreen)
                 w-emacs-remote-server--saved-size))
      (setq w-emacs-remote-server--saved-size nil)
      (when (frame-live-p frame)
        (if fullscreen
            (set-frame-parameter frame 'fullscreen fullscreen)
          (set-frame-size frame width height))))))

(defun w-emacs-remote-server--release (proc)
  "Forget PROC. When no mirroring client is left, restore the frame size."
  (let ((greeted (process-get proc 'w-emacs-remote-greeted)))
    (setq w-emacs-remote-server--clients
          (delq proc w-emacs-remote-server--clients))
    (when (and greeted (not (w-emacs-remote-server--mirrored-clients)))
      (w-emacs-remote-server--restore-size))))

(defun w-emacs-remote-server--drop (proc)
  "Close PROC's connection and forget it."
  (delete-process proc)
  (w-emacs-remote-server--release proc))

(defun w-emacs-remote-server--refuse (proc reason)
  "Tell PROC why it is being closed, then close it."
  (when (process-live-p proc)
    (w-emacs-remote-server--send-now proc (w-emacs-remote-protocol-bye reason))
    (w-emacs-remote-server--drop proc)))

(defun w-emacs-remote-server--displace (proc reason)
  "Close PROC, telling it REASON, without restoring the frame size.
The client that replaces PROC sets the size next, so the size saved from
before the first client must be kept."
  (when (process-live-p proc)
    (w-emacs-remote-server--send-now proc (w-emacs-remote-protocol-bye reason)))
  (setq w-emacs-remote-server--clients
        (delq proc w-emacs-remote-server--clients))
  (delete-process proc))

(defun w-emacs-remote-server--replace-others (proc)
  "Close every other mirroring client, so the newest one wins (N6).
A client that is closed is told why, and it stops instead of reconnecting."
  (dolist (other (w-emacs-remote-server--mirrored-clients))
    (unless (eq other proc)
      (w-emacs-remote-server--displace other "replaced by a newer client"))))

(defun w-emacs-remote-server--events-valid-p (wire)
  "Return non-nil if every event in WIRE, a vector, is an integer or a string."
  (cl-every (lambda (event) (or (integerp event) (stringp event)))
            (append wire nil)))

(defvar w-emacs-remote-server--wake-pending nil
  "Non-nil while a wake byte has been sent and its echo has not arrived yet.")

(defun w-emacs-remote-server--wake-read (_proc _chunk)
  "Filter of the wake process. The echo of a wake byte has arrived, so the
next wake may send another."
  (setq w-emacs-remote-server--wake-pending nil))

(defun w-emacs-remote-server--wake ()
  "Send one byte to a child that echoes it, so Emacs's wait for input returns.
Emacs checks `unread-command-events' only after that wait returns, and a process
filter runs after that check. Without this, the queued keys wait until the next
key or timer. The echo is ignored apart from clearing the pending flag.
Only one byte is sent at a time. A pipe that nothing reads fills after 512
bytes, and then a write hangs Emacs. The child is `cat' over a pipe, not a
pty, so the echo comes back at once and the pipe never fills."
  (unless (and w-emacs-remote-server--wake-pipe
               (process-live-p w-emacs-remote-server--wake-pipe))
    (let ((process-connection-type nil))
      (setq w-emacs-remote-server--wake-pipe
            (start-process "w-emacs-remote-wake" nil "/bin/cat")))
    (let ((proc w-emacs-remote-server--wake-pipe))
      (set-process-coding-system proc 'no-conversion 'no-conversion)
      (set-process-query-on-exit-flag proc nil)
      (set-process-filter proc #'w-emacs-remote-server--wake-read))
    (setq w-emacs-remote-server--wake-pending nil))
  (unless w-emacs-remote-server--wake-pending
    (setq w-emacs-remote-server--wake-pending t)
    (process-send-string w-emacs-remote-server--wake-pipe "w")))

(defun w-emacs-remote-server--inject (wire)
  "Queue the key events in WIRE, a vector, after the ones already queued.
Strings name symbol events such as \"f5\". Each event is queued as a pair
of t and the event, so the command loop records it as part of the current
key sequence, which which-key and the echo area need. Then the loop is
woken (architecture 5.5, A3)."
  (setq unread-command-events
        (append unread-command-events
                (mapcar (lambda (event)
                          (cons t (if (stringp event) (intern event) event)))
                        (append wire nil))))
  (w-emacs-remote-server--wake))

(defun w-emacs-remote-server--handle (proc message)
  "Act on MESSAGE, a decoded message from PROC."
  (let ((type (plist-get message :type))
        (greeted (process-get proc 'w-emacs-remote-greeted)))
    (cond
     ((and (not greeted) (equal type "hello"))
      (let ((problem (or (w-emacs-remote-protocol-version-problem
                          (plist-get message :version))
                         (and (not (w-emacs-remote-server--size-valid-p
                                    (plist-get message :columns)
                                    (plist-get message :rows)))
                              "bad frame size in hello"))))
        (if problem
            (w-emacs-remote-server--refuse proc problem)
          (w-emacs-remote-server--replace-others proc)
          (process-put proc 'w-emacs-remote-greeted t)
          (process-put proc 'w-emacs-remote-sent nil)
          (process-put proc 'w-emacs-remote-features
                       (append (plist-get message :features) nil))
          (w-emacs-remote-server--send
           proc (w-emacs-remote-protocol-welcome w-emacs-remote-name))
          (w-emacs-remote-server--fit (plist-get message :columns)
                                      (plist-get message :rows))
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
     ((equal type "resize")
      (if (w-emacs-remote-server--size-valid-p (plist-get message :columns)
                                               (plist-get message :rows))
          (w-emacs-remote-server--fit (plist-get message :columns)
                                      (plist-get message :rows))
        (w-emacs-remote-server--refuse proc "bad frame size in resize")))
     ((equal type "ack")
      (w-emacs-remote-server--acknowledge proc (plist-get message :received)))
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
    (w-emacs-remote-server--release proc)))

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

(defcustom w-emacs-remote-max-updates-per-second 12
  "Most screen updates per second the server sends a mirroring client.
Keys are still handled as they arrive. Updates that come too fast are merged, so
a held key does not queue one full screen update per key. 0 means no limit."
  :type 'number
  :group 'w-emacs-remote)

(defvar w-emacs-remote-server--last-tick nil
  "The `float-time' when the last snapshot was taken, or nil.")

(defun w-emacs-remote-server--tick-delay (now last)
  "Return the seconds from NOW until the next snapshot, given the LAST one.
Never sooner than `w-emacs-remote-update-interval', and never more often than
`w-emacs-remote-max-updates-per-second'."
  (if (null last)
      w-emacs-remote-update-interval
    (let ((gap (if (> w-emacs-remote-max-updates-per-second 0)
                   (/ 1.0 w-emacs-remote-max-updates-per-second)
                 0)))
      (max w-emacs-remote-update-interval (- (+ last gap) now)))))

(defun w-emacs-remote-server--schedule (&rest _)
  "Send a snapshot soon, if a client is mirroring.
Calls are coalesced, so a burst of commands makes one snapshot."
  (when (and (not w-emacs-remote-server--timer)
             (not w-emacs-remote-server--in-tick)
             (w-emacs-remote-server--mirrored-clients))
    (setq w-emacs-remote-server--timer
          (run-at-time (w-emacs-remote-server--tick-delay
                        (float-time) w-emacs-remote-server--last-tick)
                       nil #'w-emacs-remote-server--tick))))

(defun w-emacs-remote-server--send-changes (proc snapshot)
  "Send PROC the messages that bring it up to SNAPSHOT."
  (let ((result (w-emacs-remote-snapshot-messages
                 snapshot (process-get proc 'w-emacs-remote-sent)
                 (process-get proc 'w-emacs-remote-features))))
    (process-put proc 'w-emacs-remote-sent (cdr result))
    (dolist (message (car result))
      (w-emacs-remote-server--send proc message))))

(defun w-emacs-remote-server--tick ()
  "Take one snapshot and send each mirroring client what changed."
  (setq w-emacs-remote-server--timer nil)
  (setq w-emacs-remote-server--last-tick (float-time))
  (let ((clients (w-emacs-remote-server--mirrored-clients)))
    (when clients
      (let ((w-emacs-remote-server--in-tick t))
        (condition-case err
            (progn
              (redisplay)
              (let ((snapshot (w-emacs-remote-snapshot-take)))
                (dolist (proc clients)
                  (w-emacs-remote-server--send-changes proc snapshot))))
          (error
           (message "w_emacs_remote: snapshot failed: %s"
                    (error-message-string err))))))))

;;; Start and stop

(defun w-emacs-remote-server--watch-echo ()
  "Schedule a snapshot when the echo area changes.
The echo area's text is not in a buffer, so no change hook sees it. The prefix
hint (such as \"SPC-\") and messages appear this way. Only the text and whether
the minibuffer is in use are compared, so face changes do not count."
  (let ((seen (cons (current-message) (and (active-minibuffer-window) t))))
    (unless (equal seen w-emacs-remote-server--echo-seen)
      (setq w-emacs-remote-server--echo-seen seen)
      (w-emacs-remote-server--schedule))))

(defun w-emacs-remote-server-stop ()
  "Close the listener and every open client, and stop mirroring."
  (interactive)
  (dolist (hook w-emacs-remote-server--hooks)
    (remove-hook (car hook) (cdr hook)))
  (when w-emacs-remote-server--timer
    (cancel-timer w-emacs-remote-server--timer)
    (setq w-emacs-remote-server--timer nil))
  (when w-emacs-remote-server--watch-timer
    (cancel-timer w-emacs-remote-server--watch-timer)
    (setq w-emacs-remote-server--watch-timer nil))
  (when w-emacs-remote-server--echo-timer
    (cancel-timer w-emacs-remote-server--echo-timer)
    (setq w-emacs-remote-server--echo-timer nil
          w-emacs-remote-server--echo-seen nil))
  (mapc #'delete-process w-emacs-remote-server--clients)
  (setq w-emacs-remote-server--clients nil)
  (w-emacs-remote-server--restore-size)
  (when w-emacs-remote-server--listener
    (delete-process w-emacs-remote-server--listener)
    (setq w-emacs-remote-server--listener nil))
  (when w-emacs-remote-server--wake-pipe
    (delete-process w-emacs-remote-server--wake-pipe)
    (setq w-emacs-remote-server--wake-pipe nil))
  (w-emacs-remote-server--unadvertise))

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
  (setq w-emacs-remote-server--echo-timer
        (run-at-time w-emacs-remote-server--echo-interval
                     w-emacs-remote-server--echo-interval
                     #'w-emacs-remote-server--watch-echo))
  (setq w-emacs-remote-server--watch-timer
        (run-at-time 2 2 #'w-emacs-remote-server--watch-clients))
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

(defun w-emacs-remote-server--advertise-name ()
  "Return `w-emacs-remote-advertised-name', without control characters."
  (replace-regexp-in-string "[[:cntrl:]]" ""
                            (format "%s" w-emacs-remote-advertised-name)))

(defun w-emacs-remote-server--advertise-args (name port)
  "Return the dns-sd arguments that advertise NAME on PORT, with version and name."
  (list "-R" name "_w-emacs-remote._tcp" "local" (number-to-string port)
        (format "version=%d" w-emacs-remote-protocol-version)
        (concat "name=" name)))

(defun w-emacs-remote-server--unadvertise ()
  "Stop advertising this server on the LAN, if it is."
  (when (process-live-p w-emacs-remote-server--advertiser)
    (delete-process w-emacs-remote-server--advertiser))
  (setq w-emacs-remote-server--advertiser nil))

(defun w-emacs-remote-server--advertise ()
  "Advertise this server on the LAN with dns-sd, if enabled and available (D10).
Return non-nil if it started."
  (w-emacs-remote-server--unadvertise)
  (when (and w-emacs-remote-advertise
             (file-executable-p w-emacs-remote-dns-sd))
    (let* ((process-connection-type nil)
           (process (apply #'start-process "w-emacs-remote-advertise" nil
                           w-emacs-remote-dns-sd
                           (w-emacs-remote-server--advertise-args
                            (w-emacs-remote-server--advertise-name)
                            w-emacs-remote-advertised-ssh-port))))
      (set-process-query-on-exit-flag process nil)
      (set-process-filter process #'ignore)
      (setq w-emacs-remote-server--advertiser process)
      t)))

;;; Quitting

(defcustom w-emacs-remote-server-protect-quit t
  "Refuse to quit this Emacs while a client is connected to it.
This also covers a quit key sent from the client, such as C-x C-c in its remote
window. Stop the server first (M-x w-emacs-remote-server-stop). Set this to nil
to allow quitting."
  :type 'boolean
  :group 'w-emacs-remote)

(defun w-emacs-remote-server--quit-blocked-p ()
  "Return why quitting is refused now, or nil if quitting is allowed."
  (when (and w-emacs-remote-server-protect-quit
             (w-emacs-remote-server--mirrored-clients))
    "a client is connected: stop the server first"))

(defun w-emacs-remote-server--query-quit ()
  "Return nil to refuse quitting while a client is connected.
Used by `kill-emacs-query-functions'."
  (let ((reason (w-emacs-remote-server--quit-blocked-p)))
    (when reason
      (message "w_emacs_remote: not quitting Emacs: %s" reason))
    (not reason)))

(defun w-emacs-remote-server--guard-kill-emacs (&rest _)
  "Stop `kill-emacs' while a client is connected.
`kill-emacs' does not run the query functions, so this advice does it."
  (let ((reason (w-emacs-remote-server--quit-blocked-p)))
    (when reason
      (user-error "w_emacs_remote: not quitting Emacs: %s" reason))))

(add-hook 'kill-emacs-query-functions #'w-emacs-remote-server--query-quit)
(advice-add 'kill-emacs :before #'w-emacs-remote-server--guard-kill-emacs)

;;;###autoload
(defun w-emacs-remote-server-listen ()
  "Start mirroring on 127.0.0.1 at `w-emacs-remote-server-port', and advertise it."
  (interactive)
  (let ((listener (w-emacs-remote-server-start)))
    (w-emacs-remote-server--advertise)
    (message "w_emacs_remote: listening on 127.0.0.1:%d%s"
             (process-contact listener :service)
             (if (process-live-p w-emacs-remote-server--advertiser)
                 ", advertised on the LAN"
               ""))))

(provide 'w-emacs-remote-server)
;;; w-emacs-remote-server.el ends here
