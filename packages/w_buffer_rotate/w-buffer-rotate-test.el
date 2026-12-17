;;; w-buffer-rotate-test.el --- ERT tests for w-buffer-rotate -*- lexical-binding: t; -*-

;; Run from the repo root:
;;   emacs -Q --batch -L packages/w_buffer_rotate \
;;     -l packages/w_buffer_rotate/w-buffer-rotate-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'w-buffer-rotate)

;;; Helpers

(defun w-buffer-rotate-test--expand (spec)
  "Turn SPEC into a layout.
A string is a leaf.  (DIRECTION SIZES CHILDREN) is a combination."
  (if (stringp spec)
      (list 'leaf spec nil nil nil)
    (list (nth 0 spec) (nth 1 spec)
          (mapcar #'w-buffer-rotate-test--expand (nth 2 spec)))))

(defun w-buffer-rotate-test--shorten (layout)
  "Turn LAYOUT back into the SPEC form that `--expand' reads."
  (pcase layout
    (`(leaf ,name . ,_) name)
    (`(,dir ,sizes ,children)
     (list dir sizes (mapcar #'w-buffer-rotate-test--shorten children)))))

(defun w-buffer-rotate-test--names (layout)
  "Describe LAYOUT by buffer name, without sizes.  Test buffers are rot-X."
  (pcase layout
    (`(leaf ,buffer . ,_)
     (string-remove-prefix "rot-" (buffer-name buffer)))
    (`(,dir ,_ ,children)
     (cons dir (mapcar #'w-buffer-rotate-test--names children)))))

(defun w-buffer-rotate-test--buffer (name)
  "Return the test buffer called NAME."
  (get-buffer-create (concat "rot-" name)))

(defun w-buffer-rotate-test--main-windows ()
  "Return the ordinary windows, without side windows or the minibuffer."
  (cl-remove-if (lambda (window) (window-parameter window 'window-side))
                (window-list nil 'no-minibuf)))

(defun w-buffer-rotate-test--main-root ()
  "Return the root of the main layout, found from the window showing A."
  (w-buffer-rotate--main-root
   (get-buffer-window (w-buffer-rotate-test--buffer "A"))))

(defun w-buffer-rotate-test--main-names ()
  "Describe the main layout by buffer name."
  (w-buffer-rotate-test--names
   (w-buffer-rotate--read (w-buffer-rotate-test--main-root) nil)))

(defun w-buffer-rotate-test--reset ()
  "Leave one window in the frame, with no side windows."
  (dolist (window (window-list nil 'no-minibuf))
    (when (window-parameter window 'window-side)
      (delete-window window)))
  (delete-other-windows))

(defun w-buffer-rotate-test--build-a-bc (start)
  "Show A in START, with B stacked over C to its right.  Return START."
  (set-window-buffer start (w-buffer-rotate-test--buffer "A"))
  (let ((b (split-window start nil 'right)))
    (set-window-buffer b (w-buffer-rotate-test--buffer "B"))
    (let ((c (split-window b nil 'below)))
      (set-window-buffer c (w-buffer-rotate-test--buffer "C"))))
  start)

;;; Turning a layout tree

(ert-deftest w-buffer-rotate-test-turn-right-is-clockwise ()
  (should (equal (w-buffer-rotate-test--shorten
                  (w-buffer-rotate--turn
                   (w-buffer-rotate-test--expand
                    '(horizontal (60 40) ("A" (vertical (10 14) ("B" "C")))))
                   'right))
                 '(vertical (60 40) ("A" (horizontal (14 10) ("C" "B")))))))

(ert-deftest w-buffer-rotate-test-turn-left-is-counter-clockwise ()
  (should (equal (w-buffer-rotate-test--shorten
                  (w-buffer-rotate--turn
                   (w-buffer-rotate-test--expand
                    '(horizontal (60 40) ("A" (vertical (10 14) ("B" "C")))))
                   'left))
                 '(vertical (40 60) ((horizontal (10 14) ("B" "C")) "A")))))

(ert-deftest w-buffer-rotate-test-left-undoes-right ()
  (let ((layout (w-buffer-rotate-test--expand
                 '(horizontal (30 20 30)
                              ("A" (vertical (5 7) ("B" (horizontal (2 3) ("C" "D"))))
                               "E")))))
    (should (equal (w-buffer-rotate--turn
                    (w-buffer-rotate--turn layout 'right) 'left)
                   layout))
    (should (equal (w-buffer-rotate--turn
                    (w-buffer-rotate--turn layout 'left) 'right)
                   layout))))

(ert-deftest w-buffer-rotate-test-four-turns-restore-the-layout ()
  (let ((layout (w-buffer-rotate-test--expand
                 '(horizontal (30 20 30)
                              ("A" (vertical (5 7) ("B" (horizontal (2 3) ("C" "D"))))
                               "E")))))
    (should (equal (cl-reduce (lambda (acc direction)
                                (w-buffer-rotate--turn acc direction))
                              '(right right right right)
                              :initial-value layout)
                   layout))))

;;; Sizes

(ert-deftest w-buffer-rotate-test-share-follows-proportions ()
  (should (equal (w-buffer-rotate--share '(1 3) 80) '(20 60)))
  (should (equal (w-buffer-rotate--share '(1 1 1) 100) '(33 33 34)))
  (should (= 100 (apply #'+ (w-buffer-rotate--share '(2 1 1) 100)))))

;;; Real windows: the screenshot

(ert-deftest w-buffer-rotate-test-right-matches-screenshot ()
  (w-buffer-rotate-test--reset)
  (w-buffer-rotate-test--build-a-bc (selected-window))
  (w-buffer-rotate-right)
  (should (equal (w-buffer-rotate-test--main-names)
                 '(vertical "A" (horizontal "C" "B")))))

(ert-deftest w-buffer-rotate-test-left-matches-screenshot ()
  (w-buffer-rotate-test--reset)
  (w-buffer-rotate-test--build-a-bc (selected-window))
  (w-buffer-rotate-left)
  (should (equal (w-buffer-rotate-test--main-names)
                 '(vertical (horizontal "B" "C") "A"))))

(ert-deftest w-buffer-rotate-test-right-then-left-restores-layout ()
  (w-buffer-rotate-test--reset)
  (w-buffer-rotate-test--build-a-bc (selected-window))
  (let ((before (w-buffer-rotate-test--main-names)))
    (w-buffer-rotate-right)
    (w-buffer-rotate-left)
    (should (equal (w-buffer-rotate-test--main-names) before))))

(ert-deftest w-buffer-rotate-test-four-rights-restore-layout ()
  (w-buffer-rotate-test--reset)
  (w-buffer-rotate-test--build-a-bc (selected-window))
  (let ((before (w-buffer-rotate-test--main-names)))
    (dotimes (_ 4)
      (w-buffer-rotate-right))
    (should (equal (w-buffer-rotate-test--main-names) before))))

;;; Real windows: selection, point and size

(ert-deftest w-buffer-rotate-test-selected-window-keeps-buffer-and-point ()
  (w-buffer-rotate-test--reset)
  (w-buffer-rotate-test--build-a-bc (selected-window))
  (let ((c (get-buffer-window (w-buffer-rotate-test--buffer "C"))))
    (with-current-buffer (w-buffer-rotate-test--buffer "C")
      (erase-buffer)
      (insert "one\ntwo\nthree\nfour\n")
      (goto-char 9))
    (select-window c)
    (set-window-point c 9)
    (w-buffer-rotate-left)
    (should (equal (buffer-name (window-buffer (selected-window))) "rot-C"))
    (should (= 9 (window-point (selected-window))))))

(ert-deftest w-buffer-rotate-test-sizes-turn-with-the-layout ()
  (w-buffer-rotate-test--reset)
  (let ((a (w-buffer-rotate-test--build-a-bc (selected-window))))
    ;; A takes 20 of the 80 columns, so after the turn it takes 20 of the 24 rows.
    (window-resize a (- 20 (window-total-width a)) t)
    (w-buffer-rotate-right)
    (should (= 6 (window-total-height
                  (get-buffer-window (w-buffer-rotate-test--buffer "A")))))))

;;; Real windows: side windows and no-op cases

(ert-deftest w-buffer-rotate-test-side-window-stays-put ()
  (w-buffer-rotate-test--reset)
  (let* ((side (display-buffer-in-side-window
                (w-buffer-rotate-test--buffer "S")
                '((side . left) (slot . 0))))
         (side-width (window-total-width side)))
    (w-buffer-rotate-test--build-a-bc (car (w-buffer-rotate-test--main-windows)))
    (w-buffer-rotate-right)
    (should (equal (w-buffer-rotate-test--main-names)
                   '(vertical "A" (horizontal "C" "B"))))
    (let ((side-now (get-buffer-window (w-buffer-rotate-test--buffer "S"))))
      (should (eq 'left (window-parameter side-now 'window-side)))
      (should (= side-width (window-total-width side-now))))))

(ert-deftest w-buffer-rotate-test-side-window-selected-does-nothing ()
  (w-buffer-rotate-test--reset)
  (let ((side (display-buffer-in-side-window
               (w-buffer-rotate-test--buffer "S")
               '((side . left) (slot . 0)))))
    (w-buffer-rotate-test--build-a-bc (car (w-buffer-rotate-test--main-windows)))
    (select-window side)
    (w-buffer-rotate-right)
    (should (equal (w-buffer-rotate-test--main-names)
                   '(horizontal "A" (vertical "B" "C"))))))

(ert-deftest w-buffer-rotate-test-side-windows-on-two-edges-stay-put ()
  "Side windows on the right and bottom edges must not join the turn.
Each turn is checked against the pure turn of the main layout."
  (w-buffer-rotate-test--reset)
  (let* ((side (display-buffer-in-side-window
                (w-buffer-rotate-test--buffer "S")
                '((side . right) (slot . 0))))
         (bottom (display-buffer-in-side-window
                  (w-buffer-rotate-test--buffer "T")
                  '((side . bottom) (slot . 0))))
         (side-width (window-total-width side))
         (bottom-height (window-total-height bottom)))
    (w-buffer-rotate-test--build-a-bc (car (w-buffer-rotate-test--main-windows)))
    (dolist (direction '(right right left left right))
      (let ((expected (w-buffer-rotate-test--names
                       (w-buffer-rotate--turn
                        (w-buffer-rotate--read (w-buffer-rotate-test--main-root) nil)
                        direction))))
        (if (eq direction 'right)
            (w-buffer-rotate-right)
          (w-buffer-rotate-left))
        (should (equal (w-buffer-rotate-test--main-names) expected))))
    (should (equal (buffer-name (window-buffer (get-buffer-window (w-buffer-rotate-test--buffer "S"))))
                   "rot-S"))
    (should (= side-width (window-total-width
                           (get-buffer-window (w-buffer-rotate-test--buffer "S")))))
    (should (= bottom-height (window-total-height
                              (get-buffer-window (w-buffer-rotate-test--buffer "T")))))))

(ert-deftest w-buffer-rotate-test-failure-restores-the-layout ()
  "If the rebuild fails part way, the layout and buffers come back unchanged."
  (w-buffer-rotate-test--reset)
  (w-buffer-rotate-test--build-a-bc (selected-window))
  (let ((before (w-buffer-rotate-test--main-names)))
    (cl-letf (((symbol-function 'w-buffer-rotate--build)
               (lambda (&rest _) (error "Simulated failure"))))
      (w-buffer-rotate-right))
    (should (equal (w-buffer-rotate-test--main-names) before))
    (should (equal (buffer-name (window-buffer (selected-window))) "rot-A"))))

(ert-deftest w-buffer-rotate-test-one-window-is-left-alone ()
  (w-buffer-rotate-test--reset)
  (set-window-buffer (selected-window) (w-buffer-rotate-test--buffer "A"))
  (w-buffer-rotate-right)
  (should (equal (w-buffer-rotate-test--main-names) "A")))

(provide 'w-buffer-rotate-test)

;;; w-buffer-rotate-test.el ends here
