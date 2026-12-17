;;; w-buffer-rotate.el --- Turn the window layout 90 degrees, carrying the buffers -*- lexical-binding: t; -*-

;;; Commentary:
;; `w-buffer-rotate-left' (bound to SPC w , r l in config.org) turns the window
;; layout 90 degrees counter-clockwise.  `w-buffer-rotate-right' (SPC w , r r)
;; turns it clockwise.  Each window keeps its buffer, point and scroll position,
;; so the buffers move with the turn.
;;
;; With A on the left and B stacked over C on the right:
;; - left:  B and C side by side on top, A along the bottom.
;; - right: A along the top, C and B side by side along the bottom.
;;
;; Sizes turn with the layout.  A window that took 20% of the width takes 20%
;; of the height after the turn.
;;
;; Side windows (sidebars, popups) stay where they are.  Only the main layout
;; turns.  Selecting a side window and rotating does nothing.  If Emacs cannot
;; give a window its exact size, it keeps the nearest size it can get.

;;; Code:

(require 'cl-lib)

;; A layout is a tree.  A leaf records what its window showed:
;;   (leaf BUFFER POINT START SELECTED)
;; A combination lists its children in order, left to right or top to bottom,
;; with the size each child had along the combination's direction:
;;   (DIRECTION SIZES CHILDREN)
;; DIRECTION is `horizontal' (children side by side) or `vertical' (stacked).

(defun w-buffer-rotate--side-p (window)
  "Return non-nil when WINDOW is a side window."
  (window-parameter window 'window-side))

(defun w-buffer-rotate--size (window direction)
  "Return the width of WINDOW for `horizontal', or its height for `vertical'."
  (if (eq direction 'horizontal)
      (window-total-width window)
    (window-total-height window)))

(defun w-buffer-rotate--within-p (window ancestor)
  "Return non-nil when WINDOW is ANCESTOR or lies inside it."
  (let ((w window))
    (while (and w (not (eq w ancestor)))
      (setq w (window-parent w)))
    (and w t)))

(defun w-buffer-rotate--main-root (window)
  "Return the largest window tree around WINDOW that holds no side window.
Emacs can put a side window inside a combination that also holds the main
layout, so climb only while the parent holds no side window."
  (let ((sides (cl-remove-if-not #'w-buffer-rotate--side-p
                                 (window-list nil 'no-minibuf)))
        (top window))
    (while (let ((parent (window-parent top)))
             (and parent
                  (cl-notany (lambda (side)
                               (w-buffer-rotate--within-p side parent))
                             sides)))
      (setq top (window-parent top)))
    top))

(defun w-buffer-rotate--read (window selected)
  "Return the layout under WINDOW.
The window SELECTED is marked so the rebuilt layout can select it again."
  (cond
   ((window-combination-p window t)
    (w-buffer-rotate--read-combination window 'horizontal selected))
   ((window-combination-p window)
    (w-buffer-rotate--read-combination window 'vertical selected))
   (t (list 'leaf
            (window-buffer window)
            (window-point window)
            (window-start window)
            (eq window selected)))))

(defun w-buffer-rotate--read-combination (window direction selected)
  "Return the layout of the combination WINDOW, which runs in DIRECTION."
  (let (sizes children)
    (let ((child (window-child window)))
      (while child
        (push (w-buffer-rotate--size child direction) sizes)
        (push (w-buffer-rotate--read child selected) children)
        (setq child (window-next-sibling child))))
    (list direction (nreverse sizes) (nreverse children))))

(defun w-buffer-rotate--turn (layout direction)
  "Return LAYOUT turned 90 degrees in DIRECTION, `left' or `right'.
A turn swaps horizontal and vertical combinations.  Each child keeps its
contents and its size, and is turned in the same way.  A clockwise turn
reverses the order of a vertical combination's children, and a
counter-clockwise turn reverses a horizontal one's."
  (pcase layout
    (`(leaf . ,_) layout)
    (`(,dir ,sizes ,children)
     (let* ((turned (mapcar (lambda (child)
                              (w-buffer-rotate--turn child direction))
                            children))
            (new-dir (if (eq dir 'horizontal) 'vertical 'horizontal))
            (reverse-p (eq new-dir (if (eq direction 'right)
                                       'horizontal
                                     'vertical))))
       (if reverse-p
           (list new-dir (reverse sizes) (reverse turned))
         (list new-dir sizes turned))))))

(defun w-buffer-rotate--share (sizes total)
  "Split TOTAL in the proportions of SIZES.
The last part takes the rounding remainder, so the parts add up to TOTAL."
  (let* ((sum (apply #'+ sizes))
         (leading (mapcar (lambda (size)
                            (round (* total (/ (float size) sum))))
                          (butlast sizes))))
    (append leading (list (- total (apply #'+ leading))))))

(defun w-buffer-rotate--split (window direction count)
  "Split WINDOW into COUNT windows along DIRECTION.
Return them in order, left to right or top to bottom."
  (let ((windows (list window)))
    (dotimes (_ (1- count))
      (push (split-window (car windows) nil
                          (if (eq direction 'horizontal) 'right 'below))
            windows))
    (nreverse windows)))

(defun w-buffer-rotate--resize (windows sizes direction)
  "Give WINDOWS, arranged along DIRECTION, the proportions of SIZES."
  (let* ((total (apply #'+ (mapcar (lambda (window)
                                     (w-buffer-rotate--size window direction))
                                   windows)))
         (targets (w-buffer-rotate--share sizes total)))
    (cl-loop for window in (butlast windows)
             for target in targets
             do (ignore-errors
                  (window-resize window
                                 (- target (w-buffer-rotate--size window direction))
                                 (eq direction 'horizontal))))))

(defun w-buffer-rotate--build (layout window)
  "Show LAYOUT in WINDOW, splitting WINDOW as the layout needs.
Return the window that shows the selected leaf, or nil."
  (pcase layout
    (`(leaf ,buffer ,point ,start ,selected)
     (set-window-buffer window buffer)
     (set-window-point window point)
     (set-window-start window start t)
     (and selected window))
    (`(,direction ,sizes ,children)
     (let ((windows (w-buffer-rotate--split window direction (length children)))
           found)
       (w-buffer-rotate--resize windows sizes direction)
       (cl-loop for child in children
                for part in windows
                do (let ((hit (w-buffer-rotate--build child part)))
                     (when hit
                       (setq found hit))))
       found))))

(defun w-buffer-rotate--run (direction)
  "Turn the main layout around the selected window in DIRECTION.
The selected window keeps its buffer and stays selected.  If anything fails
part way, the window configuration from before the turn is restored."
  (let* ((selected (selected-window))
         (top (w-buffer-rotate--main-root selected)))
    (cond
     ((w-buffer-rotate--side-p selected)
      (message "Rotate cancelled: select a window in the main layout"))
     ((not (or (window-combination-p top) (window-combination-p top t)))
      (message "Nothing to rotate: only one window"))
     (t
      (let ((saved (current-window-configuration))
            (inside (cl-remove-if-not (lambda (window)
                                        (w-buffer-rotate--within-p window top))
                                      (window-list nil 'no-minibuf))))
        (condition-case err
            (let ((layout (w-buffer-rotate--turn
                           (w-buffer-rotate--read top selected) direction)))
              ;; Keep only SELECTED in the main layout.  It then fills the whole
              ;; region, and the turned layout is built inside it.
              (dolist (window inside)
                (unless (eq window selected)
                  (delete-window window)))
              (select-window (w-buffer-rotate--build layout selected))
              (message "Rotated %s" direction))
          (error
           (set-window-configuration saved)
           (message "Rotate cancelled: %s" (error-message-string err)))))))))

(defun w-buffer-rotate-left ()
  "Turn the window layout 90 degrees counter-clockwise, carrying the buffers along."
  (interactive)
  (w-buffer-rotate--run 'left))

(defun w-buffer-rotate-right ()
  "Turn the window layout 90 degrees clockwise, carrying the buffers along."
  (interactive)
  (w-buffer-rotate--run 'right))

(provide 'w-buffer-rotate)

;;; w-buffer-rotate.el ends here
