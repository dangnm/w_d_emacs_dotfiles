;;; w-buffer-resize.el --- Resize side-by-side and stacked windows by a typed ratio -*- lexical-binding: t; -*-

;;; Commentary:
;; `w-buffer-resize-horizontal' (bound to SPC w , h in config.org) resizes the
;; columns that sit side by side with the current window.  A column is either
;; one window or a stack of windows (2, 3, 4 rows); a stack counts as one
;; column and all its windows get the same width.
;;
;; `w-buffer-resize-vertical' (bound to SPC w , v) does the same for rows
;; stacked above and below the current window: a row is one window or a
;; group of side-by-side windows, and all of them get the same height.
;;
;; Type the ratio as digits 1-4, one digit per column (or row), left to right
;; (or top to bottom).  "1 2 1" makes the middle one twice as big as the two
;; outer ones.
;;
;; - Enter applies early.  The third digit applies straight away.
;; - Fewer digits than columns (rows): the missing ones count as 1.  "1 2" on
;;   three columns is 1:2:1.
;; - More digits than columns (rows): the extra digits are dropped.  "1 1 1" on
;;   two columns is 1:1.
;; - Enter with no digits gives equal sizes.
;; - Esc or C-g cancels.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defconst w-buffer-resize-max-keys 3
  "Most digits the ratio prompt takes before it applies on its own.")

(defun w-buffer-resize--slots (window direction)
  "Return the slots that sit next to WINDOW in DIRECTION, in order.
DIRECTION is `horizontal' (columns, left to right) or `vertical' (rows, top to
bottom).  A slot is a window, or a group of windows that share that line.
Return nil when WINDOW is not inside such an arrangement."
  (let* ((horizontal (eq direction 'horizontal))
         (slot window))
    ;; Climb until SLOT sits directly inside a combination in DIRECTION.
    (while (and slot (not (window-combined-p slot horizontal)))
      (setq slot (window-parent slot)))
    (when slot
      (let ((win (window-child (window-parent slot)))
            slots)
        (while win
          (push win slots)
          (setq win (window-next-sibling win)))
        (nreverse slots)))))

(defun w-buffer-resize--size (slot direction)
  "Return the width of SLOT for `horizontal', or its height for `vertical'."
  (if (eq direction 'horizontal)
      (window-total-width slot)
    (window-total-height slot)))

(defun w-buffer-resize--fit (digits count)
  "Return DIGITS adjusted to COUNT entries: pad with 1s, or drop the extras."
  (let ((fitted (seq-take digits count)))
    (append fitted (make-list (- count (length fitted)) 1))))

(defun w-buffer-resize--sizes (ratio total)
  "Split TOTAL into sizes proportional to RATIO.
The last size takes the rounding remainder, so the sizes add up to TOTAL."
  (let* ((sum (apply #'+ ratio))
         (leading (mapcar (lambda (part)
                            (round (* total (/ (float part) sum))))
                          (butlast ratio))))
    (append leading (list (- total (apply #'+ leading))))))

(defun w-buffer-resize--apply (slots ratio direction)
  "Resize SLOTS in DIRECTION so their sizes follow RATIO."
  (let* ((total (apply #'+ (mapcar (lambda (slot)
                                     (w-buffer-resize--size slot direction))
                                   slots)))
         (targets (w-buffer-resize--sizes ratio total)))
    (cl-loop for slot in (butlast slots)
             for target in targets
             do (window-resize slot
                               (- target (w-buffer-resize--size slot direction))
                               (eq direction 'horizontal)))))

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

(defun w-buffer-resize--run (direction)
  "Read a ratio and resize the slots around the selected window in DIRECTION."
  (let ((slots (w-buffer-resize--slots (selected-window) direction)))
    (if (< (length slots) 2)
        (message "Nothing to resize: %s"
                 (if (eq direction 'horizontal)
                     "no windows side by side"
                   "no windows stacked"))
      (let ((digits (w-buffer-resize--read-digits)))
        (if (eq digits :cancel)
            (message "Resize cancelled")
          (let ((ratio (w-buffer-resize--fit digits (length slots))))
            (w-buffer-resize--apply slots ratio direction)
            (message "Resized to %s" (mapconcat #'number-to-string ratio ":"))))))))

(defun w-buffer-resize-horizontal ()
  "Resize the columns side by side with the current window by a typed ratio."
  (interactive)
  (w-buffer-resize--run 'horizontal))

(defun w-buffer-resize-vertical ()
  "Resize the rows stacked with the current window by a typed ratio."
  (interactive)
  (w-buffer-resize--run 'vertical))

(provide 'w-buffer-resize)

;;; w-buffer-resize.el ends here
