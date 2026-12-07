;;; code-reader-diagram.el --- Show the Mermaid diagram an answer links to -*- lexical-binding: t; -*-

;;; Commentary:

;; An answer to a question can come with a Mermaid diagram.  The engine stores the
;; diagram as a file beside the explanation, and the explanation keeps an Org link:
;;
;;   Diagram: [[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]
;;
;; v on that line renders the file with mmdc (@mermaid-js/mermaid-cli) and shows the
;; picture in the explanation pane, with a key table under it.  + and - zoom, and
;; h, j, k and l move the picture when it is larger than the pane.  q goes back to
;; the explanation.  The explanation buffer is not rebuilt, so its folds and cursor
;; stay.  e opens the Mermaid source, for example after a render error.
;;
;; The picture goes to the render folder under the state directory, never beside the
;; explanation: the engine is the only writer there.  The render runs in a process, so
;; Emacs does not wait for it.  A picture is named by a hash of its source, so it is
;; rendered once and reused.

;;; Code:

(require 'subr-x)
(require 'code-reader-session)
(require 'code-reader-ui)
(require 'code-reader-guide)

;; Defined by code-reader.el, which loads this file after its own settings.
(defvar code-reader-state-directory)

(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-set-initial-state "evil-core" (mode state))

(defcustom code-reader-mermaid-command "mmdc"
  "The Mermaid CLI that renders a diagram, from @mermaid-js/mermaid-cli.
A bare name is looked up in `exec-path'.  A full path works too."
  :type 'string
  :group 'code-reader)

(defcustom code-reader-mermaid-args '("-b" "white")
  "Extra arguments for the Mermaid CLI, after its input and output options.
The default gives a white background.  The scale is set by
`code-reader-diagram-scale'."
  :type '(repeat string)
  :group 'code-reader)

(defcustom code-reader-diagram-scale 2
  "Scale of a rendered picture at zoom 1, passed to the Mermaid CLI as -s.
A zoomed picture is drawn again at a higher scale, so that it stays sharp."
  :type 'integer
  :group 'code-reader)

(defcustom code-reader-diagram-max-pixels 16000000
  "Most pixels that a picture may have when it is drawn sharper for zoom.
It keeps a large diagram from using too much memory when it is zoomed in."
  :type 'integer
  :group 'code-reader)

(defconst code-reader-diagram--link-regexp
  "\\[\\[file:\\([^]\n]+\\)\\]\\(?:\\[\\([^]\n]*\\)\\]\\)?\\]"
  "Match an Org file link.
Group 1 is the file, and group 2 the description when there is one.")

(defconst code-reader-diagram--file-regexp
  "\\`[A-Za-z0-9][A-Za-z0-9-]*\\.mmd\\'"
  "A diagram file name as the engine makes it.
It has no folder part, so it stays in the explanation's folder.")

(defconst code-reader-diagram-zoom-step 1.25
  "Each + or - multiplies the zoom by this factor.")

(defconst code-reader-diagram-zoom-min 0.2
  "The smallest zoom: a fifth of the size that fits the pane.")

(defconst code-reader-diagram-zoom-max 8.0
  "The largest zoom, eight times the size that fits the pane.")

(defconst code-reader-diagram-pan-columns 8
  "Columns that h and l move the picture by.")

(defconst code-reader-diagram-pan-pixels 40
  "Pixels that j and k move the picture by.")

(defconst code-reader-diagram-guide-rows
  '((("q" . "quit the diagram") . ("+" . "zoom in"))
    (("-" . "zoom out") . ("h j k l" . "move the picture"))
    (("e" . "open the Mermaid source") . nil))
  "Rows of the key table under a diagram.  Each cell is (KEY . TEXT), or nil.")

(defvar-local code-reader-diagram--view nil
  "The view whose explanation the diagram belongs to.")

(defvar-local code-reader-diagram--source nil
  "The Mermaid source file that the diagram in this buffer was made from.")

(defvar-local code-reader-diagram--return nil
  "What `q' restores: the explanation buffer, its point and its window start.")

(defvar-local code-reader-diagram--title nil
  "The title of the diagram, from the answer's link.")

(defvar-local code-reader-diagram--picture nil
  "The rendered picture file, or nil when the render failed.")

(defvar-local code-reader-diagram--zoom 1.0
  "Zoom of the picture: 1.0 fits its width to the pane, larger is bigger.")

(defvar-local code-reader-diagram--size nil
  "Pixel size (WIDTH . HEIGHT) of the picture as it is drawn, or nil when unknown.")

(defvar-local code-reader-diagram--scale nil
  "The render scale of the picture on screen.")

(defvar-local code-reader-diagram--logical nil
  "Size (WIDTH . HEIGHT) of the diagram at scale 1, in pixels, or nil when unknown.")

(defvar-local code-reader-diagram--pending nil
  "The render scale of a sharper picture that is being drawn, or nil.")

(defvar-local code-reader-diagram--keys-window nil
  "The window under the picture that shows the key table, when it is shown.")

(defun code-reader-diagram-link-on-line ()
  "Return (FILE . TITLE) for the first diagram link on the current line, or nil.
TITLE is the link's description, or FILE when the link has none."
  (save-excursion
    (let ((line-end (line-end-position))
          found)
      (beginning-of-line)
      (while (and (not found)
                  (re-search-forward code-reader-diagram--link-regexp line-end t))
        (let ((file (match-string-no-properties 1))
              (title (match-string-no-properties 2)))
          (when (string-match-p code-reader-diagram--file-regexp file)
            (setq found (cons file (or title file))))))
      found)))

(defun code-reader-diagram--source-file (view file)
  "Return the full name of the diagram FILE stored beside VIEW's explanation.
Signal a user error when the explanation is not saved or the file is gone."
  (let ((cache (code-reader-view-cache-path view)))
    (unless cache
      (user-error "Code Reader: this explanation is not saved, so its diagrams are not either"))
    (let ((path (expand-file-name file (file-name-directory cache))))
      (unless (file-exists-p path)
        (user-error "Code Reader: the diagram file %s is missing" file))
      path)))

(defun code-reader-diagram--render-directory ()
  "Return the folder where rendered pictures are kept."
  (expand-file-name "render" (expand-file-name code-reader-state-directory)))

(defun code-reader-diagram--render-file (source scale)
  "Return the picture file that the Mermaid file SOURCE renders to at SCALE.
The name is a hash of the source, the scale and the render arguments, so an
edited diagram, a new scale or new arguments get a new picture."
  (let* ((content (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally source)
                    (buffer-string)))
         (digest (secure-hash 'sha256 (concat (format "%S" (list code-reader-mermaid-args scale))
                                              "\n" content))))
    (expand-file-name (concat (substring digest 0 32) ".png")
                      (code-reader-diagram--render-directory))))

(defun code-reader-diagram--finish (process partial picture output callback)
  "Handle the end of the render PROCESS.
On success PARTIAL, the file the CLI wrote, becomes PICTURE.
On failure CALLBACK gets the CLI's message from OUTPUT."
  (when (memq (process-status process) '(exit signal))
    (let ((ok (and (eq (process-status process) 'exit)
                   (zerop (process-exit-status process))
                   (file-exists-p partial)))
          (text (with-current-buffer output (string-trim (buffer-string)))))
      (kill-buffer output)
      (if ok
          (progn
            (rename-file partial picture t)
            (funcall callback picture nil))
        (when (file-exists-p partial)
          (delete-file partial))
        (funcall callback nil (if (string-empty-p text)
                                  "The Mermaid CLI failed without a message."
                                text))))))

(defun code-reader-diagram--render (source scale callback)
  "Render the Mermaid file SOURCE at SCALE, then call CALLBACK.
CALLBACK gets PICTURE and ERROR-TEXT.  On success PICTURE is the file and
ERROR-TEXT is nil.  On failure PICTURE is nil and ERROR-TEXT says what the
Mermaid CLI printed.  A picture rendered before is reused without a process."
  (let ((picture (code-reader-diagram--render-file source scale)))
    (if (file-exists-p picture)
        (funcall callback picture nil)
      (let ((command (executable-find code-reader-mermaid-command)))
        (unless command
          (user-error "Code Reader: %s was not found; install @mermaid-js/mermaid-cli (see the guide)"
                      code-reader-mermaid-command))
        (make-directory (file-name-directory picture) t)
        (let* ((partial (concat (make-temp-name (expand-file-name "tmp-" (file-name-directory picture)))
                                ".png"))
               (output (generate-new-buffer " *code-reader-mermaid*")))
          (make-process
           :name "code-reader-mermaid"
           :buffer output
           :connection-type 'pipe
           :noquery t
           :command (append (list command "-i" source "-o" partial "-s" (number-to-string scale))
                            code-reader-mermaid-args)
           :sentinel (lambda (process _event)
                       (code-reader-diagram--finish process partial picture output callback))))))))

(defun code-reader-diagram--buffer (view)
  "Return VIEW's diagram buffer, made in `code-reader-diagram-mode' when needed."
  (let ((buffer (get-buffer-create
                 (format "*code-reader diagram: %s*"
                         (file-name-nondirectory (code-reader-view-file view))))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'code-reader-diagram-mode)
        (code-reader-diagram-mode))
      (setq code-reader-diagram--view view))
    buffer))

;;; Picture: drawing, zoom and pan

(defun code-reader-diagram--picture-size (picture)
  "Return the pixel size (WIDTH . HEIGHT) of PICTURE.
Return nil when Emacs cannot read the picture."
  (condition-case nil
      (let ((size (image-size (create-image picture 'png nil) t)))
        (when (and (> (car size) 0) (> (cdr size) 0))
          (cons (round (car size)) (round (cdr size)))))
    (error nil)))

(defun code-reader-diagram--logical-size (picture scale)
  "Return the size (WIDTH . HEIGHT) that PICTURE shows at scale 1, or nil.
PICTURE was rendered at SCALE, so its pixel size is divided by SCALE."
  (let ((native (code-reader-diagram--picture-size picture)))
    (when native
      (cons (/ (float (car native)) scale) (/ (float (cdr native)) scale)))))

(defun code-reader-diagram--redraw (buffer window)
  "Draw BUFFER's picture at its zoom, for WINDOW's width, from the top left.
The drawn size is kept in `code-reader-diagram--size', for panning.  It does
not depend on the scale of the picture, so a sharper picture keeps the view."
  (with-current-buffer buffer
    (let* ((inhibit-read-only t)
           (logical code-reader-diagram--logical)
           (fit (if (window-live-p window) (window-body-width window t) 800)))
      (erase-buffer)
      (if logical
          (let* ((base (min (car logical) fit))
                 (width (max 1 (round (* base code-reader-diagram--zoom))))
                 (height (max 1 (round (* (cdr logical) (/ (float width) (car logical)))))))
            (insert-image (create-image code-reader-diagram--picture 'png nil
                                        :width width :height height)
                          code-reader-diagram--title)
            (setq code-reader-diagram--size (cons width height)))
        ;; Emacs cannot read the size, so the picture is fitted and cannot be panned.
        (insert-image (create-image code-reader-diagram--picture 'png nil :max-width fit)
                      code-reader-diagram--title)
        (setq code-reader-diagram--size nil))
      (goto-char (point-min)))))

(defun code-reader-diagram--wanted-scale ()
  "Return the render scale that the current zoom needs, within the pixel limit.
The scale grows with the zoom, so that a zoomed picture is not enlarged on
screen.  A large diagram gets a smaller scale, so that its picture stays within
`code-reader-diagram-max-pixels'.  The scale is never below the base scale."
  (let* ((wanted (max code-reader-diagram-scale
                      (ceiling (* code-reader-diagram-scale code-reader-diagram--zoom))))
         (logical code-reader-diagram--logical)
         (limit (if logical
                    (floor (sqrt (/ (float code-reader-diagram-max-pixels)
                                    (max 1.0 (* (car logical) (cdr logical))))))
                  wanted)))
    (max code-reader-diagram-scale (min wanted limit))))

(defun code-reader-diagram--sharpen ()
  "Render this diagram at the scale the zoom needs, when that is sharper than now.
The render runs in the background.  The current picture stays on screen until
the sharper one is ready, and the view keeps its place when it is swapped in."
  (let* ((buffer (current-buffer))
         (source code-reader-diagram--source)
         (scale (code-reader-diagram--wanted-scale)))
    (when (and code-reader-diagram--picture
               code-reader-diagram--logical
               source
               (file-exists-p source)
               (> scale code-reader-diagram--scale)
               (not (eql scale code-reader-diagram--pending)))
      (setq code-reader-diagram--pending scale)
      (code-reader-diagram--render
       source scale
       (lambda (picture _error-text)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (eql code-reader-diagram--pending scale)
               (setq code-reader-diagram--pending nil))
             ;; Only the diagram that asked may replace the picture on screen.
             (when (and picture
                        (equal source code-reader-diagram--source)
                        (> scale code-reader-diagram--scale))
               (setq code-reader-diagram--picture picture
                     code-reader-diagram--scale scale)
               (let ((window (get-buffer-window buffer)))
                 (when window
                   (code-reader-diagram--redraw buffer window)))))))))))

(defun code-reader-diagram--reset-scroll (window)
  "Put WINDOW's picture back at its top left."
  (when (window-live-p window)
    (set-window-hscroll window 0)
    (set-window-vscroll window 0 t)))

(defun code-reader-diagram--update-header ()
  "Show the title, and the zoom when there is a picture, in the header line."
  (setq header-line-format
        (concat " " (replace-regexp-in-string "%" "%%" (or code-reader-diagram--title ""))
                (if code-reader-diagram--picture
                    (format "    zoom %d%%" (round (* 100 code-reader-diagram--zoom)))
                  ""))))

(defun code-reader-diagram--zoom-by (factor)
  "Multiply the zoom of this diagram by FACTOR, within the zoom limits."
  (unless code-reader-diagram--picture
    (user-error "Code Reader: there is no picture to zoom"))
  (let ((window (or (get-buffer-window (current-buffer)) (selected-window))))
    (setq code-reader-diagram--zoom
          (min code-reader-diagram-zoom-max
               (max code-reader-diagram-zoom-min (* code-reader-diagram--zoom factor))))
    (code-reader-diagram--redraw (current-buffer) window)
    (code-reader-diagram--reset-scroll window)
    (code-reader-diagram--update-header)
    (code-reader-diagram--sharpen)))

(defun code-reader-diagram-zoom-in ()
  "Make the picture larger."
  (interactive)
  (code-reader-diagram--zoom-by code-reader-diagram-zoom-step))

(defun code-reader-diagram-zoom-out ()
  "Make the picture smaller."
  (interactive)
  (code-reader-diagram--zoom-by (/ 1.0 code-reader-diagram-zoom-step)))

(defun code-reader-diagram--pan (columns pixels)
  "Move the view of the picture by COLUMNS to the right and PIXELS down.
The view stops at the picture's edges, and a picture that fits does not move."
  (let ((window (selected-window))
        (size code-reader-diagram--size))
    (when (and size (eq (window-buffer window) (current-buffer)))
      (let ((max-hscroll (ceiling (max 0 (- (car size) (window-body-width window t)))
                                  (frame-char-width (window-frame window))))
            (max-vscroll (max 0 (- (cdr size) (window-body-height window t)))))
        (set-window-hscroll window (min max-hscroll (max 0 (+ (window-hscroll window) columns))))
        (set-window-vscroll window (min max-vscroll (max 0 (+ (window-vscroll window t) pixels))) t)))))

(defun code-reader-diagram-pan-left ()
  "Move the view of the picture to the left."
  (interactive)
  (code-reader-diagram--pan (- code-reader-diagram-pan-columns) 0))

(defun code-reader-diagram-pan-right ()
  "Move the view of the picture to the right."
  (interactive)
  (code-reader-diagram--pan code-reader-diagram-pan-columns 0))

(defun code-reader-diagram-pan-up ()
  "Move the view of the picture up, so the top of the picture comes into view."
  (interactive)
  (code-reader-diagram--pan 0 (- code-reader-diagram-pan-pixels)))

(defun code-reader-diagram-pan-down ()
  "Move the view of the picture down, so the bottom of the picture comes into view."
  (interactive)
  (code-reader-diagram--pan 0 code-reader-diagram-pan-pixels))

;;; Key table under the picture

(defun code-reader-diagram--key-lines ()
  "Return the key table under a diagram, as lines styled like the key guide."
  (let ((width (+ 2 (apply #'max
                           (mapcar (lambda (row) (length (code-reader-guide--cell-text (car row))))
                                   code-reader-diagram-guide-rows)))))
    (mapcar (lambda (row)
              (concat " " (code-reader-guide--pad (code-reader-guide--cell (car row)) width)
                      "| " (code-reader-guide--cell (cdr row))))
            code-reader-diagram-guide-rows)))

(defun code-reader-diagram--keys-buffer ()
  "Return the buffer that holds the key table of a diagram."
  (let ((buffer (get-buffer-create "*code-reader diagram keys*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity (code-reader-diagram--key-lines) "\n") "\n"))
      (setq-local mode-line-format nil
                  header-line-format nil
                  truncate-lines t
                  buffer-read-only t)
      (goto-char (point-min)))
    buffer))

(defun code-reader-diagram--show-keys (buffer window)
  "Show the key table in a strip under WINDOW, for the diagram in BUFFER.
When the window is too short for the strip, no key table is shown."
  (with-current-buffer buffer
    (unless (window-live-p code-reader-diagram--keys-window)
      (setq code-reader-diagram--keys-window
            (ignore-errors
              ;; One line more than the rows, so the last row never sits on the edge.
              (let ((strip (split-window window (- (1+ (length code-reader-diagram-guide-rows)))
                                         'below))
                    (keys (code-reader-diagram--keys-buffer)))
                (set-window-buffer strip keys)
                ;; Show the top of the table: the window must start at its first line.
                (set-window-start strip (with-current-buffer keys (point-min)) t)
                strip))))))

;;; Showing a diagram

(defun code-reader-diagram--show (view title source return window picture error-text)
  "Show a diagram in WINDOW, or in the selected window when WINDOW is gone.
RETURN is what `q' restores.  PICTURE is the rendered file, or nil with
ERROR-TEXT."
  (let* ((buffer (code-reader-diagram--buffer view))
         (target (if (window-live-p window) window (selected-window))))
    (set-window-buffer target buffer)
    (select-window target)
    (with-current-buffer buffer
      (setq code-reader-diagram--source source
            code-reader-diagram--return return
            code-reader-diagram--title title
            code-reader-diagram--picture picture
            code-reader-diagram--scale (and picture code-reader-diagram-scale)
            code-reader-diagram--logical (and picture
                                              (code-reader-diagram--logical-size
                                               picture code-reader-diagram-scale))
            code-reader-diagram--pending nil
            code-reader-diagram--zoom 1.0
            code-reader-diagram--size nil)
      (if picture
          (code-reader-diagram--redraw buffer target)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "Could not render %s with %s.\n\n%s\n\n"
                          (file-name-nondirectory source) code-reader-mermaid-command error-text)
                  "Press e to open the Mermaid source, or q to go back.\n")
          (goto-char (point-min))))
      (code-reader-diagram--reset-scroll target)
      (code-reader-diagram--update-header))
    (code-reader-diagram--show-keys buffer target)))

;;;###autoload
(defun code-reader-diagram-show-at-point ()
  "Show the diagram that the answer on this line links to, in the explanation pane."
  (interactive)
  (let* ((view (or (code-reader-session-view-of (current-buffer))
                   (user-error "Code Reader: no explanation here")))
         (link (or (code-reader-diagram-link-on-line)
                   (user-error "Code Reader: no diagram on this line")))
         (file (car link))
         (title (cdr link))
         (source (code-reader-diagram--source-file view file))
         (window (or (get-buffer-window (current-buffer)) (selected-window)))
         (return (list (current-buffer) (window-point window) (window-start window))))
    (message "Code Reader: rendering %s..." file)
    (code-reader-diagram--render
     source
     code-reader-diagram-scale
     (lambda (picture error-text)
       (when (buffer-live-p (code-reader-view-explanation-buffer view))
         (code-reader-diagram--show view title source return window picture error-text))))))

(defun code-reader-diagram-back ()
  "Show the explanation again, where it was before the diagram."
  (interactive)
  (let ((return code-reader-diagram--return)
        (view code-reader-diagram--view)
        (strip code-reader-diagram--keys-window)
        (window (selected-window)))
    (when (window-live-p strip)
      (delete-window strip))
    (setq code-reader-diagram--keys-window nil)
    (if (and return (buffer-live-p (car return)))
        (pcase-let ((`(,explanation ,point ,start) return))
          (set-window-buffer window explanation)
          (with-current-buffer explanation
            (set-window-point window (min point (point-max)))
            (set-window-start window (min start (point-max)) t))
          (when (and view (eq (code-reader-view-explanation-buffer view) explanation))
            (code-reader-session-note-explanation view window)))
      (quit-window))))

(defun code-reader-diagram-open-source ()
  "Open the Mermaid source of the diagram here, for example to fix a render error."
  (interactive)
  (if code-reader-diagram--source
      (find-file-other-window code-reader-diagram--source)
    (user-error "Code Reader: no diagram source here")))

(defvar code-reader-diagram-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    map)
  "Keymap for `code-reader-diagram-mode'.")

(define-derived-mode code-reader-diagram-mode special-mode "Code-Reader-Diagram"
  "Major mode for a Mermaid diagram shown in the explanation pane.
+ and - zoom the picture, h, j, k and l move it, q goes back to the
explanation, and e opens the Mermaid source."
  (setq-local truncate-lines t)
  (setq-local cursor-type nil))

(define-key code-reader-diagram-mode-map "q" #'code-reader-diagram-back)
(define-key code-reader-diagram-mode-map "e" #'code-reader-diagram-open-source)
(define-key code-reader-diagram-mode-map "+" #'code-reader-diagram-zoom-in)
(define-key code-reader-diagram-mode-map "-" #'code-reader-diagram-zoom-out)
(define-key code-reader-diagram-mode-map "h" #'code-reader-diagram-pan-left)
(define-key code-reader-diagram-mode-map "j" #'code-reader-diagram-pan-down)
(define-key code-reader-diagram-mode-map "k" #'code-reader-diagram-pan-up)
(define-key code-reader-diagram-mode-map "l" #'code-reader-diagram-pan-right)
(define-key code-reader-explanation-mode-map "v" #'code-reader-diagram-show-at-point)

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'code-reader-diagram-mode 'motion))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'motion code-reader-explanation-mode-map
      "v" #'code-reader-diagram-show-at-point)
    (evil-define-key* 'motion code-reader-diagram-mode-map
      "q" #'code-reader-diagram-back
      "e" #'code-reader-diagram-open-source
      "+" #'code-reader-diagram-zoom-in
      "-" #'code-reader-diagram-zoom-out
      "h" #'code-reader-diagram-pan-left
      "j" #'code-reader-diagram-pan-down
      "k" #'code-reader-diagram-pan-up
      "l" #'code-reader-diagram-pan-right)))

(provide 'code-reader-diagram)
;;; code-reader-diagram.el ends here
