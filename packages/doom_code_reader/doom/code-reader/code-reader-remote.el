;;; code-reader-remote.el --- offer Code Reader diagrams to w_emacs_remote -*- lexical-binding: t; -*-

;;; Commentary:

;; w_emacs_remote sends a Mermaid diagram to a client only when that client can
;; draw it.  The two hooks that say so are set in `code-reader-diagram.el', and
;; Code Reader loads that file only on first use.  A client that connects before
;; then never names the "diagram" feature, so the server sends the error panel.
;;
;; Requiring this file at startup installs the hooks as autoloads.  The diagram
;; module then loads the first time a diagram is actually drawn or read.

;;; Code:

(defvar w-emacs-remote-diagram-source-function)
(defvar w-emacs-remote-diagram-render-function)

(autoload 'code-reader-diagram--remote-source "code-reader-diagram")
(autoload 'code-reader-diagram--remote-render "code-reader-diagram")

(setq w-emacs-remote-diagram-source-function #'code-reader-diagram--remote-source
      w-emacs-remote-diagram-render-function #'code-reader-diagram--remote-render)

(provide 'code-reader-remote)
;;; code-reader-remote.el ends here
