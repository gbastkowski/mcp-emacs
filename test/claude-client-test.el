;;; claude-client-test.el --- Tests for the terminal-free runner -*- lexical-binding: t; -*-

;; Batch tests for `claude-client.el'.  No CLI is spawned: the stream filter
;; is fed captured stream-json lines directly, which is also how the real
;; subprocess reaches it.  The sample lines below are trimmed from actual
;; `claude --print --output-format stream-json' output.

(add-to-list 'load-path (expand-file-name "elisp"))
(add-to-list 'load-path (expand-file-name "test"))
(require 'test-helper)
(require 'cl-lib)
(require 'json)
(require 'claude-client)
(require 'mcp-emacs-run-resume)

(defun claude-test--buffer ()
  "Return a fresh conversation buffer in `claude-client-mode'."
  (let ((buf (generate-new-buffer " *claude-test*")))
    (with-current-buffer buf (claude-client-mode))
    buf))

(defun claude-test--feed (buffer &rest lines)
  "Feed LINES to BUFFER's stream filter as if the CLI had written them."
  (dolist (line lines)
    (claude-client--filter buffer nil line)))

(defun claude-test--kinds (buffer)
  "Return the ordered list of event kinds recorded in BUFFER."
  (with-current-buffer buffer
    (mapcar (lambda (e) (plist-get e :kind)) claude-client--events)))

(defun claude-test--text (buffer)
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun claude-test--dead-process (&optional command)
  "Return a real process that has already exited.
COMMAND defaults to `true', so the exit status is 0; pass `false' for a
non-zero one.  A real process rather than a stub, so `process-live-p'
and `process-exit-status' answer for themselves -- the former is the
branch `claude-client--sentinel' turns on, and the latter is what it
records."
  (let ((proc (start-process "claude-test-dead" nil (or command "true"))))
    (while (process-live-p proc)
      (accept-process-output proc 0.05))
    proc))

;; Captured stream-json lines (one complete JSON object per line).
(defconst claude-test--init
  "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"abc-123\",\"model\":\"claude-opus-5\"}")
(defconst claude-test--text-msg
  "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"I'll write the file.\"}]}}")
(defconst claude-test--tool-use
  "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"mcp__emacs__apply_diff\",\"input\":{\"path\":\"/tmp/x\"}}]}}")
(defconst claude-test--tool-result
  "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"Status: applied\\nnew\\n\"}]}}")
(defconst claude-test--result
  "{\"type\":\"result\",\"subtype\":\"success\",\"permission_denials\":[]}")

;;;; Command construction
;;
;; These flags are the permission model, not cosmetics: the built-in write
;; tools must be off and the MCP config on, or Claude edits files directly
;; and never reaches the ediff gate.

(describe "claude-client--command"
  (let ((cmd (claude-client--command)))
    (it "runs the CLI in non-interactive print mode"
      (check-that (member "--print" cmd)))
    (it "asks for stream-json on stdout"
      (check-that (equal (cadr (member "--output-format" cmd)) "stream-json")))
    (it "asks for stream-json on stdin"
      (check-that (equal (cadr (member "--input-format" cmd)) "stream-json")))
    (it "confines the CLI to the generated MCP config"
      (check-that (member "--strict-mcp-config" cmd)))
    (it "passes the generated MCP config"
      (check-that (member "--mcp-config" cmd)))
    (it "passes the generated settings file"
      (check-that (member "--settings" cmd)))
    (it "disallows Write so edits cannot bypass the ediff gate"
      (check-that (member "Write" cmd)))
    (it "disallows Edit so edits cannot bypass the ediff gate"
      (check-that (member "Edit" cmd)))
    ;; Edit and MultiEdit both: MultiEdit alone can batch writes past the gate.
    (it "disallows MultiEdit, which alone could batch writes past the gate"
      (check-that (member "MultiEdit" cmd)))))

(describe "claude-client--mcp-config-file"
  (let* ((file (claude-client--mcp-config-file))
         (parsed (with-temp-buffer
                   (insert-file-contents file)
                   (json-parse-string (buffer-string)
                                      :object-type 'alist :array-type 'list))))
    (let* ((servers (alist-get 'mcpServers parsed))
           (emacs (alist-get 'emacs servers)))
      (it "declares the emacs server as an HTTP transport"
        (check (alist-get 'type emacs) "http"))
      (it "points at the mcp-emacs /mcp endpoint"
        (check-that (string-suffix-p "/mcp" (alist-get 'url emacs)))))
    (delete-file file)))

(describe "claude-client--settings-file"
  (let* ((file (claude-client--settings-file))
         (parsed (with-temp-buffer
                   (insert-file-contents file)
                   (json-parse-string (buffer-string)
                                      :object-type 'alist :array-type 'list))))
    ;; apply_diff must be allowlisted: proxied MCP tools are denied by default,
    ;; so without this every edit is refused before the human sees an ediff.
    (let ((allow (alist-get 'allow (alist-get 'permissions parsed))))
      (it "allowlists apply_diff, which is denied by default as a proxied MCP tool"
        (check-that (member "mcp__emacs__apply_diff" allow))))
    (delete-file file)))

;;;; Stream framing
;;
;; stream-json is NDJSON: one object per line.  The filter must tolerate a
;; chunk boundary landing mid-line, since the pipe splits wherever it likes.

(describe "claude-client--filter framing"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf (concat claude-test--init "\n"))
          (it "dispatches a single complete line"
            (check (claude-test--kinds buf) '(started))))
      (kill-buffer buf)))

  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (let* ((whole (concat claude-test--init "\n"))
               (cut (/ (length whole) 2)))
          (claude-test--feed buf (substring whole 0 cut))
          (it "holds a line split across chunks until its newline arrives"
            (check (claude-test--kinds buf) nil))
          (claude-test--feed buf (substring whole cut))
          (it "dispatches the split line once the newline arrives"
            (check (claude-test--kinds buf) '(started))))
      (kill-buffer buf)))

  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed
           buf (concat claude-test--init "\n" claude-test--text-msg "\n"))
          (it "dispatches every object arriving in one chunk"
            (check (claude-test--kinds buf) '(started text))))
      (kill-buffer buf)))

  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf "not json at all\n"
                             (concat claude-test--init "\n"))
          (it "skips a garbage line rather than aborting the stream"
            (check (claude-test--kinds buf) '(started))))
      (kill-buffer buf))))

;;;; Event mapping

(describe "system init events"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf (concat claude-test--init "\n"))
          (with-current-buffer buf
            (it "records the session id for later resumes"
              (check claude-client--session-id "abc-123"))
            (let ((e (car claude-client--events)))
              (it "maps init to a started event"
                (check (plist-get e :kind) 'started))
              (it "carries the model the CLI announced"
                (check (plist-get e :model) "claude-opus-5")))))
      (kill-buffer buf))))

(describe "assistant text events"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf (concat claude-test--text-msg "\n"))
          (with-current-buffer buf
            (let ((e (car claude-client--events)))
              (it "maps an assistant text block to a text event"
                (check (plist-get e :kind) 'text))
              (it "carries the model's prose verbatim"
                (check (plist-get e :text) "I'll write the file.")))))
      (kill-buffer buf))))

(describe "assistant tool_use events"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf (concat claude-test--tool-use "\n"))
          (with-current-buffer buf
            (let ((e (car claude-client--events)))
              (it "maps a tool_use block to a tool-use event"
                (check (plist-get e :kind) 'tool-use))
              (it "carries the name of the tool being called"
                (check (plist-get e :name) "mcp__emacs__apply_diff")))))
      (kill-buffer buf))))

;; tool_result content is a plain string in practice; the list form is also
;; accepted, so both shapes must land as text.
(describe "tool_result events"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf (concat claude-test--tool-result "\n"))
          (with-current-buffer buf
            (let ((e (car claude-client--events)))
              (it "maps a tool_result block to a tool-result event"
                (check (plist-get e :kind) 'tool-result))
              (it "carries string content as the event text"
                (check (plist-get e :text) "Status: applied\nnew\n")))))
      (kill-buffer buf)))

  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed
           buf (concat "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":[{\"type\":\"text\",\"text\":\"from list\"}]}]}}" "\n"))
          (with-current-buffer buf
            (it "accepts the list content shape as well as a plain string"
              (check (plist-get (car claude-client--events) :text) "from list"))))
      (kill-buffer buf))))

(describe "result events"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf (concat claude-test--result "\n"))
          (with-current-buffer buf
            (let ((e (car claude-client--events)))
              (it "maps result to a finished event"
                (check (plist-get e :kind) 'finished))
              (it "carries the subtype saying how the turn ended"
                (check (plist-get e :subtype) "success")))))
      (kill-buffer buf))))

(describe "events the runner has no mapping for"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf "{\"type\":\"rate_limit_event\"}\n")
          (it "ignores an unknown top-level type instead of logging a stray event"
            (check (claude-test--kinds buf) nil)))
      (kill-buffer buf)))

  ;; Empty assistant text blocks produce no event (the CLI emits these while
  ;; streaming partial messages).
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed
           buf "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"   \"}]}}\n")
          (it "logs nothing for the blank text blocks the CLI emits while streaming"
            (check (claude-test--kinds buf) nil)))
      (kill-buffer buf))))

;;;; Event ordering and the subscriber hook

(describe "the event log"
  ;; The log is append-only and in arrival order -- this is what issue #39
  ;; subscribes to, so ordering is a contract, not an implementation detail.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf
                             (concat claude-test--init "\n")
                             (concat claude-test--text-msg "\n")
                             (concat claude-test--tool-use "\n")
                             (concat claude-test--tool-result "\n")
                             (concat claude-test--result "\n"))
          (it "keeps events in arrival order, which subscribers rely on"
            (check (claude-test--kinds buf)
                   '(started text tool-use tool-result finished))))
      (kill-buffer buf))))

;; Every event is announced to `claude-client-event-functions' with its
;; buffer -- the seam that lets #39 attach an Org transcript subscriber
;; without touching the renderer.
(describe "claude-client-event-functions"
  (let* ((buf (claude-test--buffer))
         (seen nil)
         (claude-client-event-functions
          (list (lambda (b e) (push (cons b (plist-get e :kind)) seen)))))
    (unwind-protect
        (progn
          (claude-test--feed buf
                             (concat claude-test--init "\n")
                             (concat claude-test--result "\n"))
          (it "is called once per event"
            (check (length seen) 2))
          (it "tells the subscriber which conversation the event came from"
            (check (car (car seen)) buf))
          (it "announces events in the order they arrived"
            (check (mapcar #'cdr (reverse seen)) '(started finished))))
      (kill-buffer buf))))

;;;; The process dying

;; A turn cut short by the process dying must say so in the log.  The
;; render model is the event list, so clearing `--turn-active' alone left
;; the transcript ending on whatever the model was mid-way through --
;; typically a `tool-use' with no result, indistinguishable from a turn
;; still running.  Observed in a real session (issue #62).
(describe "claude-client--sentinel on a turn cut short"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf
                             (concat claude-test--init "\n")
                             (concat claude-test--tool-use "\n"))
          (with-current-buffer buf (setq claude-client--turn-active t))
          (claude-client--sentinel buf (claude-test--dead-process "false")
                                   "exited abnormally with code 1\n")
          (it "appends a died event so the transcript does not end mid-tool-call"
            (check (claude-test--kinds buf) '(started tool-use died)))
          (it "renders a banner saying the turn died"
            (check-that (string-match-p "died mid-turn" (claude-test--text buf))))
          ;; The cause is recorded, not guessed: the sentinel's own account of
          ;; how the process ended, plus a status code to branch on.  Without
          ;; these the banner asserts a death it cannot evidence (issue #62).
          (let ((e (car (last (with-current-buffer buf claude-client--events)))))
            (it "records the sentinel's own account of how the process ended"
              (check (plist-get e :reason) "exited abnormally with code 1"))
            (it "records the exit status so callers can branch on it"
              (check (plist-get e :status) 1)))
          (it "names the cause in the banner rather than asserting a bare death"
            (check-that (string-match-p "died mid-turn: exited abnormally with code 1"
                                        (claude-test--text buf))))
          (with-current-buffer buf
            (it "forgets the dead process"
              (check claude-client--process nil))
            ;; Left set, the buffer could never start another turn.
            (it "clears the in-flight flag so another turn can start"
              (check claude-client--turn-active nil))))
      (kill-buffer buf))))

;; A process exiting between turns is the normal way a conversation ends
;; (`claude --print' lingers on stdin, so this is the human quitting).
;; Nothing was cut short, so nothing is reported.
(describe "claude-client--sentinel on a clean exit"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf
                             (concat claude-test--init "\n")
                             (concat claude-test--result "\n"))
          (claude-client--sentinel buf (claude-test--dead-process) nil)
          (it "reports nothing when the process exits between turns"
            (check (claude-test--kinds buf) '(started finished))))
      (kill-buffer buf))))

;; The sentinel outliving its buffer must not signal -- it fires from a
;; process filter, where an error is swallowed and leaves the log wedged.
(describe "claude-client--sentinel outliving its buffer"
  (let ((buf (claude-test--buffer)))
    (kill-buffer buf)
    (it "returns rather than signalling, since an error here wedges the log"
      (check (progn (claude-client--sentinel buf (claude-test--dead-process) nil)
                    'survived)
             'survived))))

;;;; Rendering

(describe "rendering a whole turn"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf
                             (concat claude-test--init "\n")
                             (concat claude-test--text-msg "\n")
                             (concat claude-test--tool-use "\n")
                             (concat claude-test--result "\n"))
          (let ((text (claude-test--text buf)))
            (it "shows the model's prose"
              (check-that (string-match-p "I'll write the file\\." text)))
            (it "shows the tool that was called"
              (check-that (string-match-p "mcp__emacs__apply_diff" text)))
            (it "shows the model name in the opening banner"
              (check-that (string-match-p "claude-opus-5" text)))))
      (kill-buffer buf))))

;; The buffer is read-only for the human but still writable by the renderer.
(describe "claude-client-mode"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (it "derives from `org-mode'"
            (check (derived-mode-p 'org-mode) 'org-mode))
          (it "leaves the conversation read-only for the human"
            (check buffer-read-only t)))
      (kill-buffer buf))))

;;;; Prettified rendering
;;
;; Chrome (what the harness did) is faced; prose (what the model said) is
;; fontified as markdown.  Faces go on the `face' property, not
;; `font-lock-face': this buffer runs with `font-lock-mode' off, where
;; `font-lock-face' would be silently ignored.

(defun claude-test--face-at (string index)
  "Return the `face' property of STRING at INDEX."
  (get-text-property index 'face string))

(describe "faces on rendered events"
  (let ((cases '((started . claude-client-banner-face)
                 (finished . claude-client-banner-face)
                 (interrupted . claude-client-banner-face)
                 (prompt . claude-client-prompt-face)
                 (note . claude-client-note-face)
                 (error . claude-client-error-face)
                 ;; `died' is faced as an error rather than a banner: the two
                 ;; deliberate endings are chrome, this one is a failure.
                 (died . claude-client-error-face))))
    (dolist (c cases)
      (let* ((kind (car c))
             (s (claude-client--render-event
                 (list :kind kind :text "x" :model "m" :subtype "success"
                       :session "s")))
             ;; `prompt' opens with a newline that carries no face.
             (i (if (eq kind 'prompt) 1 0)))
        (it (format "faces a %s event on the `face' property" kind)
          (check (claude-test--face-at s i) (cdr c)
                 (format "faces a %s event on the `face' property" kind)))))))

;; The banner reports what the sentinel observed, and no more: with a
;; reason it names the cause, without one it claims only that the turn
;; died.  An empty reason must not render as a dangling colon.
(describe "rendering a died event"
  (let ((s (claude-client--render-event
            '(:kind died :reason "killed by signal 15" :status 15))))
    (it "names the cause when the sentinel supplied a reason"
      (check (substring-no-properties s)
             "── died mid-turn: killed by signal 15 ──")))

  (dolist (event '((:kind died) (:kind died :reason "")))
    (it "claims only that the turn died when there is no reason, without a dangling colon"
      (check (substring-no-properties (claude-client--render-event event))
             "── died mid-turn ──"
             (format "claims only that the turn died for %S, without a dangling colon"
                     event)))))

(describe "rendering a tool-use event"
  (let ((s (claude-client--render-event
            '(:kind tool-use :name "apply_diff" :input ((path . "/tmp/x"))))))
     (it "opens a level-3 org heading"
       (check (substring-no-properties s 0 4) "*** "))
    (it "faces the tool name"
       (check (claude-test--face-at s 4) 'claude-client-tool-face))
    (it "shows the tool's input beside the call"
      (check-that (string-match-p "/tmp/x" (substring-no-properties s))))
    (it "faces the input apart from the name"
      (check (claude-test--face-at s (1- (length s)))
             'claude-client-tool-input-face)))

  ;; A tool's input can be a whole file's contents; only a short summary of
  ;; what was touched belongs beside the call.
  (let ((s (claude-client--render-event
            `(:kind tool-use :name "write"
              :input ((path . ,(concat (make-string 200 ?a) "\nsecond line")))))))
    (it "keeps a multi-line input to a single rendered line"
      (check (length (split-string (substring-no-properties s) "\n")) 1))
    (it "truncates a long input to a short summary"
      (check-that (<= (length (substring-no-properties s)) 100))))

  (let ((s (claude-client--render-event '(:kind tool-use :name "bare"))))
    (it "renders a call with no input as just the tool name"
       (check (substring-no-properties s) "*** [tool: bare]"))))

;; A note not yet delivered is marked, and the marker is faced apart from
;; the note itself.
(describe "rendering a pending note"
  (let ((s (claude-client--render-event '(:kind note :text "n" :pending t))))
    (it "faces the not-yet-delivered marker apart from the note itself"
      (check (claude-test--face-at s (1- (length s)))
             'claude-client-pending-face))))

(describe "rendering a tool-result event"
  ;; Earlier this truncated to the first line, hiding the rest of a tool's
  ;; answer.
  (let ((s (claude-client--render-event
            '(:kind tool-result :text "Status: applied\n412 lines\n"))))
    (it "keeps every line rather than truncating to the first"
      (check (substring-no-properties s) "  → Status: applied\n  → 412 lines"))
    (it "faces the result text"
      (check (claude-test--face-at s 2) 'claude-client-tool-result-face)))

  (let ((s (claude-client--render-event '(:kind tool-result :text "   "))))
    (it "renders nothing for a whitespace-only result"
      (check s nil))))

;;;; Bounded tool results (issue #61)

;; A `git diff' or whole-file `Read' used to dump its entire payload and
;; bury the prose.  Bounded now -- but *not* back to one line, which was
;; tried before and reverted (see `tool-result-keeps-lines' above): the
;; floor is a few lines plus a way to reach the rest.
(describe "bounding a long tool result"
  (let* ((long (mapconcat (lambda (i) (format "line %d" i))
                          (number-sequence 1 20) "\n"))
         (event (list :kind 'tool-result :text long))
         (s (substring-no-properties (claude-client--render-event event 0)))
         (lines (split-string s "\n")))
    ;; Six shown plus the elision row.
    (it "shows six lines plus an elision row"
      (check (length lines) 7))
    (it "keeps the head of the result"
      (check (car lines) "  → line 1"))
    (it "stops at the line limit"
      (check (nth 5 lines) "  → line 6"))
    (it "counts the elided remainder and offers a way to reach it"
      (check (nth 6 lines) "  → … 14 more lines (TAB to expand)"))
    ;; The elision is faced as pending, not as result text: it is chrome
    ;; about the result rather than part of the answer.
    (it "faces the elision as chrome rather than as part of the answer"
      (check (claude-test--face-at (claude-client--render-event event 0)
                                   (- (length s) 3))
             'claude-client-pending-face)))

  ;; Singular, because "1 more lines" reads as a bug.
  (let* ((seven (mapconcat #'number-to-string (number-sequence 1 7) "\n"))
         (s (substring-no-properties
             (claude-client--render-event (list :kind 'tool-result :text seven) 0))))
    (it "says \"1 more line\" rather than \"1 more lines\""
      (check-that (string-match-p "… 1 more line (TAB" s))))

  ;; Under the limit nothing is elided, and no affordance is advertised.
  (let ((s (substring-no-properties
            (claude-client--render-event
             '(:kind tool-result :text "one\ntwo\nthree") 0))))
    (it "advertises no expansion affordance for a result under the limit"
      (check (and (string-match-p "more line" s) t) nil))
    (it "leaves a short result intact"
      (check s "  → one\n  → two\n  → three"))))

;; Expansion is keyed by event index, so the *other* result stays bounded.
(describe "claude-client--expanded-results"
  (let* ((long (mapconcat (lambda (i) (format "l%d" i)) (number-sequence 1 20) "\n"))
         (event (list :kind 'tool-result :text long))
         (claude-client--expanded-results '(3)))
    (it "shows every line of the result whose index is expanded"
      (check (length (split-string
                      (substring-no-properties (claude-client--render-event event 3))
                      "\n"))
             20))
    (it "leaves another result bounded, since expansion is keyed by index"
      (check (length (split-string
                      (substring-no-properties (claude-client--render-event event 4))
                      "\n"))
             7))))

;; nil is the documented escape hatch: show everything.
(describe "claude-client-tool-result-lines"
  (let* ((long (mapconcat (lambda (i) (format "l%d" i)) (number-sequence 1 20) "\n"))
         (claude-client-tool-result-lines nil)
         (s (substring-no-properties
             (claude-client--render-event (list :kind 'tool-result :text long) 0))))
    (it "bounds nothing when set to nil"
      (check (length (split-string s "\n")) 20))))

(describe "empty field labels in a tool result"
  ;; `gh issue view' answers with a dozen empty field labels; they are noise.
  (let ((s (substring-no-properties
            (claude-client--render-event
             '(:kind tool-result
               :text "title: Fix it\nlabels:\nassignees:\nmilestone:\nbody: real")
             0))))
    (it "drops the empty labels `gh issue view' pads its answer with"
      (check s "  → title: Fix it\n  → body: real")))

  ;; The pattern must not eat real content that happens to contain a colon.
  (let ((s (substring-no-properties
            (claude-client--render-event
             '(:kind tool-result :text "Status: applied\nlabels: bug\n  (let ((x 1))") 0))))
    (it "keeps real content that happens to contain a colon"
      (check s "  → Status: applied\n  → labels: bug\n  →   (let ((x 1))")))

  ;; A result that is nothing but empty labels earns no row at all.
  (let ((s (claude-client--render-event
            '(:kind tool-result :text "labels:\nassignees:") 0)))
    (it "renders nothing when the result is nothing but empty labels"
      (check s nil))))

;;;; Toggling a result (issue #61)

;; Round-trip through the real command in a real buffer: the rows carry
;; their event index, TAB expands, TAB again collapses, and the prose
;; after the result survives both.
(describe "claude-client-toggle-tool-result"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--events
                (list '(:kind tool-use :name "Bash")
                      (list :kind 'tool-result
                            :text (mapconcat (lambda (i) (format "l%d" i))
                                             (number-sequence 1 30) "\n"))
                      '(:kind text :text "prose after")))
          (claude-client--render)
          (let ((collapsed (count-lines (point-min) (point-max))))
            ;; Line 3 is the first result row (banner-less: tool-use, then
            ;; six result rows).
            (goto-char (point-min))
            (forward-line 2)
            (it "finds the event index carried by a rendered result row"
              (check (claude-client--result-at-point) 1))
            (claude-client-toggle-tool-result)
            (it "expands the result under point"
              (check (> (count-lines (point-min) (point-max)) collapsed) t))
            (it "shows the last line of the result once expanded"
              (check-that (string-match-p "→ l30" (buffer-string))))
            (goto-char (point-min))
            (forward-line 2)
            (claude-client-toggle-tool-result)
            (it "collapses the result again on a second toggle"
              (check (count-lines (point-min) (point-max)) collapsed))
            (it "leaves the prose after the result untouched by either toggle"
              (check-that (string-match-p "prose after" (buffer-string))))))
      (kill-buffer buf)))

  ;; Point sits at end of line often enough that looking only at
  ;; `char-after' would make TAB fail there.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--events
                (list (list :kind 'tool-result :text "a\nb")))
          (claude-client--render)
          (goto-char (point-min))
          (search-forward ":RESULT:")
          (end-of-line)
          (it "still finds the index with point at end of line"
            (check (claude-client--result-at-point) 0)))
      (kill-buffer buf)))

  ;; Off a result it refuses rather than toggling something arbitrary.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--events '((:kind text :text "just prose")))
          (claude-client--render)
          (goto-char (point-min))
          (it "refuses off a result rather than toggling something arbitrary"
            (check (condition-case nil
                       (progn (claude-client-toggle-tool-result) 'no-error)
                     (user-error 'user-error))
                   'user-error)))
      (kill-buffer buf))))

;; Starting a conversation discards the log, so stale indices must not
;; survive to expand unrelated results in the new one.
(describe "claude-client-start and expansion state"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--expanded-results '(0 1 2))
          (let ((claude-client-executable "definitely-not-a-real-binary"))
            (ignore-errors (claude-client-start "hi")))
          (it "discards stale expansion indices along with the old log"
            (check claude-client--expanded-results nil)))
      (kill-buffer buf))))

;;;; Mentions (issue #56)

;; A mention must *queue*, not deliver.  Both of add-note's paths are
;; wrong for it: mid-turn a note abandons the turn, and with nothing
;; running add-note drains immediately -- which would send the mention as
;; a turn of its own, the opposite of "without submitting".  Found by
;; running the command, not by reading the code.
(describe "agent-backend-mention on the claude backend"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (agent-backend-mention (claude-client-backend :buffer buf)
                                 "@elisp/foo.el:12-40")
          (it "queues the mention instead of delivering it"
            (check claude-client--pending-notes '("@elisp/foo.el:12-40")))
          (it "sends nothing, so a mention is not a turn of its own"
            (check (memq 'notes-delivered (claude-test--kinds buf)) nil))
          (it "records the mention in the log"
            (check (claude-test--kinds buf) '(note)))
          ;; `pending' is the truth: the model has not been handed it.
          (it "marks the logged mention pending, since the model has not seen it"
            (check (plist-get (car claude-client--events) :pending) t)))
      (kill-buffer buf)))

  ;; Queued, so the next prompt carries it -- that is what makes a mention
  ;; reach the model at all.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (agent-backend-mention (claude-client-backend :buffer buf) "@a.el:1")
          (it "rides out on the next prompt, which is how it reaches the model"
            (check (claude-client--prompt-with-notes "what is this?")
                   "what is this?\n\nNotes from the human:\n- @a.el:1")))
      (kill-buffer buf)))

  ;; Mentioning the same lines twice before the model has seen either says
  ;; nothing new, and costs context.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (let ((backend (claude-client-backend :buffer buf)))
            (agent-backend-mention backend "@a.el:1")
            (agent-backend-mention backend "@a.el:1")
            (agent-backend-mention backend "@b.el:2"))
          (it "coalesces a repeated mention, which says nothing new and costs context"
            (check claude-client--pending-notes '("@a.el:1" "@b.el:2"))))
      (kill-buffer buf)))

  ;; A mention mid-turn must not interrupt: pointing at code is not the
  ;; human changing direction, which is what a note is for.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--turn-active t)
          (agent-backend-mention (claude-client-backend :buffer buf) "@a.el:1")
          (it "does not interrupt a running turn, since pointing at code is not a change of direction"
            (check (memq 'interrupted (claude-test--kinds buf)) nil))
          (it "still queues the mention while a turn runs"
            (check claude-client--pending-notes '("@a.el:1"))))
      (kill-buffer buf)))

  ;; Empty or whitespace-only text is not a mention.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (agent-backend-mention (claude-client-backend :buffer buf) "   ")
          (it "queues nothing for whitespace-only text"
            (check claude-client--pending-notes nil))
          (it "logs nothing for whitespace-only text"
            (check (claude-test--kinds buf) nil)))
      (kill-buffer buf))))

;; TAB is bound in the mode map, and re-registered for evil -- motion
;; state claims it as `evil-jump-forward', so without that it is dead.
(describe "the TAB binding"
  (it "dispatches to `claude-client-tab' in the plain-Emacs map"
    (check (lookup-key claude-client-mode-map (kbd "TAB"))
           #'claude-client-tab))
  (it "is re-registered for evil, which would otherwise claim it as a motion"
    (check (cdr (assoc "TAB" claude-client--evil-keys))
           'claude-client-tab)))

;; Prose is org text now (issue #127): emphasis changes spelling, fences
;; become source blocks, and everything else keeps its exact text.
(describe "rendering prose as org"
  (let ((s (claude-client--render-event '(:kind text :text "Use **bold** and `code`."))))
    (it "spells markdown emphasis the org way"
      (check (substring-no-properties s) "Use *bold* and ~code~.")))
  (let ((s (claude-client--render-event '(:kind text :text "```bash\necho hi\n```"))))
    (it "renders a fenced block as an org source block"
      (check (substring-no-properties s) "#+begin_src bash\necho hi\n#+end_src")))
  (let ((s (claude-client--render-event '(:kind text :text "* not a heading"))))
    (it "keeps prose from opening a heading"
      (check (substring-no-properties s) " * not a heading")))

  (let ((s (claude-client--render-event '(:kind text :text ""))))
    (it "renders empty prose as the empty string rather than nothing"
      (check s ""))))

(describe "the org outline"
  (it "the prompt opens a level-1 heading"
    (check (substring-no-properties
            (claude-client--render-event '(:kind prompt :text "do the thing")))
           "\n* do the thing"))
  (it "keeps a multi-line prompt on the heading line"
    (check (substring-no-properties
            (claude-client--render-event '(:kind prompt :text "one\ntwo")))
           "\n* one two"))
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--events
                 (list '(:kind prompt :text "Run a command")
                       '(:kind tool-use :name "Bash")
                       '(:kind tool-result :text "one\ntwo")
                       '(:kind text :text "Final answer")))
          (claude-client--render)
          (it "puts a tool result in a foldable drawer"
            (check-that (with-current-buffer buf
                           (string-match-p "^\\*\\* Tools\n\\*\\*\\* \\[tool: Bash\\]\n:RESULT:\n"
                                           (buffer-string)))))
           (it "folds the tools without folding the response"
             (goto-char (point-min))
             (search-forward "[tool: Bash]")
             (check-that (invisible-p (1- (point))))
             (search-forward "** Response\nFinal answer")
             (check (invisible-p (1- (point))) nil))
           (it "keeps one Tools and one Response section when text interleaves tool calls"
             (setq claude-client--events
                   (list '(:kind prompt :text "Run commands")
                         '(:kind tool-use :name "Bash")
                         '(:kind tool-result :text "one")
                         '(:kind text :text "Checking more.")
                         '(:kind tool-use :name "Read")
                         '(:kind tool-result :text "two")
                         '(:kind text :text "Done.")))
             (claude-client--render)
             (check (how-many "^\\*\\* Tools$" (point-min) (point-max)) 1)
             (check (how-many "^\\*\\* Response$" (point-min) (point-max)) 1)
             (check-that (string-match-p "\\*\\* Response\nChecking more.\nDone."
                                         (buffer-string)))))
      (kill-buffer buf))))

(describe "claude-client--render-event on an unknown kind"
  (it "renders nothing rather than guessing"
    (check (claude-client--render-event '(:kind :no-such-kind)) nil)))

;;;; Human notes (issue #39, `NoteAdded')
;;
;; A note is the second writer to the log.  It must be recorded immediately
;; -- that is the whole point, the human can add a thought at any time --
;; but in this slice it reaches the model only when the turn ends.
;;
;; Whether a turn is running changes the behaviour, so most of these tests
;; have to fake a live process: with none, a note has nothing to wait for
;; and drains at once.

(defmacro claude-test--with-running-turn (&rest body)
  "Run BODY with this buffer marked as having a turn in flight.
Turn state is tracked from the stream, not the process: `claude --print'
stays alive after `result', so process liveness cannot stand in for it."
  `(let ((claude-client--turn-active t))
     ,@body))

(describe "claude-client-add-note during a turn"
  ;; The note lands in the log as soon as it is written, and waits while a
  ;; turn is running.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (claude-test--with-running-turn
           (claude-client-add-note "look at the error handling"))
          (it "records the note as soon as it is written"
            (check (claude-test--kinds buf) '(note)))
          (it "logs the note's text verbatim"
            (check (plist-get (car claude-client--events) :text)
                   "look at the error handling"))
          (it "queues the note to wait while a turn is running"
            (check claude-client--pending-notes '("look at the error handling"))))
      (kill-buffer buf))))

;; Turn state must not be inferred from the process.  `claude --print' stays
;; alive after emitting `result' (it waits on stdin), so a live process is
;; not evidence of a turn in flight -- reading it that way left notes queued
;; forever once a run had finished.
(describe "turn state versus process liveness"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string) (lambda (&rest _) nil)))
            ;; Process "alive", but the turn ended: the note must still drain.
            (setq claude-client--process 'fake
                  claude-client--turn-active nil)
            (claude-client-add-note "after the turn")
            (it "drains a note against a live process whose turn has ended"
              (check claude-client--pending-notes nil))))
      (kill-buffer buf)))

  ;; The stream is what starts and ends a turn.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--turn-active t)
          (claude-test--feed buf (concat claude-test--result "\n"))
          (it "ends the turn when `result' arrives on the stream"
            (check claude-client--turn-active nil)))
      (kill-buffer buf))))

;; With no turn running the note has nothing to wait for, so it is delivered
;; straight away rather than sitting queued for a turn that may never come.
(describe "claude-client-add-note with nothing running"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (claude-client-add-note "idle note")
          (it "drains at once rather than waiting for a turn that may never come"
            (check claude-client--pending-notes nil))
          (it "logs the delivery alongside the note"
            (check (claude-test--kinds buf) '(note notes-delivered))))
      (kill-buffer buf)))

  ;; Empty and whitespace notes are rejected rather than logged as blanks.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (it "rejects a whitespace-only note"
            (check (condition-case _ (progn (claude-client-add-note "   ") nil)
                     (user-error t))
                   t))
          (it "logs no blank event for a rejected note"
            (check (claude-test--kinds buf) nil)))
      (kill-buffer buf))))

(describe "the pending-note queue"
  ;; Notes keep their order and all of them are queued.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (claude-test--with-running-turn
           (claude-client-add-note "first")
           (claude-client-add-note "second"))
          (it "keeps notes in the order they were written"
            (check claude-client--pending-notes '("first" "second"))))
      (kill-buffer buf))))

;; Notes are drained when the turn's `result' arrives -- after the
;; `finished' event, so the log reads in the order things happened.
(describe "draining notes at turn end"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (claude-test--feed buf (concat claude-test--init "\n"))
          (claude-test--with-running-turn
           (claude-client-add-note "mid-turn thought"))
          (it "holds the note while the turn is still in flight"
            (check claude-client--pending-notes '("mid-turn thought")))
          (claude-test--feed buf (concat claude-test--result "\n"))
          (it "empties the queue when the turn's `result' arrives"
            (check claude-client--pending-notes nil))
          (it "logs the delivery after `finished', so the log reads in order"
            (check (claude-test--kinds buf)
                   '(started note finished notes-delivered)))
          (it "records which notes were delivered"
            (check (plist-get (car (last claude-client--events)) :notes)
                   '("mid-turn thought"))))
      (kill-buffer buf)))

  ;; A turn that ends with no notes produces no delivery event.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (progn
          (claude-test--feed buf
                             (concat claude-test--init "\n")
                             (concat claude-test--result "\n"))
          (it "logs no delivery event for a turn that ends with no notes"
            (check (claude-test--kinds buf) '(started finished))))
      (kill-buffer buf))))

;; Notes are announced on the subscriber hook like any other event, so the
;; transcript sees the human's writes on the same channel as the runner's.
(describe "notes on the subscriber hook"
  (let* ((buf (claude-test--buffer))
         (seen nil)
         (claude-client-event-functions
          (list (lambda (_b e) (push (plist-get e :kind) seen)))))
    (unwind-protect
        (with-current-buffer buf
          (claude-test--with-running-turn
           (claude-client-add-note "via hook"))
          (it "announces a note on the same channel as the runner's own events"
            (check seen '(note))))
      (kill-buffer buf))))

;; Notes render, and a note added while a turn is running is marked pending.
(describe "rendering a note in the conversation"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (claude-test--with-running-turn
           (claude-client-add-note "rendered note"))
          (it "shows the note in the conversation buffer"
            (check-that (string-match-p "> rendered note" (claude-test--text buf))))
          ;; `pending' means the model has not seen it, which is every note
          ;; written while a turn runs (issue #69).
          (it "marks a waiting note pending, since the model has not seen it"
            (check (plist-get (car claude-client--events) :pending) t)))
      (kill-buffer buf))))

;; A note outside a conversation buffer is refused rather than silently lost.
(describe "claude-client-add-note outside a conversation"
  (with-temp-buffer
    (it "refuses rather than silently losing the human's words"
      (check (condition-case _ (progn (claude-client-add-note "x") nil)
               (user-error t))
             t))))

;; Starting a run resets the event log, so a note queued beforehand has to be
;; carried into the outgoing prompt or the human's words are silently lost.
;; Stub the subprocess and capture what would be written to its stdin.
(describe "claude-client-start with a note already queued"
  (let ((sent nil))
    (cl-letf (((symbol-function 'make-process) (lambda (&rest _) 'fake-proc))
              ((symbol-function 'process-send-string)
               (lambda (_p s) (setq sent s)))
              ((symbol-function 'pop-to-buffer) #'ignore)
              ;; Keep the real buffer out of the way of an interactive session.
              ((symbol-function 'claude-client--mcp-config-file) (lambda () "/tmp/m.json"))
              ((symbol-function 'claude-client--settings-file) (lambda () "/tmp/s.json"))
              ((symbol-function 'claude-client--system-prompt-file) (lambda () "/tmp/p.txt")))
      (let ((buf (get-buffer-create "*claude-client*")))
        (unwind-protect
            (progn
              (with-current-buffer buf
                (claude-client-mode)
                (setq claude-client--process nil)
                (claude-test--with-running-turn
                 (claude-client-add-note "remember the timeout")))
              (with-current-buffer buf (claude-client-start "do the thing"))
              (let ((text (alist-get
                           'text
                           (aref (alist-get
                                  'content
                                  (alist-get 'message
                                             (json-parse-string
                                              sent :object-type 'alist
                                              :array-type 'array)))
                                 0))))
                (it "carries the queued note into the outgoing prompt, not losing it with the log"
                  (check-that (string-match-p "remember the timeout" text)))
                (it "keeps the human's own prompt alongside the note"
                  (check-that (string-match-p "do the thing" text))))
              (with-current-buffer buf
                (it "empties the queue once the note has gone out"
                  (check claude-client--pending-notes nil))))
          (let ((kill-buffer-query-functions nil)) (kill-buffer buf)))))))

;;;; Multi-turn stdin
;;
;; A follow-up turn reuses the running CLI, so the model keeps its session
;; and context.  Verified against the real CLI: a second turn on the same
;; process returns the same `session_id' and can recall the first turn.

;; `claude-client-send' writes a well-formed user turn and marks the turn
;; active, without respawning.
(describe "claude-client-send"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s)))
                    ;; A respawn here would be the bug: the point is reuse.
                    ((symbol-function 'make-process)
                     (lambda (&rest _) (error "must not spawn"))))
            (setq claude-client--process 'fake claude-client--turn-active nil)
            (claude-client-send "second turn")
            (let ((msg (json-parse-string sent :object-type 'alist
                                          :array-type 'array)))
              (it "writes a user turn on the running CLI's stdin"
                (check (alist-get 'type msg) "user"))
              (it "carries the prompt text in the turn"
                (check (alist-get 'text
                                  (aref (alist-get 'content
                                                   (alist-get 'message msg)) 0))
                       "second turn")))
            (it "marks the turn in flight"
              (check claude-client--turn-active t))
            (it "logs the prompt"
              (check (plist-get (car (last claude-client--events)) :kind) 'prompt))))
      (kill-buffer buf)))

  ;; Sending while a turn is in flight is refused: the CLI reads one turn at a
  ;; time, so a second write would interleave with the one being answered.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t)))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (it "refuses mid-turn, since a second write would interleave"
              (check (condition-case _ (progn (claude-client-send "x") nil)
                       (user-error t))
                     t))))
      (kill-buffer buf)))

  ;; With no live process there is nothing to continue.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--process nil claude-client--turn-active nil)
          (it "refuses without a live process, since there is nothing to continue"
            (check (condition-case _ (progn (claude-client-send "x") nil)
                     (user-error t))
                   t)))
      (kill-buffer buf))))

;; Notes drained at turn end are delivered to the model as the next turn --
;; this is what makes a note change what the model does, not just the log.
(describe "claude-client-deliver-notes"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake)
            (setq-local claude-client-deliver-notes t)
            (claude-test--with-running-turn
             (claude-client-add-note "reconsider the approach"))
            (setq claude-client--turn-active t)
            (claude-test--feed buf (concat claude-test--result "\n"))
            (it "sends the drained note to the model, not just to the log"
              (check-that (and sent (string-match-p "reconsider the approach" sent))))
            (it "begins a new turn to carry the note"
              (check claude-client--turn-active t))))
      (kill-buffer buf)))

  ;; Delivery is opt-out: with it off the note is still recorded, but nothing
  ;; is sent and no new turn begins.
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake)
            (setq-local claude-client-deliver-notes nil)
            (claude-test--with-running-turn
             (claude-client-add-note "quiet note"))
            (setq claude-client--turn-active t)
            (claude-test--feed buf (concat claude-test--result "\n"))
            (it "sends nothing when delivery is switched off"
              (check sent nil))
            (it "begins no new turn when delivery is switched off"
              (check claude-client--turn-active nil))
            (it "still records the note in the log"
              (check-that (memq 'notes-delivered (claude-test--kinds buf))))))
      (kill-buffer buf))))

;; A dead process ends the turn with it; otherwise the buffer would be
;; wedged against ever starting another run.
(describe "claude-client--sentinel on a dead process"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--turn-active t)
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) nil)))
            (claude-client--sentinel buf 'fake "exited"))
          (it "ends the turn with the process, so the buffer is not wedged"
            (check claude-client--turn-active nil))
          (it "forgets the process"
            (check claude-client--process nil)))
      (kill-buffer buf))))

;;;; Resume
;;
;; `--resume' reopens a past session in a NEW process, keeping its id and
;; history.  Verified against the CLI: a resumed session recalls what it was
;; told before the first process exited.  Note `--session-id' is a different
;; flag -- it means "create a new session with this id" and fails if a
;; transcript already exists.

(describe "claude-client--command with a resume id"
  (let ((cmd (claude-client--command "sess-abc")))
    (it "passes --resume"
      (check-that (member "--resume" cmd)))
    (it "passes the session id right after the flag"
      (check (cadr (member "--resume" cmd)) "sess-abc"))
    ;; --session-id would mean "create new with this id" and hard-fail on an
    ;; existing transcript; resuming must not use it.
    (it "does not use --session-id, which would hard-fail on an existing transcript"
      (check (and (member "--session-id" cmd) t) nil)))

  ;; Without an id the flag is absent entirely, so a normal start is unchanged.
  (let ((cmd (claude-client--command)))
    (it "omits --resume entirely without an id, leaving a normal start unchanged"
      (check (and (member "--resume" cmd) t) nil))))

;; Starting with a resume id logs it, so the transcript shows which session
;; was reopened rather than looking like a fresh conversation.
(describe "claude-client-start with a resume id"
  (let ((sent nil))
    (cl-letf (((symbol-function 'make-process) (lambda (&rest _) 'fake-proc))
              ((symbol-function 'process-send-string) (lambda (_p s) (setq sent s)))
              ((symbol-function 'pop-to-buffer) #'ignore)
              ((symbol-function 'claude-client--mcp-config-file) (lambda () "/tmp/m.json"))
              ((symbol-function 'claude-client--settings-file) (lambda () "/tmp/s.json"))
              ((symbol-function 'claude-client--system-prompt-file) (lambda () "/tmp/p.txt")))
      (let ((buf (get-buffer-create "*claude-client*")))
        (unwind-protect
            (progn
              (with-current-buffer buf
                (claude-client-mode)
                (setq claude-client--process nil claude-client--turn-active nil))
              (with-current-buffer buf
                (claude-client-start "carry on" "sess-xyz"))
              (with-current-buffer buf
                (it "logs a resumed event so the transcript is not mistaken for a fresh one"
                  (check (plist-get (car claude-client--events) :kind) 'resumed))
                (it "names the session that was reopened"
                  (check (plist-get (car claude-client--events) :session) "sess-xyz"))
                (it "logs the resume before the prompt"
                  (check (mapcar (lambda (e) (plist-get e :kind)) claude-client--events)
                         '(resumed prompt)))))
          (let ((kill-buffer-query-functions nil)) (kill-buffer buf)))))))

;; A plain start logs no `resumed' event.
(describe "claude-client-start without a resume id"
  (let ((sent nil))
    (cl-letf (((symbol-function 'make-process) (lambda (&rest _) 'fake-proc))
              ((symbol-function 'process-send-string) (lambda (_p s) (setq sent s)))
              ((symbol-function 'pop-to-buffer) #'ignore)
              ((symbol-function 'claude-client--mcp-config-file) (lambda () "/tmp/m.json"))
              ((symbol-function 'claude-client--settings-file) (lambda () "/tmp/s.json"))
              ((symbol-function 'claude-client--system-prompt-file) (lambda () "/tmp/p.txt")))
      (let ((buf (get-buffer-create "*claude-client*")))
        (unwind-protect
            (progn
              (with-current-buffer buf
                (claude-client-mode)
                (setq claude-client--process nil claude-client--turn-active nil))
              (with-current-buffer buf (claude-client-start "fresh"))
              (with-current-buffer buf
                (it "logs no resumed event"
                  (check (memq 'resumed
                               (mapcar (lambda (e) (plist-get e :kind))
                                       claude-client--events))
                         nil))))
          (let ((kill-buffer-query-functions nil)) (kill-buffer buf)))))))

;;;; Window management
;;
;; Placement mirrors the eat runner: an ordinary window in a configurable
;; direction, not a dedicated side window.

(describe "claude-client--display placement"
  (let ((captured nil))
    (cl-letf (((symbol-function 'display-buffer)
               (lambda (_buf &optional action) (setq captured action) nil)))
      (let ((claude-client-window-direction 'right)
            (claude-client-window-width 0.4))
        (claude-client--display (current-buffer))
        (it "reuses an existing window before placing the conversation"
          (check (caar captured) 'display-buffer-reuse-window))
        (it "places the conversation with `display-buffer-in-direction'"
          (check-that (memq 'display-buffer-in-direction (car captured))))
        (it "honours `claude-client-window-direction'"
          (check (alist-get 'direction captured) 'right))
        (it "sizes a horizontal split by width"
          (check (alist-get 'window-width captured) 0.4)))
      ;; Vertical placement sizes by height instead.
      (let ((claude-client-window-direction 'below)
            (claude-client-window-height 0.3))
        (claude-client--display (current-buffer))
        (it "sizes a vertical split by height instead"
          (check (alist-get 'window-height captured) 0.3)))
      ;; nil hands the decision to display-buffer-alist: no action argument at
      ;; all, rather than an in-direction action.
      (let ((claude-client-window-direction nil))
        (setq captured 'untouched)
        (claude-client--display (current-buffer))
        (it "passes no action at all with a nil direction, leaving it to `display-buffer-alist'"
          (check captured nil))))))

;; Focus is not stolen by default.
(describe "claude-client-focus-on-show"
  (let ((selected nil))
    (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) 'win))
              ((symbol-function 'select-window) (lambda (w) (setq selected w))))
      (let ((claude-client-focus-on-show nil))
        (claude-client--display (current-buffer))
        (it "does not steal focus by default"
          (check selected nil)))
      (let ((claude-client-focus-on-show t))
        (claude-client--display (current-buffer))
        (it "selects the conversation window when asked to"
          (check selected 'win))))))

;;;; Re-show after an ediff review (#44)
;;
;; `mcp-emacs--ediff-review' restores the window configuration it captured
;; before the review, and does so BEFORE calling its on-resolve callback
;; (mcp-emacs.el: set-window-configuration then on-resolve).  When the review
;; came from this buffer's own tool call that snapshot predates the
;; conversation window, so by the time the tool result arrives the
;; conversation is already off screen.

(describe "claude-client--reshow-after-review"
  (let ((buf (claude-test--buffer))
        (shown nil))
    (unwind-protect
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
                  ((symbol-function 'claude-client--display)
                   (lambda (b) (setq shown b))))
          (let ((claude-client-restore-window-after-review t))
            (claude-client--reshow-after-review
             buf (list :kind 'tool-result :text "Status: applied"))
            (it "brings the conversation back after a tool result"
              (check shown buf))))
      (kill-buffer buf)))

  ;; Only tool results trigger it; ordinary text must not fight the user's
  ;; window layout on every streamed message.
  (let ((buf (claude-test--buffer))
        (shown nil))
    (unwind-protect
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
                  ((symbol-function 'claude-client--display)
                   (lambda (b) (setq shown b))))
          (let ((claude-client-restore-window-after-review t))
            (claude-client--reshow-after-review buf (list :kind 'text :text "hi"))
            (it "leaves the layout alone on ordinary text, not fighting it every message"
              (check shown nil))))
      (kill-buffer buf)))

  ;; A conversation that is already visible is left alone.
  (let ((buf (claude-test--buffer))
        (shown nil))
    (unwind-protect
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) 'win))
                  ((symbol-function 'claude-client--display)
                   (lambda (b) (setq shown b))))
          (let ((claude-client-restore-window-after-review t))
            (claude-client--reshow-after-review
             buf (list :kind 'tool-result :text "x"))
            (it "leaves a conversation that is already visible alone"
              (check shown nil))))
      (kill-buffer buf)))

  ;; Opt-out respected.
  (let ((buf (claude-test--buffer))
        (shown nil))
    (unwind-protect
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
                  ((symbol-function 'claude-client--display)
                   (lambda (b) (setq shown b))))
          (let ((claude-client-restore-window-after-review nil))
            (claude-client--reshow-after-review
             buf (list :kind 'tool-result :text "x"))
            (it "does nothing when `claude-client-restore-window-after-review' is off"
              (check shown nil))))
      (kill-buffer buf)))

  ;; The re-show is installed as a subscriber, not wired into the runner: the
  ;; log stays the seam, and this is just one more reader of it.
  (it "is installed as one more subscriber, keeping the log as the seam"
    (check-that (memq #'claude-client--reshow-after-review
                      claude-client-event-functions))))

;;;; Interruption (issue #39)
;;
;; The CLI advertises `interrupt_receipt_v1' and accepts a control request
;; that abandons the turn in flight.  Verified against the real CLI: the turn
;; ends promptly as `error_during_execution' and the session still answers a
;; following turn, so an interrupt costs the in-flight work and nothing else.

;; The wire shape is a control_request, not a user turn.
(describe "claude-client-interrupt"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (claude-client-interrupt)
            (let ((msg (json-parse-string sent :object-type 'alist)))
              (it "writes a control_request rather than a user turn"
                (check (alist-get 'type msg) "control_request"))
              (it "asks for the interrupt subtype"
                (check (alist-get 'subtype (alist-get 'request msg)) "interrupt"))
              (it "carries a request id"
                (check (stringp (alist-get 'request_id msg)) t)))
            (it "logs the interruption"
              (check (memq 'interrupted (claude-test--kinds buf)) '(interrupted)))))
      (kill-buffer buf)))

  ;; Interrupting with nothing running is refused rather than sent blindly.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--turn-active nil)
          (it "refuses when idle rather than sending the request blindly"
            (check (condition-case _ (progn (claude-client-interrupt) nil)
                     (user-error t))
                   t)))
      (kill-buffer buf))))

;; A note written mid-turn always waits for that turn to end.  This used
;; to be configurable (`claude-client-note-interrupts'), which meant a
;; defcustom silently decided whether typing abandoned the model's work
;; (issue #69).
(describe "a note written mid-turn"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake)
            (claude-test--with-running-turn
             (claude-client-add-note "stop, do the other thing"))
            (it "abandons nothing, so the turn's work is not thrown away"
              (check sent nil))
            (it "queues the note until the turn ends on its own"
              (check claude-client--pending-notes '("stop, do the other thing")))
            (it "logs it as pending, since the model has not seen it yet"
              (check-that (plist-get (car (last claude-client--events)) :pending)))
            (it "logs no interruption"
              (check (memq 'interrupted (claude-test--kinds buf)) nil))))
      (kill-buffer buf))))

;; Redirecting the model now is `i' then `s': the interrupt is explicit, and
;; the note drained afterwards still carries the re-plan framing, so the
;; behaviour the old interrupting note had is composed rather than lost.
(describe "the turn delivered after an explicit interrupt"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake)
            (let ((claude-client-deliver-notes t))
              (claude-test--with-running-turn
               (claude-client-interrupt)
               (claude-client-add-note "change course")))
            (setq sent nil)
            ;; The interrupted turn's result arrives; the note goes out now.
            (setq claude-client--turn-active t)
            (claude-test--feed buf (concat claude-test--result "\n"))
            (it "tells the model its previous turn was interrupted"
              (check-that (and sent (string-match-p "interrupted" sent))))
            (it "tells the model not to resume the abandoned work"
              (check-that (and sent (string-match-p "Do not resume" sent))))
            (it "carries the note it should re-plan around"
              (check-that (and sent (string-match-p "change course" sent))))))
      (kill-buffer buf)))

  ;; A turn that ended on its own is not framed as a re-plan.
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake)
            (let ((claude-client-deliver-notes t))
              (claude-test--with-running-turn (claude-client-add-note "fyi")))
            (setq sent nil claude-client--turn-active t)
            (claude-test--feed buf (concat claude-test--result "\n"))
            (it "omits the re-plan framing for a turn that ended on its own"
              (check (and sent (string-match-p "Do not resume" sent)) nil))
            (it "still carries the note"
              (check-that (and sent (string-match-p "fyi" sent))))))
      (kill-buffer buf))))

;;;; Backpressure (issue #39)
;;
;; Several notes in quick succession while the model is slow.  They all ride
;; out on the same delivery when the turn ends; none of them touches the turn
;; in flight (issue #69).

(describe "several notes during one turn"
  (let ((buf (claude-test--buffer))
        (interrupts 0))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s)
                       (when (string-match-p "interrupt" s)
                         (setq interrupts (1+ interrupts))))))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (claude-client-add-note "first")
            (claude-client-add-note "second")
            (it "interrupts nothing, however many notes arrive"
              (check interrupts 0))
            (it "queues every note for the same delivery"
              (check claude-client--pending-notes '("first" "second")))
            (it "logs no interrupted event"
              (check (length (seq-filter
                              (lambda (e) (eq (plist-get e :kind) 'interrupted))
                              claude-client--events))
                     0))))
      (kill-buffer buf)))

  ;; An exact repeat says nothing new, so it is coalesced rather than sent twice.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string) (lambda (&rest _) nil)))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (claude-client-add-note "same thing")
            (claude-client-add-note "same thing")
            (it "coalesces an exact repeat rather than sending it twice"
              (check claude-client--pending-notes '("same thing")))
            ;; Still logged twice: the human did write it twice.
            (it "still logs both, since the human did write it twice"
              (check (length (seq-filter (lambda (e) (eq (plist-get e :kind) 'note))
                                         claude-client--events))
                     2))))
      (kill-buffer buf))))

;; Explicitly interrupting a turn that is already being interrupted is
;; refused rather than sending a second control request.
(describe "claude-client-interrupt on an already-interrupted turn"
  (let ((buf (claude-test--buffer))
        (interrupts 0))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s)
                       (when (string-match-p "interrupt" s)
                         (setq interrupts (1+ interrupts))))))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (claude-client-interrupt)
            (it "refuses a second interrupt"
              (check (condition-case _ (progn (claude-client-interrupt) nil)
                       (user-error t))
                     t))
            (it "sends no second control request"
              (check interrupts 1))))
      (kill-buffer buf))))

;; The queue is bounded: the newest note is the current intent, so the oldest
;; are dropped when the model is too slow to drain them.
(describe "claude-client-max-pending-notes"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string) (lambda (&rest _) nil)))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (let ((claude-client-max-pending-notes 3))
              (dolist (n '("n1" "n2" "n3" "n4" "n5"))
                (claude-client-add-note n))
              (it "holds no more notes than the bound"
                (check (length claude-client--pending-notes) 3))
              (it "drops the oldest, keeping the newest as the current intent"
                (check claude-client--pending-notes '("n3" "n4" "n5")))
              ;; A drop is recorded, not silent.
              (it "records each drop rather than losing it silently"
                (check (mapcar (lambda (e) (plist-get e :text))
                               (seq-filter
                                (lambda (e) (eq (plist-get e :kind) 'note-dropped))
                                claude-client--events))
                       '("n1" "n2"))))))
      (kill-buffer buf)))

  ;; nil means keep everything.
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string) (lambda (&rest _) nil)))
            (setq claude-client--process 'fake claude-client--turn-active t)
            (let ((claude-client-max-pending-notes nil))
              (dolist (n '("a" "b" "c" "d")) (claude-client-add-note n))
              (it "keeps every note when set to nil"
                (check (length claude-client--pending-notes) 4)))))
      (kill-buffer buf))))

;;;; Conversation buffers (issue #56)
;;
;; One buffer per conversation, `*claude-client:<project>:<n>*'.  The bug
;; being pinned: a single hardcoded name meant starting a conversation in
;; one project silently killed another project's CLI.

(describe "claude-client--buffer-name"
  (let ((default-directory "/tmp/proj-a/"))
    (it "names the buffer after the project"
      (check (claude-client--buffer-name "/tmp/proj-a/" 1)
             "*claude-client:proj-a:1*"))
    (it "numbers the conversation within the project"
      (check (claude-client--buffer-name "/tmp/proj-a/" 7)
             "*claude-client:proj-a:7*"))))

;; Numbers are per project and fill the lowest free slot.
(describe "finding and numbering conversation buffers"
  (let* ((a1 (get-buffer-create "*claude-client:proj-a:1*"))
         (a2 (get-buffer-create "*claude-client:proj-a:2*"))
         (b1 (get-buffer-create "*claude-client:proj-b:1*")))
    (unwind-protect
        ;; A buffer's project comes from its own `default-directory', the way
        ;; `claude-client--new-buffer' pins it.
        (progn
          (dolist (cell (list (cons a1 "/tmp/proj-a/")
                              (cons a2 "/tmp/proj-a/")
                              (cons b1 "/tmp/proj-b/")))
            (with-current-buffer (car cell)
              (claude-client-mode)
              (setq default-directory (cdr cell))))
          (it "finds every conversation buffer regardless of project"
            (check (length (claude-client--buffers)) 3))
          (it "scopes conversations to one project by its `default-directory'"
            (check (length (claude-client--project-buffers "/tmp/proj-a/")) 2))
          (it "numbers past the slots already used in that project"
            (check (claude-client--next-number "/tmp/proj-a/") 3))
          ;; A hole left by a killed conversation is refilled, not skipped.
          (let ((kill-buffer-query-functions nil)) (kill-buffer a1))
          (it "refills the hole a killed conversation left, rather than skipping it"
            (check (claude-client--next-number "/tmp/proj-a/") 1)))
      (let ((kill-buffer-query-functions nil))
        (dolist (b (list a1 a2 b1)) (when (buffer-live-p b) (kill-buffer b)))))))

;; `cl-letf' is not used for these: several `symbol-function' places in one
;; form collide during macroexpansion, so the mocks silently overwrite each
;; other.  Save and restore by hand instead.
;; A killed process leaves the session id and the on-disk transcript behind,
;; so `s' can point at `r' (resume this conversation) instead of `g' (start a
;; new one and erase the log).  Regression: the message used to say `g'
;; unconditionally, which threw away the context the human wanted back.
(describe "the message claude-client-send gives on a dead process"
  (let ((buf (generate-new-buffer "*claude-send-dead*")))
    (unwind-protect
        (with-current-buffer buf
          (claude-client-mode)
          (setq claude-client--process nil
                claude-client--turn-active nil)
          ;; `user-error' curls the apostrophe, so match on substance not glyph.
          (let ((msg (lambda ()
                       (condition-case err (claude-client-send "hi")
                         (user-error (error-message-string err))))))
            (setq claude-client--session-id "abc-123")
            (it "points at `r' to resume when a session id survives, not `g' which erases the log"
              (check (and (string-match-p "r." (funcall msg))
                          (string-match-p "resumes" (funcall msg))
                          t)
                     t))
            (setq claude-client--session-id nil)
            (it "does not offer resuming when there is no session to resume"
              (check (and (string-match-p "resumes" (funcall msg)) t) nil))))
      (kill-buffer buf))))

(defmacro claude-test--with-stubs (stubs &rest body)
  "Run BODY with STUBS, an alist of (SYMBOL . FUNCTION), then restore."
  (declare (indent 1))
  `(let ((saved (mapcar (lambda (c)
                          (cons (car c)
                                (and (fboundp (car c))
                                     (symbol-function (car c)))))
                        ,stubs)))
     (unwind-protect
         (progn (dolist (c ,stubs) (fset (car c) (cdr c)))
                ,@body)
       (dolist (c saved)
         (if (cdr c) (fset (car c) (cdr c)) (fmakunbound (car c)))))))

(defun claude-test--start-stubs (root-fn &optional on-delete)
  "Stubs that let `claude-client-start' run without a CLI.
ROOT-FN supplies the project root; ON-DELETE, when given, replaces
`delete-process' so a kill can be detected."
  (append
   (list (cons 'claude-client--project-root root-fn)
         (cons 'make-process (lambda (&rest _) 'fake-proc))
         (cons 'process-send-string (lambda (&rest _) nil))
         (cons 'claude-client--display #'ignore)
         (cons 'claude-client--mcp-config-file (lambda () "/tmp/m.json"))
         (cons 'claude-client--settings-file (lambda () "/tmp/s.json"))
         (cons 'claude-client--system-prompt-file (lambda () "/tmp/p.txt")))
   (when on-delete (list (cons 'delete-process on-delete)))))

;; The regression: starting in project B must not touch project A's process.
(describe "claude-client-start across projects"
  (let ((a nil) (b nil) (root "/tmp/proj-a/"))
    (unwind-protect
        (claude-test--with-stubs
            (cons (cons 'process-live-p (lambda (p) (eq p 'fake-proc)))
                  (claude-test--start-stubs
                   (lambda () root)
                   (lambda (&rest _) (error "a live conversation was killed"))))
          (setq a (claude-client-start "in A"))
          (it "names the new conversation after its project"
            (check (buffer-name a) "*claude-client:proj-a:1*"))
          ;; Switch project and start again: delete-process would signal.
          (setq root "/tmp/proj-b/")
          (it "leaves the other project's CLI running"
            (check (condition-case err
                       (progn (setq b (claude-client-start "in B")) :no-kill)
                     (error (error-message-string err)))
                   :no-kill))
          (it "gives the second project its own buffer"
            (check (buffer-name b) "*claude-client:proj-b:1*"))
          (it "leaves the first conversation's buffer alive"
            (check (buffer-live-p a) t)))
      (let ((kill-buffer-query-functions nil))
        (dolist (x (list a b)) (when (and x (buffer-live-p x)) (kill-buffer x)))))))

;; `g' from inside a conversation restarts in place rather than piling up.
(describe "claude-client-start from inside a conversation"
  (let ((buf nil))
    (unwind-protect
        (claude-test--with-stubs
            (cons (cons 'process-live-p (lambda (_p) nil))
                  (claude-test--start-stubs (lambda () "/tmp/proj-a/")))
          (setq buf (claude-client-start "first"))
          ;; No CLI to emit `result', so clear the in-flight flag by hand --
          ;; otherwise the restart is refused, which is its own correct
          ;; behaviour but not what this test is about.
          (with-current-buffer buf (setq claude-client--turn-active nil))
          (let ((again (with-current-buffer buf (claude-client-start "again"))))
            (it "restarts in the same buffer"
              (check (eq again buf) t))
            (it "adds no buffer, so conversations do not pile up"
              (check (length (claude-client--buffers)) 1))))
      (let ((kill-buffer-query-functions nil))
        (when (and buf (buffer-live-p buf)) (kill-buffer buf))))))

;; Toggle: no conversation starts one, a visible one is hidden, a hidden
;; one is shown.
(describe "claude-client-toggle"
  (let ((buf nil) (started nil) (shown nil) (deleted nil))
    (unwind-protect
        (claude-test--with-stubs
            (list (cons 'claude-client--project-root (lambda () "/tmp/proj-a/"))
                  (cons 'claude-client-open (lambda (&rest _) (interactive) (setq started t)))
                  (cons 'claude-client--display (lambda (b) (setq shown b)))
                  (cons 'delete-window (lambda (&optional w) (setq deleted (or w t)))))
          ;; Nothing yet: toggle starts a conversation.
          (claude-client-toggle)
          (it "starts a conversation when there is none"
            (check started t))
          ;; With one hidden conversation: shown, not started again.
          (setq buf (get-buffer-create "*claude-client:proj-a:1*")
                started nil)
          (with-current-buffer buf
            (claude-client-mode)
            (setq default-directory "/tmp/proj-a/"))
          ;; Nowhere at all (nil for this frame and for all frames).
          (claude-test--with-stubs
              (list (cons 'get-buffer-window (lambda (&rest _) nil)))
            (claude-client-toggle))
          (it "shows a hidden conversation"
            (check shown buf))
          (it "does not start another one when a hidden conversation exists"
            (check started nil))
          ;; Visible on this frame: the window is hidden, not re-shown.
          (setq shown nil)
          (claude-test--with-stubs
              (list (cons 'get-buffer-window (lambda (&rest _) 'fake-window)))
            (claude-client-toggle))
          (it "hides the window of a conversation visible on this frame"
            (check deleted 'fake-window))
          (it "does not re-show a conversation it just hid"
            (check shown nil)))
      (let ((kill-buffer-query-functions nil))
        (when (and buf (buffer-live-p buf)) (kill-buffer buf))))))

;; Frame-awareness: a conversation only on *another* frame is raised, not
;; hidden and not duplicated.
(describe "claude-client-toggle with the conversation on another frame"
  (let ((buf nil) (shown nil) (deleted nil) (focused nil) (selected nil))
    (unwind-protect
        (progn
          (setq buf (get-buffer-create "*claude-client:proj-a:1*"))
          (with-current-buffer buf
            (claude-client-mode)
            (setq default-directory "/tmp/proj-a/"))
          (claude-test--with-stubs
              (list (cons 'claude-client--project-root (lambda () "/tmp/proj-a/"))
                    (cons 'claude-client--display (lambda (b) (setq shown b)))
                    (cons 'delete-window (lambda (&optional w) (setq deleted (or w t))))
                    ;; nil for this frame, a window when asked across frames.
                    (cons 'get-buffer-window
                          (lambda (&optional _buf all-frames)
                            (and all-frames 'other-window)))
                    (cons 'window-frame (lambda (&rest _) 'other-frame))
                    (cons 'select-frame-set-input-focus
                          (lambda (f) (setq focused f)))
                    (cons 'select-window (lambda (w &rest _) (setq selected w))))
            (claude-client-toggle))
          (it "raises the other frame"
            (check focused 'other-frame))
          (it "selects the conversation's window on that frame"
            (check selected 'other-window))
          (it "does not hide it"
            (check deleted nil))
          (it "does not duplicate it into this frame"
            (check shown nil)))
      (let ((kill-buffer-query-functions nil))
        (when (and buf (buffer-live-p buf)) (kill-buffer buf))))))

(describe "claude-client--hide-window"
  ;; A split window is simply deleted.
  (let ((deleted nil) (iconified nil))
    (claude-test--with-stubs
        (list (cons 'delete-window (lambda (&optional w) (setq deleted (or w t))))
              (cons 'iconify-frame (lambda (f) (setq iconified f))))
      (claude-client--hide-window 'a-window))
    (it "deletes a split window"
      (check deleted 'a-window))
    (it "leaves the frame alone when the window could be deleted"
      (check iconified nil)))

  ;; A conversation alone on its own frame would trip `delete-window''s
  ;; sole-window error, so the frame is iconified instead.
  (let ((iconified nil))
    (claude-test--with-stubs
        (list (cons 'delete-window
                    (lambda (&optional _w) (error "Attempt to delete minibuffer or sole ordinary window")))
              (cons 'window-frame (lambda (&rest _) 'lone-frame))
              (cons 'iconify-frame (lambda (f) (setq iconified f))))
      (claude-client--hide-window 'lone-window))
    (it "iconifies the frame when the conversation is its sole window"
      (check iconified 'lone-frame))))

;; Toggle is project-scoped: another project's conversation is not a
;; candidate, so toggling in an empty project starts a new one.
(describe "claude-client-toggle in a project with no conversation"
  (let ((other nil) (started nil))
    (unwind-protect
        (progn
          (setq other (get-buffer-create "*claude-client:proj-b:1*"))
          (with-current-buffer other
            (claude-client-mode)
            (setq default-directory "/tmp/proj-b/"))
          (claude-test--with-stubs
              (list (cons 'claude-client--project-root (lambda () "/tmp/proj-a/"))
                    (cons 'claude-client-open (lambda (&rest _) (interactive) (setq started t)))
                    (cons 'claude-client--display #'ignore))
            (claude-client-toggle))
          (it "starts a new one rather than showing another project's conversation"
            (check started t)))
      (let ((kill-buffer-query-functions nil))
        (when (and other (buffer-live-p other)) (kill-buffer other))))))

;; The single-letter keys.  Evil is not installed in batch, so this only
;; pins the plain-Emacs map and the evil-registration data; the evil path
;; itself needs a live evil (see `claude-client--setup-evil').
(describe "the single-letter keys"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (it "binds `s' to compose the next turn"
            (check (lookup-key claude-client-mode-map (kbd "s"))
                   'claude-client-send-prompt))
          ;; `n' is gone: it differed from `s' only mid-turn, and there `s'
          ;; was a dead end that errored telling you to press `n' (issue #69).
          (it "leaves `n' unbound, since `s' now takes input either way"
            (check (lookup-key claude-client-mode-map (kbd "n")) nil))
          ;; The evil table must stay in step with the keymap, since the two
          ;; are bound from separate places.
          (it "keeps the evil table in step with the keymap, bound from separate places"
            (check (sort (mapcar (lambda (c)
                                   (format "%s=%s" (car c)
                                           (lookup-key claude-client-mode-map (kbd (car c)))))
                                 claude-client--evil-keys)
                         #'string<)
                   (sort (mapcar (lambda (c) (format "%s=%s" (car c) (cdr c)))
                                 claude-client--evil-keys)
                         #'string<)))
          ;; ...and the other direction, which the check above cannot see: it
          ;; iterates `claude-client--evil-keys', so a key added to the keymap
          ;; and forgotten in the table passes it silently.  That is not
          ;; hypothetical -- `A' shipped that way (issue #85), and under evil
          ;; `A' is `evil-append-line', so the new command was simply dead in
          ;; a Doom config.
          ;;
          ;; The keys are listed rather than discovered by `map-keymap':
          ;; walking picks up whatever the mode inherits, which is not this
          ;; module's to re-register, so the list has to be maintained
          ;; alongside the keymap.  A new single-letter binding means a line
          ;; here too -- which is the point, since forgetting one is the bug.
          (it "re-registers every letter key in the keymap, or exempts it on purpose"
            (let ((exempt '("k" "g"))   ; left to evil on purpose, pinned below
                  missing)
              (dolist (key '("s" "r" "i" "A" "g" "k"))
                (when (and (commandp (lookup-key claude-client-mode-map (kbd key)))
                           (not (member key exempt))
                           (not (assoc key claude-client--evil-keys)))
                  (push key missing)))
              (check (sort missing #'string<) nil)))
          ;; `k' and `g' are left to evil on purpose: both are motions
          ;; (`evil-previous-line', the `gg' prefix) and both sit in front of a
          ;; destructive command here, so re-registering them made moving the
          ;; cursor up kill the CLI process and `gg' dead.  Pinned as absences
          ;; so re-adding them has to be a deliberate edit to this test.
          (it "leaves `k' to evil, which needs it for `evil-previous-line'"
            (check (and (assoc "k" claude-client--evil-keys) t) nil))
          (it "leaves `g' to evil, which needs it for the `gg' prefix"
            (check (and (assoc "g" claude-client--evil-keys) t) nil))
          ;; ...while the commands stay reachable, evil or not.
          (it "binds `?' to help"
            (check (lookup-key claude-client-mode-map (kbd "?"))
                   'claude-client-help))
          (it "binds C-c C-q to quit"
            (check (lookup-key agent-backend-mode-map (kbd "C-c C-q"))
                   'agent-backend-quit-command))
          ;; The evil-safe C-c vocabulary comes from the parent mode and must
          ;; survive regardless.
          (it "inherits the parent mode's evil-safe C-c C-s"
            (check (lookup-key agent-backend-mode-map (kbd "C-c C-s"))
                   'agent-backend-input-command))
          (it "leaves bare `n' unbound, mirroring the dropped note key"
            (check (lookup-key agent-backend-mode-map (kbd "n")) nil))
          ;; C-c C-n now comes from `org-mode-map' (`outline-next-visible-heading')
          ;; with the org parent mode; it is outline motion, not a note key.
          (it "keeps org's C-c C-n motion from the parent mode"
            (check (lookup-key agent-backend-mode-map (kbd "C-c C-n"))
                   'outline-next-visible-heading))
          ;; Guarded so a snipe-less Emacs is a no-op rather than an error.
          (it "makes `claude-client--setup-evil' a no-op without evil, not an error"
            (check (progn (claude-client--setup-evil) :no-error) :no-error)))
      (kill-buffer buf))))

;; Issue #71: `?' used to split unconditionally, so each press stacked
;; another window onto the one help buffer and squeezed the conversation out.
(describe "claude-client-help"
  (let ((buf (get-buffer-create "*claude-client:help-test:1*")))
    (unwind-protect
        (progn
          (with-current-buffer buf (claude-client-mode))
          (delete-other-windows)
          (switch-to-buffer buf)
          ;; Counted before the help exists, so the toggle is asserted to
          ;; restore this layout rather than merely to change it.
          (let ((base (length (window-list))))
            (claude-client-help)
            (it "shows the help on the first press"
              (check-that (window-live-p
                           (get-buffer-window claude-client--help-buffer-name))))
            (it "splits rather than replacing, leaving the conversation up"
              (check-that (window-live-p (get-buffer-window buf))))
            (it "shows the help in exactly one window"
              (check (length (get-buffer-window-list
                              claude-client--help-buffer-name nil t))
                     1))
            ;; A second press closes it instead of splitting again -- the
            ;; stacking this issue was about.
            (claude-client-help)
            (it "closes the help on a second press, so `?' toggles"
              (check (get-buffer-window claude-client--help-buffer-name) nil))
            (it "takes its split back, restoring the original layout"
              (check (length (window-list)) base))
            (it "leaves the conversation standing"
              (check-that (window-live-p (get-buffer-window buf))))))
      (when (get-buffer claude-client--help-buffer-name)
        (kill-buffer claude-client--help-buffer-name))
      (kill-buffer buf)
      (delete-other-windows))))

;; `s' used to refuse anywhere but a conversation buffer, which is the one
;; place you are usually not when you have something to say (issue #79).
(describe "claude-client--recent-conversation"
  (let ((here (get-buffer-create "*claude-client:here:1*"))
        (elsewhere (get-buffer-create "*claude-client:elsewhere:1*")))
    (unwind-protect
        (progn
          (with-current-buffer elsewhere
            (claude-client-mode)
            (setq default-directory "/tmp/elsewhere/"))
          (with-current-buffer here
            (claude-client-mode)
            (setq default-directory "/tmp/here/"))
          (let ((default-directory "/tmp/here/"))
            (it "picks this project's conversation over another project's"
              (check (claude-client--recent-conversation) here)))
          ;; With nothing in this project, any conversation beats refusing --
          ;; but only as the fallback tier.
          (let ((default-directory "/tmp/nowhere/"))
            (it "falls back to any live conversation when the project has none"
              (check-that (memq (claude-client--recent-conversation)
                                (list here elsewhere)))))
          ;; Recency, not creation order: `claude-client--buffers' filters
          ;; `buffer-list', so touching one moves it to the front.
          (let ((default-directory "/tmp/here/"))
            (with-current-buffer (get-buffer-create "*claude-client:here:2*")
              (claude-client-mode)
              (setq default-directory "/tmp/here/"))
            (switch-to-buffer here)
            (it "prefers the conversation last looked at"
              (check (claude-client--recent-conversation) here))))
      (let ((kill-buffer-query-functions nil))
        (dolist (name '("*claude-client:here:1*" "*claude-client:here:2*"
                        "*claude-client:elsewhere:1*"))
          (when-let* ((b (get-buffer name))) (kill-buffer b)))))))

(describe "claude-client--recent-conversation with nothing open"
  (it "answers nil, so a caller can start a conversation instead"
    (check (claude-client--recent-conversation) nil)))

(describe "claude-client-send-prompt from a code buffer"
  (let ((conversation (get-buffer-create "*claude-client:proj:1*"))
        (code (get-buffer-create "*claude-send-prompt-code*"))
        (asked nil))
    (unwind-protect
        (progn
          (with-current-buffer conversation
            (claude-client-mode)
            (setq default-directory "/tmp/proj/"
                  claude-client--turn-active nil))
          (cl-letf (((symbol-function 'agent-prompt-read)
                     (lambda (_cb &optional _initial label _window source)
                       (setq asked (list :label label :source source))
                       nil))
                    ;; Displaying would fight the batch frame; the point here
                    ;; is which conversation was resolved, not the window.
                    ((symbol-function 'claude-client--display)
                     (lambda (buffer) (get-buffer-window buffer t))))
            (with-current-buffer code
              (setq default-directory "/tmp/proj/")
              (claude-client-send-prompt)))
          (it "composes against the project's conversation rather than refusing"
            (check (plist-get asked :label) "*claude-client:proj:1*"))
          (it "passes the code buffer along, so its region can seed the prompt"
            (check (plist-get asked :source) code)))
      (let ((kill-buffer-query-functions nil))
        (dolist (b (list conversation code))
          (when (buffer-live-p b) (kill-buffer b)))))))

(describe "claude-client-send-prompt with a turn already running"
  (let ((conversation (get-buffer-create "*claude-client:proj:1*"))
        (code (get-buffer-create "*claude-send-prompt-code*"))
        (composed nil))
    (unwind-protect
        (progn
          (with-current-buffer conversation
            (claude-client-mode)
            (setq default-directory "/tmp/proj/"
                  claude-client--turn-active t))
          (cl-letf (((symbol-function 'agent-prompt-read)
                     (lambda (_cb &optional _initial label _window _source)
                       (setq composed label) nil))
                    ((symbol-function 'claude-client--display)
                     (lambda (buffer) (get-buffer-window buffer t))))
            (with-current-buffer code
              (setq default-directory "/tmp/proj/")
              (claude-client-send-prompt)))
          ;; Mid-turn `s' composes rather than refusing: the text is carried
          ;; into the next turn (issue #69), so there is nothing to reject.
          (it "composes anyway, since the text will be carried forward"
            (check composed "*claude-client:proj:1*")))
      (let ((kill-buffer-query-functions nil))
        (dolist (b (list conversation code))
          (when (buffer-live-p b) (kill-buffer b)))))))

(describe "claude-client-send-prompt with no conversation anywhere"
  (let ((code (get-buffer-create "*claude-send-prompt-code*"))
        (opened nil))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-client-open)
                   (lambda () (interactive) (setq opened t))))
          (with-current-buffer code (claude-client-send-prompt))
          (it "starts one rather than erroring, the fallback `claude-client-toggle' makes"
            (check opened t)))
      (let ((kill-buffer-query-functions nil))
        (when (buffer-live-p code) (kill-buffer code))))))

(describe "claude-client-send-prompt with a prefix argument"
  (let ((a (get-buffer-create "*claude-client:proj:1*"))
        (b (get-buffer-create "*claude-client:proj:2*"))
        (code (get-buffer-create "*claude-send-prompt-code*"))
        (asked nil)
        (offered nil))
    (unwind-protect
        (progn
          (dolist (buf (list a b))
            (with-current-buffer buf
              (claude-client-mode)
              (setq default-directory "/tmp/proj/"
                    claude-client--turn-active nil)))
          (cl-letf (((symbol-function 'agent-prompt-read)
                     (lambda (_cb &optional _initial label _window _source)
                       (setq asked label) nil))
                    ((symbol-function 'claude-client--display)
                     (lambda (buffer) (get-buffer-window buffer t)))
                    ;; The picker is offered every live conversation, so a
                    ;; prefix can reach one in another project too.
                    ((symbol-function 'completing-read)
                     (lambda (_prompt alist &rest _)
                       (setq offered (length alist))
                       (car (car alist)))))
            (with-current-buffer code
              (setq default-directory "/tmp/proj/")
              (claude-client-send-prompt t)))
          (it "asks which conversation to send to"
            (check offered 2))
          (it "composes against the one chosen"
            (check-that (and asked (string-prefix-p "*claude-client:proj:" asked)))))
      (let ((kill-buffer-query-functions nil))
        (dolist (buf (list a b code))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

;; The one input verb: `s' used to be a dead end mid-turn, erroring to tell
;; you to press `n' -- state the runner already knew, that the human had to
;; know too and got wrong first (issue #69).
(describe "claude-client-input while idle"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake claude-client--turn-active nil)
            (claude-client-input "do the thing")
            (it "sends it as the next turn"
              (check-that (and sent (string-match-p "do the thing" sent))))
            (it "marks the turn in flight"
              (check claude-client--turn-active t))
            (it "logs it as a prompt, not a note"
              (check (plist-get (car (last claude-client--events)) :kind) 'prompt))))
      (kill-buffer buf))))

(describe "claude-client-input during a turn"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                      (lambda (_p s) (push s sent))))
             (setq claude-client--process 'fake)
             (claude-client-input "first prompt")
             (agent-backend-input agent-backend--instance "and also this")
             (claude-client-input "and then this")
             (it "writes nothing to the running turn"
               (check (length sent) 1))
             (it "displays each queued prompt immediately"
               (check-that (string-match-p "and also this :queued:" (buffer-string)))
               (check-that (string-match-p "and then this :queued:" (buffer-string))))
             (it "places the first reply above the queued prompts and starts them in order"
               (goto-char (point-min))
               (search-forward "and then")
               (claude-client--push-event buf '(:kind text :text "first reply"))
               (claude-client--handle-message buf '((type . "result") (subtype . "success")))
               (check (buffer-substring-no-properties (- (point) 8) (point)) "and then")
               (check-that (string-match-p
                            "first prompt :done:[[:ascii:]]*first reply[[:ascii:]─]*and also this :running:"
                            (buffer-string)))
               (check-that (string-match-p "and also this" (car sent))))
             (it "records a failed turn and moves on to the next prompt"
               (claude-client--handle-message
                buf '((type . "result") (subtype . "error_during_execution")))
               (check-that (string-match-p "and also this :failed:" (buffer-string)))
               (check-that (string-match-p "and then this :running:" (buffer-string))))
            (it "never interrupts, so the turn's work survives"
              (check (memq 'interrupted (claude-test--kinds buf)) nil))))
      (kill-buffer buf)))

  (let ((buf (generate-new-buffer "*claude-input-outside*")))
    (unwind-protect
        (with-current-buffer buf
          (it "refuses outside a conversation buffer"
            (check (condition-case _ (progn (claude-client-input "x") nil)
                     (user-error t))
                   t)))
      (kill-buffer buf))))

(describe "the Claude note policy"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          ;; Constant now: the interrupt-or-queue choice is gone (issue #69).
          (it "is always queue, so a note never abandons a turn"
            (check (agent-backend-note-policy agent-backend--instance) :queue)))
      (kill-buffer buf))))

;; `claude-client-open-another' is the parallel conversation (issue #85):
;; `claude-client-open' from inside a conversation (`g') restarts that
;; buffer in place -- fine as a restart, wrong for "start another next to
;; the one working".  The new command must always build a fresh buffer,
;; even when invoked from inside a conversation.
(describe "claude-client-open-another versus claude-client-open"
  (let ((made nil) (displayed nil))
    (cl-letf (((symbol-function 'claude-client--new-buffer)
               (lambda () (let ((b (claude-test--buffer)))
                            (push b made)
                            b)))
              ((symbol-function 'claude-client--display)
               (lambda (b) (setq displayed b) nil))
              ;; The prompt reader would prompt in batch.
              ((symbol-function 'agent-prompt-read)
               (lambda (&rest _) nil)))
      (let ((buf (claude-test--buffer)))
        (with-current-buffer buf (claude-client-open))
        (it "reuses the current conversation buffer from inside one, as `g' does"
          (check displayed buf))
        (it "creates no fresh buffer when it reuses"
          (check made nil)))
      (let ((buf (claude-test--buffer)))
        (with-current-buffer buf (claude-client-open-another))
        (it "selects a fresh conversation buffer even from inside one"
          (check (not (eq displayed buf)) t))
        (it "composes against the fresh buffer, not the one invoked from"
          (check displayed (car made)))
        (it "never restarts the conversation it was invoked from"
          (check (memq buf made) nil))))))

;;;; Turn-state generics (issue #76)

;; The generic vocabulary reads the buffer's stream-derived flags and
;; process, never the process alone: `claude --print' stays alive after
;; `result', so a live process is idle, not working.
(describe "agent-backend-turn-state under claude"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--process nil claude-client--turn-active nil)
          (it "reports finished for a conversation with no process and no turn"
            (check (agent-backend-turn-state agent-backend--instance) 'finished))
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t)))
            (setq claude-client--process 'fake claude-client--turn-active nil)
            (it "reports idle for a live process with no turn in flight"
              (check (agent-backend-turn-state agent-backend--instance) 'idle))
            (setq claude-client--turn-active t)
            (it "reports working while a turn is in flight"
              (check (agent-backend-turn-state agent-backend--instance) 'working))))
      (kill-buffer buf))))

;; Elapsed time tracks only a working turn: nothing to report for a
;; settled or idle conversation, so the mode line never shows a stale count.
(describe "agent-backend-turn-elapsed under claude"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--process nil
                claude-client--turn-active nil
                claude-client--turn-started nil)
          (it "is nil when the conversation is finished"
            (check (agent-backend-turn-elapsed agent-backend--instance) nil))
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t)))
            (setq claude-client--process 'fake
                  claude-client--turn-active nil
                  claude-client--turn-started nil)
            (it "is nil when idle, since only a working turn counts"
              (check (agent-backend-turn-elapsed agent-backend--instance) nil))
            (setq claude-client--turn-started (- (float-time) 42)
                  claude-client--turn-active t)
            (it "is the seconds since the turn began while working"
              (let ((elapsed (agent-backend-turn-elapsed agent-backend--instance)))
                (check (and (numberp elapsed)
                            (>= elapsed 41) (< elapsed 120))
                       t)))))
      (kill-buffer buf))))

;; The timestamp rides along with the in-flight flag: set when a turn
;; begins, cleared when it ends, so the mode line's elapsed time is real
;; rather than counting a turn that has already settled.
(describe "claude-client--turn-started tracks the in-flight flag"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--process 'fake
                claude-client--turn-active t
                claude-client--turn-started (float-time))
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) nil)))
            (claude-client--sentinel buf 'fake "exited"))
          (it "clears the timestamp when the process dies, along with the flag"
            (check claude-client--turn-started nil))
          (it "clears the in-flight flag when the process dies"
            (check claude-client--turn-active nil)))
      (kill-buffer buf))))

(describe "claude-client--turn-started is cleared on `result'"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--turn-active t
                claude-client--turn-started (float-time))
          (claude-test--feed buf (concat claude-test--result "\n"))
          (it "clears the timestamp when `result' ends the turn"
            (check claude-client--turn-started nil))
          (it "clears the in-flight flag when `result' ends the turn"
            (check claude-client--turn-active nil)))
      (kill-buffer buf))))

(describe "claude-client-start stamps the turn it begins"
  (let ((buf nil))
    (unwind-protect
        (claude-test--with-stubs
            (cons (cons 'process-live-p (lambda (_p) nil))
                  (claude-test--start-stubs (lambda () "/tmp/proj-a/")))
          (setq buf (claude-client-start "first"))
          (with-current-buffer buf
            (it "stamps the turn alongside the in-flight flag"
              (check-that claude-client--turn-started))
            (it "marks the turn in flight"
              (check claude-client--turn-active t))))
      (let ((kill-buffer-query-functions nil))
        (when (and buf (buffer-live-p buf)) (kill-buffer buf))))))

(describe "claude-client--drain-notes stamps the follow-up turn"
  (let ((buf (claude-test--buffer))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'process-send-string)
                     (lambda (_p s) (setq sent s))))
            (setq claude-client--process 'fake
                  claude-client--turn-active t
                  claude-client--turn-started (float-time))
            (claude-client-add-note "carry this")
            (claude-test--feed buf (concat claude-test--result "\n"))
            (it "begins the follow-up turn with a fresh timestamp"
              (check-that claude-client--turn-started))
            (it "keeps the follow-up turn in flight"
              (check claude-client--turn-active t))
            (it "delivers the drained note to the model"
              (check-that (and sent (string-match-p "carry this" sent))))))
      (kill-buffer buf))))

;; The mode box here is the point of the issue: the `:eval' slot inherited
;; from `agent-backend-mode' reports the buffer's own state, and while
;; working it shows the elapsed time.
(describe "the mode-line turn indicator under claude"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (let ((element (assq :eval mode-line-format)))
            (it "inherits the (:eval ...) indicator from agent-backend-mode"
              (check-that element))
            (setq claude-client--process nil
                  claude-client--turn-active nil
                  claude-client--turn-started nil)
            (it "renders finished when the conversation has settled"
              (check (eval (cadr element)) "finished"))
            (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t)))
              (setq claude-client--process 'fake claude-client--turn-active nil)
              (it "renders idle for a live process with no turn"
                (check (eval (cadr element)) "idle"))
              (setq claude-client--turn-started (- (float-time) 8)
                    claude-client--turn-active t)
              (it "renders working with the elapsed time while a turn runs"
                (check (eval (cadr element)) "⠋ working 0:08")))))
      (kill-buffer buf))))

;;;; The effective permission allowlist (issue #73)

(defun claude-test--write-settings (dir file allow)
  "Write a Claude settings file DIR/.claude/FILE with ALLOW as the allowlist.
ALLOW is a vector of rule strings; nil writes settings with no allow
list at all, so the file exists but contributes nothing."
  (let ((path (expand-file-name (format ".claude/%s" file) dir)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path
      (insert (json-encode
               (if allow
                   `((permissions . ((allow . ,allow))))
                 '((permissions . ((deny . []))))))))
    path))

(describe "claude-client--allowlist-text"
  ;; The user-layer files are resolved from $HOME when the text is built, so
  ;; HOME is pointed at a temp dir to keep every layer controllable without
  ;; touching a real ~/.claude.  Restored unconditionally, so a failing
  ;; expectation cannot leak the temp HOME into later suites.
  (let* ((home (make-temp-file "claude-test-home" t))
         (root (make-temp-file "claude-test-root" t))
         (saved-home (getenv "HOME"))
         (text
          (unwind-protect
              (progn
                (setenv "HOME" home)
                (claude-test--write-settings
                 root "settings.json" ["Bash(git status)"])
                (claude-client--allowlist-text root))
            (setenv "HOME" saved-home))))
    (it "heads the listing with the project root"
      (check-that (string-prefix-p (concat "Allowlist for " root "\n") text)))
    (it "lists a rule from the project file under its scope label"
      (check-that (string-match-p
                   (regexp-quote
                    (format "  project (%s/.claude/settings.json):\n    - Bash(git status)"
                            root))
                   text)))
    (it "omits a settings file that does not exist"
      (check-that (and (not (string-match-p "user" text))
                       (not (string-match-p "project-local" text)))))))

(describe "the allowlist's layered sources"
  (let* ((home (make-temp-file "claude-test-home" t))
         (root (make-temp-file "claude-test-root" t))
         (saved-home (getenv "HOME"))
         (text
          (unwind-protect
              (progn
                (setenv "HOME" home)
                (claude-test--write-settings
                 home "settings.json" ["Bash(git status)"])
                (claude-test--write-settings
                 home "settings.local.json" ["Bash(ls *)"])
                (claude-test--write-settings
                 root "settings.json" ["Bash(echo *)"])
                (claude-test--write-settings root "settings.local.json" nil)
                (claude-client--allowlist-text root))
            (setenv "HOME" saved-home))))
    (it "labels a user rule with the user scope"
      (check-that (string-match-p
                   (concat "  user (.*):\n"
                           (regexp-quote "    - Bash(git status)"))
                   text)))
    (it "labels a user-local rule with the user-local scope"
      (check-that (string-match-p
                   (concat "  user-local (.*):\n"
                           (regexp-quote "    - Bash(ls *)"))
                   text)))
    (it "labels a project rule with the project scope"
      (check-that (string-match-p
                   (regexp-quote
                    (format "  project (%s/.claude/settings.json):\n    - Bash(echo *)"
                            root))
                   text)))
    (it "shows the user files before the project files"
      (check-that (< (string-match (regexp-quote "  user (") text)
                     (string-match (regexp-quote "  project (") text))))
    (it "calls out an existing file with no allow list as contributing none"
      (check-that (string-match-p
                   (regexp-quote
                    (format "  project-local (%s/.claude/settings.local.json):\n    (contributing none)"
                            root))
                   text)))))

(describe "the empty-source note is exact"
  (let* ((root (make-temp-file "claude-test-root" t))
         (saved-home (getenv "HOME"))
         (text
          (unwind-protect
              (progn
                (setenv "HOME" (make-temp-file "claude-test-home" t))
                ;; An empty JSON array, not a missing key: the vector must
                ;; still read as \"no entries\".  One existing file, nothing
                ;; else, so the whole listing is exact.
                (claude-test--write-settings root "settings.local.json" [])
                (claude-client--allowlist-text root))
            (setenv "HOME" saved-home))))
    (it "reports the only file as existing but contributing none"
      (check text
             (format "Allowlist for %s\n\n  project-local (%s/.claude/settings.local.json):\n    (contributing none)\n"
                     root root)))))

(describe "claude-client-show-allowlist reachability"
  (it "is bound to a C-c-prefixed key in the conversation buffer"
    (check (lookup-key claude-client-mode-map (kbd "C-c C-p"))
           'claude-client-show-allowlist))
  (it "is listed by the `?' help"
    (check (assoc "C-c C-p" claude-client--help)
           '("C-c C-p"
             "show the effective permission allowlist and where each rule lives")))
  (let* ((buf (get-buffer-create "*claude-client:allowlist-test:1*"))
         (root (make-temp-file "claude-test-root" t))
         (saved-home (getenv "HOME")))
    (unwind-protect
        (progn
          (setenv "HOME" (make-temp-file "claude-test-home" t))
          (cl-letf (((symbol-function 'claude-client--project-root)
                     (lambda () root)))
            (claude-test--write-settings root "settings.json" ["Bash(git status)"])
            (with-current-buffer buf (claude-client-mode))
            (delete-other-windows)
            (switch-to-buffer buf)
            (claude-client-show-allowlist))
          (it "shows the listing in the help-style window"
            (check-that (window-live-p
                         (get-buffer-window claude-client--allowlist-buffer-name))))
          (it "renders the rule from the effective set"
            (check-that (string-match-p
                         (regexp-quote "    - Bash(git status)")
                         (with-current-buffer
                             claude-client--allowlist-buffer-name
                           (buffer-substring-no-properties
                            (point-min) (point-max)))))))
      (setenv "HOME" saved-home)
      (when (get-buffer claude-client--allowlist-buffer-name)
        (kill-buffer claude-client--allowlist-buffer-name))
      (kill-buffer buf)
      (delete-other-windows))))

;;;; Rewind (issue #77)
;;
;; The CLI has no native rewind: `--resume' reopens a session at its leaf
;; and `--fork-session' only copies the leaf, neither accepting a
;; mid-session pointer.  So the rewind is built on the store: truncate the
;; transcript at the chosen turn into a NEW file and resume that under a
;; fresh session id.  The original file is never modified.

(describe "claude-client--rewind-prompts"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--events
                (list '(:kind started)
                      '(:kind prompt :text "first question")
                      '(:kind text :text "an answer")
                      '(:kind note :text "a note, not a turn")
                      '(:kind prompt :text "second question")))
          (it "collects the conversation's own human turns in log order"
            (check (claude-client--rewind-prompts)
                   '("first question" "second question")))
          (it "ignores notes and the model's own events"
            (check (memq "a note, not a turn"
                         (claude-client--rewind-prompts))
                   nil)))
      (kill-buffer buf))))

(describe "claude-client-rewind while a turn is running"
  (let ((buf (claude-test--buffer)))
    (unwind-protect
        (with-current-buffer buf
          (setq claude-client--session-id "abc-123"
                claude-client--turn-active t)
          (it "refuses rather than forking a conversation mid-turn"
            (check (condition-case _ (progn (claude-client-rewind) nil)
                     (user-error t))
                   t)))
      (kill-buffer buf))))

(describe "claude-client-rewind outside a conversation"
  (with-temp-buffer
    (it "refuses rather than forking someone else's transcript"
      (check (condition-case _ (progn (claude-client-rewind) nil)
               (user-error t))
             t))))

;; Truncation over a synthetic transcript in a temp store: the first user
;; line is injected noise, then two genuine turns, each prompt followed by
;; an answer.  Rewinding to turn 2 cuts at that turn's own user message,
;; so its answer and everything after it go.
(describe "claude-client--rewind-fork"
  (let* ((proj (make-temp-file "claude-test-rewind-proj" t))
         (mcp-emacs-run-resume-projects-root
          (make-temp-file "claude-test-rewind-store" t))
         (dir (mcp-emacs-run-resume--store-dir proj))
         (file (expand-file-name "sess-orig.jsonl" dir))
         (fork (expand-file-name "fork-1.jsonl" dir))
         (noise "{\"type\":\"user\",\"message\":{\"content\":\"<command-message>opsx:new</command-message>\"}}\n")
         (first "{\"type\":\"user\",\"message\":{\"content\":\"first real prompt\"}}\n")
         (answer "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"first answer\"}]}}\n")
         (second "{\"type\":\"user\",\"message\":{\"content\":\"second real prompt\"}}\n")
         (tail "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"second answer\"}]}}\n")
         (launched nil))
    (make-directory dir t)
    (with-temp-file file (insert noise first answer second tail))
    (let ((original (with-temp-buffer
                      (insert-file-contents file)
                      (buffer-string))))
      (cl-letf (((symbol-function 'claude-client--rewind-launch)
                 (lambda (new-id) (setq launched new-id)))
                ((symbol-function 'claude-client--rewind-session-id)
                 (lambda () "fork-1")))
        (claude-client--rewind-fork file 2))
      (it "writes a new fork file rather than truncating in place"
        (check (file-exists-p fork) t))
      (it "leaves the original transcript byte-identical"
        (check (with-temp-buffer
                 (insert-file-contents file)
                 (buffer-string))
               original))
      (it "keeps every line through the chosen turn's user message"
        (check (with-temp-buffer
                 (insert-file-contents fork)
                 (buffer-string))
               (concat noise first answer second)))
      (it "drops the discarded turns from the fork"
        (check (with-temp-buffer
                 (insert-file-contents fork)
                 (string-match-p "second answer" (buffer-string)))
               nil))
      (it "resumes the fork under the fresh session id"
        (check launched "fork-1")))))

(describe "claude-client--rewind-launch"
  (let ((started nil))
    (cl-letf (((symbol-function 'claude-client-start)
               (lambda (prompt resume-id)
                 (setq started (list prompt resume-id)))))
      (claude-client--rewind-launch "fork-9"))
    (it "launches the fork through `claude-client-start', the shared machinery"
      (check (cadr started) "fork-9"))
    (it "sends only a short marker as the resumed prompt, not a real turn"
      (check (car started) "[rewound here]"))
    (it "carries --resume with the fork's session id in the launched command"
      (check (cadr (member "--resume" (claude-client--command "fork-9")))
             "fork-9"))))

(defconst claude-test--transcript
  (mapconcat
   'identity
   '("{\"type\":\"queue-operation\",\"operation\":\"enqueue\"}"
     "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Add a test.\"}]}}"
     "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"I'll add one.\"},{\"type\":\"tool_use\",\"name\":\"Write\",\"input\":{\"path\":\"/tmp/t\"}}]}}"
     "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"content\":\"applied\"}]}}"
     "{\"type\":\"attachment\",\"attachment\":{\"type\":\"date\"}}"
     "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Done.\"}]}}"
     "{\"type\":\"atis-latch\",\"atis\":\"\"}"
     "{\"type\":\"last-prompt\",\"lastPrompt\":\"Add a test.\"}")
   "\n")
  "A Claude Code session store: NDJSON, one object per line.

The real store interleaves bookkeeping lines (attachment, queue-operation,
atis-latch, last-prompt) with the user/assistant messages that matter.
History replay keeps only the latter.")

(defun claude-test--user-events (json-line)
  "Return history events for JSON-LINE, a store user message."
  (let ((json-object-type 'alist) (json-array-type 'list))
    (claude-client--events-for-user-message
     (alist-get 'message (json-read-from-string json-line)))))

(describe "claude-client--transcript-events"
  (let ((file (make-temp-file "claude-test-transcript" nil ".jsonl"
                              claude-test--transcript)))
    (unwind-protect
        (let ((events (claude-client--transcript-events file)))
          (it "replays prompts, prose, tool calls and results in order"
            (check (mapcar (lambda (e) (plist-get e :kind)) events)
                   '(prompt text tool-use tool-result text)))
          (it "records the human prompt"
            (check (plist-get (nth 0 events) :text) "Add a test."))
          (it "records the tool call's name"
            (check (plist-get (nth 2 events) :name) "Write"))
          (it "records the tool result"
            (check (plist-get (nth 3 events) :text) "applied")))
      (delete-file file))))

(describe "claude-client--events-for-user-message"
  (it "turns a human text block into a prompt"
    (check (claude-test--user-events
            "{\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}}")
           '((:kind prompt :text "hello"))))
  (it "skips an injected command wrapper as noise"
    (check (claude-test--user-events
            "{\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"<command-name>x</command-name>\"}]}}")
           nil))
  (it "turns a tool result into a tool-result event"
    (check (claude-test--user-events
            "{\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"applied\"}]}}")
           '((:kind tool-result :text "applied")))))


(test-helper-summary)

;;; claude-client-test.el ends here
