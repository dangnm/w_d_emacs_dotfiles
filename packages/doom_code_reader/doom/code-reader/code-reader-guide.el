;;; code-reader-guide.el --- Key guide shown in the bottom panel -*- lexical-binding: t; -*-

;;; Commentary:

;; The key guide is a table of keys.  It is shown in the bottom panel under the
;; explanation pane.  The panel is on screen only while the cursor is in it, or
;; while the key table is up, so the explanation takes the whole column otherwise.
;; The table appears when the selection moves from the source pane into the
;; explanation pane.  The next command after that clears it, whether or not the
;; cursor moves: any key typed in the explanation pane or in the picture of a
;; diagram, and any move back to the source.  Selecting the panel (for example with
;; `, j') also clears it, so the question box is ready to type in at once.  The comma
;; shows the table, and the key after it is read from the comma's own keymap.
;; Nothing here reads or writes explanation text, and no window is created,
;; deleted or resized: only the panel's buffer changes.

;;; Code:

(require 'code-reader-transport)
(require 'code-reader-session)
(require 'code-reader-chat)

(declare-function code-reader-sync-enter-explanation "code-reader-sync" (view))

(defconst code-reader-guide-buffer-name "*code-reader-guide*"
  "Buffer that holds the key guide.")

(defconst code-reader-guide-header '("Go to" . "Actions")
  "Column titles of the key guide.")

(defconst code-reader-guide-rows
  '((("RET / click" . "jump to the source") . (", g" . "refresh the explanation"))
    ((", a" . "ask about the highlighted line or section") . (", r" . "refresh this section"))
    ((", v / click" . "show the diagram on this line") . (", c" . "cancel the running request"))
    ((", h" . "go back to the source") . (", t / , q" . "toggle the pane / close the reader"))
    ((", j" . "go to the question box") . (", p" . "copy the cache file path"))
    ((", d" . "delete the question or answer at point") . (", D" . "explain the whole file in detail"))
    ((", C" . "collapse all sections") . (", s" . "explain this section in detail"))
    ((", S" . "summarise the questions about this line or section") . (", m" . "split with the diagram"))
    ((", o" . "export the explanations to a zip") . (", i" . "import explanations from a zip")))
  "Rows of the key guide, shown after the comma.
Each row is (LEFT . RIGHT), and each cell is (KEY . TEXT), or nil for an empty cell.")

(defvar code-reader-guide--shown nil
  "Non-nil while the key table is in the bottom panel.")

(defvar code-reader-guide--last-window nil
  "Window that was selected after the previous command.")

(defvar code-reader-guide--view nil
  "View whose explanation pane the key guide was shown for.")

(defun code-reader-guide--cell-text (cell)
  "Return CELL as plain \"KEY: TEXT\" text, or an empty string."
  (if cell (format "%s: %s" (car cell) (cdr cell)) ""))

(defun code-reader-guide--cell (cell)
  "Return CELL as a propertized \"KEY: TEXT\" string, or an empty string."
  (if cell
      (concat (propertize (car cell) 'face 'help-key-binding) ": " (cdr cell))
    ""))

(defun code-reader-guide--pad (text width)
  "Pad TEXT with spaces to WIDTH visible characters."
  (concat text (make-string (max 0 (- width (length (substring-no-properties text)))) ?\s)))

(defun code-reader-guide--lines ()
  "Return the key guide as a list of lines: header, rule, then one line per row."
  (let* ((width (+ 2 (apply #'max (length (car code-reader-guide-header))
                            (mapcar (lambda (row)
                                      (length (code-reader-guide--cell-text (car row))))
                                    code-reader-guide-rows))))
         (header (concat " "
                         (code-reader-guide--pad (propertize (car code-reader-guide-header) 'face 'bold)
                                                 width)
                         "| " (propertize (cdr code-reader-guide-header) 'face 'bold)))
         (rule (concat " " (make-string width ?-) "+" (make-string 40 ?-))))
    (cons header
          (cons rule
                (mapcar (lambda (row)
                          (concat " "
                                  (code-reader-guide--pad (code-reader-guide--cell (car row)) width)
                                  "| " (code-reader-guide--cell (cdr row))))
                        code-reader-guide-rows)))))

(defun code-reader-guide--height ()
  "Return the number of lines the key table takes."
  (length (code-reader-guide--lines)))

(defun code-reader-guide--buffer ()
  "Return the key guide buffer, with its display settings."
  (let ((buffer (get-buffer-create code-reader-guide-buffer-name)))
    (with-current-buffer buffer
      (setq-local mode-line-format nil
                  header-line-format nil
                  truncate-lines t
                  buffer-read-only t))
    buffer))

(defun code-reader-guide--fill (text)
  "Replace the key guide buffer's text with TEXT."
  (with-current-buffer (code-reader-guide--buffer)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert text))))

(defun code-reader-guide-hide ()
  "Clear the key table, and hide the bottom panel unless the cursor is in it."
  (setq code-reader-guide--shown nil
        code-reader-guide--view nil)
  (code-reader-chat-release-panel))

(defun code-reader-guide--show (view)
  "Show the key table in the bottom panel, for VIEW's explanation pane."
  (let ((explanation (get-buffer-window (code-reader-view-explanation-buffer view))))
    (when (window-live-p explanation)
      (unless (code-reader-chat-panel-window)
        (code-reader-chat-show view explanation))
      (when (code-reader-chat-panel-window)
        (code-reader-guide--fill (concat (mapconcat #'identity (code-reader-guide--lines) "\n") "\n"))
        (code-reader-chat-panel-show (code-reader-guide--buffer))
        (setq code-reader-guide--shown t
              code-reader-guide--view view)))))

(defun code-reader-guide-leader ()
  "Show the key guide, then take the key typed after the comma.
This is the comma's command in the explanation pane.  The key that follows is read
from `code-reader-explanation-leader-map', and the command it runs clears the guide
like any other command."
  (interactive)
  (let ((view (code-reader-session-view-of (current-buffer))))
    (when view
      (code-reader-guide--show view)))
  (set-transient-map code-reader-explanation-leader-map))

(defun code-reader-guide--post-command ()
  "Manage the key table after each command, in the explanation pane and in the panel.
The table appears when the cursor enters the explanation pane from the source.
The next command clears it, whether or not the cursor moves, and so does a
command in the picture of a diagram, or in the source.  Selecting the panel
shows the question box."
  (code-reader--safely "key guide"
    (let ((current (selected-window))
          (previous code-reader-guide--last-window)
          (panel (code-reader-chat-panel-window)))
      (setq code-reader-guide--last-window current)
      (cond
       ;; The panel is selected: it must show the question box, not the key table.
       ((and panel (eq current panel))
        (code-reader-guide-hide)
        (code-reader-chat-panel-return-to-box))
       (t
        (let* ((buffer (window-buffer current))
               (view (and code-reader-session--views (code-reader-session-view-of buffer)))
               (in-explanation (and view (eq buffer (code-reader-view-explanation-buffer view)))))
          (cond
           ;; The comma shows the table itself, so the table stays up for the key after it.
           ((memq this-command '(code-reader-guide-leader code-reader-diagram-leader)) nil)
           ((and in-explanation
                 (window-live-p previous)
                 (eq (window-buffer previous) (code-reader-view-source-buffer view)))
            ;; The cursor goes to the highlighted section before the key table records
            ;; where it is.  A click already put the cursor where it was pressed.
            (unless (mouse-event-p last-command-event)
              (code-reader-sync-enter-explanation view))
            (code-reader-guide--show view))
           ;; Any other command clears the table, in the explanation or elsewhere.
           (t (code-reader-guide-hide)))))))))

(provide 'code-reader-guide)
;;; code-reader-guide.el ends here
