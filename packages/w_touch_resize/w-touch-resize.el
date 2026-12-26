;;; w-touch-resize.el --- Resize windows by holding a finger on the border between them -*- lexical-binding: t; -*-

;;; Commentary:
;; On a touch screen, hold a finger still near the border between two windows
;; for `w-touch-resize-hold-seconds' (2 seconds).  Resize mode starts, the
;; border then follows the finger as it moves, and lifting the finger ends it.
;;
;; "Near" means within `w-touch-resize-border-mm' (about 4 mm) of the border,
;; for a border between windows one above the other or side by side.  Anywhere
;; else, and for holds shorter than 2 seconds, touch works as before: moving
;; scrolls, and a long press selects a word after `touch-screen-delay'.
;;
;; How it fits into touch-screen.el (Emacs 31):
;; - `touch-screen-handle-timeout' arms the long-press timer when a touch
;;   begins.  Around it, a touch near a border binds `touch-screen-delay' to
;;   the longer hold.
;; - `touch-screen-hold' runs when that timer fires.  Around it, a hold near a
;;   border starts resize mode and does not select a word.
;; - `touch-screen-drag' runs for each move after a hold.  Around it, in
;;   resize mode the border moves by the finger's movement.
;; - `touch-screen-handle-touch' handles every touch event.  Around it, a touch
;;   that begins near a border arms the hold timer even on a divider, where
;;   touch-screen.el would start Emacs's own mouse drag at once instead.  Small
;;   moves within the border tolerance do not cancel that timer, and the lift of
;;   the resizing finger ends resize mode.
;; Without that, touch-screen.el turns a move of more than about 10 pixels into
;; a scroll before the hold fires, so a resting finger that drifts loses it.

;;; Code:

(require 'pcase)
(require 'touch-screen)

(defgroup w-touch-resize nil
  "Resize windows by holding a finger on the border between them."
  :group 'touch-screen)

(defcustom w-touch-resize-hold-seconds 2.0
  "Seconds a finger must stay still near a border before resize mode starts."
  :type 'number
  :group 'w-touch-resize)

(defcustom w-touch-resize-border-mm 4.0
  "How far from a border, in millimetres, a touch may land and still count.
When the display does not report its width, the frame's character height is
used instead."
  :type 'number
  :group 'w-touch-resize)

(defvar w-touch-resize--state nil
  "The resize in progress, or nil.
A list (TOUCH-ID AXIS WINDOW LAST-X LAST-Y).  AXIS is `horizontal' for a border
between windows one above the other, and `vertical' for windows side by side.
WINDOW is the upper or left window of the pair.  LAST-X and LAST-Y are the
finger's last position, in frame pixels.")

(defvar w-touch-resize--pending nil
  "The touch that may still become a border hold, or nil.
A cons (TOUCH-ID . START-XY), START-XY being the finger's first position in
frame pixels.  It is set for a touch that began near a border, and cleared once
that touch holds, scrolls or lifts.")

(defun w-touch-resize--display-mm-width ()
  "Return the display width in millimetres, or nil if it is not known.
The Android runtime may report hundredths of a millimetre, which implies a
density of about 2 dpi.  Such a value is scaled down to millimetres."
  (let ((mm (display-mm-width)))
    (when (and mm (> mm 0))
      (if (< (/ (* (float (frame-pixel-width)) 25.4) mm) 50.0)
          (/ (float mm) 100.0)
        (float mm)))))

(defun w-touch-resize--tolerance ()
  "Return how far from a border a touch may land, in frame pixels."
  (let ((mm (w-touch-resize--display-mm-width)))
    (if mm
        (* w-touch-resize-border-mm (/ (float (frame-pixel-width)) mm))
      (float (frame-char-height)))))

(defun w-touch-resize--border-at (x y tolerance &optional frame)
  "Return (AXIS . WINDOW) for the border nearest to frame pixel (X, Y), or nil.
A border is an edge that a neighbouring window shares, and only borders
within TOLERANCE pixels count.  WINDOW is the window above or to the left of
the border.  The windows searched are those of FRAME, by default the selected
frame."
  (let (best best-distance)
    (dolist (window (window-list frame 'no-minibuf))
      (pcase-let ((`(,left ,top ,right ,bottom) (window-pixel-edges window)))
        (when (and (<= left x) (< x right)
                   (window-in-direction 'below window))
          (let ((distance (abs (- y bottom))))
            (when (and (<= distance tolerance)
                       (or (null best-distance) (< distance best-distance)))
              (setq best (cons 'horizontal window)
                    best-distance distance))))
        (when (and (<= top y) (< y bottom)
                   (window-in-direction 'right window))
          (let ((distance (abs (- x right))))
            (when (and (<= distance tolerance)
                       (or (null best-distance) (< distance best-distance)))
              (setq best (cons 'vertical window)
                    best-distance distance))))))
    best))

(defun w-touch-resize--border-for-posn (posn)
  "Return the border near POSN, a touch position, as (AXIS . WINDOW), or nil."
  (when (windowp (posn-window posn))
    (let ((xy (touch-screen-relative-xy posn 'frame)))
      (w-touch-resize--border-at (car xy) (cdr xy)
                                 (w-touch-resize--tolerance)
                                 (window-frame (posn-window posn))))))

(defun w-touch-resize--around-timeout (orig arg)
  "Around `touch-screen-handle-timeout': a touch near a border holds longer.
ARG is nil when the timer is armed at the start of a touch, and t when it
fires.  ORIG is called with ARG."
  (let ((touch-screen-delay
         (if (and (not arg)
                  touch-screen-current-tool
                  (w-touch-resize--border-for-posn
                   (nth 4 touch-screen-current-tool)))
             w-touch-resize-hold-seconds
           touch-screen-delay)))
    (funcall orig arg)))

(defun w-touch-resize--around-hold (orig event)
  "Around `touch-screen-hold'.  A hold near a border starts resize mode.
EVENT is (touchscreen-hold POSN).  Any other hold runs ORIG as before."
  (let* ((posn (cadr event))
         (border (and (not w-touch-resize--state)
                      (w-touch-resize--border-for-posn posn))))
    (if border
        (w-touch-resize--start (car touch-screen-current-tool) border posn)
      (funcall orig event))))

(defun w-touch-resize--start (touch-id border posn)
  "Enter resize mode for the touch TOUCH-ID at POSN, on BORDER."
  (let ((xy (touch-screen-relative-xy posn 'frame)))
    (setq w-touch-resize--pending nil
          w-touch-resize--state
          (list touch-id (car border) (cdr border) (car xy) (cdr xy)))
    (message "Resize: drag the border, then lift the finger")))

(defun w-touch-resize--around-drag (orig event)
  "Around `touch-screen-drag'.  In resize mode, the border follows the finger.
EVENT is (touchscreen-drag POSN).  Outside resize mode, ORIG gets EVENT."
  (if w-touch-resize--state
      (w-touch-resize--follow (cadr event))
    (funcall orig event)))

(defun w-touch-resize--follow (posn)
  "Move the border by the finger's movement since its last position.
POSN is the finger's new position."
  (let ((state w-touch-resize--state))
    (if (not (window-live-p (nth 2 state)))
        (w-touch-resize--stop)
      (let* ((xy (touch-screen-relative-xy posn 'frame))
             (dx (- (car xy) (nth 3 state)))
             (dy (- (cdr xy) (nth 4 state))))
        (if (eq (nth 1 state) 'horizontal)
            (w-touch-resize--move (nth 2 state) nil dy)
          (w-touch-resize--move (nth 2 state) t dx))
        (setf (nth 3 state) (car xy)
              (nth 4 state) (cdr xy))))))

(defun w-touch-resize--move (window horizontal delta)
  "Move the border on WINDOW's trailing edge by DELTA pixels.
A positive DELTA moves the border down or right.  HORIZONTAL is non-nil for a
vertical border, where the width changes.  A window that cannot take the change
is left as it is."
  (unless (zerop delta)
    (let ((window-resize-pixelwise t))
      (ignore-errors (window-resize window delta horizontal nil t)))))

(defun w-touch-resize--stop ()
  "Leave resize mode."
  (when w-touch-resize--state
    (setq w-touch-resize--state nil)
    (message nil)))

(defun w-touch-resize--near-border-begin (orig event prefix interactive)
  "Run ORIG for touch EVENT, which begins near a border, so the hold timer runs.
On a divider, touch-screen.el hands the touch straight to Emacs's own mouse
drag and arms no timer.  That mouse event is dropped here, and the long-press
timer is armed instead, so that a hold can resize the border.
PREFIX and INTERACTIVE are passed to ORIG when the touch is not held here."
  (let ((thrown (catch 'input-event
                  (funcall orig event prefix interactive)
                  nil)))
    (cond
     ((eq (car-safe thrown) 'down-mouse-1)
      (when touch-screen-current-tool
        (setcar (nthcdr 3 touch-screen-current-tool) nil)
        (touch-screen-handle-timeout nil)))
     (thrown (throw 'input-event thrown)))
    (setq w-touch-resize--pending
          (cons (caadr event)
                (touch-screen-relative-xy (cdadr event) 'frame)))))

(defun w-touch-resize--drift-ignored-p (event)
  "Return non-nil if update EVENT only moves the pending touch within tolerance.
Such an update is dropped, so that it does not cancel the long-press timer.  A
move beyond the tolerance clears the pending touch, and the update goes on."
  (let ((touchpoint (and (= (length (cadr event)) 1) (car (cadr event))))
        (pending w-touch-resize--pending))
    (when (and touchpoint pending
               (eql (car touchpoint) (car pending))
               touch-screen-current-tool
               (null (nth 3 touch-screen-current-tool)))
      (let ((xy (touch-screen-relative-xy (cdr touchpoint) 'frame))
            (start (cdr pending))
            (tolerance (w-touch-resize--tolerance)))
        (if (and (<= (abs (- (car xy) (car start))) tolerance)
                 (<= (abs (- (cdr xy) (cdr start))) tolerance))
            t
          (setq w-touch-resize--pending nil)
          nil)))))

(defun w-touch-resize--around-handle-touch (orig event prefix
                                                 &optional interactive)
  "Around `touch-screen-handle-touch'.
A touch that begins near a border arms the hold timer, and small moves do not
cancel it.  Lifting the resizing finger ends resize mode.  EVENT is the touch
event.  PREFIX and INTERACTIVE are passed to ORIG."
  (let ((kind (car-safe event)))
    (when (and (eq kind 'touchscreen-end)
               w-touch-resize--pending
               (eql (caadr event) (car w-touch-resize--pending)))
      (setq w-touch-resize--pending nil))
    (cond
     ((and w-touch-resize--state
           (eq kind 'touchscreen-end)
           (eql (caadr event) (nth 0 w-touch-resize--state)))
      (unwind-protect
          (funcall orig event prefix interactive)
        (w-touch-resize--stop)))
     ((and (eq kind 'touchscreen-begin)
           (null touch-screen-current-tool)
           (w-touch-resize--border-for-posn (cdadr event)))
      (w-touch-resize--near-border-begin orig event prefix interactive))
     ((and (eq kind 'touchscreen-update)
           w-touch-resize--pending
           (w-touch-resize--drift-ignored-p event))
      nil)
     (t (funcall orig event prefix interactive)))))

(defun w-touch-resize--around-translate-touch (orig &rest args)
  "Around `touch-screen-translate-touch', which reads the rest of a touch.
Emacs echoes the events it reads in the echo area once a read lasts longer
than `echo-keystrokes'.  A hold lasting that long would echo every touch
event, so echoing is off while a touch is read.  ARGS are passed to ORIG."
  (let ((echo-keystrokes 0))
    (apply orig args)))

(advice-add 'touch-screen-translate-touch :around
            #'w-touch-resize--around-translate-touch)
(advice-add 'touch-screen-handle-timeout :around
            #'w-touch-resize--around-timeout)
(advice-add 'touch-screen-hold :around #'w-touch-resize--around-hold)
(advice-add 'touch-screen-drag :around #'w-touch-resize--around-drag)
(advice-add 'touch-screen-handle-touch :around
            #'w-touch-resize--around-handle-touch)

(provide 'w-touch-resize)

;;; w-touch-resize.el ends here
