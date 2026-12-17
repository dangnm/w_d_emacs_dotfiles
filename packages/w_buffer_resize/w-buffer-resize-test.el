;;; w-buffer-resize-test.el --- ERT tests for w-buffer-resize -*- lexical-binding: t; -*-

;; Run from the repo root:
;;   emacs -Q --batch -L packages/w_buffer_resize \
;;     -l packages/w_buffer_resize/w-buffer-resize-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'w-buffer-resize)

;;; Fitting digits to the slot count

(ert-deftest w-buffer-resize-test-fit-pads-with-ones ()
  (should (equal (w-buffer-resize--fit '(1 1) 3) '(1 1 1)))
  (should (equal (w-buffer-resize--fit '(1 2) 3) '(1 2 1)))
  (should (equal (w-buffer-resize--fit nil 3) '(1 1 1))))

(ert-deftest w-buffer-resize-test-fit-drops-extra-digits ()
  (should (equal (w-buffer-resize--fit '(1 1 1) 2) '(1 1)))
  (should (equal (w-buffer-resize--fit '(4 1 3) 2) '(4 1))))

(ert-deftest w-buffer-resize-test-fit-keeps-matching-digits ()
  (should (equal (w-buffer-resize--fit '(1 3) 2) '(1 3)))
  (should (equal (w-buffer-resize--fit '(1 2 1) 3) '(1 2 1))))

;;; Size maths

(ert-deftest w-buffer-resize-test-sizes-are-proportional ()
  (should (equal (w-buffer-resize--sizes '(1 1) 80) '(40 40)))
  (should (equal (w-buffer-resize--sizes '(1 3) 80) '(20 60)))
  (should (equal (w-buffer-resize--sizes '(1 2 1) 100) '(25 50 25)))
  (should (equal (w-buffer-resize--sizes '(4 1) 100) '(80 20))))

(ert-deftest w-buffer-resize-test-sizes-add-up-to-total ()
  (dolist (case '(((1 1 1) . 100) ((2 1 1) . 81) ((1 4 3) . 97)))
    (should (= (cdr case)
               (apply #'+ (w-buffer-resize--sizes (car case) (cdr case)))))))

;;; Reading the typed ratio

(defun w-buffer-resize-test--read (events)
  "Run the ratio reader on EVENTS and return what it returns."
  (let ((unread-command-events events))
    (w-buffer-resize--read-digits)))

(ert-deftest w-buffer-resize-test-enter-applies-early ()
  (should (equal (w-buffer-resize-test--read (list ?1 ?2 ?\r)) '(1 2))))

(ert-deftest w-buffer-resize-test-third-digit-applies-without-enter ()
  (let ((unread-command-events (list ?1 ?1 ?1 ?\r)))
    (should (equal (w-buffer-resize--read-digits) '(1 1 1)))
    ;; The reader stopped at the third digit, so the Enter is still unread.
    (should (equal unread-command-events (list ?\r)))))

(ert-deftest w-buffer-resize-test-ignores-digits-outside-1-to-4 ()
  (should (equal (w-buffer-resize-test--read (list ?1 ?5 ?0 ?2 ?\r)) '(1 2))))

(ert-deftest w-buffer-resize-test-enter-alone-gives-equal-sizes ()
  (should (null (w-buffer-resize-test--read (list ?\r)))))

(ert-deftest w-buffer-resize-test-escape-and-quit-cancel ()
  (should (eq (w-buffer-resize-test--read (list ?1 ?\e)) :cancel))
  (should (eq (w-buffer-resize-test--read (list ?1 ?\C-g)) :cancel)))

;;; Real windows (batch Emacs has one frame, so these run on a real window tree)

(defun w-buffer-resize-test--make-row (count)
  "Replace the frame's windows with one row of COUNT side-by-side windows."
  (delete-other-windows)
  (dotimes (_ (1- count))
    (split-window-right)))

(defun w-buffer-resize-test--stack-below (count)
  "Stack COUNT windows under the selected window and return them, top to bottom.
Batch frames are short, so rebalance before each split and allow short windows
while building the stack."
  (let ((window-min-height 2))
    (dotimes (_ (1- count))
      (balance-windows)
      (split-window-below)))
  (cl-loop with win = (selected-window)
           repeat count
           collect win
           do (setq win (window-next-sibling win))))

(defun w-buffer-resize-test--make-stack (count)
  "Replace the frame's windows with one column of COUNT stacked windows."
  (delete-other-windows)
  (w-buffer-resize-test--stack-below count))

(defun w-buffer-resize-test--make-column-row (stacked)
  "Make a left column of STACKED windows next to one window on the right.
Return the column's windows, top to bottom."
  (delete-other-windows)
  (split-window-right)
  (w-buffer-resize-test--stack-below stacked))

(defun w-buffer-resize-test--make-pair-over-one ()
  "Make a top row of two side-by-side windows over one bottom window.
Return the list (TOP-LEFT TOP-RIGHT BOTTOM)."
  (delete-other-windows)
  (split-window-below)
  (split-window-right)
  (let* ((top-left (selected-window))
         (top-right (window-next-sibling top-left))
         (bottom (window-next-sibling (window-parent top-left))))
    (list top-left top-right bottom)))

;;; Horizontal: columns side by side

(ert-deftest w-buffer-resize-test-row-lists-side-by-side-windows ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 3)
    (should (= 3 (length (w-buffer-resize--slots (selected-window) 'horizontal))))))

(ert-deftest w-buffer-resize-test-row-ignores-stacked-windows ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-below)
    (should-not (w-buffer-resize--slots (selected-window) 'horizontal))))

(ert-deftest w-buffer-resize-test-apply-sets-widths-from-ratio ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 3)
    (let* ((row (w-buffer-resize--slots (selected-window) 'horizontal))
           (total (window-total-width (frame-root-window))))
      (w-buffer-resize--apply row '(1 2 1) 'horizontal)
      (should (equal (mapcar #'window-total-width row)
                     (w-buffer-resize--sizes '(1 2 1) total))))))

(ert-deftest w-buffer-resize-test-command-applies-typed-ratio ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 2)
    (let ((total (window-total-width (frame-root-window)))
          (unread-command-events (list ?1 ?3 ?\r)))
      (w-buffer-resize-horizontal)
      (should (equal (mapcar #'window-total-width
                             (w-buffer-resize--slots (selected-window) 'horizontal))
                     (w-buffer-resize--sizes '(1 3) total))))))

(ert-deftest w-buffer-resize-test-command-does-nothing-without-neighbour ()
  (save-window-excursion
    (delete-other-windows)
    (let ((unread-command-events (list ?1)))
      (w-buffer-resize-horizontal)
      ;; No keys were read, because there was nothing to resize.
      (should (equal unread-command-events (list ?1))))))

(ert-deftest w-buffer-resize-test-stacked-column-counts-as-one-column ()
  (save-window-excursion
    (dolist (stacked '(2 3 4))
      (let ((column (w-buffer-resize-test--make-column-row stacked)))
        (should (= stacked (length column)))
        (dolist (win column)
          (should (= 2 (length (w-buffer-resize--slots win 'horizontal)))))))))

(ert-deftest w-buffer-resize-test-apply-widens-whole-stacked-column ()
  (save-window-excursion
    (dolist (stacked '(2 3 4))
      (let* ((column (w-buffer-resize-test--make-column-row stacked))
             (row (w-buffer-resize--slots (car column) 'horizontal))
             (total (window-total-width (frame-root-window)))
             (expected (w-buffer-resize--sizes '(1 3) total)))
        (w-buffer-resize--apply row '(1 3) 'horizontal)
        (dolist (win column)
          (should (= (car expected) (window-total-width win))))
        (should (= (cadr expected) (window-total-width (car (last row)))))))))

(ert-deftest w-buffer-resize-test-command-works-from-lower-row-of-column ()
  (save-window-excursion
    (let* ((column (w-buffer-resize-test--make-column-row 2))
           (total (window-total-width (frame-root-window)))
           (expected (w-buffer-resize--sizes '(1 3) total)))
      (select-window (cadr column))
      (let ((unread-command-events (list ?1 ?3 ?\r)))
        (w-buffer-resize-horizontal))
      (dolist (win column)
        (should (= (car expected) (window-total-width win)))))))

;;; Vertical: rows stacked above and below

(ert-deftest w-buffer-resize-test-stack-lists-stacked-windows ()
  (save-window-excursion
    (let ((stack (w-buffer-resize-test--make-stack 3)))
      (should (= 3 (length (w-buffer-resize--slots (cadr stack) 'vertical)))))))

(ert-deftest w-buffer-resize-test-vertical-ignores-side-by-side-windows ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 3)
    (should-not (w-buffer-resize--slots (selected-window) 'vertical))))

(ert-deftest w-buffer-resize-test-side-by-side-pair-counts-as-one-row ()
  (save-window-excursion
    (cl-destructuring-bind (top-left top-right bottom)
        (w-buffer-resize-test--make-pair-over-one)
      (should (= 2 (length (w-buffer-resize--slots top-left 'vertical))))
      (should (= 2 (length (w-buffer-resize--slots top-right 'vertical))))
      (should (= 2 (length (w-buffer-resize--slots bottom 'vertical))))
      ;; The bottom window has no side-by-side neighbour.
      (should-not (w-buffer-resize--slots bottom 'horizontal)))))

(ert-deftest w-buffer-resize-test-apply-sets-heights-from-ratio ()
  (save-window-excursion
    (let* ((stack (w-buffer-resize-test--make-stack 3))
           (slots (w-buffer-resize--slots (car stack) 'vertical))
           (total (window-total-height (frame-root-window))))
      (w-buffer-resize--apply slots '(1 2 1) 'vertical)
      (should (equal (mapcar #'window-total-height slots)
                     (w-buffer-resize--sizes '(1 2 1) total))))))

(ert-deftest w-buffer-resize-test-apply-equal-heights-for-four-stacked ()
  (save-window-excursion
    (let* ((stack (w-buffer-resize-test--make-stack 4))
           (slots (w-buffer-resize--slots (car stack) 'vertical))
           (total (window-total-height (frame-root-window))))
      (w-buffer-resize--apply slots '(1 1 1 1) 'vertical)
      (should (equal (mapcar #'window-total-height slots)
                     (w-buffer-resize--sizes '(1 1 1 1) total))))))

(ert-deftest w-buffer-resize-test-apply-heightens-whole-side-by-side-row ()
  (save-window-excursion
    (cl-destructuring-bind (top-left top-right bottom)
        (w-buffer-resize-test--make-pair-over-one)
      (let* ((slots (w-buffer-resize--slots top-left 'vertical))
             (total (window-total-height (frame-root-window)))
             (expected (w-buffer-resize--sizes '(1 3) total)))
        (w-buffer-resize--apply slots '(1 3) 'vertical)
        (should (= (car expected) (window-total-height top-left)))
        (should (= (car expected) (window-total-height top-right)))
        (should (= (cadr expected) (window-total-height bottom)))))))

(ert-deftest w-buffer-resize-test-vertical-command-applies-typed-ratio ()
  (save-window-excursion
    (let* ((stack (w-buffer-resize-test--make-stack 2))
           (total (window-total-height (frame-root-window)))
           (expected (w-buffer-resize--sizes '(1 3) total))
           (unread-command-events (list ?1 ?3 ?\r)))
      (w-buffer-resize-vertical)
      (should (equal (mapcar #'window-total-height stack) expected)))))

(ert-deftest w-buffer-resize-test-vertical-command-works-from-side-by-side-window ()
  (save-window-excursion
    (cl-destructuring-bind (top-left top-right bottom)
        (w-buffer-resize-test--make-pair-over-one)
      (select-window top-right)
      (let* ((total (window-total-height (frame-root-window)))
             (expected (w-buffer-resize--sizes '(1 3) total))
             (unread-command-events (list ?1 ?3 ?\r)))
        (w-buffer-resize-vertical)
        (should (= (car expected) (window-total-height top-left)))
        (should (= (car expected) (window-total-height top-right)))
        (should (= (cadr expected) (window-total-height bottom)))))))

(ert-deftest w-buffer-resize-test-vertical-command-does-nothing-without-stack ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 2)
    (let ((unread-command-events (list ?1)))
      (w-buffer-resize-vertical)
      ;; No keys were read, because there was nothing to resize.
      (should (equal unread-command-events (list ?1))))))

;;; w-buffer-resize-test.el ends here
