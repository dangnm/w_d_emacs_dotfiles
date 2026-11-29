;;; w-emacs-remote-spike.el --- GUI spike  -*- lexical-binding: t; -*-

;;; Commentary:

;; These checks need a live GUI frame. Run them in a GUI Emacs, not in batch
;; mode or a terminal:
;;
;;   M-x load-file RET
;;     ~/w_d_emacs_dotfiles/packages/w_emacs_remote/w-emacs-remote-spike.el RET
;;   M-x w-emacs-remote-spike-run RET
;;
;; Copy the contents of the *w-emacs-remote-spike* buffer back.
;;
;; While it runs, the selected window shows test buffers, and it is split once.
;; The window layout is restored at the end. Your file buffers are not edited.
;;
;; Checks (architecture.txt, section 16):
;;   A1   vertical motion from window-start matches the rows Emacs draws.
;;   A2   the cursor cell (posn-col-row) matches the wrapped column and row.
;;   A3   keys from unread-command-events are read in order: a prefix key, a
;;        minibuffer read, and the real command loop with C-x 3.
;;   A16  posn-col-row counts character cells and agrees with pixel positions.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defconst w-emacs-remote-spike--buffer "*w-emacs-remote-spike*"
  "Buffer that collects the results.")

(defvar w-emacs-remote-spike--verdicts nil
  "Alist of (CHECK . PASSED-P) for the summary.")

(defun w-emacs-remote-spike--log (format-string &rest args)
  "Append a formatted line to the results buffer."
  (with-current-buffer (get-buffer-create w-emacs-remote-spike--buffer)
    (goto-char (point-max))
    (insert (apply #'format format-string args) "\n")))

(defun w-emacs-remote-spike--verdict (check passed detail)
  "Record CHECK as PASSED or FAIL, and write DETAIL on the same line."
  (push (cons check passed) w-emacs-remote-spike--verdicts)
  (w-emacs-remote-spike--log "%s: %s. %s"
                             check (if passed "PASS" "FAIL") detail))

(defun w-emacs-remote-spike--run-check (check function win)
  "Run CHECK with FUNCTION in WIN. An error fails CHECK but not the others."
  (condition-case err
      (funcall function win)
    (error
     (w-emacs-remote-spike--verdict check nil (format "error: %S" err)))))

(defun w-emacs-remote-spike--fresh-buffer (name text)
  "Return buffer NAME holding TEXT, in plain mode with wrapping on."
  (let ((buffer (get-buffer-create name)))
    (with-current-buffer buffer
      (fundamental-mode)
      (when (fboundp 'evil-local-mode) (evil-local-mode -1))
      (setq-local truncate-lines nil)
      (setq-local word-wrap nil)
      (erase-buffer)
      (insert text)
      (goto-char (point-min)))
    buffer))

(defun w-emacs-remote-spike--show (win buffer)
  "Show BUFFER in WIN with its first line at the top, and redraw."
  (set-window-buffer win buffer)
  (with-current-buffer buffer
    (set-window-start win (point-min) t)
    (set-window-point win (point-min)))
  (redisplay t))

(defun w-emacs-remote-spike--environment (win)
  "Write the frame and window facts the checks depend on."
  (w-emacs-remote-spike--log "w_emacs_remote GUI spike (A1, A2, A3, A16)")
  (w-emacs-remote-spike--log "Emacs %s on window-system %s"
                             emacs-version window-system)
  (w-emacs-remote-spike--log "frame character cell: %d x %d pixels"
                             (frame-char-width) (frame-char-height))
  (w-emacs-remote-spike--log "window body: %d columns x %d rows, edges %S"
                             (window-body-width win) (window-body-height win)
                             (window-edges win))
  (w-emacs-remote-spike--log "fringes %S, margins %S"
                             (window-fringes win) (window-margins win))
  (when (< (window-body-width win) 40)
    (w-emacs-remote-spike--log
     "WARNING: window is narrower than 40 columns. Widen it and run again.")))

;;; Test text

(defun w-emacs-remote-spike--words (n)
  "Return exactly N characters of words and spaces."
  (let ((unit "abcdefghi klmnopq "))
    (substring (apply #'concat (make-list (1+ (/ n (length unit))) unit))
               0 n)))

(defun w-emacs-remote-spike--wrap-text (width)
  "Return test text with lines that wrap in a window WIDTH columns wide."
  (let ((lengths (list 0 1 5 (1- width) width (1+ width)
                       (* 2 width) (+ (* 2 width) 7) (* 3 (1- width))))
        lines)
    (dotimes (i 45)
      (push (format "L%02d:%s" i
                    (w-emacs-remote-spike--words
                     (nth (mod i (length lengths)) lengths)))
            lines))
    (mapconcat #'identity (nreverse lines) "\n")))

;;; A1: vertical motion matches drawn rows

(defun w-emacs-remote-spike--screen-row-start (start row)
  "Return the position at the start of screen ROW below START, or nil."
  (save-excursion
    (goto-char start)
    (when (= (vertical-motion row) row)
      (point))))

(defun w-emacs-remote-spike--check-a1 (win)
  "A1: vertical motion from window-start agrees with the drawn rows."
  (let ((buffer (w-emacs-remote-spike--fresh-buffer
                 "*w-emacs-remote-spike-wrap*"
                 (w-emacs-remote-spike--wrap-text (window-body-width win)))))
    (w-emacs-remote-spike--show win buffer)
    (with-selected-window win
      (with-current-buffer buffer
        (let* ((start (window-start win))
               (top (cdr (posn-col-row (posn-at-point start))))
               (row-checked 0) (row-bad nil)
               (line-checked 0) (line-bad nil))
          ;; Screen rows, found by vertical motion from window-start.
          (cl-loop for row from 0 below (window-body-height win)
                   for pos = (w-emacs-remote-spike--screen-row-start start row)
                   for posn = (and pos (posn-at-point pos))
                   while posn
                   do (cl-incf row-checked)
                   (let ((got (- (cdr (posn-col-row posn)) top)))
                     (unless (= got row)
                       (push (list row got) row-bad))))
          ;; Logical line starts, compared with count-screen-lines.
          (save-excursion
            (goto-char start)
            (catch 'done
              (while (not (eobp))
                (let ((posn (posn-at-point (point))))
                  (unless posn (throw 'done nil))
                  (cl-incf line-checked)
                  (let ((got (- (cdr (posn-col-row posn)) top))
                        (expected (count-screen-lines start (point))))
                    (unless (= got expected)
                      (push (list (line-number-at-pos) expected got)
                            line-bad))))
                (forward-line 1))))
          (w-emacs-remote-spike--verdict
           "A1" (and (>= row-checked 20) (null row-bad) (null line-bad))
           (format (concat "screen rows checked %d, mismatches %d; "
                           "logical lines checked %d, mismatches %d. "
                           "First row mismatches (row got): %S. "
                           "First line mismatches (line expected got): %S")
                   row-checked (length row-bad)
                   line-checked (length line-bad)
                   (seq-take (reverse row-bad) 3)
                   (seq-take (reverse line-bad) 3))))))))

;;; A2: cursor cell matches wrapped column and row

(defun w-emacs-remote-spike--check-a2 (win)
  "A2: the cursor cell from posn-col-row matches the wrapped column and row."
  (let* ((width (window-body-width win))
         (buffer (w-emacs-remote-spike--fresh-buffer
                  "*w-emacs-remote-spike-wrap*"
                  (w-emacs-remote-spike--wrap-text width))))
    (w-emacs-remote-spike--show win buffer)
    (with-selected-window win
      (with-current-buffer buffer
        (let* ((start (point-min))
               (origin (posn-at-point start))
               (top (cdr (posn-col-row origin)))
               (left (car (posn-col-row origin)))
               (checked 0) (bad nil))
          (save-excursion
            (goto-char start)
            (catch 'done
              (while (< checked 400)
                (let ((posn (posn-at-point (point))))
                  (unless posn (throw 'done nil))
                  (unless (eq (char-after) ?\n)
                    (cl-incf checked)
                    (let* ((col (current-column))
                           (want-row (+ (count-screen-lines
                                         start (line-beginning-position))
                                        (floor col width)))
                           (want-col (mod col width))
                           (got-row (- (cdr (posn-col-row posn)) top))
                           (got-col (- (car (posn-col-row posn)) left)))
                      (unless (and (= got-row want-row)
                                   (= got-col want-col))
                        (push (list (point) (list want-row want-col)
                                    (list got-row got-col))
                              bad)))))
                (if (eobp) (throw 'done nil) (forward-char 1)))))
          (w-emacs-remote-spike--verdict
           "A2" (and (>= checked 50) (null bad))
           (format "cursor cells checked %d, mismatches %d."
                   checked (length bad)))
          (when bad
            (w-emacs-remote-spike--log
             "  first mismatches (pos want got): %S"
             (seq-take (reverse bad) 3))))))))

;;; A16: posn-col-row counts character cells

(defun w-emacs-remote-spike--check-a16 (win)
  "A16: posn-col-row counts character cells, and agrees with pixels."
  (let ((buffer (w-emacs-remote-spike--fresh-buffer
                 "*w-emacs-remote-spike-wide*"
                 "ab中cd\tef\nsecond 中文 line\n")))
    (w-emacs-remote-spike--show win buffer)
    (with-selected-window win
      (with-current-buffer buffer
        (let* ((bol (point-min))
               (eol (save-excursion (goto-char bol) (line-end-position)))
               (origin (posn-at-point bol))
               (col0 (car (posn-col-row origin)))
               (px0 (car (posn-x-y origin)))
               (cell (float (frame-char-width)))
               (bad nil) (table nil))
          (unless (and origin (posn-x-y origin))
            (user-error "No pixel positions: this window has not been drawn"))
          (dolist (pos (number-sequence bol eol))
            (let* ((posn (posn-at-point pos))
                   (want (save-excursion (goto-char pos) (current-column)))
                   (got (- (car (posn-col-row posn)) col0))
                   (cells (round (/ (- (car (posn-x-y posn)) px0) cell))))
              (push (list (if (= pos eol) "EOL" (string (char-after pos)))
                          want got cells)
                    table)
              (unless (and (= got want) (= cells want))
                (push pos bad))))
          (let* ((line2 (save-excursion (goto-char bol) (forward-line 1)
                                        (point)))
                 (p2 (posn-at-point line2))
                 (drow (- (cdr (posn-col-row p2)) (cdr (posn-col-row origin))))
                 (dy (/ (float (- (cdr (posn-x-y p2))
                                  (cdr (posn-x-y origin))))
                        (frame-char-height))))
            (w-emacs-remote-spike--log
             "  characters (char want-col got-col pixel-cells):")
            (dolist (row (reverse table))
              (w-emacs-remote-spike--log "    %-4s %2d %2d %2d"
                                         (nth 0 row) (nth 1 row)
                                         (nth 2 row) (nth 3 row)))
            (w-emacs-remote-spike--verdict
             "A16" (and (null bad) (= drow 1))
             (format (concat "characters checked %d, column mismatches %d; "
                             "next line is row +%d (want +1). Pixel line "
                             "height %.2f character heights (info only: "
                             "rows come from screen lines, not pixels)")
                     (length table) (length bad) drow dy))))))))

;;; A3: queued keys reach the reader in order

(defvar w-emacs-remote-spike--commands nil
  "Commands run during the A3 command loop test, newest first.")

(defun w-emacs-remote-spike--note-command ()
  "Record the key and command that just ran, for A3.
Skip entries with no keys. The first call after the minibuffer exits sees
its exit command with no keys, which is not a key from the queue."
  (let ((keys (key-description (this-command-keys-vector))))
    (when (and this-command (not (string= keys "")))
      (push (format "%s (%s in %s)" keys this-command (buffer-name))
            w-emacs-remote-spike--commands))))

(defun w-emacs-remote-spike--check-a3 (win)
  "A3: keys queued in unread-command-events are read in order."
  (let* ((prefix (kbd "C-x 3"))
         (read-prefix
          (let ((unread-command-events (listify-key-sequence prefix)))
            (read-key-sequence nil)))
         (read-text
          (let ((unread-command-events (listify-key-sequence "abc\r")))
            (read-string "A3 minibuffer test (reads abc): ")))
         (buffer (w-emacs-remote-spike--fresh-buffer
                  "*w-emacs-remote-spike-keys*" ""))
         (windows-before (length (window-list)))
         (timer nil)
         loop-text loop-windows loop-evil)
    (select-window win)
    (switch-to-buffer buffer)
    ;; Evil turns itself back on when a buffer is shown. Turn it off, so the
    ;; test keys act as plain Emacs keys, and record the state.
    (when (and (fboundp 'evil-local-mode) (bound-and-true-p evil-local-mode))
      (evil-local-mode -1))
    (setq loop-evil (bound-and-true-p evil-local-mode))
    (setq w-emacs-remote-spike--commands nil)
    (add-hook 'post-command-hook #'w-emacs-remote-spike--note-command)
    (unwind-protect
        (let ((unread-command-events
               (append (listify-key-sequence "abc")
                       (listify-key-sequence prefix)
                       (listify-key-sequence "d"))))
          ;; The command loop reads the queue first. The timer ends the
          ;; recursive edit once the queue is empty.
          (setq timer (run-at-time 1.5 nil #'exit-recursive-edit))
          (recursive-edit))
      (when timer (cancel-timer timer))
      (remove-hook 'post-command-hook #'w-emacs-remote-spike--note-command))
    (setq loop-text (substring-no-properties
                     (with-current-buffer buffer (buffer-string)))
          loop-windows (length (window-list)))
    (w-emacs-remote-spike--verdict
     "A3"
     (and (equal (append read-prefix nil) (append prefix nil))
          (equal read-text "abc")
          (equal loop-text "abcd")
          (> loop-windows windows-before))
     (format (concat "prefix key read %s (want %s); minibuffer read %S "
                     "(want \"abc\"); command loop text %S (want \"abcd\"); "
                     "windows %d -> %d; evil-local-mode before the loop %S. "
                     "Commands run in order: %s")
             (key-description read-prefix) (key-description prefix)
             read-text loop-text windows-before loop-windows loop-evil
             (if w-emacs-remote-spike--commands
                 (mapconcat #'identity
                            (reverse w-emacs-remote-spike--commands) ", ")
               "none")))))

;;; Entry point

;;;###autoload
(defun w-emacs-remote-spike-run ()
  "Run the GUI checks A1, A2, A3, and A16. Results go to the spike buffer."
  (interactive)
  (unless window-system
    (user-error "Run this in a GUI Emacs frame (window-system is nil here)"))
  (let ((win (selected-window))
        (layout (current-window-configuration))
        (results (get-buffer-create w-emacs-remote-spike--buffer)))
    (with-current-buffer results (erase-buffer))
    (setq w-emacs-remote-spike--verdicts nil)
    (unwind-protect
        (progn
          (w-emacs-remote-spike--environment win)
          (w-emacs-remote-spike--run-check
           "A1" #'w-emacs-remote-spike--check-a1 win)
          (w-emacs-remote-spike--run-check
           "A2" #'w-emacs-remote-spike--check-a2 win)
          (w-emacs-remote-spike--run-check
           "A16" #'w-emacs-remote-spike--check-a16 win)
          (w-emacs-remote-spike--run-check
           "A3" #'w-emacs-remote-spike--check-a3 win))
      (set-window-configuration layout))
    (w-emacs-remote-spike--log
     "\nOverall: %s"
     (if (cl-every #'cdr w-emacs-remote-spike--verdicts)
         "all four checks PASS"
       "at least one check FAILED; see above"))
    (switch-to-buffer results)))

(provide 'w-emacs-remote-spike)
;;; w-emacs-remote-spike.el ends here
