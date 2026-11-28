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
            (should (equal unread-command-events '(97 f5 24))))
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
              (should (equal (cdr described) '(15 . 0)))))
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
            (should (equal (cdr (w-emacs-remote-snapshot--window-rows
                                 (selected-window)))
                           '(4 . 0))))
        (with-current-buffer buffer (remove-overlays))))))

(provide 'w-emacs-remote-tests)
;;; w-emacs-remote-tests.el ends here
