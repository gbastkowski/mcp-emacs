;;; claude-client.el --- Terminal-free Claude Code runner -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.14.6
;; Package-Requires: ((emacs "28.1"))
;; Keywords: tools
;; URL: https://github.com/gbastkowski/mcp-emacs

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Drive Claude Code without a terminal emulator: spawn the CLI headless,
;; parse its stream-json output, and render the conversation into an
;; ordinary Emacs buffer.  This is the non-`eat' runner from issue #40,
;; modelled on `opencode-client.el' (stream parse -> event model -> render
;; into an org buffer).
;;
;; Two things differ from the opencode backend:
;;
;; - Transport is a subprocess, not HTTP+SSE.  Claude's `--output-format
;;   stream-json' is NDJSON: one complete JSON object per line.  Frame on
;;   newlines, not on SSE's blank-line separator.
;; - Edits are gated at the MCP tool boundary.  Claude's own mutating tools
;;   are disabled with `--disallowedTools' and the mcp-emacs server is
;;   passed via `--mcp-config', so a write can only happen by calling
;;   `mcp__emacs__apply_diff' -- which opens an ediff the human answers.
;;   The CLI's `can_use_tool' stdio control request is NOT used: it is
;;   never emitted in headless mode (verified against 2.1.220), and the
;;   `permission_denials' in the result are a post-hoc audit record rather
;;   than a gate.
;;
;; Conversations are per project, one buffer and one subprocess each, named
;; `*claude-client:<project>:<n>*' (`claude-client-list' and
;; `claude-client-switch' enumerate them).  Several can run at once, in one
;; project or across several.
;;
;; Turns are multi-turn over one subprocess: `claude-client-start' opens a
;; conversation and `claude-client-send' continues it, reusing the same CLI
;; so the session id and its context carry across turns.  That is also what
;; lets a human note actually reach the model -- notes queued during a turn
;; are delivered as the next one (see `claude-client-deliver-notes').
;;
;; A past session can be reopened with `claude-client-resume' (`r'), which
;; reuses the same on-disk session store the eat runner's picker reads, so a
;; session started in either runner can be continued in the other.  The
;; rendered log is replayed from that store (see "History replay"), so the
;; conversation reads on even though it only ever lived in the buffer.
;;
;; The conversation window is an ordinary window placed with
;; `display-buffer-in-direction' (`claude-client-window-direction'), matching
;; the eat runner's placement.  It is also re-shown after an ediff review
;; resolves: the review restores a window configuration captured before the
;; conversation existed, which would otherwise hide it exactly when the
;; result arrives (issue #44).

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'agent-backend)
(require 'agent-prompt)

;;;; Customization

(defgroup claude-client nil
  "Terminal-free Claude Code runner."
  :group 'tools)

(defcustom claude-client-executable "claude"
  "Claude Code CLI executable."
  :type 'string
  :group 'claude-client)

(defcustom claude-client-model nil
  "Model to pass to the CLI, or nil to use its default."
  :type '(choice (const :tag "CLI default" nil) string)
  :group 'claude-client)

(defcustom claude-client-mcp-config nil
  "Path to an MCP config file exposing the mcp-emacs server to Claude.
When nil, one is written to a temp file pointing at the running
`mcp-emacs-server' -- see `claude-client--mcp-config-file'."
  :type '(choice (const :tag "Generate" nil) file)
  :group 'claude-client)

(defcustom claude-client-disallowed-tools
  '("Write" "Edit" "MultiEdit" "NotebookEdit")
  "Claude built-in tools to disable so edits route through mcp-emacs.
`MultiEdit' must be disabled alongside `Edit': otherwise Claude can
batch file changes through it and bypass the ediff gate entirely."
  :type '(repeat string)
  :group 'claude-client)

(defcustom claude-client-allowed-mcp-tools
  '("mcp__emacs__apply_diff"
    "mcp__emacs__open_file"
    "mcp__emacs__get_buffer_content"
    "mcp__emacs__list_open_editors"
    "mcp__emacs__save_buffer")
  "MCP tools Claude may call without an interactive permission prompt.
Proxied MCP tools are denied by default, so the write path
\(`apply_diff') has to be listed here or every edit is refused before
the human ever sees the ediff."
  :type '(repeat string)
  :group 'claude-client)
(defcustom claude-client-gate-tools '("Bash")
  "Tools whose calls a human answers in Emacs before they run.
Each entry is a `PreToolUse' matcher -- a tool name, or a regexp over
tool names -- installed as a hook in the session's settings.  Nil
installs no hook at all, which is how the gate is turned off.

`Bash' by default, and deliberately not `*'.  The mutating built-ins are
already disabled outright (`claude-client-disallowed-tools'), so gating
them would raise a menu for a call that cannot happen; gating the read
and search tools would raise one on nearly every call, and a gate that
is tedious gets switched off.  A shell command is the case where the
tool name alone does not tell you whether to allow it."
  :type '(repeat string)
  :group 'claude-client)

(defcustom claude-client-gate-script
  (expand-file-name "bin/permission-gate.sh"
                    (file-name-directory
                     (directory-file-name
                      (file-name-directory
                       (or load-file-name buffer-file-name
                           (locate-library "claude-client") "")))))
  "Path to the `PreToolUse' hook script that asks Emacs for a decision.
Resolved from this file's own location, so a checkout or a straight
build finds its own copy rather than whatever is on PATH."
  :type 'file
  :group 'claude-client)

(defcustom claude-client-deliver-notes t
  "When non-nil, hand queued notes to the model as a turn of their own.
A note is always recorded immediately.  This controls whether it also
*reaches* the model: with multi-turn stdin the notes drained at the end
of a turn can be sent straight back as the next one, so \"add a thought
at any time\" changes what the model does rather than only what the log
says.  Set to nil to keep notes as a record the human relays by hand.

Notes are always queued and delivered when the turn ends; nothing in
flight is ever abandoned to make room for one.  Stopping a turn is
`claude-client-interrupt', asked for explicitly (issue #69)."
  :type 'boolean
  :group 'claude-client)

(defcustom claude-client-max-pending-notes 20
  "How many undelivered notes to keep before dropping the oldest.
Backpressure for the case where the human keeps writing while the model
is slow or wedged.  Without a bound the queue grows until it is
delivered as one enormous prompt, and the newest thought -- the one most
likely to matter -- competes with everything stale in front of it.

Dropping the oldest is the deliberate choice: the recent note is the
current intent.  A drop is recorded in the log, so the record still
shows that something was said and lost rather than quietly discarding
it.  nil means keep everything."
  :type '(choice (const :tag "Unbounded" nil) integer)
  :group 'claude-client)

(defcustom claude-client-tool-result-lines 6
  "How many lines of a tool result to show before eliding the rest.
A `git diff' or a whole-file `Read' otherwise dumps its entire payload
into the conversation and buries the model's prose, which defeats facing
chrome separately from prose (issue #61).  Tool *input* has always been
bounded to one 60-column line by `claude-client--tool-input-summary';
this is the same bound for the answer.

Six is enough for a status line plus context, or the head of a diff.
The elided lines are not lost: the full text stays in
`claude-client--events', the elision says how many were dropped, and
TAB (`claude-client-toggle-tool-result') on the result shows it in full.
nil means show everything.

This bounds *display* only.  Truncating to a single line was tried
before and reverted -- it hid the answer -- so the floor here is a few
lines with a way to see the rest, not one line."
  :type '(choice (const :tag "Unbounded" nil) integer)
  :group 'claude-client)

(defcustom claude-client-window-direction 'right
  "Direction in which the conversation window is placed.
An ordinary window in this direction, so it can be split, navigated and
closed like any other -- mirroring `mcp-emacs-run-window-direction' so
both runners feel the same.  `nil' uses plain `pop-to-buffer' and lets
`display-buffer-alist' decide."
  :type '(choice (const right) (const left) (const above) (const below)
                 (const :tag "Let display-buffer decide" nil))
  :group 'claude-client)

(defcustom claude-client-window-width 0.4
  "Width of the conversation window, as a fraction of the frame.
Used when `claude-client-window-direction' is `left' or `right'."
  :type 'number
  :group 'claude-client)

(defcustom claude-client-window-height 0.4
  "Height of the conversation window, as a fraction of the frame.
Used when `claude-client-window-direction' is `above' or `below'."
  :type 'number
  :group 'claude-client)

(defcustom claude-client-focus-on-show nil
  "When non-nil, select the conversation window when it is shown.
Off by default: the runner is something to watch while working
elsewhere, so stealing point on every redisplay would be disruptive."
  :type 'boolean
  :group 'claude-client)

(defcustom claude-client-restore-window-after-review t
  "Re-show the conversation window after an ediff review resolves.
The review captures the window configuration before it starts and
restores it on quit (so side windows come back).  When the review was
triggered by a tool call from this buffer, that snapshot predates the
conversation window, so restoring it takes the conversation off screen
exactly when its result arrives.  Re-displaying afterwards keeps it
visible without touching the review's own restore."
  :type 'boolean
  :group 'claude-client)

(defcustom claude-client-system-prompt
  "You are running inside Emacs. You have no Write or Edit tools.
To change a file you must call mcp__emacs__apply_diff with the absolute
path and the complete new file content. The human reviews it in ediff and
accepts or rejects; the tool result tells you which. Never claim a change
was made unless apply_diff returned applied."
  "Extra system prompt telling Claude how to reach the edit path.
Without this the model tends to reach for its (disabled) built-in
tools first and then report that it cannot edit."
  :type 'string
  :group 'claude-client)

;;;; State

(defvar-local claude-client--process nil
  "The Claude CLI subprocess for this conversation buffer.")

(defvar-local claude-client--stdout ""
  "Unparsed tail of the CLI's stdout, awaiting a complete line.")

(defvar-local claude-client--events nil
  "Parsed conversation events, oldest first.
Each is a plist: :kind, plus kind-specific keys.  This is the render
model, and the append-only log issue #39 wants to subscribe to.")

(defvar-local claude-client--expanded-results nil
  "Indices into `claude-client--events' whose tool result is shown in full.
Expansion is display state, not part of the log, so it is kept beside the
events rather than written into them -- issue #39 wants that log to stay
an append-only record of what happened.

Keyed by index because events carry no identity of their own, and the
list is append-only: an index stays valid as long as the log it indexes
does.  Starting a fresh conversation discards the log, so this is
cleared alongside it in `claude-client-start'.")

(defvar-local claude-client--session-id nil
  "Claude session id, from the `system'/`init' event.")

(defvar-local claude-client--pending-notes nil
  "Notes added by the human that the model has not been shown yet.
Oldest first.  A note is logged the moment it is written -- it is part
of the shared record immediately -- but it is only handed to the model
when the current turn ends.  See `claude-client-add-note'.")

(defvar-local claude-client--queued-prompts nil
  "Prompt entries waiting to be sent, in submission order.")

(defvar-local claude-client--active-prompt nil
  "Prompt entry for the current turn, if the turn came from a prompt.")

(defvar-local claude-client--interrupted nil
  "Non-nil when the turn now ending was abandoned on purpose.
Set when an interrupt is sent, cleared when the next turn starts.  The
model is told its previous turn was cut short, so it re-plans around the
note that caused the interrupt instead of resuming what it was doing.")

(defvar-local claude-client--turn-active nil
  "Non-nil while a turn is in flight, i.e. between spawn and `result'.
Tracked from the stream rather than from the process: `claude --print'
stays alive after emitting `result' (it waits on stdin for a follow-up
turn), so `process-live-p' reports `run' long after the turn is over
and cannot answer \"is the model working right now?\".")

(defvar-local claude-client--turn-started nil
  "Float timestamp (from `float-time') of when the current turn began.
Set wherever `claude-client--turn-active' is set to t and cleared
wherever it is reset to nil, so the two always move together.  Nil
while no turn is in flight; `agent-backend-turn-elapsed' reads it to
answer \"how long has this turn been working?\" (issue #76).")

(defvaralias 'claude-client-event-functions 'agent-backend-event-functions)
(make-obsolete-variable 'claude-client-event-functions
                        'agent-backend-event-functions "1.7.0")
;; `claude-client-event-functions' is now an alias of the shared hook
;; `agent-backend-event-functions' (issue #41): every event is published
;; on the shared hook, and subscribers that still name the old hook keep
;; working because the alias resolves to the same variable.

;;;; The backend class

(defclass claude-client-backend (agent-backend)
  ()
  "A Claude conversation backend (an `agent-backend' subclass).
The conversation state stays in the buffer-local variables this file
already uses (`claude-client--events' and friends): the change spec
deliberately keeps the append-only event log backend-internal rather
than forcing one conversation model.  The instance is the dispatch
target for the shared generic methods and is held in the buffer-local
`agent-backend--instance'.")

(defun claude-client--instance ()
  "Return the claude backend instance for the current buffer."
  agent-backend--instance)
;;;; Spawning

(defun claude-client--mcp-config-file ()
  "Return a path to the MCP config exposing mcp-emacs to Claude.
Uses `claude-client-mcp-config' when set, otherwise writes a temp file
pointing at the running server's endpoint."
  (or claude-client-mcp-config
      (let ((file (make-temp-file "claude-client-mcp-" nil ".json"))
            (url (format "http://localhost:%s/mcp"
                         (if (boundp 'mcp-emacs-server-port)
                             (symbol-value 'mcp-emacs-server-port)
                           8765))))
        (with-temp-file file
          (insert (json-encode
                   `((mcpServers . ((emacs . ((type . "http")
                                              (url . ,url)))))))))
        file)))

(declare-function mcp-emacs-server-ensure "mcp-emacs-server" ())
(defvar mcp-emacs-server-port)

(defun claude-client--gate-hooks ()
  "Return the `hooks' settings value installing the permission gate.
Nil when the gate is switched off or its script is missing, so a
misconfigured path degrades to the previous behaviour rather than
wiring every call to a hook that cannot run.

The port travels in the hook's environment rather than being discovered
by the script: this Emacs knows which port it is serving on, and a
script left guessing would find the wrong instance whenever a test
daemon or a worktree is also up."
  (when (and claude-client-gate-tools
             claude-client-gate-script
             (file-exists-p claude-client-gate-script))
    (let ((port (if (boundp 'mcp-emacs-server-port) mcp-emacs-server-port 8765)))
      `((PreToolUse
         . ,(vconcat
             (mapcar
              (lambda (matcher)
                `((matcher . ,matcher)
                  (hooks . [((type . "command")
                             (command . ,(format "MCP_EMACS_PORT=%d %s"
                                                 port
                                                 (shell-quote-argument
                                                  claude-client-gate-script))))])))
              claude-client-gate-tools)))))))

(defun claude-client--settings-file ()
  "Write and return a settings file for the session.
Allowlists the mcp-emacs tools, and installs the `PreToolUse' hook that
routes gated calls to a human in Emacs.

Note this file *layers* onto the user's own settings rather than
replacing them: `--settings' adds to `.claude/settings.json' and
`settings.local.json' instead of overriding, so the project's existing
permission rules still apply to the session."
  (let ((file (make-temp-file "claude-client-settings-" nil ".json"))
        (hooks (claude-client--gate-hooks)))
    (with-temp-file file
      (insert (json-encode
               (append
                `((permissions
                   . ((allow . ,(vconcat claude-client-allowed-mcp-tools))
                      (deny . []))))
                (when hooks `((hooks . ,hooks)))))))
    file))

;;;; The effective permission allowlist

;; Claude layers four settings files, each able to carry a
;; `permissions.allow' list: user, user-local, project and project-local
;; (see `claude-client--allowlist-sources').  A blocked call is already
;; surfaced and answerable by `agent-permission' and its always-allow rule
;; writer, but the session had no way to see the effective set and trace
;; each rule to the file it lives in -- the gap closed here (issue #73).

(defun claude-client--allowlist-source (path)
  "Return the `permissions.allow' entries of settings file PATH.
Nil when PATH is absent or carries none, so \"nothing here\" and \"not
there\" read the same to callers.  Parsed the way the CLI reads
settings -- alists, allow as a vector -- so the JSON is read faithfully
even though this only looks at `permissions.allow'."
  (when (file-exists-p path)
    (with-temp-buffer
      (insert-file-contents path)
      (unless (zerop (buffer-size))
        (let ((json-object-type 'alist)
              (json-array-type 'vector)
              (json-key-type 'symbol))
          ;; Append to a list: an empty JSON array can parse to an empty
          ;; vector, which is truthy but holds no entries.
          (append (alist-get 'allow (alist-get 'permissions
                                               (json-read-from-string
                                                (buffer-string))))
                  nil))))))

(defun claude-client--allowlist-sources (root)
  "Return the four layered settings files for project ROOT.
Each is a (LABEL . PATH) pair in the order the CLI layers them --
user, user-local, project, project-local -- where LABEL is the scope
`claude-client-show-allowlist' shows beside each rule."
  (list (cons "user" (expand-file-name ".claude/settings.json"
                                       (expand-file-name "~")))
        (cons "user-local" (expand-file-name ".claude/settings.local.json"
                                             (expand-file-name "~")))
        (cons "project" (expand-file-name ".claude/settings.json" root))
        (cons "project-local" (expand-file-name ".claude/settings.local.json"
                                                root))))

(defun claude-client--allowlist-text (root)
  "Return the labelled allowlist listing for project ROOT.
The project root heads the text; beneath it, each existing settings
file gets a section listing its allow rules, each prefixed with the
scope label of the file it came from.  A file that exists but holds
no allow entries is called out as \"contributing none\", so a rule
absent from the effective set reads as absent rather than as a
skipped file; a file that does not exist contributes nothing at all."
  (let* ((sources (claude-client--allowlist-sources root))
         (sections
          (delq nil
                (mapcar
                 (lambda (source)
                   (let ((label (car source))
                         (path (cdr source)))
                     (when (file-exists-p path)
                       (let ((rules (claude-client--allowlist-source path)))
                         (concat
                          (format "  %s (%s):\n"
                                  label (abbreviate-file-name path))
                          (if rules
                              (mapconcat (lambda (r) (format "    - %s" r))
                                         rules "\n")
                            "    (contributing none)"))))))
                 sources))))
    (concat "Allowlist for "
            (directory-file-name (expand-file-name root))
            (if sections
                (concat "\n\n" (mapconcat #'identity sections "\n\n") "\n")
              "\n"))))

(defconst claude-client--allowlist-buffer-name "*claude-client allowlist*"
  "Name of the buffer `claude-client-show-allowlist' writes to.")

;;;###autoload
(defun claude-client-show-allowlist ()
  "Show the effective Claude permission allowlist for this project.
Reads the four settings files the CLI layers -- user, user-local,
project and project-local -- and lists every rule with the scope label
of the file it came from, so a blocked call can be traced to where its
rule would live.  Shown in the same help-style window as the `?' help
\(`claude-client--display-help'), so it splits, scrolls and dismisses
the same way."
  (interactive)
  (let ((display-buffer-alist
         (cons `(,(regexp-quote claude-client--allowlist-buffer-name)
                 (claude-client--display-help))
               display-buffer-alist)))
    (with-help-window claude-client--allowlist-buffer-name
      (princ (claude-client--allowlist-text (claude-client--project-root))))))

(defun claude-client--system-prompt-file ()
  "Write and return a file holding `claude-client-system-prompt'."
  (let ((file (make-temp-file "claude-client-prompt-" nil ".txt")))
    (with-temp-file file (insert claude-client-system-prompt))
    file))

(defun claude-client--command (&optional resume-id)
  "Return the full argument list for the Claude CLI subprocess.
With RESUME-ID, continue that past session instead of starting a new
one: the CLI reopens it with its history, keeping the same session id.
Note `--session-id' is not the same thing -- that means \"create a new
session with this id\" and fails outright if a transcript already
exists."
  (append
   (list claude-client-executable
         "--print"
         "--output-format" "stream-json"
         "--input-format" "stream-json"
         "--verbose"
         "--mcp-config" (claude-client--mcp-config-file)
         "--strict-mcp-config"
         "--settings" (claude-client--settings-file)
         "--append-system-prompt-file" (claude-client--system-prompt-file))
   (when resume-id (list "--resume" resume-id))
   (when claude-client-model (list "--model" claude-client-model))
   (when claude-client-disallowed-tools
     (cons "--disallowedTools" claude-client-disallowed-tools))))

;;;; Conversation buffers

;; One buffer per conversation, named `*claude-client:<project>:<n>*' --
;; the eat runner's `*claude:<project>:<n>*' scheme with this client's own
;; prefix, so the two runners stay distinguishable in the buffer list.  The
;; project comes from each buffer's own `default-directory', so no registry
;; has to be kept in sync (issue #56).

(declare-function project-root "project" (project))

(defconst claude-client--buffer-name-regexp
  "\\`\\*claude-client:\\(.+\\):\\([0-9]+\\)\\*\\'"
  "Regexp matching a conversation buffer name.
Group 1 is the project name, group 2 the per-project number.")

(defun claude-client--project-root ()
  "Return the current project root, or `default-directory' as a fallback.
Delegates to the runner's helper so both runners agree on what a project
is, but falls back when that file is absent."
  (if (require 'mcp-emacs-run nil t)
      (mcp-emacs-run--project-root)
    (or (when (and (featurep 'project) (fboundp 'project-current))
          (when-let* ((proj (project-current nil)))
            (expand-file-name (project-root proj))))
        (expand-file-name default-directory))))

(defun claude-client--buffer-name (root n)
  "Return the conversation buffer name for project ROOT and number N."
  (format "*claude-client:%s:%d*"
          (file-name-nondirectory (directory-file-name root))
          n))

(defun claude-client--buffers ()
  "Return all live conversation buffers."
  (seq-filter (lambda (buf)
                (string-match-p claude-client--buffer-name-regexp
                                (buffer-name buf)))
              (buffer-list)))

(defun claude-client--project-buffers (root)
  "Return the live conversation buffers belonging to project ROOT.
A buffer's project is read straight off its own `default-directory',
which `claude-client--new-buffer' pins to the root it was created for.
Re-running project detection inside the buffer would be wrong: it can
resolve to a different root (or fail over to `default-directory' of a
parent project), which mis-scopes the numbering."
  (let ((root (expand-file-name root)))
    (seq-filter (lambda (buf)
                  (string= (expand-file-name
                            (buffer-local-value 'default-directory buf))
                           root))
                (claude-client--buffers))))

(defun claude-client--next-number (root)
  "Return the lowest positive conversation number free for project ROOT.
Killed middle slots are refilled, so numbers stay compact."
  (let ((used (delq nil
                    (mapcar (lambda (buf)
                              (when (string-match claude-client--buffer-name-regexp
                                                  (buffer-name buf))
                                (string-to-number
                                 (match-string 2 (buffer-name buf)))))
                            (claude-client--project-buffers root))))
        (n 1))
    (while (memq n used) (setq n (1+ n)))
    n))

(defun claude-client--new-buffer ()
  "Create and return a fresh conversation buffer for this project.
`default-directory' is pinned to the project root so the buffer keeps
answering for the right project even when the conversation outlives the
buffer it was started from."
  (let* ((root (claude-client--project-root))
         (buffer (get-buffer-create
                  (claude-client--buffer-name
                   root (claude-client--next-number root)))))
    (with-current-buffer buffer
      (setq default-directory root)
      (unless (derived-mode-p 'claude-client-mode)
        (claude-client-mode)))
    buffer))

;;;; Windows

(defun claude-client--display (buffer)
  "Display BUFFER in the conversation window and return that window.
Reuses an existing window already showing BUFFER; only when it is not
displayed is one placed with `display-buffer-in-direction', so it stays
an ordinary, splittable window rather than a dedicated side window --
the same shape `mcp-emacs-run--display' gives the eat runner."
  (let* ((window
          (if (null claude-client-window-direction)
              (display-buffer buffer)
            (let ((size (if (memq claude-client-window-direction '(left right))
                            `(window-width . ,claude-client-window-width)
                          `(window-height . ,claude-client-window-height))))
              (display-buffer
               buffer
               `((display-buffer-reuse-window display-buffer-in-direction)
                 (direction . ,claude-client-window-direction)
                 ,size))))))
    (when (and window claude-client-focus-on-show)
      (select-window window))
    window))

(defun claude-client--reshow-after-review (buffer event)
  "Re-display BUFFER when EVENT reports a finished tool call.
Subscriber for `agent-backend-event-functions'.  An `apply_diff' review
restores the window configuration it captured before it opened, which
predates this conversation window when the review came from this
buffer's own tool call -- so without this the conversation vanishes at
the moment its result lands.  Only re-shows a buffer that was already
displayed, so this never forces a hidden conversation on screen."
  (when (and claude-client-restore-window-after-review
             (eq (plist-get event :kind) 'tool-result)
             (buffer-live-p buffer)
             (not (get-buffer-window buffer t)))
    (claude-client--display buffer)))
;; The re-show is a subscriber on the shared hook now (issue #41).
(add-hook 'agent-backend-event-functions #'claude-client--reshow-after-review)

;;;; Event model

(defun claude-client--push-event (buffer event)
  "Append EVENT to BUFFER's log, notify subscribers, and re-render.
Events are published on `agent-backend-event-functions' -- the shared
hook (issue #41) -- which `claude-client-event-functions' aliases, so
subscribers on either name see every event."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq claude-client--events
            (append claude-client--events (list event)))
      (agent-backend--publish buffer event)
      (claude-client--render))))
(defun claude-client--events-for-message (msg)
  "Return render events for an assistant MSG's content blocks."
  (delq nil
        (mapcar
         (lambda (block)
           (let ((type (alist-get 'type block)))
             (cond
              ((equal type "text")
               (let ((text (string-trim (or (alist-get 'text block) ""))))
                 (unless (string-empty-p text)
                   (list :kind 'text :text text))))
              ((equal type "tool_use")
               (list :kind 'tool-use
                     :name (alist-get 'name block)
                     :input (alist-get 'input block)))
              (t nil))))
         (alist-get 'content msg))))

(defun claude-client--handle-message (buffer msg)
  "Turn one parsed stream-json MSG into events and apply them to BUFFER."
  (let ((type (alist-get 'type msg)))
    (cond
     ((and (equal type "system") (equal (alist-get 'subtype msg) "init"))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (setq claude-client--session-id (alist-get 'session_id msg))))
      (claude-client--push-event
       buffer (list :kind 'started
                    :session (alist-get 'session_id msg)
                    :model (alist-get 'model msg))))
     ((equal type "assistant")
      (dolist (event (claude-client--events-for-message
                      (alist-get 'message msg)))
        (claude-client--push-event buffer event)))
     ((equal type "user")
      ;; Tool results come back as a synthetic user message.
      (dolist (block (alist-get 'content (alist-get 'message msg)))
        (when (equal (alist-get 'type block) "tool_result")
          (let ((content (alist-get 'content block)))
            (claude-client--push-event
             buffer (list :kind 'tool-result
                          :text (if (stringp content)
                                    content
                                  (mapconcat
                                   (lambda (c) (or (alist-get 'text c) ""))
                                   content "\n"))))))))
     ((equal type "result")
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (let ((subtype (alist-get 'subtype msg)))
            (claude-client--settle-prompt
             (cond (claude-client--interrupted 'cancelled)
                   ((or (alist-get 'is_error msg)
                        (and subtype (string-prefix-p "error" subtype))) 'failed)
                   (t 'done)))
            (claude-client--push-event
             buffer (list :kind 'finished :subtype subtype
                          :denials (alist-get 'permission_denials msg))))
          (setq claude-client--turn-active nil
                claude-client--turn-started nil)
          (if (and claude-client--queued-prompts
                   (process-live-p claude-client--process))
              (claude-client--begin-prompt (pop claude-client--queued-prompts))
            (claude-client--drain-notes buffer)))))
     (t nil))))

;;;; Notes from the human (issue #39, `NoteAdded')

;; The second writer.  Until now the log had one producer (the runner) and
;; readers; a note is the human producing to the same log, which is what the
;; event-stream direction is actually for.
;;
;; Delivery is deliberately conservative in this slice: the note is logged
;; and visible *immediately*, but it is only handed to the model when the
;; current turn ends.  Nothing is aborted mid tool-call.  That is a choice
;; about the interruption rule, not a limit of the runner: this runner does
;; have multi-turn stdin (`--input-format stream-json', so the process
;; survives `finished' and serves further turns) and `--resume'.  Whether a
;; note should finish, abort, or re-plan the turn in flight is still the
;; open question in #39.

;;;###autoload
(defun claude-client-add-note (text)
  "Add TEXT to this conversation's log as a human note.
The note is recorded at once, so it is part of the shared record the
moment it is written and every subscriber sees it.

A note written while a turn is running waits until that turn ends on
its own; with nothing running it is delivered straight away.  Nothing in
flight is ever abandoned to make room for a note -- stopping a turn is
`claude-client-interrupt', asked for explicitly (issue #69)."
  (interactive "sNote: ")
  (unless (derived-mode-p 'claude-client-mode)
    (user-error "Not in a Claude conversation buffer"))
  (let ((note (string-trim text))
        (running (and claude-client--turn-active t)))
    (when (string-empty-p note)
      (user-error "Empty note"))
    ;; Coalesce an exact repeat: writing the same thing twice while the model
    ;; has seen neither says nothing new, and sending it twice only spends
    ;; context.  Anything genuinely different is kept, in order.
    (unless (member note claude-client--pending-notes)
      (setq claude-client--pending-notes
            (append claude-client--pending-notes (list note))))
    ;; Bound the queue: the newest note is the current intent, so when the
    ;; model is too slow to drain them the oldest go.  Each drop is logged --
    ;; the record should show that something was said and lost.
    (when claude-client-max-pending-notes
      (while (> (length claude-client--pending-notes)
                claude-client-max-pending-notes)
        (let ((dropped (pop claude-client--pending-notes)))
          (claude-client--push-event
           (current-buffer) (list :kind 'note-dropped :text dropped)))))
    (claude-client--push-event
     (current-buffer)
     ;; `pending' means "the model has not seen this yet", which is
     ;; exactly the case while a turn is running.
     (list :kind 'note :text note :pending running))
    ;; Nothing running: there is nothing to wait for, and the drain fires
    ;; on `result', so a queued note would otherwise sit until some later
    ;; turn happened to end -- or forever, if none did.
    (unless running
      (claude-client--drain-notes (current-buffer)))))

(defun claude-client--drain-notes (buffer)
  "Surface BUFFER's pending notes now that its turn has ended.
When `claude-client-deliver-notes' is non-nil and the process is still
alive, the notes are also sent to the model as the next turn -- which is
what makes a note actually reach it rather than only being recorded.
Returns the drained notes, oldest first, and clears the queue."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((notes claude-client--pending-notes))
        (setq claude-client--pending-notes nil)
        (when notes
          (claude-client--push-event
           buffer (list :kind 'notes-delivered :notes notes))
          (when (and claude-client-deliver-notes
                     (not claude-client--turn-active)
                     (process-live-p claude-client--process))
            (setq claude-client--turn-active t
                  claude-client--turn-started (float-time))
            (claude-client--send-turn
             claude-client--process
             (concat
              (claude-client--interrupt-context)
              "Notes from the human:\n"
              (mapconcat (lambda (n) (concat "- " n)) notes "\n")))
            (setq claude-client--interrupted nil)))
        notes))))

;;;; Streaming

(defun claude-client--filter (buffer proc chunk)
  "Frame CHUNK from PROC as NDJSON lines and dispatch them to BUFFER."
  (ignore proc)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq claude-client--stdout (concat claude-client--stdout chunk))
      ;; stream-json is one complete object per line; a chunk can split a
      ;; line, so only consume up to the last newline and keep the tail.
      (let (pos)
        (while (setq pos (string-search "\n" claude-client--stdout))
          (let ((line (substring claude-client--stdout 0 pos)))
            (setq claude-client--stdout
                  (substring claude-client--stdout (1+ pos)))
            (unless (string-empty-p (string-trim line))
              (let ((msg (ignore-errors
                           (json-parse-string line
                                              :object-type 'alist
                                              :array-type 'list
                                              :null-object nil
                                              :false-object nil))))
                (when msg
                  (claude-client--handle-message buffer msg))))))))))

(defun claude-client--sentinel (buffer proc change)
  "Report PROC exiting into BUFFER, with CHANGE saying how."
  (unless (process-live-p proc)
    (when (buffer-live-p buffer)
      (let ((mid-turn (with-current-buffer buffer claude-client--turn-active))
            ;; Read from PROC before anything else touches it, and keep both:
            ;; CHANGE is the human-readable cause ("exited abnormally with
            ;; code 1", "killed by signal 15") while the status is what code
            ;; can branch on.  Recording them is what makes the event
            ;; evidence of how the process ended rather than an assertion
            ;; that it did -- see issue #62.
            (reason (string-trim (or change "")))
            ;; Guarded because this runs from Emacs' process machinery,
            ;; which swallows errors: signalling here would skip the state
            ;; clearing below and wedge the buffer against another turn --
            ;; the very thing that clearing exists to prevent.
            (status (and (processp proc) (process-exit-status proc))))
        (with-current-buffer buffer
          ;; The process dying ends any turn with it; leaving the flag set
          ;; would wedge the buffer against ever starting another.
          (setq claude-client--process nil
                claude-client--turn-active nil
                claude-client--turn-started nil)
          (claude-client--settle-prompt (if claude-client--interrupted
                                            'cancelled 'failed)))
        ;; A turn cut short by the process dying has to say so in the log.
        ;; The render model is the event list, so clearing the flag alone
        ;; leaves the transcript ending on whatever the model was doing --
        ;; typically a `tool-use' with no result, which reads exactly like a
        ;; turn still in flight.  Pushing after the flag is cleared so
        ;; subscribers and the mode line see the settled state.
        (when mid-turn
          (claude-client--push-event
           buffer (list :kind 'died :reason reason :status status)))
        (with-current-buffer buffer
          (claude-client--cancel-queued-prompts))))))

;;;; Faces
;;
;; The chrome (what the harness did) is faced separately from the model's
;; own prose (what it said), so the two are distinguishable at a glance.
;; Prose is rendered as org by `agent-backend-org-prose', which is what
;; org fontifies and folds.

(defface claude-client-banner-face
  '((t :inherit shadow :weight bold))
  "Face for the session banner and turn-end markers."
  :group 'claude-client)

(defface claude-client-prompt-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for a prompt the human sent."
  :group 'claude-client)

(defface claude-client-tool-face
  '((t :inherit font-lock-function-name-face))
  "Face for a tool call's name."
  :group 'claude-client)

(defface claude-client-tool-input-face
  '((t :inherit shadow))
  "Face for the arguments shown beside a tool call."
  :group 'claude-client)

(defface claude-client-tool-result-face
  '((t :inherit font-lock-comment-face))
  "Face for a tool's answer."
  :group 'claude-client)

(defface claude-client-note-face
  '((t :inherit font-lock-doc-face))
  "Face for a human note."
  :group 'claude-client)

(defface claude-client-pending-face
  '((t :inherit warning))
  "Face for the marker on a note that has not reached the model yet."
  :group 'claude-client)

(defface claude-client-error-face
  '((t :inherit error))
  "Face for a reported failure."
  :group 'claude-client)

;;;; Rendering

(defun claude-client--faced (text face)
  "Return TEXT propertized with FACE.
Uses the `face' property rather than `font-lock-face': the chrome must
keep its colour whatever font-lock decides for the surrounding org text,
and `face' outranks `font-lock-face' in a fontified buffer."
  (propertize text 'face face))

(defconst claude-client--tool-input-keys
  '(path file_path pattern command query url description)
  "Input keys worth showing beside a tool call, in order of preference.
A tool's whole input is often long (a diff, a file's new contents); the
point of the summary is to say *what* was touched, not to reproduce it.")

(defun claude-client--tool-input-summary (event)
  "Return a one-line summary of EVENT's tool input, or nil.
Prefers the first of `claude-client--tool-input-keys' present in the
input, so a call reads as \"[tool: apply_diff] /tmp/x\"."
  (let ((input (plist-get event :input)))
    (when (consp input)
      (when-let* ((key (seq-find (lambda (k) (assq k input))
                                 claude-client--tool-input-keys))
                  (val (alist-get key input)))
        (when (stringp val)
          (let ((line (car (split-string (string-trim val) "\n"))))
            (unless (string-empty-p line)
              (truncate-string-to-width line 60 nil nil "…"))))))))

(defconst claude-client--empty-field-regexp
  "\\`[ \t]*[a-z_][a-z0-9_ -]*:[ \t]*\\'"
  "A line that is a field label with no value, e.g. \"labels:\".
`gh issue view' answers with a dozen of these; they are pure noise in
the conversation.  Deliberately narrow -- lowercase label, nothing after
the colon -- so it cannot eat a real line of prose or code.")

(defun claude-client--tool-result-lines (text)
  "Return TEXT's lines, dropping ones that are an empty field label.
See `claude-client--empty-field-regexp' (issue #61)."
  (seq-remove (lambda (l)
                (string-match-p claude-client--empty-field-regexp l))
              (split-string text "\n")))

(defun claude-client--render-tool-result (event index)
  "Return the display string for tool-result EVENT at INDEX, or nil.
Bounded to `claude-client-tool-result-lines' unless INDEX is in
`claude-client--expanded-results' -- see that custom for why.  The
elision line carries INDEX as a `claude-client-result' text property, so
`claude-client-toggle-tool-result' can tell which result point is on
without re-deriving positions."
  (let ((text (string-trim (or (plist-get event :text) ""))))
    (unless (string-empty-p text)
      (let* ((lines (claude-client--tool-result-lines text))
             (limit claude-client-tool-result-lines)
             (expanded (memq index claude-client--expanded-results))
             (elided (and limit (not expanded)
                          (> (length lines) limit)))
             (shown (if elided (seq-take lines limit) lines))
             (body (claude-client--faced
                    (mapconcat (lambda (l) (concat "  → " l)) shown "\n")
                    'claude-client-tool-result-face)))
        (if (not shown)
            ;; Every line was an empty field label: nothing worth a row.
            nil
          (concat
           body
           (when elided
             (concat
              "\n"
              (claude-client--faced
               (format "  → … %d more line%s (TAB to expand)"
                       (- (length lines) limit)
                       (if (= 1 (- (length lines) limit)) "" "s"))
               'claude-client-pending-face)))))))))

(defun claude-client--render-event (event &optional index)
  "Return a display string for EVENT, or nil to skip it.
Structural chrome carries its own face; the model's prose is rendered as
org by `agent-backend-org-prose'.  A prompt opens a level-1 heading, a
tool call a level-3 heading, and its output a `:RESULT:' drawer, so the
conversation is an org outline the human can fold (issue #127).

INDEX is EVENT's position in `claude-client--events', needed only by
tool results to track expansion; it is optional so that callers and
tests can render a lone event."
  (pcase (plist-get event :kind)
    ('started
     (claude-client--faced
      (format "── claude %s ──" (or (plist-get event :model) ""))
      'claude-client-banner-face))
    ('text (agent-backend-org-prose (or (plist-get event :text) "")))
    ('tool-use
     (concat "*** "
             (claude-client--faced (format "[tool: %s]" (plist-get event :name))
                                   'claude-client-tool-face)
             (when-let* ((input (claude-client--tool-input-summary event)))
               (claude-client--faced (concat " " input)
                                     'claude-client-tool-input-face))))
    ('tool-result (claude-client--render-tool-result event index))
    ('finished
     (claude-client--faced
      (format "── %s ──" (or (plist-get event :subtype) "done"))
      'claude-client-banner-face))
    ('resumed
     (claude-client--faced
      (format "── resumed %s ──" (plist-get event :session))
      'claude-client-banner-face))
    ('interrupted
     (claude-client--faced "── interrupted ──" 'claude-client-banner-face))
    ;; Faced as an error, not a banner: unlike `interrupted' and `finished'
    ;; this end was not anyone's intent.  The reason is the sentinel's own
    ;; account of how the process ended, so the banner reports what was
    ;; observed; with no reason recorded it states only what it knows.
    ('died
     (claude-client--faced
      (let ((reason (plist-get event :reason)))
        (if (and reason (not (string-empty-p reason)))
            (format "── died mid-turn: %s ──" reason)
          "── died mid-turn ──"))
      'claude-client-error-face))
    ('error
     (claude-client--faced (format "  !! %s" (plist-get event :text))
                           'claude-client-error-face))
    ('note-dropped
     (claude-client--faced
      (format "  (dropped unsent note: %s)" (plist-get event :text))
      'claude-client-pending-face))
    ('prompt
     (concat "\n"
             (claude-client--faced
              (format "* %s" (agent-backend-org-heading (plist-get event :text)))
              'claude-client-prompt-face)
             (when-let* ((status (plist-get event :status)))
               (format " :%s:" status))))
    ('note
     (concat (claude-client--faced (format "> %s" (plist-get event :text))
                                   'claude-client-note-face)
             (when (plist-get event :pending)
               (claude-client--faced "  (pending)"
                                     'claude-client-pending-face))))
    ('notes-delivered
     (claude-client--faced
      (format "── %d note%s to carry forward ──"
              (length (plist-get event :notes))
              (if (= 1 (length (plist-get event :notes))) "" "s"))
      'claude-client-banner-face))
    (_ nil)))

(defun claude-client--render ()
  "Re-render this buffer's event log.
A tool result is wrapped in a `:RESULT:' drawer, so its output folds
away in the org outline.  Each result's rows carry a
`claude-client-result' property holding its event index, so
`claude-client-toggle-tool-result' can act on the result under point."
  (let ((at-end (eobp))
        (event-at-point (get-text-property (point) 'claude-client-event))
        (offset (- (point) (or (previous-single-property-change
                                (min (point-max) (1+ (point))) 'claude-client-event)
                               (point-min))))
        (old-point (point))
        (inhibit-read-only t)
        (open-groups (agent-backend--open-tool-groups))
        (index -1)
        tools response group)
    (erase-buffer)
    (cl-flet ((flush ()
                (agent-backend-insert-turn (nreverse tools) (nreverse response) group)
                (setq tools nil response nil group nil)))
      (dolist (event (append claude-client--events claude-client--queued-prompts))
        (setq index (1+ index))
        (when-let* ((s (claude-client--render-event event index)))
          (let* ((kind (plist-get event :kind))
                 (entry (concat (when (eq kind 'tool-result) ":RESULT:\n")
                                s (unless (string-suffix-p "\n" s) "\n")
                                (when (eq kind 'tool-result) ":END:\n")))
                 (entry (apply #'propertize entry 'claude-client-event event
                               (when (eq kind 'tool-result)
                                 (list 'claude-client-result index)))))
            (pcase kind
              ('prompt (flush) (insert entry))
              ((or 'tool-use 'tool-result)
               (unless group (setq group index))
               (push entry tools))
              (_ (push entry response))))))
      (flush))
    (agent-backend--fold-tool-groups open-groups)
    (goto-char
     (if at-end
         (point-max)
       (or (when-let* ((event-at-point)
                       (start (text-property-any (point-min) (point-max)
                                                 'claude-client-event event-at-point)))
             (min (+ start offset)
                  (1- (next-single-property-change
                       start 'claude-client-event nil (point-max)))))
           (min old-point (point-max)))))))

(defun claude-client--result-at-point ()
  "Return the event index of the tool result at point, or nil.
Also looks at the position before point, so the command still works with
point at end of line -- where `char-after' is the newline past the
property."
  (or (get-text-property (point) 'claude-client-result)
      (and (> (point) (point-min))
           (get-text-property (1- (point)) 'claude-client-result))))

;;;###autoload
(defun claude-client-toggle-tool-result ()
  "Show the tool result at point in full, or re-collapse it.
Results are bounded to `claude-client-tool-result-lines' so a large
payload cannot bury the model's prose; this reaches the rest.  The full
text was never discarded -- it is in `claude-client--events' -- so this
only flips display state and re-renders.

Point is restored by line rather than by character offset: expanding
rewrites the whole buffer, so the old position would otherwise land
somewhere unrelated."
  (interactive)
  (let ((index (claude-client--result-at-point)))
    (unless index
      (user-error "No tool result at point"))
    (let ((line (line-number-at-pos)))
      (setq claude-client--expanded-results
            (if (memq index claude-client--expanded-results)
                (delq index claude-client--expanded-results)
              (cons index claude-client--expanded-results)))
      (claude-client--render)
      (goto-char (point-min))
      (forward-line (1- line)))))

(defun claude-client-tab ()
  "Toggle the tool result at point, or fold the org outline.
TAB keeps its result-expansion meaning where a result is under point;
everywhere else it must stay org's own folding key, which is what the
outline is for (issue #127)."
  (interactive)
  (if (claude-client--result-at-point)
      (claude-client-toggle-tool-result)
    (org-cycle)))

;;;; Turns

(defun claude-client--prompt-with-notes (prompt)
  "Return PROMPT with this buffer's pending notes appended, and clear them.
Notes the human wrote before a turn started are carried into that turn's
prompt rather than dropped."
  (let ((carried claude-client--pending-notes))
    (setq claude-client--pending-notes nil)
    (if carried
        (concat prompt "\n\nNotes from the human:\n"
                (mapconcat (lambda (n) (concat "- " n)) carried "\n"))
      prompt)))

(defun claude-client--send-turn (proc text)
  "Write TEXT to PROC as one stream-json user turn."
  (process-send-string
   proc
   (concat (json-encode
            `((type . "user")
              (message . ((role . "user")
                          (content . [((type . "text") (text . ,text))])))))
           "\n")))

(defun claude-client--settle-prompt (status)
  "Record STATUS on the completed prompt heading."
  (when claude-client--active-prompt
    (plist-put claude-client--active-prompt :status status)
    (setq claude-client--active-prompt nil)))

(defun claude-client--cancel-queued-prompts ()
  "Keep the headings of prompts that can no longer be sent."
  (when claude-client--queued-prompts
    (dolist (prompt claude-client--queued-prompts)
      (plist-put prompt :status 'cancelled)
      (plist-put prompt :unsent t))
    (setq claude-client--events
          (append claude-client--events claude-client--queued-prompts)
          claude-client--queued-prompts nil)
    (claude-client--render)))

(defun claude-client--interrupt-context ()
  "Return instructions for the next turn after an intentional interrupt."
  (when claude-client--interrupted
    (concat "Your previous turn was interrupted before it finished, on "
            "purpose. Do not resume it; re-plan around the input below.\n\n")))

(defun claude-client--begin-prompt (event)
  "Send prompt EVENT as a new turn on this conversation's process."
  (let ((text (concat (claude-client--interrupt-context)
                      (claude-client--prompt-with-notes (plist-get event :text)))))
    (setq claude-client--active-prompt event
          claude-client--turn-active t
          claude-client--turn-started (float-time)
          claude-client--interrupted nil)
    (plist-put event :status 'running)
    (claude-client--push-event (current-buffer) event)
    (condition-case err
        (claude-client--send-turn claude-client--process text)
      (error
       (claude-client--settle-prompt 'failed)
       (setq claude-client--turn-active nil
             claude-client--turn-started nil)
       (claude-client--push-event (current-buffer)
                                 (list :kind 'error :text (error-message-string err)))
       (claude-client--cancel-queued-prompts)
       (signal (car err) (cdr err))))))

(defun claude-client--send-interrupt (proc)
  "Ask PROC to abandon the turn it is working on.
Writes the `interrupt' control request the CLI advertises as
`interrupt_receipt_v1' in its init capabilities.  The turn ends promptly
with `result'/`error_during_execution'; the session itself survives and
accepts further turns, so an interrupt costs the in-flight work and
nothing else."
  (process-send-string
   proc
   (concat (json-encode
            `((type . "control_request")
              (request_id . ,(format "int-%s" (float-time)))
              (request . ((subtype . "interrupt")))))
           "\n")))

;;;###autoload
(defun claude-client-interrupt ()
  "Abandon the turn this conversation is working on.
The partial work is lost; the session is not.  Use `n' to add a note
instead when the point is to redirect rather than to stop."
  (interactive)
  (unless (derived-mode-p 'claude-client-mode)
    (user-error "Not in a Claude conversation buffer"))
  (unless claude-client--turn-active
    (user-error "No turn is running"))
  (unless (process-live-p claude-client--process)
    (user-error "No live Claude process"))
  (when claude-client--interrupted
    (user-error "This turn is already being interrupted"))
  (setq claude-client--interrupted t)
  (claude-client--push-event (current-buffer) (list :kind 'interrupted))
  (claude-client--send-interrupt claude-client--process))

(defun claude-client--recent-conversation ()
  "Return the conversation a prompt typed from here most likely means.
This project's conversations first, another project's only when it has
none: a single conversation left open in a different repo should not
quietly capture a prompt about the file in front of you.  Within a tier
the most recently used wins, since `claude-client--buffers' filters
`buffer-list', whose order is recency -- the conversation last looked at
is the one meant.  Nil when there is no conversation at all, so callers
can decide to start one."
  (car (or (claude-client--project-buffers (claude-client--project-root))
           (claude-client--buffers))))

;;;###autoload
(defun claude-client-input (text)
  "Give TEXT to this conversation, whether or not a turn is running.
The input verb behind `s': it sends TEXT when the conversation is idle
and queues it as a separate turn when one is in flight.  It never
interrupts.  Use `claude-client-add-note' to pass context as a note."
  (interactive "sInput: ")
  (unless (derived-mode-p 'claude-client-mode)
    (user-error "Not in a Claude conversation buffer"))
  (if claude-client--turn-active
      (let ((event (list :kind 'prompt :text (string-trim text) :status 'queued)))
        (when (string-empty-p (plist-get event :text))
          (user-error "Empty prompt"))
        (setq claude-client--queued-prompts
              (append claude-client--queued-prompts (list event)))
        (claude-client--render))
    (claude-client-send text)))

;;;###autoload
(defun claude-client-send-prompt (&optional pick)
  "Compose the next turn of a Claude conversation and send it.
The `s' binding inside a conversation, and worth binding globally: run
from any buffer, this sends to the conversation
`claude-client--recent-conversation' resolves, because when you have
something to say you are usually looking at the code rather than at the
log (issue #79).  With PICK -- \\[universal-argument] -- choose from the
live conversations instead.  With no conversation anywhere it starts
one rather than refusing.

Text is written in a composition buffer split from the conversation's
own window; `C-c C-c' there sends it.  An active region in the buffer
this was called from seeds that buffer -- see
`agent-prompt-region-seed'."
  (interactive "P")
  (let* ((source (current-buffer))
         (conversation
          (cond
           (pick (claude-client--pick (claude-client--buffers)
                                      "Send to conversation: "))
           ((derived-mode-p 'claude-client-mode) (current-buffer))
           (t (claude-client--recent-conversation)))))
    (if (null conversation)
        ;; Nothing to continue: composing a first turn is what was meant,
        ;; the same fallback `claude-client-toggle' makes.
        (call-interactively #'claude-client-open)
      ;; The prompt splits the conversation's own window, not the code
      ;; window it was called from, so the draft sits under the log it
      ;; belongs to -- and a hidden conversation is shown first, since
      ;; there is otherwise no window to split.
      (let ((window (or (get-buffer-window conversation t)
                        (claude-client--display conversation))))
        (agent-prompt-read
         (lambda (text)
           (when (buffer-live-p conversation)
             ;; A turn can start while this draft is open.
             (with-current-buffer conversation (claude-client-input text))))
         nil (buffer-name conversation) window source)))))

;;;###autoload
(defun claude-client-send (prompt)
  "Send PROMPT as the next turn of this conversation.
Reuses the running CLI process, so the model keeps the session and its
context; `claude-client-start' is only needed for the first turn or
after the process has gone.  Refuses while a turn is in flight -- the
CLI reads one turn at a time, and writing a second would interleave
with the one being answered."
  (interactive "sPrompt: ")
  (unless (derived-mode-p 'claude-client-mode)
    (user-error "Not in a Claude conversation buffer"))
  (cond
   (claude-client--turn-active
    (user-error "A turn is already running; use `s' to queue another prompt"))
   ((not (process-live-p claude-client--process))
    ;; A killed process leaves the session id behind, and the transcript is
    ;; on disk, so the conversation can be picked up where it stopped --
    ;; point at `r' rather than `g', which would start a fresh session and
    ;; erase this log.
    (if claude-client--session-id
        (user-error
         "No live Claude process; `r' resumes this conversation (`g' starts a new one)")
      (user-error "No live Claude process; start one with `g'")))
   (t
    (claude-client--begin-prompt (list :kind 'prompt :text prompt :status nil)))))

;;;; Entry point

(defun claude-client--open (force-new)
  "Open a Claude conversation and compose its first prompt.
The conversation buffer is created and displayed first, with no process
yet, so the prompt can be composed in a split of the window it will
answer in.  Sending starts the CLI; aborting leaves an empty
conversation buffer, which `g' will reuse.

When FORCE-NEW is non-nil a fresh conversation buffer is always built,
so a running conversation is joined rather than restarted -- the
`claude-client-open-another' path.  Without it, called from inside a
conversation buffer (the `g' binding), that buffer is restarted in
place, exactly as `claude-client-start' does, so the composed prompt
replaces the existing log."
  (let* ((source (current-buffer))
         (buffer (if (and (not force-new)
                          (derived-mode-p 'claude-client-mode))
                     (current-buffer)
                   (claude-client--new-buffer)))
         (window (claude-client--display buffer)))
    (agent-prompt-read
     (lambda (text)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (claude-client-start text))))
     nil (buffer-name buffer) window source)))

;;;###autoload
(defun claude-client-open ()
  "Open a Claude conversation and compose its first prompt.
The conversation buffer is created and displayed first, with no process
yet, so the prompt can be composed in a split of the window it will
answer in.  Sending starts the CLI; aborting leaves an empty
conversation buffer, which `g' will reuse.

Called from inside a conversation buffer -- the `g' binding -- this
restarts that conversation in place, exactly as `claude-client-start'
does, so the composed prompt replaces the existing log."
  (interactive)
  (claude-client--open nil))

;;;###autoload
(defun claude-client-open-another ()
  "Open a second, parallel Claude conversation and compose its first prompt.
Always builds a fresh conversation buffer, never reusing or restarting
the one it is invoked from: a running conversation is joined, not
restarted.  `g' (`claude-client-open') is the restart; this is the
conversation `agent-backend-start-another' dispatches to under Claude,
so a working agent is left alone while another starts next to it."
  (interactive)
  (claude-client--open t))

;;;###autoload
(defun claude-client-start (prompt &optional resume-id)
  "Run PROMPT through a headless Claude and render it in a buffer.
From outside a conversation buffer this opens a new one for the current
project, named `*claude-client:<project>:<n>*', so conversations in
different projects (or several in one) coexist.  Called from inside a
conversation buffer -- the `g' binding -- it restarts that conversation
in place, replacing its log.  Use `claude-client-send' to continue the
one already running.

With RESUME-ID, reopen that past session instead of starting a new one,
so the model still has its history; `claude-client-resume' picks one
interactively.  The rendered log is replayed from that session's on-disk
transcript, so the conversation reads on rather than restarting empty.

Edits are routed through the mcp-emacs server's `apply_diff', so any
file change opens an ediff for the human to accept or reject."
  (interactive "sPrompt: ")
  (let ((buffer (if (derived-mode-p 'claude-client-mode)
                    ;; Called from a conversation buffer (`g'): restart this
                    ;; one in place rather than piling up a new buffer.
                    (current-buffer)
                  (claude-client--new-buffer))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'claude-client-mode)
        (claude-client-mode))
      ;; One conversation buffer, one subprocess.  Silently restarting would
      ;; orphan the running CLI -- and any ediff it is blocked on, which then
      ;; waits for a human whose answer no longer goes anywhere.
      (when claude-client--turn-active
        (user-error "A Claude run is already active here; `k' to kill it first"))
      ;; A previous conversation's process is replaced, not left behind.
      (when (process-live-p claude-client--process)
        (delete-process claude-client--process))
      (let ((inhibit-read-only t)) (erase-buffer))
      (setq claude-client--events nil
            claude-client--queued-prompts nil
            claude-client--active-prompt nil
            claude-client--stdout ""
            claude-client--session-id nil
            claude-client--interrupted nil
            ;; Indices into the log that was just discarded would
            ;; otherwise expand unrelated results in the new one.
            claude-client--expanded-results nil)
      (let ((proc (make-process
                   :name "claude-client"
                   :buffer nil
                   :command (claude-client--command resume-id)
                   :connection-type 'pipe
                   :noquery t
                   :filter (lambda (p c) (claude-client--filter buffer p c))
                   :sentinel (lambda (p c)
                               (claude-client--sentinel buffer p c)))))
        (setq claude-client--process proc)
        (when resume-id
          (claude-client--seed-from-transcript resume-id)
          (claude-client--push-event buffer (list :kind 'resumed
                                                  :session resume-id)))
        (claude-client--begin-prompt (list :kind 'prompt :text prompt :status nil))))
    (claude-client--display buffer)
    buffer))

(declare-function mcp-emacs-run--project-root "mcp-emacs-run" ())
(declare-function mcp-emacs-run-resume--session-files "mcp-emacs-run-resume" (root))
(declare-function mcp-emacs-run-resume--session-id "mcp-emacs-run-resume" (file))
(declare-function mcp-emacs-run-resume--label "mcp-emacs-run-resume" (file))
(declare-function mcp-emacs-run-resume--store-dir "mcp-emacs-run-resume" (root))
(declare-function mcp-emacs-run-resume--content-text "mcp-emacs-run-resume" (content))
(declare-function mcp-emacs-run-resume--noise-p "mcp-emacs-run-resume" (text))

;;;; History replay (issue #131)

;; The rendered log lives in the buffer, not on disk, so a crash used to
;; lose it even though the CLI's own store has the raw transcript.  Resuming
;; now replays that transcript into the event log, so the prompts, prose,
;; tool calls, and tool results come back instead of an empty buffer.

(defun claude-client--events-for-user-message (msg)
  "Return render events for a user MSG's content blocks.
A `tool_result' block becomes a `tool-result' event and a human `text'
block becomes a `prompt' event, mirroring how `claude-client--handle-
message' maps the live stream.  Injected command wrappers are skipped --
the same noise test the resume picker's first-prompt uses."
  (delq nil
        (mapcar
         (lambda (block)
           (let ((bt (alist-get 'type block)))
             (cond
              ((equal bt "tool_result")
               (let ((content (alist-get 'content block)))
                 (list :kind 'tool-result
                       :text (if (stringp content)
                                 content
                               (mapconcat
                                (lambda (c) (or (alist-get 'text c) ""))
                                content "\n")))))
              ((equal bt "text")
               (let ((text (string-trim (or (alist-get 'text block) ""))))
                 (unless (or (string-empty-p text)
                             (mcp-emacs-run-resume--noise-p text))
                   (list :kind 'prompt :text text))))
              (t nil))))
         (alist-get 'content msg))))

(defun claude-client--transcript-events (file)
  "Return render events for the conversation recorded in transcript FILE.
FILE is a Claude Code session store (NDJSON).  `assistant' lines
contribute their prose and tool calls, `user' lines their prompts and
tool results; the store's bookkeeping lines (queue-operation,
attachment, atis-latch, last-prompt) are skipped."
  (let ((json-object-type 'alist)
        (json-array-type 'list)
        (events nil))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((line (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))
               (obj (unless (string-empty-p (string-trim line))
                      (ignore-errors (json-read-from-string line)))))
          (when obj
            (let ((type (alist-get 'type obj)))
              (cond
               ((equal type "assistant")
                (setq events
                      (append events
                              (claude-client--events-for-message
                               (alist-get 'message obj)))))
               ((equal type "user")
                (setq events
                      (append events
                              (claude-client--events-for-user-message
                               (alist-get 'message obj)))))))))
        (forward-line 1)))
    events))

(defun claude-client--seed-from-transcript (session-id)
  "Set this buffer's event log from SESSION-ID's on-disk transcript.
A no-op when the transcript is missing or unreadable, so a resume never
fails just because the store is gone -- the CLI still reopens the
session's context from its own copy."
  (require 'mcp-emacs-run-resume)
  (let ((file (expand-file-name
               (concat session-id ".jsonl")
               (mcp-emacs-run-resume--store-dir (claude-client--project-root)))))
    (when (file-readable-p file)
      (setq claude-client--events
            (claude-client--transcript-events file)))))

;;;###autoload
(defun claude-client-resume ()
  "Pick a past Claude session for this project and reopen it here.
Reuses the on-disk session store and the labels the eat runner's picker
already builds -- the store is backend-agnostic, so a session started in
either runner can be resumed in this one."
  (interactive)
  (require 'mcp-emacs-run)
  (require 'mcp-emacs-run-resume)
  (let* ((root (mcp-emacs-run--project-root))
         (files (mcp-emacs-run-resume--session-files root)))
    (unless files
      (user-error "No past Claude sessions for this project"))
    (let* ((alist (mapcar (lambda (f)
                            (cons (mcp-emacs-run-resume--label f) f))
                          files))
           (pick (completing-read "Resume session: " alist nil t))
           (file (cdr (assoc pick alist))))
      (when file
        (let* ((session (mcp-emacs-run-resume--session-id file))
               (buffer (claude-client--new-buffer))
               (window (claude-client--display buffer)))
          (agent-prompt-read
           (lambda (text)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (claude-client-start text session))))
           nil (buffer-name buffer) window))))))

;;;; Rewind (issue #77)

;; The CLI has no native rewind: `--resume <session-id>' reopens a session
;; at its leaf and `--fork-session' only copies the leaf, so neither can
;; continue from a mid-session turn.  A rewind is built on the store
;; instead: truncate the transcript at the chosen turn into a new
;; fork-session file and resume that under a fresh id.  The original file
;; is never modified.

(defconst claude-client--rewind-marker "[rewound here]"
  "Prompt sent to the CLI when a rewind resumes a truncated fork.
The point of a rewind is the *context* -- the fork's history already ends
at the chosen turn.  This marker only gives the CLI a turn to answer, so
the model picks up from the truncated history and the log shows where the
fork resumed.")

(defun claude-client--transcript-file ()
  "Return this conversation's transcript file, or nil.
Resolved with the `mcp-emacs-run-resume' store mapping: the project root
becomes a slug under `mcp-emacs-run-resume-projects-root', with the
session id as the file-name stem.  Nil without a session id, since a
rewind needs a recorded transcript."
  (when claude-client--session-id
    (expand-file-name
     (concat claude-client--session-id ".jsonl")
     (mcp-emacs-run-resume--store-dir (claude-client--project-root)))))

(defun claude-client--rewind-prompts ()
  "Return this conversation's own past prompts, oldest first.
Every `:prompt' event's text, in log order -- the turns a rewind can
return to."
  (delq nil
        (mapcar (lambda (event)
                  (when (and (eq (plist-get event :kind) 'prompt)
                             (not (plist-get event :unsent)))
                    (plist-get event :text)))
                claude-client--events)))

(defun claude-client--rewind-label (n text)
  "Return the `completing-read' label for the N-th past prompt TEXT.
The turn number disambiguates prompts whose first line is the same, and
the text stays a single, readable line."
  (format "%d  %s"
          n
          (truncate-string-to-width
           (car (split-string (string-trim text) "\n"))
           80 nil nil "…")))

(defun claude-client--rewind-cut (lines n)
  "Return the 0-based index in LINES of the N-th genuine user turn.
LINES is a transcript's lines, in order.  A genuine user turn is a
`type:user' line carrying a human prompt rather than an injected wrapper
or a tool result -- the same test `mcp-emacs-run-resume--first-prompt'
makes.  Nil when LINES holds fewer than N such turns."
  (let ((json-object-type 'alist)
        (json-array-type 'vector)
        (index 0)
        (seen 0)
        cut)
    (while (and (null cut) (< index (length lines)))
      (let* ((line (nth index lines))
             (obj (unless (string-empty-p (string-trim line))
                    (ignore-errors (json-read-from-string line)))))
        (when (and obj (equal (alist-get 'type obj) "user"))
          (let* ((msg (alist-get 'message obj))
                 (text (mcp-emacs-run-resume--content-text
                        (and (listp msg) (alist-get 'content msg)))))
            (when (and text (not (mcp-emacs-run-resume--noise-p text)))
              (setq seen (1+ seen))
              (when (= seen n) (setq cut index))))))
      (setq index (1+ index)))
    cut))

(defun claude-client--rewind-truncate (file cut dest)
  "Write transcript FILE's lines through 0-based line CUT to DEST.
Lines after CUT are dropped; the result is a valid prefix transcript.
Returns DEST.  FILE is only read, so the original stays byte-identical."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (forward-line (1+ cut))
    (write-region (point-min) (point) dest nil 'silent))
  dest)

(defun claude-client--rewind-session-id ()
  "Return a fresh session-id stem for a forked transcript.
Only needs to be a unique file-name stem, so a timestamp plus a little
randomness is enough."
  (format "%s-%s"
          (format-time-string "%Y%m%d%H%M%S")
          (substring (md5 (format "%s-%s" (float-time) (random 1000000)))
                     0 8)))

(defun claude-client--rewind-launch (new-id)
  "Start a new conversation resuming forked session NEW-ID.
Reuses `claude-client-start', which replaces this buffer's process and
log and passes `--resume NEW-ID' to the CLI."
  (claude-client-start claude-client--rewind-marker new-id))

(defun claude-client--rewind-fork (file turn)
  "Fork transcript FILE at past TURN and launch the resumed fork.
TURN is 1-based, counting the genuine user turns in FILE.  The prefix
through that turn's user message is written to a new `<new-id>.jsonl'
beside FILE and resumed under the new id.  Returns the new session id;
FILE itself is left untouched."
  (let* ((lines (with-temp-buffer
                  (insert-file-contents file)
                  (split-string (buffer-substring-no-properties
                                 (point-min) (point-max))
                                "\n")))
         (cut (claude-client--rewind-cut lines turn))
         (new-id (claude-client--rewind-session-id))
         (dest (expand-file-name (concat new-id ".jsonl")
                                 (file-name-directory file))))
    (unless cut
      (user-error "Transcript has no turn %d to rewind to" turn))
    (claude-client--rewind-truncate file cut dest)
    (claude-client--rewind-launch new-id)
    new-id))

;;;###autoload
(defun claude-client-rewind ()
  "Continue this conversation from an earlier turn.
Pick one of this conversation's own past prompts; the on-disk transcript
is truncated at that turn into a new fork-session file, which is then
resumed under a fresh session id.  The discarded turns are gone from the
model's context -- but the original transcript is left untouched, and
file edits those turns made stay applied.

Refuses while a turn is in flight, and when the conversation has no
recorded transcript to fork."
  (interactive)
  (unless (derived-mode-p 'claude-client-mode)
    (user-error "Not in a Claude conversation buffer"))
  (when claude-client--turn-active
    (user-error "A turn is running; wait for it to end before rewinding"))
  (unless (or claude-client--session-id
              (process-live-p claude-client--process))
    (user-error "Nothing to rewind: no session and no live Claude process"))
  (require 'mcp-emacs-run)
  (require 'mcp-emacs-run-resume)
  (let ((file (claude-client--transcript-file)))
    (unless (and file (file-readable-p file))
      (user-error "No recorded transcript to rewind"))
    (let ((prompts (claude-client--rewind-prompts)))
      (when (< (length prompts) 2)
        (user-error "Nothing to rewind to: only one past prompt"))
      (let ((alist nil) (n 0))
        (dolist (text prompts)
          (setq n (1+ n))
          (push (cons (claude-client--rewind-label n text) n) alist))
        (setq alist (nreverse alist))
        (let* ((pick (completing-read "Rewind to: " alist nil t))
               (turn (cdr (assoc pick alist))))
          (claude-client--rewind-fork file turn))))))

(defun claude-client--label (buffer)
  "Return a `completing-read' label for conversation BUFFER.
The buffer name already carries project and number, so it only gains a
marker for whether the model is working."
  (format "%s%s"
          (buffer-name buffer)
          (with-current-buffer buffer
            (cond (claude-client--turn-active "  (working)")
                  ((process-live-p claude-client--process) "  (idle)")
                  (t "  (finished)")))))

;;;###autoload
(defun claude-client-list ()
  "Message the live Claude conversations."
  (interactive)
  (if-let* ((bufs (claude-client--buffers)))
      (message "Claude conversations:\n%s"
               (string-join (mapcar (lambda (b)
                                      (format "  %s" (claude-client--label b)))
                                    bufs)
                            "\n"))
    (message "No Claude conversations")))

(defun claude-client--pick (bufs &optional prompt)
  "Return one buffer from BUFS, asking with PROMPT when there is a choice.
Nil when BUFS is empty, so callers can decide what \"nothing yet\" means;
the sole buffer is returned without prompting."
  (cond
   ((null bufs) nil)
   ((= (length bufs) 1) (car bufs))
   (t (let* ((alist (mapcar (lambda (b) (cons (claude-client--label b) b)) bufs))
             (pick (completing-read (or prompt "Conversation: ") alist nil t)))
        (cdr (assoc pick alist))))))

;;;###autoload
(defun claude-client-switch ()
  "Choose a live Claude conversation and display it."
  (interactive)
  (let ((bufs (claude-client--buffers)))
    (unless bufs (user-error "No Claude conversations"))
    (when-let* ((buf (claude-client--pick bufs "Switch to conversation: ")))
      (claude-client--display buf))))

(defun claude-client--hide-window (window)
  "Hide WINDOW, or its whole frame when it is that frame's only window.
`delete-window' signals on a frame's sole window, and a conversation
given its own frame is a reasonable thing to have done, so iconify that
frame instead of refusing to toggle."
  (condition-case nil
      (delete-window window)
    ;; The sole-window case is reported as a plain `error', so it cannot be
    ;; caught by type; trying and falling back beats predicting it.
    (error (iconify-frame (window-frame window)))))

;;;###autoload
(defun claude-client-toggle ()
  "Toggle a conversation window for the current project.
With no conversation, start one.  With several, prompt for which to
toggle.  Mirrors `mcp-emacs-run-toggle', scoped to this project rather
than frame-wide so it does not reach past the project you are working in.

Frame-aware: a conversation shown on this frame is hidden, but one that
is only on another frame is raised rather than hidden -- asking to toggle
something you cannot see means you want to see it, and deleting a window
on a frame you are not looking at is worse than surprising."
  (interactive)
  (let* ((bufs (claude-client--project-buffers (claude-client--project-root)))
         (buf (claude-client--pick bufs "Toggle conversation: ")))
    (cond
     ((null buf) (call-interactively #'claude-client-open))
     ;; This frame: hide it.
     ((get-buffer-window buf) (claude-client--hide-window (get-buffer-window buf)))
     ;; Another frame only: raise that frame and select the window there.
     ((get-buffer-window buf t)
      (let ((window (get-buffer-window buf t)))
        (select-frame-set-input-focus (window-frame window))
        (select-window window)))
     (t (claude-client--display buf)))))

(defun claude-client-quit ()
  "Kill the CLI subprocess for this buffer."
  (interactive)
  (claude-client--settle-prompt 'cancelled)
  (when (process-live-p claude-client--process)
    (delete-process claude-client--process))
  (setq claude-client--process nil
        claude-client--turn-active nil
        claude-client--turn-started nil)
  (claude-client--cancel-queued-prompts)
  (claude-client--render))

;;;; agent-backend methods

(cl-defmethod agent-backend-connect ((_backend claude-client-backend))
  "Verify the Claude executable is present.
Claude has no connect handshake -- a conversation starts on the first
turn -- so this only checks the executable is runnable."
  (unless (executable-find claude-client-executable)
    (user-error "claude: executable %s not found" claude-client-executable))
  t)

(cl-defmethod agent-backend-quit ((backend claude-client-backend))
  "Kill the CLI subprocess for BACKEND's buffer."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client-quit)))))

(cl-defmethod agent-backend-send ((backend claude-client-backend) prompt)
  "Send PROMPT as the next turn of BACKEND's conversation."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client-send prompt)))))

(cl-defmethod agent-backend-input ((backend claude-client-backend) text)
  "Submit TEXT to BACKEND's conversation, even if a turn is running."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client-input text)))))

(cl-defmethod agent-backend-interrupt ((backend claude-client-backend))
  "Abandon the turn BACKEND's conversation is working on."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client-interrupt)))))

(cl-defmethod agent-backend-add-note ((backend claude-client-backend) text)
  "Add TEXT as a human note to BACKEND's conversation.
Uses Claude's native note machinery -- the pending-notes queue, drained
when the turn ends -- unchanged."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client-add-note text)))))

(cl-defmethod agent-backend-mention ((backend claude-client-backend) text)
  "Queue TEXT as a mention in BACKEND's conversation without sending a turn.
Deliberately not `claude-client-add-note', which is wrong for a mention
with nothing running: it drains *immediately*, delivering the mention as
a turn of its own.  Pointing at some code is not that; it should sit in
the conversation until the human's next prompt carries it along.

So the text is queued and logged, and nothing is delivered.  The queue
is `claude-client--pending-notes', whose existing drain already appends
carried text to the next prompt -- see
`claude-client--prompt-with-notes'."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((mention (string-trim text)))
          (unless (string-empty-p mention)
            ;; Coalesced like a note: mentioning the same lines twice
            ;; before the model has seen either says nothing new.
            (unless (member mention claude-client--pending-notes)
              (setq claude-client--pending-notes
                    (append claude-client--pending-notes (list mention))))
            ;; `pending' is the truth here: nothing is being delivered.
            (claude-client--push-event
             buffer (list :kind 'note :text mention :pending t))))))))

(cl-defmethod agent-backend-query ((_backend claude-client-backend) prompt callback)
  "Answer PROMPT with a one-shot `claude -p', passing stdout to CALLBACK.
No session, no conversation buffer, no event log: the CLI is invoked
once from the project root and its stdout handed over.  Asynchronous, so
Emacs stays responsive while the model thinks.

On a non-zero exit the user is told and CALLBACK is *not* called, so a
caller cannot mistake an error message for an answer.  Moved here from
`mcp-emacs-run--query-headless' (issue #56): the capability is Claude's,
not the eat terminal's, and the runner is on its way out."
  (let* ((default-directory
          (file-name-as-directory (agent-backend--current-project-root)))
         (out (generate-new-buffer " *claude-query-out*"))
         (err (generate-new-buffer " *claude-query-err*")))
    (make-process
     :name "claude-query"
     :buffer out
     :stderr err
     :noquery t
     :command (list claude-client-executable
                    "-p" prompt "--output-format" "text")
     :sentinel
     (lambda (proc _event)
       (when (memq (process-status proc) '(exit signal))
         (let ((code (process-exit-status proc))
               (output (with-current-buffer out (buffer-string)))
               (errtext (with-current-buffer err (buffer-string))))
           (unwind-protect
               (if (and (eq (process-status proc) 'exit) (zerop code))
                   (funcall callback output)
                 (message "claude query failed (exit %s): %s"
                          code (string-trim (if (string-empty-p errtext)
                                                output
                                              errtext))))
             (when (buffer-live-p out) (kill-buffer out))
             (when (buffer-live-p err) (kill-buffer err)))))))))

(cl-defmethod agent-backend-note-policy ((_backend claude-client-backend))
  "Return Claude's note delivery policy, which is always `:queue'.
Notes wait for the turn in flight to end on its own.  This was once
configurable (`claude-client-note-interrupts'), which meant a defcustom
silently decided whether typing abandoned the model's work; stopping a
turn is now only ever `claude-client-interrupt' (issue #69)."
  :queue)

(cl-defmethod agent-backend-turn-state ((backend claude-client-backend))
  "Return BACKEND's turn state from its buffer's stream-derived flags.
`working' while a turn is in flight (`claude-client--turn-active'),
`idle' when the CLI process is alive with no turn, `finished' otherwise
-- the same reading `claude-client--label' gives the picker.  Read from
the buffer, never the process alone: a live `--print' process that
already emitted `result' is idle, not working (issue #76)."
  (let ((buffer (oref backend buffer)))
    (cond
     ((not (buffer-live-p buffer)) 'finished)
     ((buffer-local-value 'claude-client--turn-active buffer) 'working)
     ((process-live-p (buffer-local-value 'claude-client--process buffer))
      'idle)
     (t 'finished))))

(cl-defmethod agent-backend-turn-elapsed ((backend claude-client-backend))
  "Return the seconds BACKEND's current turn has been running, or nil.
The difference between now and BACKEND's buffer's
`claude-client--turn-started' timestamp, non-nil only while a turn is in
flight -- so a settled or idle conversation reads nil, never a stale
count (issue #76)."
  (let ((buffer (oref backend buffer)))
    (when (and (buffer-live-p buffer)
               (buffer-local-value 'claude-client--turn-active buffer))
      (let ((started (buffer-local-value 'claude-client--turn-started buffer)))
        (and started (- (float-time) started))))))

;; Claude never emits permission or question requests: its gate is the
;; ediff review (mcp-emacs-ide), not a stream-json request.  The base
;; no-op defaults for reply-permission / reply-question apply.

(cl-defmethod agent-backend-list-sessions ((_backend claude-client-backend))
  "Return past Claude sessions from the on-disk resume store."
  (require 'mcp-emacs-run)
  (require 'mcp-emacs-run-resume)
  (let* ((root (mcp-emacs-run--project-root))
         (files (mcp-emacs-run-resume--session-files root)))
    (mapcar (lambda (f)
              (list :id (mcp-emacs-run-resume--session-id f)
                    :label (mcp-emacs-run-resume--label f)))
            files)))

(cl-defmethod agent-backend-resume ((backend claude-client-backend) _session)
  "Reopen a past Claude session through BACKEND's native picker."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client-resume)))))

;; History seeding is handled on the resume path (`claude-client-start'
;; replays the on-disk transcript -- see "History replay"), not through the
;; generic: Claude's render model is buffer-local events, and the seed needs
;; the session id, which only the resume path knows at seed time.  The base
;; default applies otherwise.  project-root is likewise nil -- Claude's
;; session store is project-scoped but the backend itself does not report a
;; root.

(cl-defmethod agent-backend-render ((backend claude-client-backend))
  "Re-render BACKEND's conversation buffer."
  (let ((buffer (oref backend buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (claude-client--render)))))

;;;; Help

(defconst claude-client--help-buffer-name "*claude-client help*"
  "Name of the buffer `claude-client-help' writes to.")

(defconst claude-client--help
  '(("s"       "say something: sends, or carries into the next turn")
    ("i"       "interrupt the turn, keeping the session")
    ("r"       "resume a past session here")
    ("A"       "start another conversation, leaving this one working")
    ("TAB"     "expand the tool result at point, else fold the org outline")
    ("?"       "toggle this help")
    ("C-c C-q" "kill the CLI process for this buffer")
    ("C-c C-r" "resume, by session id")
    ("C-c C-w" "rewind: continue this conversation from an earlier turn")
    ("C-c C-p" "show the effective permission allowlist and where each rule lives")
    ("q"       "bury the conversation"))
  "The bindings, as (KEY DESCRIPTION).
The destructive pair is spelled `C-c'-prefixed on purpose: `k' and `g'
stay evil motions here, see `claude-client--evil-keys'.")

(defun claude-client--display-help (buffer _alist)
  "Display help BUFFER in a plain window split from the conversation.
Returns the window, as a `display-buffer' action function must.
Mirrors `agent-session-overview--display-help', and for the same reason:
under a popup framework `q' in the help window would otherwise tear down
the conversation's popup along with the help.

An existing window already showing BUFFER is reused rather than split
from again, so repeated `?' cannot stack windows onto the same buffer
and squeeze the conversation out."
  (or (get-buffer-window buffer)
      (let* ((base (or (get-buffer-window (current-buffer))
                       (selected-window)))
             (window (split-window base nil 'below)))
        (set-window-buffer window buffer)
        window)))

;;;###autoload
(defun claude-client-help ()
  "Toggle the help describing what you can do from this conversation.
Showing it again when it is already up closes it: `?' is how the help is
dismissed as well as summoned, so reading the bindings never leaves a
window behind to clean up by hand."
  (interactive)
  (if-let* ((window (get-buffer-window claude-client--help-buffer-name)))
      ;; Delete the window rather than `quit-window': the help window is one
      ;; this command split off itself, so closing the help means taking the
      ;; split back.  `quit-window' would only bury the buffer and leave the
      ;; window showing whatever was there before, which is the same window
      ;; leak from the other side.  `ignore-errors' covers the sole-window
      ;; frame, where there is no split to undo.
      (progn (unless (ignore-errors (delete-window window) t)
               (quit-window nil window))
             (bury-buffer claude-client--help-buffer-name))
    (let ((display-buffer-alist
           (cons `(,(regexp-quote claude-client--help-buffer-name)
                   (claude-client--display-help))
                 display-buffer-alist)))
      (with-help-window claude-client--help-buffer-name
        (princ "Claude conversation\n\n")
        (dolist (binding claude-client--help)
          (princ (format "  %-8s %s\n" (car binding) (cadr binding))))
        (princ "\n`s' is the only input key: idle it sends, mid-turn it carries the\n")
        (princ "text into the next turn.  It never interrupts -- `i' does that, and\n")
        (princ "`i' then `s' is how you redirect the model now.\n")
        (princ "\nOne process per conversation, kept alive across turns, so `s'\n")
        (princ "continues the same session with its context.  If the process is\n")
        (princ "gone, `r' picks the session up where it stopped; `g' would start\n")
        (princ "a new one and erase this log.\n"))
      (when-let* ((window (get-buffer-window claude-client--help-buffer-name)))
        (fit-window-to-buffer window)))))

;;;; Major mode

(defvar claude-client-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'claude-client-open)
    (define-key map (kbd "k") #'claude-client-quit)
    (define-key map (kbd "s") #'claude-client-send-prompt)
    (define-key map (kbd "r") #'claude-client-resume)
    (define-key map (kbd "i") #'claude-client-interrupt)
    (define-key map (kbd "A") #'agent-backend-start-another)
    (define-key map (kbd "?") #'claude-client-help)
    (define-key map (kbd "TAB") #'claude-client-tab)
    (define-key map (kbd "C-c C-p") #'claude-client-show-allowlist)
    (define-key map (kbd "C-c C-w") #'claude-client-rewind)
    map)
  "Keymap for `claude-client-mode'.
The single-letter keys are only reachable in plain Emacs; under evil they
are shadowed by the normal-state map, so `claude-client--setup-evil'
re-registers them.  The evil-safe `C-c'-prefixed vocabulary lives in
`agent-backend-mode-map' and works either way.")

(defconst claude-client--evil-keys
  '(("s" . claude-client-send-prompt)
    ("r" . claude-client-resume)
    ("i" . claude-client-interrupt)
    ("A" . agent-backend-start-another)
    ("?" . claude-client-help)
    ;; Not single-letter, but evil's motion state does claim TAB
    ;; (`evil-jump-forward'), so it needs re-registering the same way.
    ("TAB" . claude-client-tab))
  "The single-letter bindings to re-register with evil.
Deliberately a subset of `claude-client-mode-map': `k' and `g' are left
to evil.  Both are vim motions (`evil-previous-line', the `gg' prefix)
and both had destructive commands behind them here -- `k' killed the CLI
process and `g' erased the log and started a new session -- so moving the
cursor up in a conversation silently ended it, and `gg' was dead because
`g' consumed the prefix.  Under evil they stay motions; the commands are
still reachable as `C-c C-q' and `C-c C-r' (see `agent-backend-mode-map')
and are listed by `?'.")

(declare-function evil-define-key* "evil-core"
                  (state keymap key def &rest bindings))

(defun claude-client--setup-evil ()
  "Bind `claude-client--evil-keys' in evil's normal and motion states.
Evil's state maps take precedence over a major mode's own keymap, so
without this every single-letter binding above is dead in a Doom-style
config -- `s' runs `evil-snipe-s', `k' moves the cursor up.  Evil is not
a dependency of this package (it must work in plain Emacs), so this is
called from an `evil-mode' load hook and is a no-op when evil is absent."
  (when (fboundp 'evil-define-key*)
    (pcase-dolist (`(,key . ,cmd) claude-client--evil-keys)
      (evil-define-key* '(normal motion) claude-client-mode-map
                        (kbd key) cmd))))

(with-eval-after-load 'evil
  (claude-client--setup-evil))

;; evil-snipe binds `s' in a *minor* mode map, which outranks even an
;; evil-registered major-mode map, so `s' would still snipe.  This is the
;; opt-out evil-snipe provides for exactly this case; magit, dired and
;; treemacs are on the same list by default.
(with-eval-after-load 'evil-snipe
  (when (boundp 'evil-snipe-disabled-modes)
    (add-to-list 'evil-snipe-disabled-modes 'claude-client-mode)))

(define-derived-mode claude-client-mode agent-backend-mode "claude"
  "Major mode for the terminal-free Claude conversation buffer.
Derives from `agent-backend-mode' (issue #41), so the shared keymap is
inherited and the buffer-local `agent-backend--instance' holds a fresh
`claude-client-backend' bound to this buffer."
  (setq-local truncate-lines nil)
  (setq-local agent-backend--instance
              (make-instance 'claude-client-backend
                             :buffer (current-buffer))))
(provide 'claude-client)
