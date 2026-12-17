;;; omo-client.el --- Oh My OpenAgent conversations in Emacs -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.14.6
;; Package-Requires: ((emacs "28.1"))
;; Keywords: tools
;; URL: https://github.com/gbastkowski/mcp-emacs

;;; Commentary:

;; A conversation backend for OmO Native (Oh My OpenAgent).  OmO runs on
;; the Senpi engine, whose shared daemon speaks newline-delimited JSON
;; over a Unix socket.  Each conversation buffer holds its own
;; authenticated connection and one attachment to a retained session, so
;; closing the buffer detaches from the session without stopping it or
;; the daemon.
;;
;; Protocol reference: packages/coding-agent/docs/rpc.md in
;; https://github.com/code-yeongyu/senpi.

;;; Code:

(require 'agent-backend)
(require 'agent-prompt)
(require 'agent-question)
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

(defgroup omo-client nil
  "Conversations with Oh My OpenAgent (OmO Native)."
  :group 'tools
  :prefix "omo-client-")

(defcustom omo-client-executable "omo"
  "OmO launcher used to locate and start the shared daemon."
  :type 'string
  :group 'omo-client)

(defcustom omo-client-agent-directory nil
  "OmO agent directory holding the daemon socket and its keys.
Nil asks `omo config agent-dir --json'."
  :type '(choice (const :tag "Ask the omo launcher" nil) directory)
  :group 'omo-client)

(defcustom omo-client-start-daemon t
  "Whether to run `omo daemon run' when no daemon answers."
  :type 'boolean
  :group 'omo-client)

(defcustom omo-client-request-timeout 30
  "Seconds to wait for the daemon to answer a blocking request."
  :type 'integer
  :group 'omo-client)

(defcustom omo-client-tool-result-lines 8
  "Lines of each tool result shown in the conversation."
  :type 'integer
  :group 'omo-client)

(defface omo-client-prompt-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for a prompt heading."
  :group 'omo-client)

(defface omo-client-tool-face
  '((t :inherit font-lock-function-name-face))
  "Face for a tool call's name."
  :group 'omo-client)

(defface omo-client-error-face
  '((t :inherit error))
  "Face for a reported failure."
  :group 'omo-client)

;;;; The backend

(defclass omo-client-backend (agent-backend)
  ((process :initform nil :documentation "The socket connection, or nil.")
   (agent-dir :initarg :agent-dir :initform nil
              :documentation "Agent directory whose daemon this backend talks to.")
   (connection-id :initform nil :documentation "Connection id the daemon assigned.")
   (durable-id :initform nil :documentation "The session's durable id.")
   (session-path :initform nil :documentation "The session file.")
   (cwd :initarg :cwd :initform nil :documentation "The folder the session works in.")
   (stdout :initform "" :documentation "Unparsed tail of the socket stream.")
   (next-id :initform 0 :documentation "Counter for request ids.")
   (callbacks :initform nil
              :documentation "Alist of request id to (CALLBACK . ON-ERROR).")
   (messages :initform nil :documentation "Conversation messages, oldest first.")
   (tools :initform (make-hash-table :test 'equal)
          :documentation "Tool executions by tool call id.")
   (queued :initform nil :documentation "Inputs waiting for the running turn.")
   (dialogs :initform nil :documentation "Open dialog ids raised in Emacs.")
   (turn-state :initform 'finished :documentation "Observed turn state.")
   (turn-started :initform nil :documentation "Start time of the running turn."))
  "A conversation with one OmO session over the shared daemon.")

(defun omo-client--instance ()
  "Return this buffer's OmO backend, or nil."
  (and (boundp 'agent-backend--instance)
       (cl-typep agent-backend--instance 'omo-client-backend)
       agent-backend--instance))

(defun omo-client--publish (backend event)
  "Publish EVENT for BACKEND's conversation buffer, if it has one."
  (when (buffer-live-p (oref backend buffer))
    (agent-backend--publish (oref backend buffer) event)))

;;;; Locating the daemon

(defun omo-client--agent-dir ()
  "Return the OmO agent directory."
  (file-name-as-directory
   (or omo-client-agent-directory
       (with-temp-buffer
         (unless (zerop (call-process omo-client-executable nil '(t nil) nil
                                      "config" "agent-dir" "--json"))
           (user-error "omo: could not find the agent directory; set `omo-client-agent-directory'"))
         (goto-char (point-min))
         (let ((dir (alist-get 'dir (json-parse-buffer :object-type 'alist))))
           (unless (stringp dir)
             (user-error "omo: `omo config agent-dir' did not name a directory"))
           dir)))))

(defun omo-client--socket (agent-dir)
  "Return the shared daemon socket below AGENT-DIR."
  (expand-file-name "rpc/rpc.sock" agent-dir))

(defun omo-client--start-daemon ()
  "Start the shared daemon through the launcher, or signal why it failed."
  (message "omo: starting the daemon…")
  (with-temp-buffer
    (unless (zerop (call-process omo-client-executable nil '(t nil) nil
                                 "daemon" "run" "--json"))
      (user-error "omo: `omo daemon run' failed: %s" (string-trim (buffer-string))))))

;;;; Authentication

(defun omo-client--random-hex ()
  "Return 32 random bytes from the system's random source, as hex."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally "/dev/urandom" nil 0 32)
    (unless (= (buffer-size) 32)
      (error "omo: could not read random bytes"))
    (mapconcat (lambda (byte) (format "%02x" byte)) (buffer-string) "")))

(defun omo-client--hex-bytes (hex)
  "Return the unibyte string encoded by lowercase HEX."
  (apply #'unibyte-string
         (cl-loop for i from 0 below (length hex) by 2
                  collect (string-to-number (substring hex i (+ i 2)) 16))))

(defun omo-client--hmac-sha256 (key message)
  "Return the lowercase hex HMAC-SHA256 of MESSAGE under unibyte KEY."
  (let* ((key (if (> (length key) 64) (secure-hash 'sha256 key nil nil t) key))
         (key (concat key (make-string (- 64 (length key)) 0)))
         (message (encode-coding-string message 'utf-8 t))
         (pad (lambda (byte) (apply #'unibyte-string
                                    (mapcar (lambda (k) (logxor k byte)) key)))))
    (secure-hash 'sha256
                 (concat (funcall pad #x5c)
                         (secure-hash 'sha256 (concat (funcall pad #x36) message)
                                      nil nil t)))))

(defun omo-client--private-p (file mode)
  "Return non-nil if FILE belongs to this user, is no symlink and has MODE."
  (let ((attributes (file-attributes file 'integer)))
    (and attributes
         (not (file-symlink-p file))
         (= (file-attribute-user-id attributes) (user-uid))
         (equal (file-attribute-modes attributes) mode))))

(defun omo-client--launch-key (agent-dir launch-id)
  "Return the key the daemon published for LAUNCH-ID below AGENT-DIR.
Refuse a key record that other users could read or replace."
  (unless (string-match-p "\\`[A-Za-z0-9-]+\\'" launch-id)
    (error "omo: unexpected launch id"))
  (let* ((keys (expand-file-name "rpc/keys" agent-dir))
         (file (expand-file-name launch-id keys)))
    (unless (and (omo-client--private-p keys "drwx------")
                 (omo-client--private-p file "-rw-------"))
      (error "omo: the daemon key record is missing or not private (%s)" file))
    (let* ((record (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'alist)))
           (key (alist-get 'key record)))
      (unless (and (eql (alist-get 'version record) 1)
                   (equal (alist-get 'launch_id record) launch-id)
                   (stringp key) (string-match-p "\\`[0-9a-f]\\{64\\}\\'" key))
        (error "omo: unexpected daemon key record"))
      (omo-client--hex-bytes key))))

(defun omo-client--server-proof (key launch-id client-nonce server-nonce)
  "Return the proof the daemon must present for KEY and the nonces.
LAUNCH-ID, CLIENT-NONCE and SERVER-NONCE are the handshake values."
  (omo-client--hmac-sha256
   key (string-join (list "senpi-rpc-server" launch-id client-nonce server-nonce) "\n")))

(defun omo-client--client-proof (key launch-id client-nonce server-nonce)
  "Return this client's proof for KEY and the handshake values.
LAUNCH-ID, CLIENT-NONCE and SERVER-NONCE are the handshake values."
  (omo-client--hmac-sha256
   key (string-join (list "senpi-rpc-client" launch-id server-nonce client-nonce) "\n")))

;;;; Wire protocol

(defun omo-client--send (backend record)
  "Write RECORD as one JSON line to BACKEND's connection."
  (let ((process (oref backend process)))
    (unless (process-live-p process)
      (user-error "omo: not connected; reopen the conversation"))
    (process-send-string process (concat (json-encode record) "\n"))))

(defun omo-client--request (backend type &optional params callback on-error)
  "Send a TYPE request with PARAMS (an alist) to BACKEND.
CALLBACK receives the response data, ON-ERROR the failed response.
Without ON-ERROR a failure is reported in the echo area."
  (let ((id (format "emacs-%d" (cl-incf (oref backend next-id)))))
    (oset backend callbacks
          (cons (cons id (cons callback on-error)) (oref backend callbacks)))
    (omo-client--send
     backend
     `((id . ,id) (type . ,type)
       ,@(when (and (oref backend session-id)
                    (not (member type '("get_protocol_info" "authenticate"
                                        "list_sessions" "open_session"))))
           `((sessionId . ,(oref backend session-id))))
       ,@params))
    id))

(defun omo-client--request-sync (backend type &optional params)
  "Send TYPE with PARAMS to BACKEND and return the response data.
Signal a `user-error' carrying the daemon's error."
  (let (done result failure)
    (omo-client--request backend type params
                         (lambda (data) (setq done t result data))
                         (lambda (response) (setq done t failure response)))
    (let ((deadline (+ (float-time) omo-client-request-timeout)))
      (while (and (not done) (process-live-p (oref backend process))
                  (< (float-time) deadline))
        (accept-process-output (oref backend process) 0.1)))
    (cond
     (failure (user-error "omo: %s failed: %s" type
                          (or (alist-get 'error failure) "unknown error")))
     ((not done) (user-error "omo: %s timed out" type))
     (t result))))

(defun omo-client--filter (backend process chunk)
  "Split CHUNK from PROCESS into JSON records for BACKEND."
  (when (eq process (oref backend process))
    (let ((pending (concat (oref backend stdout) chunk))
          (start 0)
          newline)
      (while (setq newline (string-search "\n" pending start))
        (let ((line (string-remove-suffix "\r" (substring pending start newline))))
          (setq start (1+ newline))
          (unless (string-blank-p line)
            (when-let* ((record (ignore-errors
                                  (json-parse-string line
                                                     :object-type 'alist
                                                     :array-type 'list
                                                     :null-object nil
                                                     :false-object nil))))
              (condition-case err
                  (omo-client--handle backend record)
                (error (message "omo: %s" (error-message-string err))))))))
      (oset backend stdout (substring pending start)))))

(defun omo-client--sentinel (backend process _event)
  "Report the end of PROCESS for BACKEND's conversation."
  (when (and (not (process-live-p process)) (eq process (oref backend process)))
    (oset backend process nil)
    (omo-client--set-turn backend 'finished)
    (omo-client--publish backend (list :kind 'error :text "OmO disconnected"))
    (agent-backend-render backend)))

(defun omo-client--connect (backend)
  "Open and authenticate BACKEND's connection to the shared daemon."
  (let* ((agent-dir (or (oref backend agent-dir) (omo-client--agent-dir)))
         (socket (omo-client--socket agent-dir)))
    (oset backend agent-dir agent-dir)
    (unless (file-exists-p socket)
      (if omo-client-start-daemon
          (omo-client--start-daemon)
        (user-error "omo: no daemon socket at %s" socket)))
    (oset backend stdout "")
    (oset backend process
          (make-network-process
           :name "omo" :family 'local :service socket
           :coding 'utf-8-unix :noquery t
           :filter (lambda (process chunk) (omo-client--filter backend process chunk))
           :sentinel (lambda (process event) (omo-client--sentinel backend process event))))
    (let* ((client-nonce (omo-client--random-hex))
           (info (omo-client--request-sync
                  backend "get_protocol_info"
                  `((auth . ((client_nonce . ,client-nonce))))))
           (auth (alist-get 'auth info)))
      (unless (member "multi_session" (alist-get 'capabilities info))
        (user-error "omo: the daemon does not offer shared sessions"))
      (oset backend connection-id (alist-get 'connectionId info))
      (when auth
        (let* ((launch-id (alist-get 'launch_id auth))
               (server-nonce (alist-get 'server_nonce auth))
               (key (omo-client--launch-key agent-dir launch-id)))
          (unless (equal (alist-get 'server_proof auth)
                         (omo-client--server-proof key launch-id client-nonce server-nonce))
            (delete-process (oref backend process))
            (user-error "omo: the daemon could not prove its identity"))
          (omo-client--request-sync
           backend "authenticate"
           `((client_proof . ,(omo-client--client-proof
                               key launch-id client-nonce server-nonce)))))))
    backend))

;;;; Conversation model

(defun omo-client--set-turn (backend state)
  "Record BACKEND's turn STATE."
  (oset backend turn-state state)
  (oset backend turn-started (and (eq state 'working)
                                  (or (oref backend turn-started) (float-time)))))

(defun omo-client--set-block (message index block)
  "Return MESSAGE with content block INDEX replaced by BLOCK."
  (let ((content (copy-sequence (if (listp (alist-get 'content message))
                                    (alist-get 'content message)
                                  nil))))
    (while (<= (length content) index)
      (setq content (append content (list nil))))
    (setf (nth index content) block)
    (cons (cons 'content content) (assq-delete-all 'content (copy-sequence message)))))

(defun omo-client--update-last (backend fn)
  "Replace BACKEND's last assistant message with (FN MESSAGE)."
  (let ((messages (oref backend messages)))
    (when-let* ((last (car (last messages)))
                ((equal (alist-get 'role last) "assistant")))
      (oset backend messages
            (append (butlast messages) (list (funcall fn last)))))))

(defun omo-client--stream (backend event)
  "Apply streaming EVENT to BACKEND's last assistant message."
  (let* ((type (alist-get 'type event))
         (index (alist-get 'contentIndex event))
         (delta (or (alist-get 'delta event) "")))
    (when (integerp index)
      (omo-client--update-last
       backend
       (lambda (message)
         (let ((block (nth index (and (listp (alist-get 'content message))
                                      (alist-get 'content message)))))
           (pcase type
             ((or "text_start" "text_delta")
              (omo-client--set-block
               message index `((type . "text")
                               (text . ,(concat (alist-get 'text block) delta)))))
             ("text_end"
              (omo-client--set-block
               message index `((type . "text")
                               (text . ,(or (alist-get 'content event)
                                            (alist-get 'text block))))))
             ((or "thinking_start" "thinking_delta")
              (omo-client--set-block
               message index `((type . "thinking")
                               (thinking . ,(concat (alist-get 'thinking block) delta)))))
             ("toolcall_start"
              (omo-client--set-block
               message index `((type . "toolCall") (id . ,(alist-get 'id event))
                               (name . ,(alist-get 'toolName event)))))
             ("toolcall_end"
              (omo-client--set-block message index (alist-get 'toolCall event)))
             (_ message)))))
      (when (equal type "text_delta")
        (omo-client--publish backend (list :kind 'text :text delta))))))

(defun omo-client--message-end (backend message)
  "Replace the streamed copy of MESSAGE in BACKEND, or append it."
  (let ((messages (oref backend messages)))
    (oset backend messages
          (if (equal (alist-get 'role (car (last messages))) (alist-get 'role message))
              (append (butlast messages) (list message))
            (append messages (list message))))))

(defun omo-client--handle (backend record)
  "Apply RECORD from the daemon to BACKEND."
  (let ((type (alist-get 'type record))
        (session (alist-get 'sessionId record)))
    (cond
     ((equal type "response")
      (when-let* ((entry (assoc (alist-get 'id record) (oref backend callbacks))))
        (oset backend callbacks (delq entry (oref backend callbacks)))
        (if (eq (alist-get 'success record) t)
            (when (cadr entry) (funcall (cadr entry) (alist-get 'data record)))
          (if (cddr entry)
              (funcall (cddr entry) record)
            (omo-client--publish backend (list :kind 'error :text (alist-get 'error record)))
            (message "omo: %s" (alist-get 'error record))))))
     ((or (null (oref backend session-id))
          (and session (not (equal session (oref backend session-id)))))
      nil)
     (t
      (pcase type
        ("agent_start"
         (omo-client--set-turn backend 'working)
         (omo-client--publish backend (list :kind 'working)))
        ("agent_idle"
         (omo-client--set-turn backend 'idle)
         (omo-client--publish backend (list :kind 'finished :subtype "idle")))
        ("message_start"
         (oset backend messages (append (oref backend messages)
                                        (list (alist-get 'message record)))))
        ("message_update"
         (omo-client--stream backend (alist-get 'assistantMessageEvent record)))
        ("message_end"
         (omo-client--message-end backend (alist-get 'message record)))
        ((or "tool_execution_start" "tool_execution_update" "tool_execution_end")
         (let* ((id (alist-get 'toolCallId record))
                (tool (gethash id (oref backend tools))))
           (puthash id
                    `((name . ,(alist-get 'toolName record))
                      (args . ,(or (alist-get 'args record) (alist-get 'args tool)))
                      (result . ,(or (alist-get 'result record)
                                     (alist-get 'partialResult record)
                                     (alist-get 'result tool)))
                      (status . ,(cond ((not (equal type "tool_execution_end")) "running")
                                       ((alist-get 'isError record) "error")
                                       (t "completed"))))
                    (oref backend tools))
           (pcase type
             ("tool_execution_start"
              (omo-client--publish
               backend (list :kind 'tool-use :name (alist-get 'toolName record)
                             :id id :input (alist-get 'args record))))
             ("tool_execution_end"
              (omo-client--publish
               backend (list :kind 'tool-result :name (alist-get 'toolName record) :id id
                             :status (if (alist-get 'isError record) 'failed 'done)
                             :text (omo-client--result-text (alist-get 'result record))))))))
        ("queue_update"
         (oset backend queued (append (alist-get 'steering record)
                                      (alist-get 'followUp record))))
        ("extension_ui_request" (omo-client--dialog backend record))
        ((or "session_closed" "session_released" "session_parked")
         (omo-client--set-turn backend 'finished)
         (omo-client--disconnect backend)
         (omo-client--publish backend (list :kind 'state-changed)))
        (_ nil))
      (when (member type '("agent_start" "agent_idle" "message_start" "message_update"
                           "message_end" "tool_execution_start" "tool_execution_update"
                           "tool_execution_end" "queue_update" "session_closed"
                           "session_released" "session_parked"))
        (agent-backend-render backend))))))

;;;; Dialogs

(defun omo-client--ui-id (backend id)
  "Return the Emacs dialog id for BACKEND's request ID."
  (format "omo:%s:%s" (oref backend session-id) id))

(defun omo-client--answer (backend id answer)
  "Send ANSWER (an alist) to BACKEND's dialog ID."
  (oset backend dialogs (delete id (oref backend dialogs)))
  (when (process-live-p (oref backend process))
    (omo-client--request backend "extension_ui_response"
                         `((uiRequestId . ,id) ,@answer)
                         nil
                         (lambda (response)
                           (message "omo: answer not accepted: %s"
                                    (alist-get 'error response))))))

(defun omo-client--dialog (backend request)
  "Raise the dialog REQUEST from BACKEND's session in Emacs."
  (let* ((id (alist-get 'id request))
         (method (alist-get 'method request))
         (title (or (alist-get 'title request) "OmO asks"))
         (window (get-buffer-window (oref backend buffer) t)))
    (pcase method
      ("notify" (message "omo: %s" (alist-get 'message request)))
      ((or "select" "confirm" "input" "editor")
       (unless (member id (oref backend dialogs))
         (push id (oref backend dialogs))
         (omo-client--publish backend
                                 (list :kind (if (alist-get 'permissionRequest request)
                                                 'permission-request
                                               'question-request)))
         (agent-question-request
          (omo-client--ui-id backend id)
          (string-join (delq nil (list title (alist-get 'message request)
                                       (alist-get 'prefill request))) "\n\n")
          (pcase method
            ("select" (alist-get 'options request))
            ("confirm" '("Yes" "No")))
          :window window
          :resolve
          (lambda (answer)
            (when (member id (oref backend dialogs))
              (omo-client--answer
               backend id
               (if (equal method "confirm")
                   `((confirmed . ,(if (equal answer "Yes") t :json-false)))
                 `((value . ,answer)))))))))
      (_ nil))))

;;;; Rendering

(defun omo-client--text (content)
  "Return the text blocks of message CONTENT."
  (if (stringp content)
      content
    (mapconcat (lambda (block)
                 (if (equal (alist-get 'type block) "text") (alist-get 'text block) ""))
               content "")))

(defun omo-client--result-text (result)
  "Return the text of tool RESULT."
  (string-trim-right (omo-client--text (alist-get 'content result))))

(defun omo-client--summary (args)
  "Return ARGS as a one-line preview."
  (when args
    (let ((text (replace-regexp-in-string "[ \t\n\r]+" " " (json-encode args))))
      (if (> (length text) 120) (concat (substring text 0 119) "…") text))))

(defun omo-client--status (backend messages index)
  "Return the status of the user message at INDEX among MESSAGES."
  (let* ((rest (nthcdr (1+ index) messages))
         (turn (seq-take-while (lambda (m) (not (equal (alist-get 'role m) "user"))) rest))
         (last-reply (car (last (seq-filter (lambda (m) (equal (alist-get 'role m) "assistant"))
                                            turn))))
         (latest (= (length turn) (length rest))))
    (cond
     ((and latest (eq (oref backend turn-state) 'working)) "running")
     ((equal (alist-get 'stopReason last-reply) "error") "failed")
     ((equal (alist-get 'stopReason last-reply) "aborted") "cancelled")
     (last-reply "done"))))

(defun omo-client--render-tool (backend call results)
  "Return the Org entry for tool CALL with RESULTS from history.
BACKEND supplies live tool executions."
  (let* ((id (alist-get 'id call))
         (live (gethash id (oref backend tools)))
         (stored (gethash id results))
         (result (or (alist-get 'result live) stored))
         (status (or (alist-get 'status live)
                     (and stored (if (alist-get 'isError stored) "error" "completed"))
                     "pending"))
         (lines (and result (split-string (omo-client--result-text result) "\n")))
         (shown (seq-take lines omo-client-tool-result-lines)))
    (concat "*** " (propertize (format "[tool: %s]" (alist-get 'name call))
                               'face 'omo-client-tool-face)
            " " status "\n"
            (when-let* ((summary (omo-client--summary (alist-get 'arguments call))))
              (concat "    " summary "\n"))
            (mapconcat (lambda (line) (concat "    → " line "\n")) shown "")
            (when (> (length lines) (length shown))
              (format "    … %d more lines\n" (- (length lines) (length shown)))))))

(defun omo-client--render ()
  "Render this buffer's OmO conversation as an Org outline."
  (when-let* ((backend (omo-client--instance)))
    (let* ((messages (oref backend messages))
           (results (make-hash-table :test 'equal))
           (at-end (eobp))
           (line (line-number-at-pos))
           (column (current-column))
           (views (mapcar (lambda (window)
                            (list window (= (window-point window) (point-max))
                                  (line-number-at-pos (window-start window))))
                          (get-buffer-window-list (current-buffer) nil t)))
           (open-groups (agent-backend--open-tool-groups))
           (inhibit-read-only t)
           section)
      (dolist (message messages)
        (when (equal (alist-get 'role message) "toolResult")
          (puthash (alist-get 'toolCallId message) message results)))
      (erase-buffer)
      (cl-loop
       for message in messages
       for index from 0
       do (pcase (alist-get 'role message)
            ("user"
             (let ((status (omo-client--status backend messages index)))
               (insert (propertize
                        (concat "\n* >>> "
                                (agent-backend-org-heading
                                 (omo-client--text (alist-get 'content message))))
                        'face 'omo-client-prompt-face)
                       (if status (format " :%s:" status) "") "\n")
               (setq section nil)))
            ("assistant"
             (dolist (block (and (listp (alist-get 'content message))
                                 (alist-get 'content message)))
               (pcase (alist-get 'type block)
                 ("toolCall"
                  (unless (eq section 'tools)
                    (agent-backend--insert-tool-group (alist-get 'id block))
                    (setq section 'tools))
                  (insert (omo-client--render-tool backend block results)))
                 ((and (or "text" "thinking") kind)
                  (let ((text (alist-get (if (equal kind "text") 'text 'thinking) block)))
                    (unless (string-blank-p (or text ""))
                      (unless (eq section 'response)
                        (insert "** Response\n")
                        (setq section 'response))
                      (insert (if (equal kind "text")
                                  (agent-backend-org-prose text)
                                (propertize (concat "  · " (agent-backend-org-prose text))
                                            'face 'shadow))
                              "\n"))))))
             (when-let* ((failure (alist-get 'errorMessage message)))
               (unless (eq section 'response)
                 (insert "** Response\n")
                 (setq section 'response))
               (insert (propertize (concat "  !! " failure) 'face 'omo-client-error-face) "\n")))))
      (dolist (text (oref backend queued))
        (insert (propertize (concat "\n* >>> " (agent-backend-org-heading text))
                            'face 'omo-client-prompt-face)
                " :queued:\n"))
      (agent-backend--fold-tool-groups open-groups)
      (goto-char (point-min))
      (if at-end
          (goto-char (point-max))
        (forward-line (1- line))
        (move-to-column column))
      (dolist (view views)
        (when (window-live-p (car view))
          (if (cadr view)
              (set-window-point (car view) (point-max))
            (set-window-start (car view)
                              (save-excursion (goto-char (point-min))
                                              (forward-line (1- (nth 2 view)))
                                              (point))
                              t)))))))

;;;; agent-backend methods

(cl-defmethod agent-backend-connect ((backend omo-client-backend))
  "Connect BACKEND to the shared daemon."
  (omo-client--connect backend))

(defun omo-client--disconnect (backend)
  "Drop BACKEND's connection without closing its session."
  (when-let* ((process (oref backend process)))
    (oset backend process nil)
    (when (process-live-p process)
      (delete-process process))))

(cl-defmethod agent-backend-quit ((backend omo-client-backend))
  "Detach BACKEND from its session; the session and the daemon keep running."
  (when (process-live-p (oref backend process))
    (ignore-errors
      (omo-client--request backend "release_attachment" nil #'ignore #'ignore)))
  (omo-client--disconnect backend)
  (dolist (id (oref backend dialogs))
    (when-let* ((entry (agent-question--take (omo-client--ui-id backend id))))
      (agent-question--close (plist-get entry :buffer))))
  (oset backend dialogs nil)
  (omo-client--set-turn backend 'finished)
  (omo-client--publish backend (list :kind 'state-changed)))

(defun omo-client--prompt (backend text behavior)
  "Send TEXT to BACKEND, using BEHAVIOR while a turn is running."
  (let ((text (string-trim text)))
    (when (string-empty-p text)
      (user-error "Empty prompt"))
    (omo-client--request
     backend "prompt"
     `((message . ,text)
       ,@(when (eq (oref backend turn-state) 'working)
           `((streamingBehavior . ,behavior)))))
    (omo-client--publish backend (list :kind 'prompt :text text))))

(cl-defmethod agent-backend-send ((backend omo-client-backend) prompt)
  "Send PROMPT, queuing it after the running turn."
  (omo-client--prompt backend prompt "followUp"))

(cl-defmethod agent-backend-add-note ((backend omo-client-backend) text)
  "Steer the running turn with TEXT, or send it when idle."
  (omo-client--prompt backend text "steer"))

(cl-defmethod agent-backend-interrupt ((backend omo-client-backend))
  "Stop BACKEND's running turn; `agent_idle' reports when it has stopped."
  (omo-client--request backend "abort"))

(cl-defmethod agent-backend-turn-state ((backend omo-client-backend))
  "Return BACKEND's observed turn state."
  (oref backend turn-state))

(cl-defmethod agent-backend-turn-elapsed ((backend omo-client-backend))
  "Return seconds since BACKEND's turn started, while working."
  (when (and (eq (oref backend turn-state) 'working) (oref backend turn-started))
    (max 0 (- (float-time) (oref backend turn-started)))))

(cl-defmethod agent-backend-render ((backend omo-client-backend))
  "Re-render BACKEND's conversation buffer."
  (when (buffer-live-p (oref backend buffer))
    (with-current-buffer (oref backend buffer)
      (omo-client--render))))

(cl-defmethod agent-backend-project-root ((backend omo-client-backend))
  "Return the folder BACKEND's session works in."
  (and (oref backend cwd) (file-name-as-directory (oref backend cwd))))

(cl-defmethod agent-backend-seed-history ((backend omo-client-backend))
  "Load BACKEND's stored conversation."
  (oset backend messages
        (alist-get 'messages (omo-client--request-sync backend "get_messages"))))

(cl-defmethod agent-backend-list-sessions ((backend omo-client-backend))
  "Return the sessions BACKEND's daemon holds."
  (alist-get 'sessions (omo-client--request-sync backend "list_sessions")))

(cl-defmethod agent-backend-resume ((_backend omo-client-backend) _session)
  "Pick a session to reopen in a new conversation buffer."
  (call-interactively #'omo-client-resume))

;;;; Sessions

(defun omo-client--project-dir ()
  "Return the folder new sessions should work in."
  (directory-file-name (expand-file-name (agent-backend--current-project-root))))

(defun omo-client--open (open-params title)
  "Open a session with OPEN-PARAMS and show it in a buffer named after TITLE."
  (let* ((buffer (generate-new-buffer (format "*omo:%s*" title)))
         (backend (make-instance 'omo-client-backend :buffer buffer)))
    (condition-case err
        (with-current-buffer buffer
          (omo-client-mode)
          (setq-local agent-backend--instance backend)
          (omo-client--connect backend)
          (let* ((data (omo-client--request-sync
                        backend "open_session"
                        `((retain_on_disconnect . t) ,@open-params)))
                 (state (alist-get 'state data)))
            (oset backend session-id (alist-get 'sessionId data))
            (oset backend durable-id (alist-get 'durableSessionId data))
            (oset backend session-path (alist-get 'sessionFile state))
            (oset backend cwd (or (alist-get 'cwd open-params)
                                  (file-name-directory (or (alist-get 'sessionPath open-params)
                                                           default-directory))))
            (when (oref backend cwd)
              (setq default-directory (file-name-as-directory (oref backend cwd))))
            (omo-client--request-sync backend "set_client_info"
                                      '((width . 80) (capabilities . [])))
            (agent-backend-seed-history backend)
            (omo-client--set-turn backend (if (eq (alist-get 'isStreaming state) t)
                                              'working 'idle))
            (dolist (dialog (alist-get 'pendingDialogs state))
              (omo-client--dialog backend dialog))
            (agent-backend-render backend)
            (omo-client--publish
             backend (list :kind (if (alist-get 'sessionPath open-params) 'resumed 'started)
                          :session (oref backend durable-id)))))
      (error
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (agent-backend-quit backend))
         (kill-buffer buffer))
       (signal (car err) (cdr err))))
    (pop-to-buffer buffer)
    buffer))

;;;###autoload
(defun omo-client-open ()
  "Start an OmO session in this project and compose its first prompt."
  (interactive)
  (let* ((source (current-buffer))
         (dir (omo-client--project-dir))
         (buffer (omo-client--open `((cwd . ,dir)) (file-name-nondirectory dir))))
    (agent-prompt-read
     (lambda (text)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (agent-backend-input agent-backend--instance text))))
     nil (buffer-name buffer) (get-buffer-window buffer) source)))

;;;###autoload
(defun omo-client-resume ()
  "Reopen a session the OmO daemon holds, without stopping other clients."
  (interactive)
  (let* ((probe (make-instance 'omo-client-backend))
         (sessions (unwind-protect
                       (progn (omo-client--connect probe)
                              (agent-backend-list-sessions probe))
                     (omo-client--disconnect probe)))
         (choices (mapcar (lambda (session)
                            (cons (format "%s  %s  %s"
                                          (or (alist-get 'name session)
                                              (alist-get 'durableSessionId session))
                                          (alist-get 'activity session)
                                          (abbreviate-file-name (or (alist-get 'cwd session) "")))
                                  session))
                          (seq-filter (lambda (s) (equal (alist-get 'kind s) "interactive"))
                                      sessions))))
    (unless choices
      (user-error "omo: the daemon holds no sessions; start one with `omo-client-open'"))
    (let ((session (cdr (assoc (completing-read "Resume OmO session: " choices nil t)
                               choices))))
      (omo-client--open `((sessionPath . ,(alist-get 'sessionPath session))
                          (cwd . ,(alist-get 'cwd session)))
                        (or (alist-get 'name session)
                            (file-name-nondirectory
                             (directory-file-name (or (alist-get 'cwd session) ""))))))))

(defun omo-client--conversation ()
  "Return the OmO conversation for this project, most recently used first."
  (or (and (omo-client--instance) (current-buffer))
      (let ((dir (file-name-as-directory (omo-client--project-dir))))
        (seq-find (lambda (buffer)
                    (with-current-buffer buffer
                      (and (omo-client--instance)
                           (process-live-p (oref (omo-client--instance) process))
                           (equal (agent-backend-project-root (omo-client--instance)) dir))))
                  (buffer-list)))))

;;;###autoload
(defun omo-client-compose (&optional steer)
  "Compose a prompt for this project's OmO conversation.
An active region seeds the draft.  With prefix argument STEER, steer the
running turn instead of queuing after it."
  (interactive "P")
  (let ((source (current-buffer))
        (buffer (omo-client--conversation)))
    (unless buffer
      (user-error "omo: no conversation in this project; start one with `omo-client-open'"))
    (agent-prompt-read
     (lambda (text)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if steer
               (agent-backend-add-note agent-backend--instance text)
             (agent-backend-input agent-backend--instance text)))))
     nil (buffer-name buffer)
     (or (get-buffer-window buffer t) (progn (pop-to-buffer buffer) (selected-window)))
     source)))

(defun omo-client-interrupt ()
  "Stop the running turn of this conversation."
  (interactive)
  (unless (omo-client--instance)
    (user-error "Not in an OmO conversation"))
  (agent-backend-interrupt (omo-client--instance)))

(defun omo-client--kill-buffer ()
  "Detach from the session when its buffer is killed."
  (when-let* ((backend (omo-client--instance)))
    (agent-backend-quit backend)))

;;;; Major mode

(defvar omo-client-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'omo-client-compose)
    (define-key map (kbd "C-c C-k") #'omo-client-interrupt)
    map)
  "Keymap for `omo-client-mode'.")

(define-derived-mode omo-client-mode agent-backend-mode "omo"
  "Major mode for an OmO conversation.
\\{omo-client-mode-map}"
  (add-hook 'kill-buffer-hook #'omo-client--kill-buffer nil t))

(provide 'omo-client)
;;; omo-client.el ends here
