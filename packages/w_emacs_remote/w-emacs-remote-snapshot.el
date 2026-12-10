;;; w-emacs-remote-snapshot.el --- Snapshot  -*- lexical-binding: t; -*-

;;; Commentary:

;; Builds what the client needs to draw the server's frame (architecture 5.2
;; to 5.4): the window tree, and for each window its rows. Each window has a
;; stable ID for as long as its window object lives. Its rows are the header
;; line (if any), the body, and the mode line (if any), so a client window that
;; is as tall as the server window shows the same lines.
;;
;; Body rows come from vertical motion (A1). Vertical motion does not count the
;; lines of overlay strings, so those are spliced in afterwards: the lines of
;; before-strings and after-strings (vertico's candidates are after-strings).
;; Cell columns come from current-column, not posn-col-row (A16).
;;
;; Faces follow the face rule (5.2): overlay faces by decreasing priority, then
;; the region, then the text's face, then the default face. Each attribute
;; takes its value from the first face in that order that sets it.
;;
;; A window whose buffer is in `w-emacs-remote-unsupported-modes', or that shows
;; an image, is sent as an error panel (5.3). The cursor type comes from the
;; buffer's `cursor-type'.
;;
;; `w-emacs-remote-snapshot-messages' compares a snapshot with what one client
;; already has, and returns only the messages that client needs.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'w-emacs-remote-protocol)

(defcustom w-emacs-remote-unsupported-modes
  '(image-mode doc-view-mode pdf-view-mode)
  "Major modes whose windows are sent as an error panel (architecture 5.3)."
  :type '(repeat symbol)
  :group 'w-emacs-remote)

(defvar w-emacs-remote-diagram-source-function nil
  "Function that describes the diagram in a buffer, or nil for none.
It is called with a buffer whose window shows an image. It returns (:name NAME
:text TEXT :key KEY) when that buffer is a Mermaid diagram that a client can
draw itself, and nil otherwise. TEXT is the Mermaid source, and KEY is the
SHA-256 of its bytes in hex. A client that names the \"diagram\" feature gets
the text, and draws the diagram over the window's body rows. Other clients
still get the error panel.")

(defconst w-emacs-remote-snapshot--attributes
  '(:foreground :background :weight :slant :underline :strike-through
    :inverse-video)
  "Face attributes sent to the client, in this order.")

(defvar w-emacs-remote-snapshot--face-cache nil
  "Hash table from a face stack to its attribute alist, bound per snapshot.")

(defvar w-emacs-remote-snapshot--region nil
  "The active region of the buffer being drawn, as (BEG . END), or nil.")

(defvar w-emacs-remote-snapshot--ids (make-hash-table :test 'eq :weakness 'key)
  "Maps each window object to its ID.")

(defvar w-emacs-remote-snapshot--next-id 1
  "The next window ID to hand out.")

(defun w-emacs-remote-snapshot--id (window)
  "Return the ID of WINDOW, giving it a new one the first time."
  (or (gethash window w-emacs-remote-snapshot--ids)
      (prog1 (puthash window w-emacs-remote-snapshot--next-id
                      w-emacs-remote-snapshot--ids)
        (setq w-emacs-remote-snapshot--next-id
              (1+ w-emacs-remote-snapshot--next-id)))))

;;; Face attributes

(defun w-emacs-remote-snapshot--clean (value)
  "Return VALUE in a form the client can use, or nil if it is unspecified."
  (cond ((null value) nil)
        ((eq value t) t)
        ((eq value 'unspecified) nil)
        ((stringp value)
         (unless (string-prefix-p "unspecified-" value) value))
        ((symbolp value) (symbol-name value))
        ((numberp value) value)
        ((consp value) t)))             ; underline given as a plist

(defun w-emacs-remote-snapshot--attribute-value (face attribute)
  "Return ATTRIBUTE of FACE, or nil. FACE is a face name, a face spec (a plist),
or a list of these; the first one that sets ATTRIBUTE wins. A nil FACE is the
default face."
  (cond ((null face)
         (w-emacs-remote-snapshot--attribute-value 'default attribute))
        ((symbolp face)
         (w-emacs-remote-snapshot--clean
          (face-attribute face attribute nil t)))
        ((keywordp (car face))
         (w-emacs-remote-snapshot--clean (plist-get face attribute)))
        (t
         (cl-some (lambda (one)
                    (w-emacs-remote-snapshot--attribute-value one attribute))
                  face))))

(defun w-emacs-remote-snapshot--compute-attributes (stack)
  "Return the attributes of the face STACK as an alist ((KEYWORD . VALUE) ...)."
  (delq nil
        (mapcar (lambda (attribute)
                  (let ((value (w-emacs-remote-snapshot--attribute-value
                                stack attribute)))
                    (and value (cons attribute value))))
                w-emacs-remote-snapshot--attributes)))

(defun w-emacs-remote-snapshot--face-attributes (stack)
  "Return the attributes of the face STACK, using the cache while a snapshot
is built."
  (let ((table w-emacs-remote-snapshot--face-cache))
    (if (not (hash-table-p table))
        (w-emacs-remote-snapshot--compute-attributes stack)
      (let ((hit (gethash stack table 'missing)))
        (if (eq hit 'missing)
            (puthash stack (w-emacs-remote-snapshot--compute-attributes stack)
                     table)
          hit)))))

(defun w-emacs-remote-snapshot--face-stack (pos)
  "Return the faces at POS, most important first, for the face rule (5.2).
Overlay faces come first, by decreasing priority, then the region, then the
text's face. The default face comes last, so unset attributes fall back to it."
  (append (delq nil (mapcar (lambda (overlay) (overlay-get overlay 'face))
                            (overlays-at pos t)))
          (let ((region w-emacs-remote-snapshot--region))
            (and region (<= (car region) pos) (< pos (cdr region))
                 (list 'region)))
          (let ((text (get-text-property pos 'face)))
            (and text (list text)))
          (list 'default)))

;;; Rows

(defun w-emacs-remote-snapshot--expand (string cells logical width)
  "Expand STRING for drawing. Return (TEXT CELLS LOGICAL CUT).
CELLS is the cell column on the screen row, LOGICAL the column in the line
\(tab stops depend on it), and WIDTH the window width in cells. CUT is non-nil
when a character would pass WIDTH, so the rest of the row is left out."
  (let ((pieces nil) (cut nil))
    (cl-loop for char across string
             until cut
             do (let* ((piece
                        (cond ((eq char ?\t)
                               (make-string
                                (- tab-width (mod logical tab-width)) ?\s))
                              ((or (< char 32) (= char 127))
                               (string ?^
                                       (if (= char 127) ?? (logxor char 64))))
                              (t (string char))))
                       (taken (string-width piece)))
                  (if (> (+ cells taken) width)
                      (setq cut t)
                    (push piece pieces)
                    (setq cells (+ cells taken)
                          logical (+ logical taken)))))
    (list (apply #'concat (nreverse pieces)) cells logical cut)))

(defun w-emacs-remote-snapshot--assemble (start limit width logical
                                                next-change text-at face-at
                                                skip-at)
  "Build (TEXT . RUNS) from START to LIMIT, drawn in WIDTH cells.
LOGICAL is the column at START. The functions say how to walk the text:
NEXT-CHANGE (POS LIMIT) gives where the drawing may change next, TEXT-AT
\(FROM TO) gives the text, FACE-AT (POS) gives the face stack, and SKIP-AT (POS)
says whether to leave the text out. RUNS holds (START LENGTH ATTRIBUTES)."
  (let ((pos start) (cells 0) (pieces nil) (runs nil) (filled 0) (cut nil))
    (while (and (< pos limit) (not cut))
      (let ((next (funcall next-change pos limit)))
        (unless (funcall skip-at pos)
          (let* ((expanded (w-emacs-remote-snapshot--expand
                            (funcall text-at pos next) cells logical width))
                 (text (nth 0 expanded))
                 (attributes (w-emacs-remote-snapshot--face-attributes
                              (funcall face-at pos))))
            (setq cells (nth 1 expanded)
                  logical (nth 2 expanded)
                  cut (nth 3 expanded))
            (when (> (length text) 0)
              (push text pieces)
              (if (and runs
                       (equal (nth 2 (car runs)) attributes)
                       (= (+ (nth 0 (car runs)) (nth 1 (car runs))) filled))
                  (setcar (cdr (car runs))
                          (+ (nth 1 (car runs)) (length text)))
                (push (list filled (length text) attributes) runs))
              (setq filled (+ filled (length text))))))
        (setq pos next)))
    (cons (apply #'concat (nreverse pieces)) (nreverse runs))))

(defun w-emacs-remote-snapshot--next-change (pos limit)
  "Return the next position after POS, at most LIMIT, where the drawing may
change: a text or overlay property changes, or the region starts or ends."
  (let ((next (next-char-property-change pos limit))
        (region w-emacs-remote-snapshot--region))
    (when region
      (dolist (boundary (list (car region) (cdr region)))
        (when (and (> boundary pos) (< boundary next))
          (setq next boundary))))
    next))

(defun w-emacs-remote-snapshot--row (from to width)
  "Return (TEXT . RUNS) for buffer text from FROM to TO, drawn in WIDTH cells.
Invisible text is left out."
  (w-emacs-remote-snapshot--assemble
   from to width (save-excursion (goto-char from) (current-column))
   #'w-emacs-remote-snapshot--next-change
   (lambda (from to) (buffer-substring-no-properties from to))
   #'w-emacs-remote-snapshot--face-stack
   (lambda (pos) (invisible-p pos))))

(defun w-emacs-remote-snapshot--string-row (text width)
  "Return (TEXT . RUNS) for the string TEXT, drawn in WIDTH cells."
  (w-emacs-remote-snapshot--assemble
   0 (length text) width 0
   (lambda (pos limit)
     (min limit (or (next-single-property-change pos 'face text) limit)))
   (lambda (from to) (substring-no-properties text from to))
   (lambda (pos)
     (let ((face (get-text-property pos 'face text)))
       (if face (list face 'default) (list 'default))))
   (lambda (_pos) nil)))

(defun w-emacs-remote-snapshot--string-lines (string width)
  "Return the lines of STRING as (TEXT . RUNS), split at newlines."
  (let ((start 0)
        (lines nil))
    (while (string-match "\n" string start)
      (push (w-emacs-remote-snapshot--string-row
             (substring string start (match-beginning 0)) width)
            lines)
      (setq start (match-end 0)))
    (push (w-emacs-remote-snapshot--string-row (substring string start) width)
          lines)
    (nreverse lines)))

(defun w-emacs-remote-snapshot--decorations (window)
  "Return (HEADER . MODE) for WINDOW, each a row or nil if the window has none."
  (with-current-buffer (window-buffer window)
    (let* ((width (window-body-width window))
           (mode-face (if (eq window (selected-window))
                          'mode-line 'mode-line-inactive))
           (mode-text (and (> (window-mode-line-height window) 0)
                           (format-mode-line mode-line-format mode-face
                                             window)))
           (header-text (and (> (window-header-line-height window) 0)
                             (format-mode-line header-line-format
                                               'header-line window))))
      (cons (and header-text
                 (w-emacs-remote-snapshot--string-row header-text width))
            (and mode-text
                 (w-emacs-remote-snapshot--string-row mode-text width))))))

(defun w-emacs-remote-snapshot--fit (rows total)
  "Return ROWS made exactly TOTAL long, with empty rows added or dropped."
  (let ((count (length rows)))
    (cond ((> count total) (seq-take rows total))
          ((< count total) (append rows (make-list (- total count) (list ""))))
          (t rows))))

;;; Overlay strings

(defun w-emacs-remote-snapshot--concat (first second)
  "Return the row FIRST with the row SECOND after its text."
  (let ((offset (length (car first))))
    (cons (concat (car first) (car second))
          (append (cdr first)
                  (mapcar (lambda (run)
                            (list (+ offset (nth 0 run)) (nth 1 run)
                                  (nth 2 run)))
                          (cdr second))))))

(defun w-emacs-remote-snapshot--text-string (string pos)
  "Return STRING if it is drawn in the text, or nil. POS is the overlay's start.
A string is left out when POS is in invisible text, or when its display property
puts it in a fringe or margin, such as (left-fringe BITMAP FACE) or
\((margin right-margin) TEXT). Magit's section markers and commit dates are
such strings, and their own text (\"fringe\", \"o\") is only a placeholder.
The client has no fringe or margin, so they are not sent."
  (and string
       (not (invisible-p pos))
       (let ((display (and (> (length string) 0)
                           (get-text-property 0 'display string))))
         (not (and (consp display)
                   (or (memq (car display) '(left-fringe right-fringe))
                       (and (consp (car display))
                            (eq (car (car display)) 'margin))))))
       string))

(defun w-emacs-remote-snapshot--overlay-items (spans width)
  "Return the overlay string lines that fall on the rows in SPANS.
SPANS is a list of (FROM . TO), one per body row. Each item is (ROW KIND LINE):
ROW is the row index, KIND is `before' or `after', and LINE is (TEXT . RUNS).
Strings that are not drawn in the text are left out (see
`w-emacs-remote-snapshot--text-string')."
  (let* ((first (car (car spans)))
         (last (cdr (car (last spans))))
         (overlays (sort (overlays-in first (min (point-max) (1+ last)))
                         (lambda (a b)
                           (< (overlay-start a) (overlay-start b)))))
         (items nil))
    (dolist (overlay overlays)
      (let ((before (w-emacs-remote-snapshot--text-string
                     (overlay-get overlay 'before-string)
                     (overlay-start overlay)))
            (after (w-emacs-remote-snapshot--text-string
                    (overlay-get overlay 'after-string)
                    (overlay-start overlay))))
        (when before
          (let* ((at (overlay-start overlay))
                 (index (or (cl-position-if (lambda (span) (> (cdr span) at))
                                            spans)
                            (cl-position-if (lambda (span) (= (car span) at))
                                            spans))))
            (when index
              (dolist (line (w-emacs-remote-snapshot--string-lines
                             before width))
                (push (list index 'before line) items)))))
        (when after
          (let ((index (cl-position-if
                        (lambda (span) (>= (cdr span) (overlay-end overlay)))
                        spans)))
            (when index
              (dolist (line (w-emacs-remote-snapshot--string-lines
                             after width))
                (push (list index 'after line) items)))))))
    (nreverse items)))

(defun w-emacs-remote-snapshot--splice (rows items height)
  "Add ITEMS to ROWS, the body rows of a window, and keep HEIGHT rows.
A before-line goes above its row, and the last before-line joins the row's
text. An after-line goes below its row, and the first after-line joins the
row's text. Return (ROWS . MAP), where MAP gives (OUTPUT-INDEX . SHIFT) for
each body row. SHIFT is the width of the before-text joined to that row."
  (let ((out nil) (count 0) (map nil))
    (cl-loop
     for row in rows
     for index from 0
     do (let* ((befores (cl-loop for item in items
                                 when (and (= (nth 0 item) index)
                                           (eq (nth 1 item) 'before))
                                 collect (nth 2 item)))
               (afters (cl-loop for item in items
                                when (and (= (nth 0 item) index)
                                          (eq (nth 1 item) 'after))
                                collect (nth 2 item)))
               (joined row))
          (when befores
            (setq joined (w-emacs-remote-snapshot--concat
                          (car (last befores)) joined))
            (dolist (line (butlast befores))
              (push line out)
              (cl-incf count)))
          (when afters
            (setq joined (w-emacs-remote-snapshot--concat joined (car afters))))
          (push (cons count (if befores
                                (string-width (car (car (last befores))))
                              0))
                map)
          (push joined out)
          (cl-incf count)
          (dolist (line (cdr afters))
            (push line out)
            (cl-incf count))))
    (cons (seq-take (nreverse out) height) (nreverse map))))

(defun w-emacs-remote-snapshot--cursor-row (point spans)
  "Return the index of the body row in SPANS that holds POINT, or nil.
Each span is (FROM . TO). Point at the end of the buffer is on the row that
ends there, unless the buffer ends in a newline: then it is on the empty row
after that newline."
  (or (cl-position-if (lambda (span)
                        (and (<= (car span) point) (< point (cdr span))))
                      spans)
      (if (and (> point (point-min)) (eq (char-before point) ?\n))
          (cl-position-if (lambda (span) (= (car span) point)) spans)
        (cl-position-if (lambda (span) (= (cdr span) point)) spans))))

;;; Unsupported content (5.3)

(defun w-emacs-remote-snapshot--image-spec-p (value)
  "Return non-nil if VALUE, a display property, is an image or holds one."
  (or (eq (car-safe value) 'image)
      (and (proper-list-p value)
           (cl-some (lambda (item) (eq (car-safe item) 'image)) value))))

(defun w-emacs-remote-snapshot--image-in-p (from to)
  "Return non-nil if an image is displayed between FROM and TO."
  (let ((pos from)
        (found nil))
    (while (and (< pos to) (not found))
      (when (w-emacs-remote-snapshot--image-spec-p
             (get-char-property pos 'display))
        (setq found t))
      (setq pos (next-char-property-change pos to)))
    found))

(defun w-emacs-remote-snapshot--unsupported-reason (from to)
  "Return why the current buffer cannot be mirrored, or nil.
FROM and TO bound the visible text, so off-screen images do not count."
  (cond ((cl-some #'derived-mode-p w-emacs-remote-unsupported-modes)
         (format "Major mode %s" major-mode))
        ((w-emacs-remote-snapshot--image-in-p from to)
         "An image is shown")
        (t nil)))

(defun w-emacs-remote-snapshot--diagram (window)
  "Return WINDOW's diagram for a client that can draw it, or nil.
The result is what `w-emacs-remote-diagram-source-function' returns, with :top
and :height: the body rows of WINDOW that the picture covers."
  (let ((source (and w-emacs-remote-diagram-source-function
                     (funcall w-emacs-remote-diagram-source-function
                              (window-buffer window)))))
    (when source
      (append source
              (list :top (if (car (w-emacs-remote-snapshot--decorations window)) 1 0)
                    :height (window-body-height window))))))

(defun w-emacs-remote-snapshot--panel (reason width)
  "Return the rows of the error panel for REASON, in WIDTH cells."
  (mapcar (lambda (text)
            (w-emacs-remote-snapshot--string-row text width))
          (list "w_emacs_remote: this window cannot be shown."
                (format "%s: %s." reason (buffer-name))
                "Images are not supported in this version.")))

(defun w-emacs-remote-snapshot--cursor-type-name (value)
  "Return the wire name for cursor-type VALUE: box, hollow, bar, hbar, or none."
  (cond ((null value) "none")
        ((or (eq value t) (eq value 'box)) "box")
        ((eq value 'hollow) "hollow")
        ((or (eq value 'hbar) (eq (car-safe value) 'hbar)) "hbar")
        ((or (eq value 'bar) (eq (car-safe value) 'bar)) "bar")
        (t "box")))

;;; Window rows

(defvar display-line-numbers)

(defun w-emacs-remote-snapshot--fringe-of-string (string)
  "Return (SIDE BITMAP FACE) if STRING draws a fringe bitmap, or nil.
SIDE is `left' or `right'. The spec may be bare or inside a list."
  (let* ((display (and (> (length string) 0)
                       (get-text-property 0 'display string)))
         (spec (and (consp display)
                    (cond ((memq (car display) '(left-fringe right-fringe))
                           display)
                          ((and (consp (car display))
                                (memq (car (car display))
                                      '(left-fringe right-fringe)))
                           (car display))))))
    (and spec
         (list (if (eq (car spec) 'left-fringe) 'left 'right)
               (nth 1 spec)
               (nth 2 spec)))))

(defun w-emacs-remote-snapshot--fringe-at (from)
  "Return (SIDE BITMAP FACE) for a fringe bitmap drawn at FROM, or nil."
  (cl-loop for overlay in (overlays-in from (1+ from))
           when (and (= (overlay-start overlay) from)
                     (overlay-get overlay 'before-string))
           do (let ((fringe (w-emacs-remote-snapshot--fringe-of-string
                             (overlay-get overlay 'before-string))))
                (when fringe
                  (cl-return fringe)))))

(defun w-emacs-remote-snapshot--number-text (from window digits)
  "Return the margin text Emacs shows for the row at FROM, or nil.
Emacs shows a number only at the start of a buffer line, right-aligned in DIGITS
digits. A relative setting counts from the line of WINDOW's point."
  (when (and display-line-numbers
             (save-excursion (goto-char from) (bolp)))
    (let* ((line (line-number-at-pos from))
           (current (line-number-at-pos (window-point window)))
           (number (if (and (eq display-line-numbers 'relative)
                            (/= line current))
                       (abs (- line current))
                     line)))
      (format (format "%%%dd " digits) number))))

(defun w-emacs-remote-snapshot--gutter (spans window)
  "Return (WIDTH . ENTRIES) for the rows in SPANS of WINDOW.
Each entry is (NUMBER SIDE BITMAP ATTRIBUTES): the margin text, the fringe side,
the bitmap name, and the attributes of the bitmap's face, each nil when absent.
WIDTH is the margin width in characters, or 0 when no row has a number."
  (let* ((digits (length (number-to-string (line-number-at-pos (point-max)))))
         (entries
          (mapcar (lambda (span)
                    (let* ((from (car span))
                           (number (w-emacs-remote-snapshot--number-text
                                    from window digits))
                           (fringe (w-emacs-remote-snapshot--fringe-at from)))
                      (list number
                            (nth 0 fringe)
                            (and (nth 1 fringe) (format "%s" (nth 1 fringe)))
                            (and (nth 2 fringe)
                                 (w-emacs-remote-snapshot--face-attributes
                                  (list (nth 2 fringe)))))))
                  spans)))
    (cons (if (seq-some #'car entries) (1+ digits) 0)
          entries)))

(defun w-emacs-remote-snapshot--fit-list (items total)
  "Return ITEMS made exactly TOTAL long, with nil added or dropped."
  (let ((count (length items)))
    (cond ((> count total) (seq-take items total))
          ((< count total) (append items (make-list (- total count) nil)))
          (t items))))

(defun w-emacs-remote-snapshot--gutter-for-rows (spans window spliced header mode total)
  "Return (WIDTH . ENTRIES) with one entry for each of WINDOW's TOTAL rows.
The header and mode line rows have none. Body rows go where SPLICED put them."
  (let* ((gutter (w-emacs-remote-snapshot--gutter spans window))
         (body (car spliced))
         (placed (make-list (length body) nil)))
    (cl-loop for entry in (cdr gutter)
             for (index . _shift) in (cdr spliced)
             when (< index (length body))
             do (setcar (nthcdr index placed) entry))
    (cons (car gutter)
          (w-emacs-remote-snapshot--fit-list
           (append (and header (list nil)) placed (and mode (list nil)))
           total))))

(defun w-emacs-remote-snapshot--window-rows (window)
  "Return (ROWS CURSOR REASON) for WINDOW.
ROWS has one (TEXT . RUNS) for each line of the window, from the header line
down to the mode line. CURSOR is (COLUMN . ROW), counted from the top line of
the window, or nil when point is not on screen. REASON is why the body is an
error panel instead of the buffer text, or nil."
  (with-current-buffer (window-buffer window)
    (let ((w-emacs-remote-snapshot--region
           (and (use-region-p) (cons (region-beginning) (region-end)))))
      (save-excursion
        (let* ((height (window-body-height window))
               (width (window-body-width window))
               (total (window-total-height window))
               (point (window-point window))
               (decorations (w-emacs-remote-snapshot--decorations window))
               (header (car decorations))
               (mode (cdr decorations))
               (rows nil)
               (spans nil))
          (goto-char (window-start window))
          (dotimes (_ height)
            (let* ((from (point))
                   (_moved (vertical-motion 1 window))
                   (to (point))
                   (end (if (and (> to from) (eq (char-before to) ?\n))
                            (1- to)
                          to)))
              (push (cons from to) spans)
              (push (w-emacs-remote-snapshot--row from end width) rows)))
          (setq rows (nreverse rows)
                spans (nreverse spans))
          (let ((reason (w-emacs-remote-snapshot--unsupported-reason
                         (car (car spans)) (cdr (car (last spans))))))
            (if reason
                (list (w-emacs-remote-snapshot--fit
                       (append (and header (list header))
                               (w-emacs-remote-snapshot--fit
                                (w-emacs-remote-snapshot--panel reason width)
                                height)
                               (and mode (list mode)))
                       total)
                      nil
                      reason)
              (let* ((spliced (w-emacs-remote-snapshot--splice
                               rows
                               (w-emacs-remote-snapshot--overlay-items
                                spans width)
                               height))
                     (body (car spliced))
                     (cursor-index (w-emacs-remote-snapshot--cursor-row
                                    point spans))
                     (cursor-entry (and cursor-index
                                        (nth cursor-index (cdr spliced))))
                     (offset (if header 1 0)))
                (list (w-emacs-remote-snapshot--fit
                       (append (and header (list header)) body
                               (and mode (list mode)))
                       total)
                      ;; The column is counted in the row text that is sent, so
                      ;; before-text and invisible text are handled as drawn.
                      (and cursor-entry
                           (< (car cursor-entry) height)
                           (cons (+ (cdr cursor-entry)
                                    (string-width
                                     (car (w-emacs-remote-snapshot--row
                                           (car (nth cursor-index spans))
                                           point most-positive-fixnum))))
                                 (+ (car cursor-entry) offset)))
                      nil
                      (w-emacs-remote-snapshot--gutter-for-rows
                       spans window spliced header mode total))))))))))

;;; Tree and snapshot

(defun w-emacs-remote-snapshot--leaf (window kind cursor-p)
  "Return the leaf for WINDOW, of KIND. Its cursor is kept if CURSOR-P.
A text window that shows an unsupported buffer becomes kind \"unsupported\"."
  (let* ((described (w-emacs-remote-snapshot--window-rows window))
         (reason (nth 2 described))
         (cursor (and cursor-p (not reason) (nth 1 described)))
         (kind (if (and reason (equal kind "text")) "unsupported" kind)))
    (list :id (w-emacs-remote-snapshot--id window)
          :kind kind
          :lines (window-total-height window)
          :cells (window-total-width window)
          :rows (nth 0 described)
          :diagram (and reason (w-emacs-remote-snapshot--diagram window))
          :gutter (or (nth 3 described) (cons 0 nil))
          :cursor cursor
          :cursor-type (and cursor
                            (w-emacs-remote-snapshot--cursor-type-name
                             (buffer-local-value
                              'cursor-type (window-buffer window)))))))

(defun w-emacs-remote-snapshot--walk (tree cursor-window)
  "Return (NODE . LEAVES) for TREE, a part of `window-tree'.
TREE is a window, or (DIRECTION EDGES . CHILDREN) where DIRECTION is t for
stacked children and nil for side-by-side children. NODE is a layout node:
\(:id :kind :lines :cells) for a leaf, or (:split KIND :lines :cells :children)
for a split. LEAVES are the leaves in tree order."
  (if (windowp tree)
      (let ((leaf (w-emacs-remote-snapshot--leaf
                   tree "text" (eq tree cursor-window))))
        (cons (list :id (plist-get leaf :id) :kind (plist-get leaf :kind)
                    :lines (plist-get leaf :lines)
                    :cells (plist-get leaf :cells))
              (list leaf)))
    (let ((edges (nth 1 tree))
          (nodes nil)
          (leaves nil))
      (dolist (child (nthcdr 2 tree))
        (let ((walked (w-emacs-remote-snapshot--walk child cursor-window)))
          (push (car walked) nodes)
          (setq leaves (append leaves (cdr walked)))))
      (cons (list :split (if (car tree) "stacked" "side")
                  :lines (- (nth 3 edges) (nth 1 edges))
                  :cells (- (nth 2 edges) (nth 0 edges))
                  :children (nreverse nodes))
            leaves))))

(defun w-emacs-remote-snapshot--mini-leaf (mini cursor-p)
  "Return the leaf for the minibuffer window MINI. Messages and the prefix
hint (such as \"SPC-\") are not in the minibuffer's buffer. They are the echo
area text, `current-message', so that text is sent when no minibuffer input
is active."
  (let ((leaf (w-emacs-remote-snapshot--leaf mini "minibuffer" cursor-p))
        (echo (and (not (active-minibuffer-window)) (current-message))))
    (if (and echo (> (length echo) 0))
        (progn
          (setq leaf (plist-put leaf :rows
                                (w-emacs-remote-snapshot--fit
                                 (w-emacs-remote-snapshot--string-lines
                                  echo (window-total-width mini))
                                 (window-total-height mini))))
          (setq leaf (plist-put leaf :cursor nil))
          (plist-put leaf :cursor-type nil))
      leaf)))

(defun w-emacs-remote-snapshot-take ()
  "Return the selected frame as a plist:
:frame (:cells :lines), :tree (a layout node for the whole frame, with the
minibuffer as the bottom child), and :windows (every leaf, each with :id,
:kind, :lines, :cells, :rows, :cursor (COLUMN . ROW) or nil, and :cursor-type)."
  (let* ((cursor-window (if (window-minibuffer-p)
                            (minibuffer-window)
                          (selected-window)))
         (w-emacs-remote-snapshot--face-cache (make-hash-table :test 'equal))
         (walked (w-emacs-remote-snapshot--walk (car (window-tree))
                                                cursor-window))
         (mini (minibuffer-window))
         (mini-leaf (w-emacs-remote-snapshot--mini-leaf
                     mini (eq mini cursor-window)))
         (mini-node (list :id (plist-get mini-leaf :id) :kind "minibuffer"
                          :lines (plist-get mini-leaf :lines)
                          :cells (plist-get mini-leaf :cells))))
    (list :frame (list :cells (frame-width) :lines (frame-height))
          :tree (list :split "stacked"
                      :lines (frame-height) :cells (frame-width)
                      :children (list (car walked) mini-node))
          :windows (append (cdr walked) (list mini-leaf)))))

;;; Delta

(defun w-emacs-remote-snapshot-messages (snapshot sent &optional features)
  "Return (MESSAGES . NEW-SENT) for one client.
SNAPSHOT is from `w-emacs-remote-snapshot-take'. SENT is what this client
already has: nil for a new client, otherwise the NEW-SENT from the last call.
FEATURES is the list of features the client named in hello. MESSAGES are in
order: faces, layout, lines, gutter, diagrams, cursor. Only changed rows are
sent. A changed layout resends every row and every diagram."
  (let* ((frame (plist-get snapshot :frame))
         (tree (plist-get snapshot :tree))
         (windows (plist-get snapshot :windows))
         (layout (list frame tree))
         (layout-changed (not (equal layout (plist-get sent :layout))))
         (old-rows (if layout-changed nil (plist-get sent :rows)))
         (faces (plist-get sent :faces))
         (next-face (or (plist-get sent :next-face) 0))
         (new-faces nil)
         (new-rows nil)
         (lines-messages nil)
         (gutter-messages nil)
         (new-gutters nil)
         (old-gutters (if layout-changed nil (plist-get sent :gutter)))
         (diagram-messages nil)
         (new-diagrams nil)
         (old-diagrams (if layout-changed nil (plist-get sent :diagrams)))
         (cursor-message nil)
         (new-cursor (plist-get sent :cursor)))
    (cl-flet ((face-id (attributes)
                (or (cdr (assoc attributes faces))
                    (prog1 next-face
                      (push (cons attributes next-face) faces)
                      (push (cons next-face attributes) new-faces)
                      (setq next-face (1+ next-face))))))
      (dolist (window windows)
        (let* ((id (plist-get window :id))
               (rows (plist-get window :rows))
               (old (cdr (assq id old-rows)))
               (wire
                (mapcar (lambda (row)
                          (cons (car row)
                                (mapcar (lambda (run)
                                          (list (nth 0 run) (nth 1 run)
                                                (face-id (nth 2 run))))
                                        (cdr row))))
                        rows))
               (changed (cl-loop for row in rows
                                 for index from 0
                                 unless (equal row (nth index old))
                                 collect index)))
          (push (cons id rows) new-rows)
          (let ((diagram (plist-get window :diagram)))
            (when (and diagram (member "diagram" features))
              (let ((state (list (plist-get diagram :key)
                                 (plist-get diagram :top)
                                 (plist-get diagram :height))))
                (push (cons id state) new-diagrams)
                (unless (equal state (cdr (assq id old-diagrams)))
                  (push (w-emacs-remote-protocol-diagram
                         id (plist-get diagram :key) (plist-get diagram :name)
                         (plist-get diagram :text) (plist-get diagram :top)
                         (plist-get diagram :height))
                        diagram-messages)))))
          (when changed
            (let ((start (car changed))
                  (end (car (last changed))))
              (push (w-emacs-remote-protocol-lines
                     id start (cl-subseq wire start (1+ end)))
                    lines-messages)))
          (let* ((gutter (plist-get window :gutter))
                 (old-gutter (cdr (assq id old-gutters))))
            (push (cons id gutter) new-gutters)
            (when (and gutter (not (equal gutter old-gutter)))
              (push (w-emacs-remote-protocol-gutter
                     id (car gutter)
                     (mapcar (lambda (entry)
                               (list (or (nth 0 entry) "")
                                     (if (nth 1 entry)
                                         (symbol-name (nth 1 entry))
                                       "")
                                     (or (nth 2 entry) "")
                                     (if (nth 3 entry)
                                         (face-id (nth 3 entry))
                                       -1)))
                             (cdr gutter)))
                    gutter-messages)))))
      ;; A window that showed a diagram and no longer does gets a clear message.
      (dolist (entry old-diagrams)
        (unless (assq (car entry) new-diagrams)
          (push (w-emacs-remote-protocol-diagram-clear (car entry))
                diagram-messages)))
      (let ((cursor-window (cl-find-if (lambda (window)
                                         (plist-get window :cursor))
                                       windows)))
        (when cursor-window
          (let ((cell (plist-get cursor-window :cursor))
                (cursor-type (plist-get cursor-window :cursor-type)))
            (setq new-cursor (list (plist-get cursor-window :id)
                                   (car cell) (cdr cell) cursor-type))
            (when (or layout-changed
                      (not (equal new-cursor (plist-get sent :cursor))))
              (setq cursor-message
                    (w-emacs-remote-protocol-cursor
                     (nth 0 new-cursor) (nth 1 new-cursor)
                     (nth 2 new-cursor) (nth 3 new-cursor))))))))
    (cons (append (when new-faces
                    (list (w-emacs-remote-protocol-faces (reverse new-faces))))
                  (when layout-changed
                    (list (w-emacs-remote-protocol-layout frame tree)))
                  (reverse lines-messages)
                  (reverse gutter-messages)
                  (reverse diagram-messages)
                  (when cursor-message (list cursor-message)))
          (list :layout layout
                :faces faces
                :next-face next-face
                :rows (reverse new-rows)
                :cursor new-cursor
                :gutter (reverse new-gutters)
                :diagrams (reverse new-diagrams)))))

(provide 'w-emacs-remote-snapshot)
;;; w-emacs-remote-snapshot.el ends here
