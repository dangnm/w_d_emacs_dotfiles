;;; code-reader-diff.el --- Mark the lines that differ from the main branch -*- lexical-binding: t; -*-

;;; Commentary:

;; In the diagram view, D marks the changes of the file that it picks for the
;; picture (`code-reader-diagram--diff-file'), against the main branch of that
;; file's own git repository.  The file's buffer is found among all live
;; buffers, so it may be in any window.  Added lines get the `diff-added' face.
;; Removed lines appear as `diff-removed' lines above the line where they were.  Unchanged lines are drawn in the
;; theme's default text colour, so the changes stand out; changed lines keep
;; their syntax colours.
;;
;; The marks are overlays.  The buffer text, its line numbers and the
;; diagram's jump links do not change.  The changes compare the file on disk
;; with the merge point of the main branch and HEAD, so uncommitted edits show.
;; The buffer must be saved first, because the marks follow the file on disk.
;; It must also match the disk: a buffer whose file was changed on disk since
;; it was read is refused, because its lines would not be the lines the marks
;; count.  Reverting it makes it match.
;;
;; The main branch is found the way the engine finds it
;; (engine/changed_files.py): the remote's default branch (origin/HEAD), then
;; a local main or master.  `code-reader-diff-base' names it by hand.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
;; Defines the `diff-added' and `diff-removed' faces that the marks use.
(require 'diff-mode)

(defgroup code-reader-diff nil
  "Marks for the changes of the source file against the main branch."
  :group 'code-reader)

(defcustom code-reader-diff-base nil
  "The branch that D compares with, such as \"staging\".
Nil finds it from git: the remote's default branch, then a local main or
master."
  :type '(choice (const :tag "Find it from git" nil) (string :tag "Branch name"))
  :group 'code-reader-diff)

(defvar-local code-reader-diff--shown nil
  "Non-nil while the source buffer shows the changes against the main branch.")

(defvar-local code-reader-diff--changes nil
  "The changes that the marks show, as (ADDED . REMOVED), or nil.
See `code-reader-diff-parse'.  The explanation's section headings are coloured
from it.")

(defface code-reader-diff-section-added
  '((t :inherit success))
  "Colour of an explanation's section heading that has an added line against main."
  :group 'code-reader-diff)

(defface code-reader-diff-section-removed
  '((t :inherit error))
  "Colour of an explanation's section heading whose only changes are removed lines."
  :group 'code-reader-diff)

(defconst code-reader-diff--property 'code-reader-diff
  "Overlay property that marks an overlay of the diff view.")

(defun code-reader-diff--run (root &rest args)
  "Run git ARGS in ROOT.  Return (EXIT-CODE . STANDARD-OUTPUT)."
  (with-temp-buffer
    (let ((status (condition-case nil
                      (apply #'call-process "git" nil t nil "-C" root args)
                    (error 1))))
      (cons status (buffer-string)))))

(defun code-reader-diff--git (root &rest args)
  "Return the trimmed output of git ARGS in ROOT.
Return nil when git fails or prints nothing."
  (let ((result (apply #'code-reader-diff--run root args)))
    (and (eql (car result) 0)
         (let ((output (string-trim (cdr result))))
           (and (not (string-empty-p output)) output)))))

(defun code-reader-diff--ref-exists-p (root ref)
  "Return non-nil when REF names a commit in ROOT."
  (eql 0 (car (code-reader-diff--run root "rev-parse" "--verify" "--quiet"
                                     (concat ref "^{commit}")))))

(defun code-reader-diff-base-branch (root)
  "Return the name of the main branch of the repository ROOT, or nil.
`code-reader-diff-base' wins when it is set.  Otherwise the remote's
default branch is used (origin/HEAD), then a local main or master."
  (or code-reader-diff-base
      (let ((remote (code-reader-diff--git root "symbolic-ref" "--quiet" "--short"
                                           "refs/remotes/origin/HEAD")))
        (and remote (string-prefix-p "origin/" remote)
             (substring remote (length "origin/"))))
      (seq-find (lambda (name)
                  (eql 0 (car (code-reader-diff--run root "show-ref" "--verify" "--quiet"
                                                     (concat "refs/heads/" name)))))
                '("main" "master"))))

(defun code-reader-diff--target (root base)
  "Return the ref to compare with for the branch BASE in ROOT.
The remote-tracking branch is preferred, so a stale local branch is not used."
  (let ((remote (concat "origin/" base)))
    (cond ((code-reader-diff--ref-exists-p root remote) remote)
          ((code-reader-diff--ref-exists-p root base) base)
          (t (user-error "Code Reader: no branch named %s; set code-reader-diff-base"
                         base)))))

(defun code-reader-diff-parse (text)
  "Return the changes in TEXT, the output of `git diff -U0' for one file.
The result is (ADDED . REMOVED).  ADDED lists the new line numbers that were
added.  REMOVED lists (BEFORE . LINES), one for each hunk that removed lines:
LINES are the removed lines, shown above the new line BEFORE."
  (let (added removed lines before (new-line 0) (in-hunk nil))
    (cl-flet ((flush ()
                (when lines
                  (push (cons before (nreverse lines)) removed)
                  (setq lines nil))))
      (dolist (line (split-string text "\n"))
        (cond
         ((string-match "\\`@@ -[0-9]+\\(?:,[0-9]+\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@"
                        line)
          (flush)
          (setq in-hunk t)
          (let ((start (string-to-number (match-string 1 line)))
                (count (if (match-string 2 line) (string-to-number (match-string 2 line)) 1)))
            (setq new-line start
                  ;; With no new lines, the removed lines come after line START.
                  before (if (zerop count) (1+ start) start))))
         ((not in-hunk) nil)
         ((string-prefix-p "+" line)
          (push new-line added)
          (setq new-line (1+ new-line)))
         ((string-prefix-p "-" line)
          (push (string-remove-suffix "\r" (substring line 1)) lines))))
      (flush))
    (cons (nreverse added) (nreverse removed))))

(defun code-reader-diff--line-start (line)
  "Return where LINE starts in the current buffer, or nil past the end."
  (save-excursion
    (goto-char (point-min))
    (and (zerop (forward-line (1- line)))
         (point))))

(defun code-reader-diff--mark-added (line)
  "Give the new LINE of the current buffer the `diff-added' background."
  (let ((start (code-reader-diff--line-start line)))
    (when start
      (let ((overlay (make-overlay start (save-excursion (goto-char start)
                                                          (min (point-max) (1+ (line-end-position)))))))
        (overlay-put overlay code-reader-diff--property t)
        (overlay-put overlay 'face 'diff-added)))))

(defun code-reader-diff--mark-removed (before lines)
  "Show the removed LINES above line BEFORE of the current buffer.
They are drawn in `diff-removed'."
  (let* ((start (or (code-reader-diff--line-start before) (point-max)))
         (overlay (make-overlay start start)))
    (overlay-put overlay code-reader-diff--property t)
    (overlay-put overlay 'before-string
                 (mapconcat (lambda (text)
                              (propertize (concat "- " text "\n") 'face 'diff-removed))
                            lines ""))))

(defun code-reader-diff--default-foreground ()
  "Return the theme's default text colour, or nil when it is not a real colour.
In batch Emacs the colour is \"unspecified-fg\", which is not one."
  (let ((colour (face-foreground 'default nil t)))
    (and (stringp colour) (color-defined-p colour) colour)))

(defun code-reader-diff--mark-unchanged (added)
  "Draw the unchanged lines of the current buffer in the default text colour.
ADDED lists the changed lines.  Only the runs of unchanged lines between them
are covered, so the changed lines keep their syntax colours.  Nothing is
drawn when the theme has no real default colour."
  (let ((colour (code-reader-diff--default-foreground))
        (start-line 1)
        (end-line (1+ (line-number-at-pos (point-max)))))
    (when colour
      (dolist (line (append (sort (copy-sequence added) #'<) (list end-line)))
        (when (< start-line line)
          (let ((overlay (make-overlay
                          (code-reader-diff--line-start start-line)
                          (or (code-reader-diff--line-start line) (point-max)))))
            (overlay-put overlay code-reader-diff--property t)
            (overlay-put overlay 'face (list :foreground colour))))
        (setq start-line (1+ line))))))

(defun code-reader-diff-section-kind (start end changes)
  "Return how the lines START to END differ from main: `added', `removed' or nil.
CHANGES is (ADDED . REMOVED), as from `code-reader-diff-parse'.  The section is
`added' when one of its lines was added, and `removed' when lines were only
removed above one of its lines.  Removed lines belong to the section that holds
the line below them, so a removal above the first line of the next section
belongs to that section."
  (cond ((seq-some (lambda (line) (<= start line end)) (car changes)) 'added)
        ((seq-some (lambda (hunk) (<= start (car hunk) end)) (cdr changes)) 'removed)))

(defun code-reader-diff-hide (buffer)
  "Remove the diff marks from BUFFER."
  (with-current-buffer buffer
    (remove-overlays (point-min) (point-max) code-reader-diff--property t)
    (setq-local code-reader-diff--shown nil
                code-reader-diff--changes nil)))

(defun code-reader-diff--repo-root (file)
  "Return the top of the git repository that holds FILE, or nil.
The top is a real path, so FILE is compared by its true name."
  (code-reader-diff--git (file-name-directory (file-truename file))
                         "rev-parse" "--show-toplevel"))

(defun code-reader-diff--show (buffer)
  "Mark the changes of BUFFER's file against the main branch of its repository.
Return non-nil when marks are shown."
  (let* ((file (or (buffer-file-name buffer)
                   (user-error "Code Reader: this buffer is not a file")))
         (root (file-name-as-directory
                (or (code-reader-diff--repo-root file)
                    (user-error "Code Reader: %s is not in a git repository"
                                (abbreviate-file-name file)))))
         (relative (file-relative-name (file-truename file) root)))
    (when (buffer-modified-p buffer)
      (user-error "Code Reader: save the file first, the marks follow the file on disk"))
    (unless (verify-visited-file-modtime buffer)
      (user-error "Code Reader: %s changed on disk; revert the buffer first"
                  (file-name-nondirectory file)))
    (let* ((base (or (code-reader-diff-base-branch root)
                     (user-error "Code Reader: no main branch found; set code-reader-diff-base")))
           (target (code-reader-diff--target root base)))
      (cond
       ((not (eql 0 (car (code-reader-diff--run root "ls-files" "--error-unmatch" "--"
                                                relative))))
        (message "Code Reader: %s is not in git yet, so it has no changes" relative)
        nil)
       (t
        (let* ((merge-base (or (code-reader-diff--git root "merge-base" target "HEAD")
                               (user-error "Code Reader: %s and HEAD share no history" target)))
               (result (code-reader-diff--run root "diff" "-U0" "--no-color" "--no-ext-diff"
                                              merge-base "--" relative))
               (_ (unless (eql 0 (car result))
                    (user-error "Code Reader: git diff failed")))
               (changes (code-reader-diff-parse (cdr result))))
          (cond
           ((and (null (car changes)) (null (cdr changes)))
            (message "Code Reader: no changes in %s against %s" relative base)
            nil)
           (t
            (with-current-buffer buffer
              (code-reader-diff-hide buffer)
              (save-excursion
                (code-reader-diff--mark-unchanged (car changes))
                (dolist (line (car changes))
                  (code-reader-diff--mark-added line))
                (dolist (hunk (cdr changes))
                  (code-reader-diff--mark-removed (car hunk) (cdr hunk))))
              (setq-local code-reader-diff--shown t
                          code-reader-diff--changes changes))
            (message "Code Reader: %d added line(s) and %d removed block(s) against %s"
                     (length (car changes)) (length (cdr changes)) base)
            t))))))))

(defun code-reader-diff-toggle (buffer)
  "Mark, or unmark, the changes of BUFFER's file against its main branch.
Return non-nil when the marks are shown afterwards."
  (if (buffer-local-value 'code-reader-diff--shown buffer)
      (progn
        (code-reader-diff-hide buffer)
        (message "Code Reader: diff hidden")
        nil)
    (code-reader-diff--show buffer)))

(provide 'code-reader-diff)
;;; code-reader-diff.el ends here
