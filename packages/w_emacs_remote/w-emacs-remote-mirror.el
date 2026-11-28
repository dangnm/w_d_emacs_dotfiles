;;; w-emacs-remote-mirror.el --- Client mirror  -*- lexical-binding: t; -*-

;;; Commentary:

;; The client side (architecture 6.3 to 6.6). `w-emacs-remote-mirror-open'
;; connects to a server and makes a frame with no minibuffer of its own. The
;; server's layout is rebuilt in that frame: each server window gets a mirror
;; buffer, and the frame is split to the same sizes. The server's minibuffer
;; is one of those windows. The frame is resized to the server's size in
;; characters, so the layouts match.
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
(require 'w-emacs-remote-protocol)
(require 'w-emacs-remote-client)
(require 'w-emacs-remote-server)

(declare-function evil-local-mode "evil")
(declare-function evil-set-initial-state "evil")

(cl-defstruct w-emacs-remote-mirror-session
  "One connection to a server and the frame and buffers that show it."
  proc port frame buffers)

(defvar-local w-emacs-remote-mirror--session nil
  "The session this mirror buffer belongs to.")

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

;;; Buffers

(defun w-emacs-remote-mirror--buffer (session id)
  "Return the mirror buffer for window ID in SESSION, making it if needed."
  (or (cdr (assq id (w-emacs-remote-mirror-session-buffers session)))
      (let ((buffer (generate-new-buffer
                     (format "*remote:127.0.0.1:%d:%d*"
                             (w-emacs-remote-mirror-session-port session)
                             id))))
        (with-current-buffer buffer
          (w-emacs-remote-mirror-mode)
          (setq w-emacs-remote-mirror--session session))
        (push (cons id buffer) (w-emacs-remote-mirror-session-buffers session))
        buffer)))

(defun w-emacs-remote-mirror--reset (buffer lines)
  "Empty BUFFER, then give it LINES empty lines."
  (with-current-buffer buffer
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

(defun w-emacs-remote-mirror--build (window node buffer-for)
  "Show layout NODE in WINDOW, splitting WINDOW to match the node sizes.
BUFFER-FOR maps a window ID to its buffer. Return the (ID . WINDOW) pairs."
  (if (plist-get node :split)
      (let* ((stacked (equal (plist-get node :split) "stacked"))
             (size-key (if stacked :lines :cells))
             (children (append (plist-get node :children) nil))
             (result nil))
        (while (cdr children)
          (let* ((child (car children))
                 (new (split-window window (plist-get child size-key)
                                    (if stacked 'below 'right))))
            (setq result (append result
                                 (w-emacs-remote-mirror--build
                                  window child buffer-for)))
            (setq window new
                  children (cdr children))))
        (append result
                (w-emacs-remote-mirror--build window (car children)
                                              buffer-for)))
    (set-window-buffer window (funcall buffer-for (plist-get node :window)))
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
    (when frame
      (set-frame-size frame (plist-get frame-size :cells)
                      (plist-get frame-size :lines))
      (let ((root (frame-first-window frame)))
        (delete-other-windows root)
        (w-emacs-remote-mirror--build
         root tree
         (lambda (id) (w-emacs-remote-mirror--buffer session id)))))))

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

(defun w-emacs-remote-mirror--apply-lines (session window start lines)
  "Replace rows from START in WINDOW's mirror with LINES, a list of plists.
Each plist has :text and :runs, a JSON array of runs."
  (with-current-buffer (w-emacs-remote-mirror--buffer session window)
    (let ((inhibit-read-only t))
      (cl-loop for line in lines
               for index from start
               do (w-emacs-remote-mirror--apply-row
                   index (plist-get line :text)
                   (append (plist-get line :runs) nil))))))

(defun w-emacs-remote-mirror--apply-cursor (session window column row)
  "Put point at COLUMN cells into ROW of WINDOW's mirror, and select it."
  (let ((buffer (w-emacs-remote-mirror--buffer session window)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (goto-char (point-min))
        (unless (zerop (forward-line row))
          (error "cursor row %d is past the end of the mirror" row))
        (let ((end (line-end-position))
              (pos (point))
              (cells 0))
          (while (and (< pos end) (< cells column))
            (setq cells (+ cells (char-width (char-after pos)))
                  pos (1+ pos)))
          (goto-char pos)
          (dolist (win (get-buffer-window-list buffer nil t))
            (set-window-point win pos)))))
    (let ((frame (w-emacs-remote-mirror-session-frame session)))
      (when frame
        (let ((win (get-buffer-window buffer frame)))
          (when win
            (select-window win)))))))

(defun w-emacs-remote-mirror--disconnected (reason)
  "Tell the user the mirror lost its server, for REASON."
  (message "w_emacs_remote: disconnected: %s" reason))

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
         ((equal type "cursor")
          (w-emacs-remote-mirror--apply-cursor
           session (plist-get message :window) (plist-get message :column)
           (plist-get message :row)))
         ((equal type "bye")
          (w-emacs-remote-mirror--disconnected (plist-get message :reason)))))
    (error
     (message "w_emacs_remote: could not show %s: %s"
              (plist-get message :type) (error-message-string err)))))

;;; Keys

(defun w-emacs-remote-mirror--wire-event (event)
  "Return EVENT as a wire key event, or nil if it is not a key (a mouse event)."
  (cond ((integerp event) event)
        ((and event (symbolp event)) (symbol-name event))))

(defun w-emacs-remote-mirror--send-events (events)
  "Send EVENTS, a list of Emacs events, to the server of this mirror."
  (let* ((session w-emacs-remote-mirror--session)
         (proc (and session (w-emacs-remote-mirror-session-proc session)))
         (wire (delq nil (mapcar #'w-emacs-remote-mirror--wire-event events))))
    (cond ((not (and proc (process-live-p proc)))
           (message "w_emacs_remote: not connected"))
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

(defun w-emacs-remote-mirror--proc ()
  "Return the connection process of the mirror in the current buffer, or nil."
  (and w-emacs-remote-mirror--session
       (w-emacs-remote-mirror-session-proc w-emacs-remote-mirror--session)))

(defun w-emacs-remote-mirror-disconnect ()
  "Disconnect this mirror from its server."
  (interactive)
  (let ((proc (w-emacs-remote-mirror--proc)))
    (when (and proc (process-live-p proc))
      (w-emacs-remote-client-close proc))
    (message "w_emacs_remote: disconnected")))

(defun w-emacs-remote-mirror-status ()
  "Show whether this mirror is connected."
  (interactive)
  (let ((proc (w-emacs-remote-mirror--proc)))
    (message "w_emacs_remote: %s"
             (if (and proc (process-live-p proc))
                 "connected" "not connected"))))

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
  (auto-save-mode -1)
  (when (fboundp 'evil-local-mode)
    (evil-local-mode -1))
  (w-emacs-remote-mirror-keys-mode 1))

(with-eval-after-load 'evil
  (evil-set-initial-state 'w-emacs-remote-mirror-mode 'emacs))

;;; Entry point

;;;###autoload
(defun w-emacs-remote-mirror-open (port)
  "Connect to the server on 127.0.0.1 at PORT and mirror its frame."
  (interactive (list (read-number "Server port: "
                                  w-emacs-remote-server-port)))
  (let* ((proc (w-emacs-remote-client-open port))
         (session (make-w-emacs-remote-mirror-session :proc proc :port port)))
    (condition-case err
        (progn
          (w-emacs-remote-client-hello proc)
          (setf (w-emacs-remote-mirror-session-frame session)
                (make-frame (list (cons 'name
                                        (format "remote: 127.0.0.1:%d" port))
                                  (cons 'minibuffer nil))))
          (w-emacs-remote-client-set-handler
           proc (lambda (message)
                  (w-emacs-remote-mirror--handle session message)))
          (message "w_emacs_remote: connected to 127.0.0.1:%d" port)
          session)
      (error
       (when (process-live-p proc)
         (delete-process proc))
       (signal (car err) (cdr err))))))

(provide 'w-emacs-remote-mirror)
;;; w-emacs-remote-mirror.el ends here
