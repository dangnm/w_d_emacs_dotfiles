;;; w-emacs-remote-tests.el --- ERT tests  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run from the package folder:
;;   emacs -Q --batch -L . -l w-emacs-remote-tests.el \
;;     -f ert-run-tests-batch-and-exit
;;
;; The last test starts a second Emacs process as the server, so it needs the
;; emacs binary that is running the tests.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'w-emacs-remote-protocol)
(require 'w-emacs-remote-server)
(require 'w-emacs-remote-client)
(require 'w-emacs-remote-snapshot)
(require 'w-emacs-remote-platform)
(require 'w-emacs-remote-history)
(require 'hl-line)
(require 'paren)
(require 'w-emacs-remote-mirror)

;;; Helpers

(defun w-emacs-remote-test--wait-until (predicate timeout)
  "Run the event loop until PREDICATE returns non-nil or TIMEOUT seconds pass.
Return the value of PREDICATE at the end."
  (let ((deadline (+ (float-time) timeout)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(defmacro w-emacs-remote-test-with-server (port-var &rest body)
  "Run BODY with a server on a free loopback port, bound to PORT-VAR."
  (declare (indent 1))
  `(let ((w-emacs-remote-test--listener (w-emacs-remote-server-start 0)))
     (let ((,port-var
            (process-contact w-emacs-remote-test--listener :service)))
       (unwind-protect
           (progn ,@body)
         (w-emacs-remote-server-stop)))))

(defun w-emacs-remote-test--send-raw (proc message)
  "Send MESSAGE, a plist, to PROC as one line."
  (process-send-string proc (w-emacs-remote-protocol-encode message)))

;;; Protocol: pure functions, no sockets

(ert-deftest w-emacs-remote-protocol-round-trip ()
  (let* ((line (w-emacs-remote-protocol-encode
                (w-emacs-remote-protocol-hello "c\nlient café" 80 24)))
         (msg (w-emacs-remote-protocol-decode
               (string-remove-suffix "\n" line))))
    (should (string-suffix-p "\n" line))
    (should (= 1 (cl-count ?\n line)))
    (should (equal (plist-get msg :type) "hello"))
    (should (equal (plist-get msg :client) "c\nlient café"))
    (should (= (plist-get msg :columns) 80))
    (should (= (plist-get msg :rows) 24))
    (should (= (plist-get msg :version) w-emacs-remote-protocol-version))))

(ert-deftest w-emacs-remote-protocol-split-joins-chunks ()
  (let* ((first (w-emacs-remote-protocol-split "" "{\"type\":\"pi"))
         (second (w-emacs-remote-protocol-split
                  (cdr first)
                  "ng\"}\n{\"type\":\"pong\"}\n{\"ty")))
    (should (null (car first)))
    (should (equal (car second)
                   '("{\"type\":\"ping\"}" "{\"type\":\"pong\"}")))
    (should (equal (cdr second) "{\"ty"))))

(ert-deftest w-emacs-remote-protocol-decode-rejects-bad-input ()
  (dolist (bad '("not json" "[1,2]" "{}" "{\"type\":3}" "\"hello\""))
    (should-error (w-emacs-remote-protocol-decode bad)
                  :type 'w-emacs-remote-protocol-error)))

(ert-deftest w-emacs-remote-protocol-split-limits-line-size ()
  (let ((big (make-string (1+ w-emacs-remote-protocol-max-line-bytes) ?a)))
    (should-error (w-emacs-remote-protocol-split "" big)
                  :type 'w-emacs-remote-protocol-error)
    (should-error (w-emacs-remote-protocol-split "" (concat big "\n"))
                  :type 'w-emacs-remote-protocol-error)))

(ert-deftest w-emacs-remote-protocol-version-check ()
  (should-not (w-emacs-remote-protocol-version-problem
               w-emacs-remote-protocol-version))
  (should (string-match-p "version mismatch"
                          (w-emacs-remote-protocol-version-problem 99)))
  (should (string-match-p "version mismatch"
                          (w-emacs-remote-protocol-version-problem nil))))

;;; Server and client in one Emacs process

(ert-deftest w-emacs-remote-server-listens-on-loopback-only ()
  (w-emacs-remote-test-with-server port
    (let ((local (append (process-contact w-emacs-remote-test--listener :local)
                         nil)))
      (should (equal (butlast local) '(127 0 0 1)))
      (should (= (car (last local)) port)))))

(ert-deftest w-emacs-remote-handshake-and-ping-in-process ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (let ((welcome (w-emacs-remote-client-hello client)))
            (should (equal (plist-get welcome :type) "welcome"))
            (should (= (plist-get welcome :version)
                       w-emacs-remote-protocol-version))
            (should (equal (plist-get welcome :server) w-emacs-remote-name))
            (should (numberp (w-emacs-remote-client-ping client)))
            (w-emacs-remote-client-close client)
            (should (w-emacs-remote-test--wait-until
                     (lambda () (null w-emacs-remote-server--clients)) 2)))
        (when (process-live-p client) (delete-process client))))))

(ert-deftest w-emacs-remote-version-mismatch-is-refused-with-reason ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (progn
            (w-emacs-remote-test--send-raw
             client (list :type "hello" :version 99 :client "old"
                          :columns 80 :rows 24))
            (let ((bye (w-emacs-remote-client--await client "bye")))
              (should (string-match-p "version mismatch"
                                      (plist-get bye :reason)))))
        (when (process-live-p client) (delete-process client))))))

(ert-deftest w-emacs-remote-ping-before-hello-is-refused ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (progn
            (w-emacs-remote-test--send-raw
             client (w-emacs-remote-protocol-ping 1))
            (let ((bye (w-emacs-remote-client--await client "bye")))
              (should (equal (plist-get bye :reason) "expected hello first"))))
        (when (process-live-p client) (delete-process client))))))

(ert-deftest w-emacs-remote-malformed-line-closes-connection ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (progn
            (process-send-string client "not json\n")
            (let ((bye (w-emacs-remote-client--await client "bye")))
              (should (string-prefix-p "bad JSON" (plist-get bye :reason)))))
        (when (process-live-p client) (delete-process client))))))

(ert-deftest w-emacs-remote-unknown-type-closes-connection ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (progn
            (w-emacs-remote-client-hello client)
            (w-emacs-remote-test--send-raw client (list :type "frobnicate"))
            (let ((bye (w-emacs-remote-client--await client "bye")))
              (should (equal (plist-get bye :reason)
                             "unexpected message type: frobnicate"))))
        (when (process-live-p client) (delete-process client))))))

;;; Two Emacs processes: the M0 acceptance test

(defun w-emacs-remote-test--start-server-process ()
  "Start a child Emacs that serves once on a free port.
Return (PROCESS . BUFFER). The child prints its port when it is ready."
  (let* ((buffer (generate-new-buffer " *w-emacs-remote-test-server*"))
         (dir (file-name-directory (locate-library "w-emacs-remote-server")))
         (emacs (expand-file-name invocation-name invocation-directory))
         (process
          (make-process
           :name "w-emacs-remote-test-server"
           :buffer buffer
           :connection-type 'pipe
           :noquery t
           :command (list emacs "-Q" "--batch" "-L" dir
                          "--eval" "(progn (require 'w-emacs-remote-server) \
(w-emacs-remote-server-serve-once 0 60))"))))
    (cons process buffer)))

(defun w-emacs-remote-test--child-port (buffer)
  "Wait until the child in BUFFER reports its port, and return the port."
  (unless (w-emacs-remote-test--wait-until
           (lambda ()
             (with-current-buffer buffer
               (string-match-p "ready on [0-9]+" (buffer-string))))
           20)
    (error "server child did not start: %s"
           (with-current-buffer buffer (buffer-string))))
  (with-current-buffer buffer
    (string-match "ready on \\([0-9]+\\)" (buffer-string))
    (string-to-number (match-string 1 (buffer-string)))))

(ert-deftest w-emacs-remote-loopback-two-processes-ping-under-5ms ()
  (let* ((started (w-emacs-remote-test--start-server-process))
         (server (car started))
         (buffer (cdr started))
         (client nil))
    (unwind-protect
        (let ((port (w-emacs-remote-test--child-port buffer)))
          (setq client (w-emacs-remote-client-open port))
          (should (equal (plist-get (w-emacs-remote-client-hello client)
                                    :type)
                         "welcome"))
          (let* ((times (cl-loop repeat 200
                                 collect (* 1000.0
                                            (w-emacs-remote-client-ping
                                             client))))
                 (sorted (sort (copy-sequence times) #'<))
                 (median (nth 100 sorted))
                 (p95 (nth 190 sorted))
                 (worst (car (last sorted))))
            (message "loopback ping, 200 round trips (ms): \
median %.3f p95 %.3f max %.3f"
                     median p95 worst)
            (should (< median 5.0))))
      (when client (w-emacs-remote-client-close client))
      (let ((exited (w-emacs-remote-test--wait-until
                     (lambda () (not (process-live-p server))) 10)))
        (unless exited (delete-process server))
        (should exited)
        (should (equal (process-exit-status server) 0)))
      (kill-buffer buffer))))

;;; M1: keys, snapshot, delta, and the mirror renderer

(defun w-emacs-remote-test--show (text)
  "Show a buffer holding TEXT in the selected window, at the top. Return it."
  (let ((buffer (get-buffer-create " *w-emacs-remote-test-screen*")))
    (set-window-buffer (selected-window) buffer)
    (with-current-buffer buffer
      (remove-overlays)
      (erase-buffer)
      (insert text)
      (goto-char (point-min)))
    (set-window-start (selected-window) (point-min))
    (set-window-point (selected-window) (point-min))
    buffer))

(defun w-emacs-remote-test--wire (message)
  "Return MESSAGE after encoding and decoding, as the other side reads it."
  (w-emacs-remote-protocol-decode
   (string-remove-suffix "\n" (w-emacs-remote-protocol-encode message))))

(defun w-emacs-remote-test--text-row (snapshot index)
  "Return row INDEX of the text window in SNAPSHOT, as (TEXT . RUNS)."
  (nth index (plist-get (nth 0 (plist-get snapshot :windows)) :rows)))

(ert-deftest w-emacs-remote-protocol-key-round-trip ()
  (let* ((line (w-emacs-remote-protocol-encode
                (w-emacs-remote-protocol-key '(24 "f5" 134217848))))
         (msg (w-emacs-remote-protocol-decode
               (string-remove-suffix "\n" line))))
    (should (equal (plist-get msg :type) "key"))
    (should (equal (append (plist-get msg :events) nil)
                   '(24 "f5" 134217848)))))

(ert-deftest w-emacs-remote-snapshot-expands-tabs-wide-and-control-chars ()
  (save-window-excursion
    (w-emacs-remote-test--show "ab\tc\n中x\n\x01y\n")
    (set-window-point (selected-window) 4)
    (let* ((snapshot (w-emacs-remote-snapshot-take))
           (text-window (nth 0 (plist-get snapshot :windows))))
      (should (= (length (plist-get text-window :rows))
                 (window-total-height (selected-window))))
      (should (equal (car (w-emacs-remote-test--text-row snapshot 0))
                     "ab      c"))
      (should (equal (car (w-emacs-remote-test--text-row snapshot 1))
                     "中x"))
      (should (equal (car (w-emacs-remote-test--text-row snapshot 2))
                     "^Ay"))
      (should (equal (plist-get text-window :cursor) '(8 . 0))))))

(ert-deftest w-emacs-remote-snapshot-faces-and-invisible-text ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "abcd")))
      (with-current-buffer buffer
        (put-text-property 2 3 'face 'bold)
        (put-text-property 3 4 'invisible t))
      (let* ((row (w-emacs-remote-test--text-row
                   (w-emacs-remote-snapshot-take) 0))
             (bold (nth 1 (cdr row))))
        (should (equal (car row) "abd"))
        (should (= (nth 0 bold) 1))
        (should (= (nth 1 bold) 1))
        (should (equal (cdr (assq :weight (nth 2 bold))) "bold"))))))

(ert-deftest w-emacs-remote-snapshot-sends-only-changed-rows ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "one\ntwo\nthree")))
      (let* ((first (w-emacs-remote-snapshot-messages
                     (w-emacs-remote-snapshot-take) nil))
             (types (mapcar (lambda (message) (plist-get message :type))
                            (car first))))
        (should (member "layout" types))
        (should (member "lines" types))
        (should (member "cursor" types))
        (should (null (car (w-emacs-remote-snapshot-messages
                            (w-emacs-remote-snapshot-take) (cdr first)))))
        (with-current-buffer buffer
          (save-excursion
            (goto-char (point-min))
            (forward-line 1)
            (delete-region (point) (line-end-position))
            (insert "TWO")))
        (let* ((changed (w-emacs-remote-snapshot-messages
                         (w-emacs-remote-snapshot-take) (cdr first)))
               (lines (cl-remove-if-not
                       (lambda (message)
                         (equal (plist-get message :type) "lines"))
                       (car changed))))
          (should (= (length (car changed)) 1))
          (should (= (plist-get (car lines) :start) 1))
          (should (equal (plist-get (aref (plist-get (car lines) :lines) 0)
                                    :text)
                         "TWO")))))))

(ert-deftest w-emacs-remote-mirror-draws-snapshot-and-cursor ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "ab\tc\n中x\n")))
      (with-current-buffer buffer
        (put-text-property 2 3 'face 'bold))
      (set-window-point (selected-window) 4)
      (let* ((snapshot (w-emacs-remote-snapshot-take))
             (text-id (plist-get (nth 0 (plist-get snapshot :windows)) :id))
             (session (make-w-emacs-remote-mirror-session :port 17853)))
        (unwind-protect
            (progn
              (dolist (message (car (w-emacs-remote-snapshot-messages
                                     snapshot nil)))
                (w-emacs-remote-mirror--handle
                 session (w-emacs-remote-test--wire message)))
              (with-current-buffer
                  (w-emacs-remote-mirror--buffer session text-id)
                (should (= (line-number-at-pos) 1))
                (should (= (current-column) 8))
                (goto-char (point-min))
                (should (equal (buffer-substring-no-properties
                                (line-beginning-position) (line-end-position))
                               "ab      c"))
                (forward-line 1)
                (should (equal (buffer-substring-no-properties
                                (line-beginning-position) (line-end-position))
                               "中x"))
                (goto-char (point-min))
                (forward-char 1)
                (should (eq (face-attribute (get-text-property (point) 'face)
                                            :weight nil t)
                            'bold))))
          (dolist (entry (w-emacs-remote-mirror-session-buffers session))
            (kill-buffer (cdr entry))))))))

(ert-deftest w-emacs-remote-keys-reach-command-loop-in-order ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (let ((unread-command-events nil))
            (w-emacs-remote-client-hello client)
            (process-send-string
             client (w-emacs-remote-protocol-encode
                     (w-emacs-remote-protocol-key '(97 "f5" 24))))
            (should (w-emacs-remote-test--wait-until
                     (lambda () (= (length unread-command-events) 3)) 2))
            (should (equal unread-command-events
                           '((t . 97) (t . f5) (t . 24)))))
        (when (process-live-p client) (delete-process client))))))

(ert-deftest w-emacs-remote-server-sends-screen-to-mirror-after-hello ()
  (save-window-excursion
    (w-emacs-remote-test--show "hello mirror")
    (w-emacs-remote-test-with-server port
      (let* ((client (w-emacs-remote-client-open port))
             (session (make-w-emacs-remote-mirror-session :proc client
                                                          :port port)))
        (unwind-protect
            (progn
              (w-emacs-remote-client-hello client)
              (w-emacs-remote-client-set-handler
               client (lambda (message)
                        (w-emacs-remote-mirror--handle session message)))
              (should (w-emacs-remote-test--wait-until
                       (lambda ()
                         (cl-some (lambda (entry)
                                    (with-current-buffer (cdr entry)
                                      (string-prefix-p "hello mirror"
                                                       (buffer-string))))
                                  (w-emacs-remote-mirror-session-buffers
                                   session)))
                       2)))
          (when (process-live-p client) (delete-process client))
          (dolist (entry (w-emacs-remote-mirror-session-buffers session))
            (kill-buffer (cdr entry))))))))

(defun w-emacs-remote-test--inbox-row-p (proc prefix)
  "Return non-nil if a lines message queued on PROC has a row starting PREFIX."
  (cl-some (lambda (message)
             (and (equal (plist-get message :type) "lines")
                  (cl-some (lambda (line)
                             (string-prefix-p prefix (plist-get line :text)))
                           (append (plist-get message :lines) nil))))
           (process-get proc 'w-emacs-remote-inbox)))

(ert-deftest w-emacs-remote-server-sends-changes-made-without-a-command ()
  "A change made by a timer, such as which-key's popup, reaches the client
without a key press."
  (save-window-excursion
    (w-emacs-remote-test--show "before")
    (w-emacs-remote-test-with-server port
      (let ((client (w-emacs-remote-client-open port)))
        (unwind-protect
            (progn
              (w-emacs-remote-client-hello client)
              (should (w-emacs-remote-test--wait-until
                       (lambda ()
                         (accept-process-output client 0.02)
                         (w-emacs-remote-test--inbox-row-p client "before"))
                       2))
              (with-current-buffer (window-buffer (selected-window))
                (goto-char (point-min))
                (insert "after "))
              (should (w-emacs-remote-test--wait-until
                       (lambda ()
                         (accept-process-output client 0.02)
                         (w-emacs-remote-test--inbox-row-p client "after"))
                       2)))
          (when (process-live-p client) (delete-process client)))))))

(ert-deftest w-emacs-remote-snapshot-tree-has-every-window ()
  (save-window-excursion
    (w-emacs-remote-test--show "one\ntwo")
    (split-window-right)
    (split-window-below)
    (let* ((leaves (plist-get (w-emacs-remote-snapshot-take) :windows))
           (text (cl-remove-if-not
                  (lambda (leaf) (equal (plist-get leaf :kind) "text"))
                  leaves)))
      (should (= (length text) 3))
      (should (equal (plist-get (car (last leaves)) :kind) "minibuffer"))
      (should (= (cl-count-if (lambda (leaf) (plist-get leaf :cursor)) leaves)
                 1))
      ;; format-mode-line gives "" in batch, so the mode line text is checked
      ;; in the GUI. Here: every window has one row per line it is tall.
      (dolist (leaf text)
        (should (= (length (plist-get leaf :rows)) (plist-get leaf :lines)))))))

(ert-deftest w-emacs-remote-mirror-rebuilds-server-splits ()
  (save-window-excursion
    (w-emacs-remote-test--show "one\ntwo")
    (split-window-right)
    (let* ((snapshot (w-emacs-remote-snapshot-take))
           (decoded (w-emacs-remote-test--wire
                     (w-emacs-remote-protocol-layout
                      (plist-get snapshot :frame)
                      (plist-get snapshot :tree))))
           ;; The client frame has no minibuffer, so only the text part of
           ;; the tree is rebuilt here.
           (text-node (aref (plist-get (plist-get decoded :tree) :children) 0))
           (buffers nil)
           (built nil))
      (delete-other-windows (frame-first-window))
      (setq built (w-emacs-remote-mirror--build
                   (frame-first-window) text-node
                   (lambda (id)
                     (let ((buffer (get-buffer-create
                                    (format " *w-emacs-remote-test-built-%d*"
                                            id))))
                       (push buffer buffers)
                       buffer))))
      (unwind-protect
          (progn
            (should (= (length built)
                       (length (w-emacs-remote-mirror--leaves text-node))))
            (dolist (leaf (plist-get snapshot :windows))
              (when (equal (plist-get leaf :kind) "text")
                (let ((window (cdr (assq (plist-get leaf :id) built))))
                  (should window)
                  (should (= (window-total-width window)
                             (plist-get leaf :cells)))
                  (should (= (window-total-height window)
                             (plist-get leaf :lines)))))))
        (mapc #'kill-buffer buffers)))))

(ert-deftest w-emacs-remote-bad-key-event-closes-connection ()
  (w-emacs-remote-test-with-server port
    (let ((client (w-emacs-remote-client-open port)))
      (unwind-protect
          (progn
            (w-emacs-remote-client-hello client)
            (w-emacs-remote-test--send-raw
             client (w-emacs-remote-protocol-key (list t)))
            (let ((bye (w-emacs-remote-client--await client "bye")))
              (should (equal (plist-get bye :reason) "bad key event"))))
        (when (process-live-p client) (delete-process client))))))

(ert-deftest w-emacs-remote-snapshot-shows-overlay-strings-and-prompt-cursor ()
  ;; Vertico-style minibuffer: a count before the prompt, candidates after it,
  ;; and point at the end, on the prompt line.
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "Find file: ")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (overlay-put (make-overlay 1 1) 'before-string "1/3 ")
              (overlay-put (make-overlay (point-max) (point-max))
                           'after-string "\n  alpha\n  beta")
              (goto-char (point-max)))
            (let* ((described (w-emacs-remote-snapshot--window-rows
                               (selected-window)))
                   (rows (car described)))
              (should (equal (car (nth 0 rows)) "1/3 Find file: "))
              (should (equal (car (nth 1 rows)) "  alpha"))
              (should (equal (car (nth 2 rows)) "  beta"))
              ;; The count is drawn before the prompt, so the cursor is 4 cells
              ;; further right than the buffer column 11.
              (should (equal (nth 1 described) '(15 . 0)))))
        (with-current-buffer buffer (remove-overlays))))))

(ert-deftest w-emacs-remote-snapshot-leaves-out-fringe-and-margin-strings ()
  ;; Magit puts a fringe marker and a right-margin date on section lines. Their
  ;; text is only a placeholder ("fringe", "o"), so no row may show it.
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "Untracked files\nStaged\n")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (overlay-put (make-overlay 1 1) 'before-string
                           (propertize "fringe" 'display
                                       '(left-fringe magit-fringe-bitmap> fringe)))
              (overlay-put (make-overlay 1 1) 'before-string
                           (propertize "o" 'display '((margin right-margin) " ")))
              (overlay-put (make-overlay (point-max) (point-max)) 'after-string
                           (propertize "o" 'display '((margin right-margin) " "))))
            (let ((rows (car (w-emacs-remote-snapshot--window-rows
                              (selected-window)))))
              (should (equal (car (nth 0 rows)) "Untracked files"))
              (should (equal (car (nth 1 rows)) "Staged"))))
        (with-current-buffer buffer (remove-overlays))))))

(ert-deftest w-emacs-remote-snapshot-leaves-out-strings-in-invisible-text ()
  ;; The lines of a collapsed section are invisible. An overlay string on one of
  ;; them must not be drawn above the next visible row.
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "one\ntwo\nthree\n")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (put-text-property 5 8 'invisible t)
              (overlay-put (make-overlay 5 5) 'before-string "o"))
            (let ((rows (car (w-emacs-remote-snapshot--window-rows
                              (selected-window)))))
              (should (equal (car (nth 0 rows)) "one"))
              (should (equal (car (nth 1 rows)) ""))
              (should (equal (car (nth 2 rows)) "three"))))
        (with-current-buffer buffer (remove-overlays))))))

(ert-deftest w-emacs-remote-snapshot-cursor-skips-invisible-text ()
  ;; Invisible text is not drawn, so the cursor column does not count it.
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "abcdef")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (put-text-property 3 5 'invisible t)
              (goto-char (point-max)))
            (should (equal (nth 1 (w-emacs-remote-snapshot--window-rows
                                 (selected-window)))
                           '(4 . 0))))
        (with-current-buffer buffer (remove-overlays))))))

;;; M3: face rule, region, cursor type, and the error panel

(defface w-emacs-remote-test-fg '((t :foreground "blue"))
  "Foreground used by the face rule tests."
  :group 'basic-faces)

(defun w-emacs-remote-test--first-run-attributes (window)
  "Return the attributes of the first run in WINDOW's first row."
  (let ((rows (car (w-emacs-remote-snapshot--window-rows window))))
    (nth 2 (car (cdr (car rows))))))

(ert-deftest w-emacs-remote-face-rule-keeps-overlay-bg-and-text-fg ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "abc")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (put-text-property 1 4 'face 'w-emacs-remote-test-fg)
              (overlay-put (make-overlay 1 4) 'face '(:background "red")))
            (let ((attributes (w-emacs-remote-test--first-run-attributes
                               (selected-window))))
              (should (equal (cdr (assq :background attributes)) "red"))
              (should (equal (cdr (assq :foreground attributes)) "blue"))))
        (with-current-buffer buffer (remove-overlays))))))

(ert-deftest w-emacs-remote-face-rule-higher-overlay-priority-wins ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "abc")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (let ((low (make-overlay 1 4))
                    (high (make-overlay 1 4)))
                (overlay-put low 'face '(:background "green"))
                (overlay-put low 'priority 5)
                (overlay-put high 'face '(:background "red"))
                (overlay-put high 'priority 10)))
            (should (equal (cdr (assq :background
                                      (w-emacs-remote-test--first-run-attributes
                                       (selected-window))))
                           "red")))
        (with-current-buffer buffer (remove-overlays))))))

(ert-deftest w-emacs-remote-face-stack-puts-region-between-overlays-and-text ()
  (with-temp-buffer
    (insert "abcdef")
    (let ((w-emacs-remote-snapshot--region (cons 2 4)))
      (should (memq 'region (w-emacs-remote-snapshot--face-stack 2)))
      (should-not (memq 'region (w-emacs-remote-snapshot--face-stack 4)))
      (should (= (w-emacs-remote-snapshot--next-change 1 6) 2)))))

(ert-deftest w-emacs-remote-cursor-type-names ()
  (should (equal (w-emacs-remote-snapshot--cursor-type-name 'bar) "bar"))
  (should (equal (w-emacs-remote-snapshot--cursor-type-name '(bar . 2)) "bar"))
  (should (equal (w-emacs-remote-snapshot--cursor-type-name 'hollow) "hollow"))
  (should (equal (w-emacs-remote-snapshot--cursor-type-name t) "box"))
  (should (equal (w-emacs-remote-snapshot--cursor-type-name nil) "none")))

(ert-deftest w-emacs-remote-snapshot-sends-cursor-type-of-selected-window ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "abc")))
      (unwind-protect
          (progn
            (with-current-buffer buffer (setq-local cursor-type 'bar))
            (let ((leaf (car (plist-get (w-emacs-remote-snapshot-take)
                                        :windows))))
              (should (equal (plist-get leaf :cursor-type) "bar"))))
        (with-current-buffer buffer (kill-local-variable 'cursor-type))))))

(ert-deftest w-emacs-remote-snapshot-error-panel-for-visible-image ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "picture\nmore")))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (put-text-property 1 8 'display '(image :type xbm :data "x")))
            (let* ((leaf (car (plist-get (w-emacs-remote-snapshot-take)
                                         :windows)))
                   (texts (mapcar #'car (plist-get leaf :rows))))
              (should (equal (plist-get leaf :kind) "unsupported"))
              (should (member "w_emacs_remote: this window cannot be shown."
                              texts))
              (should (member "Images are not supported in this version."
                              texts))
              (should-not (plist-get leaf :cursor))))
        (with-current-buffer buffer
          (set-text-properties (point-min) (point-max) nil))))))

(ert-deftest w-emacs-remote-snapshot-ignores-off-screen-image ()
  (save-window-excursion
    (let* ((text (mapconcat (lambda (i) (format "line %d" i))
                            (number-sequence 1 80) "\n"))
           (buffer (w-emacs-remote-test--show text)))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (put-text-property (- (point-max) 3) (point-max) 'display
                                 '(image :type xbm :data "x")))
            (should (equal (plist-get (car (plist-get
                                            (w-emacs-remote-snapshot-take)
                                            :windows))
                                      :kind)
                           "text")))
        (with-current-buffer buffer
          (set-text-properties (point-min) (point-max) nil))))))

(ert-deftest w-emacs-remote-snapshot-error-panel-for-unsupported-mode ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "not really a document")))
      (unwind-protect
          (progn
            (with-current-buffer buffer (setq major-mode 'doc-view-mode))
            (let* ((leaf (car (plist-get (w-emacs-remote-snapshot-take)
                                         :windows)))
                   (texts (mapcar #'car (plist-get leaf :rows))))
              (should (equal (plist-get leaf :kind) "unsupported"))
              (should (cl-some (lambda (text)
                                 (string-match-p "Major mode doc-view-mode"
                                                 text))
                               texts))))
        (with-current-buffer buffer (setq major-mode 'fundamental-mode))))))

(ert-deftest w-emacs-remote-mirror-applies-cursor-type ()
  (let ((session (make-w-emacs-remote-mirror-session :port 17853)))
    (unwind-protect
        (let ((buffer (w-emacs-remote-mirror--buffer session 1)))
          (w-emacs-remote-mirror--reset buffer 2)
          (w-emacs-remote-mirror--apply-cursor session 1 0 0 "bar")
          (should (eq (buffer-local-value 'cursor-type buffer) 'bar))
          (w-emacs-remote-mirror--apply-cursor session 1 0 0 "none")
          (should (null (buffer-local-value 'cursor-type buffer))))
      (dolist (entry (w-emacs-remote-mirror-session-buffers session))
        (kill-buffer (cdr entry))))))

;;; M4: resize, platform, ssh, preflight, history, reconnect

(defun w-emacs-remote-test--fake-ssh (body)
  "Write a shell script that runs BODY in place of ssh, and return its path."
  (let* ((dir (make-temp-file "w-emacs-remote-ssh" t))
         (path (expand-file-name "ssh" dir)))
    (with-temp-file path
      (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes path #o755)
    path))

(defmacro w-emacs-remote-test--with-history-file (&rest body)
  "Run BODY with the saved connections in a new temporary folder."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "w-emacs-remote-history" t))
          (w-emacs-remote-history-file
           (expand-file-name "connections.json" dir))
          (w-emacs-remote-history--entries :unloaded))
     (unwind-protect
         (progn ,@body)
       (delete-directory dir t))))

(defun w-emacs-remote-test--entry (host)
  "Return a saved-connection entry for HOST as the user dang on port 22."
  (list :host host :user "dang" :ssh-port 22 :server-port 17853))

(ert-deftest w-emacs-remote-protocol-resize-round-trip ()
  (let ((message (w-emacs-remote-test--wire
                  (w-emacs-remote-protocol-resize 120 40))))
    (should (equal (plist-get message :type) "resize"))
    (should (= (plist-get message :columns) 120))
    (should (= (plist-get message :rows) 40))))

(ert-deftest w-emacs-remote-server-accepts-only-sane-frame-sizes ()
  (should (w-emacs-remote-server--size-valid-p 80 24))
  (should-not (w-emacs-remote-server--size-valid-p 0 24))
  (should-not (w-emacs-remote-server--size-valid-p 80 "24"))
  (should-not (w-emacs-remote-server--size-valid-p 5000 24))
  (should-not (w-emacs-remote-server--size-valid-p nil nil)))

(ert-deftest w-emacs-remote-platform-detection-table ()
  (should (eq (w-emacs-remote-platform-detect 'darwin nil nil) 'macos))
  (should (eq (w-emacs-remote-platform-detect 'windows-nt nil nil) 'windows))
  (should (eq (w-emacs-remote-platform-detect
               'gnu/linux "5.15.90.1-microsoft-standard-WSL2" "Ubuntu")
              'wsl2))
  (should (eq (w-emacs-remote-platform-detect
               'gnu/linux "4.4.0-19041-Microsoft" "Ubuntu")
              'wsl1))
  (should (eq (w-emacs-remote-platform-detect 'gnu/linux nil "Ubuntu") 'wsl2))
  (should (eq (w-emacs-remote-platform-detect 'gnu/linux "6.8.0" nil) 'unknown))
  (should (eq (w-emacs-remote-platform-detect 'cygwin nil nil) 'unknown)))

(ert-deftest w-emacs-remote-platform-override-wins-over-detection ()
  (let ((w-emacs-remote-client-platform 'windows))
    (should (eq (w-emacs-remote-platform-current) 'windows))))

(ert-deftest w-emacs-remote-platform-check-stops-wsl1-and-unknown ()
  (should (eq (w-emacs-remote-platform-check 'wsl2) 'wsl2))
  (should-error (w-emacs-remote-platform-check 'wsl1)
                :type 'w-emacs-remote-fatal)
  (should-error (w-emacs-remote-platform-check 'unknown)
                :type 'w-emacs-remote-fatal))

(ert-deftest w-emacs-remote-names-reject-dash-and-spaces ()
  (should (w-emacs-remote-platform-valid-name-p "mac.local"))
  (should-not (w-emacs-remote-platform-valid-name-p "-oProxyCommand=x"))
  (should-not (w-emacs-remote-platform-valid-name-p "a b"))
  (should-not (w-emacs-remote-platform-valid-name-p ""))
  (should (w-emacs-remote-platform-ip-p "192.168.1.5"))
  (should-not (w-emacs-remote-platform-ip-p "mac.local")))

(ert-deftest w-emacs-remote-ssh-args-are-a-list-with-host-last ()
  (let ((args (w-emacs-remote-client-ssh-args
               "/usr/bin/ssh" "mac.local" "dang" 2222 "/keys/id" 50123 17853)))
    (should (equal (car args) "/usr/bin/ssh"))
    (should (cl-every #'stringp args))
    (should (member "BatchMode=yes" args))
    (should (member "StrictHostKeyChecking=accept-new" args))
    (should (member "127.0.0.1:50123:127.0.0.1:17853" args))
    (should (equal (cadr (member "-p" args)) "2222"))
    (should (equal (cadr (member "-i" args)) "/keys/id"))
    (should (equal (cadr (member "-l" args)) "dang"))
    (should (equal (car (last args)) "mac.local"))))

(ert-deftest w-emacs-remote-ssh-args-refuse-option-looking-host ()
  (should-error (w-emacs-remote-client-ssh-args
                 "ssh" "-oProxyCommand=x" "dang" 22 nil 50123 17853)
                :type 'w-emacs-remote-fatal))

(ert-deftest w-emacs-remote-ssh-login-and-host-key-errors-are-fatal ()
  (should (w-emacs-remote-client-fatal-stderr-p
           "dang@mac: Permission denied (publickey)."))
  (should (w-emacs-remote-client-fatal-stderr-p
           "Host key verification failed."))
  (should-not (w-emacs-remote-client-fatal-stderr-p
               "ssh: connect to host mac port 22: Operation timed out")))

(ert-deftest w-emacs-remote-tunnel-login-failure-is-fatal-with-stderr ()
  (let* ((program (w-emacs-remote-test--fake-ssh
                   (concat "echo 'dang@mac: Permission denied (publickey).'"
                           " >&2\nexit 255")))
         (args (w-emacs-remote-client-ssh-args
                program "mac.local" "dang" 22 nil 50123 17853))
         (tunnel (w-emacs-remote-client-start-tunnel args)))
    (unwind-protect
        (let ((err (should-error
                    (w-emacs-remote-client-wait-for-tunnel tunnel 50123 5)
                    :type 'w-emacs-remote-fatal)))
          (should (string-match-p "Permission denied" (cadr err))))
      (w-emacs-remote-client-stop-tunnel tunnel))))

(ert-deftest w-emacs-remote-tunnel-network-failure-is-retryable ()
  (let* ((program (w-emacs-remote-test--fake-ssh
                   (concat "echo 'ssh: connect to host mac port 22: "
                           "Operation timed out' >&2\nexit 255")))
         (args (w-emacs-remote-client-ssh-args
                program "mac.local" "dang" 22 nil 50123 17853))
         (tunnel (w-emacs-remote-client-start-tunnel args)))
    (unwind-protect
        (let ((err (should-error
                    (w-emacs-remote-client-wait-for-tunnel tunnel 50123 5)
                    :type 'user-error)))
          (should-not (eq (car err) 'w-emacs-remote-fatal))
          (should (string-match-p "Operation timed out" (cadr err))))
      (w-emacs-remote-client-stop-tunnel tunnel))))

(ert-deftest w-emacs-remote-preflight-missing-ssh-is-fatal ()
  (let ((w-emacs-remote-ssh-program "/nonexistent/w-emacs-remote-ssh"))
    (should-error (w-emacs-remote-platform-preflight "mac.local" 22 'macos)
                  :type 'w-emacs-remote-fatal)))

(ert-deftest w-emacs-remote-preflight-skips-probe-for-a-name ()
  (let* ((w-emacs-remote-ssh-program
          (w-emacs-remote-test--fake-ssh "exit 0"))
         (program (w-emacs-remote-platform-preflight "mac.local" 22 'macos)))
    (should (equal program w-emacs-remote-ssh-program))))

(ert-deftest w-emacs-remote-preflight-closed-port-is-retryable ()
  (let* ((w-emacs-remote-ssh-program (w-emacs-remote-test--fake-ssh "exit 0"))
         (w-emacs-remote-preflight-timeout 2)
         (port (w-emacs-remote-client-free-port))
         (err (should-error
               (w-emacs-remote-platform-preflight "127.0.0.1" port 'macos)
               :type 'user-error)))
    (should-not (eq (car err) 'w-emacs-remote-fatal))
    (should (string-match-p "did not answer" (cadr err)))))

(ert-deftest w-emacs-remote-history-round-trip-and-order ()
  (w-emacs-remote-test--with-history-file
    (w-emacs-remote-history-record
     (w-emacs-remote-test--entry "mac.local") "ok")
    (w-emacs-remote-history-record (w-emacs-remote-test--entry "10.0.0.5")
                                   "failed" "Permission denied")
    (setq w-emacs-remote-history--entries :unloaded)
    (let ((entries (w-emacs-remote-history-entries)))
      (should (equal (mapcar (lambda (e) (plist-get e :host)) entries)
                     '("10.0.0.5" "mac.local")))
      (should (equal (plist-get (car entries) :last-error) "Permission denied"))
      (should (integerp (plist-get (cadr entries) :last-connected)))
      (should (equal (directory-files
                      (file-name-directory w-emacs-remote-history-file)
                      nil "\\`[^.]")
                     '("connections.json"))))))

(ert-deftest w-emacs-remote-history-keeps-one-entry-per-connection ()
  (let* ((a (w-emacs-remote-test--entry "mac.local"))
         (entries (w-emacs-remote-history-note nil a "connecting" nil 100))
         (entries (w-emacs-remote-history-note entries a "ok" nil 200))
         (other (plist-put (copy-sequence a) :ssh-port 2222)))
    (should (= (length entries) 1))
    (should (= (plist-get (car entries) :connect-count) 1))
    (should (= (plist-get (car entries) :first-seen) 100))
    (should (= (plist-get (car entries) :last-connected) 200))
    (should (= (length (w-emacs-remote-history-note
                        entries other "connecting" nil 300))
               2))))

(ert-deftest w-emacs-remote-history-prunes-least-recently-used ()
  (let ((w-emacs-remote-history-max 2)
        (entries nil))
    (dolist (host '("a" "b" "c"))
      (setq entries (w-emacs-remote-history-note
                     entries (w-emacs-remote-test--entry host) "ok" nil 1)))
    (should (equal (mapcar (lambda (e) (plist-get e :host)) entries)
                   '("c" "b")))))

(ert-deftest w-emacs-remote-history-forget-removes-one-entry ()
  (let* ((a (w-emacs-remote-test--entry "mac.local"))
         (b (w-emacs-remote-test--entry "10.0.0.5"))
         (entries (w-emacs-remote-history-note
                   (w-emacs-remote-history-note nil a "ok" nil 1)
                   b "ok" nil 2)))
    (should (equal (mapcar (lambda (e) (plist-get e :host))
                           (w-emacs-remote-history-forget entries a))
                   '("10.0.0.5")))))

(ert-deftest w-emacs-remote-history-moves-corrupt-file-aside ()
  (w-emacs-remote-test--with-history-file
    (with-temp-file w-emacs-remote-history-file
      (insert "not json {"))
    (should (null (w-emacs-remote-history-entries)))
    (should (file-exists-p (concat w-emacs-remote-history-file ".bad")))))

(ert-deftest w-emacs-remote-reconnect-backoff-doubles-then-caps ()
  (let ((w-emacs-remote-reconnect-max-delay 30))
    (should (equal (mapcar #'w-emacs-remote-mirror--backoff
                           '(0 1 2 3 4 5 6 9))
                   '(1 2 4 8 16 30 30 30)))))

(ert-deftest w-emacs-remote-mirror-lost-schedules-reconnect-and-stop-cancels ()
  (let ((session (make-w-emacs-remote-mirror-session
                  :port 17853 :state 'connected)))
    (unwind-protect
        (progn
          (w-emacs-remote-mirror--lost session "connection closed: finished")
          (should (eq (w-emacs-remote-mirror-session-state session)
                      'reconnecting))
          (should (timerp (w-emacs-remote-mirror-session-timer session)))
          (w-emacs-remote-mirror--stop session)
          (should (eq (w-emacs-remote-mirror-session-state session) 'stopped))
          (should-not (w-emacs-remote-mirror-session-timer session)))
      (w-emacs-remote-mirror--cancel-timer session))))

(ert-deftest w-emacs-remote-mirror-lost-ignores-a-session-not-connected ()
  (let ((session (make-w-emacs-remote-mirror-session
                  :port 17853 :state 'stopped)))
    (w-emacs-remote-mirror--lost session "connection closed")
    (should (eq (w-emacs-remote-mirror-session-state session) 'stopped))
    (should-not (w-emacs-remote-mirror-session-timer session))))

(defconst w-emacs-remote-test--forwarder-code
  ";;; -*- lexical-binding: t; -*-
(let ((local (string-to-number (getenv \"W_FWD_LOCAL\")))
        (remote (string-to-number (getenv \"W_FWD_REMOTE\"))))
     (make-network-process
      :name \"fwd\" :server t :host \"127.0.0.1\" :service local :noquery t
      :log (lambda (_server client _message)
             (let ((up (condition-case nil
                           (make-network-process :name \"fwd-up\"
                                                 :host \"127.0.0.1\"
                                                 :service remote :noquery t)
                         (error nil))))
               (if (not up)
                   (delete-process client)
                 (set-process-filter
                  client (lambda (_p s)
                           (when (process-live-p up)
                             (process-send-string up s))))
                 (set-process-filter
                  up (lambda (_p s)
                       (when (process-live-p client)
                         (process-send-string client s))))
                 (set-process-sentinel
                  client (lambda (_p _e)
                           (unless (process-live-p client)
                             (when (process-live-p up) (delete-process up)))))
                 (set-process-sentinel
                  up (lambda (_p _e)
                       (unless (process-live-p up)
                         (when (process-live-p client)
                         (delete-process client)))))))))
     (while t (accept-process-output nil 0.5)))"
  "Elisp for a stand-in ssh: forwards 127.0.0.1 W_FWD_LOCAL to W_FWD_REMOTE.")

(defun w-emacs-remote-test--forwarding-ssh (local remote)
  "Return a fake ssh program that forwards LOCAL to REMOTE, using Emacs."
  (let ((code (make-temp-file "w-emacs-remote-fwd" nil ".el"))
        (emacs (expand-file-name invocation-name invocation-directory)))
    (with-temp-file code
      (insert w-emacs-remote-test--forwarder-code))
    (w-emacs-remote-test--fake-ssh
     (format "W_FWD_LOCAL=%d W_FWD_REMOTE=%d exec %s -Q --batch -l %s"
             local remote (shell-quote-argument emacs)
             (shell-quote-argument code)))))

(ert-deftest w-emacs-remote-tunnel-carries-hello-and-ping ()
  (let* ((server (w-emacs-remote-server-start 0))
         (remote (process-contact server :service))
         (local (w-emacs-remote-client-free-port))
         (program (w-emacs-remote-test--forwarding-ssh local remote))
         (tunnel (w-emacs-remote-client-start-tunnel
                  (w-emacs-remote-client-ssh-args
                   program "mac.local" "dang" 22 nil local remote)))
         (proc nil))
    (unwind-protect
        (progn
          (setq proc (w-emacs-remote-client-wait-for-tunnel tunnel local 15))
          (should (equal (plist-get (w-emacs-remote-client-hello proc 80 24)
                                    :type)
                         "welcome"))
          (should (numberp (w-emacs-remote-client-ping proc))))
      (when (and proc (process-live-p proc)) (delete-process proc))
      (w-emacs-remote-client-stop-tunnel tunnel)
      (w-emacs-remote-server-stop))))

(ert-deftest w-emacs-remote-tunnel-without-server-reports-closed ()
  "A tunnel that accepts a connection and then closes it, because the server is
not running, is reported. Depending on timing, that is either a connection that
hello finds closed, or a tunnel that did not open."
  (let* ((remote (w-emacs-remote-client-free-port))
         (local (w-emacs-remote-client-free-port))
         (program (w-emacs-remote-test--forwarding-ssh local remote))
         (tunnel (w-emacs-remote-client-start-tunnel
                  (w-emacs-remote-client-ssh-args
                   program "mac.local" "dang" 22 nil local remote))))
    (unwind-protect
        (let ((outcome (condition-case err
                           (w-emacs-remote-client-wait-for-tunnel tunnel local 2)
                         (user-error err))))
          (if (processp outcome)
              (unwind-protect
                  (let ((err (should-error
                              (w-emacs-remote-client-hello outcome 80 24)
                              :type 'error)))
                    (should (string-match-p "connection closed" (cadr err))))
                (delete-process outcome))
            (should (string-match-p "did not open the tunnel" (cadr outcome)))))
      (w-emacs-remote-client-stop-tunnel tunnel))))
(ert-deftest w-emacs-remote-newest-client-replaces-the-first ()
  (let* ((server (w-emacs-remote-server-start 0))
         (port (process-contact server :service))
         (first (w-emacs-remote-client-open port))
         (second nil))
    (unwind-protect
        (progn
          (w-emacs-remote-client-hello first 80 24)
          (setq second (w-emacs-remote-client-open port))
          (w-emacs-remote-client-hello second 80 24)
          (let ((bye (w-emacs-remote-client--await first "bye" 5)))
            (should (equal (plist-get bye :reason)
                           "replaced by a newer client")))
          (should (= (length w-emacs-remote-server--clients) 1)))
      (when (and second (process-live-p second))
        (delete-process second))
      (when (process-live-p first)
        (delete-process first))
      (w-emacs-remote-server-stop))))

(ert-deftest w-emacs-remote-mirror-replaced-stops-but-a-drop-reconnects ()
  (let ((replaced (make-w-emacs-remote-mirror-session
                   :port 17853 :state 'connected))
        (dropped (make-w-emacs-remote-mirror-session
                  :port 17853 :state 'connected)))
    (unwind-protect
        (progn
          (w-emacs-remote-mirror--handle
           replaced (w-emacs-remote-protocol-bye "replaced by a newer client"))
          (should (eq (w-emacs-remote-mirror-session-state replaced) 'stopped))
          (should-not (w-emacs-remote-mirror-session-timer replaced))
          (w-emacs-remote-mirror--handle
           dropped (w-emacs-remote-protocol-bye "connection closed: finished"))
          (should (eq (w-emacs-remote-mirror-session-state dropped)
                      'reconnecting))
          (should (timerp (w-emacs-remote-mirror-session-timer dropped))))
      (w-emacs-remote-mirror--cancel-timer dropped)
      (w-emacs-remote-mirror--cancel-timer replaced))))

(ert-deftest w-emacs-remote-mirror-keeps-client-highlights-off ()
  "A line or paren highlight made on this Emacs would be drawn over the
server's faces, and would hide the server's region. With Doom's settings
(sticky window), the redisplay hook that draws the current line matches
buffers by `global-hl-line-buffers', not by the buffer-local mode, so the
mirror must be excluded there too."
  (let* ((session (make-w-emacs-remote-mirror-session :port 17853))
         (buffer (w-emacs-remote-mirror--buffer session 1))
         (global-hl-line-mode t)
         (global-hl-line-sticky-flag 'window)
         (global-hl-line-buffers (lambda (_buffer) t))
         (show-paren-mode t))
    (unwind-protect
        (save-window-excursion
          (w-emacs-remote-mirror--reset buffer 3)
          (should-not (buffer-local-value 'global-hl-line-mode buffer))
          (should-not (buffer-local-value 'show-paren-mode buffer))
          (set-window-buffer (selected-window) buffer)
          (with-current-buffer buffer
            (goto-char (point-min)))
          (global-hl-line-window-redisplay (selected-window))
          (should-not (window-parameter (selected-window) 'hl-line-overlay))
          (with-current-buffer buffer
            (global-hl-line-highlight)
            (should-not (overlays-in (point-min) (point-max))))
          (set-window-parameter (selected-window) 'hl-line-overlay nil))
      (kill-buffer buffer))))

(ert-deftest w-emacs-remote-mirror-missing-glyphs-take-one-line ()
  "A character the font lacks is drawn as a two-line hex box by default, which
makes its row taller than the line the client gives it, so the row is cut off
by the window below (the mode line, in the Doom setup). Mirror buffers draw
those as one-line empty boxes."
  (let* ((session (make-w-emacs-remote-mirror-session :port 17853))
         (buffer (w-emacs-remote-mirror--buffer session 1)))
    (unwind-protect
        (should (eq (char-table-extra-slot
                     (buffer-local-value 'glyphless-char-display buffer) 0)
                    'empty-box))
      (kill-buffer buffer))))

(ert-deftest w-emacs-remote-platform-port-probe-sees-open-port ()
  ;; The probe must report an open port. delete-process calls the sentinel
  ;; again with "deleted", which used to hide the result.
  (let* ((listener (make-network-process :name "w-emacs-remote-test-listener"
                                         :server t :host "127.0.0.1"
                                         :service t :noquery t))
         (port (process-contact listener :service)))
    (unwind-protect
        (should (w-emacs-remote-platform-port-open-p "127.0.0.1" port 3))
      (delete-process listener))))

(ert-deftest w-emacs-remote-platform-port-probe-sees-closed-port ()
  (let* ((listener (make-network-process :name "w-emacs-remote-test-listener"
                                         :server t :host "127.0.0.1"
                                         :service t :noquery t))
         (port (process-contact listener :service)))
    (delete-process listener)
    (should-not (w-emacs-remote-platform-port-open-p "127.0.0.1" port 3))))

(ert-deftest w-emacs-remote-mirror-sends-frame-size-when-it-changes ()
  "The client tells the server its size (D2), so the server's rows fit. The
client sizes its own frame only once, so the answer does not resize it again."
  (should (default-value 'w-emacs-remote-client-send-resize))
  (let* ((session (make-w-emacs-remote-mirror-session
                   :port 17853 :frame (selected-frame)))
         (sent nil))
    (setf (w-emacs-remote-mirror-session-size session) (cons 1 1))
    (let ((w-emacs-remote-mirror--active session))
      (cl-letf (((symbol-function 'w-emacs-remote-mirror--connected-p)
                 (lambda (_session) t))
                ((symbol-function 'process-live-p) (lambda (_proc) t))
                ((symbol-function 'process-send-string)
                 (lambda (_proc string) (push string sent))))
        (setf (w-emacs-remote-mirror-session-proc session) 'fake)
        (let ((w-emacs-remote-client-send-resize nil))
          (w-emacs-remote-mirror--send-size session))
        (should-not sent)
        (let ((w-emacs-remote-client-send-resize t)
              (w-emacs-remote-client-fit-font nil))
          (w-emacs-remote-mirror--send-size session))
        (should sent)
        ;; The same size again is not sent a second time.
        (let ((count (length sent)))
          (let ((w-emacs-remote-client-send-resize t)
                (w-emacs-remote-client-fit-font nil))
            (w-emacs-remote-mirror--send-size session))
          (should (= (length sent) count)))))))

(ert-deftest w-emacs-remote-mirror-resize-waits-for-the-size-to-settle ()
  "A change of frame size schedules one send, which replaces the one before."
  (let* ((session (make-w-emacs-remote-mirror-session
                   :port 17853 :frame (selected-frame)))
         (w-emacs-remote-mirror--active session)
         (w-emacs-remote-mirror--resize-timer nil))
    (unwind-protect
        (progn
          (w-emacs-remote-mirror--frame-resized (selected-frame))
          (let ((first w-emacs-remote-mirror--resize-timer))
            (should (timerp first))
            (w-emacs-remote-mirror--frame-resized (selected-frame))
            (should (timerp w-emacs-remote-mirror--resize-timer))
            (should-not (eq first w-emacs-remote-mirror--resize-timer))))
      (when (timerp w-emacs-remote-mirror--resize-timer)
        (cancel-timer w-emacs-remote-mirror--resize-timer)))))

(ert-deftest w-emacs-remote-client-shell-quote-adds-quotes-for-spaces ()
  (should (equal (w-emacs-remote-client-shell-quote "abc") "abc"))
  (should (equal (w-emacs-remote-client-shell-quote "C:/Program Files/x")
                 "\"C:/Program Files/x\"")))

(ert-deftest w-emacs-remote-client-finds-ssh-listening-on-tunnel-port ()
  ;; The detached tunnel is stopped by the process that listens on its port.
  (let ((netstat (concat "  Proto  Local Address          Foreign Address        State           PID\n"
                         "  TCP    127.0.0.1:17999        0.0.0.0:0              LISTENING       12345\n"
                         "  TCP    127.0.0.1:17999        127.0.0.1:55555        ESTABLISHED     12345\n"
                         "  TCP    127.0.0.1:17853        0.0.0.0:0              LISTENING       999\n")))
    (should (equal (w-emacs-remote-client-ssh-pids-on-port 17999 netstat) '("12345")))
    (should (equal (w-emacs-remote-client-ssh-pids-on-port 17853 netstat) '("999")))
    (should-not (w-emacs-remote-client-ssh-pids-on-port 17000 netstat))))

(ert-deftest w-emacs-remote-client-detached-tunnel-is-windows-only ()
  (unless (eq system-type 'windows-nt)
    (should-not (w-emacs-remote-client-detached-p))))

(ert-deftest w-emacs-remote-client-detached-wait-times-out-with-log-tail ()
  ;; Nothing listens on the port, so the wait gives up and says what ssh logged.
  (let* ((port (w-emacs-remote-client-free-port))
         (w-emacs-remote-ssh-log-file
          (make-temp-file "w-emacs-remote-ssh-test" nil ".log")))
    (unwind-protect
        (progn
          (with-temp-file w-emacs-remote-ssh-log-file
            (insert "debug1: starting\nsomething quiet\n"))
          (should-error
           (w-emacs-remote-client-wait-for-detached-tunnel port 0.3)
           :type 'user-error))
      (delete-file w-emacs-remote-ssh-log-file))))

(ert-deftest w-emacs-remote-client-detached-wait-stops-on-login-error ()
  (let* ((port (w-emacs-remote-client-free-port))
         (w-emacs-remote-ssh-log-file
          (make-temp-file "w-emacs-remote-ssh-test" nil ".log")))
    (unwind-protect
        (progn
          (with-temp-file w-emacs-remote-ssh-log-file
            (insert "user@host: Permission denied (publickey).\n"))
          (should-error
           (w-emacs-remote-client-wait-for-detached-tunnel port 5)
           :type 'w-emacs-remote-fatal))
      (delete-file w-emacs-remote-ssh-log-file))))

(defun w-emacs-remote-test--touch (file)
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert "x")))

(ert-deftest w-emacs-remote-platform-key-candidates-are-private-keys-with-pub ()
  (let* ((dir (make-temp-file "w-emacs-remote-keys" t)))
    (unwind-protect
        (progn
          (dolist (name '("mac_remote_key" "mac_remote_key.pub"
                          "emacs_remote_key" "emacs_remote_key.pub"
                          "known_hosts" "config" "notes.txt"))
            (w-emacs-remote-test--touch (expand-file-name name dir)))
          (should (equal (mapcar #'file-name-nondirectory
                                 (w-emacs-remote-platform-key-candidates dir))
                         '("emacs_remote_key" "mac_remote_key"))))
      (delete-directory dir t))))

(ert-deftest w-emacs-remote-platform-copy-key-sets-private-permissions ()
  (let* ((src (make-temp-file "w-emacs-remote-src" t))
         (dst (make-temp-file "w-emacs-remote-dst" t))
         (key (expand-file-name "mac_remote_key" src)))
    (unwind-protect
        (progn
          (w-emacs-remote-test--touch key)
          (w-emacs-remote-test--touch (concat key ".pub"))
          (let ((target (w-emacs-remote-platform-copy-key key dst)))
            (should (file-exists-p target))
            (should (file-exists-p (concat target ".pub")))
            (should (= (logand (file-modes target) #o777) #o600))))
      (delete-directory src t)
      (delete-directory dst t))))

(ert-deftest w-emacs-remote-platform-windows-ssh-dirs-skip-system-profiles ()
  (let ((root (make-temp-file "w-emacs-remote-users" t)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "wilber/.ssh" root) t)
          (make-directory (expand-file-name "Public/.ssh" root) t)
          (make-directory (expand-file-name "Default/.ssh" root) t)
          (make-directory (expand-file-name "NoKeys" root) t)
          (let ((w-emacs-remote-windows-users-dir root))
            (should (equal (w-emacs-remote-platform-windows-ssh-dirs)
                           (list (expand-file-name "wilber/.ssh" root))))))
      (delete-directory root t))))

(ert-deftest w-emacs-remote-mirror-identity-prefers-the-entry-and-is-nil-off-wsl ()
  ;; On this Mac there is no WSL, so no key is copied and ssh chooses itself.
  (let ((w-emacs-remote-ssh-identity nil))
    (should-not (w-emacs-remote-mirror--auto-identity))
    (should-not (w-emacs-remote-mirror--identity nil))
    (should (equal (w-emacs-remote-mirror--identity '(:identity "/k/a"))
                   "/k/a"))))

(ert-deftest w-emacs-remote-mirror-layout-sizes-the-frame-once ()
  ;; After the first layout the window size belongs to the user. A later layout
  ;; must not resize it: WSL2 resized the window on cursor moves.
  (save-window-excursion
    (let* ((session (make-w-emacs-remote-mirror-session
                     :port 17853 :frame (selected-frame)))
           (tree (list :split "stacked"
                       :children (vector (list :window 1 :lines 36 :cells 150)
                                         (list :window 2 :lines 1 :cells 150))))
           (calls nil))
      (let ((w-emacs-remote-client-fit-font nil)
            (w-emacs-remote-client-send-resize nil))
      (cl-letf (((symbol-function 'set-frame-size)
                 (lambda (_frame cols rows) (push (cons cols rows) calls))))
        (w-emacs-remote-mirror--apply-layout session (list :cells 150 :lines 40) tree)
        (w-emacs-remote-mirror--apply-layout session (list :cells 200 :lines 60) tree)))
      ;; The client frame is one line taller than the server's (its minibuffer).
      (should (equal calls '((150 . 41)))))))

(ert-deftest w-emacs-remote-mirror-shares-keep-every-server-row ()
  "Windows stacked in a frame with the server's total keep every server row.
A text window of 39 rows and an echo line of 1 are 40 rows. Scaling to a total
of 39 used to give the text window 38, so the mode line was cut off."
  (should (equal (w-emacs-remote-mirror--shares
                  (list '(:lines 39) '(:lines 1)) :lines 40)
                 '(39)))
  (should (equal (w-emacs-remote-mirror--shares
                  (list '(:lines 20) '(:lines 10) '(:lines 1)) :lines 31)
                 '(20 10)))
  ;; A taller window keeps the server's sizes: the extra rows go to the last one.
  (should (equal (w-emacs-remote-mirror--shares
                  (list '(:lines 39) '(:lines 1)) :lines 50)
                 '(39))))

(ert-deftest w-emacs-remote-mirror-hello-asks-for-the-server-rows ()
  "Hello sends the rows the server's frame needs: this frame less its minibuffer."
  (let* ((frame (selected-frame))
         (session (make-w-emacs-remote-mirror-session :port 17853 :frame frame))
         (asked nil))
    (cl-letf (((symbol-function 'w-emacs-remote-client-hello)
               (lambda (_proc columns rows &optional _features)
                 (setq asked (cons columns rows)))))
      (w-emacs-remote-mirror--hello session))
    (should (equal asked (cons (frame-width frame) (1- (frame-height frame)))))))

(ert-deftest w-emacs-remote-server-limits-screen-updates ()
  ;; Held keys must not queue one full update each: updates wait for the gap.
  (let ((w-emacs-remote-update-interval 0.02)
        (w-emacs-remote-max-updates-per-second 10))
    (should (= (w-emacs-remote-server--tick-delay 100.0 nil) 0.02))
    ;; The last update was 0.02 s ago, so the next waits until 0.1 s has passed.
    (should (< (abs (- (w-emacs-remote-server--tick-delay 100.02 100.0) 0.08))
               1e-6))
    ;; The last update was long ago, so the minimum interval applies.
    (should (= (w-emacs-remote-server--tick-delay 100.5 100.0) 0.02))
    (let ((w-emacs-remote-max-updates-per-second 0))
      (should (= (w-emacs-remote-server--tick-delay 100.01 100.0) 0.02)))))


(ert-deftest w-emacs-remote-status-describes-each-state ()
  (let ((session (make-w-emacs-remote-mirror-session
                  :port 17853 :label "mac.local:17853" :profile "macos")))
    (setf (w-emacs-remote-mirror-session-state session) 'connected)
    (should (equal (w-emacs-remote-mirror--describe session)
                   "connected to mac.local:17853 (macos)"))
    (setf (w-emacs-remote-mirror-session-state session) 'stopped)
    (should (equal (w-emacs-remote-mirror--describe session) "disconnected"))
    (setf (w-emacs-remote-mirror-session-state session) 'failed
          (w-emacs-remote-mirror-session-error session) "Permission denied")
    (should (equal (w-emacs-remote-mirror--describe session)
                   "stopped: Permission denied"))))

(ert-deftest w-emacs-remote-fatal-error-text-has-no-quotes ()
  (let ((err (condition-case e (w-emacs-remote-platform-check 'wsl1)
               (error e))))
    (should (equal (w-emacs-remote-mirror--error-text err)
                   "WSL1 is not supported. Use WSL2."))))

(ert-deftest w-emacs-remote-connect-prompt-annotates-saved-entries ()
  (let* ((entry (plist-put (w-emacs-remote-test--entry "mac.local")
                           :last-result "ok"))
         (entry (plist-put entry :last-connected 0)))
    (should (string-suffix-p "ok" (w-emacs-remote-mirror--annotation entry)))
    (should (eq (w-emacs-remote-mirror--entry-for-label
                 (list entry) "dang@mac.local:22")
                entry))
    (should-not (w-emacs-remote-mirror--entry-for-label
                 (list entry) "New connection"))))

(ert-deftest w-emacs-remote-test-inject-queues-recorded-keys ()
  "Client keys are queued as (t . EVENT), which the command loop records,
and the wake pipe is written so a waiting Emacs reads them."
  (let ((unread-command-events nil)
        (w-emacs-remote-server--wake-pipe nil))
    (unwind-protect
        (progn
          (w-emacs-remote-server--inject [32 "f5" 102])
          (should (equal unread-command-events '((t . 32) (t . f5) (t . 102))))
          (should (process-live-p w-emacs-remote-server--wake-pipe)))
      (when (process-live-p w-emacs-remote-server--wake-pipe)
        (delete-process w-emacs-remote-server--wake-pipe)))))

(ert-deftest w-emacs-remote-mirror-cursor-survives-row-update ()
  "A row update on the cursor's row does not move point to the row's end."
  (let* ((session (make-w-emacs-remote-mirror-session :port 0))
         (buffer (w-emacs-remote-mirror--buffer session 1)))
    (unwind-protect
        (progn
          (w-emacs-remote-mirror--reset buffer 3)
          (w-emacs-remote-mirror--apply-lines
           session 1 0 '((:text "abc" :runs [])
                         (:text "        def" :runs [])
                         (:text "ghi" :runs [])))
          (w-emacs-remote-mirror--apply-cursor session 1 1 1 "box")
          (w-emacs-remote-mirror--apply-lines
           session 1 1 '((:text "        DEF" :runs [])
                         (:text "ghi" :runs [])))
          (with-current-buffer buffer
            (should (= (line-number-at-pos) 2))
            (should (= (current-column) 1))))
      (kill-buffer buffer))))

(ert-deftest w-emacs-remote-mirror-layout-larger-than-frame-still-splits ()
  "A layout bigger than the client window is scaled, so every window is built."
  (save-window-excursion
    (delete-other-windows)
    (let* ((tree '(:split "stacked" :lines 40 :cells 200
                   :children [(:split "side" :lines 39 :cells 200
                               :children [(:window 1 :lines 39 :cells 120)
                                          (:window 2 :lines 39 :cells 80)])
                              (:window 3 :lines 1 :cells 200)]))
           (built (w-emacs-remote-mirror--build
                   (selected-window) tree
                   (lambda (_id) (generate-new-buffer " layout-test")))))
      (unwind-protect
          (progn
            (should (= (length built) 3))
            (should (= (length (window-list nil 'nomini)) 3)))
        (dolist (pair built)
          (kill-buffer (window-buffer (cdr pair))))))))

(ert-deftest w-emacs-remote-mirror-fit-layout-rebuilds-at-final-size ()
  "Windows built before the frame reaches its layout size are built again."
  (save-window-excursion
    (delete-other-windows)
    (let* ((cells (window-total-width (selected-window)))
           (lines (window-total-height (selected-window)))
           (half (/ cells 2))
           (session (make-w-emacs-remote-mirror-session
                     :port 0 :frame (selected-frame)))
           (tree `(:split "stacked" :lines ,lines :cells ,cells
                   :children [(:split "side" :lines ,(1- lines) :cells ,cells
                               :children [(:window 1 :lines ,(1- lines)
                                           :cells ,half)
                                          (:window 2 :lines ,(1- lines)
                                           :cells ,(- cells half))])
                              (:window 3 :lines 1 :cells ,cells)])))
      (unwind-protect
          (progn
            (setf (w-emacs-remote-mirror-session-layout session)
                  (list (list :cells (frame-width) :lines (frame-height)) tree))
            (w-emacs-remote-mirror--fit-layout session)
            (should (= (length (window-list nil 'nomini)) 3))
            (should (= (window-total-height
                        (cl-find-if (lambda (win)
                                      (eq (window-buffer win)
                                          (w-emacs-remote-mirror--buffer
                                           session 3)))
                                    (window-list nil 'nomini)))
                       1))
            (let ((before (window-list nil 'nomini)))
              (w-emacs-remote-mirror--fit-layout session)
              (should (equal before (window-list nil 'nomini)))))
        (dolist (entry (w-emacs-remote-mirror-session-buffers session))
          (kill-buffer (cdr entry)))))))

;; Batch Emacs has no echo area, so `current-message' is stubbed here.

(ert-deftest w-emacs-remote-snapshot-sends-echo-area-text ()
  "The echo area text reaches the minibuffer row of the snapshot."
  (cl-letf (((symbol-function 'current-message)
             (lambda () "echo test 42")))
    (let* ((snap (w-emacs-remote-snapshot-take))
           (mini (cl-find-if (lambda (win)
                               (equal (plist-get win :kind) "minibuffer"))
                             (plist-get snap :windows))))
      (should (string-prefix-p
               "echo test 42" (car (car (plist-get mini :rows))))))))

(ert-deftest w-emacs-remote-server-watches-echo-area ()
  "The echo watcher records a new message, and records a change of text."
  (let ((w-emacs-remote-server--echo-seen nil)
        (echo "watch one"))
    (cl-letf (((symbol-function 'current-message) (lambda () echo)))
      (w-emacs-remote-server--watch-echo)
      (should (equal (car w-emacs-remote-server--echo-seen) "watch one"))
      (setq echo "watch two")
      (w-emacs-remote-server--watch-echo)
      (should (equal (car w-emacs-remote-server--echo-seen) "watch two")))))

(defun w-emacs-remote-tests--drop-wake-pipe ()
  "Delete the wake pipe a test made, and forget its state."
  (when (process-live-p w-emacs-remote-server--wake-pipe)
    (delete-process w-emacs-remote-server--wake-pipe))
  (setq w-emacs-remote-server--wake-pipe nil
        w-emacs-remote-server--wake-pending nil))

(ert-deftest w-emacs-remote-server-wake-survives-a-burst ()
  "Thousands of wakes with no read between them must all return.
The pipe holds only 512 bytes. Before the fix, a burst filled it, and Emacs
hung in the write, because it never reads a pipe while it waits to write it."
  (unwind-protect
      (progn
        (dotimes (_ 5000)
          (w-emacs-remote-server--wake))
        (should (eq w-emacs-remote-server--wake-pending t)))
    (w-emacs-remote-tests--drop-wake-pipe)))

(ert-deftest w-emacs-remote-server-wake-rearms-after-the-byte-is-read ()
  "Once Emacs reads the wake byte, the next wake writes another one."
  (unwind-protect
      (progn
        (w-emacs-remote-server--wake)
        (should (eq w-emacs-remote-server--wake-pending t))
        (accept-process-output w-emacs-remote-server--wake-pipe 1)
        (should-not w-emacs-remote-server--wake-pending)
        (w-emacs-remote-server--wake)
        (should (eq w-emacs-remote-server--wake-pending t)))
    (w-emacs-remote-tests--drop-wake-pipe)))

(ert-deftest w-emacs-remote-mirror-largest-fitting-height-is-the-boundary ()
  "The search finds the largest height that fits, to 1/10 pt."
  (should (= (w-emacs-remote-mirror--largest-fitting-height
              130 (lambda (height) (<= height 113)))
             113))
  (should (= (w-emacs-remote-mirror--largest-fitting-height
              130 (lambda (_height) t))
             130))
  (should (= (w-emacs-remote-mirror--largest-fitting-height
              130 (lambda (_height) nil))
             60))
  (should (= (w-emacs-remote-mirror--largest-fitting-height
              130 (lambda (height) (<= height 60)))
             60)))

(ert-deftest w-emacs-remote-mirror-fit-font-takes-the-largest-size-that-fits ()
  "The text shrinks only as far as the server's grid needs, and no further."
  (let ((session (make-w-emacs-remote-mirror-session
                  :port 17853 :frame (selected-frame)
                  :layout (list (list :cells 200 :lines 67) nil)))
        (chosen nil))
    (cl-letf (((symbol-function 'face-attribute) (lambda (&rest _) 130))
              ((symbol-function 'set-face-attribute)
               (lambda (_face _frame &rest args)
                 (setq chosen (plist-get args :height))))
              ((symbol-function 'w-emacs-remote-mirror--grid-fits-p)
               (lambda (_frame height _lines _cols) (<= height 100))))
      (w-emacs-remote-mirror--fit-font session))
    (should (= chosen 100))
    (should (= (w-emacs-remote-mirror-session-font session) 130))))

(ert-deftest w-emacs-remote-mirror-fit-font-keeps-text-that-fits ()
  "Text that already fits keeps its size. When nothing fits, the smallest is used."
  (let ((session (make-w-emacs-remote-mirror-session
                  :port 17853 :frame (selected-frame)
                  :layout (list (list :cells 200 :lines 67) nil)))
        (chosen nil))
    (cl-letf (((symbol-function 'face-attribute) (lambda (&rest _) 130))
              ((symbol-function 'set-face-attribute)
               (lambda (_face _frame &rest args)
                 (setq chosen (plist-get args :height))))
              ((symbol-function 'w-emacs-remote-mirror--grid-fits-p)
               (lambda (&rest _) t)))
      (w-emacs-remote-mirror--fit-font session))
    (should (= chosen 130))
    (cl-letf (((symbol-function 'set-face-attribute)
               (lambda (_face _frame &rest args)
                 (setq chosen (plist-get args :height))))
              ((symbol-function 'w-emacs-remote-mirror--grid-fits-p)
               (lambda (&rest _) nil)))
      (w-emacs-remote-mirror--fit-font session))
    (should (= chosen 60))))

(ert-deftest w-emacs-remote-mirror-d2-first-layout-keeps-the-frame ()
  "With D2 the server follows the client's frame, so the first layout leaves it alone."
  (save-window-excursion
    (let* ((session (make-w-emacs-remote-mirror-session
                     :port 17853 :frame (selected-frame)))
           (tree (list :split "stacked"
                       :children (vector (list :window 1 :lines 36 :cells 150)
                                         (list :window 2 :lines 1 :cells 150))))
           (calls nil))
      (let ((w-emacs-remote-client-fit-font nil)
            (w-emacs-remote-client-send-resize t))
        (cl-letf (((symbol-function 'set-frame-size)
                   (lambda (_frame cols rows) (push (cons cols rows) calls))))
          (w-emacs-remote-mirror--apply-layout
           session (list :cells 150 :lines 40) tree)))
      (should-not calls))))

(ert-deftest w-emacs-remote-server-fit-unmaximizes-and-restores ()
  "A maximized frame is made normal to fit the client, then maximized again."
  (let ((w-emacs-remote-server--saved-size nil)
        (w-emacs-remote-resize-server t)
        (params nil)
        (sizes nil))
    (cl-letf (((symbol-function 'frame-parameter)
               (lambda (_frame name) (and (eq name 'fullscreen) 'maximized)))
              ((symbol-function 'frame-width) (lambda (&optional _frame) 230))
              ((symbol-function 'frame-height) (lambda (&optional _frame) 67))
              ((symbol-function 'frame-live-p) (lambda (_frame) t))
              ((symbol-function 'set-frame-parameter)
               (lambda (_frame name value) (push (cons name value) params)))
              ((symbol-function 'set-frame-size)
               (lambda (_frame cols rows) (push (cons cols rows) sizes))))
      (w-emacs-remote-server--fit 80 35)
      (should (equal params '((fullscreen . nil))))
      (should (equal sizes '((80 . 35))))
      (w-emacs-remote-server--restore-size)
      (should (equal (car params) '(fullscreen . maximized)))
      (should (equal (length sizes) 1)))))

;;; Search (6.8)

(require 'w-emacs-remote-discovery)

(defun w-emacs-remote-discovery-test--reply (instance port name)
  "Return a decoded reply, as `dns-read' gives it, for a server answering for INSTANCE."
  (let ((full (concat instance "._w-emacs-remote._tcp.local")))
    (list (list 'id 4242) (list 'response-p t) (list 'response-code 'no-error)
          (list 'answers
                (list (list "_w-emacs-remote._tcp.local" (list 'type 'PTR)
                            (list 'class 'IN) (list 'ttl 10) (list 'data full))))
          (list 'additionals
                (list (list full (list 'type 'TXT) (list 'class 'IN) (list 'ttl 10)
                            (list 'data (concat "\tversion=1\tname=" name)))
                      (list full (list 'type 'SRV) (list 'class 'IN) (list 'ttl 10)
                            (list 'data (list (list 'priority 0) (list 'weight 0)
                                              (list 'port port)
                                              (list 'target "mac.local")))))))))

(ert-deftest w-emacs-remote-discovery-reads-the-subnet-text ()
  (should (equal (w-emacs-remote-discovery--parse-subnet "192.168.1.0/24")
                 '(192 168 1)))
  (should-not (w-emacs-remote-discovery--parse-subnet "192.168.1.5/24"))
  (should-not (w-emacs-remote-discovery--parse-subnet "10.0.0.0/16"))
  (should-not (w-emacs-remote-discovery--parse-subnet "300.1.1.0/24"))
  (should-not (w-emacs-remote-discovery--parse-subnet nil)))

(ert-deftest w-emacs-remote-discovery-hosts-skip-network-and-broadcast ()
  (let ((hosts (w-emacs-remote-discovery--hosts '(192 168 1))))
    (should (= (length hosts) 254))
    (should (equal (car hosts) "192.168.1.1"))
    (should (equal (car (last hosts)) "192.168.1.254"))))

(ert-deftest w-emacs-remote-discovery-picks-the-first-private-slash-24 ()
  "Loopback and public addresses are skipped, and the first private /24 wins."
  (cl-letf (((symbol-function 'network-interface-list)
             (lambda (&rest _)
               '(("lo0" . [127 0 0 1 0])
                 ("utun0" . [100 96 5 117 0])
                 ("en0" . [192 168 1 20 0])
                 ("en1" . [10 0 0 5 0]))))
            ((symbol-function 'network-interface-info)
             (lambda (name)
               (pcase name
                 ("lo0" (list [127 0 0 1 0] nil [255 0 0 0 0] nil nil))
                 ("utun0" (list [100 96 5 117 0] nil [255 255 255 255 0] nil nil))
                 ("en0" (list [192 168 1 20 0] nil [255 255 255 0 0] nil nil))
                 ("en1" (list [10 0 0 5 0] nil [255 0 0 0 0] nil nil))))))
    (should (equal (w-emacs-remote-discovery--adapter-prefix) '(192 168 1)))))

(ert-deftest w-emacs-remote-discovery-reads-an-answer ()
  (let ((server (w-emacs-remote-discovery--parse
                 (w-emacs-remote-discovery-test--reply "office-mac" 2222 "office-mac")
                 "192.168.1.20")))
    (should (equal server
                   '(:host "192.168.1.20" :instance "office-mac"
                     :name "office-mac" :ssh-port 2222)))))

(ert-deftest w-emacs-remote-discovery-ignores-queries-and-other-services ()
  (let ((query (w-emacs-remote-discovery-test--reply "office-mac" 22 "office-mac"))
        (other (w-emacs-remote-discovery-test--reply "printer" 22 "printer")))
    (setcar (cdr (assq 'response-p query)) nil)
    (should-not (w-emacs-remote-discovery--parse query "192.168.1.20"))
    (setcar (cdr (assq 'response-p other)) t)
    (setcar (cdr (car (dns-get 'answers other))) 'A)
    (should-not (w-emacs-remote-discovery--parse other "192.168.1.21"))))

(ert-deftest w-emacs-remote-discovery-query-asks-for-the-service ()
  (let* ((decoded (dns-read (w-emacs-remote-discovery--query)))
         (question (car (dns-get 'queries decoded))))
    (should-not (dns-get 'response-p decoded))
    (should (equal (car question) "_w-emacs-remote._tcp.local"))
    (should (eq (dns-get 'type question) 'PTR))))

(ert-deftest w-emacs-remote-discovery-windows-script-has-the-query-and-subnet ()
  (let ((script (w-emacs-remote-discovery--windows-script "QUJD" "192.168.1." 2)))
    (should (string-match-p "FromBase64String('QUJD')" script))
    (should (string-match-p "'192\\.168\\.1\\.' +" script))
    (should (string-match-p "5353" script))
    ;; The script goes in as an encoded command, and double quotes would break it.
    (should-not (string-match-p "\"" script))))

(ert-deftest w-emacs-remote-discovery-parses-powershell-replies ()
  (should (equal (w-emacs-remote-discovery--parse-windows-output
                  "192.168.1.20 YWJj\r\nnot a line\r\n10.0.0.5 eHl6\r\n")
                 '(("192.168.1.20" . "abc") ("10.0.0.5" . "xyz")))))

(ert-deftest w-emacs-remote-discovery-sweep-picks-powershell-on-windows ()
  (let ((seen nil))
    (cl-letf (((symbol-function 'w-emacs-remote-discovery--sweep-windows)
               (lambda (_prefix) (push 'windows seen) nil))
              ((symbol-function 'w-emacs-remote-discovery--sweep-datagram)
               (lambda (_prefix) (push 'datagram seen) nil)))
      (let ((system-type 'windows-nt))
        (w-emacs-remote-discovery--sweep '(192 168 1)))
      (let ((system-type 'gnu/linux))
        (w-emacs-remote-discovery--sweep '(192 168 1))))
    (should (equal (reverse seen) '(windows datagram)))))

(ert-deftest w-emacs-remote-discovery-windows-search-runs-in-powershell ()
  (let ((seen nil))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (&rest _) "powershell.exe"))
              ((symbol-function 'call-process)
               (lambda (program _infile destination _display &rest args)
                 (setq seen (cons program args))
                 (when destination (insert "192.168.1.20 YWJj\r\n"))
                 0)))
      ;; "abc" is not a DNS reply, so no server is listed.
      (should-not (w-emacs-remote-discovery--sweep-windows '(192 168 1))))
    (should (string-match-p "powershell" (car seen)))
    (should (member "-EncodedCommand" seen))
    (let ((script (decode-coding-string
                   (base64-decode-string (car (last seen))) 'utf-16le)))
      (should (string-match-p "'192\\.168\\.1\\.' +" script)))))

(ert-deftest w-emacs-remote-discovery-no-socket-message-names-the-error-and-the-way-out ()
  (let ((system-type 'gnu/linux))
    (should (string-prefix-p "w_emacs_remote: could not open UDP sockets for the search"
                             (w-emacs-remote-discovery--no-socket-text nil)))
    (should (string-match-p "Datagram not supported"
                            (w-emacs-remote-discovery--no-socket-text
                             '(error "Datagram not supported")))))
  (let ((system-type 'windows-nt))
    (should (string-match-p "SPC o t r c"
                            (w-emacs-remote-discovery--no-socket-text nil)))))

(ert-deftest w-emacs-remote-discovery-says-so-when-no-socket-opens ()
  (cl-letf (((symbol-function 'make-network-process)
             (lambda (&rest _) (error "no datagram sockets"))))
    (should-error (w-emacs-remote-discovery--sweep '(192 168 1))
                  :type 'user-error)))

(ert-deftest w-emacs-remote-server-advertises-the-service-name-and-port ()
  (should (equal (w-emacs-remote-server--advertise-args "office-mac" 22)
                 (list "-R" "office-mac" "_w-emacs-remote._tcp" "local" "22"
                       (format "version=%d" w-emacs-remote-protocol-version)
                       "name=office-mac")))
  (let ((w-emacs-remote-advertised-name "example-host"))
    (should (equal (w-emacs-remote-server--advertise-name) "example-host")))
  ;; The default must not be the computer name, which can hold a person's name.
  (should (equal (default-value 'w-emacs-remote-advertised-name)
                 "w_emacs_remote server")))

(ert-deftest w-emacs-remote-discovery-reads-the-windows-lan-on-wsl ()
  "The Windows adapter with a gateway wins. /20 and public addresses are skipped."
  (should (equal (w-emacs-remote-discovery--parse-windows-adapters
                  (concat "172.20.1.5|20|False\r\n"
                          "192.168.1.20|24|True\r\n"
                          "127.0.0.1|8|False\r\n"
                          "192.168.7.9|24|False\r\n"
                          "8.8.8.8|24|True\r\n"))
                 '(192 168 1)))
  (should (equal (w-emacs-remote-discovery--parse-windows-adapters
                  "10.1.2.3|24|False\n")
                 '(10 1 2)))
  (should-not (w-emacs-remote-discovery--parse-windows-adapters
               "172.20.1.5|20|True\n\n")))

;;; Quitting

(ert-deftest w-emacs-remote-quit-guards-are-installed ()
  (should (memq #'w-emacs-remote-mirror--query-quit kill-emacs-query-functions))
  (should (memq #'w-emacs-remote-server--query-quit kill-emacs-query-functions))
  (should (advice-member-p #'w-emacs-remote-mirror--guard-kill-emacs 'kill-emacs))
  (should (advice-member-p #'w-emacs-remote-server--guard-kill-emacs 'kill-emacs)))

(ert-deftest w-emacs-remote-client-refuses-to-quit-while-in-use ()
  (let ((w-emacs-remote-client-protect-quit t))
    (dolist (state '(connecting connected reconnecting))
      (let ((w-emacs-remote-mirror--active
             (make-w-emacs-remote-mirror-session :port 17853 :state state)))
        (should (w-emacs-remote-mirror--quit-blocked-p))
        (should-not (w-emacs-remote-mirror--query-quit))
        (should-error (w-emacs-remote-mirror--guard-kill-emacs)
                      :type 'user-error)))))

(ert-deftest w-emacs-remote-client-allows-quit-when-idle-or-off ()
  (let ((w-emacs-remote-client-protect-quit t)
        (w-emacs-remote-mirror--active nil))
    (should-not (w-emacs-remote-mirror--quit-blocked-p))
    (should (w-emacs-remote-mirror--query-quit))
    (should-not (w-emacs-remote-mirror--guard-kill-emacs)))
  (let ((w-emacs-remote-client-protect-quit nil)
        (w-emacs-remote-mirror--active
         (make-w-emacs-remote-mirror-session :port 17853 :state 'connected)))
    (should-not (w-emacs-remote-mirror--quit-blocked-p))
    (should (w-emacs-remote-mirror--query-quit))))

(ert-deftest w-emacs-remote-server-refuses-to-quit-while-a-client-is-connected ()
  (let ((w-emacs-remote-server-protect-quit t))
    (cl-letf (((symbol-function 'w-emacs-remote-server--mirrored-clients)
               (lambda () '(fake-client))))
      (should (w-emacs-remote-server--quit-blocked-p))
      (should-not (w-emacs-remote-server--query-quit))
      (should-error (w-emacs-remote-server--guard-kill-emacs) :type 'user-error))
    (cl-letf (((symbol-function 'w-emacs-remote-server--mirrored-clients)
               (lambda () nil)))
      (should-not (w-emacs-remote-server--quit-blocked-p))
      (should (w-emacs-remote-server--query-quit)))))

(ert-deftest w-emacs-remote-mirror-connect-prompt-lists-found-servers ()
  "A server the search found is offered unless it is already saved."
  (let ((w-emacs-remote-history-found
         '((:host "192.168.1.20" :name "office-mac" :ssh-port 22)
           (:host "192.168.1.30" :name "other" :ssh-port 22)))
        (saved (list '(:host "192.168.1.30" :user "alice" :ssh-port 22))))
    (let ((found (w-emacs-remote-mirror--found-candidates saved)))
      (should (= (length found) 1))
      (should (string-prefix-p "found: office-mac" (car (car found))))
      (should (equal (plist-get (cdr (car found)) :host) "192.168.1.20")))))

(ert-deftest w-emacs-remote-mirror-found-server-asks-for-the-user ()
  (cl-letf (((symbol-function 'w-emacs-remote-history-entries) (lambda () nil))
            ((symbol-function 'read-string) (lambda (&rest _) "alice")))
    (let ((entry (w-emacs-remote-mirror--found-entry
                  '(:host "192.168.1.20" :name "office-mac" :ssh-port 22))))
      (should (equal (plist-get entry :user) "alice"))
      (should (equal (plist-get entry :host) "192.168.1.20"))
      (should (= (plist-get entry :ssh-port) 22)))))

;;; Flow control

(defun w-emacs-remote-flow-test--proc ()
  "Return a live process to hold flow-control state on."
  (let ((proc (start-process "w-emacs-remote-flow-test" nil "cat")))
    (set-process-query-on-exit-flag proc nil)
    proc))

(ert-deftest w-emacs-remote-server-flow-control-holds-what-the-window-cannot-take ()
  (let ((proc (w-emacs-remote-flow-test--proc))
        (w-emacs-remote-server-window 100)
        (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'process-send-string)
                   (lambda (_proc text) (push text sent))))
          (dotimes (_ 5)
            (w-emacs-remote-server--queue proc (make-string 40 ?x)))
          (should (= (length sent) 2))
          (should (= (length (process-get proc 'w-emacs-remote-flow-queue)) 3))
          (w-emacs-remote-server--acknowledge proc 80)
          (should (= (length sent) 4))
          (should (= (length (process-get proc 'w-emacs-remote-flow-queue)) 1))
          ;; More than was sent is clamped, so the last message goes out.
          (w-emacs-remote-server--acknowledge proc 200)
          (should (= (length sent) 5))
          (should (null (process-get proc 'w-emacs-remote-flow-queue))))
      (delete-process proc))))

(ert-deftest w-emacs-remote-server-flow-control-sends-a-large-message-when-idle ()
  (let ((proc (w-emacs-remote-flow-test--proc))
        (w-emacs-remote-server-window 10)
        (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'process-send-string)
                   (lambda (_proc text) (push text sent))))
          (w-emacs-remote-server--queue proc (make-string 50 ?y))
          (should (= (length sent) 1))
          (should-not (process-get proc 'w-emacs-remote-flow-queue)))
      (delete-process proc))))

(ert-deftest w-emacs-remote-server-drops-a-client-that-stops-reading ()
  (let* ((proc (w-emacs-remote-flow-test--proc))
         (w-emacs-remote-server-window 10)
         (w-emacs-remote-server-stall-timeout 5)
         (w-emacs-remote-server--clients (list proc)))
    (cl-letf (((symbol-function 'process-send-string) (lambda (_p _s) nil)))
      (w-emacs-remote-server--queue proc (make-string 10 ?a))
      (w-emacs-remote-server--queue proc (make-string 10 ?b))
      (should-not (w-emacs-remote-server--stalled-p proc))
      (should (w-emacs-remote-server--stalled-p proc (+ (float-time) 6)))
      (w-emacs-remote-server--watch-clients (+ (float-time) 6))
      (should-not (process-live-p proc))
      (should-not (memq proc w-emacs-remote-server--clients)))))

(ert-deftest w-emacs-remote-client-acknowledges-what-it-read ()
  (let ((proc (w-emacs-remote-flow-test--proc))
        (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'process-send-string)
                   (lambda (_proc text) (push text sent))))
          (let ((ping (w-emacs-remote-protocol-encode
                       (w-emacs-remote-protocol-ping 7))))
            (w-emacs-remote-client--filter proc ping)
            (w-emacs-remote-client--filter proc ping)
            (let ((ack (w-emacs-remote-protocol-decode
                        (string-trim-right (car sent)))))
              (should (equal (plist-get ack :type) "ack"))
              (should (= (plist-get ack :received) (* 2 (length ping)))))))
      (delete-process proc))))

(ert-deftest w-emacs-remote-client-powershell-start-quotes-its-text ()
  "The tunnel's command quotes single quotes for PowerShell and keeps the log paths."
  (should (equal (w-emacs-remote-client-ps-quote "it's") "'it''s'"))
  (let ((command (w-emacs-remote-client-start-command
                  "C:\\Program Files\\OpenSSH\\ssh.exe"
                  "-N -i \"C:\\Users\\A B\\.ssh\\key\""
                  "C:\\Temp\\ssh.log")))
    (should (string-prefix-p "Start-Process -WindowStyle Hidden" command))
    (should (string-match-p "-FilePath 'C:\\\\Program Files\\\\OpenSSH\\\\ssh.exe'" command))
    (should (string-match-p "-RedirectStandardError 'C:\\\\Temp\\\\ssh.log.err'" command))
    (should (string-match-p "-RedirectStandardOutput 'C:\\\\Temp\\\\ssh.log.out'" command))))

(ert-deftest w-emacs-remote-client-log-tail-reads-every-file-given ()
  "The failure check reads both ssh's log and PowerShell's error file."
  (let ((log (make-temp-file "wer-log"))
        (err (make-temp-file "wer-err")))
    (unwind-protect
        (progn
          (with-temp-file log (insert "debug line\n"))
          (with-temp-file err (insert "Permission denied (publickey)\n"))
          (should (string-match-p "Permission denied"
                                  (w-emacs-remote-client-log-tail (list log err))))
          (should (equal (w-emacs-remote-client-log-tail "/nonexistent/wer-x") "")))
      (delete-file log)
      (delete-file err))))

(ert-deftest w-emacs-remote-client-ssh-logs-include-the-error-file ()
  (let ((w-emacs-remote-ssh-log-file "/tmp/wer/w-emacs-remote-ssh.log"))
    (should (equal (w-emacs-remote-client-ssh-logs)
                   '("/tmp/wer/w-emacs-remote-ssh.log"
                     "/tmp/wer/w-emacs-remote-ssh.log.err")))))

(ert-deftest w-emacs-remote-client-ssh-log-is-a-full-path ()
  "ssh cannot expand a ~ in its -E log path on Windows, so the path is full."
  (let ((user-emacs-directory "~/.config/emacs/"))
    (let ((path (w-emacs-remote-client-ssh-log-path)))
      (should (file-name-absolute-p path))
      (should-not (string-prefix-p "~" path))
      (should (string-suffix-p "w-emacs-remote-ssh.log" path)))))

(ert-deftest w-emacs-remote-client-tunnel-start-waits-on-no-pipe ()
  "PowerShell gets no output destination, so Emacs does not wait for ssh to close a pipe."
  (let ((seen nil))
    (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) "powershell.exe"))
              ((symbol-function 'call-process)
               (lambda (program infile destination display &rest args)
                 (setq seen (list program infile destination display args))
                 0)))
      (let ((w-emacs-remote-ssh-log-file "/tmp/wer/w-emacs-remote-ssh.log"))
        (w-emacs-remote-client-start-detached-tunnel '("ssh" "-N" "host"))))
    (should (null (nth 1 seen)))
    (should (null (nth 2 seen)))
    (let ((script (decode-coding-string
                   (base64-decode-string (car (last (nth 4 seen)))) 'utf-16le)))
      (should (string-match-p "Start-Process" script))
      (should (string-match-p "catch { exit 1 }" script))
      (should (string-match-p "-ErrorAction Stop" script)))))

(ert-deftest w-emacs-remote-client-starts-the-tunnel-through-powershell-on-windows ()
  (let ((system-type 'windows-nt))
    (should (w-emacs-remote-client-detached-p)))
  (let ((system-type 'darwin))
    (should-not (w-emacs-remote-client-detached-p))))

(ert-deftest w-emacs-remote-snapshot-gutter-numbers-the-rows ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "one\ntwo\nthree")))
      (with-current-buffer buffer
        (setq display-line-numbers t))
      (let* ((gutter (nth 3 (w-emacs-remote-snapshot--window-rows (selected-window))))
             (entries (cdr gutter)))
        (should (= (car gutter) 2))
        (should (equal (nth 0 (nth 0 entries)) "1 "))
        (should (equal (nth 0 (nth 1 entries)) "2 "))
        (should (equal (nth 0 (nth 2 entries)) "3 "))))))

(ert-deftest w-emacs-remote-snapshot-gutter-carries-fringe-bitmaps ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "one\ntwo")))
      (with-current-buffer buffer
        (let ((overlay (make-overlay (point-min) (point-min))))
          (overlay-put overlay 'before-string
                       (propertize " " 'display '((left-fringe filled-rectangle default))))))
      (let* ((entries (cdr (nth 3 (w-emacs-remote-snapshot--window-rows (selected-window))))))
        (should (eq (nth 1 (nth 0 entries)) 'left))
        (should (equal (nth 2 (nth 0 entries)) "filled-rectangle"))
        (should (nth 3 (nth 0 entries)))
        (should-not (nth 1 (nth 1 entries)))))))

(ert-deftest w-emacs-remote-snapshot-sends-the-gutter-until-it-changes ()
  (save-window-excursion
    (let ((buffer (w-emacs-remote-test--show "one\ntwo")))
      (with-current-buffer buffer
        (setq display-line-numbers t))
      (let* ((first (w-emacs-remote-snapshot-messages (w-emacs-remote-snapshot-take) nil))
             (types (mapcar (lambda (message) (plist-get message :type)) (car first)))
             (again (w-emacs-remote-snapshot-messages
                     (w-emacs-remote-snapshot-take) (cdr first)))
             (again-types (mapcar (lambda (message) (plist-get message :type))
                                  (car again))))
        (should (member "gutter" types))
        (should-not (member "gutter" again-types))))))

(ert-deftest w-emacs-remote-mirror-draws-the-gutter-in-the-margin ()
  (save-window-excursion
    (let* ((session (make-w-emacs-remote-mirror-session :port 17853 :frame (selected-frame)))
           (buffer (w-emacs-remote-mirror--buffer session 7)))
      (w-emacs-remote-mirror--reset buffer 2)
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert "one\ntwo")))
      (w-emacs-remote-mirror--apply-gutter
       session 7 2
       (list (list :number "1 " :side "" :bitmap "" :face -1)
             (list :number "" :side "left" :bitmap "filled-rectangle" :face -1)))
      (with-current-buffer buffer
        (let ((marks (seq-filter (lambda (overlay)
                                   (overlay-get overlay 'w-emacs-remote-gutter))
                                 (overlays-in (point-min) (point-max)))))
          (should (= (length marks) 2))
          (should (cl-some (lambda (overlay)
                             (equal (get-text-property 0 'display
                                                       (overlay-get overlay 'before-string))
                                    '((margin left-margin) "1 ")))
                           marks))
          (should (cl-some (lambda (overlay)
                             (equal (get-text-property 0 'display
                                                       (overlay-get overlay 'before-string))
                                    '((left-fringe filled-rectangle nil))))
                           marks)))))))

;;; Diagrams sent as source (w-emacs-remote-diagram-*)

(defun w-emacs-remote-test--diagram-snapshot (&optional diagram)
  "Return a one-window snapshot whose window carries DIAGRAM, or none."
  (list :frame '(:cells 80 :lines 24)
        :tree '(:id 1 :kind "text" :lines 24 :cells 80)
        :windows (list (list :id 1 :kind "unsupported"
                             :rows (list (cons "panel" nil))
                             :diagram diagram
                             :gutter (cons 0 nil)
                             :cursor nil :cursor-type nil))))

(defun w-emacs-remote-test--diagram (&optional key height)
  "Return a diagram description with KEY (default \"k1\") and HEIGHT rows."
  (list :key (or key "k1") :name "flow.mmd" :text "graph TD; A-->B"
        :top 0 :height (or height 1)))

(defun w-emacs-remote-test--types (messages type)
  "Return the messages of TYPE in MESSAGES."
  (cl-remove-if-not (lambda (message) (equal (plist-get message :type) type))
                    messages))

(ert-deftest w-emacs-remote-diagram-hello-names-features-only-when-given ()
  (should-not (plist-member (w-emacs-remote-protocol-hello "c" 80 24) :features))
  (should (equal (plist-get (w-emacs-remote-protocol-hello "c" 80 24 '("diagram"))
                            :features)
                 ["diagram"])))

(ert-deftest w-emacs-remote-diagram-message-carries-the-source ()
  (let ((message (w-emacs-remote-protocol-diagram 1 "k1" "flow.mmd" "graph TD" 0 5)))
    (should (equal (plist-get message :type) "diagram"))
    (should (equal (plist-get message :key) "k1"))
    (should (equal (plist-get message :text) "graph TD"))
    (should (equal (plist-get message :height) 5)))
  (should (equal (w-emacs-remote-protocol-diagram-clear 1)
                 '(:type "diagram-clear" :window 1))))

(ert-deftest w-emacs-remote-diagram-sent-only-to-clients-that-name-the-feature ()
  (let* ((snapshot (w-emacs-remote-test--diagram-snapshot
                    (w-emacs-remote-test--diagram)))
         (plain (car (w-emacs-remote-snapshot-messages snapshot nil)))
         (named (w-emacs-remote-snapshot-messages snapshot nil '("diagram"))))
    (should (null (w-emacs-remote-test--types (car plain) "diagram")))
    (should (= 1 (length (w-emacs-remote-test--types (car named) "diagram"))))
    (should (equal (plist-get (car (w-emacs-remote-test--types (car named) "diagram"))
                              :text)
                   "graph TD; A-->B"))))

(ert-deftest w-emacs-remote-diagram-sent-once-until-it-changes ()
  (let* ((diagram (w-emacs-remote-test--diagram))
         (first (w-emacs-remote-snapshot-messages
                 (w-emacs-remote-test--diagram-snapshot diagram) nil '("diagram")))
         (again (w-emacs-remote-snapshot-messages
                 (w-emacs-remote-test--diagram-snapshot diagram)
                 (cdr first) '("diagram")))
         (taller (w-emacs-remote-snapshot-messages
                  (w-emacs-remote-test--diagram-snapshot
                   (w-emacs-remote-test--diagram "k1" 3))
                  (cdr again) '("diagram"))))
    (should (= 1 (length (w-emacs-remote-test--types (car first) "diagram"))))
    (should (null (w-emacs-remote-test--types (car again) "diagram")))
    (should (= 1 (length (w-emacs-remote-test--types (car taller) "diagram"))))))

(ert-deftest w-emacs-remote-diagram-clear-when-the-window-stops-showing-it ()
  (let* ((first (w-emacs-remote-snapshot-messages
                 (w-emacs-remote-test--diagram-snapshot
                  (w-emacs-remote-test--diagram))
                 nil '("diagram")))
         (after (w-emacs-remote-snapshot-messages
                 (w-emacs-remote-test--diagram-snapshot nil)
                 (cdr first) '("diagram"))))
    (should (= 1 (length (w-emacs-remote-test--types (car after) "diagram-clear"))))
    (should (equal (plist-get (car (w-emacs-remote-test--types (car after) "diagram-clear"))
                              :window)
                   1))))

(defvar w-emacs-remote-test--renders nil
  "Calls made to a test renderer, newest first.")

(defmacro w-emacs-remote-test--with-renderer (result &rest body)
  "Run BODY with a renderer that answers each call with RESULT, a (PICTURE PROBLEM)."
  (declare (indent 1))
  `(let ((w-emacs-remote-test--renders nil)
         (w-emacs-remote-diagram-render-function
          (lambda (text name key callback)
            (push (list text name key) w-emacs-remote-test--renders)
            (funcall callback (car ,result) (cadr ,result)))))
     ,@body))

(defun w-emacs-remote-test--diagram-session ()
  (make-w-emacs-remote-mirror-session :port 17853 :frame (selected-frame)))

(defun w-emacs-remote-test--diagram-buffer (session)
  "Show a three-row mirror for window 1 of SESSION, with body rows 1 and 2."
  (let ((buffer (w-emacs-remote-mirror--buffer session 1)))
    (set-window-buffer (selected-window) buffer)
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "header\nbody one\nbody two\nmode\n")))
    buffer))

(ert-deftest w-emacs-remote-diagram-features-need-a-renderer ()
  (let ((w-emacs-remote-diagram-render-function nil))
    (should (null (w-emacs-remote-mirror--features))))
  (let ((w-emacs-remote-diagram-render-function #'ignore))
    (should (equal (w-emacs-remote-mirror--features) '("diagram")))))

(ert-deftest w-emacs-remote-diagram-picture-covers-the-body-rows ()
  (save-window-excursion
    (let* ((session (w-emacs-remote-test--diagram-session))
           (buffer (w-emacs-remote-test--diagram-buffer session)))
      (w-emacs-remote-test--with-renderer '("/tmp/flow.ppm" nil)
        (w-emacs-remote-mirror--apply-diagram
         session 1 "k1" "flow.mmd" "graph TD" 1 2)
        (should (equal (caar w-emacs-remote-test--renders) "graph TD"))
        (with-current-buffer buffer
          (let ((overlay w-emacs-remote-mirror--diagram-overlay))
            (should (overlayp overlay))
            (should (equal (buffer-substring (overlay-start overlay) (overlay-end overlay))
                           "body one\nbody two"))
            (should (eq (car-safe (overlay-get overlay 'display)) 'image))))))))

(ert-deftest w-emacs-remote-diagram-problem-is-shown-over-the-rows ()
  (save-window-excursion
    (let* ((session (w-emacs-remote-test--diagram-session))
           (buffer (w-emacs-remote-test--diagram-buffer session)))
      (w-emacs-remote-test--with-renderer '(nil "mmdc failed")
        (w-emacs-remote-mirror--apply-diagram
         session 1 "k2" "flow.mmd" "graph TD" 1 2)
        (with-current-buffer buffer
          (should (equal (overlay-get w-emacs-remote-mirror--diagram-overlay 'display)
                         "Diagram not shown: mmdc failed")))))))

(ert-deftest w-emacs-remote-diagram-rendered-once-per-key-and-cleared ()
  (save-window-excursion
    (let* ((session (w-emacs-remote-test--diagram-session))
           (buffer (w-emacs-remote-test--diagram-buffer session)))
      (w-emacs-remote-test--with-renderer '("/tmp/flow.ppm" nil)
        (w-emacs-remote-mirror--apply-diagram session 1 "k1" "flow.mmd" "graph TD" 1 2)
        (w-emacs-remote-mirror--apply-diagram session 1 "k1" "flow.mmd" "graph TD" 1 2)
        (should (= 1 (length w-emacs-remote-test--renders)))
        (w-emacs-remote-mirror--apply-diagram-clear session 1)
        (with-current-buffer buffer
          (should-not (overlayp w-emacs-remote-mirror--diagram-overlay))
          (should-not w-emacs-remote-mirror--diagram))))))

(ert-deftest w-emacs-remote-diagram-stale-result-is-dropped ()
  (save-window-excursion
    (let* ((session (w-emacs-remote-test--diagram-session))
           (buffer (w-emacs-remote-test--diagram-buffer session))
           (callbacks nil)
           (w-emacs-remote-diagram-render-function
            (lambda (_text _name _key callback)
              (setq callbacks (append callbacks (list callback))))))
      (w-emacs-remote-mirror--apply-diagram session 1 "old" "a.mmd" "x" 1 2)
      (w-emacs-remote-mirror--apply-diagram session 1 "new" "b.mmd" "y" 1 2)
      ;; The answer for the old key (the first callback) arrives after the server moved on.
      (funcall (nth 0 callbacks) "/tmp/old.ppm" nil)
      (with-current-buffer buffer
        (should (equal (car w-emacs-remote-mirror--diagram-result) "new"))
        (should-not (nth 1 w-emacs-remote-mirror--diagram-result))))))

(provide 'w-emacs-remote-tests)
;;; w-emacs-remote-tests.el ends here
