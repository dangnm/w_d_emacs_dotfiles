;;; w-emacs-remote-discovery.el --- Search the LAN for servers  -*- lexical-binding: t; -*-

;;; Commentary:

;; Architecture 6.8. The server advertises _w-emacs-remote._tcp on the LAN with
;; dns-sd (w-emacs-remote-server.el). Search asks each address of the client's
;; /24 subnet, directly and unicast, for that service: one PTR query to port
;; 5353 from an ephemeral UDP port. No multicast group is joined. Each reply
;; names the service instance, and the additional records carry its SSH port,
;; version, and name. Replies that do not match are ignored. Found servers are
;; a hint: connecting still checks the SSH host key as usual.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'dns)
(require 'w-emacs-remote-mirror)
(require 'w-emacs-remote-history)

(defconst w-emacs-remote-discovery-service "_w-emacs-remote._tcp.local"
  "The DNS name of the service the server advertises.")

(defcustom w-emacs-remote-discovery-timeout 2
  "Seconds to wait for search replies (architecture 6.8)."
  :type 'number
  :group 'w-emacs-remote)

(defcustom w-emacs-remote-discovery-subnet nil
  "The /24 to search, such as 192.168.1.0/24, or nil for the first private adapter."
  :type '(choice (const nil) string)
  :group 'w-emacs-remote)

(defvar w-emacs-remote-discovery--found nil
  "The servers the last search found, in memory only.")

;;; Subnet

(defun w-emacs-remote-discovery--private-p (address)
  "Return non-nil if ADDRESS, an IPv4 vector, is in a private range (RFC 1918)."
  (let ((a (aref address 0)) (b (aref address 1)))
    (or (= a 10)
        (and (= a 172) (<= 16 b 31))
        (and (= a 192) (= b 168)))))

(defun w-emacs-remote-discovery--parse-subnet (text)
  "Return the first three octets of TEXT, a /24 such as 192.168.1.0/24, or nil."
  (when (and (stringp text)
             (string-match
              "\\`\\([0-9]+\\)\\.\\([0-9]+\\)\\.\\([0-9]+\\)\\.0/24\\'" text))
    (let ((octets (mapcar (lambda (i) (string-to-number (match-string i text)))
                          '(1 2 3))))
      (and (seq-every-p (lambda (n) (<= 0 n 255)) octets) octets))))

(defun w-emacs-remote-discovery--adapter-prefix ()
  "Return the /24 of the first private IPv4 adapter with a 255.255.255.0 netmask.
Nil if there is none. The netmask is read for each address, because one
interface can have several addresses."
  (cl-loop for (name . address) in (network-interface-list)
           when (and (vectorp address) (= (length address) 5)
                     (w-emacs-remote-discovery--private-p address))
           do (let ((info (network-interface-info name)))
                (when (and info
                           (equal (nth 0 info) address)
                           (equal (nth 2 info) [255 255 255 0 0]))
                  (cl-return (cl-subseq (append address nil) 0 3))))))

(defconst w-emacs-remote-discovery--windows-adapters-command
  (concat "$r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' "
          "-ErrorAction SilentlyContinue | "
          "Select-Object -ExpandProperty InterfaceIndex; "
          "Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | "
          "ForEach-Object { '{0}|{1}|{2}' -f $_.IPAddress, $_.PrefixLength, "
          "($r -contains $_.InterfaceIndex) }")
  "PowerShell command that prints ADDRESS|PREFIX|HAS-GATEWAY for each IPv4 address.
PowerShell is used because its output does not depend on the Windows language,
unlike ipconfig's labels. On WSL2 the LAN is the Windows adapter (A12).")

(defun w-emacs-remote-discovery--parse-windows-adapters (text)
  "Return the /24 of the best private adapter listed in TEXT, or nil.
TEXT has one line per address, as the PowerShell command prints them. An adapter
with a default gateway is preferred. Only /24 networks are used."
  (let ((with-gateway nil)
        (without nil))
    (dolist (raw (split-string text "[\r\n]+" t))
      (let ((line (string-trim raw)))
        (when (string-match
               "\\`\\([0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\)|\\([0-9]+\\)|\\(True\\|False\\)\\'"
               line)
          ;; Read the groups before any other search: split-string replaces the
          ;; match data.
          (let* ((address (match-string 1 line))
                 (prefix (string-to-number (match-string 2 line)))
                 (gateway (equal (match-string 3 line) "True"))
                 (octets (mapcar #'string-to-number
                                 (split-string address "\\."))))
            (when (and (= (length octets) 4)
                       (= prefix 24)
                       (w-emacs-remote-discovery--private-p (vconcat octets [0])))
              (if gateway
                  (push (seq-take octets 3) with-gateway)
                (push (seq-take octets 3) without)))))))
    (or (car (last with-gateway))
        (car (last without)))))

(defun w-emacs-remote-discovery--windows-prefix ()
  "On WSL2, return the /24 of the Windows LAN adapter (through PowerShell), or nil."
  (let ((program (executable-find "powershell.exe")))
    (when program
      (with-temp-buffer
        (condition-case nil
            (when (eql 0 (call-process program nil t nil "-NoProfile"
                                       "-NonInteractive" "-Command"
                                       w-emacs-remote-discovery--windows-adapters-command))
              (w-emacs-remote-discovery--parse-windows-adapters (buffer-string)))
          (error nil))))))

(defun w-emacs-remote-discovery--prefix ()
  "Return the first three octets of the /24 to search, or nil.
The setting w-emacs-remote-discovery-subnet wins. On WSL2 the Windows adapter is
read with PowerShell, because WSL2's own adapter is an internal NAT address."
  (cond
   (w-emacs-remote-discovery-subnet
    (or (w-emacs-remote-discovery--parse-subnet
         w-emacs-remote-discovery-subnet)
        (user-error "w_emacs_remote: discovery subnet must be a /24, such as 192.168.1.0/24")))
   ((w-emacs-remote-platform-wsl-p)
    (or (w-emacs-remote-discovery--windows-prefix)
        (w-emacs-remote-discovery--adapter-prefix)))
   (t (w-emacs-remote-discovery--adapter-prefix))))

(defun w-emacs-remote-discovery--hosts (prefix)
  "Return the 254 host addresses of the /24 PREFIX, skipping .0 and .255."
  (let ((base (mapconcat #'number-to-string prefix ".")))
    (cl-loop for last from 1 to 254 collect (format "%s.%d" base last))))

;;; Packets

(defun w-emacs-remote-discovery--query ()
  "Return the PTR query packet for the server service."
  (dns-write `((id 0) (response-p nil) (opcode query) (authoritative-p nil)
               (truncated-p nil) (recursion-desired-p nil)
               (response-code no-error)
               (queries ((,w-emacs-remote-discovery-service
                          (type PTR) (class IN))))
               (answers nil) (authorities nil) (additionals nil))))

(defun w-emacs-remote-discovery--clean (text)
  "Return TEXT without control characters. Names from the LAN are untrusted."
  (replace-regexp-in-string "[[:cntrl:]]" "" (format "%s" text)))

(defun w-emacs-remote-discovery--parse (spec address)
  "Return the server that the decoded reply SPEC from ADDRESS describes, or nil."
  (when (and (eq (dns-get 'response-p spec) t)
             (eq (dns-get 'response-code spec) 'no-error))
    (let* ((service w-emacs-remote-discovery-service)
           (suffix (concat "." service))
           (answers (dns-get 'answers spec))
           (additionals (dns-get 'additionals spec))
           (ptr (seq-find (lambda (rr)
                            (and (eq (dns-get 'type rr) 'PTR)
                                 (equal (car rr) service)))
                          answers)))
      (when ptr
        (let ((full (dns-get 'data ptr)))
          (when (and (stringp full) (string-suffix-p suffix full))
            (let* ((instance (substring full 0 (- (length full) (length suffix))))
                   (srv (seq-find (lambda (rr)
                                    (and (eq (dns-get 'type rr) 'SRV)
                                         (equal (car rr) full)))
                                  additionals))
                   (txt (seq-find (lambda (rr)
                                    (and (eq (dns-get 'type rr) 'TXT)
                                         (equal (car rr) full)))
                                  additionals))
                   (port (or (and srv (dns-get 'port (dns-get 'data srv))) 22))
                   (name (or (and txt
                                  (let ((text (dns-get 'data txt)))
                                    (and (stringp text)
                                         (string-match "name=\\([^[:cntrl:]]+\\)"
                                                       text)
                                         (match-string 1 text))))
                             instance)))
              (when (and (integerp port) (<= 1 port 65535))
                (list :host address
                      :instance (w-emacs-remote-discovery--clean instance)
                      :name (w-emacs-remote-discovery--clean name)
                      :ssh-port port)))))))))

(defun w-emacs-remote-discovery--collect (replies)
  "Return the servers in REPLIES, a list of (ADDRESS . DATA), one per address."
  (let ((servers nil))
    (dolist (reply replies)
      (let* ((address (car reply))
             (data (cdr reply))
             (spec (and (stringp data) (<= (length data) 9000)
                        (condition-case nil (dns-read data) (error nil))))
             (server (and spec
                          (condition-case nil
                              (w-emacs-remote-discovery--parse spec address)
                            (error nil)))))
        (when (and server
                   (not (seq-find (lambda (found)
                                    (equal (plist-get found :host) address))
                                  servers)))
          (push server servers))))
    (sort servers (lambda (a b)
                    (string< (plist-get a :host) (plist-get b :host))))))

;;; Sweep

(defun w-emacs-remote-discovery--sweep (prefix)
  "Ask every host of the /24 PREFIX for the service, and return the servers found.
Each host gets its own datagram socket, since one socket cannot send to many
addresses (A18). The sockets close when the timeout ends."
  (let ((query (w-emacs-remote-discovery--query))
        (sockets nil)
        (replies nil))
    (unwind-protect
        (progn
          (dolist (host (w-emacs-remote-discovery--hosts prefix))
            (let* ((address host)
                   (proc (condition-case nil
                             (make-network-process
                              :name "w-emacs-remote-search" :type 'datagram
                              :host address :service 5353
                              :coding 'no-conversion :noquery t
                              :filter (lambda (_proc data)
                                        (push (cons address data) replies)))
                           (error nil))))
              (when proc
                (push proc sockets)
                (condition-case nil
                    (process-send-string proc query)
                  (error nil)))))
          (unless sockets
            (user-error "w_emacs_remote: could not open UDP sockets for the search"))
          ;; A responder can miss a query, or answer only once a fresh service has
          ;; settled, so every query is sent again halfway through the timeout
          ;; (RFC 6762 repeats queries for the same reason).
          (let* ((start (float-time))
                 (deadline (+ start w-emacs-remote-discovery-timeout))
                 (resend-at (+ start (/ w-emacs-remote-discovery-timeout 2.0)))
                 (resent nil))
            (while (< (float-time) deadline)
              (when (and (not resent) (>= (float-time) resend-at))
                (setq resent t)
                (dolist (proc sockets)
                  (when (process-live-p proc)
                    (condition-case nil
                        (process-send-string proc query)
                      (error nil)))))
              (accept-process-output nil 0.05))))
      (dolist (proc sockets)
        (when (process-live-p proc)
          (delete-process proc))))
    (w-emacs-remote-discovery--collect replies)))

;;; Search

(defun w-emacs-remote-discovery--label (server)
  "Return the text shown for SERVER in the list of found servers."
  (format "%s  (%s:%d)"
          (plist-get server :name) (plist-get server :host)
          (plist-get server :ssh-port)))

(defun w-emacs-remote-discovery--user (host)
  "Return the SSH user for HOST: the one from history if known, else asked for."
  (let ((known (seq-find (lambda (entry)
                           (equal (plist-get entry :host) host))
                         (w-emacs-remote-history-entries))))
    (if known
        (plist-get known :user)
      (string-trim (read-string (format "SSH user for %s: " host) nil nil
                                (user-login-name))))))

(defun w-emacs-remote-discovery--entry (server)
  "Return the connection entry for SERVER, a found server."
  (let* ((host (plist-get server :host))
         (user (w-emacs-remote-discovery--user host)))
    (unless (and (w-emacs-remote-platform-valid-name-p host)
                 (w-emacs-remote-platform-valid-name-p user))
      (user-error "w_emacs_remote: host or user is not a valid name"))
    (list :host host :user user
          :ssh-port (plist-get server :ssh-port)
          :server-port w-emacs-remote-server-port
          :identity w-emacs-remote-ssh-identity)))

;;;###autoload
(defun w-emacs-remote-search ()
  "Search the LAN for servers, and connect to the one chosen (SPC o t r s)."
  (interactive)
  (w-emacs-remote-mirror--check-free)
  (let* ((prefix (or (w-emacs-remote-discovery--prefix)
                     (user-error "w_emacs_remote: no private LAN adapter found; set w-emacs-remote-discovery-subnet")))
         (base (mapconcat #'number-to-string prefix ".")))
    (message "w_emacs_remote: searching %s.0/24 for servers ..." base)
    (let ((found (w-emacs-remote-discovery--sweep prefix)))
      (setq w-emacs-remote-discovery--found found)
      (unless found
        (user-error "w_emacs_remote: no server answered on %s.0/24" base))
      (let* ((table (mapcar (lambda (server)
                              (cons (w-emacs-remote-discovery--label server) server))
                            found))
             (choice (completing-read "Connect to a server found on the LAN: "
                                      (mapcar #'car table) nil t))
             (server (cdr (assoc choice table))))
        (w-emacs-remote-mirror--connect-entry
         (w-emacs-remote-discovery--entry server))))))

(provide 'w-emacs-remote-discovery)
;;; w-emacs-remote-discovery.el ends here
