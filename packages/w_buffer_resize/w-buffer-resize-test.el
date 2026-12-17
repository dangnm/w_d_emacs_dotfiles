;;; w-buffer-resize-test.el --- ERT tests for w-buffer-resize -*- lexical-binding: t; -*-

;; Run from the repo root:
;;   emacs -Q --batch -L packages/w_buffer_resize \
;;     -l packages/w_buffer_resize/w-buffer-resize-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'w-buffer-resize)

;;; Fitting digits to the window count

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

;;; Width maths

(ert-deftest w-buffer-resize-test-widths-are-proportional ()
  (should (equal (w-buffer-resize--widths '(1 1) 80) '(40 40)))
  (should (equal (w-buffer-resize--widths '(1 3) 80) '(20 60)))
  (should (equal (w-buffer-resize--widths '(1 2 1) 100) '(25 50 25)))
  (should (equal (w-buffer-resize--widths '(4 1) 100) '(80 20))))

(ert-deftest w-buffer-resize-test-widths-add-up-to-total ()
  (dolist (case '(((1 1 1) . 100) ((2 1 1) . 81) ((1 4 3) . 97)))
    (should (= (cdr case)
               (apply #'+ (w-buffer-resize--widths (car case) (cdr case)))))))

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

(ert-deftest w-buffer-resize-test-enter-alone-gives-equal-widths ()
  (should (null (w-buffer-resize-test--read (list ?\r)))))

(ert-deftest w-buffer-resize-test-escape-and-quit-cancel ()
  (should (eq (w-buffer-resize-test--read (list ?1 ?\e)) :cancel))
  (should (eq (w-buffer-resize-test--read (list ?1 ?\C-g)) :cancel)))

;;; Real windows (batch Emacs has one frame, so these run on a real window tree)

(defun w-buffer-resize-test--make-row (count)
  "Replace the frame's windows with one row of COUNT windows."
  (delete-other-windows)
  (dotimes (_ (1- count))
    (split-window-right)))

(ert-deftest w-buffer-resize-test-row-lists-side-by-side-windows ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 3)
    (should (= 3 (length (w-buffer-resize--row (selected-window)))))))

(ert-deftest w-buffer-resize-test-row-ignores-stacked-windows ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-below)
    (should-not (w-buffer-resize--row (selected-window)))))

(ert-deftest w-buffer-resize-test-apply-sets-widths-from-ratio ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 3)
    (let* ((row (w-buffer-resize--row (selected-window)))
           (total (window-total-width (frame-root-window))))
      (w-buffer-resize--apply row '(1 2 1))
      (should (equal (mapcar #'window-total-width row)
                     (w-buffer-resize--widths '(1 2 1) total))))))

(ert-deftest w-buffer-resize-test-command-applies-typed-ratio ()
  (save-window-excursion
    (w-buffer-resize-test--make-row 2)
    (let ((total (window-total-width (frame-root-window)))
          (unread-command-events (list ?1 ?3 ?\r)))
      (w-buffer-resize-horizontal)
      (should (equal (mapcar #'window-total-width
                             (w-buffer-resize--row (selected-window)))
                     (w-buffer-resize--widths '(1 3) total))))))

(ert-deftest w-buffer-resize-test-command-does-nothing-without-neighbour ()
  (save-window-excursion
    (delete-other-windows)
    (let ((unread-command-events (list ?1)))
      (w-buffer-resize-horizontal)
      ;; No keys were read, because there was nothing to resize.
      (should (equal unread-command-events (list ?1))))))

;;; Stacked windows in one column

(defun w-buffer-resize-test--make-column-row (stacked)
  "Make a left column of STACKED windows next to one window on the right.
Batch frames are short, so rebalance before each split and allow short
windows while building the column.  Return the column's windows, top to bottom."
  (delete-other-windows)
  (split-window-right)
  (let ((window-min-height 2))
    (dotimes (_ (1- stacked))
      (balance-windows)
      (split-window-below)))
  (cl-loop with win = (selected-window)
           repeat stacked
           collect win
           do (setq win (window-next-sibling win))))

(ert-deftest w-buffer-resize-test-stacked-column-counts-as-one-column ()
  (save-window-excursion
    (dolist (stacked '(2 3 4))
      (let ((column (w-buffer-resize-test--make-column-row stacked)))
        (should (= stacked (length column)))
        (dolist (win column)
          (should (= 2 (length (w-buffer-resize--row win)))))))))

(ert-deftest w-buffer-resize-test-apply-widens-whole-stacked-column ()
  (save-window-excursion
    (dolist (stacked '(2 3 4))
      (let* ((column (w-buffer-resize-test--make-column-row stacked))
             (row (w-buffer-resize--row (car column)))
             (total (window-total-width (frame-root-window)))
             (expected (w-buffer-resize--widths '(1 3) total)))
        (w-buffer-resize--apply row '(1 3))
        (dolist (win column)
          (should (= (car expected) (window-total-width win))))
        (should (= (cadr expected) (window-total-width (car (last row)))))))))

(ert-deftest w-buffer-resize-test-command-works-from-lower-row-of-column ()
  (save-window-excursion
    (let* ((column (w-buffer-resize-test--make-column-row 2))
           (total (window-total-width (frame-root-window)))
           (expected (w-buffer-resize--widths '(1 3) total)))
      (select-window (cadr column))
      (let ((unread-command-events (list ?1 ?3 ?\r)))
        (w-buffer-resize-horizontal))
      (dolist (win column)
        (should (= (car expected) (window-total-width win)))))))

;;; w-buffer-resize-test.el ends here
