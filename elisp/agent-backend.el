;;; agent-backend.el --- Shared core behind the agent chat clients -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.15.2
;; Package-Requires: ((emacs "28.1"))
;; Keywords: tools
;; URL: https://github.com/gbastkowski/mcp-emacs
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Shared core behind claude-client.el and opencode-client.el (issue #41).

;;; Commentary:

;; An EIEIO base class, `agent-backend', naming what every agent chat
;; backend can do; an abnormal hook, `agent-backend-event-functions',
;; carrying the common event vocabulary both clients publish; and
;; `agent-backend-mode', a major mode with a shared, C-c-prefixed
;; keymap.  Transport, rendering, and window placement stay in the
;; per-client subclasses.
;;
;; A minimal backend implements only `agent-backend-connect',
;; `agent-backend-send', `agent-backend-interrupt',
;; `agent-backend-add-note', `agent-backend-note-policy', and
;; `agent-backend-quit'.  `agent-backend-input' -- the one verb behind
;; the input key, which sends or carries forward but never interrupts --
;; defaults to `agent-backend-send' and only needs a method where the
;; backend has to queue mid-turn text itself.
;;
;; Every optional capability has a default on the base class -- a no-op,
;; nil, or, for `agent-backend-resume' and `agent-backend-kill-agent', a
;; `user-error' -- so a minimal subclass compiles against the defaults
;; without stubs.
;;
;; `seq', `subr-x', and `tabulated-list' round out the stdlib floor for
;; the agent surface: the `seq-' functions search the spawned-agent
;; registry and the session lists, `when-let*' from `subr-x' keeps the
;; plist handling branchy code flat, and `tabulated-list-mode' backs the
;; live agent list buffer.

;;; Code:

(require 'eieio)
(require 'cl-lib)
(require 'format-spec)
(require 'org)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)

;;;; The base class

(defclass agent-backend ()
  ((note-policy
    :initarg :note-policy
    :initform :steer
    :documentation
    "How a human note written mid-turn reaches the model.
    `:steer' redirects the in-flight turn immediately; `:queue' waits
    for the turn to end on its own.  Backends may add policy values
    beyond this pair (claude-client uses `:interrupt').")
   (session-id
    :initarg :session-id
    :initform nil
    :documentation
    "Identifier of the session this backend is bound to, or nil.")
   (buffer
    :initarg :buffer
    :initform nil
    :documentation
    "The conversation buffer this backend renders into, or nil."))
  "Base class for agent chat backends (issue #41).
Only state every backend shares lives here; per-backend state stays in
the subclasses.")

;;;; The generic interface

;; The required capabilities (connect, quit, send, interrupt, add-note)
;; have no default method: calling one a subclass forgot to implement
;; fails with `cl-no-primary-method', naming the gap.

(cl-defgeneric agent-backend-connect (backend)
  "Connect BACKEND to its agent service, ready to accept prompts.")

(cl-defgeneric agent-backend-quit (backend)
  "Shut BACKEND down, releasing any process or stream it holds.")

(cl-defgeneric agent-backend-send (backend prompt)
  "Send PROMPT to BACKEND as the next turn of the conversation.")

(cl-defgeneric agent-backend-interrupt (backend)
  "Abandon the turn BACKEND is currently working on.")

(cl-defgeneric agent-backend-add-note (backend text)
  "Add TEXT as a human note to BACKEND's conversation.
When the note reaches the model is BACKEND's note policy; see the
`note-policy' slot and `agent-backend-note-policy'.")

(cl-defgeneric agent-backend-note-policy (backend)
  "Return BACKEND's note delivery policy (`:steer' or `:queue').")

(cl-defgeneric agent-backend-input (backend text)
  "Give TEXT to BACKEND, whether or not a turn is running.
The one verb for \"here is what I want to say\": it sends when the
conversation is idle and carries the text into the next turn when one is
in flight, and it never abandons work in progress -- that is
`agent-backend-interrupt', asked for explicitly.

Backends that can accept text mid-turn without local state (opencode
queues server-side) need no method; the default routes to
`agent-backend-send'.")

(cl-defgeneric agent-backend-reply-permission (backend request-id decision)
  "Reply DECISION to BACKEND's permission request REQUEST-ID.
Optional: backends without a permission gate inherit the no-op
default.")

(cl-defgeneric agent-backend-reply-question (backend request-id answer)
  "Reply ANSWER to BACKEND's question request REQUEST-ID.
Optional: backends without a question gate inherit the no-op
default.")

(cl-defgeneric agent-backend-list-sessions (backend)
  "Return the sessions BACKEND's service knows about, as a list.
Optional: the default returns nil.")

(cl-defgeneric agent-backend-resume (backend session)
  "Reopen the past SESSION in BACKEND.
Optional: the default signals a `user-error' explaining the backend
cannot resume.")

(cl-defgeneric agent-backend-seed-history (backend)
  "Seed BACKEND's conversation model from its stored history.
Optional: the default is a no-op.")

(cl-defgeneric agent-backend-project-root (backend)
  "Return the project root BACKEND works in, or nil.
Optional: the default returns nil.")

(cl-defgeneric agent-backend-turn-state (backend)
  "Return BACKEND's conversation turn state: `working', `idle', or `finished'.
Read the backend's buffer, never the process alone: a long-lived process
that already emitted its result is idle, not working (issue #76).  The
default is `finished', so a backend that tracks no turn state never
over-claims.")

(cl-defgeneric agent-backend-turn-elapsed (backend)
  "Return the seconds BACKEND's current turn has been running, or nil.
Non-nil only while BACKEND's state is `working'.  The default is nil, so
a backend that tracks no turn state never fabricates an elapsed time
\(issue #76).")

(cl-defgeneric agent-backend-render (backend)
  "Re-render BACKEND's conversation buffer.
Optional: the default is a no-op.  Publishing events (see
`agent-backend--publish') is decoupled from rendering; a backend may
render by other means.")

(cl-defgeneric agent-backend-mention (backend text)
  "Offer TEXT to BACKEND's conversation without sending a turn.
A reference to what the human is looking at -- see
`agent-backend-selection-reference' -- handed over for the model to pick
up on its next turn, so the human can keep composing around it (issue
#56).

Deliberately not `agent-backend-send': mentioning is *not* a turn.  The
eat runner could do this by typing into a live TUI input line, which the
API-driven clients have no equivalent of -- they submit a turn or
nothing.  So each backend decides where unsent text goes; the default
routes it through `agent-backend-add-note', which is exactly the
existing \"human said something, deliver it with the next turn\"
channel.")

(cl-defgeneric agent-backend-query (backend prompt callback)
  "Answer PROMPT once, outside any session, and call CALLBACK with the text.
For asking a question when no conversation is live -- the answer goes
wherever the caller puts it, not into a conversation log, and no session
state is created.

How a backend manages that is its own business: `claude' shells out to
its one-shot CLI mode (`claude -p'), while opencode -- session-only over
HTTP -- opens a session, asks, and deletes it, so the effect is one-shot
even though the transport is not.  The default refuses, naming the
backend, so a backend that can do neither says so rather than pretending
\(issue #56).  CALLBACK is called with the answer text, on success only.")

(cl-defgeneric agent-backend-kill-agent (backend agent)
  "Ask BACKEND to stop the background AGENT.
Optional: the default signals a `user-error' explaining BACKEND cannot
stop a single background agent, so the intent is raised honestly even
where no backend honours it.")

;;;; Default implementations

(cl-defmethod agent-backend-input ((backend agent-backend) text)
  "Default input: hand TEXT to BACKEND as an ordinary turn.
Correct for any backend whose service accepts text while a turn runs, so
only backends that have to queue locally override this."
  (agent-backend-send backend text))

(cl-defmethod agent-backend-note-policy ((backend agent-backend))
  "Return BACKEND's note delivery policy."
  (oref backend note-policy))

(cl-defmethod agent-backend-reply-permission
  ((backend agent-backend) request-id decision)
  "No-op default: BACKEND has no permission gate."
  (ignore backend request-id decision)
  nil)

(cl-defmethod agent-backend-reply-question
  ((backend agent-backend) request-id answer)
  "No-op default: BACKEND has no question gate."
  (ignore backend request-id answer)
  nil)

(cl-defmethod agent-backend-list-sessions ((backend agent-backend))
  "Default session list: none."
  (ignore backend)
  nil)

(cl-defmethod agent-backend-resume ((backend agent-backend) session)
  "Default resume: refuse."
  (ignore backend session)
  (user-error "This agent backend cannot resume past sessions"))

(cl-defmethod agent-backend-kill-agent ((backend agent-backend) agent)
  "Default kill: refuse, since BACKEND cannot stop a single background agent.
A backend that can stop one subagent without its parent turn overrides
this; a backend that cannot says so rather than silently doing nothing."
  (ignore agent)
  (user-error "%s cannot stop a single background agent"
              (or (eieio-object-class-name backend) "This agent backend")))

(cl-defmethod agent-backend-seed-history ((backend agent-backend))
  "No-op default: BACKEND has no stored history to seed from."
  (ignore backend)
  nil)

(cl-defmethod agent-backend-project-root ((backend agent-backend))
  "Default project root: none known."
  (ignore backend)
  nil)

(cl-defmethod agent-backend-turn-state ((backend agent-backend))
  "Default turn state: `finished', never over-claiming."
  (ignore backend)
  'finished)

(cl-defmethod agent-backend-turn-elapsed ((backend agent-backend))
  "Default elapsed time: nil, since the default state is `finished'."
  (ignore backend)
  nil)

(cl-defmethod agent-backend-render ((backend agent-backend))
  "No-op default: BACKEND renders by other means, or not at all."
  (ignore backend)
  nil)

(cl-defmethod agent-backend-query ((backend agent-backend) prompt callback)
  "Default query: refuse, since BACKEND has no session-less mode."
  (ignore prompt callback)
  (user-error "%s cannot answer without a live session"
              (or (eieio-object-class-name backend) "This agent backend")))

(cl-defmethod agent-backend-mention ((backend agent-backend) text)
  "Default mention: hand TEXT to BACKEND as a human note.
Notes already mean \"the human said this; deliver it with the next
turn\", which is what a mention needs -- so every backend gets a working
mention from its `agent-backend-add-note' without implementing anything
new.  A backend with a real editable prompt line should override this to
insert there instead."
  (agent-backend-add-note backend text))

;;;; Events

(defvar agent-backend-event-functions nil
  "Abnormal hook run with (BUFFER EVENT) for every backend event.
EVENT is a plist whose `:kind' is one of:

  `started'            session begun; :session and maybe :model
  `prompt'             a prompt was sent; :text
  `text'               assistant prose; :text
  `tool-use'           a tool call; :name and :input
  `tool-result'        a tool's answer; :text
  `finished'           the turn ended; :subtype
  `interrupted'        the turn was abandoned on purpose
  `note'               a human note; :text and :pending
  `notes-delivered'    queued notes reached the model; :notes
  `note-dropped'       a queued note was dropped; :text
  `resumed'            a past session was reopened; :session
  `permission-request' the backend asks for a decision
  `question-request'   the backend asks a question
  `error'              something failed; :text
  `agent-started'      a background agent was spawned; :agent, :name, :task
  `agent-update'       a background agent's output; :agent and :text
  `agent-finished'     a background agent's result; :agent, :status, :result
  `agent-killed'       a background agent was stopped; :agent

Backends may emit kinds beyond this list; subscribers MUST ignore
unknown kinds (guard their own `pcase' with a catch-all), so a
publisher never has to know who is listening.")

(defun agent-backend--publish (buffer event)
  "Publish EVENT for BUFFER to `agent-backend-event-functions'.
Publishing is decoupled from rendering: this only notifies subscribers
and never touches BUFFER's contents or display.  Every event is a
turn-state transition, so the mode line is forced to refresh and the
standing indicator follows the log; also because a publish can arrive on
a request or process path from any buffer, and the conversation may be
shown in another window (issue #76)."
  (run-hook-with-args 'agent-backend-event-functions buffer event)
  (force-mode-line-update t))

;;;; Background agents (issue #74)

;; A turn can fan out to several background agents, and nothing on the
;; seam used to say so: the fan-out shows up only as a spawn-tool call
;; by the main agent.  This module derives the agents a conversation
;; spawned from the `tool-use'/`tool-result' events it already publishes
;; (see `agent-backend-spawn-tool-names'), keeps a buffer-local registry
;; of them, isolates each one's output in its own buffer, and offers a
;; live list over the registry.

(defcustom agent-backend-spawn-tool-names '("task" "delegate_task" "developer" "subagent")
  "Tool names whose calls fan out to a background agent.
A `tool-use' event whose `:name' is in this list opens a running entry in
the conversation's spawned-agent registry (see `agent-backend--track-agent');
its `tool-result' closes it.  Defaults to the names the bundled clients
use to spawn agents; extend for other fan-out tools."
  :type '(repeat string)
  :group 'agent-backend)

(defvar-local agent-backend--spawned-agents nil
  "Background agents this conversation spawned, oldest first.
Each entry is a plist with `:agent' (identity), `:name' (the spawn tool),
`:task' (the tool input), `:status' (`running', `done', or `failed'),
`:buffer' (the agent's isolated output buffer), `:started'/`:finished'
timestamps, and `:result' once the agent is closed.  Buffer-local on
purpose: every conversation keeps only the agents it spawned, with no
global session store -- the same no-registry stance
`agent-session-overview' takes for sessions.")

(defvar-local agent-backend--agent-counter 0
  "Counter naming this conversation's next spawned agent (`agent-1', ...).")

(defun agent-backend--find-agent-entry (buffer id)
  "Return BUFFER's registry entry for agent ID, or nil."
  (with-current-buffer buffer
    (seq-find (lambda (entry) (equal (plist-get entry :agent) id))
              agent-backend--spawned-agents)))

(defun agent-backend--running-agent-for-result (buffer event)
  "Return the running agent in BUFFER that EVENT's result closes, or nil.
When EVENT carries the spawn tool's `:name', a running agent spawned by
that tool is preferred; otherwise, or among several of the same name, the
oldest running agent wins -- tool results arrive on the seam in the order
the tools were called, so FIFO is the honest attribution."
  (let ((name (plist-get event :name)))
    (with-current-buffer buffer
      (or (and name
               (seq-find (lambda (entry)
                           (and (eq (plist-get entry :status) 'running)
                                (equal (plist-get entry :name) name)))
                         agent-backend--spawned-agents))
          (seq-find (lambda (entry) (eq (plist-get entry :status) 'running))
                    agent-backend--spawned-agents)))))

(defun agent-backend--agent-append-output (entry text)
  "Append TEXT to ENTRY's isolated output buffer."
  (when text
    (let ((buffer (plist-get entry :buffer)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (save-excursion
            (goto-char (point-max))
            (unless (bobp) (insert "\n"))
            (insert text)))))))

(defun agent-backend--agent-open (buffer event)
  "Open a running agent in BUFFER's registry from spawn tool-use EVENT.
Records the agent with its task and an isolated output buffer seeded with
that task, then publishes `agent-started' so subscribers see the fan-out.
A repeat `tool-use' for the same spawn tool and task -- opencode streams a
tool part across states and re-publishes each update -- is the same
sighting, not a second agent, so it opens nothing new."
  (let* ((name (plist-get event :name))
         (task (plist-get event :input)))
    (when (with-current-buffer buffer
            (not (seq-find (lambda (entry)
                             (and (eq (plist-get entry :status) 'running)
                                  (equal (plist-get entry :name) name)
                                  (equal (plist-get entry :task) task)))
                           agent-backend--spawned-agents)))
      (let* ((id (with-current-buffer buffer
                   (setq agent-backend--agent-counter
                         (1+ agent-backend--agent-counter))
                   (format "agent-%d" agent-backend--agent-counter)))
             (output-buffer (generate-new-buffer (format "*agent:%s*" id))))
        (with-current-buffer output-buffer
          (insert (format "Task: %S\n\n" task)))
        (with-current-buffer buffer
          (setq agent-backend--spawned-agents
                (append agent-backend--spawned-agents
                        (list (list :agent id :name name :task task
                                    :status 'running :buffer output-buffer
                                    :started (current-time) :finished nil)))))
        (agent-backend--publish
         buffer (list :kind 'agent-started :agent id :name name :task task))))))

(defun agent-backend--agent-close (buffer entry event)
  "Close ENTRY in BUFFER's registry from its tool-result EVENT.
The status is `failed' when EVENT says so, else `done'; the result text
(empty when the event carries none) is recorded in the entry, appended to
the agent's output buffer, and published as `agent-finished'."
  (let* ((id (plist-get entry :agent))
         (status (if (eq (plist-get event :status) 'failed) 'failed 'done))
         (result (or (plist-get event :text) "")))
    (with-current-buffer buffer
      (setq agent-backend--spawned-agents
            (mapcar (lambda (e)
                      (if (equal (plist-get e :agent) id)
                          (plist-put (plist-put (plist-put e :status status)
                                                :finished (current-time))
                                     :result result)
                        e))
                    agent-backend--spawned-agents)))
    (agent-backend--agent-append-output entry (format "\n[%s]\n%s" status result))
    (agent-backend--publish
     buffer (list :kind 'agent-finished :agent id :status status :result result))))

(defun agent-backend--agent-update (buffer event)
  "Forward agent-update EVENT into its agent's isolated output buffer."
  (when-let* ((id (plist-get event :agent))
              (entry (agent-backend--find-agent-entry buffer id)))
    (agent-backend--agent-append-output entry (plist-get event :text))))

(defun agent-backend--agent-killed (buffer event)
  "Forward agent-killed EVENT into its agent's entry and output buffer.
The registry keeps only `running', `done', and `failed' statuses, so a
stopped agent is recorded as `failed': it did not complete its task."
  (when-let* ((id (plist-get event :agent))
              (entry (agent-backend--find-agent-entry buffer id)))
    (agent-backend--agent-append-output entry (plist-get event :text))
    (with-current-buffer buffer
      (setq agent-backend--spawned-agents
            (mapcar (lambda (e)
                      (if (equal (plist-get e :agent) id)
                          (plist-put (plist-put e :status 'failed)
                                     :finished (current-time))
                        e))
                    agent-backend--spawned-agents)))))

(defun agent-backend--track-agent (buffer event)
  "Keep BUFFER's spawned-agent registry in step with EVENT.
Subscriber for `agent-backend-event-functions': a spawn tool's
`tool-use' opens a running agent (publishing `agent-started'), the
matching `tool-result' closes it `done'/`failed' (publishing
`agent-finished'), and `agent-update'/`agent-killed' events are forwarded
into their agent's isolated output buffer.  Unknown kinds are ignored, as
every subscriber must."
  (when (buffer-live-p buffer)
    (pcase (plist-get event :kind)
      ('tool-use
       (when (member (plist-get event :name) agent-backend-spawn-tool-names)
         (agent-backend--agent-open buffer event)))
      ('tool-result
       (when-let* ((entry (agent-backend--running-agent-for-result buffer event)))
         (agent-backend--agent-close buffer entry event)))
      ('agent-update (agent-backend--agent-update buffer event))
      ('agent-killed (agent-backend--agent-killed buffer event))
      (_ nil))))

;;;;; The agent list

(defcustom agent-backend-agent-list-buffer-name "*ai-agents*"
  "Name of the spawned-agent list buffer."
  :type 'string
  :group 'agent-backend)

(defvar-local agent-backend--agent-list-conversation nil
  "Conversation buffer whose spawned agents this list buffer shows.")

(defconst agent-backend--agent-list-help-buffer-name "*ai-agents help*"
  "Name of the buffer `agent-backend-agent-list-help' writes to.")

(defconst agent-backend--agent-list-help
  '(("RET" "visit the agent's output")
    ("k"   "ask the backend to stop the agent")
    ("g"   "refresh")
    ("?"   "toggle this help")
    ("q"   "bury the list"))
  "The bindings, as (KEY DESCRIPTION).
One list drives the mode-line hint, the `?' buffer, and the keymap, so a
new action cannot be documented in one place and missing from another.")

(defun agent-backend--agent-list-entries (conversation)
  "Return `tabulated-list-entries' for CONVERSATION's spawned agents."
  (mapcar (lambda (entry)
            (list (list :conversation conversation :entry entry)
                  (vector (plist-get entry :agent)
                          (symbol-name (plist-get entry :status))
                          (prin1-to-string (plist-get entry :task)))))
          (with-current-buffer conversation
            agent-backend--spawned-agents)))

(defun agent-backend--agent-list-refresh ()
  "Recompute the list's rows from its conversation's registry.
Installed as this buffer's `tabulated-list-revert-hook', so `g' works."
  (when (buffer-live-p agent-backend--agent-list-conversation)
    (setq tabulated-list-entries
          (agent-backend--agent-list-entries
           agent-backend--agent-list-conversation))))

(defun agent-backend--agent-list-key-hint ()
  "Return the persistent key hint, naming each key."
  (mapconcat (lambda (binding)
               (propertize (car binding) 'face 'help-key-binding))
             agent-backend--agent-list-help
             "  "))

(defun agent-backend--agent-list-entry-at-point ()
  "Return the agent entry on the current line, or signal."
  (or (tabulated-list-get-id)
      (user-error "No agent on this line")))

(defun agent-backend-agent-list-visit ()
  "Open the output buffer of the agent on the current line."
  (interactive)
  (let* ((entry (plist-get (agent-backend--agent-list-entry-at-point) :entry))
         (buffer (plist-get entry :buffer)))
    (unless (buffer-live-p buffer)
      (user-error "That agent's output buffer is gone"))
    (pop-to-buffer buffer)))

(defun agent-backend-agent-list-kill ()
  "Ask the backend to stop the agent on the current line.
A backend that cannot stop a single background agent says so in the echo
area rather than failing silently."
  (interactive)
  (let* ((row (agent-backend--agent-list-entry-at-point))
         (entry (plist-get row :entry))
         (conversation (plist-get row :conversation)))
    (unless (buffer-live-p conversation)
      (user-error "That conversation is gone"))
    (condition-case err
        (agent-backend-kill-agent
         (buffer-local-value 'agent-backend--instance conversation)
         (plist-get entry :agent))
      (user-error (message "%s" (error-message-string err))))))

(defun agent-backend-agent-list-help ()
  "Toggle the help describing the agent list's keys."
  (interactive)
  (if-let* ((window (get-buffer-window agent-backend--agent-list-help-buffer-name)))
      (progn (unless (ignore-errors (delete-window window) t)
               (quit-window nil window))
             (bury-buffer agent-backend--agent-list-help-buffer-name))
    (with-help-window agent-backend--agent-list-help-buffer-name
      (princ "AI agent list\n\n")
      (princ "The background agents this conversation spawned, kept live.\n\n")
      (dolist (binding agent-backend--agent-list-help)
        (princ (format "  %-5s %s\n" (car binding) (cadr binding))))
      (princ "\nEach agent's output lives in its own buffer: the task it was\n")
      (princ "asked to do, then the updates and result attributed to it.\n"))
    (when-let* ((window (get-buffer-window agent-backend--agent-list-help-buffer-name)))
      (fit-window-to-buffer window))))

(defvar agent-backend-agent-list-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'agent-backend-agent-list-visit)
    (define-key map (kbd "k") #'agent-backend-agent-list-kill)
    (define-key map (kbd "?") #'agent-backend-agent-list-help)
    map)
  "Keymap for `agent-backend-agent-list-mode'.
`g' (revert) and `q' (bury) come from `tabulated-list-mode'.")

(define-derived-mode agent-backend-agent-list-mode tabulated-list-mode "ai-agents"
  "Major mode listing the background agents a conversation spawned."
  (setq tabulated-list-format
        [("Agent" 12 t)
         ("Status" 10 t)
         ("Task" 40 t)])
  (setq tabulated-list-padding 2)
  (setq tabulated-list-sort-key '("Agent" . nil))
  ;; The column headers keep the header-line -- only `tabulated-list-print'
  ;; aligns them with the data.  The key hint goes in the mode line instead,
  ;; as with `agent-session-overview-mode'.
  (setq mode-line-format
        (append mode-line-format
                '("  " (:eval (agent-backend--agent-list-key-hint)))))
  (add-hook 'tabulated-list-revert-hook #'agent-backend--agent-list-refresh nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun agent-backend-agent-list ()
  "List the background agents of the current conversation.
Shows each spawned agent's identity, status, and task; RET visits an
agent's isolated output, `k' asks the backend to stop it, `?' shows the
keys, `g' refreshes.  The list is live: it re-renders from
`agent-backend-event-functions' when a listed agent is spawned, finishes,
or fails, so a result is visible without a manual refresh."
  (interactive)
  (let* ((conversation (if (buffer-local-value 'agent-backend--instance (current-buffer))
                           (current-buffer)
                         (agent-backend--resolve-conversation)))
         (buffer (get-buffer-create agent-backend-agent-list-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'agent-backend-agent-list-mode)
        (agent-backend-agent-list-mode))
      (setq-local agent-backend--agent-list-conversation conversation)
      (agent-backend--agent-list-refresh)
      (tabulated-list-print)
      (when (null tabulated-list-entries)
        (let ((inhibit-read-only t))
          (save-excursion
            (goto-char (point-max))
            (insert "\n  No spawned agents in this conversation.  Press ? for help.\n")))))
    (pop-to-buffer buffer)))

(defun agent-backend--agent-list-on-event (buffer event)
  "Re-render the agent list when EVENT changes one of its conversation's agents.
Errors are swallowed on purpose: this runs on
`agent-backend-event-functions', inside the publishing session's own call
stack, so a rendering failure here must not reach that session."
  (when (memq (plist-get event :kind)
              '(agent-started agent-update agent-finished agent-killed))
    (when-let* ((list-buffer (get-buffer agent-backend-agent-list-buffer-name)))
      (when (eq (buffer-local-value 'agent-backend--agent-list-conversation list-buffer)
                buffer)
        (condition-case err
            (with-current-buffer list-buffer
              (let ((point (point)))
                (agent-backend--agent-list-refresh)
                (tabulated-list-print)
                (goto-char (min point (point-max)))))
          (error
           (message "agent-backend-agent-list: render failed: %s"
                    (error-message-string err))))))))

(add-hook 'agent-backend-event-functions #'agent-backend--track-agent)
(add-hook 'agent-backend-event-functions #'agent-backend--agent-list-on-event)

;;;; Sharing what the human is looking at

;; Declared here rather than where `project' is required: this file must
;; byte-compile standalone, and `project' is only consulted when present.
(declare-function project-root "project" (project))

(defvar-local agent-backend--instance nil
  "The `agent-backend' instance driving this buffer.
The derived client mode sets it with `setq-local' when it creates its
conversation buffer.  Defined before its users below, which scan for it
across buffers to find a conversation to talk to.")

(defun agent-backend--current-project-root ()
  "Return the current project root, or the buffer's directory as a fallback."
  (or (when (and (featurep 'project) (fboundp 'project-current))
        (when-let* ((proj (project-current nil)))
          (expand-file-name (project-root proj))))
      (expand-file-name default-directory)))

(defun agent-backend-selection-reference ()
  "Return a reference to the current selection, for embedding in a prompt.
In a file-visiting buffer, an at-mention of the project-relative path
with the active region's line span (or the line at point with no region)
-- a pointer the agent can read for itself, which beats pasting the text
and stays right if the file moves on.  Otherwise the selected text
verbatim, since there is no path to point at.

Generalised out of `mcp-emacs-run--selection-reference' (issue #56): the
verb belongs to every backend, not to the terminal runner that happened
to implement it first."
  (let* ((beg (if (use-region-p) (region-beginning) (point)))
         (end (if (use-region-p) (region-end) (point)))
         (file (buffer-file-name)))
    (if file
        (let* ((root (agent-backend--current-project-root))
               (rel (file-relative-name file root))
               (start-line (line-number-at-pos beg))
               ;; A region ending at column 0 covers up to the previous line.
               (end-line (line-number-at-pos (if (and (use-region-p) (> end beg)
                                                      (save-excursion
                                                        (goto-char end) (bolp)))
                                                 (1- end)
                                               end))))
          (if (and (use-region-p) (/= start-line end-line))
              (format "@%s:%d-%d" rel start-line end-line)
            (format "@%s:%d" rel start-line)))
      (if (use-region-p)
          (buffer-substring-no-properties beg end)
        (buffer-substring-no-properties (line-beginning-position)
                                        (line-end-position))))))

(defun agent-backend--conversation-buffers ()
  "Return every live conversation buffer, across all backends.
A `buffer-list' scan for a buffer-local `agent-backend--instance' -- no
registry, and nothing per-backend to keep in step, the same choice
`agent-session-overview--sessions' makes.  Any client that sets the
instance is found for free."
  (seq-filter (lambda (buffer)
                (buffer-local-value 'agent-backend--instance buffer))
              (buffer-list)))

(defun agent-backend--resolve-conversation ()
  "Return the conversation buffer to receive what the human is sharing.
Candidates are ranked in tiers and the first non-empty tier wins:

  1. same project as the current buffer, and visible in a window
  2. same project, hidden
  3. any project, visible
  4. any project, hidden

Visible beats hidden because a conversation on screen is the one being
worked with; same-project beats other projects because that is what the
selection is about.  With several candidates in the winning tier, ask.
Generalised from `mcp-emacs-run--resolve-session' (issue #56), which
ranks the same way over eat buffers only."
  (let ((all (agent-backend--conversation-buffers)))
    (unless all
      (user-error "No live agent conversation; start one with `agent-backend-start'"))
    (let* ((root (agent-backend--current-project-root))
           (visible (lambda (buffer) (get-buffer-window buffer t)))
           (same (seq-filter
                  (lambda (buffer)
                    (equal (expand-file-name
                            (buffer-local-value 'default-directory buffer))
                           root))
                  all))
           (tiers (list (seq-filter visible same)
                        (seq-remove visible same)
                        (seq-filter visible all)
                        (seq-remove visible all)))
           (tier (seq-find #'identity tiers)))
      (if (cdr tier)
          (get-buffer
           (completing-read "Conversation: " (mapcar #'buffer-name tier)
                            nil t))
        (car tier)))))

;;;###autoload
(defun agent-backend-mention-selection ()
  "Share what you are looking at with the current agent conversation.
Sends a reference to the active region (or the line at point) -- see
`agent-backend-selection-reference' -- to the conversation resolved by
`agent-backend--resolve-conversation', without submitting a turn.  Run
this from the code buffer, not the conversation.

Requires a live conversation; it does not start one.  Replaces
`mcp-emacs-run-mention-selection', which only ever worked for the eat
runner (issue #56)."
  (interactive)
  (let ((reference (agent-backend-selection-reference))
        (buffer (agent-backend--resolve-conversation)))
    (with-current-buffer buffer
      (agent-backend-mention agent-backend--instance reference))
    (message "Shared %s with %s" reference (buffer-name buffer))))

(defun agent-backend--visible-conversation ()
  "Return a conversation buffer shown in some window, or nil.
Unlike `agent-backend--resolve-conversation' this never signals and never
prompts: callers that have a fallback need to *ask* whether a
conversation is on screen, not to be stopped when none is.  Same-project
first, since that is what the code in front of you is about."
  (let* ((root (agent-backend--current-project-root))
         (shown (seq-filter (lambda (buffer) (get-buffer-window buffer t))
                            (agent-backend--conversation-buffers)))
         (same (seq-filter
                (lambda (buffer)
                  (equal (expand-file-name
                          (buffer-local-value 'default-directory buffer))
                         root))
                shown)))
    (or (car same) (car shown))))

(defcustom agent-backend-explain-prompt "explain %s"
  "Prompt template for `agent-backend-explain-selection'.
The `%s' is replaced with the selection reference.  A template because
what you want explained about a span of code is a matter of taste, and
the reference is the only part that has to be there."
  :type 'string
  :group 'agent-backend)

(defcustom agent-backend-explain-route 'session-first
  "Where `agent-backend-explain-selection' sends its request.

`session-first' asks in a conversation that is on screen, and falls back
to a one-shot query when none is.  The default because \"explain this\"
usually *is* part of the current work -- the model already has the
context, and the answer belongs in the log with everything else.

`one-shot' always asks outside any session, even with a conversation
open.  Choose this when explaining things turns out to pollute the
conversation: a dozen asides about unrelated code push the actual work
out of the model's context and clutter the transcript.

`session-only' asks in a visible conversation and refuses otherwise,
for never spending a separate call."
  :type '(choice (const :tag "Ask in a visible session, else one-shot" session-first)
                 (const :tag "Always ask outside a session" one-shot)
                 (const :tag "Only ask in a visible session" session-only))
  :group 'agent-backend)

;;;###autoload
(defun agent-backend-explain-selection ()
  "Explain the active region (or the line at point).
Where the request goes is `agent-backend-explain-route': by default a
conversation that is on screen, since \"explain this\" is usually part of
the work already in that context, falling back to a one-shot query when
none is visible.  Asked in a session the answer lands in the log and can
be followed up on; asked one-shot it is rendered in the popup output
window near the code, and no session state is touched."
  (interactive)
  (let ((reference (agent-backend-selection-reference)))
    (agent-backend--route-selection-prompt
     (format agent-backend-explain-prompt reference) reference "Explaining" "explain")))

(defcustom agent-backend-ask-prompt "%q\n\n%r"
  "Prompt template for `agent-backend-ask-about-selection'.
`%q' is replaced with the question you type and `%r' with the selection
reference; `%%' is a literal percent sign.  The default puts the question
first, so it becomes the prompt's headline in the conversation."
  :type 'string
  :group 'agent-backend)

(defvar agent-backend--ask-history nil
  "Minibuffer history of questions asked about a selection.")

;;;###autoload
(defun agent-backend-ask-about-selection (question)
  "Ask QUESTION about the active region (or the line at point).
Like `agent-backend-explain-selection', but you type the question; it is
combined with the selection reference by `agent-backend-ask-prompt' and
routed the same way, following `agent-backend-explain-route'."
  (interactive
   (list (read-string (format "Ask about %s: " (agent-backend-selection-reference))
                      nil 'agent-backend--ask-history)))
  (when (string-blank-p question)
    (user-error "No question given"))
  (let ((reference (agent-backend-selection-reference)))
    (agent-backend--route-selection-prompt
     (format-spec agent-backend-ask-prompt `((?q . ,(string-trim question)) (?r . ,reference)))
     reference "Asking about" "ask")))

(defun agent-backend--route-selection-prompt (prompt reference verb kind)
  "Send PROMPT about REFERENCE where `agent-backend-explain-route' says.
VERB starts the confirmation message; KIND names the popup used for a
one-shot answer."
  (let ((visible (and (memq agent-backend-explain-route
                             '(session-first session-only))
                       (agent-backend--visible-conversation))))
    (cond
     (visible
      (with-current-buffer visible
        (agent-backend-send agent-backend--instance prompt)
        (message "%s %s in %s" verb reference (buffer-name visible))))
     ((eq agent-backend-explain-route 'session-only)
      (user-error "No visible conversation to ask in (see `agent-backend-explain-route')"))
     (t
      (require 'mcp-emacs-run)
      (mcp-emacs-popup-show "Working…" kind)
      (agent-backend-query
       (agent-backend--query-backend) prompt
       (lambda (output) (mcp-emacs-popup-show output kind)))))))

(defun agent-backend--query-backend ()
  "Return a backend instance to answer a session-less query.
Built from `agent-backend-preference' rather than taken from a
conversation, because the no-conversation case is exactly when there is
none to take it from."
  (if (agent-backend-prefer-opencode-p)
      (progn (require 'opencode-client nil t)
             (make-instance 'opencode-client-backend))
    (require 'claude-client nil t)
    (make-instance 'claude-client-backend)))

;;;; Turn-state mode-line indicator (issue #76)

(defcustom agent-backend-animate-mode-line t
  "Show an animated spinner beside the mode-line state while working.
The animation indicates activity, not progress or incoming output.
Idle and disconnected conversations do not animate."
  :type 'boolean
  :group 'agent-backend)

(defconst agent-backend--spinner-frames
  ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]
  "Frames of the working-state mode-line spinner.")

(defvar-local agent-backend--spinner-frame 0
  "Current frame index of this conversation's mode-line spinner.")

(defvar-local agent-backend--spinner-timer nil
  "Animation timer for this conversation, or nil when not working.")

(defun agent-backend--stop-spinner ()
  "Cancel this conversation's animation timer and reset its frame."
  (when (timerp agent-backend--spinner-timer)
    (cancel-timer agent-backend--spinner-timer))
  (setq agent-backend--spinner-timer nil
        agent-backend--spinner-frame 0))

(defun agent-backend--spinner-tick (buffer)
  "Advance BUFFER's activity spinner without changing conversation text."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (and agent-backend-animate-mode-line
               agent-backend--instance
               (eq (agent-backend-turn-state agent-backend--instance) 'working))
          (setq agent-backend--spinner-frame
                (mod (1+ agent-backend--spinner-frame)
                     (length agent-backend--spinner-frames)))
        (agent-backend--stop-spinner))
      (force-mode-line-update t))))

(defun agent-backend--sync-spinner (buffer _event)
  "Start or stop BUFFER's spinner according to its observed execution state.
_EVENT is the published backend event; output alone never implies work."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (derived-mode-p 'agent-backend-mode)
        (if (and agent-backend-animate-mode-line
                 agent-backend--instance
                 (eq (agent-backend-turn-state agent-backend--instance) 'working))
            (unless (timerp agent-backend--spinner-timer)
              (add-hook 'kill-buffer-hook #'agent-backend--stop-spinner nil t)
              (add-hook 'change-major-mode-hook #'agent-backend--stop-spinner nil t)
              (setq agent-backend--spinner-timer
                    (run-at-time 0.15 0.15 #'agent-backend--spinner-tick buffer)))
          (agent-backend--stop-spinner))))))

(add-hook 'agent-backend-event-functions #'agent-backend--sync-spinner)

(defun agent-backend--format-elapsed (seconds)
  "Format SECONDS as M:SS for the turn-state mode-line indicator.
A turn that has run eight minutes reads differently from one that has
run eight seconds, so the elapsed time earns two digits for the seconds."
  (let ((total (truncate seconds)))
    (format "%d:%02d" (/ total 60) (mod total 60))))

(defun agent-backend--turn-mode-line (backend)
  "Return the mode-line turn-state indicator for BACKEND's conversation.
An activity spinner and \"working M:SS\" while a turn is in flight,
\"idle\" when BACKEND's
process is alive but no turn is running, and \"finished\" otherwise.  A
nil BACKEND -- no instance in the buffer -- reads `finished', so a
conversation buffer with nothing driving it never over-claims."
  (if (null backend)
      "finished"
    (pcase (agent-backend-turn-state backend)
      ('working (concat
                 (when agent-backend-animate-mode-line
                   (concat (aref agent-backend--spinner-frames
                                 agent-backend--spinner-frame) " "))
                 (format "working %s"
                         (agent-backend--format-elapsed
                          (or (agent-backend-turn-elapsed backend) 0)))))
      ('idle "idle")
      ('finished "finished"))))

(defun agent-backend--install-turn-mode-line ()
  "Place this conversation's state before any right-aligned mode-line layout.
Doom and other full-width layouts can clip indicators appended after them.
Remove an existing state slot first so live upgrades do not duplicate it."
  (let ((slot '(:eval (agent-backend--turn-mode-line agent-backend--instance))))
    (setq-local mode-line-format
                (cons slot (remove slot mode-line-format)))))

;;;; Major mode

(defun agent-backend-send-command (prompt)
  "Send PROMPT to this buffer's backend."
  (interactive "sPrompt: ")
  (unless agent-backend--instance
    (user-error "No agent backend in this buffer"))
  (agent-backend-send agent-backend--instance prompt))

(defun agent-backend-interrupt-command ()
  "Abandon the turn this buffer's backend is working on."
  (interactive)
  (unless agent-backend--instance
    (user-error "No agent backend in this buffer"))
  (agent-backend-interrupt agent-backend--instance))

(defun agent-backend-add-note-command (text)
  "Add TEXT as a human note to this buffer's conversation.
Kept as a command for callers that mean a note specifically -- the MCP
surface and mentions -- while the key belongs to
`agent-backend-input-command' (issue #69)."
  (interactive "sNote: ")
  (unless agent-backend--instance
    (user-error "No agent backend in this buffer"))
  (agent-backend-add-note agent-backend--instance text))

(defun agent-backend-input-command (text)
  "Give TEXT to this buffer's conversation, running or not.
The one input verb: `agent-backend-input' sends it when the conversation
is idle and carries it into the next turn when one is in flight.  It
never interrupts; `agent-backend-interrupt-command' does that when it is
what you mean."
  (interactive "sInput: ")
  (unless agent-backend--instance
    (user-error "No agent backend in this buffer"))
  (agent-backend-input agent-backend--instance text))

(defun agent-backend-quit-command ()
  "Shut down this buffer's backend."
  (interactive)
  (unless agent-backend--instance
    (user-error "No agent backend in this buffer"))
  (agent-backend-quit agent-backend--instance))

(defun agent-backend-resume-command (session)
  "Reopen the past SESSION through this buffer's backend."
  (interactive (list (read-string "Session: ")))
  (unless agent-backend--instance
    (user-error "No agent backend in this buffer"))
  (agent-backend-resume agent-backend--instance session))

(defvar agent-backend-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-s") #'agent-backend-input-command)
    (define-key map (kbd "C-c C-i") #'agent-backend-interrupt-command)
    (define-key map (kbd "C-c C-q") #'agent-backend-quit-command)
    (define-key map (kbd "C-c C-r") #'agent-backend-resume-command)
    map)
  "Keymap for `agent-backend-mode'.
The shared, C-c-prefixed vocabulary; per-backend extra keys stay in the
derived mode maps (claude-client-mode-map, opencode-client-mode-map).

There is deliberately no note key: `C-c C-s' takes whatever you have to
say whether or not a turn is running, so a second key that differed only
mid-turn was a distinction to make rather than a choice worth having
(issue #69).")

;;;; Org rendering

(defconst agent-backend--fence-open-regexp
  "\\`[ \t]*\\(?:```\\|~~~\\)\\([^ \t\n]*\\)[ \t]*\\'"
  "A markdown fence opening a code block, capturing its info string.")

(defconst agent-backend--fence-close-regexp
  "\\`[ \t]*\\(?:```\\|~~~\\)[ \t]*\\'"
  "A markdown fence closing a code block.")

(defconst agent-backend--src-language-alist
  '(("sh" . "bash") ("shell" . "bash") ("zsh" . "bash")
    ("elisp" . "emacs-lisp") ("emacs_lisp" . "emacs-lisp"))
  "Info strings whose org babel name differs from the markdown one.")

(defun agent-backend-org-heading (text)
  "Return TEXT on one line, suitable for an org heading.
Newlines and runs of whitespace collapse to single spaces: a heading is
one line, and a prompt pasted from a terminal often is not."
  (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " (or text ""))))

(defun agent-backend-prompt-split (text)
  "Split prompt TEXT into a heading and an optional body paragraph.
A blank line after the first line makes that line the heading and the rest
the body, so a multi-paragraph prompt reads as a headline with its details
under it.  Without a blank line the whole text is the heading, as before.
Returns (HEADING . BODY); BODY is nil when there is none.  Body lines that
start with `*' are indented so they cannot open a headline of their own."
  (let ((text (string-trim (or text ""))))
    (if (string-match "\n[ \t]*\n" text)
        (let ((body (string-trim (substring text (match-end 0)))))
          (cons (agent-backend-org-heading (substring text 0 (match-beginning 0)))
                (and (not (string-empty-p body))
                     (replace-regexp-in-string "^\\*" " *" body))))
      (cons (agent-backend-org-heading text) nil))))

(defun agent-backend-render-prompt (text status face)
  "Render prompt TEXT as a level-1 heading in FACE, tagged with STATUS.
A blank line after the first line splits off a body paragraph, shown
under the heading; see `agent-backend-prompt-split'.  STATUS, when
non-nil, is a symbol or string shown as an Org tag on the heading."
  (let ((parts (agent-backend-prompt-split text)))
    (concat (propertize (concat "\n* " (car parts)) 'face face)
            (when status (format " :%s:" status))
            (when (cdr parts) (concat "\n" (cdr parts))))))

(defun agent-backend--org-language (info)
  "Return the org babel language named by fence INFO, or nil."
  (when (and info (not (string-empty-p info)))
    (let ((lang (downcase info)))
      (or (cdr (assoc lang agent-backend--src-language-alist)) lang))))

(defconst agent-backend--md-link-regexp
  "\\[\\([^]\n]+\\)\\](\\([^ ()\n]*\\(?:([^ ()\n]*)[^ ()\n]*\\)*\\))"
  "A markdown inline link, capturing its text and URL.")

(defun agent-backend--org-links (line)
  "Return LINE with markdown links spelled as org links.
Links inside inline code spans are left as they are."
  (let ((code nil) (start 0))
    (while (string-match "`[^`\n]+`" line start)
      (push (cons (match-beginning 0) (match-end 0)) code)
      (setq start (match-end 0)))
    (let ((pieces nil) (start 0))
      (while (string-match agent-backend--md-link-regexp line start)
        (let ((beg (match-beginning 0)) (end (match-end 0))
              (text (match-string 1 line)) (url (match-string 2 line)))
          (push (substring line start beg) pieces)
          (push (if (seq-some (lambda (span) (and (>= beg (car span)) (< beg (cdr span)))) code)
                    (substring line beg end)
                  (format "[[%s][%s]]" url text))
                pieces)
          (setq start end)))
      (apply #'concat (nreverse (cons (substring line start) pieces))))))

(defun agent-backend--org-emphasis (line)
  "Return LINE with markdown links, bold and inline code spelled as org.
Best effort only: italics keep their markdown spelling."
  (let ((line (replace-regexp-in-string "\\*\\*\\([^ \t\n][^\n]*?\\)\\*\\*"
                                        "*\\1*" (agent-backend--org-links line))))
    (replace-regexp-in-string "`\\([^`\n]+\\)`" "~\\1~" line)))

(defun agent-backend--org-table-rule (line previous)
  "Convert LINE to an Org table rule if it follows a table row PREVIOUS."
  (when (and previous (string-match-p "\\`[ \t]*|" previous)
             (string-match-p "\\`[ \t]*|[ \t]*:?-+" line))
    (let ((cells (split-string (string-trim
                                line "[ \t]*|[ \t]*" "[ \t|]*")
                               "|" nil "[ \t]+")))
      (when (seq-every-p (lambda (cell) (string-match-p "\\`:?-+:?\\'" cell)) cells)
        (concat "|" (mapconcat (lambda (_) "---") cells "+") "|")))))

(defun agent-backend--org-escape-structure (line)
  "Return LINE unable to open a heading, drawer or org keyword.
Model prose is data: a bullet that happens to start with a star, or a
line that looks like `:PROPERTIES:', must not restructure the transcript
around it.  One leading space is enough -- org only sees those forms at
column zero -- and leaves the text readable."
  (if (string-match-p "\\`\\(?:\\*+ \\|#\\+\\|:[A-Za-z][A-Za-z0-9_-]*:\\)" line)
      (concat " " line)
    line))

(defun agent-backend-org-prose (text)
  "Return TEXT as org body text for a conversation buffer.
Fenced code blocks become `#+begin_src' blocks carrying the fence's
language, so org fontifies and folds them; an unlabelled fence becomes
`#+begin_example'.  Outside a block, bold and inline code become org
emphasis, and a line that would otherwise open a heading, a drawer or an
org keyword is indented by one space.  Code content is passed through
untouched."
  (if (or (null text) (string-empty-p text))
      ""
    (let ((lines (split-string text "\n"))
          (in-block nil)
          (end-marker nil)
          (out nil))
      (dolist (line lines)
        (cond
         (in-block
          (if (string-match-p agent-backend--fence-close-regexp line)
              (progn (push end-marker out) (setq in-block nil end-marker nil))
            (push line out)))
         ((string-match agent-backend--fence-open-regexp line)
          (let ((lang (agent-backend--org-language (match-string 1 line))))
            (if lang
                (progn (push (format "#+begin_src %s" lang) out)
                       (setq end-marker "#+end_src"))
              (push "#+begin_example" out)
              (setq end-marker "#+end_example"))
            (setq in-block t)))
          (t (push (or (agent-backend--org-table-rule line (car out))
                       (agent-backend--org-escape-structure
                        (agent-backend--org-emphasis line)))
                   out))))
      (when in-block (push end-marker out))
      (mapconcat #'identity (nreverse out) "\n"))))

(declare-function org-fold-hide-subtree "org-fold" ())
(declare-function org-flag-subtree "org" (flag))

(defun agent-backend--open-tool-groups ()
  "Return the IDs of tool groups whose children are visible."
  (let ((open (make-hash-table :test #'equal)))
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^\\*\\* Tools$" nil t)
        (when-let* ((id (get-text-property (line-beginning-position)
                                           'agent-backend-tool-group)))
          (unless (invisible-p (1+ (point)))
            (puthash id t open)))))
    open))

(defun agent-backend--insert-tool-group (id)
  "Insert a Tools heading identified by its first tool ID."
  (insert (propertize "** Tools" 'agent-backend-tool-group id) "\n"))

(defun agent-backend--insert-entries (entries)
  "Insert each non-blank string of ENTRIES on its own line."
  (dolist (entry entries)
    (unless (string-blank-p entry)
      (insert entry)
      (unless (string-suffix-p "\n" entry) (insert "\n")))))

(defun agent-backend-insert-turn (tools response &optional group-id)
  "Insert one prompt's TOOLS and RESPONSE, each as a single section.
TOOLS and RESPONSE are lists of rendered strings in order; blank ones
are skipped and an empty list inserts no heading.  GROUP-ID names the
Tools section so its fold survives re-rendering."
  (when (seq-remove #'string-blank-p tools)
    (agent-backend--insert-tool-group group-id)
    (agent-backend--insert-entries tools))
  (when (seq-remove #'string-blank-p response)
    (insert "** Response\n")
    (agent-backend--insert-entries response)))

(declare-function org-table-align "org-table" ())
(declare-function org-table-end "org-table" (&optional table-type))
(declare-function org-element-at-point "org-element" (&optional pom cached-only))
(declare-function org-element-type "org-element" (node &optional anonymous))

(defun agent-backend--align-tables ()
  "Align every Org table in the conversation outside literal blocks.
Model replies arrive with tables unpadded, so columns would not line up."
  (when (derived-mode-p 'agent-backend-mode)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^[ \t]*|" nil t)
        (if (memq (org-element-type (org-element-at-point)) '(table table-row))
            (let ((start (line-beginning-position)))
              (ignore-errors (org-table-align))
              ;; Always move past the table, so a table that cannot be
              ;; aligned is never visited again.
              (goto-char (max (save-excursion (goto-char start) (line-end-position))
                              (save-excursion (goto-char start) (org-table-end)))))
          (forward-line 1))))))

(defun agent-backend--fold-tool-groups (open)
  "Fold rendered tool groups by default, except IDs recorded in OPEN."
  (when (derived-mode-p 'agent-backend-mode)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^\\*\\* Tools$" nil t)
        (when-let* ((id (get-text-property (line-beginning-position)
                                           'agent-backend-tool-group)))
          (unless (gethash id open)
            (save-excursion
              (beginning-of-line)
              (if (fboundp 'org-fold-hide-subtree)
                  (org-fold-hide-subtree)
                (with-suppressed-warnings ((obsolete org-flag-subtree))
                  (org-flag-subtree t))))))))))

(define-derived-mode agent-backend-mode org-mode "agent"
  "Major mode for a conversation buffer driven by an `agent-backend'.
The backend instance lives in the buffer-local `agent-backend--instance'.
The buffer is an org buffer so a turn is an outline (prompt, tool calls,
results) and model prose fontifies and folds as org.  Use the prompt
composer to send input; editing this buffer does not change the session."
  (setq-local truncate-lines nil)
  ;; Keep the state before full-width layouts such as doom-modeline.
  (agent-backend--install-turn-mode-line))

;; The client functions are loaded on demand; declare them so the
;; shared core still byte-compiles standalone (the clients require
;; this file, so agent-backend cannot require them back at load).
(declare-function opencode-client--health "opencode-client" ())
(declare-function opencode-client--discover "opencode-client" ())
(declare-function mcp-emacs-popup-show "mcp-emacs-run" (content &optional kind))
(declare-function opencode-client-create-session "opencode-client" (&optional title))
(declare-function opencode-client-open "opencode-client" ())
(declare-function omo-client-open "omo-client" ())
(declare-function claude-client-start "claude-client" (prompt &optional resume-id))
(declare-function claude-client-open "claude-client" ())
(declare-function claude-client-open-another "claude-client" ())

;;;; Backend selection

(defcustom agent-backend-preference 'auto
  "Which backend `agent-backend-start' should pick.
`opencode', `claude' and `omo' force that backend.  `auto' probes: it
starts opencode when its server is reachable, otherwise Claude; it never
picks OmO.  Set this per machine when only one backend is usable -- for
example `opencode' on a machine without a Claude subscription, where the
CLI is installed but every request would fail at auth time."
  :type '(choice (const opencode) (const claude) (const omo) (const auto))
  :group 'agent-backend)

(defun agent-backend-prefer-opencode-p ()
  "Return non-nil when `agent-backend-start' should use opencode.
Honours `agent-backend-preference': explicit `opencode' always, `claude'
and `omo' never, `auto' when opencode's shared server (or a fixed-port
one) answers."
  (pcase agent-backend-preference
    ('opencode t)
    ((or 'claude 'omo) nil)
    ('auto (and (require 'opencode-client nil t)
                (or (opencode-client--discover)
                    (opencode-client--health))))))

;;;###autoload
(defun agent-backend-start ()
  "Start the preferred backend for this machine.
Dispatch to the opencode, Claude or OmO client according to
`agent-backend-preference' -- the per-machine signal, since which CLI
is *usable* cannot be probed reliably (a binary can exist while every
request fails, e.g. no subscription).  Falls back to Claude when
opencode is not reachable under `auto'."
  (interactive)
  (cond
   ((eq agent-backend-preference 'omo)
    (require 'omo-client)
    (omo-client-open))
   ((agent-backend-prefer-opencode-p)
    (require 'opencode-client nil t)
    (opencode-client-open))
   (t
    (require 'claude-client nil t)
    (claude-client-open))))

;;;###autoload
(defun agent-backend-start-another ()
  "Start a fresh conversation with the preferred backend, in parallel.
Dispatches on `agent-backend-preference' exactly like
`agent-backend-start', but never reuses or resets the conversation it is
invoked from: opencode creates a fresh session, and Claude goes to
`claude-client-open-another', which always builds a new conversation
buffer.  A running agent is joined, not restarted -- restarting is what
`agent-backend-start' (`g') does from inside a conversation.  Bound to
`A' in `claude-client-mode-map' and to `n' in
`agent-session-overview-mode-map', so another agent can start while one
is working (issue #85)."
  (interactive)
  (cond
   ((eq agent-backend-preference 'omo)
    (require 'omo-client)
    (omo-client-open))
   ((agent-backend-prefer-opencode-p)
    (require 'opencode-client nil t)
    (opencode-client-create-session))
   (t
    (require 'claude-client nil t)
    (claude-client-open-another))))

(provide 'agent-backend)
;;; agent-backend.el ends here
