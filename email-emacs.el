;;; email-emacs.el --- Emacs email client using email.c backend -*- lexical-binding: t; -*-
;;
;; SPDX-License-Identifier: AGPL-3.0-or-later
;; Copyright (C) 2026 Zach Podbielniak
;;
;; A port of email-nvim to Emacs Lisp for Doom Emacs / Evil mode.
;; Buffer-based email client: :w deletes messages (inbox) or sends (compose).
;;
;; Requirements: Emacs 29+, evil, email.c CLI binary
;;
;;; Code:

;; ============================================================================
;; Configuration
;; ============================================================================

(defvar email-cmd "email.c"
  "Path or name of the email.c CLI binary.")

(defvar email-config-file nil
  "Path to email.yaml config file.  nil uses the default location.")

(defvar email-from nil
  "Your email address.  Used in reply-all to exclude yourself from recipients.")

(defvar email-signature nil
  "Signature text auto-inserted below the `-- ' line in compose buffers.")

(defvar email-default-folder "INBOX"
  "Default IMAP folder opened by `email-open' with no argument.")

(defvar email-inbox-limit 50
  "Maximum number of messages to fetch per folder.")

(defvar email-auto-mark-read nil
  "When non-nil, mark messages as \\Seen when opened in the reader.")

(defvar email-confirm-delete t
  "When non-nil, prompt for confirmation before deleting messages on :w in inbox.")

(defvar email-confirm-send t
  "When non-nil, prompt with recipient list before sending on :w in compose.")

(defvar email-converters
  '(("text/html" . "w3m -dump -o display_link_number=1 -T text/html -I %{charset} -O utf-8"))
  "Alist of MIME content-type regexps to shell commands.
When the reader opens a message whose Content-Type matches a key, the body
is piped through that command and the output replaces the body.
Use %{charset} as a placeholder for the message's charset.")

;; ============================================================================
;; Faces
;; ============================================================================

(defface email-header-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for email header field names (From:, To:, Subject:, etc.).")

(defface email-separator-face
  '((t :inherit font-lock-comment-face))
  "Face for the ─── separator line in reader and compose buffers.")

(defface email-unread-face
  '((t :inherit font-lock-string-face :weight bold))
  "Face for unread message lines in the inbox.")

;; ============================================================================
;; Backend — async email.c wrapper
;; ============================================================================

(defun email--build-base-args ()
  "Return base argument list: ([--config FILE]).  email-cmd is the binary."
  (when email-config-file
    (list "--config" email-config-file)))

(defun email--run-async (args callback)
  "Run email.c with ARGS appended to the base arguments, asynchronously.
CALLBACK is called as (ok output) when the process exits.
ok is t on exit-code 0, nil otherwise.  output is trimmed stdout."
  (let* ((cmd (append (list email-cmd) (email--build-base-args) args))
         (out-buf (generate-new-buffer " *email-async*")))
    (make-process
     :name "email.c"
     :buffer out-buf
     :command cmd
     :noquery t
     :sentinel
     (lambda (proc _event)
       (unless (process-live-p proc)
         (let* ((exit   (process-exit-status proc))
                (output (with-current-buffer (process-buffer proc)
                          (buffer-string))))
           (kill-buffer (process-buffer proc))
           (funcall callback (= exit 0) (string-trim output))))))))

(defun email--parse-json (raw)
  "Parse RAW JSON string; return Lisp value or nil on failure."
  (condition-case nil
      (json-parse-string raw :object-type 'alist :array-type 'list)
    (error nil)))

(defun email--backend-messages (folder opts callback)
  "Fetch message list from FOLDER.
OPTS is a plist; recognised keys: :limit :unread.
CALLBACK receives (messages err).  messages is a list of alists."
  (let* ((limit (or (plist-get opts :limit) email-inbox-limit))
         (args  (append (list "read" "--json" "-f" folder
                              "-n" (number-to-string limit))
                        (when (plist-get opts :unread) '("-u")))))
    (email--run-async args
      (lambda (ok output)
        (if ok
            (funcall callback (or (email--parse-json output) '()) nil)
          (funcall callback nil output))))))

(defun email--backend-message (folder uid callback)
  "Fetch full message at UID in FOLDER.
CALLBACK receives (message err)."
  (let ((args (delq nil
                    (list "read" "--json" "-f" folder
                          "-n" "1"
                          "--uid" (number-to-string uid)
                          "--full"
                          (when email-auto-mark-read "--mark-read")))))
    (email--run-async args
      (lambda (ok output)
        (if ok
            (let ((msgs (email--parse-json output)))
              (if (and msgs (> (length msgs) 0))
                  (funcall callback (car msgs) nil)
                (funcall callback nil "Message not found")))
          (funcall callback nil output))))))

(defun email--backend-send (opts callback)
  "Send an email described by OPTS plist.
Keys: :to (list) :cc (list) :bcc (list) :subject :body :reply-to :in-reply-to.
CALLBACK receives (ok message)."
  (let ((args (list "send")))
    (dolist (addr (or (plist-get opts :to) '()))
      (setq args (append args (list "-t" addr))))
    (dolist (addr (or (plist-get opts :cc) '()))
      (setq args (append args (list "-c" addr))))
    (dolist (addr (or (plist-get opts :bcc) '()))
      (setq args (append args (list "-b" addr))))
    (when (plist-get opts :subject)
      (setq args (append args (list "-s" (plist-get opts :subject)))))
    (when (plist-get opts :reply-to)
      (setq args (append args (list "--reply-to" (plist-get opts :reply-to)))))
    (when (plist-get opts :in-reply-to)
      (setq args (append args (list "--in-reply-to" (plist-get opts :in-reply-to)))))
    (setq args (append args (list "--body" (or (plist-get opts :body) ""))))
    (email--run-async args callback)))

(defun email--backend-delete (folder uids callback)
  "Delete messages in FOLDER by UIDS (list of integers).
CALLBACK receives (ok message)."
  (if (null uids)
      (funcall callback t "Nothing to delete")
    (email--run-async
     (append (list "rm" "-f" folder) (mapcar #'number-to-string uids))
     callback)))

(defun email--backend-move (src dest uids callback)
  "Move UIDS from SRC folder to DEST folder.
CALLBACK receives (ok message)."
  (if (null uids)
      (funcall callback t "Nothing to move")
    (email--run-async
     (append (list "move" "-f" src "-d" dest) (mapcar #'number-to-string uids))
     callback)))

(defun email--backend-folders (callback)
  "List IMAP folders.
CALLBACK receives (folders err) where folders is a list of strings."
  (email--run-async '("folders")
    (lambda (ok output)
      (if ok
          (funcall callback
                   (seq-filter (lambda (s) (not (string-empty-p (string-trim s))))
                               (split-string output "\n"))
                   nil)
        (funcall callback nil output)))))

(defun email--backend-search (folder query callback)
  "Search messages in FOLDER.
QUERY is a plist; keys: :from :subject :since :before :body :unread :limit.
CALLBACK receives (messages err)."
  (let ((args (list "search" "--json" "-f" folder)))
    (when (plist-get query :from)
      (setq args (append args (list "--from" (plist-get query :from)))))
    (when (plist-get query :subject)
      (setq args (append args (list "--subject" (plist-get query :subject)))))
    (when (plist-get query :since)
      (setq args (append args (list "--since" (plist-get query :since)))))
    (when (plist-get query :before)
      (setq args (append args (list "--before" (plist-get query :before)))))
    (when (plist-get query :body)
      (setq args (append args (list "--body" (plist-get query :body)))))
    (when (plist-get query :unread)
      (setq args (append args '("-u"))))
    (when (plist-get query :limit)
      (setq args (append args (list "-n" (number-to-string (plist-get query :limit))))))
    (email--run-async args
      (lambda (ok output)
        (if ok
            (funcall callback (or (email--parse-json output) '()) nil)
          (funcall callback nil output))))))

(defun email--backend-flag (folder uids action flag-name callback)
  "Apply ACTION (\"add\" or \"remove\") to FLAG-NAME on UIDS in FOLDER.
CALLBACK receives (ok message)."
  (email--run-async
   (append (list "flag" "-f" folder (concat "--" action) flag-name)
           (mapcar #'number-to-string uids))
   callback))

;; ============================================================================
;; Utilities
;; ============================================================================

(defun email--msg-field (msg field)
  "Return FIELD (symbol) from MSG alist as returned by email.c JSON parsing."
  (alist-get field msg))

(defun email--shorten-date (date-str)
  "Extract short date from RFC 2822 DATE-STR (\"Mon, 28 Mar 2026...\" → \"28 Mar\")."
  (or (and date-str
           (string-match "\\w+,\\s-+\\([0-9]+\\s-+\\w+\\)" date-str)
           (match-string 1 date-str))
      (when (and date-str (not (string-empty-p date-str)))
        (substring date-str 0 (min 12 (length date-str))))
      ""))

(defun email--parse-addresses (str)
  "Split STR on commas or semicolons; return list of trimmed non-empty strings."
  (when (and str (not (string-empty-p (string-trim str))))
    (seq-filter (lambda (s) (not (string-empty-p s)))
                (mapcar #'string-trim (split-string str "[,;]")))))

(defun email--convert-mime (body content-type charset)
  "Convert BODY through a configured MIME converter if CONTENT-TYPE matches.
Performs HTML content-sniffing when CONTENT-TYPE is empty.
Returns converted body, or BODY unchanged if no converter matches."
  (let ((ct (or content-type ""))
        (cs (if (and charset (not (string-empty-p charset))) charset "utf-8")))
    ;; Content sniffing: detect HTML when content-type is blank
    (when (string-empty-p ct)
      (let ((trimmed (string-trim body)))
        (when (or (string-prefix-p "<!DOCTYPE" trimmed)
                  (string-prefix-p "<html"     trimmed)
                  (string-prefix-p "<HTML"     trimmed)
                  (string-prefix-p "<head"     trimmed)
                  (string-prefix-p "<HEAD"     trimmed)
                  (string-prefix-p "<?xml"     trimmed))
          (setq ct "text/html"))))
    (let ((result body))
      (catch 'converted
        (dolist (pair email-converters)
          (when (string-match-p (car pair) ct)
            (let* ((cmd (replace-regexp-in-string "%{charset}" cs (cdr pair) t t))
                   (converted
                    (with-temp-buffer
                      (insert body)
                      (when (= 0 (shell-command-on-region
                                  (point-min) (point-max) cmd (current-buffer) t))
                        (buffer-string)))))
              (when (and converted (not (string-empty-p converted)))
                (setq result converted))
              (throw 'converted nil)))))
      result)))

;; ============================================================================
;; Inbox Buffer
;; ============================================================================

(defvar-local email-inbox--folder nil
  "IMAP folder displayed in this inbox buffer.")

(defvar-local email-inbox--messages nil
  "List of message alists fetched from the server.")

(defvar-local email-inbox--original-uids nil
  "UID list as of the last render; used to compute deletions on :w.")

(defvar-local email-inbox--header-lines 2
  "Number of header/separator lines at the top of the inbox buffer.")

(defvar-local email-inbox--loading nil
  "Non-nil while an async fetch is in progress.")

(defconst email--uid-col-width 7
  "Width of the UID column in the inbox list.")

(defun email--inbox-format-line (msg from-w subject-w)
  "Format a single inbox line for MSG with column widths FROM-W and SUBJECT-W."
  (let* ((uid-str  (number-to-string (or (email--msg-field msg 'uid) 0)))
         (flag     (if (email--msg-field msg '_unread) "* " "  "))
         (from     (or (email--msg-field msg 'from) "(unknown)"))
         (subject  (or (email--msg-field msg 'subject) "(no subject)"))
         (date     (email--shorten-date (email--msg-field msg 'date))))
    (format (concat "%-" (number-to-string email--uid-col-width) "s %s"
                    "%-" (number-to-string from-w) "s  "
                    "%-" (number-to-string subject-w) "s  %s")
            uid-str flag
            (substring from    0 (min from-w    (length from)))
            (substring subject 0 (min subject-w (length subject)))
            date)))

(defun email--inbox-uid-from-line (line)
  "Extract the integer UID from the first column of an inbox LINE, or nil."
  (when (and line (string-match "^\\([0-9]+\\)" line))
    (string-to-number (match-string 1 line))))

(defun email--inbox-render (buf)
  "Render inbox buffer BUF from buffer-local state."
  (with-current-buffer buf
    (let ((inhibit-read-only t))
      (erase-buffer)
      (cond
       (email-inbox--loading
        (insert "  Loading...\n"))
       (t
        (let* ((messages  (or email-inbox--messages '()))
               (win       (get-buffer-window buf))
               (win-w     (if win (window-width win) 80))
               (from-w    (max 20 (floor (* win-w 0.25))))
               (subject-w (max 30 (floor (* win-w 0.45))))
               (header    (format (concat "%-" (number-to-string email--uid-col-width)
                                          "s   %-" (number-to-string from-w)
                                          "s  %-" (number-to-string subject-w)
                                          "s  %s")
                                  "UID" "From" "Subject" "Date"))
               (sep       (make-string (min win-w (+ (length header) 10)) ?─)))
          ;; Write header and separator
          (insert header "\n" sep "\n")
          (setq email-inbox--header-lines 2
                email-inbox--original-uids nil)
          ;; Write message lines; track original UIDs for deletion diffing
          (if (null messages)
              (insert "  (no messages)\n")
            (dolist (msg messages)
              (insert (email--inbox-format-line msg from-w subject-w) "\n")
              (push (email--msg-field msg 'uid) email-inbox--original-uids)))
          (setq email-inbox--original-uids (nreverse email-inbox--original-uids))
          ;; Apply faces to header and separator lines
          (save-excursion
            (goto-char (point-min))
            (put-text-property (line-beginning-position) (line-end-position)
                               'font-lock-face 'email-header-face)
            (forward-line 1)
            (put-text-property (line-beginning-position) (line-end-position)
                               'font-lock-face 'email-separator-face)
            ;; Apply unread face to unread message lines
            (forward-line 1)
            (dolist (msg messages)
              (when (email--msg-field msg '_unread)
                (put-text-property (line-beginning-position) (line-end-position)
                                   'font-lock-face 'email-unread-face))
              (forward-line 1))))))
      ;; Cursor to first message line
      (goto-char (point-min))
      (forward-line email-inbox--header-lines)
      (set-buffer-modified-p nil))))

(defun email--inbox-fetch (buf &optional opts)
  "Fetch messages for inbox buffer BUF.
OPTS is a plist with optional :limit and :unread keys."
  (with-current-buffer buf
    (setq email-inbox--loading t)
    (email--inbox-render buf)
    (let ((folder email-inbox--folder))
      (email--backend-messages folder opts
        (lambda (messages err)
          (when (buffer-live-p buf)
            (with-current-buffer buf
              (setq email-inbox--loading nil)
              (if err
                  (progn
                    (message "email-emacs: %s" err)
                    (setq email-inbox--messages nil))
                ;; Sort by UID descending so newest appears first
                (setq email-inbox--messages
                      (sort (or messages '())
                            (lambda (a b)
                              (> (or (email--msg-field a 'uid) 0)
                                 (or (email--msg-field b 'uid) 0))))))
              (email--inbox-render buf))))))))

(defun email--inbox-handle-write ()
  "Handle :w in inbox: compute deleted UIDs and remove from server.
Registered on `write-contents-functions'; returns t to prevent file write."
  (let* ((buf          (current-buffer))
         (all-lines    (split-string (buffer-string) "\n"))
         (current-uids (make-hash-table :test #'equal))
         (deleted-uids nil))
    ;; Collect UIDs still present in the buffer (skip header lines)
    (let ((i 0))
      (dolist (line all-lines)
        (cl-incf i)
        (when (> i email-inbox--header-lines)
          (let ((uid (email--inbox-uid-from-line line)))
            (when uid (puthash uid t current-uids))))))
    ;; UIDs in original list but no longer in buffer = deleted
    (dolist (uid email-inbox--original-uids)
      (unless (gethash uid current-uids)
        (push uid deleted-uids)))
    (setq deleted-uids (nreverse deleted-uids))
    (if (null deleted-uids)
        (progn
          (set-buffer-modified-p nil)
          (message "email-emacs: no changes"))
      (if (and email-confirm-delete
               (not (y-or-n-p (format "Delete %d message(s)?" (length deleted-uids)))))
          (progn
            (email--inbox-render buf)
            (message "email-emacs: delete cancelled"))
        (message "email-emacs: deleting %d message(s)..." (length deleted-uids))
        (let ((folder email-inbox--folder))
          (email--backend-delete folder deleted-uids
            (lambda (ok msg-str)
              (when (buffer-live-p buf)
                (with-current-buffer buf
                  (if ok
                      (let ((del-set (make-hash-table :test #'equal)))
                        (dolist (uid deleted-uids) (puthash uid t del-set))
                        (setq email-inbox--messages
                              (seq-remove
                               (lambda (m) (gethash (email--msg-field m 'uid) del-set))
                               email-inbox--messages))
                        (email--inbox-render buf)
                        (message "email-emacs: deleted %d message(s)" (length deleted-uids)))
                    (email--inbox-render buf)
                    (message "email-emacs: delete failed: %s" msg-str))))))))))
  t) ;; Non-nil: tell write-contents-functions we handled the save

(defun email--inbox-uid-at-point ()
  "Return UID of message on current line, or nil if on a header line."
  (when (> (line-number-at-pos) email-inbox--header-lines)
    (email--inbox-uid-from-line (thing-at-point 'line t))))

(defun email--inbox-message-at-point ()
  "Return message alist for message under cursor, or nil."
  (let ((uid (email--inbox-uid-at-point)))
    (when uid
      (seq-find (lambda (m) (= (or (email--msg-field m 'uid) -1) uid))
                email-inbox--messages))))

(defun email-inbox-open-message ()
  "Open the email under cursor in the reader buffer."
  (interactive)
  (let ((uid (email--inbox-uid-at-point)))
    (when uid
      (email--reader-open email-inbox--folder uid (current-buffer)))))

(defun email-inbox-reply ()
  "Open compose buffer replying to the message under cursor."
  (interactive)
  (let ((msg (email--inbox-message-at-point)))
    (when msg
      (email--compose-open
       (list :to         (list (email--msg-field msg 'from))
             :subject    (concat "Re: " (or (email--msg-field msg 'subject) ""))
             :in-reply-to (email--msg-field msg 'message_id))))))

(defun email-inbox-forward ()
  "Forward the message under cursor."
  (interactive)
  (let ((uid    (email--inbox-uid-at-point))
        (folder email-inbox--folder))
    (when uid
      (email--backend-message folder uid
        (lambda (msg err)
          (if (or err (null msg))
              (message "email-emacs: could not fetch message for forward")
            (email--compose-open
             (list :subject (concat "Fwd: " (or (email--msg-field msg 'subject) ""))
                   :body    (concat "\n\n---------- Forwarded message ----------\n"
                                    "From: "    (or (email--msg-field msg 'from)    "") "\n"
                                    "Subject: " (or (email--msg-field msg 'subject) "") "\n"
                                    "Date: "    (or (email--msg-field msg 'date)    "") "\n\n"
                                    (or (email--msg-field msg 'body) ""))))))))))

(defun email-inbox-move ()
  "Move the message under cursor to another folder."
  (interactive)
  (let ((uid    (email--inbox-uid-at-point))
        (folder email-inbox--folder)
        (buf    (current-buffer)))
    (when uid
      (let ((dest (read-string "Move to folder: ")))
        (unless (string-empty-p dest)
          (email--backend-move folder dest (list uid)
            (lambda (ok msg-str)
              (if ok
                  (progn
                    (message "email-emacs: moved to %s" dest)
                    (email--inbox-fetch buf))
                (message "email-emacs: move failed: %s" msg-str)))))))))

(defun email-inbox-toggle-flag ()
  "Toggle the \\Flagged flag on the message under cursor."
  (interactive)
  (let ((uid (email--inbox-uid-at-point)))
    (when uid
      (email--backend-flag email-inbox--folder (list uid) "add" "flagged"
        (lambda (ok msg-str)
          (if ok (message "email-emacs: flagged")
            (message "email-emacs: flag failed: %s" msg-str)))))))

(defun email-inbox-refresh ()
  "Refresh the inbox buffer from the server."
  (interactive)
  (email--inbox-fetch (current-buffer)))

(defun email-inbox-search ()
  "Search messages in the current folder by subject."
  (interactive)
  (let ((query  (read-string "Search: "))
        (folder email-inbox--folder)
        (buf    (current-buffer)))
    (unless (string-empty-p query)
      (email--backend-search folder (list :subject query)
        (lambda (messages err)
          (when (buffer-live-p buf)
            (with-current-buffer buf
              (if err
                  (message "email-emacs: search failed: %s" err)
                (setq email-inbox--messages (or messages '()))
                (email--inbox-render buf)
                (message "email-emacs: %d result(s)" (length (or messages '())))))))))))

(defvar email-inbox-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET")         #'email-inbox-open-message)
    (define-key map (kbd "<backspace>") #'email-folders)
    (define-key map (kbd "r")           #'email-inbox-reply)
    (define-key map (kbd "f")           #'email-inbox-forward)
    (define-key map (kbd "c")           #'email-compose)
    (define-key map (kbd "m")           #'email-inbox-move)
    (define-key map (kbd "s")           #'email-inbox-toggle-flag)
    (define-key map (kbd "/")           #'email-inbox-search)
    (define-key map (kbd "q")           #'kill-current-buffer)
    (define-key map (kbd "C-c C-k")     #'kill-current-buffer)
    map)
  "Keymap for `email-inbox-mode'.")

(define-derived-mode email-inbox-mode text-mode "Email:Inbox"
  "Major mode for the email inbox buffer.
Navigate messages with j/k.  Use `dd' to delete lines then `:w' to
commit those deletions to the server.

\\{email-inbox-mode-map}"
  (setq truncate-lines t)
  ;; Intercept :w to run deletion handler instead of writing a file
  (add-hook 'write-contents-functions #'email--inbox-handle-write nil t)
  ;; Evil normal-state keybindings
  (when (bound-and-true-p evil-mode)
    (evil-local-set-key 'normal (kbd "RET")         #'email-inbox-open-message)
    (evil-local-set-key 'normal (kbd "<backspace>") #'email-folders)
    (evil-local-set-key 'normal (kbd "r")           #'email-inbox-reply)
    (evil-local-set-key 'normal (kbd "f")           #'email-inbox-forward)
    (evil-local-set-key 'normal (kbd "c")           #'email-compose)
    (evil-local-set-key 'normal (kbd "m")           #'email-inbox-move)
    (evil-local-set-key 'normal (kbd "s")           #'email-inbox-toggle-flag)
    (evil-local-set-key 'normal (kbd "g r")         #'email-inbox-refresh)
    (evil-local-set-key 'normal (kbd "/")           #'email-inbox-search)
    (evil-local-set-key 'normal (kbd "q")           #'kill-current-buffer)))

(defun email--inbox-open (folder)
  "Open inbox buffer for FOLDER, reusing an existing one when available."
  (let ((existing nil))
    ;; Search for an already-open inbox buffer for this folder
    (dolist (buf (buffer-list))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (and (eq major-mode 'email-inbox-mode)
                        (equal email-inbox--folder folder))))
        (setq existing buf)))
    (if existing
        (progn
          (switch-to-buffer existing)
          (email--inbox-fetch existing))
      ;; Create a new inbox buffer
      (let ((buf (generate-new-buffer (format "*email-inbox: %s*" folder))))
        (switch-to-buffer buf)
        (email-inbox-mode)
        (setq email-inbox--folder folder)
        ;; Set a dummy buffer-file-name so :w (evil-write) calls save-buffer
        ;; rather than prompting for a file name.  write-contents-functions
        ;; intercepts before any real file I/O.
        (setq buffer-file-name
              (expand-file-name (format "email-inbox--%s--%d"
                                        (replace-regexp-in-string "[^a-zA-Z0-9]" "-" folder)
                                        (emacs-pid))
                                temporary-file-directory))
        (set-buffer-modified-p nil)
        (email--inbox-fetch buf)))))

;; ============================================================================
;; Reader Buffer
;; ============================================================================

(defvar-local email-reader--folder nil
  "IMAP folder of the displayed message.")

(defvar-local email-reader--uid nil
  "UID of the displayed message.")

(defvar-local email-reader--message nil
  "Full message alist from email.c.")

(defvar-local email-reader--inbox-buffer nil
  "Originating inbox buffer, used for back-navigation.")

(defvar-local email-reader--loading nil
  "Non-nil while the async message fetch is in progress.")

(defvar-local email-reader--body-line 1
  "Line number (1-based) where the message body begins.")

(defun email--reader-render (buf)
  "Render the reader buffer BUF from buffer-local state."
  (with-current-buffer buf
    (let ((inhibit-read-only t))
      (erase-buffer)
      (cond
       (email-reader--loading
        (insert "  Loading...\n"))
       ((null email-reader--message)
        (insert "  (message not found)\n"))
       (t
        (let* ((msg     email-reader--message)
               (from    (or (email--msg-field msg 'from)    "(unknown)"))
               (to      (or (email--msg-field msg 'to)      ""))
               (cc      (email--msg-field msg 'cc))
               (subject (or (email--msg-field msg 'subject) "(no subject)"))
               (date    (or (email--msg-field msg 'date)    ""))
               (atts    (email--msg-field msg 'attachments))
               (body    (or (email--msg-field msg 'body)    ""))
               (ct      (or (email--msg-field msg 'content_type) ""))
               (charset (or (email--msg-field msg 'charset) "utf-8"))
               (win     (get-buffer-window buf))
               (sep-w   (min 80 (if win (window-width win) 80)))
               (hdr-start (point)))
          ;; Header block
          (insert (format "From:    %s\n" from))
          (insert (format "To:      %s\n" to))
          (when (and cc (not (string-empty-p cc)))
            (insert (format "Cc:      %s\n" cc)))
          (insert (format "Subject: %s\n" subject))
          (insert (format "Date:    %s\n" date))
          (when (and atts (> (length atts) 0))
            (let ((names (mapcar (lambda (a)
                                   (or (alist-get 'filename a)
                                       (alist-get 'name a)
                                       "(unnamed)"))
                                 atts)))
              (insert (format "Attach:  %s\n" (string-join names ", ")))))
          (insert (make-string sep-w ?─) "\n")
          ;; Remember where the body starts (for cursor positioning)
          (setq email-reader--body-line (line-number-at-pos))
          ;; Apply header and separator faces
          (save-excursion
            (goto-char hdr-start)
            (while (not (looking-at "^─"))
              (put-text-property (line-beginning-position) (line-end-position)
                                 'font-lock-face 'email-header-face)
              (forward-line 1))
            (put-text-property (line-beginning-position) (line-end-position)
                               'font-lock-face 'email-separator-face))
          ;; MIME-converted body
          (insert (email--convert-mime body ct charset)))))
      ;; Position cursor at start of body
      (goto-char (point-min))
      (forward-line (1- email-reader--body-line))
      (set-buffer-modified-p nil))))

(defun email--reader-back ()
  "Switch back to the inbox buffer this reader was opened from."
  (interactive)
  (if (and email-reader--inbox-buffer (buffer-live-p email-reader--inbox-buffer))
      (switch-to-buffer email-reader--inbox-buffer)
    (kill-current-buffer)))

(defun email--reader-reply ()
  "Reply to the displayed message."
  (interactive)
  (when email-reader--message
    (let ((msg email-reader--message))
      (email--compose-open
       (list :to          (list (email--msg-field msg 'from))
             :subject     (concat "Re: " (or (email--msg-field msg 'subject) ""))
             :in-reply-to (email--msg-field msg 'message_id)
             :quote-body  (email--msg-field msg 'body))))))

(defun email--reader-reply-all ()
  "Reply-all to the displayed message."
  (interactive)
  (when email-reader--message
    (let* ((msg     email-reader--message)
           (all-to  (list (email--msg-field msg 'from)))
           (orig-to (email--msg-field msg 'to)))
      ;; Add original To: recipients, excluding self
      (dolist (addr (email--parse-addresses orig-to))
        (when (and (not (string-empty-p addr))
                   (or (null email-from)
                       (not (string= addr email-from))))
          (push addr all-to)))
      (email--compose-open
       (list :to          (nreverse all-to)
             :cc-str      (email--msg-field msg 'cc)
             :subject     (concat "Re: " (or (email--msg-field msg 'subject) ""))
             :in-reply-to (email--msg-field msg 'message_id)
             :quote-body  (email--msg-field msg 'body))))))

(defun email--reader-forward ()
  "Forward the displayed message."
  (interactive)
  (when email-reader--message
    (let ((msg email-reader--message))
      (email--compose-open
       (list :subject (concat "Fwd: " (or (email--msg-field msg 'subject) ""))
             :body    (concat "\n\n---------- Forwarded message ----------\n"
                              "From: "    (or (email--msg-field msg 'from)    "") "\n"
                              "Subject: " (or (email--msg-field msg 'subject) "") "\n"
                              "Date: "    (or (email--msg-field msg 'date)    "") "\n\n"
                              (or (email--msg-field msg 'body) "")))))))

(defvar email-reader-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "<backspace>") #'email--reader-back)
    (define-key map (kbd "r")           #'email--reader-reply)
    (define-key map (kbd "R")           #'email--reader-reply-all)
    (define-key map (kbd "f")           #'email--reader-forward)
    (define-key map (kbd "c")           #'email-compose)
    (define-key map (kbd "q")           #'kill-current-buffer)
    map)
  "Keymap for `email-reader-mode'.")

(define-derived-mode email-reader-mode special-mode "Email:Reader"
  "Major mode for reading a single email message.

\\{email-reader-mode-map}"
  (when (bound-and-true-p evil-mode)
    (evil-local-set-key 'normal (kbd "<backspace>") #'email--reader-back)
    (evil-local-set-key 'motion (kbd "<backspace>") #'email--reader-back)
    (evil-local-set-key 'normal (kbd "r")           #'email--reader-reply)
    (evil-local-set-key 'normal (kbd "R")           #'email--reader-reply-all)
    (evil-local-set-key 'normal (kbd "f")           #'email--reader-forward)
    (evil-local-set-key 'normal (kbd "c")           #'email-compose)
    (evil-local-set-key 'normal (kbd "q")           #'kill-current-buffer)
    (evil-local-set-key 'motion (kbd "q")           #'kill-current-buffer)))

(defun email--reader-open (folder uid inbox-buf)
  "Open a reader buffer for message UID in FOLDER.
INBOX-BUF is the originating inbox buffer used for back-navigation."
  (let ((buf (generate-new-buffer (format "*email-reader: %d*" uid))))
    (switch-to-buffer buf)
    (email-reader-mode)
    (setq email-reader--folder       folder
          email-reader--uid          uid
          email-reader--inbox-buffer inbox-buf
          email-reader--loading      t)
    (email--reader-render buf)
    ;; Async fetch of full message
    (email--backend-message folder uid
      (lambda (msg err)
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (setq email-reader--loading nil)
            (if err
                (message "email-emacs: %s" err)
              (setq email-reader--message msg)
              ;; Rename buffer to truncated subject
              (let ((subj (email--msg-field msg 'subject)))
                (when subj
                  (ignore-errors
                    (rename-buffer
                     (format "*email-reader: %s*"
                             (substring subj 0 (min 40 (length subj))))
                     t)))))
            (email--reader-render buf)))))))

;; ============================================================================
;; Compose Buffer
;; ============================================================================

(defvar-local email-compose--in-reply-to nil
  "Message-ID this compose buffer replies to (for threading headers).")

(defun email--compose-build-template (opts)
  "Build compose buffer lines from OPTS plist.
Keys: :to :cc :cc-str :bcc :subject :body :quote-body :in-reply-to."
  (let* ((to-list    (plist-get opts :to))
         (cc-list    (plist-get opts :cc))
         (cc-str     (plist-get opts :cc-str))
         (bcc-list   (plist-get opts :bcc))
         (subject    (or (plist-get opts :subject) ""))
         (body       (plist-get opts :body))
         (quote-body (plist-get opts :quote-body))
         (lines      nil))
    ;; Headers
    (push (concat "To: "      (if to-list  (string-join to-list  ", ") "")) lines)
    (push (concat "Cc: "      (cond (cc-list (string-join cc-list ", "))
                                    (cc-str  cc-str)
                                    (t       "")))
          lines)
    (push (concat "Bcc: "     (if bcc-list (string-join bcc-list ", ") "")) lines)
    (push (concat "Subject: " subject) lines)
    ;; Separator
    (push (make-string 72 ?─) lines)
    ;; Body
    (if body
        (dolist (line (split-string body "\n"))
          (push line lines))
      (push "" lines))
    ;; Quoted reply body prefixed with "> "
    (when quote-body
      (push "" lines)
      (dolist (line (split-string quote-body "\n"))
        (push (concat "> " line) lines)))
    ;; Signature
    (when (and email-signature (not (string-empty-p email-signature)))
      (push "" lines)
      (push "-- " lines)
      (dolist (line (split-string email-signature "\n"))
        (push line lines)))
    (nreverse lines)))

(defun email--compose-parse-headers ()
  "Parse headers from current buffer.
Returns plist with keys :to :cc :bcc :subject and :sep-line
(the 1-based line number of the ─── separator)."
  (save-excursion
    (goto-char (point-min))
    (let ((result      (list :to nil :cc nil :bcc nil :subject "" :sep-line nil))
          (current-key nil)
          (line-num    0))
      (while (not (eobp))
        (cl-incf line-num)
        (let ((line (buffer-substring-no-properties
                     (line-beginning-position) (line-end-position))))
          (cond
           ;; Separator line terminates headers
           ((string-match "^─" line)
            (plist-put result :sep-line line-num)
            (goto-char (point-max)))
           ;; Standard "Key: value" header
           ((string-match "^\\([A-Za-z]+\\):\\s-*\\(.*\\)" line)
            (let ((key (downcase (match-string 1 line)))
                  (val (match-string 2 line)))
              (setq current-key key)
              (cond
               ((string= key "to")      (plist-put result :to      (email--parse-addresses val)))
               ((string= key "cc")      (plist-put result :cc      (email--parse-addresses val)))
               ((string= key "bcc")     (plist-put result :bcc     (email--parse-addresses val)))
               ((string= key "subject") (plist-put result :subject val)))))
           ;; Indented continuation line
           ((and current-key (string-match "^\\s-+" line))
            (let ((val (string-trim line)))
              (cond
               ((string= current-key "to")
                (plist-put result :to (append (plist-get result :to) (email--parse-addresses val))))
               ((string= current-key "cc")
                (plist-put result :cc (append (plist-get result :cc) (email--parse-addresses val))))
               ((string= current-key "bcc")
                (plist-put result :bcc (append (plist-get result :bcc) (email--parse-addresses val))))
               ((string= current-key "subject")
                (plist-put result :subject (concat (plist-get result :subject) " " val))))))
           ;; Anything else before a separator → treat as end of headers
           (t
            (unless (plist-get result :sep-line)
              (plist-put result :sep-line line-num))
            (goto-char (point-max)))))
        (forward-line 1))
      ;; No separator found: body starts after last parsed line
      (unless (plist-get result :sep-line)
        (plist-put result :sep-line (1+ line-num)))
      result)))

(defun email--compose-handle-write ()
  "Handle :w in compose buffer: parse and send the email.
Registered on `write-contents-functions'; returns t to prevent file write."
  (let* ((headers (email--compose-parse-headers))
         (to      (plist-get headers :to))
         (sep     (plist-get headers :sep-line))
         (buf     (current-buffer)))
    (if (null to)
        (message "email-emacs: no recipients (To: is empty)")
      (when (string-empty-p (or (plist-get headers :subject) ""))
        (message "email-emacs: warning: no subject"))
      ;; Extract body: everything after the separator line
      (let* ((body (save-excursion
                     (goto-char (point-min))
                     (forward-line sep)
                     (buffer-substring-no-properties (point) (point-max))))
             (do-send
             (lambda ()
               (message "email-emacs: sending...")
               (email--backend-send
                (list :to          to
                      :cc          (plist-get headers :cc)
                      :bcc         (plist-get headers :bcc)
                      :subject     (plist-get headers :subject)
                      :body        body
                      :in-reply-to email-compose--in-reply-to)
                (lambda (ok msg-str)
                  (if ok
                      (progn
                        (message "email-emacs: sent!")
                        (when (buffer-live-p buf)
                          (with-current-buffer buf
                            (set-buffer-modified-p nil))
                          (kill-buffer buf)))
                    (message "email-emacs: send failed: %s" msg-str)))))))
        (if email-confirm-send
            (if (y-or-n-p (format "Send to %s?" (string-join to ", ")))
                (funcall do-send)
              (message "email-emacs: send cancelled"))
          (funcall do-send)))))
  t) ;; Non-nil: tell write-contents-functions we handled the save

(defvar email-compose-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'save-buffer)
    (define-key map (kbd "C-c C-k") #'kill-current-buffer)
    map)
  "Keymap for `email-compose-mode'.")

(define-derived-mode email-compose-mode text-mode "Email:Compose"
  "Major mode for composing email messages.
Edit headers and body freely using normal editing commands.
`:w' (or C-c C-c) sends the email.  C-c C-k discards.

\\{email-compose-mode-map}"
  ;; Intercept :w to send instead of writing a file
  (add-hook 'write-contents-functions #'email--compose-handle-write nil t)
  (when (bound-and-true-p evil-mode)
    (evil-local-set-key 'normal (kbd "C-c C-c") #'save-buffer)
    (evil-local-set-key 'insert (kbd "C-c C-c") #'save-buffer)
    (evil-local-set-key 'normal (kbd "C-c C-k") #'kill-current-buffer)))

(defun email--compose-apply-highlights (buf)
  "Apply header and separator faces to compose buffer BUF."
  (with-current-buffer buf
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((line (buffer-substring-no-properties
                     (line-beginning-position) (line-end-position))))
          (cond
           ((string-match "^─" line)
            (with-silent-modifications
              (put-text-property (line-beginning-position) (line-end-position)
                                 'font-lock-face 'email-separator-face)))
           ((string-match "^[A-Za-z]+:" line)
            (with-silent-modifications
              (put-text-property (line-beginning-position) (line-end-position)
                                 'font-lock-face 'email-header-face)))))
        (forward-line 1)))))

(defun email--compose-open (opts)
  "Open a compose buffer.  OPTS is a plist of compose options.
Keys: :to :cc :cc-str :bcc :subject :body :quote-body :in-reply-to."
  (let* ((buf   (generate-new-buffer "*email-compose*"))
         (lines (email--compose-build-template opts)))
    (switch-to-buffer buf)
    (email-compose-mode)
    (setq email-compose--in-reply-to (plist-get opts :in-reply-to))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (string-join lines "\n") "\n"))
    (email--compose-apply-highlights buf)
    ;; Dummy file-name so :w calls save-buffer (not write-file prompt)
    (setq buffer-file-name
          (expand-file-name (format "email-compose--%d" (emacs-pid))
                            temporary-file-directory))
    (set-buffer-modified-p nil)
    ;; Cursor at end of To: line for immediate editing
    (goto-char (point-min))
    (end-of-line)))

;; ============================================================================
;; Folders Buffer
;; ============================================================================

(defvar email--folders-buffer nil
  "The single global folders buffer, or nil when not yet created.")

(defvar-local email-folders--folders nil
  "List of IMAP folder name strings.")

(defvar-local email-folders--loading nil
  "Non-nil while async fetch is in progress.")

(defconst email--folders-header-lines 2
  "Number of fixed header lines at the top of the folders buffer.")

(defun email--folders-render (buf)
  "Render the folders buffer BUF from buffer-local state."
  (with-current-buffer buf
    (let ((inhibit-read-only t))
      (erase-buffer)
      (if email-folders--loading
          (insert "  Loading folders...\n")
        (insert "  Folders\n")
        (insert (make-string 40 ?─) "\n")
        (if (null email-folders--folders)
            (insert "  (no folders)\n")
          (dolist (folder email-folders--folders)
            (insert (format "  %s\n" folder))))
        ;; Faces on header lines
        (save-excursion
          (goto-char (point-min))
          (put-text-property (line-beginning-position) (line-end-position)
                             'font-lock-face 'email-header-face)
          (forward-line 1)
          (put-text-property (line-beginning-position) (line-end-position)
                             'font-lock-face 'email-separator-face)))
      ;; Cursor to first folder
      (goto-char (point-min))
      (forward-line email--folders-header-lines)
      (set-buffer-modified-p nil))))

(defun email--folders-fetch (buf)
  "Async-fetch folder list into BUF."
  (with-current-buffer buf
    (setq email-folders--loading t)
    (email--folders-render buf)
    (email--backend-folders
     (lambda (folders err)
       (when (buffer-live-p buf)
         (with-current-buffer buf
           (setq email-folders--loading nil)
           (if err
               (message "email-emacs: %s" err)
             (setq email-folders--folders folders))
           (email--folders-render buf)))))))

(defun email-folders-open-at-point ()
  "Open the folder under the cursor in an inbox buffer."
  (interactive)
  (let* ((idx    (- (line-number-at-pos) email--folders-header-lines))
         (folder (nth (1- idx) email-folders--folders)))
    (when folder
      (email--inbox-open folder))))

(defun email-folders-refresh ()
  "Refresh the folder list from the server."
  (interactive)
  (email--folders-fetch (current-buffer)))

(defvar email-folders-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'email-folders-open-at-point)
    (define-key map (kbd "gr")  #'email-folders-refresh)
    (define-key map (kbd "q")   #'kill-current-buffer)
    map)
  "Keymap for `email-folders-mode'.")

(define-derived-mode email-folders-mode special-mode "Email:Folders"
  "Major mode for the IMAP folder list.
Press RET to open a folder in an inbox buffer.  `gr' refreshes.

\\{email-folders-mode-map}"
  (when (bound-and-true-p evil-mode)
    (evil-local-set-key 'normal (kbd "RET") #'email-folders-open-at-point)
    (evil-local-set-key 'motion (kbd "RET") #'email-folders-open-at-point)
    (evil-local-set-key 'normal (kbd "g r") #'email-folders-refresh)
    (evil-local-set-key 'normal (kbd "q")   #'kill-current-buffer)
    (evil-local-set-key 'motion (kbd "q")   #'kill-current-buffer)))

(defun email--folders-open ()
  "Open the folder list buffer, reusing it if already open."
  (if (and email--folders-buffer (buffer-live-p email--folders-buffer))
      (progn
        (switch-to-buffer email--folders-buffer)
        (email--folders-fetch email--folders-buffer))
    (let ((buf (generate-new-buffer "*email-folders*")))
      (setq email--folders-buffer buf)
      (switch-to-buffer buf)
      (email-folders-mode)
      (add-hook 'kill-buffer-hook (lambda () (setq email--folders-buffer nil)) nil t)
      (email--folders-fetch buf))))

;; ============================================================================
;; Help Buffer
;; ============================================================================

(defun email--help-open ()
  "Display the email-emacs keybinding and configuration reference."
  (let ((buf (get-buffer-create "*email-help*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "email-emacs — keybinding and configuration reference\n")
        (insert (make-string 60 ?─) "\n\n")
        (insert "Ex Commands (Evil :)\n")
        (insert "  :Email [folder]    Open inbox (default: INBOX)\n")
        (insert "  :EmailCompose      Compose a new email\n")
        (insert "  :EmailFolders      List IMAP folders\n")
        (insert "  :EmailSearch       Search emails by subject\n")
        (insert "  :EmailHelp         Show this help\n\n")
        (insert "Inbox Keybindings\n")
        (insert "  RET        Open email under cursor\n")
        (insert "  DEL        Open folder list\n")
        (insert "  r          Reply to email under cursor\n")
        (insert "  f          Forward email under cursor\n")
        (insert "  c          Compose new email\n")
        (insert "  m          Move email to another folder\n")
        (insert "  s          Star/flag email\n")
        (insert "  gr         Refresh inbox\n")
        (insert "  /          Search emails\n")
        (insert "  dd         Delete line (marks message for deletion)\n")
        (insert "  :w         Commit pending deletions to server\n")
        (insert "  q          Close buffer\n\n")
        (insert "Reader Keybindings\n")
        (insert "  DEL        Back to inbox\n")
        (insert "  r          Reply\n")
        (insert "  R          Reply all\n")
        (insert "  f          Forward\n")
        (insert "  c          Compose new email\n")
        (insert "  q          Close buffer\n\n")
        (insert "Compose Keybindings\n")
        (insert "  :w         Send email\n")
        (insert "  C-c C-c    Send email\n")
        (insert "  C-c C-k    Discard (kill buffer without sending)\n\n")
        (insert "Folder List Keybindings\n")
        (insert "  RET        Open selected folder\n")
        (insert "  gr         Refresh list\n")
        (insert "  q          Close buffer\n\n")
        (insert "Doom Keybindings (SPC m ...)\n")
        (insert "  SPC m m    Open inbox\n")
        (insert "  SPC m c    Compose new email\n")
        (insert "  SPC m f    Open folder list\n")
        (insert "  SPC m s    Search emails\n\n")
        (insert "Configuration Variables\n")
        (insert "  email-cmd              Path to email.c binary (default: \"email.c\")\n")
        (insert "  email-config-file      Path to email.yaml (default: nil = auto)\n")
        (insert "  email-from             Your email address (for reply-all filtering)\n")
        (insert "  email-signature        Signature text appended in compose\n")
        (insert "  email-default-folder   Default inbox folder (default: \"INBOX\")\n")
        (insert "  email-inbox-limit      Max messages per folder (default: 50)\n")
        (insert "  email-auto-mark-read   Mark messages as read on open (default: nil)\n")
        (insert "  email-confirm-delete   Prompt before deleting (default: t)\n")
        (insert "  email-confirm-send     Prompt before sending (default: t)\n")
        (insert "  email-converters       MIME type → shell command alist\n"))
      (goto-char (point-min))
      (read-only-mode 1)
      (when (bound-and-true-p evil-mode)
        (evil-local-set-key 'normal (kbd "q") #'kill-current-buffer)
        (evil-local-set-key 'motion (kbd "q") #'kill-current-buffer)))
    (switch-to-buffer buf)))

;; ============================================================================
;; Public API — interactive entry points
;; ============================================================================

;;;###autoload
(defun email-open (&optional folder)
  "Open the email inbox for FOLDER (default: `email-default-folder').
With prefix arg, prompts for folder name.
Also accessible as `:Email [folder]' in Evil Ex mode."
  (interactive (list (when current-prefix-arg (read-string "Folder: "))))
  (email--inbox-open (or folder email-default-folder)))

;;;###autoload
(defun email-compose ()
  "Open a blank compose buffer.
Also accessible as `:EmailCompose' in Evil Ex mode."
  (interactive)
  (email--compose-open nil))

;;;###autoload
(defun email-folders ()
  "Open the IMAP folder list.
Also accessible as `:EmailFolders' in Evil Ex mode."
  (interactive)
  (email--folders-open))

;;;###autoload
(defun email-search (&optional query)
  "Search emails in `email-default-folder' by QUERY (searches subject).
Prompts interactively when QUERY is nil.
Also accessible as `:EmailSearch [query]' in Evil Ex mode."
  (interactive (list (read-string "Search: ")))
  (when (and query (not (string-empty-p query)))
    (let ((buf (generate-new-buffer (format "*email-inbox: search: %s*" query))))
      (switch-to-buffer buf)
      (email-inbox-mode)
      (setq email-inbox--folder  email-default-folder
            email-inbox--loading t)
      ;; Dummy file name so :w doesn't prompt
      (setq buffer-file-name
            (expand-file-name (format "email-inbox--search--%d" (emacs-pid))
                              temporary-file-directory))
      (set-buffer-modified-p nil)
      (email--inbox-render buf)
      (email--backend-search email-default-folder (list :subject query)
        (lambda (messages err)
          (when (buffer-live-p buf)
            (with-current-buffer buf
              (setq email-inbox--loading nil)
              (if err
                  (message "email-emacs: search failed: %s" err)
                (setq email-inbox--messages (or messages '()))
                (email--inbox-render buf)
                (message "email-emacs: %d result(s)"
                         (length (or messages '())))))))))))

;;;###autoload
(defun email-help ()
  "Show the email-emacs keybinding and configuration reference.
Also accessible as `:EmailHelp' in Evil Ex mode."
  (interactive)
  (email--help-open))

;; ============================================================================
;; Evil Ex Commands  (:Email, :EmailCompose, etc.)
;; ============================================================================

(with-eval-after-load 'evil
  (evil-ex-define-cmd "Email"        #'email-open)
  (evil-ex-define-cmd "EmailCompose" #'email-compose)
  (evil-ex-define-cmd "EmailFolders" #'email-folders)
  (evil-ex-define-cmd "EmailSearch"  #'email-search)
  (evil-ex-define-cmd "EmailHelp"    #'email-help))

;; ============================================================================
;; Doom Emacs Keybindings  (SPC m ...)
;; ============================================================================

(when (fboundp 'map!)
  (map! :leader
        :desc "Email inbox"   "m m" #'email-open
        :desc "Email compose" "m c" #'email-compose
        :desc "Email folders" "m f" #'email-folders
        :desc "Email search"  "m s" #'email-search))

(provide 'email-emacs)
;;; email-emacs.el ends here
