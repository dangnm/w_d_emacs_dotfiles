;;; w-buffer-resize.el --- Resize side-by-side windows by a typed ratio -*- lexical-binding: t; -*-

;;; Commentary:
;; `w-buffer-resize-horizontal' (bound to SPC w , h in config.org) resizes the
;; columns that sit side by side with the current window.  A column is either
;; one window or a stack of windows (2, 3, 4 rows); a stack counts as one
;; column and all its windows get the same width.  Type the ratio as digits
;; 1-4, one digit per column, left to right.  "1 2 1" makes the middle column
;; twice as wide as the two outer ones.
;;
;; - Enter applies early.  The third digit applies straight away.
;; - Fewer digits than windows: the missing ones count as 1.  "1 2" on three
;;   windows is 1:2:1.
;; - More digits than windows: the extra digits are dropped.  "1 1 1" on two
;;   windows is 1:1.
;; - Enter with no digits gives equal widths.
;; - Esc or C-g cancels.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defconst w-buffer-resize-max-keys 3
  "Most digits the ratio prompt takes before it applies on its own.")

(defun w-buffer-resize--row (window)
  "Return the columns side by side with WINDOW, left to right.
Each column is a window, or a stack of windows that share one column.
Return nil when WINDOW is not inside a side-by-side arrangement."
  (let ((slot window))
    ;; Climb until SLOT sits directly inside a horizontal combination.
    (while (and slot (not (window-combined-p slot t)))
      (setq slot (window-parent slot)))
    (when slot
      (let ((win (window-child (window-parent slot)))
            row)
        (while win
          (push win row)
          (setq win (window-next-sibling win)))
        (nreverse row)))))

(defun w-buffer-resize--fit (digits count)
  "Return DIGITS adjusted to COUNT entries: pad with 1s, or drop the extras."
  (let ((fitted (seq-take digits count)))
    (append fitted (make-list (- count (length fitted)) 1))))

(defun w-buffer-resize--widths (ratio total)
  "Split TOTAL into widths proportional to RATIO.
The last width takes the rounding remainder, so the widths add up to TOTAL."
  (let* ((sum (apply #'+ ratio))
         (leading (mapcar (lambda (part)
                            (round (* total (/ (float part) sum))))
                          (butlast ratio))))
    (append leading (list (- total (apply #'+ leading))))))

(defun w-buffer-resize--apply (row ratio)
  "Resize the windows in ROW so their widths follow RATIO."
  (let* ((total (apply #'+ (mapcar #'window-total-width row)))
         (targets (w-buffer-resize--widths ratio total)))
    (cl-loop for win in (butlast row)
             for target in targets
             do (window-resize win (- target (window-total-width win)) t))))

(defun w-buffer-resize--read-digits ()
  "Read ratio digits from the keyboard.
Return the digits as a list of integers, or :cancel."
  (let (digits)
    (catch 'done
      (while t
        (message "Resize ratio: %s_  (Enter apply, Esc cancel)"
                 (mapconcat #'number-to-string (reverse digits) ":"))
        (let ((event (condition-case nil (read-event) (quit ?\C-g))))
          (cond
           ((or (null event) (memq event '(?\C-g ?\e escape)))
            (throw 'done :cancel))
           ((memq event '(?\r ?\n return))
            (throw 'done (reverse digits)))
           ((and (integerp event) (<= ?1 event ?4))
            (push (- event ?0) digits)
            (when (>= (length digits) w-buffer-resize-max-keys)
              (throw 'done (reverse digits))))))))))

(defun w-buffer-resize-horizontal ()
  "Resize the windows side by side with the current window by a typed ratio."
  (interactive)
  (let ((row (w-buffer-resize--row (selected-window))))
    (if (< (length row) 2)
        (message "Nothing to resize: no windows side by side")
      (let ((digits (w-buffer-resize--read-digits)))
        (if (eq digits :cancel)
            (message "Resize cancelled")
          (let ((ratio (w-buffer-resize--fit digits (length row))))
            (w-buffer-resize--apply row ratio)
            (message "Resized to %s" (mapconcat #'number-to-string ratio ":"))))))))

(provide 'w-buffer-resize)

;;; w-buffer-resize.el ends here
