;;; w-emacs-remote-protocol.el --- Wire format  -*- lexical-binding: t; -*-

;;; Commentary:

;; Framing and messages from architecture.txt, sections 7.1 and 7.2.
;; Each message is one JSON object on one line, with a string "type" field.
;; This file does no I/O. It turns text into messages and back, so it can be
;; tested without sockets.

;;; Code:

(require 'json)

(defgroup w-emacs-remote nil
  "Mirror and drive a GUI Emacs on another machine over SSH."
  :group 'applications
  :prefix "w-emacs-remote-")

(define-error 'w-emacs-remote-protocol-error "w_emacs_remote protocol error")

;; A stop that a retry will not fix: an unsupported platform, a missing ssh
;; program, a host key or login failure. Reconnect gives up on these (6.2).
(define-error 'w-emacs-remote-fatal "w_emacs_remote" 'user-error)

(defconst w-emacs-remote-protocol-version 3
  "Protocol version sent in hello and welcome (architecture 7.2).
Version 2 adds the client's ack messages, which the server's flow control needs.
Version 3 adds the gutter message: line numbers and fringe bitmaps.")

(defconst w-emacs-remote-protocol-max-line-bytes (* 4 1024 1024)
  "Largest line accepted from a peer, in bytes. A longer line is an error.")

(defun w-emacs-remote-protocol--fail (format-string &rest args)
  "Signal `w-emacs-remote-protocol-error' with the formatted message."
  (signal 'w-emacs-remote-protocol-error
          (list (apply #'format format-string args))))

;;; Encoding and decoding

(defun w-emacs-remote-protocol-encode (message)
  "Return MESSAGE, a plist with a :type key, as one line ending in a newline.
The text is multibyte, so the process coding system (UTF-8) encodes it."
  (concat (decode-coding-string (json-serialize message) 'utf-8) "\n"))

(defun w-emacs-remote-protocol-decode (line)
  "Parse LINE, one message without its newline, into a plist.
Signal `w-emacs-remote-protocol-error' unless LINE is a JSON object with a
string \"type\" field."
  (let ((message
         (condition-case err
             (json-parse-string line :object-type 'plist)
           (json-parse-error
            (w-emacs-remote-protocol--fail
             "bad JSON: %s" (error-message-string err))))))
    (unless (and (listp message) (stringp (plist-get message :type)))
      (w-emacs-remote-protocol--fail "message has no string type field"))
    message))

;;; Framing

(defun w-emacs-remote-protocol--check-size (text)
  "Signal an error if TEXT is longer than the line limit."
  (when (> (string-bytes text) w-emacs-remote-protocol-max-line-bytes)
    (w-emacs-remote-protocol--fail "line too long (over %d bytes)"
                                   w-emacs-remote-protocol-max-line-bytes)))

(defun w-emacs-remote-protocol-split (pending chunk)
  "Add CHUNK, newly received text, to PENDING, the unfinished text so far.
Return (LINES . REST). LINES are the complete lines in order, without their
newlines. REST is the unfinished tail; pass it back as PENDING with the next
chunk. Signal `w-emacs-remote-protocol-error' if a line is too long."
  (let ((text (concat pending chunk))
        (start 0)
        lines)
    (while (string-match "\n" text start)
      (let ((line (substring text start (match-beginning 0))))
        (w-emacs-remote-protocol--check-size line)
        (push line lines))
      (setq start (match-end 0)))
    (let ((rest (substring text start)))
      (w-emacs-remote-protocol--check-size rest)
      (cons (nreverse lines) rest))))

;;; Message builders

(defun w-emacs-remote-protocol-hello (client columns rows &optional features)
  "Return a hello message from CLIENT, a name, with the client's frame size.
FEATURES is a list of names for what the client can show beyond the base
protocol, such as \"diagram\". The server sends a feature's messages only to a
client that names it. The field is left out when FEATURES is nil, so an older
server, which ignores unknown fields, sees the same hello as before."
  (append (list :type "hello"
                :version w-emacs-remote-protocol-version
                :client client
                :columns columns
                :rows rows)
          (when features
            (list :features (vconcat features)))))

(defun w-emacs-remote-protocol-welcome (server)
  "Return a welcome message naming SERVER."
  (list :type "welcome"
        :version w-emacs-remote-protocol-version
        :server server))

(defun w-emacs-remote-protocol-ping (timestamp)
  "Return a ping carrying TIMESTAMP, an integer."
  (list :type "ping" :timestamp timestamp))

(defun w-emacs-remote-protocol-pong (timestamp)
  "Return a pong that echoes TIMESTAMP from a ping."
  (list :type "pong" :timestamp timestamp))

(defun w-emacs-remote-protocol-bye (reason)
  "Return a bye message. REASON is a readable string."
  (list :type "bye" :reason reason))

(defun w-emacs-remote-protocol-resize (columns rows)
  "Return a resize message: the client's frame is COLUMNS by ROWS cells (D2)."
  (list :type "resize" :columns columns :rows rows))

(defun w-emacs-remote-protocol-ack (received)
  "Return an ack: the client has read RECEIVED characters of the server's messages."
  (list :type "ack" :received received))

(defun w-emacs-remote-protocol-gutter (window width lines)
  "Return a gutter message for WINDOW: the margin and fringe marks of its rows.
WIDTH is the margin width in characters. LINES has one (NUMBER SIDE BITMAP
FACE-ID) for each row. NUMBER is the margin text, \"\" for none. SIDE is \"left\"
or \"right\" for a fringe bitmap, \"\" for none. BITMAP is its name, \"\" for none.
FACE-ID is the bitmap's face, -1 for none."
  (list :type "gutter" :window window :width width
        :lines (vconcat
                (mapcar (lambda (entry)
                          (list :number (nth 0 entry) :side (nth 1 entry)
                                :bitmap (nth 2 entry) :face (nth 3 entry)))
                        lines))))

(defun w-emacs-remote-protocol--attribute-name (name)
  "Return NAME, a keyword such as :foreground or a string, as a string."
  (if (keywordp name) (substring (symbol-name name) 1) name))

(defun w-emacs-remote-protocol-key (events)
  "Return a key message. EVENTS is a list of key events: an integer for a
character with modifier bits, or a string naming a symbol event (\"f5\")."
  (list :type "key" :events (vconcat events)))

(defun w-emacs-remote-protocol-faces (faces)
  "Return a faces message. FACES is a list of (ID . ATTRIBUTES).
ATTRIBUTES is a list of (NAME . VALUE). NAME is a keyword or a string, and
VALUE is a string, a number, or t."
  (list :type "faces"
        :faces
        (vconcat
         (mapcar (lambda (face)
                   (list :id (car face)
                         :attributes
                         (vconcat
                          (mapcar (lambda (pair)
                                    (vector
                                     (w-emacs-remote-protocol--attribute-name
                                      (car pair))
                                     (cdr pair)))
                                  (cdr face)))))
                 faces))))

(defun w-emacs-remote-protocol--node (node)
  "Return layout NODE, a snapshot node, in the wire form.
A leaf is {window, kind, lines, cells}. A split is {split, lines, cells,
children}, where split is \"stacked\" or \"side\"."
  (if (plist-get node :split)
      (list :split (plist-get node :split)
            :lines (plist-get node :lines) :cells (plist-get node :cells)
            :children
            (vconcat (mapcar #'w-emacs-remote-protocol--node
                             (plist-get node :children))))
    (list :window (plist-get node :id) :kind (plist-get node :kind)
          :lines (plist-get node :lines) :cells (plist-get node :cells))))

(defun w-emacs-remote-protocol-layout (frame tree)
  "Return a layout message. FRAME is (:cells C :lines L), the frame size in
characters. TREE is the snapshot node for the whole frame."
  (list :type "layout" :frame frame :tree (w-emacs-remote-protocol--node tree)))

(defun w-emacs-remote-protocol-lines (window start rows)
  "Return a lines message for WINDOW, starting at row START.
ROWS is a list of (TEXT . RUNS). Each run is (START LENGTH FACE-ID), counted
in characters of TEXT."
  (list :type "lines" :window window :start start
        :lines
        (vconcat
         (mapcar (lambda (row)
                   (list :text (car row)
                         :runs
                         (vconcat
                          (mapcar (lambda (run)
                                    (vector (nth 0 run) (nth 1 run)
                                            (nth 2 run)))
                                  (cdr row)))))
                 rows))))

(defun w-emacs-remote-protocol-diagram (window key name text top height)
  "Return a diagram message for WINDOW, a window whose image is a diagram.
TEXT is the Mermaid source of the diagram NAME. KEY is the SHA-256 of its bytes,
in hex. The diagram is drawn over the window's body rows, from row TOP for
HEIGHT rows. The server still sends the window's own rows, which the client
shows when it cannot draw the diagram."
  (list :type "diagram" :window window :key key :name name :text text
        :top top :height height))

(defun w-emacs-remote-protocol-diagram-clear (window)
  "Return a message that removes the diagram drawn over WINDOW's rows."
  (list :type "diagram-clear" :window window))

(defun w-emacs-remote-protocol-cursor (window column row shape)
  "Return a cursor message: COLUMN cells and ROW lines into WINDOW.
SHAPE is a name: box, hollow, bar, hbar, or none."
  (list :type "cursor" :window window :column column :row row
        :cursor-type shape))

(defun w-emacs-remote-protocol-version-problem (version)
  "Return a readable problem if VERSION is not ours, otherwise nil."
  (unless (eql version w-emacs-remote-protocol-version)
    (format "protocol version mismatch: peer %S, this side %d"
            version w-emacs-remote-protocol-version)))

(provide 'w-emacs-remote-protocol)
;;; w-emacs-remote-protocol.el ends here
