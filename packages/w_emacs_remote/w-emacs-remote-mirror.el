;;; w-emacs-remote-mirror.el --- Client mirror  -*- lexical-binding: t; -*-

;;; Commentary:

;; The client side (architecture 6.2 to 6.7). A session is one connection to a
;; server: a loopback port (SPC o t c, for testing), or an SSH tunnel to a saved
;; host (SPC o t r c). The session owns a frame, one mirror buffer per server
;; window, and the reconnect state. The server's layout is rebuilt in the frame:
;; each server window gets a mirror buffer, and the frame is split to the same
;; sizes. The server's minibuffer is one of those windows. The frame is sized to
;; the server's size in characters, and the server is resized to the frame when
;; the frame changes (D2). Keys typed in a mirror buffer go to the server. When
;; the connection drops, the session retries with backoff, and each window's
;; header line shows a banner until the connection is back.
;;
;; Rendering: `w-emacs-remote-mirror--handle' applies one server message to a
;; session. It does not need a frame when the session has none, so it is
;; tested in batch.
;;
;; Keys: a minor mode whose map has a default binding for every key. Its map is
;; placed in `emulation-mode-map-alists', so it wins over evil and other
;; minor-mode maps. The escape prefix C-c r (D1) is the only client key:
;; C-c r d disconnects, C-c r s shows status.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'w-emacs-remote-protocol)
(require 'w-emacs-remote-client)
(require 'w-emacs-remote-server)
(require 'w-emacs-remote-platform)
(require 'w-emacs-remote-history)

(declare-function evil-local-mode "evil")
(declare-function evil-set-initial-state "evil")

(defcustom w-emacs-remote-ssh-port 22
  "SSH port of the Mac, used for new connections."
  :type 'integer
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-ssh-identity nil
  "Path to the SSH key file for new connections, or nil for ssh's defaults.
Only the path is saved, never key content."
  :type '(choice (const nil) file)
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-connect-timeout 20
  "Seconds to wait for the SSH tunnel to accept a connection."
  :type 'number
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-reconnect-max-delay 30
  "Largest wait between reconnect attempts, in seconds (6.2)."
  :type 'number
  :group 'w-emacs-remote)

(cl-defstruct w-emacs-remote-mirror-session
  "One connection to a server, and the frame and buffers that show it."
  proc port frame buffers
  entry label profile
  (state 'connecting) tunnel timer (attempts 0) banner size error
  ;; The last layout, as (FRAME-SIZE TREE), and the (CELLS . LINES) of the
  ;; frame when its windows were last built. FONT is the frame's default text
  ;; height (tenths of a point) before it was first fitted, or nil.
  layout built font)

(defcustom w-emacs-remote-client-fit-font nil
  "Make the mirror frame's text small enough to show the server's whole grid.
This is the alternative to D2 (`w-emacs-remote-client-send-resize') for a server
that cannot be resized. Only the mirror frame's text changes, so the server's
rows and columns fit the window. The text is never made larger than it was.
With this on, the window size is not sent to the server."
  :type 'boolean
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-client-send-resize t
  "Send this frame's size to the server when the frame changes (D2).
While the client is connected, the server resizes its frame to this one, so
every row of its layout fits in this window. The server's frame is made normal
first if it is maximized, and maximized again when the client leaves."
  :type 'boolean
  :group 'w-emacs-remote)

(defvar-local w-emacs-remote-mirror--session nil
  "The session this mirror buffer belongs to.")

(defvar w-emacs-remote-mirror--active nil
  "The session in use now, or nil. Only one session is kept at a time.")

;;; Faces

(defun w-emacs-remote-mirror--face-symbol (id)
  "Return the face symbol for the server's face ID."
  (intern (format "w-emacs-remote-face-%d" id)))

(defun w-emacs-remote-mirror--face-value (name value)
  "Return VALUE from the wire for attribute NAME, as Emacs expects."
  (if (and (member name '("weight" "slant")) (stringp value))
      (intern value)
    value))

(defun w-emacs-remote-mirror--define-face (id attributes)
  "Define the face for server face ID from ATTRIBUTES.
ATTRIBUTES is a JSON array of [NAME, VALUE] pairs."
  (let ((symbol (w-emacs-remote-mirror--face-symbol id))
        (spec nil))
    (unless (facep symbol)
      (make-face symbol))
    (mapc (lambda (pair)
            (let ((name (aref pair 0)))
              (setq spec
                    (plist-put spec (intern (concat ":" name))
                               (w-emacs-remote-mirror--face-value
                                name (aref pair 1))))))
          (append attributes nil))
    (apply #'set-face-attribute symbol nil spec)))

;;; Session names and banner

(defun w-emacs-remote-mirror--label (session)
  "Return the name of SESSION: host:port, or 127.0.0.1:port for loopback."
  (or (w-emacs-remote-mirror-session-label session)
      (format "127.0.0.1:%d" (w-emacs-remote-mirror-session-port session))))

(defun w-emacs-remote-mirror--banner-line (session)
  "Return the header line for SESSION's banner, or nil when it has none."
  (let ((text (w-emacs-remote-mirror-session-banner session)))
    (and text (propertize (concat " " text) 'face 'warning))))

(defun w-emacs-remote-mirror--show-banner (session text)
  "Show TEXT in each mirror header line of SESSION. nil clears it."
  (setf (w-emacs-remote-mirror-session-banner session) text)
  (dolist (entry (w-emacs-remote-mirror-session-buffers session))
    (when (buffer-live-p (cdr entry))
      (with-current-buffer (cdr entry)
        (setq header-line-format
              (w-emacs-remote-mirror--banner-line session))))))

;;; Buffers

(defun w-emacs-remote-mirror--buffer (session id)
  "Return the mirror buffer for window ID in SESSION, making it if needed."
  (or (cdr (assq id (w-emacs-remote-mirror-session-buffers session)))
      (let ((buffer (generate-new-buffer
                     (format "*remote:%s:%d*"
                             (w-emacs-remote-mirror--label session) id))))
        (with-current-buffer buffer
          (w-emacs-remote-mirror-mode)
          (setq w-emacs-remote-mirror--session session)
          (setq header-line-format
                (w-emacs-remote-mirror--banner-line session)))
        (push (cons id buffer) (w-emacs-remote-mirror-session-buffers session))
        buffer)))

(defun w-emacs-remote-mirror--reset (buffer lines)
  "Empty BUFFER, then give it LINES empty lines. Its diagram is taken away too."
  (with-current-buffer buffer
    (w-emacs-remote-mirror--clear-diagram)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (dotimes (_ (max 0 (1- lines)))
        (insert "\n"))
      (goto-char (point-min)))))

;;; Layout

(defun w-emacs-remote-mirror--leaves (node)
  "Return (ID . LINES) for each window in layout NODE, a decoded tree."
  (if (plist-get node :split)
      (mapcan #'w-emacs-remote-mirror--leaves
              (append (plist-get node :children) nil))
    (list (cons (plist-get node :window) (plist-get node :lines)))))

(defun w-emacs-remote-mirror--shares (children size-key total)
  "Return the sizes of CHILDREN but the last, scaled to fit TOTAL.
SIZE-KEY is :lines or :cells. When TOTAL is at least the sum of the sizes, the
sizes are kept as they are, and the last child gets the rest, so no server row
is stretched. The server's sizes can be larger than the client window, because
the client frame may not have been resized yet when the layout is built. Each
share keeps at least one line or column on both sides, since the server's
windows can be that small (a minibuffer is one line)."
  (let* ((sizes (mapcar (lambda (child)
                          (max 1 (or (plist-get child size-key) 1)))
                        children))
         (sum (apply #'+ sizes))
         (min-size 1)
         (used 0)
         (shares nil))
    (dolist (size (butlast sizes))
      (let* ((want (if (>= total sum)
                       size
                     (round (/ (* size total) (float sum)))))
             (room (- total used min-size))
             (share (max min-size (min want room))))
        (push share shares)
        (setq used (+ used share))))
    (nreverse shares)))

(defun w-emacs-remote-mirror--build (window node buffer-for)
  "Show layout NODE in WINDOW, splitting WINDOW to match the node sizes.
BUFFER-FOR maps a window ID to its buffer. Return the (ID . WINDOW) pairs.
A split takes its first size for the top or left window, so each child keeps
its share and the last child gets the rest."
  (if (plist-get node :split)
      (let* ((stacked (equal (plist-get node :split) "stacked"))
             (size-key (if stacked :lines :cells))
             (children (append (plist-get node :children) nil))
             (total (if stacked (window-total-height window)
                      (window-total-width window)))
             (shares (w-emacs-remote-mirror--shares children size-key total))
             (result nil))
        (while (cdr children)
          (let ((new (condition-case nil
                         ;; The server's windows can be smaller than Emacs's
                         ;; default minimum (4 lines), so allow one line here.
                         (let ((window-min-height 1) (window-min-width 1))
                           (split-window window (car shares)
                                         (if stacked 'below 'right)))
                       (error nil))))
            (if new
                (progn
                  (setq result
                        (append result
                                (w-emacs-remote-mirror--build
                                 window (car children) buffer-for)))
                  (setq window new
                        children (cdr children)
                        shares (cdr shares)))
              ;; Too small to split again: show this child alone in WINDOW.
              (setq children (list (car children))))))
        (append result
                (w-emacs-remote-mirror--build window (car children)
                                              buffer-for)))
    (let ((buffer (funcall buffer-for (plist-get node :window))))
      (set-window-buffer window buffer)
      (set-window-margins window
                          (buffer-local-value 'w-emacs-remote-mirror--margin buffer)
                          0))
    (list (cons (plist-get node :window) window))))

(defun w-emacs-remote-mirror--apply-layout (session frame-size tree)
  "Rebuild SESSION's windows for TREE, a decoded layout node.
FRAME-SIZE is (:cells C :lines L). Mirror buffers are reset to the new lines."
  (let* ((leaves (w-emacs-remote-mirror--leaves tree))
         (frame (w-emacs-remote-mirror-session-frame session)))
    (dolist (leaf leaves)
      (w-emacs-remote-mirror--reset
       (w-emacs-remote-mirror--buffer session (car leaf)) (cdr leaf)))
    (dolist (entry (w-emacs-remote-mirror-session-buffers session))
      (unless (assq (car entry) leaves)
        (kill-buffer (cdr entry))))
    (setf (w-emacs-remote-mirror-session-buffers session)
          (cl-remove-if-not (lambda (entry) (assq (car entry) leaves))
                            (w-emacs-remote-mirror-session-buffers session)))
    (setf (w-emacs-remote-mirror-session-layout session)
          (list frame-size tree))
    (when frame
      ;; The window size is the user's. Only the first layout of a session sizes
      ;; the frame to the server. Later layouts are fitted to the current size,
      ;; so a layout change cannot resize the window (WSL2 resized it on cursor
      ;; moves).
      (cond
       (w-emacs-remote-client-fit-font
        (w-emacs-remote-mirror--fit-font session))
       ;; With D2 the server follows this frame, so this frame keeps its size.
       (w-emacs-remote-client-send-resize nil)
       ((not (w-emacs-remote-mirror-session-built session))
        ;; The server's frame height includes its echo line, which the mirror
        ;; shows in its own window. This frame's own minibuffer is one more
        ;; line, so the frame is one line taller than the server's. Without
        ;; that line the mirror windows lose a row: the mode line was cut off.
        (let ((lines (1+ (plist-get frame-size :lines))))
          (set-frame-size frame (plist-get frame-size :cells) lines)
          (setf (w-emacs-remote-mirror-session-size session)
                (cons (plist-get frame-size :cells) lines)))))
      (w-emacs-remote-mirror--show-layout session))))

(defun w-emacs-remote-mirror--show-layout (session)
  "Build SESSION's windows from its stored layout, at the frame's current size.
The sizes are scaled to the frame (see `w-emacs-remote-mirror--shares')."
  (let ((layout (w-emacs-remote-mirror-session-layout session))
        (frame (w-emacs-remote-mirror-session-frame session)))
    (when (and layout frame (frame-live-p frame))
      (let ((root (frame-first-window frame)))
        (delete-other-windows root)
        (w-emacs-remote-mirror--build
         root (cadr layout)
         (lambda (id) (w-emacs-remote-mirror--buffer session id)))
        (setf (w-emacs-remote-mirror-session-built session)
              (cons (frame-width frame) (frame-height frame)))))))

(defun w-emacs-remote-mirror--fit-layout (session)
  "Build SESSION's windows again once the frame has its layout's size.
The client frame can take a moment to reach the size it was asked for, so the
windows built before then are scaled. When the frame reaches the size, they
are built again, so their heights match the server's rows. Nothing is done
when the sizes differ, or when the windows were built at this size already."
  (let* ((layout (w-emacs-remote-mirror-session-layout session))
         (frame (w-emacs-remote-mirror-session-frame session))
         (size (car layout)))
    (when (and layout frame (frame-live-p frame)
               (not (equal (w-emacs-remote-mirror-session-built session)
                           (cons (frame-width frame) (frame-height frame)))))
      (w-emacs-remote-mirror--show-layout session))))

(defun w-emacs-remote-mirror--largest-fitting-height (base fits-p)
  "Return the largest text height from 60 up to BASE for which FITS-P is true.
Heights are in tenths of a point, as `face-attribute' gives them. A smaller text
gives more rows and columns, so a height that fits makes every smaller height
fit too. The search halves the range each time, so each step is 1/10 pt and the
rows fit the window almost exactly. When nothing fits, the smallest height is
returned."
  (if (funcall fits-p base)
      base
    (let ((low (min 60 base))
          (high (1- base))
          (best nil))
      (while (<= low high)
        (let ((mid (/ (+ low high) 2)))
          (if (funcall fits-p mid)
              (setq best mid
                    low (1+ mid))
            (setq high (1- mid)))))
      (or best (min 60 base)))))

(defun w-emacs-remote-mirror--grid-fits-p (frame height lines cols)
  "Return non-nil if FRAME's text at HEIGHT gives LINES rows and COLS columns.
The frame keeps its pixel size, so smaller text gives more rows and columns.
This sets FRAME's text height as it goes, so the last height tried stays set."
  (let ((frame-inhibit-implied-resize t))
    (set-face-attribute 'default frame :height height)
    (redisplay t)
    (and (>= (frame-height frame) lines)
         (>= (frame-width frame) cols))))

(defun w-emacs-remote-mirror--fit-font (session)
  "Set the mirror frame's text to the largest height that fits the grid.
The grid needs one row more than the server's frame, for this frame's own
minibuffer. Only the mirror frame's default text changes. The base height is
kept, so a text that fits again goes back to it. When nothing fits, the smallest
height is used."
  (let* ((frame (w-emacs-remote-mirror-session-frame session))
         (layout (w-emacs-remote-mirror-session-layout session))
         (frame-inhibit-implied-resize t))
    (when (and frame (frame-live-p frame) layout)
      (let* ((server (car layout))
             (lines (1+ (plist-get server :lines)))
             (cols (plist-get server :cells))
             (base (or (w-emacs-remote-mirror-session-font session)
                       (setf (w-emacs-remote-mirror-session-font session)
                             (face-attribute 'default :height frame t))))
             (height (w-emacs-remote-mirror--largest-fitting-height
                      base (lambda (height)
                             (w-emacs-remote-mirror--grid-fits-p
                              frame height lines cols)))))
        (set-face-attribute 'default frame :height height)))))

;;; Rows and cursor

(defun w-emacs-remote-mirror--apply-row (line text runs)
  "In the current buffer, replace line LINE, counted from 0, with TEXT.
RUNS is a list of [START LENGTH FACE-ID] vectors, in characters of TEXT."
  (goto-char (point-min))
  (unless (zerop (forward-line line))
    (error "row %d is past the end of the mirror" line))
  (let ((begin (point))
        (end (line-end-position)))
    (delete-region begin end)
    (insert text)
    (dolist (run runs)
      (let ((start (+ begin (aref run 0)))
            (stop (+ begin (aref run 0) (aref run 1))))
        (put-text-property
         start stop 'face
         (w-emacs-remote-mirror--face-symbol (aref run 2)))))))

(defvar-local w-emacs-remote-mirror--spot nil
  "In a mirror buffer, the cursor as (ROW . COLUMN), COLUMN in cells.
It is kept because replacing a row moves point to the end of that row, and
the server sends the cursor only when it moves.")

(defun w-emacs-remote-mirror--place-spot (buffer)
  "Put point in BUFFER at its cursor spot, and in the windows showing it.
Return nil if there is no spot, or its row is past the end of BUFFER."
  (with-current-buffer buffer
    (let ((spot w-emacs-remote-mirror--spot))
      (when spot
        (goto-char (point-min))
        (when (zerop (forward-line (car spot)))
          (let ((end (line-end-position))
                (pos (point))
                (cells 0))
            (while (and (< pos end) (< cells (cdr spot)))
              (setq cells (+ cells (char-width (char-after pos)))
                    pos (1+ pos)))
            (goto-char pos)
            (dolist (win (get-buffer-window-list buffer nil t))
              (set-window-point win pos))
            t))))))

(defun w-emacs-remote-mirror--apply-lines (session window start lines)
  "Replace rows from START in WINDOW's mirror with LINES, a list of plists.
Each plist has :text and :runs, a JSON array of runs. Point then goes back to
the cursor spot, since replacing a row moves point."
  (let ((buffer (w-emacs-remote-mirror--buffer session window)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (cl-loop for line in lines
                 for index from start
                 do (w-emacs-remote-mirror--apply-row
                     index (plist-get line :text)
                     (append (plist-get line :runs) nil)))))
    (w-emacs-remote-mirror--place-spot buffer)
    (w-emacs-remote-mirror--place-diagram buffer)))

(defvar-local w-emacs-remote-mirror--margin 0
  "The margin width, in characters, that the server's line numbers need.")

(defun w-emacs-remote-mirror--fringe-bitmap (name)
  "Return the fringe bitmap called NAME, or a full bar if this Emacs lacks it."
  (let ((symbol (intern name)))
    (if (fringe-bitmap-p symbol) symbol 'filled-rectangle)))

(defun w-emacs-remote-mirror--mark (bol string)
  "Show STRING before the text at BOL, as an overlay that the gutter can remove."
  (let ((overlay (make-overlay bol bol)))
    (overlay-put overlay 'before-string string)
    (overlay-put overlay 'w-emacs-remote-gutter t)))

(defun w-emacs-remote-mirror--mark-row (bol entry)
  "Show the margin text and fringe bitmap of ENTRY, a row's gutter, at BOL.
ENTRY is (NUMBER SIDE BITMAP FACE-ID), as the protocol sends it."
  (let ((number (nth 0 entry))
        (side (nth 1 entry))
        (bitmap (nth 2 entry))
        (face (nth 3 entry)))
    (unless (string-empty-p number)
      (w-emacs-remote-mirror--mark
       bol (propertize " " 'display
                       (list (list 'margin 'left-margin)
                             (propertize number 'face 'line-number)))))
    (unless (string-empty-p side)
      (w-emacs-remote-mirror--mark
       bol (propertize " " 'display
                       (list (list (intern (concat side "-fringe"))
                                   (w-emacs-remote-mirror--fringe-bitmap bitmap)
                                   (and (>= face 0)
                                        (w-emacs-remote-mirror--face-symbol
                                         face)))))))))

(defun w-emacs-remote-mirror--apply-gutter (session window width lines)
  "Draw the line numbers and fringe bitmaps of WINDOW's mirror, one per row.
LINES is a list of plists (:number :side :bitmap :face), one for each row, as the
protocol sends them. WIDTH is the margin width the numbers need."
  (let ((buffer (w-emacs-remote-mirror--buffer session window)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (remove-overlays (point-min) (point-max) 'w-emacs-remote-gutter t)
        (setq w-emacs-remote-mirror--margin width)
        (goto-char (point-min))
        (dolist (item lines)
          (w-emacs-remote-mirror--mark-row
           (line-beginning-position)
           (list (plist-get item :number) (plist-get item :side)
                 (plist-get item :bitmap) (plist-get item :face)))
          (forward-line 1))))
    (dolist (win (get-buffer-window-list buffer nil t))
      (set-window-margins win (if (> width 0) width 0) 0))))

(defun w-emacs-remote-mirror--cursor-type (name)
  "Return the `cursor-type' value for the wire cursor NAME."
  (pcase name
    ("box" 'box)
    ("hollow" 'hollow)
    ("bar" 'bar)
    ("hbar" 'hbar)
    (_ nil)))

(defun w-emacs-remote-mirror--apply-cursor (session window column row shape)
  "Put point at COLUMN cells into ROW of WINDOW's mirror, and select it.
SHAPE is the wire name of the cursor shape. The spot is kept, so later row
updates can put point back (see `w-emacs-remote-mirror--apply-lines')."
  (let ((buffer (w-emacs-remote-mirror--buffer session window)))
    (with-current-buffer buffer
      (setq-local cursor-type (w-emacs-remote-mirror--cursor-type shape))
      (setq-local w-emacs-remote-mirror--spot (cons row column)))
    (unless (w-emacs-remote-mirror--place-spot buffer)
      (error "cursor row %d is past the end of the mirror" row))
    (let ((frame (w-emacs-remote-mirror-session-frame session)))
      (when frame
        (let ((win (get-buffer-window buffer frame)))
          (when win
            (select-window win)))))))

;;; Connection lifecycle (6.2)

(defun w-emacs-remote-mirror--record (session result &optional text)
  "Record SESSION's RESULT in the saved connections, if it has an entry."
  (let ((entry (w-emacs-remote-mirror-session-entry session)))
    (when entry
      (w-emacs-remote-history-record entry result text))))

(defun w-emacs-remote-mirror--error-text (err)
  "Return the text for error ERR. User and fatal errors give their message."
  (if (and (memq (car err) '(w-emacs-remote-fatal user-error))
           (stringp (cadr err)))
      (cadr err)
    (error-message-string err)))

(defun w-emacs-remote-mirror--ensure-frame (session)
  "Return SESSION's mirror frame, making it first if there is none."
  (let ((frame (w-emacs-remote-mirror-session-frame session)))
    (if (and frame (frame-live-p frame))
        frame
      (setf (w-emacs-remote-mirror-session-frame session)
            (make-frame (list (cons 'name (format "remote: %s"
                                                  (w-emacs-remote-mirror--label
                                                   session)))
                              (cons 'minibuffer nil)))))))

(defun w-emacs-remote-mirror--drop-frame (session)
  "Delete SESSION's frame if it never showed a layout."
  (let ((frame (w-emacs-remote-mirror-session-frame session)))
    (when (and frame (frame-live-p frame)
               (null (w-emacs-remote-mirror-session-size session)))
      (setf (w-emacs-remote-mirror-session-frame session) nil)
      (delete-frame frame))))

(defun w-emacs-remote-mirror--cancel-timer (session)
  "Cancel SESSION's reconnect timer, if one is pending."
  (when (timerp (w-emacs-remote-mirror-session-timer session))
    (cancel-timer (w-emacs-remote-mirror-session-timer session)))
  (setf (w-emacs-remote-mirror-session-timer session) nil))

(defun w-emacs-remote-mirror--close-links (session)
  "Close SESSION's connection and its ssh tunnel, if they are open."
  (let ((proc (w-emacs-remote-mirror-session-proc session))
        (tunnel (w-emacs-remote-mirror-session-tunnel session)))
    (setf (w-emacs-remote-mirror-session-proc session) nil
          (w-emacs-remote-mirror-session-tunnel session) nil)
    (when proc
      (w-emacs-remote-client-close proc)
      (delete-process proc))
    (when tunnel
      (w-emacs-remote-client-stop-tunnel tunnel))))

(defvar w-emacs-remote-mirror--declined-identity nil
  "Non-nil after the user declines to copy a Windows key in this Emacs session.")

(defun w-emacs-remote-mirror--windows-key (name)
  "Return the Windows private key file called NAME, or nil."
  (cl-some (lambda (ssh-dir)
             (let ((file (expand-file-name name ssh-dir)))
               (and (file-exists-p file) file)))
           (w-emacs-remote-platform-windows-ssh-dirs)))

(defun w-emacs-remote-mirror--auto-identity ()
  "Return the private key that ssh should use, or nil to let ssh choose.
Only WSL needs this: ssh refuses keys on the Windows drive, so a key found in a
Windows profile is copied into ~/.ssh. The first time, Emacs asks which key to
use and whether to copy it, then saves the choice in `w-emacs-remote-ssh-identity'."
  (cond
   ((and w-emacs-remote-ssh-identity (file-exists-p w-emacs-remote-ssh-identity))
    w-emacs-remote-ssh-identity)
   ((and w-emacs-remote-ssh-identity
         (w-emacs-remote-platform-wsl-p)
         (w-emacs-remote-mirror--windows-key
          (file-name-nondirectory w-emacs-remote-ssh-identity)))
    (w-emacs-remote-platform-copy-key
     (w-emacs-remote-mirror--windows-key
      (file-name-nondirectory w-emacs-remote-ssh-identity))
     (expand-file-name "~/.ssh")))
   ((and (not w-emacs-remote-ssh-identity)
         (not w-emacs-remote-mirror--declined-identity)
         (w-emacs-remote-platform-wsl-p))
    (let* ((sources
            (cl-mapcan (lambda (ssh-dir)
                         (copy-sequence
                          (w-emacs-remote-platform-key-candidates ssh-dir)))
                       (w-emacs-remote-platform-windows-ssh-dirs)))
           (alist (mapcar (lambda (file)
                            (cons (file-name-nondirectory file) file))
                          sources)))
      (when alist
        (let* ((name (if (cdr alist)
                         (completing-read "Key for the Mac: " alist nil t)
                       (caar alist)))
               (source (cdr (assoc name alist))))
          (if (y-or-n-p (format "Copy %s into WSL and use it for this server? "
                                name))
              (let ((local (w-emacs-remote-platform-copy-key
                            source (expand-file-name "~/.ssh"))))
                (customize-save-variable 'w-emacs-remote-ssh-identity local)
                local)
            (setq w-emacs-remote-mirror--declined-identity t)
            nil)))))
   (t nil)))

(defun w-emacs-remote-mirror--identity (entry)
  "Return the identity for ENTRY: its own, else the WSL key, else nil."
  (or (plist-get entry :identity)
      (w-emacs-remote-mirror--auto-identity)))

(defun w-emacs-remote-mirror--open-socket (session)
  "Open SESSION's connection and return its process.
An entry with a host starts an ssh tunnel (6.1 preflight, then 6.2). Without
an entry, the session is the loopback port. On Windows the tunnel is started
through the shell, with no pipes to Emacs, and the session keeps its local port
in place of a process."
  (let ((entry (w-emacs-remote-mirror-session-entry session)))
    (if (null entry)
        (progn
          (setf (w-emacs-remote-mirror-session-profile session) "loopback")
          (w-emacs-remote-client-open
           (w-emacs-remote-mirror-session-port session)))
      (let* ((host (plist-get entry :host))
             (user (plist-get entry :user))
             (ssh-port (plist-get entry :ssh-port))
             (platform (w-emacs-remote-platform-check
                        (w-emacs-remote-platform-current)))
             (program (w-emacs-remote-platform-preflight
                       host ssh-port platform))
             (local-port (w-emacs-remote-client-free-port))
             (args (w-emacs-remote-client-ssh-args
                    program host user ssh-port (w-emacs-remote-mirror--identity entry)
                    local-port (w-emacs-remote-mirror-session-port session))))
        (setf (w-emacs-remote-mirror-session-profile session)
              (symbol-name platform))
        (if (w-emacs-remote-client-detached-p)
            (progn
              (w-emacs-remote-client-start-detached-tunnel args)
              (setf (w-emacs-remote-mirror-session-tunnel session) local-port)
              (w-emacs-remote-client-wait-for-detached-tunnel
               local-port w-emacs-remote-connect-timeout))
          (let ((tunnel (w-emacs-remote-client-start-tunnel args)))
            (setf (w-emacs-remote-mirror-session-tunnel session) tunnel)
            (set-process-sentinel
             tunnel
             (lambda (proc _event)
               (unless (process-live-p proc)
                 (w-emacs-remote-mirror--lost
                  session
                  (format "ssh exited with status %s%s"
                          (process-exit-status proc)
                          (let ((tail (w-emacs-remote-client-stderr proc)))
                            (if (string-empty-p tail) "" (concat ": " tail))))))))
            (w-emacs-remote-client-wait-for-tunnel
             tunnel local-port w-emacs-remote-connect-timeout)))))))

(defvar w-emacs-remote-diagram-render-function nil
  "Function that draws a diagram on this client, or nil when it cannot.
It is called with TEXT (the Mermaid source), NAME (its file name), KEY (the
SHA-256 of TEXT's bytes, in hex) and CALLBACK. CALLBACK is called once, with a
picture file or nil, and then an error text or nil. A picture file must be
readable by Emacs, as a PPM or a PNG. The client names the \"diagram\" feature in
hello only when this is set.")

(defun w-emacs-remote-mirror--features ()
  "Return the features this client can show, for hello."
  (and (functionp w-emacs-remote-diagram-render-function) (list "diagram")))

(defun w-emacs-remote-mirror--hello (session)
  "Say hello to SESSION's server with the frame size. Signal on failure."
  (let* ((frame (w-emacs-remote-mirror-session-frame session))
         (columns (frame-width frame))
         ;; The bottom line of this frame is its own minibuffer, which the
         ;; server's frame does not have.
         (rows (1- (frame-height frame))))
    (condition-case err
        (w-emacs-remote-client-hello
         (w-emacs-remote-mirror-session-proc session) columns rows
         (w-emacs-remote-mirror--features))
      (error
       (if (string-match-p "connection closed while waiting"
                           (w-emacs-remote-mirror--error-text err))
           (user-error (concat "w_emacs_remote: no server answered on port %d. "
                               "Start it with SPC o t s first")
                       (w-emacs-remote-mirror-session-port session))
         (signal (car err) (cdr err)))))))

(defun w-emacs-remote-mirror--connect-once (session)
  "Open SESSION's connection and say hello. On success it is connected.
Signal an error on failure, with the connection already closed."
  (w-emacs-remote-mirror--ensure-frame session)
  (let ((proc (w-emacs-remote-mirror--open-socket session)))
    (setf (w-emacs-remote-mirror-session-proc session) proc)
    (w-emacs-remote-mirror--hello session)
    (let ((frame (w-emacs-remote-mirror-session-frame session)))
      (setf (w-emacs-remote-mirror-session-size session)
            (cons (frame-width frame) (frame-height frame))))
    (w-emacs-remote-client-set-handler
     proc (lambda (message)
            (w-emacs-remote-mirror--handle session message)))
    (setf (w-emacs-remote-mirror-session-state session) 'connected
          (w-emacs-remote-mirror-session-attempts session) 0
          (w-emacs-remote-mirror-session-error session) nil)
    (w-emacs-remote-mirror--show-banner session nil)
    (w-emacs-remote-mirror--record session "ok")))

(defun w-emacs-remote-mirror--stop (session &optional banner)
  "Disconnect SESSION. Its frame and buffers stay. BANNER is the text to show,
or \"disconnected\" by default."
  (w-emacs-remote-mirror--cancel-timer session)
  (setf (w-emacs-remote-mirror-session-state session) 'stopped)
  (w-emacs-remote-mirror--close-links session)
  (w-emacs-remote-mirror--show-banner session (or banner "disconnected")))

(defun w-emacs-remote-mirror--replaced (session)
  "Stop SESSION because another client took the server. It does not reconnect,
so the two clients cannot keep displacing each other."
  (when (w-emacs-remote-mirror--in-use-p session)
    (w-emacs-remote-mirror--stop session "replaced by another client")
    (message "w_emacs_remote: another client took the server")))

(defun w-emacs-remote-mirror--fail (session text)
  "Stop SESSION for good, because a retry will not help. TEXT is the reason."
  (w-emacs-remote-mirror--cancel-timer session)
  (w-emacs-remote-mirror--close-links session)
  (setf (w-emacs-remote-mirror-session-state session) 'failed
        (w-emacs-remote-mirror-session-error session) text)
  (w-emacs-remote-mirror--record session "failed" text)
  (w-emacs-remote-mirror--show-banner session (format "stopped: %s" text))
  (message "w_emacs_remote: stopped: %s" text))

(defun w-emacs-remote-mirror--backoff (attempts)
  "Return the wait in seconds before a reconnect, after ATTEMPTS failures."
  (min w-emacs-remote-reconnect-max-delay (expt 2 attempts)))

(defun w-emacs-remote-mirror--schedule (session)
  "Show SESSION's banner and set the timer for its next reconnect.
Any earlier timer is cancelled, so only one reconnect is ever pending."
  (w-emacs-remote-mirror--cancel-timer session)
  (let ((delay (w-emacs-remote-mirror--backoff
                (w-emacs-remote-mirror-session-attempts session))))
    (w-emacs-remote-mirror--show-banner
     session (format "disconnected (%s). Retrying in %s s. C-c r d stops."
                     (w-emacs-remote-mirror-session-error session) delay))
    (setf (w-emacs-remote-mirror-session-timer session)
          (run-at-time delay nil #'w-emacs-remote-mirror--retry session))))

(defun w-emacs-remote-mirror--lost (session reason)
  "Note that SESSION lost its server, for REASON, and schedule a reconnect.
The state changes first: closing the links can call this again, and that
second call must do nothing."
  (when (eq (w-emacs-remote-mirror-session-state session) 'connected)
    (setf (w-emacs-remote-mirror-session-state session) 'reconnecting
          (w-emacs-remote-mirror-session-attempts session) 0
          (w-emacs-remote-mirror-session-error session) reason)
    (w-emacs-remote-mirror--close-links session)
    (message "w_emacs_remote: connection lost (%s)" reason)
    (w-emacs-remote-mirror--schedule session)))

(defun w-emacs-remote-mirror--retry (session)
  "Try to reconnect SESSION. A failure schedules the next try, unless fatal."
  (setf (w-emacs-remote-mirror-session-timer session) nil)
  (when (eq (w-emacs-remote-mirror-session-state session) 'reconnecting)
    (condition-case err
        (progn
          (w-emacs-remote-mirror--connect-once session)
          (message "w_emacs_remote: reconnected to %s"
                   (w-emacs-remote-mirror--label session)))
      (error
       (let ((text (w-emacs-remote-mirror--error-text err)))
         (w-emacs-remote-mirror--close-links session)
         (setf (w-emacs-remote-mirror-session-error session) text)
         (if (eq (car err) 'w-emacs-remote-fatal)
             (w-emacs-remote-mirror--fail session text)
           (cl-incf (w-emacs-remote-mirror-session-attempts session))
           (w-emacs-remote-mirror--schedule session)))))))

(defun w-emacs-remote-mirror--start (session)
  "Connect SESSION for the first time. Failures go to the caller."
  (setq w-emacs-remote-mirror--active session)
  (setf (w-emacs-remote-mirror-session-state session) 'connecting)
  (condition-case err
      (w-emacs-remote-mirror--connect-once session)
    (error
     (let ((text (w-emacs-remote-mirror--error-text err)))
       (w-emacs-remote-mirror--close-links session)
       (setf (w-emacs-remote-mirror-session-state session) 'failed
             (w-emacs-remote-mirror-session-error session) text)
       (w-emacs-remote-mirror--record session "failed" text)
       (w-emacs-remote-mirror--drop-frame session)
       (signal (car err) (cdr err))))))

(defun w-emacs-remote-mirror--current ()
  "Return the session of this mirror buffer, or else the session in use."
  (or w-emacs-remote-mirror--session w-emacs-remote-mirror--active))

(defun w-emacs-remote-mirror--in-use-p (session)
  "Return non-nil if SESSION is connecting, connected, or reconnecting."
  (and session
       (memq (w-emacs-remote-mirror-session-state session)
             '(connecting connected reconnecting))))

(defun w-emacs-remote-mirror--connected-p (session)
  "Return non-nil if SESSION is connected to its server."
  (and session
       (eq (w-emacs-remote-mirror-session-state session) 'connected)))

(defun w-emacs-remote-mirror--check-free ()
  "Signal a user-error if a session is still in use."
  (let ((session w-emacs-remote-mirror--active))
    (when (w-emacs-remote-mirror--in-use-p session)
      (user-error "w_emacs_remote: already connected to %s. Disconnect first"
                  (w-emacs-remote-mirror--label session)))))

(defun w-emacs-remote-mirror--discard-old ()
  "Close the frame and buffers of an earlier session that has ended."
  (let ((old w-emacs-remote-mirror--active))
    (when old
      (let ((frame (w-emacs-remote-mirror-session-frame old)))
        (setf (w-emacs-remote-mirror-session-frame old) nil)
        (when (and frame (frame-live-p frame))
          (delete-frame frame)))
      (dolist (entry (w-emacs-remote-mirror-session-buffers old))
        (when (buffer-live-p (cdr entry))
          (kill-buffer (cdr entry))))
      (setf (w-emacs-remote-mirror-session-buffers old) nil)
      (setq w-emacs-remote-mirror--active nil))))

(defun w-emacs-remote-mirror--frame-deleted (frame)
  "Disconnect when the user closes the mirror FRAME."
  (let ((session w-emacs-remote-mirror--active))
    (when (and session
               (eq frame (w-emacs-remote-mirror-session-frame session))
               (w-emacs-remote-mirror--in-use-p session))
      (w-emacs-remote-mirror--stop session))))

(defvar w-emacs-remote-mirror--resize-timer nil
  "The timer that sends the mirror frame's size once it stops changing, or nil.")

(defun w-emacs-remote-mirror--send-size (session)
  "Send SESSION's mirror frame size to the server if it changed (D2).
The server gets the rows its frame needs: this frame's rows less its minibuffer
line. Nothing is sent when D2 is off, when fit-font is on, or when disconnected."
  (let* ((frame (w-emacs-remote-mirror-session-frame session))
         (size (and frame (frame-live-p frame)
                    (cons (frame-width frame) (frame-height frame)))))
    (when (and size
               w-emacs-remote-client-send-resize
               (not w-emacs-remote-client-fit-font)
               (w-emacs-remote-mirror--connected-p session)
               (not (equal size (w-emacs-remote-mirror-session-size session))))
      (setf (w-emacs-remote-mirror-session-size session) size)
      (let ((proc (w-emacs-remote-mirror-session-proc session)))
        (when (process-live-p proc)
          (process-send-string
           proc (w-emacs-remote-protocol-encode
                 (w-emacs-remote-protocol-resize (car size) (1- (cdr size))))))))))

(defun w-emacs-remote-mirror--frame-resized (frame)
  "Rebuild the windows when the mirror FRAME reaches its layout's size, and send
its size to the server (D2). The send waits until the size has stopped changing
for a fifth of a second, so a drag sends one size, not one per step. The rebuild
runs from a timer, so it is not done inside the redisplay that noticed the
resize."
  (let ((session w-emacs-remote-mirror--active))
    (when (and session (eq frame (w-emacs-remote-mirror-session-frame session)))
      (run-at-time 0 nil #'w-emacs-remote-mirror--fit-layout session)
      (when (timerp w-emacs-remote-mirror--resize-timer)
        (cancel-timer w-emacs-remote-mirror--resize-timer))
      (setq w-emacs-remote-mirror--resize-timer
            (run-at-time 0.2 nil #'w-emacs-remote-mirror--send-size session)))))

(add-hook 'window-size-change-functions #'w-emacs-remote-mirror--frame-resized)
(add-hook 'delete-frame-functions #'w-emacs-remote-mirror--frame-deleted)

;;; Quitting

(defcustom w-emacs-remote-client-protect-quit t
  "Refuse to quit this Emacs while a session to a server is in use.
A session is in use while it is connecting, connected, or reconnecting.
Disconnect with C-c r d first. Covers C-x C-c, closing the last window, and
M-x kill-emacs. Set this to nil to allow quitting."
  :type 'boolean
  :group 'w-emacs-remote)

(defun w-emacs-remote-mirror--quit-blocked-p ()
  "Return why quitting is refused now, or nil if quitting is allowed."
  (when (and w-emacs-remote-client-protect-quit
             (w-emacs-remote-mirror--in-use-p w-emacs-remote-mirror--active))
    "connected to a server: disconnect with C-c r d first"))

(defun w-emacs-remote-mirror--query-quit ()
  "Return nil to refuse quitting while a session is in use.
Used by `kill-emacs-query-functions'."
  (let ((reason (w-emacs-remote-mirror--quit-blocked-p)))
    (when reason
      (message "w_emacs_remote: not quitting Emacs: %s" reason))
    (not reason)))

(defun w-emacs-remote-mirror--guard-kill-emacs (&rest _)
  "Stop `kill-emacs' while a session is in use.
`kill-emacs' does not run the query functions, so this advice does it."
  (let ((reason (w-emacs-remote-mirror--quit-blocked-p)))
    (when reason
      (user-error "w_emacs_remote: not quitting Emacs: %s" reason))))

(add-hook 'kill-emacs-query-functions #'w-emacs-remote-mirror--query-quit)
(advice-add 'kill-emacs :before #'w-emacs-remote-mirror--guard-kill-emacs)

;;; Diagrams

;; A window whose image is a diagram is sent as text too (its error panel), and
;; the server also sends the diagram's Mermaid source.  This client draws the
;; diagram with `w-emacs-remote-diagram-render-function' and shows the picture
;; over the window's body rows.  The rows under it are the panel, so a diagram
;; that cannot be drawn leaves the panel in place, with the reason on top.

(defvar-local w-emacs-remote-mirror--diagram nil
  "Where the diagram of this window goes: (:key KEY :top TOP :height HEIGHT).")

(defvar-local w-emacs-remote-mirror--diagram-result nil
  "The rendering of the diagram: (KEY PICTURE PROBLEM), or nil.
PICTURE is a file, or nil while it is drawn. PROBLEM says why there is none.")

(defvar-local w-emacs-remote-mirror--diagram-overlay nil
  "The overlay that shows the diagram over this window's body rows.")

(defun w-emacs-remote-mirror--clear-diagram ()
  "Take the diagram away from the current buffer and forget where it went."
  (when (overlayp w-emacs-remote-mirror--diagram-overlay)
    (delete-overlay w-emacs-remote-mirror--diagram-overlay))
  (setq w-emacs-remote-mirror--diagram-overlay nil
        w-emacs-remote-mirror--diagram nil))

(defun w-emacs-remote-mirror--row-start (row)
  "Return the position where ROW, counted from 0, starts in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line row)
    (point)))

(defun w-emacs-remote-mirror--diagram-display (result rows)
  "Return what to show for the rendering RESULT in ROWS rows, or nil.
A picture is scaled to the window showing this buffer, and keeps its shape."
  (let ((picture (nth 1 result))
        (problem (nth 2 result)))
    (cond
     (picture
      (let ((window (get-buffer-window (current-buffer) t)))
        (when (window-live-p window)
          ;; A PPM is read as `pbm'. For other files Emacs works the type out.
          (create-image picture (and (string-suffix-p ".ppm" picture) 'pbm) nil
                        :max-width (window-body-width window t)
                        :max-height (* rows (frame-char-height (window-frame window)))))))
     (problem (concat "Diagram not shown: " problem)))))

(defun w-emacs-remote-mirror--place-diagram (buffer)
  "Draw BUFFER's diagram over its body rows, or take it off while it is not ready."
  (with-current-buffer buffer
    (let* ((where w-emacs-remote-mirror--diagram)
           (result w-emacs-remote-mirror--diagram-result)
           (rows (plist-get where :height))
           (display (and where result (integerp rows) (> rows 0)
                         (equal (car result) (plist-get where :key))
                         (w-emacs-remote-mirror--diagram-display result rows))))
      (if (null display)
          (when (overlayp w-emacs-remote-mirror--diagram-overlay)
            (delete-overlay w-emacs-remote-mirror--diagram-overlay)
            (setq w-emacs-remote-mirror--diagram-overlay nil))
        (let* ((top (plist-get where :top))
               (start (w-emacs-remote-mirror--row-start top))
               (end (save-excursion
                      (goto-char (w-emacs-remote-mirror--row-start (+ top rows -1)))
                      (line-end-position))))
          (unless (overlayp w-emacs-remote-mirror--diagram-overlay)
            (setq w-emacs-remote-mirror--diagram-overlay (make-overlay start end)))
          (move-overlay w-emacs-remote-mirror--diagram-overlay start end)
          (overlay-put w-emacs-remote-mirror--diagram-overlay 'display display))))))

(defun w-emacs-remote-mirror--set-result (buffer key picture problem)
  "Keep the rendering of KEY in BUFFER: PICTURE, or PROBLEM when there is none.
A result for a key the buffer no longer wants is dropped."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and w-emacs-remote-mirror--diagram-result
                 (equal (car w-emacs-remote-mirror--diagram-result) key))
        (setq w-emacs-remote-mirror--diagram-result
              (list key picture
                    (or problem (and (not picture) "no picture was drawn"))))
        (w-emacs-remote-mirror--place-diagram buffer)))))

(defun w-emacs-remote-mirror--render (buffer key text name)
  "Ask the renderer for the diagram TEXT, named NAME, and keep its result for KEY."
  (if (not (functionp w-emacs-remote-diagram-render-function))
      (w-emacs-remote-mirror--set-result buffer key nil "this client cannot draw diagrams")
    (funcall w-emacs-remote-diagram-render-function text name key
             (lambda (picture problem)
               (w-emacs-remote-mirror--set-result buffer key picture problem)))))

(defun w-emacs-remote-mirror--apply-diagram (session window key name text top height)
  "Show the diagram NAME, with checksum KEY and source TEXT, over WINDOW's rows.
TOP and HEIGHT are its body rows. The diagram is drawn again only when KEY is new."
  (let ((buffer (w-emacs-remote-mirror--buffer session window)))
    (with-current-buffer buffer
      (setq w-emacs-remote-mirror--diagram (list :key key :top top :height height))
      (unless (and w-emacs-remote-mirror--diagram-result
                   (equal (car w-emacs-remote-mirror--diagram-result) key))
        (setq w-emacs-remote-mirror--diagram-result (list key nil nil))
        (w-emacs-remote-mirror--render buffer key text name)))
    (w-emacs-remote-mirror--place-diagram buffer)))

(defun w-emacs-remote-mirror--apply-diagram-clear (session window)
  "Take the diagram away from WINDOW's mirror in SESSION."
  (with-current-buffer (w-emacs-remote-mirror--buffer session window)
    (w-emacs-remote-mirror--clear-diagram)))

;;; Messages

(defun w-emacs-remote-mirror--handle (session message)
  "Apply MESSAGE from the server to SESSION."
  (condition-case err
      (let ((type (plist-get message :type)))
        (cond
         ((equal type "faces")
          (mapc (lambda (face)
                  (w-emacs-remote-mirror--define-face
                   (plist-get face :id) (plist-get face :attributes)))
                (append (plist-get message :faces) nil)))
         ((equal type "layout")
          (w-emacs-remote-mirror--apply-layout
           session (plist-get message :frame) (plist-get message :tree)))
         ((equal type "lines")
          (w-emacs-remote-mirror--apply-lines
           session (plist-get message :window) (plist-get message :start)
           (append (plist-get message :lines) nil)))
         ((equal type "gutter")
          (w-emacs-remote-mirror--apply-gutter
           session (plist-get message :window) (plist-get message :width)
           (append (plist-get message :lines) nil)))
         ((equal type "cursor")
          (w-emacs-remote-mirror--apply-cursor
           session (plist-get message :window) (plist-get message :column)
           (plist-get message :row) (plist-get message :cursor-type)))
         ((equal type "diagram")
          (w-emacs-remote-mirror--apply-diagram
           session (plist-get message :window) (plist-get message :key)
           (plist-get message :name) (plist-get message :text)
           (plist-get message :top) (plist-get message :height)))
         ((equal type "diagram-clear")
          (w-emacs-remote-mirror--apply-diagram-clear
           session (plist-get message :window)))
         ((equal type "bye")
          (let ((reason (plist-get message :reason)))
            (if (equal reason "replaced by a newer client")
                (w-emacs-remote-mirror--replaced session)
              (w-emacs-remote-mirror--lost session reason))))))
    (error
     (message "w_emacs_remote: could not show %s: %s"
              (plist-get message :type) (error-message-string err)))))

;;; Keys

(defun w-emacs-remote-mirror--wire-event (event)
  "Return EVENT as a wire key event, or nil if it is not a key (a mouse event)."
  (cond ((integerp event) event)
        ((and event (symbolp event)) (symbol-name event))))

(defun w-emacs-remote-mirror--send-events (events)
  "Send EVENTS, a list of Emacs events, to the server. Keys sent while
disconnected are dropped, not queued (9)."
  (let* ((session (w-emacs-remote-mirror--current))
         (proc (and session (w-emacs-remote-mirror-session-proc session)))
         (wire (delq nil (mapcar #'w-emacs-remote-mirror--wire-event events))))
    (cond ((not (and proc
                     (w-emacs-remote-mirror--connected-p session)
                     (process-live-p proc)))
           (message "w_emacs_remote: disconnected, so this key was dropped"))
          (wire
           (process-send-string
            proc (w-emacs-remote-protocol-encode
                  (w-emacs-remote-protocol-key wire)))))))

(defun w-emacs-remote-mirror-send-key ()
  "Send the key that ran this command to the server."
  (interactive)
  (w-emacs-remote-mirror--send-events (list last-command-event)))

(defun w-emacs-remote-mirror-send-key-sequence ()
  "Send every key of this command, such as C-c followed by x, to the server."
  (interactive)
  (w-emacs-remote-mirror--send-events (append (this-command-keys-vector) nil)))

(defun w-emacs-remote-mirror--describe (session)
  "Return a one-line description of SESSION's state."
  (let ((label (w-emacs-remote-mirror--label session))
        (text (w-emacs-remote-mirror-session-error session)))
    (pcase (w-emacs-remote-mirror-session-state session)
      ('connected
       (format "connected to %s (%s)" label
               (w-emacs-remote-mirror-session-profile session)))
      ('connecting (format "connecting to %s" label))
      ('reconnecting (format "reconnecting to %s: %s" label text))
      ('stopped "disconnected")
      ('failed (format "stopped: %s" text))
      (_ "not connected"))))

(defun w-emacs-remote-mirror-disconnect ()
  "Disconnect from the server (SPC o t r d, C-c r d)."
  (interactive)
  (let ((session (w-emacs-remote-mirror--current)))
    (if (w-emacs-remote-mirror--in-use-p session)
        (progn
          (w-emacs-remote-mirror--stop session)
          (message "w_emacs_remote: disconnected from %s"
                   (w-emacs-remote-mirror--label session)))
      (message "w_emacs_remote: not connected"))))

(defun w-emacs-remote-mirror-status ()
  "Show the connection state (C-c r s)."
  (interactive)
  (let ((session (w-emacs-remote-mirror--current)))
    (message "w_emacs_remote: %s"
             (if session
                 (w-emacs-remote-mirror--describe session)
               "not connected"))))

(defun w-emacs-remote-mirror-escape-unknown ()
  "Explain the escape keys after C-c r."
  (interactive)
  (message "w_emacs_remote: after C-c r, d disconnects and s shows status"))

(defvar w-emacs-remote-mirror-escape-map
  (let ((map (make-sparse-keymap)))
    (define-key map "d" #'w-emacs-remote-mirror-disconnect)
    (define-key map "s" #'w-emacs-remote-mirror-status)
    (define-key map [t] #'w-emacs-remote-mirror-escape-unknown)
    map)
  "Keys after the escape prefix C-c r (architecture 6.6, D1).")

(defvar w-emacs-remote-mirror-keys-map
  (let ((map (make-sparse-keymap))
        (prefix (make-sparse-keymap)))
    (define-key prefix "r" w-emacs-remote-mirror-escape-map)
    (define-key prefix [t] #'w-emacs-remote-mirror-send-key-sequence)
    (define-key map [t] #'w-emacs-remote-mirror-send-key)
    (define-key map (kbd "C-c") prefix)
    (dolist (event '(mouse-1 mouse-2 mouse-3 down-mouse-1 drag-mouse-1
                             wheel-up wheel-down))
      (define-key map (vector event) #'ignore))
    map)
  "Captures every key in a mirror buffer and sends it to the server.")

(define-minor-mode w-emacs-remote-mirror-keys-mode
  "Send the keys typed in a mirror buffer to the server (architecture 6.6)."
  :lighter " Remote"
  :keymap w-emacs-remote-mirror-keys-map)

;; Give this map priority over evil and other minor-mode maps (see the
;; commentary).
(add-to-list 'emulation-mode-map-alists
             (list (cons 'w-emacs-remote-mirror-keys-mode
                         w-emacs-remote-mirror-keys-map)))

;;; Mode

(define-derived-mode w-emacs-remote-mirror-mode special-mode "Remote"
  "Major mode for a mirror buffer. Keys go to the server (see the keys mode)."
  (setq-local truncate-lines t)
  (setq-local mode-line-format nil)
  (setq-local header-line-format nil)
  (setq-local cursor-type 'box)
  (setq-local cursor-in-non-selected-windows nil)
  (setq-local backup-inhibited t)
  ;; Highlights made on this Emacs would be drawn over the server's faces, and
  ;; the current-line one would hide the server's region. Doom's sticky-window
  ;; current-line highlight checks `global-hl-line-buffers' for each window's
  ;; buffer, and Doom's rule includes special-mode, so an empty value excludes
  ;; the mirror. The mode switch is also off locally. show-paren is off too.
  (setq-local global-hl-line-buffers nil)
  (setq-local global-hl-line-mode nil)
  (setq-local show-paren-mode nil)
  ;; A character the font lacks is drawn as a two-line hex box by default. The
  ;; client gives each row one line, so the bottom of the box is cut off by the
  ;; window below (the mode line, with Doom's icons). A one-line empty box fits.
  (setq-local glyphless-char-display
              (let ((table (copy-sequence glyphless-char-display)))
                (set-char-table-extra-slot table 0 'empty-box)
                table))
  (auto-save-mode -1)
  (when (fboundp 'evil-local-mode)
    (evil-local-mode -1))
  (w-emacs-remote-mirror-keys-mode 1))

(with-eval-after-load 'evil
  (evil-set-initial-state 'w-emacs-remote-mirror-mode 'emacs))

;;; Connect and forget (SPC o t r c, SPC o t r f)

(defun w-emacs-remote-mirror--annotation (entry)
  "Return the prompt annotation for ENTRY: last connected time and result."
  (let ((seen (plist-get entry :last-connected)))
    (format "   %s   %s"
            (if (integerp seen)
                (format-time-string "%Y-%m-%d %H:%M" seen)
              "never")
            (or (plist-get entry :last-result) ""))))

(defun w-emacs-remote-mirror--entry-for-label (entries label)
  "Return the entry in ENTRIES whose user@host:port text is LABEL, or nil."
  (seq-find (lambda (entry)
              (equal (w-emacs-remote-history-label entry) label))
            entries))

(defun w-emacs-remote-mirror--prompt-table (candidates annotate)
  "Return a completion table for CANDIDATES, a list of strings.
ANNOTATE takes a candidate and returns its annotation (6.7)."
  (lambda (string pred action)
    (if (eq action 'metadata)
        `(metadata (annotation-function . ,annotate))
      (complete-with-action action candidates string pred))))

(defun w-emacs-remote-mirror--new-entry ()
  "Ask for the host and user of a new connection, and return its entry."
  (let ((host (string-trim (read-string "SSH host (name or IP): ")))
        (user (string-trim
               (read-string "SSH user: " nil nil (user-login-name)))))
    (unless (and (w-emacs-remote-platform-valid-name-p host)
                 (w-emacs-remote-platform-valid-name-p user))
      (user-error "w_emacs_remote: host or user is not a valid name"))
    (list :host host :user user
          :ssh-port w-emacs-remote-ssh-port
          :server-port w-emacs-remote-server-port
          :identity w-emacs-remote-ssh-identity)))

(defun w-emacs-remote-mirror--found-candidates (saved)
  "Return (LABEL . SERVER) for each server the search found that is not saved."
  (cl-loop for server in w-emacs-remote-history-found
           unless (seq-find (lambda (entry)
                              (equal (plist-get entry :host)
                                     (plist-get server :host)))
                            saved)
           collect (cons (format "found: %s  (%s:%d)"
                                 (plist-get server :name)
                                 (plist-get server :host)
                                 (plist-get server :ssh-port))
                         server)))

(defun w-emacs-remote-mirror--found-user (host)
  "Return the SSH user for HOST: the one from history if known, else asked for."
  (let ((known (seq-find (lambda (entry)
                           (equal (plist-get entry :host) host))
                         (w-emacs-remote-history-entries))))
    (if known
        (plist-get known :user)
      (string-trim (read-string (format "SSH user for %s: " host) nil nil
                                (user-login-name))))))

(defun w-emacs-remote-mirror--found-entry (server)
  "Return the connection entry for SERVER, a server the search found."
  (let* ((host (plist-get server :host))
         (user (w-emacs-remote-mirror--found-user host)))
    (unless (and (w-emacs-remote-platform-valid-name-p host)
                 (w-emacs-remote-platform-valid-name-p user))
      (user-error "w_emacs_remote: host or user is not a valid name"))
    (list :host host :user user
          :ssh-port (plist-get server :ssh-port)
          :server-port w-emacs-remote-server-port
          :identity w-emacs-remote-ssh-identity)))

(defun w-emacs-remote-mirror--choose-entry ()
  "Ask which saved connection to use, a server the search found, or a new one."
  (let* ((saved (w-emacs-remote-history-entries))
         (found (w-emacs-remote-mirror--found-candidates saved))
         (new "New connection")
         (labels (append (mapcar #'w-emacs-remote-history-label saved)
                         (mapcar #'car found)
                         (list new)))
         (annotate (lambda (candidate)
                     (let ((entry (w-emacs-remote-mirror--entry-for-label
                                   saved candidate)))
                       (cond (entry (w-emacs-remote-mirror--annotation entry))
                             ((assoc candidate found) "   found on the LAN")
                             (t "")))))
         (choice (completing-read
                  "Connect to: "
                  (w-emacs-remote-mirror--prompt-table labels annotate)
                  nil t nil nil (car labels))))
    (cond ((equal choice new)
           (w-emacs-remote-mirror--new-entry))
          ((assoc choice found)
           (w-emacs-remote-mirror--found-entry (cdr (assoc choice found))))
          (t (w-emacs-remote-mirror--entry-for-label saved choice)))))

(defun w-emacs-remote-mirror--connect-entry (entry)
  "Connect to ENTRY, a plist of host, user, ports and identity (6.7)."
  (w-emacs-remote-mirror--check-free)
  (w-emacs-remote-mirror--discard-old)
  (let ((session (make-w-emacs-remote-mirror-session
                  :port (plist-get entry :server-port)
                  :entry entry
                  :label (format "%s:%s" (plist-get entry :host)
                                 (plist-get entry :server-port)))))
    (w-emacs-remote-history-record entry "connecting")
    (w-emacs-remote-mirror--start session)
    (message "w_emacs_remote: connected to %s"
             (w-emacs-remote-mirror--label session))
    session))

;;;###autoload
(defun w-emacs-remote-mirror-connect ()
  "Connect to a saved server, or to a new one, over SSH (SPC o t r c)."
  (interactive)
  (w-emacs-remote-mirror--check-free)
  (w-emacs-remote-mirror--connect-entry (w-emacs-remote-mirror--choose-entry)))

;;;###autoload
(defun w-emacs-remote-mirror-forget ()
  "Remove a saved connection from the list (SPC o t r f, D9)."
  (interactive)
  (let ((saved (w-emacs-remote-history-entries)))
    (unless saved
      (user-error "w_emacs_remote: there are no saved connections"))
    (let* ((labels (mapcar #'w-emacs-remote-history-label saved))
           (choice (completing-read "Forget connection: " labels nil t)))
      (w-emacs-remote-history-remove
       (w-emacs-remote-mirror--entry-for-label saved choice))
      (message "w_emacs_remote: forgot %s" choice))))

;;; Entry point

;;;###autoload
(defun w-emacs-remote-mirror-open (port)
  "Connect to the server on 127.0.0.1 at PORT and mirror its frame (SPC o t c)."
  (interactive (list (read-number "Server port: "
                                  w-emacs-remote-server-port)))
  (w-emacs-remote-mirror--check-free)
  (w-emacs-remote-mirror--discard-old)
  (let ((session (make-w-emacs-remote-mirror-session
                  :port port
                  :label (format "127.0.0.1:%d" port))))
    (w-emacs-remote-mirror--start session)
    (message "w_emacs_remote: connected to 127.0.0.1:%d" port)
    session))

(provide 'w-emacs-remote-mirror)
;;; w-emacs-remote-mirror.el ends here
