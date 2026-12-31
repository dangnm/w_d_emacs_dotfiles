;;; code-reader-diagram.el --- Show the Mermaid diagram an answer links to -*- lexical-binding: t; -*-

;;; Commentary:

;; An answer to a question can come with a Mermaid diagram.  The engine stores the
;; diagram as a file beside the explanation, and the explanation keeps an Org link:
;;
;;   Diagram: [[file:checkout-url.mmd][Sequence diagram of checkoutUrl]]
;;
;; v on that line renders the file and shows the
;; picture in the explanation pane, with a key table under it.  A click on the
;; link's text does the same: Org would open the file from the wrong folder, so
;; the link is handed to this module instead.  + and - zoom, and
;; h, j, k and l move the picture when it is larger than the pane.  q goes back to
;; the explanation.  The explanation buffer is not rebuilt, so its folds and cursor
;; stay.  e opens the Mermaid source, for example after a render error.  m splits the
;; pane: the explanation goes on top and the picture below, with the key table under
;; the picture.  m in either half shows that half alone again, and q in the picture
;; half closes it.
;;
;; Clicking a part of the picture opens the code behind it.  The engine writes code
;; links into the .mmd file as `%% jump' comment lines, which Mermaid ignores.  Emacs
;; renders the diagram as SVG as well, and reads the positions of its participants,
;; messages and flowchart nodes from that SVG.  A click is matched with the nearest
;; element.  The window that already shows the linked file, or else the source pane
;; beside the explanation, shows that file at the linked line, which may be another
;; project file.
;;
;; The picture goes to the render folder under the state directory, never beside the
;; explanation: the engine is the only writer there.  The render runs in a process, so
;; Emacs does not wait for it.  A picture is named by a hash of its source, so it is
;; rendered once and reused.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'json)
(require 'code-reader-session)
(require 'code-reader-ui)
(require 'code-reader-guide)
(require 'code-reader-diff)

;; Defined by code-reader.el, which loads this file after its own settings.
(defvar code-reader-state-directory)

(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-motion-state "evil-states" ())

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

(defcustom code-reader-diagram-renderer 'auto
  "How a diagram is drawn.
`mmdc' runs the Mermaid CLI in a process, which needs Node.js.  `app' asks the
Android app to draw it in its WebView, which needs nothing else on the device.
`auto' uses `app' on Android and `mmdc' elsewhere."
  :type '(choice (const :tag "Automatic" auto)
                 (const :tag "Mermaid CLI" mmdc)
                 (const :tag "Android app" app))
  :group 'code-reader)

(defconst code-reader-diagram--app-timeout 120
  "Seconds to wait for the Android app to draw a diagram before giving up.")

(defconst code-reader-diagram--app-poll 0.25
  "Seconds between checks for a picture that the Android app has drawn.")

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

(defconst code-reader-diagram-wheel-zoom-step 1.1
  "Each turn of the mouse wheel over the picture multiplies the zoom by this factor.
A smaller step than + and - keeps a trackpad's many small turns from zooming too far.")

(defconst code-reader-diagram-zoom-min 0.2
  "The smallest zoom: a fifth of the size that fits the pane.")

(defconst code-reader-diagram-zoom-max 8.0
  "The largest zoom, eight times the size that fits the pane.")

(defconst code-reader-diagram-pan-columns 8
  "Columns that h and l move the picture by.")

(defconst code-reader-diagram-pan-pixels 40
  "Pixels that j and k move the picture by.")

(defconst code-reader-diagram-hit-tolerance 6
  "How far, in pixels, a click may be from a diagram element and still hit it.")

(defconst code-reader-diagram-guide-rows
  '(((", q" . "quit the diagram") . ("+ / wheel up" . "zoom in"))
    (("- / wheel down" . "zoom out") . ("h j k l / drag" . "move the picture"))
    (("click" . "open the code behind it") . (", e" . "open the Mermaid source"))
    (("0-9" . "type the number of a part") . ("RET" . "open the code of that number"))
    ((", c" . "ask to change the diagram") . (", a" . "ask about the diagram"))
    ((", m" . "split with the explanation") . ("DEL" . "take back a digit"))
    ((", x" . "copy for GitHub") . (", D" . "diff with the main branch"))
    ((", o" . "export saved explanations") . (", i" . "import explanations"))
    ((", h" . "go back to the source") . nil))
  "Rows of the key table under a diagram.  The letter keys come after the comma.
Each cell is (KEY . TEXT), or nil.")

(defvar-local code-reader-diagram--view nil
  "The view whose explanation the diagram belongs to.")

(defvar-local code-reader-diagram--source nil
  "The Mermaid source file that the diagram in this buffer was made from.")

(defvar-local code-reader-diagram--return nil
  "What `, q' restores: the explanation buffer, its point and its window start.")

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

(defvar-local code-reader-diagram--map nil
  "The click map of this diagram: its viewBox, and the shapes of each code link.")

(defvar-local code-reader-diagram--map-error nil
  "Why this diagram has no click map, or nil.")

(defvar-local code-reader-diagram--links nil
  "The code links of this diagram, as plists with their :number.")

(defvar-local code-reader-diagram--typed ""
  "The digits typed so far, for the number of the link to open.")

(defvar-local code-reader-diagram--jumped-file nil
  "The file that the last jump from this picture opened.
A typed number or a click makes a jump.  D marks this file when no explanation
is on screen; see `code-reader-diagram--diff-file'.")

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

(defun code-reader-diagram--svg-file (source)
  "Return the SVG file that the Mermaid file SOURCE renders to.
The name is a hash of the source, so an edited diagram gets a new file."
  (let* ((content (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally source)
                    (buffer-string)))
         (digest (secure-hash 'sha256 (concat "svg\n" content))))
    (expand-file-name (concat (substring digest 0 32) ".svg")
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

(defun code-reader-diagram--run (source picture extra-args callback)
  "Run the Mermaid CLI on SOURCE to make PICTURE, then call CALLBACK.
The extension of PICTURE, .png or .svg, tells the CLI what to write.  EXTRA-ARGS
go after the input and output options.  CALLBACK gets PICTURE and ERROR-TEXT, as
for `code-reader-diagram--render'.  A file made before is reused."
  (if (file-exists-p picture)
      (funcall callback picture nil)
    (let ((command (executable-find code-reader-mermaid-command)))
      (unless command
        (user-error "Code Reader: %s was not found; install @mermaid-js/mermaid-cli (see the guide)"
                    code-reader-mermaid-command))
      (make-directory (file-name-directory picture) t)
      (let* ((partial (concat (make-temp-name (expand-file-name "tmp-" (file-name-directory picture)))
                              (file-name-extension picture t)))
             (output (generate-new-buffer " *code-reader-mermaid*")))
        (make-process
         :name "code-reader-mermaid"
         :buffer output
         :connection-type 'pipe
         :noquery t
         :command (append (list command "-i" source "-o" partial) extra-args)
         :sentinel (lambda (process _event)
                     (code-reader-diagram--finish process partial picture output callback)))))))

(defun code-reader-diagram--backend ()
  "Return the renderer that draws diagrams now: `app' or `mmdc'."
  (pcase code-reader-diagram-renderer
    ('auto (if (eq system-type 'android) 'app 'mmdc))
    (chosen chosen)))

(defun code-reader-diagram--renderer-name ()
  "Return the name of the renderer, for messages."
  (if (eq (code-reader-diagram--backend) 'app) "the Android app" code-reader-mermaid-command))

(defun code-reader-diagram--image-type (picture)
  "Return the Emacs image type of PICTURE, from its file name.
That is `pbm' for a PPM and `png' otherwise."
  (if (string-suffix-p ".ppm" picture) 'pbm 'png))

(defun code-reader-diagram--app-key (source scale)
  "Return the key that names the pictures of the Mermaid file SOURCE at SCALE.
It is a hash of the scale and the source, so an edited diagram gets a new key."
  (let ((content (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally source)
                   (buffer-string))))
    (substring (secure-hash 'sha256 (concat (format "%d\n" scale) content)) 0 32)))

(defun code-reader-diagram--app-request (source scale key)
  "Ask the Android app to draw SOURCE at SCALE under KEY.
The request is a file in the requests folder: the scale on the first line,
then the source.  It is written under another name first, so the app never
reads a partial request.  An error the app left for KEY is removed, so the
draw is tried again."
  (let* ((folder (code-reader-diagram--render-directory))
         (requests (expand-file-name "requests" folder))
         (request (expand-file-name (concat key ".req") requests))
         (temp (concat request ".tmp"))
         (error-file (expand-file-name (concat key ".err") folder)))
    (make-directory requests t)
    (when (file-exists-p error-file)
      (delete-file error-file))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert (format "%d\n" scale))
      (insert-file-contents-literally source)
      (write-region nil nil temp nil 'silent))
    (rename-file temp request t)))

(defun code-reader-diagram--app-render (source scale extension callback)
  "Have the Android app draw SOURCE at SCALE, then call CALLBACK.
The output is a file in the render folder, named by the key and EXTENSION (.ppm
for a picture, .svg for the SVG).  CALLBACK gets that file and ERROR-TEXT, as
`code-reader-diagram--render' does.  An output drawn before is used without a
request.  Emacs checks every `code-reader-diagram--app-poll' seconds until the
app writes the output or an error, or until the timeout."
  (let* ((folder (code-reader-diagram--render-directory))
         (key (code-reader-diagram--app-key source scale))
         (output (expand-file-name (concat key extension) folder))
         (error-file (expand-file-name (concat key ".err") folder))
         (deadline (+ (float-time) code-reader-diagram--app-timeout)))
    (if (file-exists-p output)
        (funcall callback output nil)
      (code-reader-diagram--app-request source scale key)
      (letrec ((check
                (lambda ()
                  (cond
                   ((file-exists-p output) (funcall callback output nil))
                   ((file-exists-p error-file)
                    (funcall callback nil
                             (with-temp-buffer
                               (insert-file-contents error-file)
                               (string-trim (buffer-string)))))
                   ((> (float-time) deadline)
                    (funcall callback nil "the Android app did not draw the diagram in time"))
                   (t (run-at-time code-reader-diagram--app-poll nil check))))))
        (funcall check)))))

(defun code-reader-diagram--file-text (file)
  "Return the text of FILE, decoded as UTF-8."
  (decode-coding-string
   (with-temp-buffer
     (set-buffer-multibyte nil)
     (insert-file-contents-literally file)
     (buffer-string))
   'utf-8))

(defun code-reader-diagram--quote-label (label)
  "Return the arrow label LABEL, with its pipes, in quotes when it needs them.
Mermaid takes a bracket, parenthesis, brace or @ in an unquoted label as the start
of a box or of an animation, so such a label breaks the diagram.  A straight quote
inside the quotes is written as #quot;.  The engine writes these labels in quotes
now, and this covers the diagrams saved before that."
  (let* ((text (substring label 1 -1))
         (inner (and (>= (length text) 2)
                     (string-prefix-p "\"" text) (string-suffix-p "\"" text)
                     (substring text 1 -1)))
         (body (or inner text)))
    (cond ((and inner (not (string-match-p "\"" inner))) label)
          ((not (string-match-p "[][(){}@\"]" body)) label)
          (t (concat "|\"" (replace-regexp-in-string "\"" "#quot;" body t t) "\"|")))))

(defun code-reader-diagram--mermaid-text (text)
  "Return the Mermaid TEXT with its arrow labels and semicolons made safe, outside %% comments.
An arrow label between pipes that has a bracket, parenthesis, brace, @ or quote
is written in quotes, as `code-reader-diagram--quote-label' does.  Each semicolon
is escaped as the entity code #59;.  Mermaid reads a bare semicolon as the end of
a statement, so a label that has one breaks the diagram, while #59; draws the same
character.  A semicolon that ends an entity code such as #quot; is part of the code
and stays.  A code that an earlier escape turned into #quot#59; is written back as
#quot;.  The engine writes diagrams this way now, and this covers the diagrams saved
before that."
  (mapconcat (lambda (line)
               (if (string-prefix-p "%%" (string-trim-left line))
                   line
                 ;; Entity codes already in the line are kept as they are.
                 (let* ((labelled (replace-regexp-in-string
                                   "|[^|]*|" #'code-reader-diagram--quote-label line t t))
                        (repaired (replace-regexp-in-string
                                   "\\(#[A-Za-z0-9_]+\\)#59;" "\\1;" labelled t)))
                   (replace-regexp-in-string
                    "#[A-Za-z0-9_]+;\\|;"
                    (lambda (match) (if (string= match ";") "#59;" match))
                    repaired t t))))
             (split-string text "\n")
             "\n"))

(defun code-reader-diagram--mermaid-input (source)
  "Return the file that is drawn for the Mermaid file SOURCE.
That is SOURCE itself when it needs no repair.  Otherwise it is a copy in the
render folder, named by its text, with its labels and semicolons repaired.  The
saved file is not changed."
  (let* ((text (code-reader-diagram--file-text source))
         (escaped (code-reader-diagram--mermaid-text text)))
    (if (string= text escaped)
        source
      (let ((copy (expand-file-name
                   (concat (substring (secure-hash 'sha256 (encode-coding-string escaped 'utf-8)) 0 32)
                           ".mmd")
                   (code-reader-diagram--render-directory))))
        (unless (file-exists-p copy)
          (make-directory (file-name-directory copy) t)
          (let ((coding-system-for-write 'utf-8))
            (write-region escaped nil copy nil 'silent)))
        copy))))

(defun code-reader-diagram--render (source scale callback)
  "Render the Mermaid file SOURCE at SCALE, then call CALLBACK.
CALLBACK gets PICTURE and ERROR-TEXT.  On success PICTURE is the file and
ERROR-TEXT is nil.  On failure PICTURE is nil and ERROR-TEXT says what the
renderer reported.  A picture rendered before is reused without a process.
The file drawn is `code-reader-diagram--mermaid-input' of SOURCE."
  (let ((input (code-reader-diagram--mermaid-input source)))
    (if (eq (code-reader-diagram--backend) 'app)
        (code-reader-diagram--app-render input scale ".ppm" callback)
      (code-reader-diagram--run input (code-reader-diagram--render-file input scale)
                                (append (list "-s" (number-to-string scale)) code-reader-mermaid-args)
                                callback))))

(defun code-reader-diagram--render-svg (source callback)
  "Render the Mermaid file SOURCE as SVG.  CALLBACK gets SVG and ERROR-TEXT.
The SVG gives the positions of the diagram's parts, for clicks.  The file drawn
is `code-reader-diagram--mermaid-input' of SOURCE."
  (let ((input (code-reader-diagram--mermaid-input source)))
    (if (eq (code-reader-diagram--backend) 'app)
        (code-reader-diagram--app-render input code-reader-diagram-scale ".svg" callback)
      (code-reader-diagram--run input (code-reader-diagram--svg-file input) nil callback))))

(defun code-reader-diagram--buffer-name (view)
  "Return the name of VIEW's diagram buffer."
  (format "*code-reader diagram: %s*" (file-name-nondirectory (code-reader-view-file view))))

(defun code-reader-diagram--existing-buffer (view)
  "Return VIEW's diagram buffer when it exists, else nil.  Creates nothing."
  (get-buffer (code-reader-diagram--buffer-name view)))

(defun code-reader-diagram--buffer (view)
  "Return VIEW's diagram buffer, made in `code-reader-diagram-mode' when needed."
  (let ((buffer (get-buffer-create (code-reader-diagram--buffer-name view))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'code-reader-diagram-mode)
        (code-reader-diagram-mode))
      ;; The key guide hides when the cursor leaves the explanation, so the picture
      ;; runs the guide's hook too.  Otherwise the guide's panel stays on screen.
      (add-hook 'post-command-hook #'code-reader-guide--post-command nil t)
      (setq code-reader-diagram--view view))
    buffer))

;;; Picture: drawing, zoom and pan

(defun code-reader-diagram--picture-size (picture)
  "Return the pixel size (WIDTH . HEIGHT) of PICTURE.
Return nil when Emacs cannot read the picture."
  (condition-case nil
      (let ((size (image-size (create-image picture (code-reader-diagram--image-type picture) nil) t)))
        (when (and (> (car size) 0) (> (cdr size) 0))
          (cons (round (car size)) (round (cdr size)))))
    (error nil)))

(defun code-reader-diagram--logical-size (picture scale)
  "Return the size (WIDTH . HEIGHT) that PICTURE shows at scale 1, or nil.
PICTURE was rendered at SCALE, so its pixel size is divided by SCALE."
  (let ((native (code-reader-diagram--picture-size picture)))
    (when native
      (cons (/ (float (car native)) scale) (/ (float (cdr native)) scale)))))

(defun code-reader-diagram--svg-viewbox-size (svg-file)
  "Return (WIDTH . HEIGHT) of the root element's viewBox in SVG-FILE, or nil.
The sizes are whole pixels, rounded up, as the Android app draws them.  The
file is read as text, not parsed, so this works where libxml is missing, as on
the Android build."
  (when (file-readable-p svg-file)
    (with-temp-buffer
      (insert-file-contents svg-file)
      (goto-char (point-min))
      (when (re-search-forward "<svg\\_>[^>]*" nil t)
        (let ((tag (match-string 0)))
          (when (string-match "viewBox=\"\\([^\"]+\\)\"" tag)
            (let ((numbers (mapcar #'string-to-number
                                   (split-string (match-string 1 tag)
                                                 "[ ,]+" t))))
              (when (and (= (length numbers) 4)
                         (> (nth 2 numbers) 0)
                         (> (nth 3 numbers) 0))
                (cons (ceiling (nth 2 numbers))
                      (ceiling (nth 3 numbers)))))))))))

(defun code-reader-diagram--measure (picture scale)
  "Return (LOGICAL . SCALE) for PICTURE, which was asked for at SCALE, or nil.
LOGICAL is the diagram's size (WIDTH . HEIGHT) at scale 1.  SCALE is the scale
the picture was really drawn at.  The Android app draws a large diagram smaller
than asked, to keep the picture within `code-reader-diagram-max-pixels', and
it writes the diagram's SVG beside the picture.  The SVG's viewBox gives the
size, and the picture's width against that gives the scale.  Any other picture
is taken to be drawn at SCALE."
  (let ((native (code-reader-diagram--picture-size picture)))
    (when native
      (let ((viewbox (and (string-suffix-p ".ppm" picture)
                          (code-reader-diagram--svg-viewbox-size
                           (concat (file-name-sans-extension picture)
                                   ".svg")))))
        (if viewbox
            (cons viewbox (/ (float (car native)) (car viewbox)))
          (cons (code-reader-diagram--logical-size picture scale) scale))))))

(defun code-reader-diagram--largest-scale ()
  "Return the largest scale within the pixel limit for this diagram.
The picture at that scale has no more than `code-reader-diagram-max-pixels'.
It is nil when the size of the diagram is not known."
  (let ((logical code-reader-diagram--logical))
    (when logical
      (sqrt (/ (float code-reader-diagram-max-pixels)
               (max 1.0 (* (car logical) (cdr logical))))))))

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
            (insert-image (create-image code-reader-diagram--picture
                                        (code-reader-diagram--image-type code-reader-diagram--picture) nil
                                        :width width :height height)
                          code-reader-diagram--title)
            (setq code-reader-diagram--size (cons width height)))
        ;; Emacs cannot read the size, so the picture is fitted and cannot be panned.
        (insert-image (create-image code-reader-diagram--picture
                                    (code-reader-diagram--image-type code-reader-diagram--picture) nil
                                    :max-width fit)
                      code-reader-diagram--title)
        (setq code-reader-diagram--size nil))
      (goto-char (point-min))
      ;; The view was set for the picture as it was.  A smaller picture must not keep
      ;; a view past its edge, so the view is kept inside the picture as it is now.
      (when (and (window-live-p window) (eq (window-buffer window) buffer))
        (if code-reader-diagram--size
            (code-reader-diagram--scroll-to
             window
             (* (window-hscroll window) (frame-char-width (window-frame window)))
             (window-vscroll window t))
          (code-reader-diagram--reset-scroll window))))))

(defun code-reader-diagram--refit (frame)
  "Draw again each picture in FRAME, at the width of its window, after a size change.
A picture is drawn for the width of its pane, so a pane that changes size changes
what the picture should show.  Each one is drawn again, and its view kept inside it."
  (dolist (window (window-list frame))
    (let ((buffer (window-buffer window)))
      (when (with-current-buffer buffer
              (and (derived-mode-p 'code-reader-diagram-mode)
                   code-reader-diagram--picture))
        (code-reader-diagram--redraw buffer window)))))

(add-hook 'window-size-change-functions #'code-reader-diagram--refit)

(defun code-reader-diagram--wanted-scale ()
  "Return the render scale that the current zoom needs, within the pixel limit.
The scale grows with the zoom, so that a zoomed picture is not enlarged on
screen.  A large diagram gets a smaller scale, so that its picture stays within
`code-reader-diagram-max-pixels'.  The scale is never below the base scale."
  (let* ((wanted (max code-reader-diagram-scale
                      (ceiling (* code-reader-diagram-scale code-reader-diagram--zoom))))
         (largest (code-reader-diagram--largest-scale))
         (limit (if largest (floor largest) wanted)))
    (max code-reader-diagram-scale (min wanted limit))))

(defun code-reader-diagram--sharpen ()
  "Render this diagram at the scale the zoom needs, when that is sharper than now.
The render runs in the background.  The current picture stays on screen until
the sharper one is ready, and the view keeps its place when it is swapped in.
A zoom past the largest scale that fits the pixel limit gains nothing, so it is
not rendered."
  (let* ((buffer (current-buffer))
         (source code-reader-diagram--source)
         (scale (code-reader-diagram--wanted-scale)))
    (when (and code-reader-diagram--picture
               code-reader-diagram--logical
               source
               (file-exists-p source)
               (> (min scale (code-reader-diagram--largest-scale))
                  (+ code-reader-diagram--scale 0.001))
               (not (eql scale code-reader-diagram--pending)))
      (setq code-reader-diagram--pending scale)
      (code-reader-diagram--render
       source scale
       (lambda (picture _error-text)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (eql code-reader-diagram--pending scale)
               (setq code-reader-diagram--pending nil))
             (let* ((measure (and picture (code-reader-diagram--measure picture scale)))
                    (drawn (if measure (cdr measure) scale)))
               ;; Only the diagram that asked may replace the picture on screen.
               (when (and picture
                          (equal source code-reader-diagram--source)
                          (> drawn (+ code-reader-diagram--scale 0.001)))
                 (setq code-reader-diagram--picture picture
                       code-reader-diagram--scale drawn)
                 (let ((window (get-buffer-window buffer)))
                   (when window
                     (code-reader-diagram--redraw buffer window))))))))))))

(defun code-reader-diagram--reset-scroll (window)
  "Put WINDOW's picture back at its top left."
  (when (window-live-p window)
    (set-window-hscroll window 0)
    (set-window-vscroll window 0 t)))

(defun code-reader-diagram--update-header ()
  "Show the title, the zoom, and any number being typed, in the header line."
  (setq header-line-format
        (concat " " (replace-regexp-in-string "%" "%%" (or code-reader-diagram--title ""))
                (if code-reader-diagram--picture
                    (format "    zoom %d%%" (round (* 100 code-reader-diagram--zoom)))
                  "")
                (if (string-empty-p code-reader-diagram--typed)
                    ""
                  (format "    go to link %s_" code-reader-diagram--typed)))))

(defun code-reader-diagram--zoom-by (factor &optional anchor)
  "Multiply the zoom of this diagram by FACTOR, within the zoom limits.
ANCHOR, when given, is the point of the picture under the pointer, as (X . Y) in
pixels at the current zoom.  That point stays under the pointer.  Without an
ANCHOR the view goes back to the top left."
  (unless code-reader-diagram--picture
    (user-error "Code Reader: there is no picture to zoom"))
  (let* ((window (or (get-buffer-window (current-buffer)) (selected-window)))
         (old-size code-reader-diagram--size)
         (old-hscroll (* (window-hscroll window) (frame-char-width (window-frame window))))
         (old-vscroll (window-vscroll window t)))
    (setq code-reader-diagram--zoom
          (min code-reader-diagram-zoom-max
               (max code-reader-diagram-zoom-min (* code-reader-diagram--zoom factor))))
    (code-reader-diagram--redraw (current-buffer) window)
    (if (and anchor old-size code-reader-diagram--size)
        (let ((view (code-reader-diagram--anchored-scroll
                     old-hscroll old-vscroll anchor old-size code-reader-diagram--size)))
          (code-reader-diagram--scroll-to window (car view) (cdr view)))
      (code-reader-diagram--reset-scroll window))
    (code-reader-diagram--update-header)
    (code-reader-diagram--sharpen)
    (code-reader-diagram--show-last-answer)))

(defun code-reader-diagram-zoom-in ()
  "Make the picture larger."
  (interactive)
  (code-reader-diagram--zoom-by code-reader-diagram-zoom-step))

(defun code-reader-diagram-zoom-out ()
  "Make the picture smaller."
  (interactive)
  (code-reader-diagram--zoom-by (/ 1.0 code-reader-diagram-zoom-step)))

(defun code-reader-diagram--about-file-p (file)
  "Return non-nil when the Org entry at point is a question about diagram FILE.
That is a changed answer whose diagram it is, a question asked under the
diagram's node, or a section question whose node shows the diagram."
  (let ((kind (org-entry-get nil "KIND")))
    (cond ((equal kind "changed_answer")
           (equal (org-entry-get nil "DIAGRAM") file))
          ((equal kind "diagram_question")
           (save-excursion
             (and (org-up-heading-safe)
                  (equal (org-entry-get nil "DIAGRAM") file))))
          ((equal kind "question")
           (save-excursion
             (let ((end (save-excursion (org-end-of-subtree t t) (point))))
               (re-search-forward (format "^[ \t]*:DIAGRAM: %s[ \t]*$" (regexp-quote file)) end t))))
          (t nil))))

(defun code-reader-diagram--last-answer-point (file)
  "Return where the answer to the last question about the diagram FILE begins.
The last question is the one with the latest CREATED time.  Return nil when no
question in the explanation is about FILE."
  (let (best best-created)
    (org-map-entries
     (lambda ()
       (let ((created (org-entry-get nil "CREATED")))
         (when (and created
                    (or (null best-created) (string> created best-created))
                    (code-reader-diagram--about-file-p file))
           (setq best-created created
                 best (save-excursion (org-end-of-meta-data t) (point)))))))
    best))

(defun code-reader-diagram--show-last-answer ()
  "In a split, move the explanation to the answer of the last question about it.
The explanation's point moves to that answer.  The focus stays on the picture.
The full diagram view, and a diagram that no question is about, leave the
explanation as it is."
  (let* ((window (get-buffer-window (current-buffer)))
         (file (and code-reader-diagram--source
                    (file-name-nondirectory code-reader-diagram--source)))
         (explanation (and window file
                           (code-reader-diagram--explanation-beside code-reader-diagram--view window)))
         (target (and explanation
                      (with-current-buffer (window-buffer explanation)
                        (code-reader-diagram--last-answer-point file)))))
    (when target
      (with-selected-window explanation
        (goto-char target)
        (org-reveal)
        (recenter 2)))))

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
        (set-window-vscroll window (min max-vscroll (max 0 (+ (window-vscroll window t) pixels))) t))))
  (code-reader-diagram--show-last-answer))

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

;;; Mouse: the wheel zooms, and a drag moves the picture

(defun code-reader-diagram--anchored-scroll (hpx vpx anchor old-size new-size)
  "Return (HPX . VPX), the view that keeps a point of the picture under the pointer.
HPX and VPX are the view's offsets in pixels before a zoom.  ANCHOR is (X . Y), the
point under the pointer in pixels from the picture's top left, at the old zoom.
OLD-SIZE and NEW-SIZE are the picture's (WIDTH . HEIGHT) before and after the zoom.
The zoom enlarges the anchor by the same factor as the picture, so the view moves
by the part of it that the zoom added."
  (cons (+ hpx (* (car anchor) (- (/ (float (car new-size)) (car old-size)) 1)))
        (+ vpx (* (cdr anchor) (- (/ (float (cdr new-size)) (cdr old-size)) 1)))))

(defun code-reader-diagram--dragged-scroll (scroll start pointer)
  "Return (HPX . VPX), the view after dragging the picture from START to POINTER.
SCROLL is the view's (HPX . VPX) at START.  START and POINTER are (X . Y) in pixels.
The picture follows the pointer, so the view moves the opposite way."
  (cons (- (car scroll) (- (car pointer) (car start)))
        (- (cdr scroll) (- (cdr pointer) (cdr start)))))

(defun code-reader-diagram--clamp-scroll (size window hpx vpx)
  "Return (COLUMNS . PIXELS), the view of a picture of SIZE in WINDOW.
HPX and VPX are how far right and how far down the view should start, in pixels.
The view stops at the picture's edges, and a picture that fits does not move."
  (let ((char (frame-char-width (window-frame window))))
    (cons (min (ceiling (max 0 (- (car size) (window-body-width window t))) char)
               (max 0 (round (/ hpx (float char)))))
          (min (max 0 (- (cdr size) (window-body-height window t)))
               (max 0 (round vpx))))))

(defun code-reader-diagram--scroll-to (window hpx vpx)
  "Show WINDOW's picture from HPX pixels across and VPX pixels down, within its edges."
  (let ((size code-reader-diagram--size))
    (when (and size (eq (window-buffer window) (current-buffer)))
      (let ((target (code-reader-diagram--clamp-scroll size window hpx vpx)))
        (set-window-hscroll window (car target))
        (set-window-vscroll window (cdr target) t)))))

(defun code-reader-diagram--on-event (event function)
  "Call FUNCTION with the window of EVENT, in that window's buffer, if it is a picture.
The pointer may be over a pane that is not selected, so the buffer comes from the
event and not from the selection.  Nothing happens for any other buffer."
  (let ((window (posn-window (event-start event))))
    (when (and (window-live-p window)
               (with-current-buffer (window-buffer window)
                 (derived-mode-p 'code-reader-diagram-mode)))
      (with-current-buffer (window-buffer window)
        (funcall function window)))))

(defun code-reader-diagram--wheel-zoom (event factor)
  "Zoom the picture under EVENT by FACTOR, keeping the point under the pointer."
  (code-reader-diagram--on-event
   event
   (lambda (_window)
     (when code-reader-diagram--picture
       (let* ((position (event-start event))
              (anchor (and (posn-image position) (posn-object-x-y position))))
         (code-reader-diagram--zoom-by factor anchor))))))

(defun code-reader-diagram-wheel-zoom-in (event)
  "Zoom the picture in for a turn of the mouse wheel up."
  (interactive "e")
  (code-reader-diagram--wheel-zoom event code-reader-diagram-wheel-zoom-step))

(defun code-reader-diagram-wheel-zoom-out (event)
  "Zoom the picture out for a turn of the mouse wheel down."
  (interactive "e")
  (code-reader-diagram--wheel-zoom event (/ 1.0 code-reader-diagram-wheel-zoom-step)))

(defvar-local code-reader-diagram--drag nil
  "Where a press on the picture began, as (WINDOW (X . Y) (HPX . VPX)), or nil.
Only where the picture does not follow the pointer (see
`code-reader-diagram--follows-pointer-p'), a drag from there moves the view; see
`code-reader-diagram-drag'.")

(defun code-reader-diagram--select-picture (window)
  "Move the cursor to WINDOW, a picture, from the explanation beside it.
The picture's keys do not select its window by themselves, so without this a press
or a touch on the picture left the cursor in the explanation beside it.  The
explanation's key table goes too, as it does when the picture is drawn."
  (when (and (window-live-p window)
             (not (eq window (selected-window)))
             (with-current-buffer (window-buffer window)
               (derived-mode-p 'code-reader-diagram-mode)))
    (select-window window)
    (code-reader-guide-hide)))

(defun code-reader-diagram--select-pressed (event)
  "Move the cursor to the picture that EVENT was pressed or clicked in."
  (code-reader-diagram--select-picture (posn-window (event-start event))))

(defun code-reader-diagram--follows-pointer-p ()
  "Non-nil where a held mouse-1 moves the picture as the pointer moves.
macOS, Linux and Windows report the moves while the button is held.  Elsewhere,
Android included, a drag is reported only when the button is let go, and that keeps
its behaviour (see `code-reader-diagram-drag')."
  (and (memq system-type '(darwin gnu/linux windows-nt)) t))

(defun code-reader-diagram--follow-pointer (drag)
  "Move the picture with the pointer while mouse-1 is held down, until it is let go.
DRAG is (WINDOW (X . Y) (HPX . VPX)), as the press began.  Emacs reports a drag only
when the button is let go, so the press reads the events itself.  `track-mouse' makes
Emacs report each move as it happens, and the picture moves with each one.  A release
with no move is a click, which opens the code behind the part that was pressed."
  (pcase-let ((`(,window ,start ,scroll) drag)
              (moved nil))
    (track-mouse
      (catch 'released
        (while t
          (let ((event (read-event)))
            (cond
             ((mouse-movement-p event)
              (when (eq (posn-window (event-end event)) window)
                (unless moved
                  (setq moved t)
                  (code-reader-diagram--show-last-answer))
                (let ((target (code-reader-diagram--dragged-scroll
                               scroll start (posn-x-y (event-end event)))))
                  (code-reader-diagram--scroll-to window (car target) (cdr target)))))
             ((memq (car-safe event) '(mouse-1 drag-mouse-1 double-mouse-1 triple-mouse-1))
              ;; The release ends the press.  Emacs reports a release after a move as
              ;; drag-mouse-1, and one without a move as mouse-1, which is a click.
              (unless (or moved (eq (car-safe event) 'drag-mouse-1))
                (code-reader-diagram-click event))
              (throw 'released nil)))))))))

(defun code-reader-diagram-drag-start (event)
  "Start a press on the picture: it moves the picture, or is a click.
On macOS, Linux and Windows the picture follows the pointer until the button is let go
(see `code-reader-diagram--follow-pointer').  Elsewhere the press is only remembered,
and the drag moves the picture when the button is let go (see `code-reader-diagram-drag').
A press with no move is a click, which opens the code behind the part.  The press also
moves the cursor to the picture."
  (interactive "e")
  (code-reader-diagram--select-pressed event)
  (code-reader-diagram--on-event
   event
   (lambda (window)
     (let ((drag (list window
                       (posn-x-y (event-start event))
                       (cons (* (window-hscroll window) (frame-char-width (window-frame window)))
                             (window-vscroll window t)))))
       (if (code-reader-diagram--follows-pointer-p)
           (code-reader-diagram--follow-pointer drag)
         (setq code-reader-diagram--drag drag))))))

(defun code-reader-diagram-drag (event)
  "Move the picture by a drag, which Emacs reports when mouse-1 is let go.
This is the drag where `code-reader-diagram--follows-pointer-p' is nil, so Android keeps
its release-only drag.  In a split the explanation goes to the last answer about the
picture, as it does for zoom and pan."
  (interactive "e")
  (code-reader-diagram--on-event
   event
   (lambda (window)
     (pcase code-reader-diagram--drag
       (`(,start-window ,start ,scroll)
        (when (eq start-window window)
          (let ((target (code-reader-diagram--dragged-scroll
                         scroll start (posn-x-y (event-end event)))))
            (code-reader-diagram--scroll-to window (car target) (cdr target))
            (code-reader-diagram--show-last-answer))))))))

;; A touch on the picture must not start a mouse drag.  touch-screen.el treats a touch
;; on a binding of down-mouse-1 as a mouse drag, and sends one drag-mouse-1 when the
;; finger lifts, so the picture moved once per touch.  Marked as ignored for touch, the
;; command is skipped, and the finger's moves come as touchscreen-scroll events instead.
;; A touch with no move is still a click.  The mouse keeps the binding above.
(put 'code-reader-diagram-drag-start 'ignored-mouse-command t)

(declare-function touch-screen-inhibit-drag "touch-screen" ())

(defun code-reader-diagram-touch-scroll (event)
  "Move the picture as a finger on it moves, once for each move of the finger.
EVENT is a `touchscreen-scroll' event.  Its second element is the pane the touch
began in, and its third and fourth are how far the finger moved since the last
event, in pixels.  The picture follows the finger, so its view moves the other way.
The pane is selected, as a press on the picture selects it."
  (interactive "e")
  (let ((window (nth 1 event)))
    (when (and (window-live-p window)
               (with-current-buffer (window-buffer window)
                 (derived-mode-p 'code-reader-diagram-mode)))
      (code-reader-diagram--select-picture window)
      (with-current-buffer (window-buffer window)
        (let ((hpx (* (window-hscroll window) (frame-char-width (window-frame window))))
              (vpx (window-vscroll window t)))
          (code-reader-diagram--scroll-to
           window (+ hpx (nth 2 event)) (+ vpx (nth 3 event)))
          (code-reader-diagram--show-last-answer))))))

(defun code-reader-diagram-touch-hold (_event)
  "A finger held still on the picture does nothing, and so do its later moves.
Without this, a long press would select the picture, set the mark and beep, and a
move after it would select text instead of moving the picture."
  (interactive "e")
  (touch-screen-inhibit-drag))

;; The app takes a fast one-finger drag for a pan of the frame, unless the drag starts on
;; a window in this list.  The drag then reaches touch-scroll above, and the picture
;; follows the finger.  The app reads the windows from the functions in this hook, once
;; per report (see android-auto-focus.el), and only the selected frame's are used.
(defvar doom-android-auto-focus-keep-touch-functions)

(defun code-reader-diagram--keep-touch-windows ()
  "Return the windows of the selected frame that show a Code Reader picture."
  (seq-filter
   (lambda (window)
     (with-current-buffer (window-buffer window)
       (derived-mode-p 'code-reader-diagram-mode)))
   (window-list nil 'no-minibuf)))

(add-hook 'doom-android-auto-focus-keep-touch-functions #'code-reader-diagram--keep-touch-windows)

;;; Code links: the jump lines in the Mermaid file

(defun code-reader-diagram--normal (text)
  "Return TEXT with each run of whitespace made one space, for comparing labels."
  (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " (or text ""))))

(defun code-reader-diagram--label (text)
  "Return the label TEXT without the number in front of it.
The label \"[3] Caller\" becomes \"Caller\".  The number is what the reader types."
  (replace-regexp-in-string "\\`\\[[0-9]+\\] *" "" (code-reader-diagram--normal text)))

(defun code-reader-diagram--links (source)
  "Return the code links of the Mermaid file SOURCE, as plists.
Each link is (:element TEXT :file FILE :line LINE :number NUMBER).
The links are the `%% jump' comment lines that the engine wrote.  A malformed
line is ignored."
  (let (links)
    (with-temp-buffer
      (insert-file-contents source)
      (goto-char (point-min))
      (while (re-search-forward "^%% jump \\({.*}\\)$" nil t)
        (let ((link (condition-case nil
                        (json-parse-string (match-string 1) :object-type 'plist
                                           :null-object nil :false-object nil)
                      (error nil))))
          (when (and (stringp (plist-get link :element))
                     (stringp (plist-get link :file))
                     (integerp (plist-get link :line)))
            (push (list :element (code-reader-diagram--normal (plist-get link :element))
                        :file (plist-get link :file)
                        :line (plist-get link :line)
                        :number (let ((number (plist-get link :number)))
                                  (and (integerp number) number))
                        :approximate (eq (plist-get link :approximate) t))
                  links)))))
    (nreverse links)))

;;; Code links: positions of the parts, from the SVG

(defconst code-reader-diagram--xml-entities
  '(("amp" . "&") ("lt" . "<") ("gt" . ">") ("quot" . "\"") ("apos" . "'") ("nbsp" . "\u00a0"))
  "The named entities that Mermaid's SVG uses, by name, without the & and the ;.")

(defconst code-reader-diagram--xml-void-elements
  '("area" "base" "br" "col" "embed" "hr" "img" "input" "link" "meta" "param" "source" "track" "wbr")
  "The HTML elements that have no end tag.  Mermaid's HTML labels can hold them.")

(defun code-reader-diagram--decode-entities (text)
  "Return TEXT with its entities decoded, such as &amp;, &#59; and &#x3b;.
An entity that is not known is left as it is."
  (if (not (string-match-p "&" text))
      text
    (replace-regexp-in-string
     "&\\(#[0-9]+\\|#[xX][0-9a-fA-F]+\\|[A-Za-z][A-Za-z0-9]*\\);"
     (lambda (entity)
       (let* ((name (substring entity 1 -1))
              (code (cond ((string-match-p "\\`#[xX]" name)
                           (string-to-number (substring name 2) 16))
                          ((string-prefix-p "#" name)
                           (string-to-number (substring name 1)))))
              (named (cdr (assoc name code-reader-diagram--xml-entities))))
         (cond (named named)
               ((and code (< 0 code #x110000)) (char-to-string code))
               (t entity))))
     text t t)))

(defun code-reader-diagram--parse-xml (text)
  "Return the root element of TEXT, an SVG or XML document, as a tree.
The tree has the shape that libxml gives.  An element is (TAG ATTRS . CHILDREN):
TAG is a symbol, ATTRS an alist of (NAME . VALUE) with symbol names, and
CHILDREN the child elements and strings of text, in order.  Comments, processing
instructions and the DOCTYPE are left out, and so is an end tag with no open
element.  Void HTML elements such as <br> need no end tag.  Return nil when TEXT
has no element.  This reads the SVG where Emacs has no libxml, as on Android."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    ;; STACK holds the open elements, innermost first, each as
    ;; (TAG ATTRS . CHILDREN-REVERSED).
    (let (root stack)
      (let* ((add (lambda (node)
                    (if stack
                        (push node (cddr (car stack)))
                      (unless root (setq root node)))))
             (close-innermost (lambda ()
                                (let ((frame (pop stack)))
                                  (funcall add (cons (car frame)
                                                     (cons (cadr frame) (nreverse (cddr frame))))))))
             (attribute-regexp "[ \t\r\n]+\\([^ \t\r\n/>=]+\\)[ \t\r\n]*=[ \t\r\n]*\\(\"[^\"]*\"\\|'[^']*'\\)"))
        (while (not (eobp))
          (cond
           ((looking-at "<!--")
            (goto-char (or (search-forward "-->" nil t) (point-max))))
           ((looking-at "<!\\[CDATA\\[")
            (let* ((start (match-end 0))
                   (end (search-forward "]]>" nil t)))
              (when stack
                (funcall add (buffer-substring-no-properties start (if end (- end 3) (point-max)))))
              (goto-char (or end (point-max)))))
           ((looking-at "<\\?")
            (goto-char (or (search-forward "?>" nil t) (point-max))))
           ((looking-at "<!")
            (goto-char (or (search-forward ">" nil t) (point-max))))
           ((looking-at "</\\([^ \t\r\n>]+\\)[ \t\r\n]*>")
            (let ((tag (intern (match-string 1)))
                  (end (match-end 0)))
              (goto-char end)
              (when (seq-find (lambda (frame) (eq (car frame) tag)) stack)
                (while (not (eq (car (car stack)) tag))
                  (funcall close-innermost))
                (funcall close-innermost))))
           ((looking-at "<\\([^ \t\r\n/>]+\\)")
            (let ((name (match-string 1))
                  (attrs nil))
              (goto-char (match-end 0))
              (while (looking-at attribute-regexp)
                (let ((attr-name (intern (match-string 1)))
                      (raw (substring (match-string 2) 1 -1))
                      (end (match-end 0)))
                  (push (cons attr-name (code-reader-diagram--decode-entities raw)) attrs)
                  (goto-char end)))
              (skip-chars-forward " \t\r\n")
              (let ((empty (or (looking-at "/")
                               (member (downcase name) code-reader-diagram--xml-void-elements)))
                    (frame (list (intern name) (nreverse attrs))))
                (when (looking-at "/?>")
                  (goto-char (match-end 0)))
                (if empty
                    (funcall add frame)
                  (push frame stack)))))
           (t
            ;; Text runs up to the next "<", which is not part of it unless it starts a tag.
            (let ((start (point)))
              (forward-char 1)
              (if (re-search-forward "<" nil t)
                  (goto-char (match-beginning 0))
                (goto-char (point-max)))
              (when stack
                (funcall add (code-reader-diagram--decode-entities
                              (buffer-substring-no-properties start (point)))))))))
        (while stack
          (funcall close-innermost))
        root))))

(defun code-reader-diagram--svg-root (svg-file)
  "Return the root element of the SVG file SVG-FILE, as (TAG ATTRS . CHILDREN).
libxml reads it when this Emacs has libxml.  Otherwise
`code-reader-diagram--parse-xml' does, so the Android build, which has no
libxml, finds the parts of a diagram too."
  (let ((text (let ((coding-system-for-read 'utf-8))
                (with-temp-buffer
                  (insert-file-contents svg-file)
                  (buffer-string)))))
    (if (not (libxml-available-p))
        (code-reader-diagram--parse-xml text)
      ;; Mermaid's labels are HTML, so they can hold &nbsp; and void tags such as <br>,
      ;; which XML does not know.  Both are made into XML here.
      (setq text (replace-regexp-in-string "&nbsp;" "&#160;" text t t))
      (setq text (replace-regexp-in-string "<\\(br\\|hr\\|wbr\\)\\([^>/]*\\)>" "<\\1\\2/>" text t))
      (with-temp-buffer
        (insert text)
        (let ((parsed (libxml-parse-xml-region (point-min) (point-max))))
          (if (and (consp parsed) (symbolp (car parsed)))
              parsed
            (car parsed)))))))

(defun code-reader-diagram--attr (node name)
  "Return the value of attribute NAME (a symbol) of the SVG element NODE, or nil."
  (cdr (assq name (nth 1 node))))

(defun code-reader-diagram--number (value)
  "Return VALUE, an SVG attribute, as a number; a missing value is 0."
  (if (stringp value) (string-to-number value) 0))

(defun code-reader-diagram--numbers (text)
  "Return the numbers in TEXT, in order."
  (let (numbers (start 0))
    (while (and (stringp text)
                (string-match "[-+]?[0-9]*\\.?[0-9]+\\(?:[eE][-+]?[0-9]+\\)?" text start))
      (push (string-to-number (match-string 0 text)) numbers)
      (setq start (match-end 0)))
    (nreverse numbers)))

(defun code-reader-diagram--translate (node)
  "Return (DX . DY) from NODE's translate(), or (0 . 0) when it has none."
  (let ((transform (code-reader-diagram--attr node 'transform)))
    (if (and (stringp transform)
             (string-match "translate(\\s-*\\([-+0-9.eE]+\\)\\(?:[ ,]+\\([-+0-9.eE]+\\)\\)?" transform))
        (let ((dx (string-to-number (match-string 1 transform)))
              (dy (if (match-string 2 transform) (string-to-number (match-string 2 transform)) 0)))
          (cons dx dy))
      (cons 0 0))))

(defun code-reader-diagram--text-of (node)
  "Return the text inside NODE, its strings joined in order."
  (mapconcat (lambda (child)
               (cond ((stringp child) child)
                     ((consp child) (code-reader-diagram--text-of child))
                     (t "")))
             (cddr node) ""))

(defun code-reader-diagram--pairs (dx dy numbers)
  "Return the points (X . Y) made by NUMBERS taken in pairs, moved by (DX, DY)."
  (let (points)
    (while (cdr numbers)
      (push (cons (+ dx (car numbers)) (+ dy (cadr numbers))) points)
      (setq numbers (cddr numbers)))
    (nreverse points)))

(defun code-reader-diagram--points (node dx dy)
  "Return the points (X . Y) that the drawing NODE covers, moved by (DX, DY).
Shapes are measured from their attributes.  A path is read as its numbers in
pairs.  That is exact for straight-edged shapes, and close for rounded ones."
  (when (consp node)
    (let* ((offset (code-reader-diagram--translate node))
           (ox (+ dx (car offset)))
           (oy (+ dy (cdr offset)))
           (num (lambda (name) (code-reader-diagram--number (code-reader-diagram--attr node name))))
           (own
            (pcase (car node)
              ('rect (let ((x (+ ox (funcall num 'x))) (y (+ oy (funcall num 'y)))
                           (w (funcall num 'width)) (h (funcall num 'height)))
                       (list (cons x y) (cons (+ x w) y) (cons x (+ y h)) (cons (+ x w) (+ y h)))))
              ('foreignObject
               (let ((x (+ ox (funcall num 'x))) (y (+ oy (funcall num 'y)))
                     (w (funcall num 'width)) (h (funcall num 'height)))
                 (list (cons x y) (cons (+ x w) (+ y h)))))
              ('circle (let ((cx (+ ox (funcall num 'cx))) (cy (+ oy (funcall num 'cy)))
                             (r (funcall num 'r)))
                         (list (cons (- cx r) (- cy r)) (cons (+ cx r) (+ cy r)))))
              ('ellipse (let ((cx (+ ox (funcall num 'cx))) (cy (+ oy (funcall num 'cy)))
                              (rx (funcall num 'rx)) (ry (funcall num 'ry)))
                          (list (cons (- cx rx) (- cy ry)) (cons (+ cx rx) (+ cy ry)))))
              ('line (list (cons (+ ox (funcall num 'x1)) (+ oy (funcall num 'y1)))
                           (cons (+ ox (funcall num 'x2)) (+ oy (funcall num 'y2)))))
              ('polygon (code-reader-diagram--pairs
                         ox oy (code-reader-diagram--numbers (code-reader-diagram--attr node 'points))))
              ('path (code-reader-diagram--pairs
                      ox oy (code-reader-diagram--numbers (code-reader-diagram--attr node 'd))))
              (_ nil))))
      (apply #'append own
             (mapcar (lambda (child) (code-reader-diagram--points child ox oy))
                     (cddr node))))))

(defun code-reader-diagram--box (points)
  "Return the box (X0 Y0 X1 Y1) that holds POINTS, or nil when there are none."
  (when points
    (let ((xs (mapcar #'car points))
          (ys (mapcar #'cdr points)))
      (list (apply #'min xs) (apply #'min ys) (apply #'max xs) (apply #'max ys)))))

(defun code-reader-diagram--entries (node dx dy)
  "Return the entries that the SVG element NODE holds, moved by (DX, DY).
An entry is (rect X0 Y0 X1 Y1) for a rectangle, (line X1 Y1 X2 Y2) for a message
line, (text X Y CLASS STRING) for text, or (node ID X0 Y0 X1 Y1) for a
flowchart node."
  (when (consp node)
    ;; The id is read before any other match, because later matches replace the match data.
    (let* ((id (code-reader-diagram--attr node 'id))
           (node-id (and (stringp id)
                         (string-match "flowchart-\\(.+\\)-[0-9]+\\'" id)
                         (match-string 1 id)))
           (offset (code-reader-diagram--translate node))
           (ox (+ dx (car offset)))
           (oy (+ dy (cdr offset)))
           (num (lambda (name) (code-reader-diagram--number (code-reader-diagram--attr node name))))
           (own
            (pcase (car node)
              ('rect (let ((x (+ ox (funcall num 'x))) (y (+ oy (funcall num 'y))))
                       (list (list 'rect x y
                                   (+ x (funcall num 'width)) (+ y (funcall num 'height))))))
              ('line (let ((class (or (code-reader-diagram--attr node 'class) "")))
                       (when (string-match-p "messageLine" class)
                         (list (list 'line
                                     (+ ox (funcall num 'x1)) (+ oy (funcall num 'y1))
                                     (+ ox (funcall num 'x2)) (+ oy (funcall num 'y2)))))))
              ('text (list (list 'text (+ ox (funcall num 'x)) (+ oy (funcall num 'y))
                                 (or (code-reader-diagram--attr node 'class) "")
                                 (code-reader-diagram--text-of node))))
              ('g (when node-id
                    (let ((box (code-reader-diagram--box (code-reader-diagram--points node dx dy))))
                      (when box
                        (list (cons 'node (cons node-id box)))))))
              (_ nil))))
      (apply #'append own
             (mapcar (lambda (child) (code-reader-diagram--entries child ox oy))
                     (cddr node))))))

(defun code-reader-diagram--box-distance (x0 y0 x1 y1 x y)
  "Return the distance from (X, Y) to the box X0 Y0 X1 Y1, or 0 inside it."
  (let ((dx (max 0 (- x0 x) (- x x1)))
        (dy (max 0 (- y0 y) (- y y1))))
    (sqrt (+ (* dx dx) (* dy dy)))))

(defun code-reader-diagram--actor-shapes (x y rects)
  "Return the boxes of the participant rectangles that hold the label at (X, Y).
When no rectangle holds the label, the nearest one within 40 units is used."
  (let* ((scored (mapcar (lambda (rect)
                           (cons (apply #'code-reader-diagram--box-distance
                                        (append (cdr rect) (list x y)))
                                 rect))
                         rects))
         (inside (seq-filter (lambda (entry) (zerop (car entry))) scored)))
    (if inside
        (mapcar (lambda (entry) (cons 'box (cddr entry))) inside)
      (let ((nearest (car (sort (copy-sequence scored) (lambda (a b) (< (car a) (car b)))))))
        (when (and nearest (<= (car nearest) 40))
          (list (cons 'box (cddr nearest))))))))

(defun code-reader-diagram--message-shape (x y text lines)
  "Return the box of the message whose label is at (X, Y), or nil.
The box holds the label and the arrow nearest to it, among LINES, which are
message lines (line X1 Y1 X2 Y2).  TEXT is the label, to size the box."
  (let (best)
    (dolist (line lines)
      (let ((distance (abs (- (/ (+ (nth 2 line) (nth 4 line)) 2.0) y))))
        (when (and (<= distance 40) (or (null best) (< distance (car best))))
          (setq best (cons distance line)))))
    (when best
      (let* ((line (cdr best))
             (ly (/ (+ (nth 2 line) (nth 4 line)) 2.0))
             (x0 (min (nth 1 line) (nth 3 line) x))
             (x1 (max (nth 1 line) (nth 3 line) (+ x (* 7 (length text)))))
             (y0 (- (min y ly) 14))
             (y1 (+ (max y ly) 6)))
        (list 'box x0 y0 x1 y1)))))

(defun code-reader-diagram--link-shapes (entries element)
  "Return the shapes, as (box X0 Y0 X1 Y1), of the part ELEMENT in ENTRIES."
  (let ((rects (seq-filter (lambda (entry) (eq (car entry) 'rect)) entries))
        (lines (seq-filter (lambda (entry) (eq (car entry) 'line)) entries))
        shapes)
    (dolist (entry entries)
      (pcase (car entry)
        ('node (when (equal (nth 1 entry) element)
                 (push (cons 'box (nthcdr 2 entry)) shapes)))
        ('text (when (equal (code-reader-diagram--label (nth 4 entry)) element)
                 (let ((x (nth 1 entry)) (y (nth 2 entry)) (class (nth 3 entry)))
                   (cond ((string-match-p "\\bactor\\b" class)
                          (setq shapes (append (reverse (code-reader-diagram--actor-shapes x y rects))
                                               shapes)))
                         ((string-match-p "messageText" class)
                          (let ((shape (code-reader-diagram--message-shape x y element lines)))
                            (when shape
                              (push shape shapes))))))))))
    (nreverse shapes)))

(defun code-reader-diagram--viewbox (root)
  "Return (X Y WIDTH HEIGHT) from the viewBox of the SVG ROOT."
  (let ((numbers (code-reader-diagram--numbers (code-reader-diagram--attr root 'viewBox))))
    (unless (and (= (length numbers) 4) (> (nth 2 numbers) 0) (> (nth 3 numbers) 0))
      (error "the diagram's SVG has no usable viewBox"))
    numbers))

(defun code-reader-diagram--build-map (svg-file links)
  "Return the click map of the SVG file SVG-FILE for the code LINKS.
The map is (:viewbox (X Y WIDTH HEIGHT) :hits ((LINK . SHAPES) ...)).
A link whose element is not in the picture has no hit, and is left out."
  (let* ((root (or (code-reader-diagram--svg-root svg-file)
                   (error "the diagram's SVG could not be read")))
         (viewbox (code-reader-diagram--viewbox root))
         (entries (code-reader-diagram--entries root 0 0))
         (hits (delq nil
                     (mapcar (lambda (link)
                               (let ((shapes (code-reader-diagram--link-shapes
                                              entries (plist-get link :element))))
                                 (and shapes (cons link shapes))))
                             links))))
    (list :viewbox viewbox :hits hits)))

(defun code-reader-diagram--link-at (map x y width height)
  "Return the code link whose part of the picture is under (X, Y), or nil.
X and Y are pixels in the picture as it is drawn, which is WIDTH by HEIGHT.
MAP is a click map from `code-reader-diagram--build-map'."
  (let* ((viewbox (plist-get map :viewbox))
         (vx (nth 0 viewbox))
         (vy (nth 1 viewbox))
         (sx (/ (float width) (nth 2 viewbox)))
         (sy (/ (float height) (nth 3 viewbox)))
         best best-distance)
    (dolist (hit (plist-get map :hits))
      (dolist (shape (cdr hit))
        (let* ((distance (code-reader-diagram--box-distance
                          (* (- (nth 1 shape) vx) sx) (* (- (nth 2 shape) vy) sy)
                          (* (- (nth 3 shape) vx) sx) (* (- (nth 4 shape) vy) sy)
                          x y)))
          (when (and (<= distance code-reader-diagram-hit-tolerance)
                     (or (null best-distance) (< distance best-distance)))
            (setq best (car hit)
                  best-distance distance)))))
    best))

(defun code-reader-diagram--load-map (view source)
  "Keep the code links of the diagram in SOURCE for VIEW's diagram buffer, and make
its click map in the background.  The map goes in only when that buffer still
shows this diagram.  The links are kept at once, so their numbers work before
the picture is measured."
  (let ((buffer (code-reader-diagram--buffer view))
        (links (code-reader-diagram--links source)))
    (with-current-buffer buffer
      (setq code-reader-diagram--links links
            code-reader-diagram--map nil
            code-reader-diagram--map-error nil))
    (when links
      (code-reader-diagram--render-svg
       source
       (lambda (svg error-text)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (equal source code-reader-diagram--source)
               (if svg
                   (condition-case err
                       (setq code-reader-diagram--map (code-reader-diagram--build-map svg links))
                     (error (setq code-reader-diagram--map-error (error-message-string err))))
                 (setq code-reader-diagram--map-error error-text))))))))))

(declare-function code-reader-open "code-reader-commands" ())
(declare-function code-reader-sync-go-to-source-of "code-reader-sync" (view))

(defun code-reader-diagram--explanation-window-p (window)
  "Return non-nil when WINDOW shows a Code Reader explanation."
  (with-current-buffer (window-buffer window)
    (derived-mode-p 'code-reader-explanation-mode)))

(defun code-reader-diagram--explanation-pane (diagram-window)
  "Return the explanation window for the picture in DIAGRAM-WINDOW, or nil.
The window above the picture is preferred, else the first explanation window
on screen.  A window showing any other buffer is never taken over."
  (seq-find #'code-reader-diagram--explanation-window-p
            (delq nil (cons (window-in-direction 'above diagram-window)
                            (window-list nil 'no-minibuf)))))

(defun code-reader-diagram--show-explanation-of (buffer diagram-window)
  "Show the explanation of BUFFER's file in the pane above DIAGRAM-WINDOW.
Nothing changes when no explanation is on screen.  The file's own explanation
buffer goes into that pane, and the file is then opened as `code-reader-open'
opens it: its saved explanation is shown, or the engine writes one when there
is none.  A file whose explanation is already shown, or still being written, is
not asked again."
  (let ((pane (code-reader-diagram--explanation-pane diagram-window)))
    (when pane
      (set-window-buffer pane (code-reader-ui-explanation-buffer
                               (code-reader-session-view-for buffer)))
      (with-current-buffer buffer
        (code-reader-open)))))

(defun code-reader-diagram--code-reader-window-p (window)
  "Return non-nil when WINDOW shows an explanation or a picture, not code."
  (with-current-buffer (window-buffer window)
    (derived-mode-p 'code-reader-explanation-mode 'code-reader-diagram-mode)))

(defun code-reader-diagram--jump-window (view diagram-window buffer)
  "Return the window that a jump from DIAGRAM-WINDOW shows BUFFER in.
In this order: the window that already shows BUFFER; the source pane, which is the
window of the explained file's source wherever it is, so the code window beside the
explanation changes file instead of a new window appearing; the window left of
DIAGRAM-WINDOW, unless that shows an explanation or a picture; or a new window left
of DIAGRAM-WINDOW.  VIEW is the picture's view, used when no explanation is shown."
  (let* ((explained (code-reader-diagram--explained-view-in diagram-window view))
         (source (and explained (code-reader-ui-source-window explained)))
         (left (window-in-direction 'left diagram-window)))
    (or (get-buffer-window buffer)
        source
        (and left (not (code-reader-diagram--code-reader-window-p left)) left)
        (split-window diagram-window nil 'left))))

(defun code-reader-diagram--remember-jump (diagram-window path)
  "Record PATH as the file that a jump from the picture in DIAGRAM-WINDOW opened."
  (with-current-buffer (window-buffer diagram-window)
    (setq-local code-reader-diagram--jumped-file path)))

(defun code-reader-diagram--jump (view diagram-window file line element &optional approximate)
  "Show FILE, a project file, at LINE in the source pane, or the window that shows it.
See `code-reader-diagram--jump-window' for the window.  FILE is relative to VIEW's
project root, or an absolute path.  The line is pulsed so that it can be seen.
ELEMENT names the part of the diagram that was clicked, for the message.  The
explanation pane above the picture is switched to FILE too (see
`code-reader-diagram--show-explanation-of').  The diagram keeps the focus, so the
next click works without a key.  The file is remembered for D (see
`code-reader-diagram--remember-jump')."
  (let* ((path (expand-file-name file (code-reader-view-project-root view)))
         (buffer (if (file-readable-p path)
                     (code-reader-ui-open-file path)
                   (user-error "Code Reader: %s is not readable" file)))
         (target (code-reader-diagram--jump-window view diagram-window buffer))
         (position (with-current-buffer buffer
                     (save-excursion
                       (goto-char (point-min))
                       (forward-line (1- line))
                       (point)))))
    (code-reader-diagram--remember-jump diagram-window path)
    (set-window-buffer target buffer)
    (set-window-point target position)
    (with-selected-window target
      (goto-char position)
      (recenter)
      (when (fboundp 'pulse-momentary-highlight-one-line)
        (pulse-momentary-highlight-one-line position)))
    (code-reader-diagram--show-explanation-of buffer diagram-window)
    (message "Code Reader: %s, line %d%s%s" file line
             (if element (format " (%s)" element) "")
             (if approximate " - approximate, the line of the class it goes into" ""))))

(defun code-reader-diagram-jump-at (x y)
  "Open the code behind the part of the picture at pixel (X, Y)."
  (let ((map code-reader-diagram--map)
        (size code-reader-diagram--size)
        (view code-reader-diagram--view)
        (window (or (get-buffer-window (current-buffer)) (selected-window))))
    (cond ((null map)
           (message "Code Reader: %s"
                    (or code-reader-diagram--map-error
                        "no code links yet, or this diagram has none")))
          ((null size)
           (message "Code Reader: the picture cannot be measured, so its code links are not available"))
          (t
           (let ((link (code-reader-diagram--link-at map x y (car size) (cdr size))))
             (if link
                 (code-reader-diagram--jump view window (plist-get link :file)
                                            (plist-get link :line) (plist-get link :element)
                                            (plist-get link :approximate))
               (message "Code Reader: no code is linked to this part of the diagram")))))))

(defun code-reader-diagram-click (event)
  "Open the code behind the part of the picture that was clicked.
The cursor moves to the picture first, whether or not the click hit an image."
  (interactive "e")
  (code-reader-diagram--select-pressed event)
  (let* ((position (event-start event))
         (image (posn-image position))
         (offset (posn-object-x-y position)))
    (if (and image offset)
        (code-reader-diagram-jump-at (car offset) (cdr offset))
      (message "Code Reader: click on the picture to open its code"))))

;;; Numbers: open a link by typing its number

(defun code-reader-diagram--link-numbers ()
  "Return the numbers of the code links of this diagram."
  (delq nil (mapcar (lambda (link) (plist-get link :number)) code-reader-diagram--links)))

(defun code-reader-diagram--link-numbered (number)
  "Return the code link of this diagram that is numbered NUMBER, or nil."
  (seq-find (lambda (link) (eql (plist-get link :number) number)) code-reader-diagram--links))

(defun code-reader-diagram--open-link (link)
  "Open the code of LINK, a code link of this diagram, from the diagram's window."
  (code-reader-diagram--jump code-reader-diagram--view
                             (or (get-buffer-window (current-buffer)) (selected-window))
                             (plist-get link :file) (plist-get link :line)
                             (plist-get link :element) (plist-get link :approximate)))

(defun code-reader-diagram-type-digit ()
  "Add the digit just typed to the number of the link to open.
A link opens at once when no longer number starts with what is typed, so that 3
opens straight away when there is no 30 to 39.  Otherwise RET opens the number
typed.  A number that no link has starts the typing again."
  (interactive)
  (let* ((digit (number-to-string (- last-command-event ?0)))
         (typed (if (>= (length code-reader-diagram--typed) 2)
                    digit
                  (concat code-reader-diagram--typed digit)))
         (numbers (code-reader-diagram--link-numbers))
         (number (string-to-number typed))
         (exact (code-reader-diagram--link-numbered number))
         (longer (seq-some (lambda (other)
                             (and (> other number) (string-prefix-p typed (number-to-string other))))
                           numbers)))
    (cond ((and exact (not longer))
           (setq code-reader-diagram--typed typed)
           (code-reader-diagram-open-typed))
          ((seq-some (lambda (other) (string-prefix-p typed (number-to-string other))) numbers)
           (setq code-reader-diagram--typed typed)
           (code-reader-diagram--update-header))
          (t
           (setq code-reader-diagram--typed "")
           (code-reader-diagram--update-header)
           (message "Code Reader: no link is numbered %s" typed)))))

(defun code-reader-diagram-open-typed ()
  "Open the code of the link whose number was typed, then clear the number."
  (interactive)
  (let* ((typed code-reader-diagram--typed)
         (link (and (not (string-empty-p typed))
                    (code-reader-diagram--link-numbered (string-to-number typed)))))
    (setq code-reader-diagram--typed "")
    (code-reader-diagram--update-header)
    (cond (link (code-reader-diagram--open-link link))
          ((string-empty-p typed)
           (message "Code Reader: type the number of a part of the diagram, then RET"))
          (t (message "Code Reader: no link is numbered %s" typed)))))

(defun code-reader-diagram-delete-digit ()
  "Remove the last digit typed for a link number."
  (interactive)
  (when (> (length code-reader-diagram--typed) 0)
    (setq code-reader-diagram--typed (substring code-reader-diagram--typed 0 -1)))
  (code-reader-diagram--update-header))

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

(defconst code-reader-diagram--keys-buffer-name "*code-reader diagram keys*"
  "Name of the buffer that holds the key table under a picture.")

(defun code-reader-diagram--keys-buffer ()
  "Return the buffer that holds the key table of a diagram."
  (let ((buffer (get-buffer-create code-reader-diagram--keys-buffer-name)))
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
A strip that is there already shows the key table again, so a question box in
it goes away.  When the window is too short for the strip, no table is shown."
  (with-current-buffer buffer
    (when (window-live-p code-reader-diagram--keys-window)
      (set-window-buffer code-reader-diagram--keys-window (code-reader-diagram--keys-buffer)))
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

(defun code-reader-diagram--picture-window-p (window)
  "Return non-nil when WINDOW is live and shows a picture."
  (and (window-live-p window)
       (with-current-buffer (window-buffer window)
         (derived-mode-p 'code-reader-diagram-mode))))

(defun code-reader-diagram--show (view title source return window picture error-text
                                       &optional keep-view)
  "Show a diagram in WINDOW, or in the selected window when WINDOW is gone.
RETURN is what `, q' restores.  PICTURE is the rendered file, or nil with
ERROR-TEXT.  KEEP-VIEW says what is kept.  When it is t, the picture that is
already shown for SOURCE is drawn again with the zoom it has, and when that picture
is already in WINDOW, its place on screen is kept too.  When it is `carry', the
picture replaces the other picture in WINDOW (see `code-reader-diagram-follow'): the
zoom and the place of that picture are kept, and the cursor and the key guide stay
where they are.  Nothing is drawn for `carry' when WINDOW no longer shows a picture.
Otherwise the picture starts at the top left at zoom 1.0."
  (unless (and (eq keep-view 'carry)
               (not (code-reader-diagram--picture-window-p window)))
    (code-reader-diagram--draw view title source return window picture error-text keep-view)))

(defun code-reader-diagram--draw (view title source return window picture error-text keep-view)
  "Draw a diagram in WINDOW, or in the selected window, as `code-reader-diagram--show' asks."
  (let* ((carry (eq keep-view 'carry))
         (buffer (code-reader-diagram--buffer view))
         (target (if (window-live-p window) window (selected-window)))
         (measure (and picture (code-reader-diagram--measure picture code-reader-diagram-scale)))
         (same (and (eq keep-view t) picture
                    (with-current-buffer buffer
                      (and code-reader-diagram--picture
                           (equal code-reader-diagram--source source)))))
         (zoom (cond (same (with-current-buffer buffer code-reader-diagram--zoom))
                     (carry (with-current-buffer (window-buffer window)
                              code-reader-diagram--zoom))
                     (t 1.0)))
         (in-place (and same (eq (window-buffer target) buffer)))
         (place (and carry (cons (window-hscroll window) (window-vscroll window t)))))
    (set-window-buffer target buffer)
    ;; Showing another buffer can reset the scroll, so the place is put back first.
    (when place
      (set-window-hscroll target (car place))
      (set-window-vscroll target (cdr place) t))
    (unless carry
      (select-window target)
      ;; The picture is the cursor's place now, so the explanation's key guide goes.
      (code-reader-guide-hide))
    (with-current-buffer buffer
      (setq code-reader-diagram--source source
            code-reader-diagram--return return
            code-reader-diagram--title title
            code-reader-diagram--picture picture
            code-reader-diagram--scale (and picture (if measure (cdr measure) code-reader-diagram-scale))
            code-reader-diagram--logical (car measure)
            code-reader-diagram--pending nil
            code-reader-diagram--zoom zoom
            code-reader-diagram--size nil
            code-reader-diagram--map nil
            code-reader-diagram--map-error nil
            code-reader-diagram--links nil
            code-reader-diagram--typed "")
      (if picture
          (code-reader-diagram--redraw buffer target)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "Could not render %s with %s.\n\n%s\n\n"
                          (file-name-nondirectory source) (code-reader-diagram--renderer-name) error-text)
                  "Press e to open the Mermaid source, or q to go back.\n")
          (goto-char (point-min))))
      ;; A picture that is redrawn in its own window keeps its place; the redraw has
      ;; already kept the view inside it.
      (unless (or in-place carry)
        (code-reader-diagram--reset-scroll target))
      (code-reader-diagram--update-header)
      ;; The picture comes back at the base scale, so a kept zoom is sharpened again.
      (when (or same carry)
        (code-reader-diagram--sharpen)))
    (unless carry
      (code-reader-diagram--show-keys buffer target))))

;; The key table goes at the next key.  It is cleared before each command, so the
;; key that comes next, in the picture, in the explanation or in the table itself,
;; takes it away.  A question box in the same window is another buffer, so it stays.

(defun code-reader-diagram--key-table-windows ()
  "Return the windows in this frame that show a key table under a picture."
  (let ((buffer (get-buffer code-reader-diagram--keys-buffer-name)))
    (and buffer (get-buffer-window-list buffer nil nil))))

(defun code-reader-diagram--clear-key-table ()
  "Delete the windows that show a key table under a picture."
  (dolist (window (code-reader-diagram--key-table-windows))
    (when (window-live-p window)
      (delete-window window))))

(defun code-reader-diagram--pre-command ()
  "Before a command, clear a picture's key table, if the key is typed in Code Reader.
Code Reader means the explanation, its source, the picture and the key table."
  (when (and (code-reader-diagram--key-table-windows)
             (or (derived-mode-p 'code-reader-diagram-mode)
                 (eq (current-buffer) (get-buffer code-reader-diagram--keys-buffer-name))
                 (code-reader-session-view-of (current-buffer))))
    (code-reader--safely "diagram key table"
      (code-reader-diagram--clear-key-table))))

(add-hook 'pre-command-hook #'code-reader-diagram--pre-command)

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
         (return (list (current-buffer) (window-point window) (window-start window)))
         ;; In a split the picture takes the pane below the explanation, which stays.
         (target (or (code-reader-diagram--window view) window)))
    (message "Code Reader: rendering %s..." file)
    (code-reader-diagram--render-into view title source return target)))

(defun code-reader-diagram--render-into (view title source return window &optional keep-view)
  "Draw the diagram SOURCE of VIEW and show it in WINDOW, as `code-reader-diagram--show' does.
TITLE names it, and RETURN is what `, q' restores.  The file is read again when it is
drawn, so the picture shows the source as it is now.  KEEP-VIEW is passed to
`code-reader-diagram--show'."
  (code-reader-diagram--render
   source
   code-reader-diagram-scale
   (lambda (picture error-text)
     (when (buffer-live-p (code-reader-view-explanation-buffer view))
       (code-reader-diagram--show view title source return window picture error-text keep-view)
       (when picture
         (code-reader-diagram--load-map view source))))))

(defun code-reader-diagram--other-picture-window (view)
  "Return the first window in this frame that shows a picture of an explanation other than VIEW's."
  (seq-find (lambda (window)
              (and (code-reader-diagram--picture-window-p window)
                   (not (eq (buffer-local-value 'code-reader-diagram--view (window-buffer window))
                            view))))
            (window-list nil 'no-minibuf)))

(defun code-reader-diagram-follow (view)
  "Draw VIEW's first diagram in the picture pane, when that pane shows another explanation.
This runs when VIEW's explanation is loaded or shown.  The diagram is the first link
under VIEW's Changed files list, and the picture keeps the zoom and the place it has,
as `code-reader-show-diagram' keeps them for the same file.  The cursor and the key
guide stay where they are, and `, q' goes back to VIEW's explanation.  Nothing happens
when VIEW's explanation is not on screen, when its list has no diagram, when its
diagram file is not saved, or when no picture pane shows another explanation."
  (let* ((window (code-reader-diagram--other-picture-window view))
         (explanation-window (and window (code-reader-ui-explanation-window view)))
         (explanation (and explanation-window (window-buffer explanation-window)))
         (link (and explanation
                    (with-current-buffer explanation
                      (code-reader-diagram--first-changed-link))))
         (source (and link
                      (condition-case nil
                          (code-reader-diagram--source-file view (car link))
                        (user-error nil)))))
    (when source
      (code-reader-diagram--render-into
       view (nth 1 link) source
       (list explanation (window-point explanation-window) (window-start explanation-window))
       window 'carry))))

(add-hook 'code-reader-session-loaded-functions #'code-reader-diagram-follow)

(defun code-reader-diagram--first-changed-link ()
  "Return (FILE TITLE POSITION) for the first diagram link under the Changed files list.
This buffer must be an explanation.  POSITION is the start of the link's line, and
TITLE is the link's description, or FILE when it has none.  Return nil when the
list has no diagram."
  (let ((heading (code-reader-ui--changed-files-heading)))
    (when heading
      (save-excursion
        (goto-char heading)
        (let ((end (save-excursion (org-end-of-subtree t t) (point)))
              found)
          (while (and (not found)
                      (re-search-forward code-reader-diagram--link-regexp end t))
            (let ((file (match-string-no-properties 1))
                  (title (match-string-no-properties 2)))
              (when (string-match-p code-reader-diagram--file-regexp file)
                (setq found (list file (or title file) (line-beginning-position))))))
          found)))))

(defun code-reader-diagram--restore-explanation (window)
  "Show the explanation in WINDOW, where it was before the diagram.
Return nil, and leave WINDOW as it is, when there is no such place."
  (let ((return code-reader-diagram--return)
        (view code-reader-diagram--view))
    (when (and return (buffer-live-p (car return)))
      (pcase-let ((`(,explanation ,point ,start) return))
        (set-window-buffer window explanation)
        (with-current-buffer explanation
          (set-window-point window (min point (point-max)))
          (set-window-start window (min start (point-max)) t))
        (when (and view (eq (code-reader-view-explanation-buffer view) explanation))
          (code-reader-session-note-explanation view window))
        t))))

(defun code-reader-diagram--window (view)
  "Return the window in this frame that shows VIEW's diagram, or nil."
  (seq-find (lambda (window)
              (with-current-buffer (window-buffer window)
                (and (derived-mode-p 'code-reader-diagram-mode)
                     (eq code-reader-diagram--view view))))
            (window-list nil 'no-minibuf)))

(defun code-reader-diagram--explanation-beside (view window)
  "Return the window that shows VIEW's explanation, when it is not WINDOW."
  (let ((explanation (and view (code-reader-ui-explanation-window view))))
    (and explanation (not (eq explanation window)) explanation)))

(defun code-reader-diagram--close-pane (window)
  "Close WINDOW, a diagram pane, together with the key table under it.
The caller selects another window first when WINDOW is the selected one."
  (with-current-buffer (window-buffer window)
    (let ((strip code-reader-diagram--keys-window))
      (setq code-reader-diagram--keys-window nil)
      (when (window-live-p strip)
        (delete-window strip))))
  (when (window-live-p window)
    (delete-window window)))

(defun code-reader-diagram--split (view window)
  "Put VIEW's explanation above WINDOW, and the diagram below it.
WINDOW shows the diagram now.  The explanation goes back to its place before
the diagram, and the diagram keeps the focus.  The diagram's key table goes
under it.  Nothing changes when WINDOW is too short to split."
  (let ((below (condition-case nil
                   (split-window window nil 'below)
                 (error nil))))
    (unless below
      (user-error "Code Reader: the pane is too short to split"))
    ;; WINDOW keeps the top half, and BELOW, which shows the diagram, the bottom half.
    (unless (code-reader-diagram--restore-explanation window)
      (set-window-buffer window (code-reader-view-explanation-buffer view)))
    (select-window below)
    (code-reader-diagram--show-keys (window-buffer below) below)))

(defun code-reader-diagram-toggle-split ()
  "Split the pane with m, or show one half of the split alone again.
In the picture's half of a split, m shows the picture alone.  In the
explanation's half, m shows the explanation alone and closes the picture.  In
the full explanation, m does nothing."
  (interactive)
  (if (derived-mode-p 'code-reader-diagram-mode)
      (let* ((view code-reader-diagram--view)
             (window (selected-window))
             (explanation-window (code-reader-diagram--explanation-beside view window)))
        (if explanation-window
            (progn
              ;; Remember the explanation's place, so that the next split returns to it.
              (setq code-reader-diagram--return
                    (list (window-buffer explanation-window)
                          (window-point explanation-window)
                          (window-start explanation-window)))
              (delete-window explanation-window))
          (code-reader-diagram--split view window)))
    (let* ((view (code-reader-session-view-of (current-buffer)))
           (diagram-window (and view (code-reader-diagram--window view))))
      (when (and diagram-window (not (eq diagram-window (selected-window))))
        (code-reader-diagram--close-pane diagram-window)))))

(defun code-reader-diagram-back ()
  "Show the explanation again, where it was before the diagram.
In a split, the explanation fills the column and the picture's pane closes."
  (interactive)
  (let* ((window (selected-window))
         (explanation-window (code-reader-diagram--explanation-beside
                              code-reader-diagram--view window)))
    (if explanation-window
        (progn
          (select-window explanation-window)
          (code-reader-diagram--close-pane window))
      (let ((strip code-reader-diagram--keys-window))
        (when (window-live-p strip)
          (delete-window strip))
        (setq code-reader-diagram--keys-window nil)
        (unless (code-reader-diagram--restore-explanation window)
          (quit-window))))))

(defun code-reader-diagram--ask-box (kind after)
  "Show the question box for this diagram in the key table's strip.
KIND is \"change\", to ask the agent to change the diagram, or \"question\", to
ask about it and leave it as it is.  AFTER is called with the diagram's buffer
and the engine's answer.  The question box replaces the key table."
  (let* ((asking (equal kind "question"))
         (verb (if asking "ask about" "change"))
         (view code-reader-diagram--view)
         (buffer (current-buffer))
         (source code-reader-diagram--source))
    (unless (and view source)
      (user-error "Code Reader: there is no diagram to %s here" verb))
    (unless (code-reader-view-explanation-key view)
      (user-error "Code Reader: there is no explanation to %s the diagram in" verb))
    ;; Leave visual or operator state, so no region stays highlighted behind the question box.
    (when (bound-and-true-p evil-local-mode)
      (evil-motion-state))
    (code-reader-diagram--show-keys buffer (or (get-buffer-window buffer) (selected-window)))
    (unless (window-live-p code-reader-diagram--keys-window)
      (user-error "Code Reader: the window is too short for the question box"))
    (code-reader-chat-ask-diagram
     view code-reader-diagram--keys-window
     (list :diagram (file-name-nondirectory source)
           :kind kind
           :after (lambda (event) (funcall after buffer event))
           :cancel (lambda () (code-reader-diagram--close-ask buffer))))))

(defun code-reader-diagram--close-ask (buffer)
  "Close the question box in the key table's strip, and show the key table again.
The picture of the diagram in BUFFER keeps the focus."
  (let ((picture (get-buffer-window buffer)))
    (code-reader-diagram--show-keys buffer (or picture (selected-window)))
    (when (window-live-p picture)
      (select-window picture))))

(defun code-reader-diagram-change ()
  "Ask the agent to change this diagram.  The question box replaces the key table."
  (interactive)
  (code-reader-diagram--ask-box "change" #'code-reader-diagram--after-change))

(defun code-reader-diagram-ask ()
  "Ask a question about this diagram.  The diagram is not changed: the answer
is added under it in the explanation.  The question box replaces the key table."
  (interactive)
  (code-reader-diagram--ask-box "question" #'code-reader-diagram--after-question))

(defun code-reader-diagram--after-question (_buffer _event)
  "Say that the answer to a question about a diagram is in the explanation.
The diagram is not drawn again, as a question does not change it.  The answer is
in the explanation whether or not the diagram is still open."
  (message "Code Reader: answer added under the diagram"))

(defun code-reader-diagram--after-change (buffer event)
  "Draw the diagram in BUFFER again after the agent answered, and bring keys back.
EVENT is the engine's answer.  A change that gave no valid diagram leaves the
picture as it was."
  (when (buffer-live-p buffer)
    (let ((answer (car (split-string (or (plist-get event :answer) "") "\n" t)))
          (changed (plist-get event :diagrams)))
      (code-reader-diagram--reopen buffer)
      (message "Code Reader: %s%s" (if changed "" "no change to the diagram. ") (or answer "")))))

(defun code-reader-diagram--reopen (buffer)
  "Render the diagram of BUFFER again from its file, in the window that shows it."
  (with-current-buffer buffer
    (let ((window (get-buffer-window buffer))
          (view code-reader-diagram--view)
          (source code-reader-diagram--source)
          (title code-reader-diagram--title)
          (return code-reader-diagram--return))
      (when (and window source)
        (code-reader-diagram--render
         source code-reader-diagram-scale
         (lambda (picture error-text)
           (when (buffer-live-p buffer)
             (code-reader-diagram--show view title source return window picture error-text)
             (when picture
               (code-reader-diagram--load-map view source)))))))))

(defun code-reader-diagram-open-source ()
  "Open the Mermaid source of the diagram here, for example to fix a render error."
  (interactive)
  (if code-reader-diagram--source
      (find-file-other-window code-reader-diagram--source)
    (user-error "Code Reader: no diagram source here")))

;;; Diff with the main branch

(defun code-reader-diagram--explained-view-in (window fallback)
  "Return the view of the explanation shown beside WINDOW, or FALLBACK when none is.
The explanation on screen decides it, because a jump to another file switches that
explanation to the jumped file."
  (let ((pane (code-reader-diagram--explanation-pane window)))
    (or (and pane (code-reader-session-view-of (window-buffer pane)))
        fallback)))

(defun code-reader-diagram--explained-view ()
  "Return the view of the file that this picture's explanation is about, or nil.
Without an explanation on screen, the picture's own view is used."
  (code-reader-diagram--explained-view-in
   (or (get-buffer-window (current-buffer)) (selected-window))
   code-reader-diagram--view))

(defun code-reader-diagram--diff-file (window)
  "Return the file that D marks for the picture shown in WINDOW, or nil.
The explanation on screen decides it, because a jump to another file switches
that explanation to the jumped file.  With no explanation on screen, the file
that the last jump from this picture opened decides it, whether by a typed
number or a click.  Otherwise the picture's own file is used, though one
picture can serve several explanations."
  (let ((view (code-reader-diagram--explained-view-in window nil)))
    (cond (view (code-reader-view-file view))
          (code-reader-diagram--jumped-file)
          (code-reader-diagram--view (code-reader-view-file code-reader-diagram--view)))))

(defun code-reader-diagram-toggle-diff ()
  "Mark the changes of the file that D picks for this picture.
See `code-reader-diagram--diff-file'.  The file's buffer is found among all
live buffers.  When the marks are shown and no window shows the file, it is
shown in the window that a jump would use.  A second press unmarks it.
See `code-reader-diff.el'."
  (interactive)
  (let* ((window (or (get-buffer-window (current-buffer)) (selected-window)))
         (file (code-reader-diagram--diff-file window))
         (buffer (or (and file (find-buffer-visiting file))
                     (user-error "Code Reader: open the file to mark its changes")))
         (shown (code-reader-diff-toggle buffer)))
    ;; The explanation's section headings follow the marks: coloured when shown, plain when not.
    (code-reader-ui-mark-changed-sections (code-reader-session-view-of buffer))
    (when (and shown (not (get-buffer-window buffer)))
      (set-window-buffer (code-reader-diagram--jump-window nil window buffer) buffer))
    shown))

(defun code-reader-diagram-go-to-source ()
  "Go to the source of this picture's explanation, wherever its window is.
`, h' does this in the picture."
  (interactive)
  (code-reader-sync-go-to-source-of
   (or (code-reader-diagram--explained-view)
       (user-error "Code Reader: this picture has no source"))))

;;; Export for GitHub

(declare-function code-reader-commands--copy-to-clipboard "code-reader-commands" (text))

(defcustom code-reader-diagram-gh-program "gh"
  "The GitHub CLI, used to find the pull request that holds a diagram's commit."
  :type 'string
  :group 'code-reader)

(defun code-reader-diagram--commit-in-path (source)
  "Return the commit whose folder holds the Mermaid SOURCE, or nil.
A diagram of the Changed files list is kept in the folder of its commit."
  (when (string-match "/commits/\\([0-9a-f]\\{40\\}\\)/" source)
    (match-string 1 source)))

(defun code-reader-diagram--git (root &rest args)
  "Return the output of git ARGS in ROOT, trimmed, or nil when git fails."
  (with-temp-buffer
    (when (eq 0 (ignore-errors (apply #'call-process "git" nil t nil "-C" root args)))
      (let ((output (string-trim (buffer-string))))
        (and (not (string-empty-p output)) output)))))

(defun code-reader-diagram--github-repo-from-url (url)
  "Return (OWNER . REPO) for the GitHub repository at URL, or nil.
URL may be an SSH or an HTTPS address, with or without the .git suffix."
  (when (and url (string-match "github\\.com[:/]\\([^/]+\\)/\\(.+?\\)\\(\\.git\\)?/?\\'" url))
    (cons (match-string 1 url) (match-string 2 url))))

(defun code-reader-diagram--github-repo (root)
  "Return (OWNER . REPO) for the GitHub origin of the project ROOT, or nil."
  (code-reader-diagram--github-repo-from-url
   (code-reader-diagram--git root "remote" "get-url" "origin")))

(defun code-reader-diagram--pull-request-number (owner repo sha)
  "Return the number of the pull request that holds commit SHA, or nil.
An open pull request comes first.  Without one, the first listed is used.
A failed GitHub CLI call, or a commit in no pull request, gives nil."
  (let ((output (with-temp-buffer
                  (when (eq 0 (ignore-errors
                                (call-process code-reader-diagram-gh-program nil t nil "api"
                                              (format "repos/%s/%s/commits/%s/pulls" owner repo sha)
                                              "--jq" ".[] | \"\\(.state) \\(.number)\"")))
                    (buffer-string)))))
    (when output
      (let* ((rows (delq nil (mapcar (lambda (line)
                                       (let ((text (string-trim line)))
                                         (when (string-match "\\`\\([a-z]+\\) \\([0-9]+\\)\\'" text)
                                           (cons (match-string 1 text) (match-string 2 text)))))
                                     (split-string output "\n" t))))
             (row (or (assoc "open" rows) (car rows))))
        (cdr row)))))

(defun code-reader-diagram--ask-pull-request (sha)
  "Ask for the number of the pull request of commit SHA.
Return the number as a string."
  (let ((text (string-trim (read-string (format "Pull request number for commit %s: "
                                                 (substring sha 0 7))))))
    (unless (string-match-p "\\`[0-9]+\\'" text)
      (user-error "Code Reader: no pull request number, so nothing was copied"))
    text))

(defun code-reader-diagram--github-flowchart-p (text)
  "Return non-nil when the Mermaid TEXT is a flowchart.
Only a flowchart takes the click links that GitHub draws here.  Blank, comment
and directive lines may come before the diagram type, as the %%{init} line that
sets the ELK layout does."
  (string-match-p "\\`\\(?:[ \t]*\\(?:%%.*\\)?\n\\)*[ \t]*\\(?:flowchart\\|graph\\)\\_>" text))

(defun code-reader-diagram--github-clicks (links owner repo number)
  "Return one Mermaid click line for each element of LINKS.
Each line opens the diff of the link's file in pull request NUMBER.
GitHub names a file's diff with diff- and the SHA-256 of its path.
An element that is not a node name gets no line.  The first link of an
element is the one kept."
  (let (seen clicks)
    (dolist (link links)
      (let ((element (plist-get link :element))
            (file (plist-get link :file)))
        (when (and (string-match-p "\\`[A-Za-z][A-Za-z0-9_]*\\'" element)
                   (not (member element seen)))
          (push element seen)
          (push (format "click %s href \"https://github.com/%s/%s/pull/%s/changes#diff-%s\" \"Open %s diff\""
                        element owner repo number (secure-hash 'sha256 file)
                        (string-replace "\"" "'" (file-name-nondirectory file)))
                clicks))))
    (nreverse clicks)))

(defun code-reader-diagram--github-markdown (source owner repo number)
  "Return the Mermaid SOURCE as a GitHub mermaid block.
Click links to pull request NUMBER are added to a flowchart.  The text is
the one the diagram is drawn from, with its semicolons escaped, and the
%% jump lines stay."
  (let* ((body (string-trim-right (code-reader-diagram--mermaid-text
                                   (code-reader-diagram--file-text source))))
         (clicks (when (code-reader-diagram--github-flowchart-p body)
                   (code-reader-diagram--github-clicks
                    (code-reader-diagram--links source) owner repo number))))
    (concat "```mermaid\n" body "\n"
            (mapconcat (lambda (line) (concat line "\n")) clicks "")
            "```\n")))

(defun code-reader-diagram-export-github ()
  "Copy this diagram for GitHub, as a mermaid block.
Each element with a code link gets a click link to its file's diff in the
pull request of the diagram's commit.  That pull request is looked up from
the commit with the GitHub CLI, and asked for when the commit is in none.
The text goes to the kill ring and the clipboard."
  (interactive)
  (let* ((source code-reader-diagram--source)
         (view code-reader-diagram--view)
         (root (and view (code-reader-view-project-root view))))
    (unless source (user-error "Code Reader: no diagram source here"))
    (unless root (user-error "Code Reader: this diagram has no project"))
    (let* ((sha (or (code-reader-diagram--commit-in-path source)
                    (code-reader-diagram--git root "rev-parse" "--verify" "-q" "HEAD^{commit}")
                    (user-error "Code Reader: cannot find the commit of this diagram")))
           (repo (or (code-reader-diagram--github-repo root)
                     (user-error "Code Reader: the origin of this project is not a GitHub repository")))
           (number (or (code-reader-diagram--pull-request-number (car repo) (cdr repo) sha)
                       (code-reader-diagram--ask-pull-request sha)))
           (markdown (code-reader-diagram--github-markdown source (car repo) (cdr repo) number))
           (links (cl-count-if (lambda (line) (string-prefix-p "click " line))
                               (split-string markdown "\n"))))
      (kill-new markdown)
      (code-reader-commands--copy-to-clipboard markdown)
      (message "Code Reader: diagram copied for GitHub (pull request %s, %d link%s%s)"
               number links (if (= links 1) "" "s")
               (if (code-reader-diagram--github-flowchart-p
                    (code-reader-diagram--file-text source))
                   ""
                 ", no links: GitHub takes them only in a flowchart")))))

(defvar code-reader-diagram-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    map)
  "Keymap for `code-reader-diagram-mode'.")

(define-derived-mode code-reader-diagram-mode special-mode "Code-Reader-Diagram"
  "Major mode for a Mermaid diagram shown in the explanation pane.
Click a part of the picture to open its code.  + and - zoom the picture, and so
does the mouse wheel, keeping the point under the pointer.  h, j, k and l move
the picture, and so does a drag with the mouse or a finger.  Digits and RET open a numbered
part, and DEL takes back a digit.  The other keys come after a comma, which
shows the key guide: , q goes back to the explanation, , e opens the Mermaid
source, , m splits the pane with the explanation above the picture, , a asks
about the diagram, , c asks to change it, , x copies it for GitHub, , D diffs it
with the main branch, , o and , i export and import the explanations, and , h
goes to the source."
  (setq-local truncate-lines t)
  (setq-local cursor-type nil))

(define-key code-reader-diagram-mode-map "+" #'code-reader-diagram-zoom-in)
(define-key code-reader-diagram-mode-map "-" #'code-reader-diagram-zoom-out)
(define-key code-reader-diagram-mode-map "h" #'code-reader-diagram-pan-left)
(define-key code-reader-diagram-mode-map "j" #'code-reader-diagram-pan-down)
(define-key code-reader-diagram-mode-map "k" #'code-reader-diagram-pan-up)
(define-key code-reader-diagram-mode-map "l" #'code-reader-diagram-pan-right)
(define-key code-reader-diagram-mode-map [mouse-1] #'code-reader-diagram-click)
(define-key code-reader-diagram-mode-map [down-mouse-1] #'code-reader-diagram-drag-start)
(define-key code-reader-diagram-mode-map [drag-mouse-1] #'code-reader-diagram-drag)
(define-key code-reader-diagram-mode-map [touchscreen-scroll] #'code-reader-diagram-touch-scroll)
(define-key code-reader-diagram-mode-map [touchscreen-hold] #'code-reader-diagram-touch-hold)
(define-key code-reader-diagram-mode-map [wheel-up] #'code-reader-diagram-wheel-zoom-in)
(define-key code-reader-diagram-mode-map [wheel-down] #'code-reader-diagram-wheel-zoom-out)
(define-key code-reader-diagram-mode-map [mouse-4] #'code-reader-diagram-wheel-zoom-in)
(define-key code-reader-diagram-mode-map [mouse-5] #'code-reader-diagram-wheel-zoom-out)
(dolist (digit '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9"))
  (define-key code-reader-diagram-mode-map digit #'code-reader-diagram-type-digit))
(define-key code-reader-diagram-mode-map (kbd "RET") #'code-reader-diagram-open-typed)
(define-key code-reader-diagram-mode-map (kbd "DEL") #'code-reader-diagram-delete-digit)
;; ESC ESC ESC would delete the other windows; keep the layout instead.
(define-key code-reader-diagram-mode-map [remap keyboard-escape-quit]
  #'code-reader-ui-keep-layout-on-escape)
;; Plain q is quit-window (special mode), which shows another buffer in the picture's
;; window.  It does what , q does instead: the explanation comes back.
(define-key code-reader-diagram-mode-map [remap quit-window] #'code-reader-diagram-back)
(declare-function code-reader-export-cache "code-reader-commands" ())
(declare-function code-reader-import-cache "code-reader-commands" ())

(defvar code-reader-diagram-leader-map
  (let ((map (make-sparse-keymap)))
    (define-key map "q" #'code-reader-diagram-back)
    (define-key map "e" #'code-reader-diagram-open-source)
    (define-key map "a" #'code-reader-diagram-ask)
    (define-key map "c" #'code-reader-diagram-change)
    (define-key map "x" #'code-reader-diagram-export-github)
    (define-key map "D" #'code-reader-diagram-toggle-diff)
    (define-key map "m" #'code-reader-diagram-toggle-split)
    (define-key map "o" #'code-reader-export-cache)
    (define-key map "i" #'code-reader-import-cache)
    (define-key map "h" #'code-reader-diagram-go-to-source)
    map)
  "Keys typed after the comma in a picture: `, q' goes back, `, a' asks, and so on.
The letters are not bound directly, so that evil's motion keys keep them.")

(define-key code-reader-diagram-mode-map "," #'code-reader-diagram-leader)

(defun code-reader-diagram-leader ()
  "Show the picture's key table, then take the key typed after the comma.
The table is the one drawn under the picture, so it is shown again here.  The key
that follows runs its command, which clears the table."
  (interactive)
  (code-reader-diagram--show-keys (current-buffer) (selected-window))
  (set-transient-map code-reader-diagram-leader-map))

(defun code-reader-diagram--open-link-at-point ()
  "Show the diagram that the link at point holds, and return t; else return nil.
This is in `org-open-at-point-functions' in the explanation pane.  Org would
open the link as a file from its own default folder, where the diagram is not,
so a click on the link text shows the picture, as `, v' does on the line."
  (when (code-reader-diagram-link-on-line)
    (code-reader-diagram-show-at-point)
    t))

(defun code-reader-diagram--enable-link-at-point ()
  "Make a diagram link in this explanation pane open its picture."
  (add-hook 'org-open-at-point-functions #'code-reader-diagram--open-link-at-point nil t))

(add-hook 'code-reader-explanation-mode-hook #'code-reader-diagram--enable-link-at-point)

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'code-reader-diagram-mode 'motion))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'motion code-reader-diagram-mode-map
      "," #'code-reader-diagram-leader
      "+" #'code-reader-diagram-zoom-in
      "-" #'code-reader-diagram-zoom-out
      "h" #'code-reader-diagram-pan-left
      "j" #'code-reader-diagram-pan-down
      "k" #'code-reader-diagram-pan-up
      "l" #'code-reader-diagram-pan-right
      [mouse-1] #'code-reader-diagram-click
      [down-mouse-1] #'code-reader-diagram-drag-start
      [drag-mouse-1] #'code-reader-diagram-drag
      [touchscreen-scroll] #'code-reader-diagram-touch-scroll
      [touchscreen-hold] #'code-reader-diagram-touch-hold
      [wheel-up] #'code-reader-diagram-wheel-zoom-in
      [wheel-down] #'code-reader-diagram-wheel-zoom-out
      [mouse-4] #'code-reader-diagram-wheel-zoom-in
      [mouse-5] #'code-reader-diagram-wheel-zoom-out)
    (dolist (digit '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9"))
      (evil-define-key* 'motion code-reader-diagram-mode-map digit #'code-reader-diagram-type-digit))
    (evil-define-key* 'motion code-reader-diagram-mode-map
      (kbd "RET") #'code-reader-diagram-open-typed
      (kbd "DEL") #'code-reader-diagram-delete-digit)))

;; evil-snipe binds `,' in motion state (its `, repeats the last snipe backwards), and its
;; override map comes before the picture's own keys, so `, ran evil-snipe ("Nothing to
;; repeat") instead of the key table.  evil-snipe skips the modes in
;; `evil-snipe-disabled-modes' when it turns on in a buffer, as it does for the explanation
;; pane (see code-reader-ui.el).
(defvar evil-snipe-disabled-modes)
(with-eval-after-load 'evil-snipe
  (add-to-list 'evil-snipe-disabled-modes 'code-reader-diagram-mode))

;;; Remote clients (w_emacs_remote)

;; A diagram window shown through w_emacs_remote is not sent as its image: the
;; server sends the Mermaid source, and the client draws the diagram with its
;; own renderer (the Android app on a tablet, mmdc on a laptop).  So the picture
;; is the client's, and the text is cached on the client under its checksum.

(defun code-reader-diagram--remote-source (buffer)
  "Return the Mermaid source of BUFFER, a diagram buffer, for a remote client.
The result is (:name NAME :text TEXT :key KEY), or nil when BUFFER is not a
diagram of a readable Mermaid file.  TEXT is the file's text with its semicolons
escaped (see `code-reader-diagram--mermaid-text').  KEY is the SHA-256 of TEXT's
UTF-8 bytes, in hex."
  (with-current-buffer buffer
    (let ((file code-reader-diagram--source))
      (when (and (derived-mode-p 'code-reader-diagram-mode)
                 (stringp file) (file-readable-p file))
        (let* ((text (code-reader-diagram--mermaid-text (code-reader-diagram--file-text file)))
               (bytes (encode-coding-string text 'utf-8)))
          (list :name (file-name-nondirectory file)
                :text text
                :key (secure-hash 'sha256 bytes)))))))

(defun code-reader-diagram--remote-render (text name key callback)
  "Draw the Mermaid source TEXT, named NAME, that a server sent with checksum KEY.
The source is first kept in this client's cache under its checksum, so a
diagram that was drawn before is not sent again.  CALLBACK gets PICTURE and
ERROR-TEXT, as `code-reader-diagram--render' does.  A text whose checksum does
not match KEY is refused."
  ;; A client that connected before Code Reader was used has not loaded
  ;; `code-reader', which defines the state directory used below.
  (require 'code-reader)
  (let* ((bytes (encode-coding-string text 'utf-8))
         (digest (secure-hash 'sha256 bytes)))
    (if (not (equal digest key))
        (funcall callback nil (format "the text of %s does not match its checksum" name))
      (let* ((folder (expand-file-name "remote-diagrams"
                                       (expand-file-name code-reader-state-directory)))
             (file (expand-file-name (concat digest ".mmd") folder)))
        (unless (file-exists-p file)
          (make-directory folder t)
          (let ((temp (concat file ".tmp")))
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert bytes)
              (write-region nil nil temp nil 'silent))
            (rename-file temp file t)))
        (condition-case err
            (code-reader-diagram--render file code-reader-diagram-scale callback)
          ;; No renderer here (for example mmdc is not installed): tell the user why,
          ;; instead of leaving the diagram blank.
          (error (funcall callback nil (error-message-string err))))))))

(defvar w-emacs-remote-diagram-source-function)
(defvar w-emacs-remote-diagram-render-function)
(setq w-emacs-remote-diagram-source-function #'code-reader-diagram--remote-source
      w-emacs-remote-diagram-render-function #'code-reader-diagram--remote-render)

(provide 'code-reader-diagram)
;;; code-reader-diagram.el ends here
