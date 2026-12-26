;;; w-touch-resize-test.el --- ERT tests for w-touch-resize -*- lexical-binding: t; -*-

;; Run from the repo root:
;;   emacs -Q --batch -L packages/w_touch_resize \
;;     -l packages/w_touch_resize/w-touch-resize-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'w-touch-resize)

(defmacro w-touch-resize-test--with-tolerance (pixels &rest body)
  "Run BODY with the border tolerance fixed at PIXELS."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'w-touch-resize--tolerance) (lambda () ,pixels)))
     ,@body))

(defun w-touch-resize-test--posn (window x y)
  "Return a touch position on WINDOW at window-relative X and Y.
It has the shape of the positions touch-screen.el builds."
  (list window 'text-area (cons x y) 0))

;;; Tolerance

(ert-deftest w-touch-resize-test-tolerance-uses-the-display-width ()
  (cl-letf (((symbol-function 'display-mm-width) (lambda (&rest _) 100))
            ((symbol-function 'frame-pixel-width) (lambda (&rest _) 1000)))
    (should (= 40.0 (w-touch-resize--tolerance)))))

(ert-deftest w-touch-resize-test-tolerance-falls-back-to-the-char-height ()
  (cl-letf (((symbol-function 'display-mm-width) (lambda (&rest _) nil)))
    (should (= (float (frame-char-height)) (w-touch-resize--tolerance)))))

(ert-deftest w-touch-resize-test-tolerance-reads-a-width-in-hundredths-of-a-millimetre ()
  "A tablet 2256 px wide at about 200 dpi: 28541 is its width in hundredths of a mm."
  (cl-letf (((symbol-function 'display-mm-width) (lambda (&rest _) 28541))
            ((symbol-function 'frame-pixel-width) (lambda (&rest _) 2256)))
    (should (< (abs (- 31.6 (w-touch-resize--tolerance))) 0.2))))

(ert-deftest w-touch-resize-test-tolerance-reads-a-width-in-millimetres ()
  "The same tablet, with its width reported in millimetres: 285 mm."
  (cl-letf (((symbol-function 'display-mm-width) (lambda (&rest _) 285))
            ((symbol-function 'frame-pixel-width) (lambda (&rest _) 2256)))
    (should (< (abs (- 31.6 (w-touch-resize--tolerance))) 0.2))))

;;; Finding the border

(ert-deftest w-touch-resize-test-finds-a-horizontal-border ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((upper (selected-window))
           (_lower (split-window upper nil 'below))
           (edges (window-pixel-edges upper))
           (edge (nth 3 edges))
           (x (1+ (nth 0 edges))))
      (should (equal (w-touch-resize--border-at x edge 1) (cons 'horizontal upper)))
      (should-not (w-touch-resize--border-at x (+ edge 5) 1))
      (should-not (w-touch-resize--border-at x (- edge 5) 1)))))

(ert-deftest w-touch-resize-test-finds-a-vertical-border ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((left (selected-window))
           (_right (split-window left nil 'right))
           (edges (window-pixel-edges left))
           (edge (nth 2 edges))
           (y (1+ (nth 1 edges))))
      (should (equal (w-touch-resize--border-at edge y 1) (cons 'vertical left)))
      (should-not (w-touch-resize--border-at (+ edge 5) y 1)))))

(ert-deftest w-touch-resize-test-a-window-edge-on-the-frame-is-not-a-border ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((only (selected-window))
           (edges (window-pixel-edges only)))
      (should-not (w-touch-resize--border-at 1 (nth 3 edges) 3))
      (should-not (w-touch-resize--border-at (nth 2 edges) 1 3)))))

;;; Moving the border

(ert-deftest w-touch-resize-test-move-changes-the-two-heights-by-the-same-amount ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((upper (selected-window))
           (lower (split-window upper nil 'below))
           (upper-before (window-pixel-height upper))
           (lower-before (window-pixel-height lower)))
      (w-touch-resize--move upper nil 3)
      (should (= (+ upper-before 3) (window-pixel-height upper)))
      (should (= (- lower-before 3) (window-pixel-height lower))))))

(ert-deftest w-touch-resize-test-move-past-the-minimum-does-not-signal ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((upper (selected-window))
           (_lower (split-window upper nil 'below))
           (total (+ (window-pixel-height upper)
                     (window-pixel-height (next-window upper 'no-minibuf)))))
      (should-not (condition-case err
                      (progn (w-touch-resize--move upper nil -100000) nil)
                    (error err)))
      (should (= total (+ (window-pixel-height upper)
                          (window-pixel-height (next-window upper 'no-minibuf))))))))

(ert-deftest w-touch-resize-test-follow-moves-the-border-by-the-finger-movement ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((upper (selected-window))
           (_lower (split-window upper nil 'below))
           (before (window-pixel-height upper))
           (top (nth 1 (window-inside-pixel-edges upper)))
           ;; The finger was at frame y 5, and is now at frame y 9. Window-relative
           ;; positions are offset by the window's inside top edge.
           (w-touch-resize--state (list 7 'horizontal upper 0 5)))
      (w-touch-resize--follow (w-touch-resize-test--posn upper 0 (- 9 top)))
      (should (= (+ before 4) (window-pixel-height upper)))
      (should (= 9 (nth 4 w-touch-resize--state))))))

;;; Hold timing and the hold itself

(ert-deftest w-touch-resize-test-a-touch-near-a-border-gets-the-longer-hold ()
  (w-touch-resize-test--with-tolerance 2.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (edge (nth 3 (window-pixel-edges upper)))
             (seen nil)
             (touch-screen-current-tool
              (list 1 upper nil nil (w-touch-resize-test--posn upper 5 edge))))
        (w-touch-resize--around-timeout (lambda (_arg) (setq seen touch-screen-delay)) nil)
        (should (= seen w-touch-resize-hold-seconds))))))

(ert-deftest w-touch-resize-test-a-touch-away-from-a-border-keeps-the-normal-hold ()
  (w-touch-resize-test--with-tolerance 2.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (seen nil)
             (touch-screen-current-tool
              (list 1 upper nil nil (w-touch-resize-test--posn upper 5 2))))
        (w-touch-resize--around-timeout (lambda (_arg) (setq seen touch-screen-delay)) nil)
        (should (= seen touch-screen-delay))
        (should (= seen 0.7))))))

(ert-deftest w-touch-resize-test-a-timer-firing-keeps-the-delay-unchanged ()
  (w-touch-resize-test--with-tolerance 2.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (edge (nth 3 (window-pixel-edges upper)))
             (seen nil)
             (touch-screen-current-tool
              (list 1 upper nil nil (w-touch-resize-test--posn upper 5 edge))))
        (w-touch-resize--around-timeout (lambda (_arg) (setq seen touch-screen-delay)) t)
        (should (= seen touch-screen-delay))))))

(ert-deftest w-touch-resize-test-a-hold-near-a-border-starts-resize-and-skips-word-select ()
  (w-touch-resize-test--with-tolerance 2.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (edge (nth 3 (window-pixel-edges upper)))
             (posn (w-touch-resize-test--posn upper 5 edge))
             (called nil)
             (w-touch-resize--state nil)
             (touch-screen-current-tool (list 9 upper nil nil posn)))
        (w-touch-resize--around-hold (lambda (_event) (setq called t))
                                     (list 'touchscreen-hold posn))
        (should-not called)
        (should (= 9 (nth 0 w-touch-resize--state)))
        (should (eq 'horizontal (nth 1 w-touch-resize--state)))
        (should (eq upper (nth 2 w-touch-resize--state)))
        (w-touch-resize--stop)))))

(ert-deftest w-touch-resize-test-a-hold-away-from-a-border-runs-word-select ()
  (w-touch-resize-test--with-tolerance 2.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (posn (w-touch-resize-test--posn upper 5 2))
             (called nil)
             (w-touch-resize--state nil)
             (touch-screen-current-tool (list 9 upper nil nil posn)))
        (w-touch-resize--around-hold (lambda (_event) (setq called t))
                                     (list 'touchscreen-hold posn))
        (should called)
        (should-not w-touch-resize--state)))))

;;; Ending resize mode

(ert-deftest w-touch-resize-test-lifting-the-resizing-finger-ends-resize-mode ()
  (let ((w-touch-resize--state (list 7 'horizontal (selected-window) 0 0)))
    ;; Another finger lifts: resize mode stays.
    (w-touch-resize--around-handle-touch (lambda (&rest _) nil)
                                         (list 'touchscreen-end (cons 8 nil))
                                         nil)
    (should w-touch-resize--state)
    ;; The resizing finger lifts: resize mode ends.
    (w-touch-resize--around-handle-touch (lambda (&rest _) nil)
                                         (list 'touchscreen-end (cons 7 nil))
                                         nil)
    (should-not w-touch-resize--state)))

(ert-deftest w-touch-resize-test-advice-is-installed-on-touch-screen ()
  (should (advice-member-p #'w-touch-resize--around-timeout 'touch-screen-handle-timeout))
  (should (advice-member-p #'w-touch-resize--around-hold 'touch-screen-hold))
  (should (advice-member-p #'w-touch-resize--around-drag 'touch-screen-drag))
  (should (advice-member-p #'w-touch-resize--around-handle-touch 'touch-screen-handle-touch))
  (should (advice-member-p #'w-touch-resize--around-translate-touch 'touch-screen-translate-touch)))

(ert-deftest w-touch-resize-test-reading-a-touch-turns-keystroke-echo-off ()
  "Touch events read during a hold must not be echoed in the echo area."
  (let ((echo-keystrokes 1)
        (seen nil))
    (w-touch-resize--around-translate-touch
     (lambda (&rest _) (setq seen echo-keystrokes))
     'prompt)
    (should (= seen 0))
    (should (= echo-keystrokes 1))))

(ert-deftest w-touch-resize-test-the-default-hold-is-two-seconds ()
  (should (= w-touch-resize-hold-seconds 2.0)))

;;; Touches that begin near a border

(ert-deftest w-touch-resize-test-a-touch-that-would-start-a-mouse-drag-arms-the-hold ()
  "On a divider or mode line, Emacs's own mouse drag would start at once.
Here the mouse event is dropped and the hold is armed instead."
  (w-touch-resize-test--with-tolerance 2.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (edge (nth 3 (window-pixel-edges upper)))
             (posn (w-touch-resize-test--posn upper 5 edge))
             (w-touch-resize--pending nil)
             (w-touch-resize--state nil)
             (touch-screen-current-timer nil)
             (touch-screen-current-tool nil)
             (thrown
              (catch 'input-event
                (w-touch-resize--around-handle-touch
                 (lambda (_event _prefix _interactive)
                   ;; What touch-screen.el does for a divider: a mouse drag at once.
                   (setq touch-screen-current-tool
                         (list 4 upper nil 'mouse-drag posn))
                   (throw 'input-event (list 'down-mouse-1 posn)))
                 (list 'touchscreen-begin (cons 4 posn))
                 nil)
                nil)))
        (unwind-protect
            (progn
              (should-not thrown)
              (should (timerp touch-screen-current-timer))
              (should-not (nth 3 touch-screen-current-tool))
              (should (equal (car w-touch-resize--pending) 4)))
          (when touch-screen-current-timer
            (cancel-timer touch-screen-current-timer)))))))

(ert-deftest w-touch-resize-test-a-small-drift-does-not-cancel-the-pending-hold ()
  (w-touch-resize-test--with-tolerance 4.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (edge (nth 3 (window-pixel-edges upper)))
             (start (w-touch-resize-test--posn upper 5 edge))
             (drifted (w-touch-resize-test--posn upper 8 (+ edge 2)))
             (w-touch-resize--pending (cons 4 (touch-screen-relative-xy start 'frame)))
             (touch-screen-current-tool (list 4 upper nil nil start))
             (called nil))
        (w-touch-resize--around-handle-touch
         (lambda (&rest _) (setq called t))
         (list 'touchscreen-update (list (cons 4 drifted)))
         nil)
        (should-not called)
        (should (equal (car w-touch-resize--pending) 4))))))

(ert-deftest w-touch-resize-test-a-move-beyond-the-tolerance-goes-on-and-clears-the-pending-hold ()
  (w-touch-resize-test--with-tolerance 4.0
    (save-window-excursion
      (delete-other-windows)
      (let* ((upper (selected-window))
             (_lower (split-window upper nil 'below))
             (edge (nth 3 (window-pixel-edges upper)))
             (start (w-touch-resize-test--posn upper 5 edge))
             (moved (w-touch-resize-test--posn upper 30 edge))
             (w-touch-resize--pending (cons 4 (touch-screen-relative-xy start 'frame)))
             (touch-screen-current-tool (list 4 upper nil nil start))
             (called nil))
        (w-touch-resize--around-handle-touch
         (lambda (&rest _) (setq called t))
         (list 'touchscreen-update (list (cons 4 moved)))
         nil)
        (should called)
        (should-not w-touch-resize--pending)))))

(ert-deftest w-touch-resize-test-lifting-the-pending-touch-clears-it ()
  (let ((w-touch-resize--pending (cons 4 (cons 1 1)))
        (w-touch-resize--state nil))
    (w-touch-resize--around-handle-touch (lambda (&rest _) nil)
                                         (list 'touchscreen-end (cons 4 nil))
                                         nil)
    (should-not w-touch-resize--pending)))

;;; w-touch-resize-test.el ends here
