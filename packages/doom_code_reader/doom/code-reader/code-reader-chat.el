;;; code-reader-chat.el --- Ask Claude about one section -*- lexical-binding: t; -*-

;;; Commentary:

;; A question box sits under the explanation pane.  A question is about the
;; highlighted section, which is the section that holds the source point, or about
;; the highlighted line when that line has a detail entry on screen.  The engine
;; answers with a `follow_up' request, or a `follow_up_line' request for a line.  The
;; answer is kept with the section (or under the line's entry), so the engine keeps it
;; for later explanations.
;;
;; In the box, RET sends the question.  In the explanation pane, `, a' moves to
;; the box.  Each question gets a view id of its own, so it never cancels the
;; explanation that is still running.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'code-reader-transport)
(require 'code-reader-session)
(require 'code-reader-ui)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core"
                  (state keymap key def &rest bindings))
(declare-function evil-insert-state "evil-commands" (&optional arg))

(defconst code-reader-chat-lines 11
  "Lines of the bottom panel below the explanation pane.
The panel shows the key table or the question box, one at a time, so it is as
tall as the key table.  The question box uses its header line and the first
line below it; the rest of the panel stays blank.")

(defvar code-reader-chat--panel nil
  "The bottom panel's window below the explanation pane, or nil when it is not shown.")

(defvar code-reader-chat--panel-view nil
  "The view whose question box the bottom panel shows.")

(defvar code-reader-chat--pending nil
  "Alist of (REQUEST-ID . VIEW) for questions the engine has not answered yet.")

(defvar code-reader-chat-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'code-reader-chat-send)
    (define-key map (kbd "DEL") #'code-reader-chat-backspace)
    (define-key map (kbd "<backspace>") #'code-reader-chat-backspace)
    ;; ESC ESC ESC would delete the other windows; keep the layout instead.
    (define-key map [remap keyboard-escape-quit] #'code-reader-ui-keep-layout-on-escape)
    map)
  "Keymap for `code-reader-chat-mode'.")

(define-derived-mode code-reader-chat-mode fundamental-mode "Code-Reader-Chat"
  "Major mode for the question box under the Code Reader explanation pane.
RET sends the question about the highlighted section."
  (setq-local truncate-lines t
              mode-line-format nil
              header-line-format nil
              display-line-numbers nil
              cursor-type t))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'code-reader-chat-mode 'insert))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'insert code-reader-chat-mode-map
      (kbd "RET") #'code-reader-chat-send
      (kbd "DEL") #'code-reader-chat-backspace
      (kbd "<backspace>") #'code-reader-chat-backspace)))

(defvar-local code-reader-chat--view nil
  "The view whose question box this buffer is.")

(defvar-local code-reader-chat--status nil
  "Cons of (TARGET-KEY . TEXT).  TEXT is shown only while TARGET-KEY is the target.")

(defvar-local code-reader-chat--subject nil
  "The diagram this box asks about, or nil for a question about the text.
A plist: :diagram is the diagram's file name; :kind is \"change\" (the agent
changes the diagram) or \"question\" (the agent answers, and the diagram stays
as it is); :after is called with the answer; :cancel, when given, closes the
box (see `code-reader-chat-cancel').")

(defvar-local code-reader-chat--empty-backspace nil
  "Non-nil when the last backspace found the question box empty.
A second backspace in a row then closes the box.")

(defvar code-reader-chat--subjects nil
  "Alist of (REQUEST-ID . SUBJECT) for the diagram requests not yet answered.")

(defun code-reader-chat--subject (view)
  "Return the diagram that VIEW's question box asks about, or nil."
  (let ((buffer (code-reader-chat--buffer-of view)))
    (and buffer (buffer-local-value 'code-reader-chat--subject buffer))))

(defun code-reader-chat--subject-question-p (subject)
  "Return non-nil when SUBJECT, a diagram, is a question, not a change to it."
  (equal (plist-get subject :kind) "question"))

;;; Buffer and window

(defun code-reader-chat--buffer-of (view)
  "Return VIEW's question box buffer, or nil when there is none."
  (let ((buffer (code-reader-view-chat-buffer view)))
    (and (buffer-live-p buffer) buffer)))

(defun code-reader-chat--ensure-buffer (view)
  "Return VIEW's question box buffer, creating it on first use."
  (or (code-reader-chat--buffer-of view)
      (let ((buffer (generate-new-buffer
                     (format "*code-reader-chat: %s*"
                             (file-name-nondirectory (code-reader-view-file view))))))
        (with-current-buffer buffer
          (code-reader-chat-mode)
          (setq code-reader-chat--view view))
        (setf (code-reader-view-chat-buffer view) buffer)
        buffer)))

;;; Bottom panel
;;
;; The panel is one window under the explanation pane.  It shows the key table
;; (the guide's buffer) while the cursor is in the explanation, and the question
;; box otherwise.  Switching what it shows never creates or deletes a window, so
;; nothing else in the layout moves.

(defun code-reader-chat-panel-window ()
  "Return the bottom panel's window, or nil when it is not shown."
  (and (window-live-p code-reader-chat--panel) code-reader-chat--panel))

(defun code-reader-chat--window (_view)
  "Return the bottom panel's window, or nil when it is not shown."
  (code-reader-chat-panel-window))

(defun code-reader-chat-panel-show (buffer)
  "Show BUFFER in the bottom panel, when the panel is shown."
  (let ((window (code-reader-chat-panel-window)))
    (when (and window (buffer-live-p buffer) (not (eq (window-buffer window) buffer)))
      (set-window-buffer window buffer))))

(defun code-reader-chat-panel-return-to-box ()
  "Make the bottom panel show the question box, with point at the end of the question.
The key table is cleared this way when the panel is selected or the cursor leaves
the explanation pane.  When the box is already shown, nothing moves, so typing
is never disturbed."
  (let* ((window (code-reader-chat-panel-window))
         (box (and code-reader-chat--panel-view
                   (code-reader-chat--buffer-of code-reader-chat--panel-view))))
    (when (and window (buffer-live-p box) (not (eq (window-buffer window) box)))
      (set-window-buffer window box)
      (set-window-point window (with-current-buffer box (point-max)))
      ;; A window's buffer does not become current by itself.  The next keys must go
      ;; to the box, so make it current when the panel is the selected window.
      (when (eq window (selected-window))
        (set-buffer box)))))

(defun code-reader-chat-show (view explanation-window)
  "Show VIEW's bottom panel below EXPLANATION-WINDOW, with the question box in it.
The panel is created once.  When it is already shown, it is switched to the
question box.  Does nothing when EXPLANATION-WINDOW is not live."
  (when (window-live-p explanation-window)
    (let ((buffer (code-reader-chat--ensure-buffer view)))
      (setq code-reader-chat--panel-view view)
      (if (code-reader-chat-panel-window)
          (code-reader-chat-panel-show buffer)
        (let ((window (condition-case nil
                          (split-window explanation-window (- code-reader-chat-lines) 'below)
                        (error nil))))
          (when (window-live-p window)
            (setq code-reader-chat--panel window)
            (set-window-buffer window buffer)
            (set-window-parameter window 'no-delete-other-windows t)
            ;; Moving between windows (SPC w j and the others) skips the panel, so the cursor
            ;; goes on to the picture or the source.  `, j' and a click still reach the panel.
            (set-window-parameter window 'no-other-window t)
            (code-reader-session-settle-explanation view))))
      (code-reader-chat-refresh view))))

(defun code-reader-chat-hide (view)
  "Remove the bottom panel, if it is shown."
  (let ((window (code-reader-chat-panel-window)))
    (when window
      (ignore-errors (delete-window window))
      (setq code-reader-chat--panel nil)
      (code-reader-session-settle-explanation view))))

(defun code-reader-chat-release-panel ()
  "Hide the bottom panel unless the cursor is in it.
The panel is on screen only while the cursor is there, so that the explanation
takes the whole column the rest of the time.  The question box's text is kept."
  (let ((window (code-reader-chat-panel-window)))
    (when (and window (not (eq window (selected-window))))
      (ignore-errors (delete-window window))
      (setq code-reader-chat--panel nil)
      (when code-reader-chat--panel-view
        (code-reader-session-settle-explanation code-reader-chat--panel-view)))))

(defun code-reader-chat--go-to-box (view)
  "Select VIEW's question box under the explanation pane, ready to type.
The box is shown first when the panel is not on screen."
  (code-reader-chat-show view (code-reader-ui-explanation-window view))
  (let ((window (code-reader-chat-panel-window)))
    (unless window
      (user-error "Code Reader: the question box could not be shown"))
    (code-reader-chat-panel-return-to-box)
    (select-window window)
    (goto-char (point-max))
    (when (fboundp 'evil-insert-state)
      (evil-insert-state))))

(defun code-reader-chat-focus ()
  "Ask about the highlighted section, in the question box under the explanation pane.
On the Changed files list, or under it, the question is about the change as a whole."
  (interactive)
  (let* ((view (or (code-reader-session-view-of (current-buffer))
                   (user-error "Code Reader: no explanation here")))
         (subject (and (code-reader-ui-in-changed-section-p) (list :changed-files t))))
    ;; Any other question from the explanation asks about the section again, not about a diagram.
    (with-current-buffer (code-reader-chat--ensure-buffer view)
      (setq code-reader-chat--subject subject))
    (code-reader-chat--go-to-box view)))

(defun code-reader-chat-go-to-box ()
  "Move to the question box under the explanation pane, ready to type (`, j').
Unlike `code-reader-chat-focus', it keeps what the box is already set to ask about."
  (interactive)
  (code-reader-chat--go-to-box
   (or (code-reader-session-view-of (current-buffer))
       (user-error "Code Reader: no explanation here"))))

(defun code-reader-chat-ask-diagram (view window subject)
  "Show VIEW's question box in WINDOW, to ask about the diagram in SUBJECT.
SUBJECT is a plist with :diagram, the diagram's file name, :kind (see
`code-reader-chat--subject'), and :after, a function that is called with the
engine's answer.  RET sends the question, and the box takes the focus."
  (let ((buffer (code-reader-chat--ensure-buffer view)))
    (with-current-buffer buffer
      (setq code-reader-chat--subject subject
            code-reader-chat--status nil))
    (set-window-buffer window buffer)
    (select-window window)
    (code-reader-chat-refresh view)
    (goto-char (point-max))
    (when (fboundp 'evil-insert-state)
      (evil-insert-state))))

;;; Drawing

(defun code-reader-chat--target (view)
  "Return the section the question box is about: VIEW's highlighted section, or nil."
  (let ((id (code-reader-view-active-section-id view)))
    (and id (code-reader-session-section-by-id view id))))

(defun code-reader-chat--line-target (view)
  "Return the source line the question box is about, or nil for the whole section.
The line is the one highlighted in VIEW, when its detail entry is on screen.  Without a
detail entry, the question is about the section, as before."
  (let ((section (code-reader-chat--target view))
        (line (code-reader-view-active-detail-line view)))
    (and section line
         (code-reader-ui-detail-entry-for-line view section line)
         line)))

(defun code-reader-chat--target-key (view)
  "Return the question box's target as a key: (START END LINE) for a section,
(diagram NAME) for a diagram, (changed-files) for the Changed files list, or
nil when there is none."
  (let ((subject (code-reader-chat--subject view)))
    (cond
     ((and subject (plist-get subject :changed-files)) (list 'changed-files))
     (subject (list 'diagram (plist-get subject :diagram)))
     (t (let ((section (code-reader-chat--target view)))
          (and section (list (plist-get section :start-line) (plist-get section :end-line)
                             (code-reader-chat--line-target view))))))))

(defun code-reader-chat--range-text (start end)
  "Return START..END as text for a header."
  (if (= start end)
      (format "line %d" start)
    (format "lines %d–%d" start end)))

(defun code-reader-chat--header (view)
  "Return the header line of VIEW's question box: the list, the diagram, or the
section."
  (let ((subject (code-reader-chat--subject view)))
    (cond
     ((and subject (plist-get subject :changed-files)) (code-reader-chat--changed-subject-header))
     (subject (code-reader-chat--subject-header subject))
     (t (code-reader-chat--section-header view)))))

(defun code-reader-chat--changed-subject-header ()
  "Return the header line of a question box that asks about the files the branch
changed."
  (let ((status (and code-reader-chat--status
                     (equal (car code-reader-chat--status) (list 'changed-files))
                     (cdr code-reader-chat--status))))
    (concat " " (propertize "Ask about the changed files" 'face 'bold)
            (if status (concat "  —  " status) "")
            "   RET sends")))

(defun code-reader-chat--subject-header (subject)
  "Return the header line of a question box about a diagram: a change to it, or a
question that leaves it as it is."
  (let* ((key (list 'diagram (plist-get subject :diagram)))
         (status (and code-reader-chat--status
                      (equal (car code-reader-chat--status) key)
                      (cdr code-reader-chat--status)))
         (title (if (code-reader-chat--subject-question-p subject)
                    (format "Question about diagram %s. The diagram is not changed."
                            (plist-get subject :diagram))
                  (format "Change the diagram %s" (plist-get subject :diagram)))))
    (concat " " (propertize title 'face 'bold)
            (if status (concat "  —  " status) "")
            "   RET sends")))

(defun code-reader-chat--section-header (view)
  "Return the header line of VIEW's question box for the section it is about."
  (let* ((section (code-reader-chat--target view))
         (key (code-reader-chat--target-key view))
         (line (code-reader-chat--line-target view))
         (status (and code-reader-chat--status
                      (equal (car code-reader-chat--status) key)
                      (cdr code-reader-chat--status)))
         (where (if section
                    (let* ((title (plist-get section :title))
                           (start (plist-get section :start-line))
                           (end (plist-get section :end-line))
                           (range (code-reader-chat--range-text start end)))
                      (format "About %s%s"
                              (cond ((null line) range)
                                    ((= start end) (format "line %d" line))
                                    (t (format "line %d of %s" line range)))
                              (if (and (stringp title) (not (string-empty-p title)))
                                  (format " · %s" title)
                                "")))
                  "Move the cursor into a section in the source to choose it")))
    (concat " " (propertize where 'face 'bold)
            (if status (concat "  —  " status) "")
            (if section "   RET sends" ""))))

(defun code-reader-chat--input-text ()
  "Return the question typed so far: the whole text of the current question box.
The header is the window's header line, not buffer text, so the box holds only
what the reader typed, wherever point is."
  (buffer-substring-no-properties (point-min) (point-max)))

(defun code-reader-chat-refresh (view)
  "Redraw VIEW's question box header.  The question typed so far is left alone."
  (let ((buffer (code-reader-chat--buffer-of view)))
    (when buffer
      (with-current-buffer buffer
        (setq header-line-format (code-reader-chat--header view))))))

(defun code-reader-chat--set-status (view text)
  "Show TEXT in VIEW's question box, for the section that is the target now."
  (let ((buffer (code-reader-chat--buffer-of view)))
    (when buffer
      (with-current-buffer buffer
        (setq code-reader-chat--status (cons (code-reader-chat--target-key view) text)))
      (code-reader-chat-refresh view))))

;;; Asking

(defun code-reader-chat--request (view section question id &optional line)
  "Return the request that asks QUESTION about SECTION of VIEW, or about LINE of it when given.
A question about a line is a follow_up_line request, and the answer goes under that line's
detail entry.  The request has a view id of its own, so it never supersedes the explanation.
It names the explanation that the answer is added to."
  (unless (code-reader-view-explanation-key view)
    (user-error "Code Reader: there is no explanation to ask about yet"))
  (let ((request (with-current-buffer (code-reader-view-source-buffer view)
                   (code-reader-session-build-request
                    :id id :task (if line "follow_up_line" "follow_up")
                    :start-line (plist-get section :start-line)
                    :end-line (plist-get section :end-line)))))
    (setq request (plist-put request :view (format "%s#chat-%s" (code-reader-view-file view) id)))
    (setq request (plist-put request :explanation_key (code-reader-view-explanation-key view)))
    (setq request (plist-put request :question question))
    (if line (plist-put request :line line) request)))

(defun code-reader-chat-send ()
  "Send the question typed in the box.  In the box of the Changed files list,
the question asks about the change as a whole.  In the box of a diagram, it
asks the agent to change that diagram, or, for a question about it, asks
about the diagram and leaves it as it is.  Otherwise it asks about the
highlighted line, or else the highlighted section."
  (interactive)
  (let* ((view (or code-reader-chat--view (user-error "Code Reader: this is not a question box")))
         (subject (code-reader-chat--subject view)))
    (if (null subject)
        (code-reader-chat--send-section)
      (let ((question (string-trim (code-reader-chat--input-text))))
        (when (string-empty-p question)
          (user-error "Code Reader: type a question first"))
        (if (plist-get subject :changed-files)
            (code-reader-chat--send-changed view subject question)
          (code-reader-chat--send-diagram view subject question))))))

(defun code-reader-chat-backspace ()
  "Delete the character before point in the question box.
When the box is empty, the first backspace says \"Beginning of buffer\", and a
second one in a row closes the box without sending anything."
  (interactive)
  (cond
   ((/= (point-min) (point-max))
    (setq code-reader-chat--empty-backspace nil)
    (call-interactively (or (command-remapping #'delete-backward-char)
                            #'delete-backward-char)))
   ((and code-reader-chat--empty-backspace
         (eq last-command 'code-reader-chat-backspace))
    (setq code-reader-chat--empty-backspace nil)
    (code-reader-chat-cancel))
   (t
    (setq code-reader-chat--empty-backspace t)
    (message "Beginning of buffer"))))

(defun code-reader-chat-cancel ()
  "Close the question box, which is empty, without sending anything.
In a diagram's strip, the diagram's key table comes back and the picture keeps
the focus.  In the explanation's bottom panel, the explanation takes the focus
and the panel goes away."
  (let ((cancel (plist-get code-reader-chat--subject :cancel))
        (explanation (and code-reader-chat--view
                          (code-reader-ui-explanation-window code-reader-chat--view))))
    (if cancel
        (funcall cancel)
      (when (window-live-p explanation)
        (select-window explanation))
      (code-reader-chat-release-panel))))

(defun code-reader-chat--send-section ()
  "Send the question typed in the box about the highlighted line, or else the highlighted section."
  (let* ((view (or code-reader-chat--view (user-error "Code Reader: this is not a question box")))
         (question (string-trim (code-reader-chat--input-text)))
         (section (code-reader-chat--target view)))
    (when (string-empty-p question)
      (user-error "Code Reader: type a question first"))
    (unless section
      (user-error "Code Reader: no section is highlighted; move the cursor in the source"))
    (let* ((id (code-reader-session--new-id))
           (request (code-reader-chat--request view section question id (code-reader-chat--line-target view))))
      (push (cons id view) code-reader-chat--pending)
      (erase-buffer)
      (code-reader-chat--set-status view "asking Claude…")
      (code-reader-transport-connect
       (lambda (error-message)
         (if error-message
             (code-reader-chat--failed id error-message)
           (condition-case err
               (code-reader--send request)
             (error (code-reader-chat--failed id (error-message-string err))))))))))

(defun code-reader-chat--forget (id)
  "Stop waiting for the question ID, and for the diagram change it may be."
  (setq code-reader-chat--pending
        (cl-remove id code-reader-chat--pending :key #'car :test #'equal))
  (setq code-reader-chat--subjects
        (cl-remove id code-reader-chat--subjects :key #'car :test #'equal)))

(defun code-reader-chat--failed (id message)
  "Report that the question ID could not be sent, because of MESSAGE."
  (let ((entry (assoc id code-reader-chat--pending)))
    (when entry
      (code-reader-chat--forget id)
      (code-reader-chat--set-status (cdr entry) (format "not sent: %s" message)))))

(defun code-reader-chat--diagram-request (view subject question id task tag)
  "Return the request with TASK, which asks QUESTION about the diagram in SUBJECT.
The request names the explanation that the answer belongs to, and the
diagram's file.  It covers the whole file, as the diagram does.  Its view id
is made from TAG, so that it never supersedes the explanation."
  (unless (code-reader-view-explanation-key view)
    (user-error "Code Reader: there is no explanation for the diagram yet"))
  (let* ((source (code-reader-view-source-buffer view))
         (lines (code-reader-session-whole-file-lines source))
         (request (with-current-buffer source
                    (code-reader-session-build-request :id id :task task
                                                       :start-line (car lines)
                                                       :end-line (cdr lines)))))
    (setq request (plist-put request :view (format "%s#%s-%s" (code-reader-view-file view) tag id)))
    (setq request (plist-put request :explanation_key (code-reader-view-explanation-key view)))
    (setq request (plist-put request :question question))
    (plist-put request :diagram (plist-get subject :diagram))))

(defun code-reader-chat--modify-request (view subject question id)
  "Return the request that asks the agent to change the diagram in SUBJECT."
  (code-reader-chat--diagram-request view subject question id "modify_diagram" "change"))

(defun code-reader-chat--question-request (view subject question id)
  "Return the request that asks QUESTION about the diagram in SUBJECT.
The diagram stays as it is.  It has the same fields as the change request
(see `code-reader-chat--modify-request'), with the task diagram_question."
  (code-reader-chat--diagram-request view subject question id "diagram_question" "diagram-question"))

(defun code-reader-chat--send-diagram (view subject question)
  "Send QUESTION to the engine about the diagram in SUBJECT: a change to it, or a
question that leaves it as it is, as SUBJECT's :kind says."
  (let* ((id (code-reader-session--new-id))
         (asking (code-reader-chat--subject-question-p subject))
         (request (if asking
                      (code-reader-chat--question-request view subject question id)
                    (code-reader-chat--modify-request view subject question id))))
    (push (cons id view) code-reader-chat--pending)
    (push (cons id subject) code-reader-chat--subjects)
    (erase-buffer)
    (code-reader-chat--set-status view (if asking
                                           "asking Claude about the diagram…"
                                         "asking Claude to change the diagram…"))
    (code-reader-transport-connect
     (lambda (error-message)
       (if error-message
           (code-reader-chat--failed id error-message)
         (condition-case err
             (code-reader--send request)
           (error (code-reader-chat--failed id (error-message-string err)))))))))

(defun code-reader-chat--changed-request (view id question)
  "Return the changed_question request that asks QUESTION about the files the
branch changed.  It names the explanation that the answer goes under, and
sends no source.  It has a view id of its own, so it never supersedes the
explanation."
  (unless (code-reader-view-explanation-key view)
    (user-error "Code Reader: there is no explanation to ask about yet"))
  (let ((request (with-current-buffer (code-reader-view-source-buffer view)
                   (code-reader-session-build-request :id id :task "changed_question"
                                                      :start-line 1 :end-line 1 :use-cache nil))))
    (plist-put request :content "")
    (plist-put request :explanation_key (code-reader-view-explanation-key view))
    (plist-put request :question question)
    (plist-put request :view (format "%s#changed-question-%s" (code-reader-view-file view) id))
    request))

(defun code-reader-chat--send-changed (view subject question)
  "Send QUESTION about the files the branch changed, and show the answer under
the list."
  (let* ((id (code-reader-session--new-id))
         (request (code-reader-chat--changed-request view id question)))
    (push (cons id view) code-reader-chat--pending)
    (push (cons id subject) code-reader-chat--subjects)
    (erase-buffer)
    (code-reader-chat--set-status view "asking Claude about the changed files…")
    (code-reader-transport-connect
     (lambda (error-message)
       (if error-message
           (code-reader-chat--failed id error-message)
         (condition-case err
             (code-reader--send request)
           (error (code-reader-chat--failed id (error-message-string err)))))))))

;;; Answers

(defun code-reader-chat--on-changed-answer (view event)
  "Show the answer in EVENT under the Changed files list, in VIEW. The list is
shown, so the answer is in view.  When the answer has a diagram, every file
of the list is folded again, as when the list is worked out again."
  (code-reader-session-apply-result view event)
  (code-reader-ui-render view t code-reader-ui--changed-files-key nil
                         (and (plist-get event :diagrams) t))
  (code-reader-chat--set-status view "answered"))

(defun code-reader-chat--on-answer (view event)
  "Show the answer in EVENT as a question nested under its section, in VIEW.
The engine returns the explanation document with the answer in it.  The section
is opened, so that the new question is in view, and the rest keeps its state."
  (code-reader-session-apply-result view event)
  (let ((section (code-reader-session-section-for-target view event)))
    (code-reader-ui-render view t (and section (plist-get section :id)))
    (code-reader-chat--set-status
     view (if section
              "answered"
            "answered, but that section is no longer in the explanation"))))

(defun code-reader-chat--on-diagram-answer (view event)
  "Show the answer in EVENT to a question about a diagram, in VIEW.
The engine returns the explanation with the answer added under the diagram,
and the explanation is drawn again from it.  The diagram is not drawn again,
as the question does not change it."
  (code-reader-session-apply-result view event)
  (code-reader-ui-render view t)
  (code-reader-chat--set-status view "answered"))

(defun code-reader-chat-handle-event (event)
  "Handle ENGINE EVENT when it belongs to a question from a question box.
Return non-nil when the event was for such a question, so the caller skips it."
  (let* ((id (plist-get event :id))
         (entry (and (stringp id) (assoc id code-reader-chat--pending))))
    (when entry
      (let ((view (cdr entry))
            (type (plist-get event :type))
            (subject (cdr (assoc id code-reader-chat--subjects))))
        (cond
         ((equal type "result")
          (code-reader-chat--forget id)
          (cond ((and subject (plist-get subject :changed-files))
                 (code-reader-chat--on-changed-answer view event))
                ((code-reader-chat--subject-question-p subject)
                 (code-reader-chat--on-diagram-answer view event))
                (t (code-reader-chat--on-answer view event)))
          (let ((after (and subject (plist-get subject :after))))
            (when after (funcall after event))))
         ((equal type "error")
          (code-reader-chat--forget id)
          (code-reader-chat--set-status
           view (format "error: %s" (or (plist-get event :message) (plist-get event :code) "unknown"))))
         ((equal type "cancelled")
          (code-reader-chat--forget id)
          (code-reader-chat--set-status view "cancelled")))
        t))))

(defun code-reader-chat--progress-text (event)
  "Return the status of a question that is being answered, from its progress EVENT.
It shows the seconds so far, and, when the engine reports them, the model turns and
the reads and searches it has made."
  (let* ((seconds (round (/ (or (plist-get event :elapsed_ms) 0) 1000.0)))
         (steps (plist-get event :steps)))
    (if steps
        (format "asking Claude… %ds · %d model turns · %d reads and searches"
                seconds (or (plist-get steps :turns) 0) (or (plist-get steps :tool_calls) 0))
      (format "asking Claude… %ds" seconds))))

(defun code-reader-chat--on-progress (event)
  "Show the progress EVENT of a question in its question box, while the engine answers it."
  (let ((pending (assoc (plist-get event :id) code-reader-chat--pending)))
    (when pending
      (code-reader-chat--set-status (cdr pending) (code-reader-chat--progress-text event)))))

(add-hook 'code-reader-session-progress-functions #'code-reader-chat--on-progress)

(provide 'code-reader-chat)
;;; code-reader-chat.el ends here
