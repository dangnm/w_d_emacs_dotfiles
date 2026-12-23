;;; w-workspace-test.el --- ERT tests for w-workspace -*- lexical-binding: t; -*-

;;; Commentary:

;; Run from packages/w_workspace.  persp-mode and projectile must be on the load path:
;;
;;   emacs -Q --batch -L <persp-mode.el> -L <projectile> -L . -L tests/elisp \
;;     -l tests/elisp/w-workspace-test.el -f ert-run-tests-batch-and-exit
;;
;; Every test makes its own temporary folders and layout directory and removes
;; them afterwards.  The projectile and persp-mode variables are rebound per test,
;; so the real layout cache and project list are not touched.

;;; Code:

(require 'bytecomp)
(require 'ert)
(require 'cl-lib)
(require 'w-workspace)

(defvar w-workspace-test--root nil
  "Temporary directory that holds the test folders.")

(defvar w-workspace-test--find-calls 0
  "How many times the stubbed `projectile-find-file' ran.")

(defun w-workspace-test--project (name)
  "Make the project folder NAME under the test root, with a .git marker.
Return its path with a trailing slash."
  (let ((dir (file-name-as-directory (expand-file-name name w-workspace-test--root))))
    (make-directory (expand-file-name ".git" dir) t)
    dir))

(defun w-workspace-test--file (dir rel)
  "Create the file REL under DIR and return its path."
  (let ((path (expand-file-name rel dir)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path (insert rel "\n"))
    path))

(defun w-workspace-test--window-names ()
  "Names of the buffers shown in the windows of the selected frame."
  (mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list)))

(defun w-workspace-test--persp (name)
  "The live perspective named NAME, or nil."
  (persp-get-by-name name *persp-hash* nil))

(defun w-workspace-test--reset ()
  "Kill the test perspectives and the buffers that visit the test root."
  (dolist (name (persp-names))
    (unless (equal name persp-nil-name)
      (ignore-errors (persp-kill name t))))
  (delete-other-windows)
  (dolist (buf (buffer-list))
    (let ((where (or (buffer-file-name buf) (buffer-local-value 'default-directory buf))))
      (when (and where
                 w-workspace-test--root
                 (string-prefix-p (expand-file-name w-workspace-test--root)
                                  (expand-file-name where)))
        (kill-buffer buf)))))

(defmacro w-workspace-test--with-env (&rest body)
  "Run BODY with a fresh test root, layout directory and w-workspace-mode on."
  (declare (indent 0))
  `(let* ((w-workspace-test--root (file-truename (make-temp-file "w-workspace-test-" t)))
          (persp-save-dir (expand-file-name "persp/" w-workspace-test--root))
          (projectile-known-projects nil)
          (projectile-known-projects-file (expand-file-name "projectile.eld" w-workspace-test--root))
          (projectile-enable-caching nil)
          (projectile-ignored-projects nil)
          (w-workspace-test--find-calls 0)
          (w-workspace-save-interval 100000))
     (unwind-protect
         (progn
           (w-workspace-mode 1)
           (w-workspace-test--reset)
           ,@body)
       (ignore-errors (w-workspace-mode -1))
       (w-workspace-test--reset)
       (delete-directory w-workspace-test--root t))))

(defmacro w-workspace-test--stub-find (&rest body)
  "Run BODY with `projectile-find-file' replaced by a counter."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'projectile-find-file)
              (lambda (&rest _) (cl-incf w-workspace-test--find-calls))))
     ,@body))

(defmacro w-workspace-test--answer (answer &rest body)
  "Run BODY with every `y-or-n-p' question answered ANSWER."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) ,answer)))
     ,@body))

(defmacro w-workspace-test--logged (action var &rest checks)
  "Run ACTION, bind VAR to the text it logged in *Messages*, then run CHECKS.
`message' is not stubbed: replacing it makes Emacs native-compile a trampoline,
which needs a working C toolchain."
  (declare (indent 2))
  `(let* ((start (with-current-buffer (messages-buffer) (point-max)))
          (_ ,action)
          (,var (with-current-buffer (messages-buffer)
                  (buffer-substring start (point-max)))))
     (ignore _)
     ,@checks))

;;; Folder identity and labels

(ert-deftest w-workspace-test-key-drops-trailing-slash ()
  (w-workspace-test--with-env
    (let ((dir (w-workspace-test--project "alpha")))
      (should (equal (w-workspace-key dir)
                     (w-workspace-key (directory-file-name dir)))))))

(ert-deftest w-workspace-test-symlink-is-the-same-folder ()
  (w-workspace-test--with-env
    (let* ((real (w-workspace-test--project "alpha"))
           (link (expand-file-name "link" w-workspace-test--root)))
      (make-symbolic-link (directory-file-name real) link)
      (should (w-workspace-same-folder-p real link)))))

(ert-deftest w-workspace-test-same-name-in-two-places-stays-separate ()
  (w-workspace-test--with-env
    (let* ((a (w-workspace-test--project "projects/employment-hero"))
           (b (w-workspace-test--project "workspace/employment-hero")))
      (should-not (w-workspace-same-folder-p a b))
      (should (equal (mapcar #'cdr (w-workspace-labels (list (w-workspace-key a)
                                                             (w-workspace-key b))))
                     '("projects/employment-hero" "workspace/employment-hero"))))))

(ert-deftest w-workspace-test-unique-name-keeps-the-plain-label ()
  (should (equal (cdr (car (w-workspace-labels '("/Users/me/projects/keypay-dev"))))
                 "keypay-dev")))

(ert-deftest w-workspace-test-labels-grow-until-unique ()
  (should (equal (mapcar #'cdr (w-workspace-labels '("/a/x" "/b/a/x")))
                 '("a/x" "b/a/x"))))

(ert-deftest w-workspace-test-candidates-one-item-per-folder ()
  (w-workspace-test--with-env
    (let* ((a (w-workspace-test--project "alpha"))
           (b (w-workspace-test--project "beta"))
           (link (expand-file-name "alpha-link" w-workspace-test--root))
           (missing (expand-file-name "gone/" w-workspace-test--root)))
      (make-symbolic-link (directory-file-name a) link)
      (setq projectile-known-projects (list a (concat a "/") link b missing))
      ;; Outside any project, so the current project does not add an item.
      (let ((default-directory w-workspace-test--root))
        (should (equal (w-workspace-candidates)
                       (list (w-workspace-key a) (w-workspace-key b))))))))

(ert-deftest w-workspace-test-layout-file-name-is-stable-and-safe ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "my project (1)"))
           (file (w-workspace-store-file dir)))
      (should (equal file (w-workspace-store-file (directory-file-name dir))))
      (should (string-match-p "/my_project__1_-[0-9a-f]\\{10\\}\\.eld\\'" file)))))

;;; Save filter and folder of a perspective

(ert-deftest w-workspace-test-save-filter-keeps-only-the-layout ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (inside (w-workspace-test--file dir "src/a.txt"))
           (outside (w-workspace-test--file w-workspace-test--root "other.txt"))
           (w-workspace--save-root (w-workspace-key dir)))
      (should-not (w-workspace-session--save-filter (find-file-noselect inside)))
      (should (eq 'skip (w-workspace-session--save-filter (find-file-noselect outside))))
      (should (eq 'skip (w-workspace-session--save-filter (get-buffer-create "*fake-shell*"))))
      (should-not (w-workspace-session--save-filter
                   (dired-noselect (file-name-as-directory (expand-file-name "src" dir)))))
      (let ((w-workspace--save-root nil))
        (should-not (w-workspace-session--save-filter (get-buffer-create "*fake-shell*")))))))

(ert-deftest w-workspace-test-perspective-outside-any-project-is-not-saved ()
  (w-workspace-test--with-env
    (let ((loose (w-workspace-test--file w-workspace-test--root "loose.txt")))
      (persp-switch "loose")
      (find-file loose)
      (should (null (w-workspace-session-persp-root (w-workspace-test--persp "loose"))))
      (w-workspace-session-save "loose")
      (should-not (file-directory-p (w-workspace-store-directory))))))

(ert-deftest w-workspace-test-mixed-perspective-is-not-a-project ()
  (w-workspace-test--with-env
    (let* ((a (w-workspace-test--project "alpha"))
           (b (w-workspace-test--project "beta")))
      (persp-switch "mixed")
      (find-file (w-workspace-test--file a "one.txt"))
      (find-file (w-workspace-test--file b "two.txt"))
      (should (null (w-workspace-session-persp-root (w-workspace-test--persp "mixed")))))))

;;; Switching, saving and restoring

(ert-deftest w-workspace-test-layout-round-trip ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir))
           (a (w-workspace-test--file dir "src/a.txt"))
           (outside (w-workspace-test--file w-workspace-test--root "other.txt")))
      (w-workspace-test--stub-find
        (w-workspace-session-activate key)
        (should (= w-workspace-test--find-calls 1))
        ;; Layout: a.txt | other.txt | *fake-shell*
        (delete-other-windows)
        (switch-to-buffer (find-file-noselect a))
        (split-window-right)
        (other-window 1)
        (switch-to-buffer (find-file-noselect outside))
        (split-window-right)
        (other-window 1)
        (switch-to-buffer (get-buffer-create "*fake-shell*"))
        (persp-switch "elsewhere")
        (should (file-exists-p (w-workspace-store-file key)))
        (persp-kill key t)
        (dolist (name '("a.txt" "other.txt" "*fake-shell*"))
          (when (get-buffer name) (kill-buffer name)))
        (w-workspace-session-activate key)
        (should (= w-workspace-test--find-calls 1))
        (let ((names (mapcar #'buffer-name (persp-buffers (w-workspace-test--persp key)))))
          (should (member "a.txt" names))
          (should-not (member "other.txt" names))
          (should-not (member "*fake-shell*" names)))
        (should-not (get-buffer "other.txt"))
        (should-not (get-buffer "*fake-shell*"))
        ;; Every window now shows a.txt, the layout's fallback buffer (D7).
        (should (equal (w-workspace-test--window-names) '("a.txt" "a.txt" "a.txt")))))))

(ert-deftest w-workspace-test-missing-file-is-skipped-with-a-message ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir))
           (a (w-workspace-test--file dir "a.txt"))
           (b (w-workspace-test--file dir "b.txt")))
      (w-workspace-test--stub-find
        (w-workspace-session-activate key)
        (delete-other-windows)
        (switch-to-buffer (find-file-noselect a))
        (split-window-right)
        (other-window 1)
        (switch-to-buffer (find-file-noselect b))
        (persp-switch "elsewhere")
        (persp-kill key t)
        (kill-buffer "a.txt")
        (kill-buffer "b.txt")
        (delete-file b)
        (w-workspace-test--logged (w-workspace-session-activate key) msgs
          (should (string-match-p (regexp-quote "1 file(s)") msgs)))
        (should-not (get-buffer "b.txt"))
        (should (equal (w-workspace-test--window-names) '("a.txt" "a.txt")))))))

(ert-deftest w-workspace-test-corrupt-layout-is-renamed-and-the-project-opens-empty ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir))
           (file (w-workspace-store-file key)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file (insert "(((this is not a layout"))
      (w-workspace-test--stub-find
        (w-workspace-test--logged (w-workspace-session-activate key) _msgs)
        (should (= w-workspace-test--find-calls 1))
        (should (file-exists-p (concat file ".bad")))
        (should-not (file-exists-p file))))))

(ert-deftest w-workspace-test-live-project-with-files-switches-without-a-prompt ()
  (w-workspace-test--with-env
    (let* ((alpha-dir (w-workspace-test--project "alpha"))
           (alpha (w-workspace-key alpha-dir))
           (beta (w-workspace-key (w-workspace-test--project "beta")))
           (own (w-workspace-test--file alpha-dir "a.txt")))
      (w-workspace-test--stub-find
        (w-workspace-session-activate alpha)
        (should (= w-workspace-test--find-calls 1))
        (find-file own)
        (w-workspace-session-activate beta)
        (should (= w-workspace-test--find-calls 2))
        (w-workspace-session-activate alpha)
        (should (= w-workspace-test--find-calls 2))
        (should (equal (persp-name (get-current-persp)) alpha))))))

(ert-deftest w-workspace-test-foreign-file-is-not-shown-when-its-project-loads ()
  "The reported bug: a file from another folder stayed on screen after switching back."
  (w-workspace-test--with-env
    (let* ((app-dir (w-workspace-test--project "application-infrastructure"))
           (app (w-workspace-key app-dir))
           (other-dir (w-workspace-test--project "keypay-sync-service"))
           (beta (w-workspace-key (w-workspace-test--project "beta")))
           (foreign (w-workspace-test--file other-dir "simple_custom_client.rb"))
           (foreign-name (file-name-nondirectory foreign)))
      (w-workspace-test--stub-find
        (w-workspace-session-activate app)
        (should (= w-workspace-test--find-calls 1))
        (find-file foreign)
        (should (member foreign-name (w-workspace-test--window-names)))
        (w-workspace-session-activate beta)
        (should (= w-workspace-test--find-calls 2))
        (w-workspace-session-activate app)
        (should (= w-workspace-test--find-calls 3))
        (should-not (member foreign-name (w-workspace-test--window-names)))
        ;; Hidden, not killed: the buffer is the other project's and may be unsaved.
        (should (buffer-live-p (find-buffer-visiting foreign)))))))

(ert-deftest w-workspace-test-project-file-stays-and-foreign-window-is-replaced ()
  (w-workspace-test--with-env
    (let* ((app-dir (w-workspace-test--project "application-infrastructure"))
           (app (w-workspace-key app-dir))
           (other-dir (w-workspace-test--project "keypay-sync-service"))
           (beta (w-workspace-key (w-workspace-test--project "beta")))
           (own (w-workspace-test--file app-dir "README.md"))
           (foreign (w-workspace-test--file other-dir "simple_custom_client.rb")))
      (w-workspace-test--stub-find
        (w-workspace-session-activate app)
        (find-file own)
        (with-selected-window (split-window-right)
          (find-file foreign))
        (w-workspace-session-activate beta)
        (w-workspace-session-activate app)
        (should (= w-workspace-test--find-calls 2))
        (should (member "README.md" (w-workspace-test--window-names)))
        (should-not (member "simple_custom_client.rb" (w-workspace-test--window-names)))))))

(ert-deftest w-workspace-test-switch-live-applies-the-same-rule ()
  "The `SPC l' list loads a layout through the same rule as `SPC p p'."
  (w-workspace-test--with-env
    (let* ((app-dir (w-workspace-test--project "application-infrastructure"))
           (app (w-workspace-key app-dir))
           (other-dir (w-workspace-test--project "keypay-sync-service"))
           (foreign (w-workspace-test--file other-dir "simple_custom_client.rb"))
           (foreign-name (file-name-nondirectory foreign)))
      (persp-switch app)
      (find-file foreign)
      (persp-switch "elsewhere")
      (w-workspace-test--stub-find
        (w-workspace-switch-live app)
        (should (= w-workspace-test--find-calls 1))
        (should-not (member foreign-name (w-workspace-test--window-names)))))))

(ert-deftest w-workspace-test-layout-with-only-missing-files-starts-with-find-file ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir))
           (file (w-workspace-test--file dir "gone.txt")))
      (w-workspace-test--stub-find
        (w-workspace-session-activate key)
        (find-file file)
        (w-workspace-save-all)
        (persp-switch "elsewhere")
        (persp-kill key t)
        (kill-buffer (find-buffer-visiting file))
        (delete-file file)
        (w-workspace-session-activate key)
        (should (= w-workspace-test--find-calls 2))
        (should-not (member "gone.txt" (w-workspace-test--window-names)))))))

(ert-deftest w-workspace-test-legacy-perspective-is-matched-and-renamed ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir))
           (a (w-workspace-test--file dir "a.txt")))
      (persp-switch "keypay-dev")
      (find-file a)
      (should (equal (w-workspace-session-find key) "keypay-dev"))
      (w-workspace-test--stub-find
        (w-workspace-session-activate key)
        (should (= w-workspace-test--find-calls 0))
        (should (equal (persp-name (get-current-persp)) "keypay-dev")))
      (persp-switch "elsewhere")
      (should (w-workspace-test--persp key))
      (should-not (w-workspace-test--persp "keypay-dev")))))

(ert-deftest w-workspace-test-live-items-show-one-item-per-folder ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir)))
      (persp-switch key)
      (find-file (w-workspace-test--file dir "b.txt"))
      (persp-switch "keypay-dev")
      (find-file (w-workspace-test--file dir "a.txt"))
      (persp-switch "elsewhere")
      (let ((items nil))
        (w-workspace-test--logged (setq items (w-workspace-live-items)) msgs
          (should (= 1 (length items)))
          (should (string-match-p "Duplicate perspectives" msgs)))))))

;;; Merging duplicates

(ert-deftest w-workspace-test-merge-moves-buffers-only-after-yes ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir))
           (a (w-workspace-test--file dir "a.txt"))
           (b (w-workspace-test--file dir "b.txt")))
      ;; The path-named perspective is made first.  Leaving the bare-named one later
      ;; cannot rename it onto the taken name, so both survive as duplicates.
      (persp-switch key)
      (find-file b)
      (persp-switch "keypay-dev")
      (find-file a)
      (persp-switch "elsewhere")
      (should (= 1 (length (w-workspace-merge-groups))))
      (w-workspace-test--answer nil
        (w-workspace-merge-duplicates))
      (should (= 1 (length (w-workspace-merge-groups))))
      (should (w-workspace-test--persp "keypay-dev"))
      (w-workspace-test--answer t
        (w-workspace-merge-duplicates))
      (should (null (w-workspace-merge-groups)))
      (should-not (w-workspace-test--persp "keypay-dev"))
      (let ((names (mapcar #'buffer-name (persp-buffers (w-workspace-test--persp key)))))
        (should (member "a.txt" names))
        (should (member "b.txt" names)))
      (should (get-buffer "a.txt"))
      (should (get-buffer "b.txt")))))

(ert-deftest w-workspace-test-merge-leaves-the-kept-perspective-current ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "alpha"))
           (key (w-workspace-key dir)))
      (persp-switch key)
      (find-file (w-workspace-test--file dir "b.txt"))
      (find-file (w-workspace-test--file dir "c.txt"))
      (persp-switch "keypay-dev")
      (find-file (w-workspace-test--file dir "a.txt"))
      ;; The bare-named perspective has fewer file buffers and is the current one,
      ;; so it is removed, and the merge must leave the kept one current.
      (w-workspace-test--answer t
        (w-workspace-merge-duplicates))
      (should (equal (persp-name (get-current-persp)) key)))))

;;; Hooks and settings

(ert-deftest w-workspace-test-mode-installs-and-removes-its-hooks ()
  (w-workspace-test--with-env
    (should (memq #'w-workspace-session--before-switch persp-before-switch-functions))
    (should (memq #'w-workspace-session--save-filter persp-save-buffer-functions))
    (should (memq #'w-workspace-save-all kill-emacs-hook))
    (should (= 0 persp-auto-save-opt))
    (w-workspace-mode -1)
    (should-not (memq #'w-workspace-session--before-switch persp-before-switch-functions))
    (should-not (memq #'w-workspace-session--save-filter persp-save-buffer-functions))
    (should-not (memq #'w-workspace-save-all kill-emacs-hook))
    (should-not (= 0 persp-auto-save-opt))
    (w-workspace-mode 1)))

(ert-deftest w-workspace-test-enabling-twice-keeps-one-timer-and-the-autosave-setting ()
  (w-workspace-test--with-env
    (let ((original w-workspace--saved-autosave-opt)
          (old-timer w-workspace--timer))
      (w-workspace-mode 1)
      (should (= 0 persp-auto-save-opt))
      (should (equal original w-workspace--saved-autosave-opt))
      (should-not (memq old-timer timer-list))
      (should (memq w-workspace--timer timer-list))
      (w-workspace-mode -1)
      (should-not (= 0 persp-auto-save-opt)))))

(ert-deftest w-workspace-test-switch-live-skips-the-current-layout ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "gamma"))
           (key (w-workspace-key dir))
           (runs 0))
      (persp-switch key)
      (persp-switch "elsewhere")
      (w-workspace-test--stub-find
        (cl-letf (((symbol-function 'w-workspace-session--before-switch)
                   (lambda (&rest _) (cl-incf runs))))
          (w-workspace-switch-live "elsewhere")
          (should (= 0 runs))
          (w-workspace-switch-live key)
          (should (= 1 runs))
          ;; The layout holds no file of the folder yet, so the project asks for one.
          (should (= w-workspace-test--find-calls 1))
          (should (equal key (persp-name (get-current-persp)))))))))

(ert-deftest w-workspace-test-empty-layout-keeps-the-previous-file-quietly ()
  (w-workspace-test--with-env
    (let* ((dir (w-workspace-test--project "delta"))
           (key (w-workspace-key dir))
           (file (w-workspace-test--file dir "keep.txt"))
           (stored (w-workspace-store-file key)))
      (persp-switch key)
      (find-file file)
      (w-workspace-save-all)
      (should (file-exists-p stored))
      (let ((before (with-temp-buffer (insert-file-contents stored) (buffer-string))))
        (kill-buffer (find-buffer-visiting file))
        (w-workspace-test--logged (w-workspace-save-all) msgs
          (should-not (string-match-p "Could not save" msgs)))
        (should (equal before (with-temp-buffer (insert-file-contents stored) (buffer-string))))))))

;;; code-reader panes
;;
;; code-reader itself is replaced by stubs here, so no engine runs.  The stubs
;; model only the functions the package calls.

(defvar w-workspace-test--cr-cached nil
  "When non-nil, the stubbed code-reader has a saved explanation for every file.")

(defvar w-workspace-test--cr-views nil
  "Fake code-reader views: plists (:file FILE :source BUFFER :explanation BUFFER).")

(defvar w-workspace-test--cr-opened nil
  "Files for which the stubbed `code-reader-open' ran.")

(defvar w-workspace-test--cr-diagrams nil
  "Files for which the stubbed `code-reader-show-diagram' ran.")

(defvar w-workspace-test--cr-splits nil
  "Buffers in which the stubbed `code-reader-diagram-toggle-split' ran.")

(defvar code-reader-diagram--picture nil)

(defun w-workspace-test--cr-view-of (buf)
  "The fake view whose source or explanation buffer is BUF, or nil."
  (seq-find (lambda (view)
              (or (eq buf (plist-get view :source))
                  (eq buf (plist-get view :explanation))))
            w-workspace-test--cr-views))

(defmacro w-workspace-test--with-code-reader (&rest body)
  "Run BODY with the code-reader functions stubbed."
  (declare (indent 0))
  `(let ((w-workspace-test--cr-cached nil)
         (w-workspace-test--cr-views nil)
         (w-workspace-test--cr-opened nil)
         (w-workspace-test--cr-diagrams nil)
         (w-workspace-test--cr-splits nil))
     (cl-letf (((symbol-function 'code-reader-session-view-of) #'w-workspace-test--cr-view-of)
               ((symbol-function 'code-reader-session-view-for)
                (lambda (buf)
                  (or (w-workspace-test--cr-view-of buf)
                      (let ((view (list :file (buffer-file-name buf) :source buf)))
                        (push view w-workspace-test--cr-views)
                        view))))
               ((symbol-function 'code-reader-view-file) (lambda (view) (plist-get view :file)))
               ((symbol-function 'code-reader-view-explanation-buffer)
                (lambda (view) (plist-get view :explanation)))
               ((symbol-function 'code-reader-cache-find)
                (lambda (_view) (and w-workspace-test--cr-cached (list :text "saved"))))
               ((symbol-function 'code-reader-open)
                (lambda () (push (buffer-file-name) w-workspace-test--cr-opened)))
               ((symbol-function 'code-reader-show-diagram)
                (lambda () (push (buffer-file-name) w-workspace-test--cr-diagrams)))
               ((symbol-function 'code-reader-diagram-toggle-split)
                (lambda () (push (buffer-name) w-workspace-test--cr-splits))))
       (unwind-protect
           (progn ,@body)
         (cancel-function-timers #'w-workspace-panes--split-when-drawn)))))

(defun w-workspace-test--cr-layout (file)
  "Show FILE on the left, its explanation top right and its diagram bottom right.
Return (EXPLANATION . DIAGRAM).  Both buffers are made here, under the names
code-reader uses."
  (let* ((name (file-name-nondirectory file))
         (expl (generate-new-buffer (format "*code-reader: %s*" name)))
         (picture (generate-new-buffer (format "*code-reader diagram: %s*" name))))
    (find-file file)
    (push (list :file file :source (find-buffer-visiting file) :explanation expl)
          w-workspace-test--cr-views)
    (let* ((right (split-window-right)))
      (set-window-buffer right expl)
      (set-window-buffer (split-window right nil 'below) picture))
    (cons expl picture)))

(ert-deftest w-workspace-test-code-reader-pane-on-screen-is-recorded ()
  (w-workspace-test--with-env
    (w-workspace-test--with-code-reader
      (let* ((dir (w-workspace-test--project "alpha"))
             (key (w-workspace-key dir))
             (file (w-workspace-test--file dir "Controller.cs")))
        (persp-switch key)
        (let ((made (w-workspace-test--cr-layout file)))
          (w-workspace-save-all)
          (let ((panes (w-workspace-panes-read key)))
            (should (= 1 (length panes)))
            (should (equal file (plist-get (car panes) :file)))
            (should (plist-get (car panes) :diagram)))
          (kill-buffer (car made))
          (kill-buffer (cdr made)))))))

(ert-deftest w-workspace-test-code-reader-pane-reopens-from-its-saved-copy ()
  (w-workspace-test--with-env
    (w-workspace-test--with-code-reader
      (setq w-workspace-test--cr-cached t)
      (let* ((dir (w-workspace-test--project "alpha"))
             (key (w-workspace-key dir))
             (file (w-workspace-test--file dir "Controller.cs")))
        (persp-switch key)
        (w-workspace-test--cr-layout file)
        (w-workspace-save-all)
        ;; Restart: the perspective, its buffers and the views are gone.
        (persp-switch "elsewhere")
        (persp-kill key t)
        (setq w-workspace-test--cr-views nil)
        (dolist (buf (buffer-list))
          (when (string-prefix-p "*code-reader" (buffer-name buf))
            (kill-buffer buf)))
        (kill-buffer (find-buffer-visiting file))
        (w-workspace-test--stub-find
          (w-workspace-session-activate key)
          (should (= 0 w-workspace-test--find-calls)))
        (should (equal (list file) w-workspace-test--cr-opened))
        (should (equal (list file) w-workspace-test--cr-diagrams))))))

(ert-deftest w-workspace-test-diagram-is-split-below-its-explanation-once-drawn ()
  (w-workspace-test--with-env
    (w-workspace-test--with-code-reader
      (let* ((name "*code-reader diagram: Controller.cs*")
             (picture (generate-new-buffer name)))
        ;; Not drawn yet: nothing happens, and the poll is left to run.
        (set-window-buffer (selected-window) picture)
        (w-workspace-panes--split-when-drawn name 0)
        (should-not w-workspace-test--cr-splits)
        (with-current-buffer picture
          (setq-local code-reader-diagram--picture t))
        (w-workspace-panes--split-when-drawn name 3)
        (should (equal (list name) w-workspace-test--cr-splits))
        (kill-buffer picture)))))

(ert-deftest w-workspace-test-pane-without-a-saved-explanation-leaves-scratch ()
  (w-workspace-test--with-env
    (w-workspace-test--with-code-reader
      (let* ((dir (w-workspace-test--project "alpha"))
             (key (w-workspace-key dir))
             (file (w-workspace-test--file dir "Controller.cs")))
        (persp-switch key)
        (w-workspace-test--cr-layout file)
        (w-workspace-save-all)
        (persp-switch "elsewhere")
        (persp-kill key t)
        (setq w-workspace-test--cr-views nil)
        (dolist (buf (buffer-list))
          (when (string-prefix-p "*code-reader" (buffer-name buf))
            (kill-buffer buf)))
        (kill-buffer (find-buffer-visiting file))
        (w-workspace-test--stub-find
          (w-workspace-session-activate key)
          (should (= 0 w-workspace-test--find-calls)))
        (should-not w-workspace-test--cr-opened)
        (should-not w-workspace-test--cr-diagrams)
        (should (member "*scratch*" (w-workspace-test--window-names)))
        (should-not (member "*code-reader: Controller.cs*" (w-workspace-test--window-names)))))))

(provide 'w-workspace-test)

;;; w-workspace-test.el ends here
