;;; omo-client-test.el --- OmO backend tests -*- lexical-binding: t; -*-

(add-to-list 'load-path (expand-file-name "elisp"))
(add-to-list 'load-path (expand-file-name "test"))
(require 'test-helper)
(require 'omo-client)

(defmacro omo-test--with-conversation (&rest body)
  "Run BODY in an OmO conversation whose outgoing records go to `sent'."
  (declare (indent 0))
  `(with-temp-buffer
     (omo-client-mode)
     (let* ((backend (make-instance 'omo-client-backend :buffer (current-buffer)))
            (sent nil)
            (events nil)
            (agent-backend-event-functions
             (list (lambda (_buffer event) (push event events)))))
       (setq-local agent-backend--instance backend)
       (oset backend session-id "rpc-1")
       (oset backend turn-state 'idle)
       (oset backend process (make-pipe-process :name "omo-test" :noquery t))
       (unwind-protect
           (cl-letf (((symbol-function 'omo-client--send)
                      (lambda (_backend record) (push record sent))))
             ,@body)
         (when (oref backend process) (delete-process (oref backend process)))))))

(defun omo-test--emit (backend type &rest fields)
  "Deliver a TYPE record with FIELDS to BACKEND's session."
  (omo-client--handle backend `((type . ,type) (sessionId . "rpc-1")
                                ,@(cl-loop for (key value) on fields by #'cddr
                                           collect (cons key value)))))

(describe "daemon authentication"
  (it "computes HMAC-SHA256 like the reference implementation"
    (check (omo-client--hmac-sha256 "Jefe" "what do ya want for nothing?")
           "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"))
  (it "orders the server and client proofs differently"
    (let ((key (omo-client--hex-bytes (make-string 64 ?a))))
      (check (omo-client--server-proof key "launch" "client" "server")
             (omo-client--hmac-sha256 key "senpi-rpc-server\nlaunch\nclient\nserver"))
      (check (omo-client--client-proof key "launch" "client" "server")
             (omo-client--hmac-sha256 key "senpi-rpc-client\nlaunch\nserver\nclient"))))
  (it "generates fresh 32-byte nonces"
    (let ((nonce (omo-client--random-hex)))
      (check-that (string-match-p "\\`[0-9a-f]\\{64\\}\\'" nonce))
      (check (equal nonce (omo-client--random-hex)) nil)))
  (it "refuses a key record other users can read"
    (let* ((dir (file-name-as-directory (make-temp-file "omo-keys-" t)))
           (keys (expand-file-name "rpc/keys" dir))
           (file (expand-file-name "launch-1" keys)))
      (unwind-protect
          (progn
            (make-directory keys t)
            (set-file-modes keys #o700)
            (write-region (json-encode `((version . 1) (launch_id . "launch-1")
                                         (key . ,(make-string 64 ?b))))
                          nil file nil 'silent)
            (set-file-modes file #o644)
            (check-that (condition-case nil
                            (progn (omo-client--launch-key dir "launch-1") nil)
                          (error t)))
            (set-file-modes file #o600)
            (check (omo-client--launch-key dir "launch-1")
                   (omo-client--hex-bytes (make-string 64 ?b))))
        (delete-directory dir t)))))

(describe "streaming a turn"
  (omo-test--with-conversation
    (it "renders the prompt, folded tools and a visible response"
      (omo-test--emit backend "agent_start")
      (omo-test--emit backend "message_start"
                      'message '((role . "user") (content . "List the files")))
      (omo-test--emit backend "message_end"
                      'message '((role . "user") (content . "List the files")))
      (omo-test--emit backend "message_start"
                      'message '((role . "assistant") (content)))
      (omo-test--emit backend "message_update"
                      'assistantMessageEvent '((type . "toolcall_start") (contentIndex . 0)
                                               (id . "call-1") (toolName . "bash")))
      (omo-test--emit backend "tool_execution_start"
                      'toolCallId "call-1" 'toolName "bash" 'args '((command . "ls")))
      (omo-test--emit backend "tool_execution_end"
                      'toolCallId "call-1" 'toolName "bash"
                      'result '((content . (((type . "text") (text . "a.txt\nb.txt"))))))
      (omo-test--emit backend "message_update"
                      'assistantMessageEvent '((type . "text_delta") (contentIndex . 1)
                                               (delta . "Two files.")))
      (check-that (string-match-p "^\\* List the files :running:$" (buffer-string)))
      (check-that (string-match-p "^\\*\\* Tools\n\\*\\*\\* \\[tool: bash\\] completed"
                                  (buffer-string)))
      (check-that (string-match-p "→ b.txt" (buffer-string)))
      (goto-char (point-min))
      (search-forward "[tool: bash]")
      (check-that (invisible-p (point)))
      (search-forward "** Response\nTwo files.")
      (check (invisible-p (1- (point))) nil)
      (check (plist-get (seq-find (lambda (e) (eq (plist-get e :kind) 'tool-result)) events)
                        :text)
             "a.txt\nb.txt"))
    (it "settles the prompt when the agent is idle"
      (omo-test--emit backend "message_end"
                      'message '((role . "assistant") (stopReason . "stop")
                                 (content . (((type . "text") (text . "Two files."))))))
      (omo-test--emit backend "agent_idle")
      (check (agent-backend-turn-state backend) 'idle)
      (check-that (string-match-p "List the files :done:" (buffer-string))))
    (it "ignores records for other sessions"
      (omo-client--handle backend '((type . "agent_start") (sessionId . "rpc-2")))
      (check (agent-backend-turn-state backend) 'idle))
    (it "renders a blank-line prompt as a headline with its paragraph below"
      (oset backend messages '(((role . "user") (content . "Split main.rs\n\nKeep the CLI."))))
      (omo-client--render)
      (check-that (string-match-p "^\\* Split main\\.rs\nKeep the CLI\\.$" (buffer-string))))
    (it "keeps one Tools and one Response section across several model steps"
      (oset backend messages
            '(((role . "user") (content . "Move tests"))
              ((role . "assistant")
               (content . (((type . "toolCall") (id . "c1") (name . "read"))
                           ((type . "thinking") (thinking . " "))
                           ((type . "text") (text . "Checked.")))))
              ((role . "assistant")
               (content . (((type . "toolCall") (id . "c2") (name . "patch"))
                           ((type . "text") (text . "Moved the tests.")))))))
      (omo-client--render)
      (check (how-many "^\\*\\* Tools$" (point-min) (point-max)) 1)
      (check (how-many "^\\*\\* Response$" (point-min) (point-max)) 1)
      (check-that (string-match-p "\\*\\* Response\nChecked.\nMoved the tests."
                                  (buffer-string))))))

(describe "sending input"
  (omo-test--with-conversation
    (it "sends a plain prompt when idle"
      (agent-backend-input backend "first")
      (check (alist-get 'type (car sent)) "prompt")
      (check (alist-get 'sessionId (car sent)) "rpc-1")
      (check (assq 'streamingBehavior (car sent)) nil))
    (it "queues input after the running turn and shows it as queued"
      (omo-test--emit backend "agent_start")
      (agent-backend-input backend "second")
      (check (alist-get 'streamingBehavior (car sent)) "followUp")
      (omo-test--emit backend "queue_update" 'steering nil 'followUp '("second"))
      (check-that (string-match-p "^\\* second :queued:$" (buffer-string))))
    (it "steers a running turn when asked to"
      (agent-backend-add-note backend "use the other file")
      (check (alist-get 'streamingBehavior (car sent)) "steer"))
    (it "reports a refused request instead of failing silently"
      (let ((id (alist-get 'id (car sent))))
        (omo-client--handle backend `((type . "response") (id . ,id) (success . nil)
                                      (error . "No API key")))
        (check (plist-get (car events) :text) "No API key")))
    (it "aborts the turn and marks the failed prompt"
      (agent-backend-interrupt backend)
      (check (alist-get 'type (car sent)) "abort")
      (omo-test--emit backend "message_start" 'message '((role . "user") (content . "x")))
      (omo-test--emit backend "message_end"
                      'message '((role . "assistant") (stopReason . "aborted") (content)))
      (omo-test--emit backend "agent_idle")
      (check-that (string-match-p "x :cancelled:" (buffer-string))))))

(describe "dialogs"
  (omo-test--with-conversation
    (let (raised)
      (cl-letf (((symbol-function 'agent-question-request)
                 (lambda (id question options &rest plist)
                   (setq raised (list id question options (plist-get plist :resolve))))))
        (it "answers a permission prompt with the chosen option"
          (omo-test--emit backend "extension_ui_request"
                          'id "ui-1" 'method "select" 'title "Permission required: bash"
                          'options '("Allow once" "Deny")
                          'permissionRequest '((permission . "bash")))
          (check (nth 2 raised) '("Allow once" "Deny"))
          (check (plist-get (car events) :kind) 'permission-request)
          (funcall (nth 3 raised) "Allow once")
          (check (alist-get 'type (car sent)) "extension_ui_response")
          (check (alist-get 'uiRequestId (car sent)) "ui-1")
          (check (alist-get 'value (car sent)) "Allow once"))
        (it "answers a confirmation as a boolean"
          (omo-test--emit backend "extension_ui_request"
                          'id "ui-2" 'method "confirm" 'title "Continue?")
          (funcall (nth 3 raised) "No")
          (check (alist-get 'confirmed (car sent)) :json-false))
        (it "does not answer a dialog twice"
          (let ((before (length sent)))
            (funcall (nth 3 raised) "Yes")
            (check (length sent) before)))))))

(describe "detaching"
  (omo-test--with-conversation
    (it "releases its attachment instead of closing the session"
      (let ((process (oref backend process)))
        (agent-backend-quit backend)
        (check (alist-get 'type (car sent)) "release_attachment")
        (check (seq-find (lambda (r) (equal (alist-get 'type r) "close_session")) sent) nil)
        (check (process-live-p process) nil)))))

(test-helper-summary)
;;; omo-client-test.el ends here
