;;; mcp-emacs-server.el --- HTTP MCP server running inside Emacs -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.15.2
;; Package-Requires: ((emacs "28.1") (web-server "0.1.2"))
;; Keywords: tools
;; URL: https://github.com/gbastkowski/mcp-emacs
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A Model Context Protocol server that runs inside the live Emacs
;; session and speaks the MCP streamable-HTTP transport.  Unlike the
;; Node.js server it does not shell out via emacsclient; tool calls are
;; dispatched directly to the `mcp-emacs-*' helpers, so they observe the
;; real buffers, windows, and Org state of the running session.
;;
;; Usage:
;;   (require 'mcp-emacs-server)
;;   (mcp-emacs-server-start)        ; default port 8765
;;
;; Then point an MCP client at it:
;;   { "type": "http", "url": "http://localhost:8765/mcp" }
;;
;; Two request shapes reach `mcp-emacs-server--handler':
;;
;; - `/mcp' -- the JSON-RPC surface.  Tools a human has to answer
;;   (`apply_diff') hold the connection open and reply from a callback
;;   rather than from the process filter; see there for why.
;; - `/permission-gate' -- not JSON-RPC, and deliberately not a tool.  The
;;   Claude CLI's `PreToolUse' hook posts a pending tool call here and
;;   blocks on the reply, which is what lets a human allow or deny it
;;   before it runs.  A *tool* would be worse than useless here: the model
;;   being gated could call it and approve itself.  So it lives off the
;;   registry, `tools/list' never mentions it, and the model has no name
;;   for it.

;;; Code:

(require 'mcp-emacs)
(require 'mcp-emacs-report)
(require 'mcp-emacs-gtd)
(require 'agent-permission)
(require 'web-server)
(require 'json)
(require 'cl-lib)

(defgroup mcp-emacs-server nil
  "MCP server hosted inside Emacs."
  :group 'tools)

(defcustom mcp-emacs-server-port 8765
  "TCP port the MCP HTTP server listens on."
  :type 'integer
  :group 'mcp-emacs-server)

(defconst mcp-emacs-server-protocol-version "2025-06-18"
  "MCP protocol version advertised in the initialize result.")

(defvar mcp-emacs-server--process nil
  "The running `web-server' process, or nil when stopped.")

;;;; Tool registry

(defun mcp-emacs-server--obj (&rest pairs)
  "Build a JSON object value from PAIRS preserving key order.
With no PAIRS, return an empty hash table so it encodes as `{}'
rather than `null' (an empty alist would)."
  (if (null pairs)
      (make-hash-table :test 'equal)
    (let (acc)
      (while pairs
        (push (cons (pop pairs) (pop pairs)) acc))
      (nreverse acc))))

(defun mcp-emacs-server--no-args ()
  "Schema for a tool that takes no arguments."
  (mcp-emacs-server--obj "type" "object" "properties" (mcp-emacs-server--obj)))

(defun mcp-emacs-server--prop (type description)
  "Build a JSON schema property of TYPE with DESCRIPTION."
  (mcp-emacs-server--obj "type" type "description" description))

(defun mcp-emacs-server--strings (description)
  "Build a JSON schema property for a list of strings with DESCRIPTION."
  (mcp-emacs-server--obj "type" "array" "items" (mcp-emacs-server--obj "type" "string")
                         "description" description))

(defun mcp-emacs-server--position-prop (which)
  "Build the schema for a WHICH (\"start\"/\"end\") line/column position object."
  (mcp-emacs-server--obj
   "type" "object"
   "description" (format "%s of the replacement region" (capitalize which))
   "properties" (mcp-emacs-server--obj
                 "line" (mcp-emacs-server--prop "integer" "1-based line number")
                 "column" (mcp-emacs-server--prop "integer" "1-based column number"))
   "required" (vector "line" "column")))

(defconst mcp-emacs-server--tools
  (list
   (list :name "get_buffer_content"
         :description "Get the content of the current Emacs buffer"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-buffer-content)))
   (list :name "get_buffer_filename"
         :description "Get the filename associated with the current Emacs buffer"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args)
                    (or (mcp-emacs-get-buffer-filename)
                        "Current buffer is not visiting a file")))
   (list :name "get_selection"
         :description "Get the current selection (region) in Emacs"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args)
                    (or (mcp-emacs-get-selection) "No active selection")))
   (list :name "open_file"
         :description "Open a file in the current Emacs window"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the file to open"))
                  "required" (vector "path"))
         :handler (lambda (args)
                    (let ((path (alist-get 'path args)))
                      (mcp-emacs-open-file path)
                      (format "Opened file: %s" path))))
   (list :name "get_current_clocked_task"
         :description "Get the Org task currently clocked in"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args)
                    (or (mcp-emacs-get-current-clocked-task)
                        "No task is currently clocked in")))
   (list :name "get_current_task_at_point"
         :description "Get the current Org task at point"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args)
                    (or (mcp-emacs-get-current-task-at-point)
                        "No current task at point")))
   (list :name "edit_file_region"
         :description "Edit a specific region in an Emacs buffer using line/column coordinates"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the file being edited")
                                "start" (mcp-emacs-server--position-prop "start")
                                "end" (mcp-emacs-server--position-prop "end")
                                "text" (mcp-emacs-server--prop "string" "Replacement text to insert within the range")
                                "save" (mcp-emacs-server--prop "boolean" "Save the buffer after applying the edit"))
                  "required" (vector "path" "start" "end" "text"))
         :handler (lambda (args)
                    (let ((start (alist-get 'start args))
                          (end (alist-get 'end args)))
                      (mcp-emacs-edit-file-region
                       (alist-get 'path args)
                       (alist-get 'line start) (alist-get 'column start)
                       (alist-get 'line end) (alist-get 'column end)
                       (alist-get 'text args)
                       (eq (alist-get 'save args) t)))))
   (list :name "insert_at_point"
         :description "Insert text at point or replace the current selection in Emacs"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "text" (mcp-emacs-server--prop "string" "Text to insert at the current point")
                                "replaceSelection" (mcp-emacs-server--prop "boolean" "Replace the active selection if one exists"))
                  "required" (vector "text"))
         :handler (lambda (args)
                    (mcp-emacs-insert-at-point
                     (alist-get 'text args)
                     (eq (alist-get 'replaceSelection args) t))))
   (list :name "goto_line"
         :description "Jump to a specific line/column or function name in the current buffer"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "line" (mcp-emacs-server--prop "integer" "1-based line number to jump to")
                                "column" (mcp-emacs-server--prop "integer" "1-based column to position the cursor at")
                                "functionName" (mcp-emacs-server--prop "string" "Function or symbol name to jump to (via imenu)")))
         :handler (lambda (args)
                    (mcp-emacs-goto-location
                     (alist-get 'line args)
                     (alist-get 'column args)
                     (alist-get 'functionName args))))
   (list :name "toggle_org_todo"
         :description "Toggle or set the TODO keyword at point in the current org heading"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "state" (mcp-emacs-server--prop "string" "Explicit TODO keyword to set")))
         :handler (lambda (args)
                    (mcp-emacs-toggle-org-todo (alist-get 'state args))))
   (list :name "describe_flycheck_info_at_point"
         :description "Get flycheck error/warning/info messages at the current cursor position"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-flycheck-info)))
   (list :name "get_error_context"
         :description "Summarize recent error-related buffers such as *Messages*, *Warnings*, or compilation logs"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-error-context)))
   (list :name "save_buffer"
         :description "Save the current buffer if it is visiting a file"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-save-buffer)))
   (list :name "close_buffer"
         :description "Close the current buffer, optionally saving it first"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "save" (mcp-emacs-server--prop "boolean" "Save the buffer before closing")))
         :handler (lambda (args)
                    (mcp-emacs-close-buffer (eq (alist-get 'save args) t))))
   (list :name "switch_buffer"
         :description "Switch to a named buffer in the current Emacs session"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "name" (mcp-emacs-server--prop "string" "Name of the buffer to switch to"))
                  "required" (vector "name"))
         :handler (lambda (args)
                    (mcp-emacs-switch-buffer (alist-get 'name args))))
   (list :name "diagnose_emacs"
         :description "Collect diagnostic information about the running Emacs, including exec-path and LSP clients"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-diagnose)))
   (list :name "get_env_vars"
         :description "List the environment variables currently visible to Emacs"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-env-vars)))
   (list :name "eval"
         :description "Evaluate an arbitrary Elisp expression in the current buffer context"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "expression" (mcp-emacs-server--prop "string" "Elisp expression to evaluate"))
                  "required" (vector "expression"))
         :handler (lambda (args)
                    (let* ((expr (alist-get 'expression args))
                           (form (car (read-from-string
                                       (format "(with-current-buffer (mcp-emacs--current-buffer) (progn %s))" expr)))))
                      (format "%s" (eval form t)))))
   (list :name "get_buffer_diagnostics"
         :description "Get code diagnostics for the current buffer (Flycheck or Flymake)"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-buffer-diagnostics)))
   (list :name "get_project_diagnostics"
         :description "Aggregate code diagnostics across open project buffers (includes LSP via Flymake); unopened files are not covered"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-project-diagnostics)))
   (list :name "get_workspace_folders"
         :description "List the project/workspace roots Emacs knows about"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-get-workspace-folders)))
   (list :name "list_project_files"
         :description "List the files tracked in the current project"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-list-project-files)))
   (list :name "switch_project"
         :description "Switch Emacs's active project so later tools operate in that context"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the project root"))
                  "required" (vector "path"))
         :handler (lambda (args)
                    (mcp-emacs-switch-project (alist-get 'path args))))
   (list :name "find_file_in_project"
         :description "Resolve a file by name within the current project and open it"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "name" (mcp-emacs-server--prop "string" "File name to find within the project"))
                  "required" (vector "name"))
         :handler (lambda (args)
                    (mcp-emacs-find-file-in-project (alist-get 'name args))))
   (list :name "imenu_list_symbols"
         :description "List the current buffer's symbols (functions, classes, variables) with line numbers"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-imenu-list-symbols)))
   (list :name "project_info"
         :description "Overview of the current project: root, active file, and tracked file count"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-project-info)))
   (list :name "xref_find_references"
         :description "Find references to an identifier (or the symbol at point) via xref"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "identifier" (mcp-emacs-server--prop "string" "Identifier to search for; defaults to the symbol at point")))
         :handler (lambda (args)
                    (mcp-emacs-xref-find-references (alist-get 'identifier args))))
   (list :name "xref_find_apropos"
         :description "Find symbols matching a pattern across the project via xref apropos"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "pattern" (mcp-emacs-server--prop "string" "Name pattern to match symbols against"))
                  "required" (vector "pattern"))
         :handler (lambda (args)
                    (mcp-emacs-xref-find-apropos (alist-get 'pattern args))))
   (list :name "treesit_info"
         :description "Tree-sitter node info at point: node type, range, and ancestor chain"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-treesit-info)))
   (list :name "list_open_editors"
         :description "List file-visiting buffers with their path, buffer name, and dirty flag"
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-list-open-editors)))
   (list :name "check_document_dirty"
         :description "Report whether the buffer visiting a file has unsaved changes"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the file"))
                  "required" (vector "path"))
         :handler (lambda (args)
                    (mcp-emacs-check-document-dirty (alist-get 'path args))))
   (list :name "apply_diff"
         :description "Propose new content for a file via an interactive review -- inline in the conversation for a small diff, ediff for a large one; the human explicitly accepts or rejects (editing first if they wish) and the tool returns applied (with final content), rejected, or timeout"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the file to change")
                                "new_content" (mcp-emacs-server--prop "string" "Proposed new content for the file")
                                "timeout" (mcp-emacs-server--prop "integer" "Timeout in seconds (default 120, capped at 600)"))
                  "required" (vector "path" "new_content"))
         ;; Async: the human has to answer this one, so the request is
         ;; deferred rather than blocking the process filter (which would
         ;; leave no command loop for the ediff panel).  `:handler' stays as
         ;; the synchronous fallback for callers that dispatch directly.
         :async-handler (lambda (args done)
                          (mcp-emacs-apply-diff-async
                           (alist-get 'path args)
                           (alist-get 'new_content args)
                           (alist-get 'timeout args)
                           done))
         :handler (lambda (args)
                    (mcp-emacs-apply-diff
                     (alist-get 'path args)
                     (alist-get 'new_content args)
                     (alist-get 'timeout args))))
   (list :name "git_commit"
         :description "Propose a commit via magit's commit dialog; the human confirms (C-c C-c), edits first, or aborts (C-c C-k); returns which happened plus the commit SHA when one was made.  Follows the same human-answered async deferral as apply_diff"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "message" (mcp-emacs-server--prop "string" "Proposed commit message")
                                "timeout" (mcp-emacs-server--prop "integer" "Timeout in seconds (default 120, capped at 600)"))
                  "required" (vector "message"))
         ;; Async, like apply_diff: the human has to answer this one, so
         ;; defer rather than block the process filter (which would leave
         ;; no command loop for the dialog).  `:handler' stays as the
         ;; synchronous fallback for callers that dispatch directly.
         :async-handler (lambda (args done)
                          (mcp-emacs-git-commit-async
                           (alist-get 'message args)
                           (alist-get 'timeout args)
                           done))
         :handler (lambda (args)
                    (mcp-emacs-git-commit
                     (alist-get 'message args)
                     (alist-get 'timeout args))))
   (list :name "propose_text"
         :description "Present draft text (a commit message, MR description, or similar) in an editable review buffer for the human to edit and approve; returns the final text once accepted (edited or not), or a rejected/timeout status when it is not"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "text" (mcp-emacs-server--prop "string" "Proposed draft text to review")
                                "label" (mcp-emacs-server--prop "string" "Optional name for the proposal, shown to the human in the review buffer")
                                "timeout" (mcp-emacs-server--prop "integer" "Timeout in seconds (default 120, capped at 600)"))
                  "required" (vector "text"))
         ;; Async, like apply_diff and git_commit: the human has to answer
         ;; this one, so defer rather than block the process filter (which
         ;; would leave no command loop for the review buffer).  `:handler'
         ;; stays as the synchronous fallback for callers that dispatch
         ;; directly.
         :async-handler (lambda (args done)
                          (mcp-emacs-propose-text-async
                           (alist-get 'text args)
                           (alist-get 'label args)
                           (alist-get 'timeout args)
                           done))
         :handler (lambda (args)
                    (mcp-emacs-propose-text
                     (alist-get 'text args)
                     (alist-get 'label args)
                     (alist-get 'timeout args))))
   (list :name "org_task_session"
         :description "Read a session task Org file: task heading, session id, status, and TODO checklist"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the session task Org file"))
                  "required" (vector "path"))
         :handler (lambda (args)
                    (mcp-emacs-org-task-read (alist-get 'path args))))
   (list :name "org_task_set_session_status"
         :description "Set the session status (Org keyword) of a session task file"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the session task Org file")
                                "status" (mcp-emacs-server--prop "string" "Org TODO keyword to set as the session status"))
                  "required" (vector "path" "status"))
         :handler (lambda (args)
                    (mcp-emacs-org-task-set-session-status
                     (alist-get 'path args)
                     (alist-get 'status args))))
   (list :name "org_task_set_item_status"
         :description "Set the Org keyword of a TODO item, identified by id property or heading text"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the session task Org file")
                                "item" (mcp-emacs-server--prop "string" "Item reference: its ID/CUSTOM_ID property, else its heading text")
                                "status" (mcp-emacs-server--prop "string" "Org TODO keyword to set on the item"))
                  "required" (vector "path" "item" "status"))
         :handler (lambda (args)
                    (mcp-emacs-org-task-set-item-status
                     (alist-get 'path args)
                     (alist-get 'item args)
                     (alist-get 'status args))))
   (list :name "org_task_append_note"
         :description "Append a progress note to the task body without altering existing content"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the session task Org file")
                                "note" (mcp-emacs-server--prop "string" "Progress note text to append"))
                  "required" (vector "path" "note"))
         :handler (lambda (args)
                    (mcp-emacs-org-task-append-note
                     (alist-get 'path args)
                     (alist-get 'note args))))
   (list :name "org_task_append_item"
         :description "Append a new TODO item as a child under the task heading"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the session task Org file")
                                "text" (mcp-emacs-server--prop "string" "Heading text for the new TODO item")
                                "keyword" (mcp-emacs-server--prop "string" "Optional Org TODO keyword; defaults to the first configured keyword"))
                  "required" (vector "path" "text"))
         :handler (lambda (args)
                    (mcp-emacs-org-task-append-item
                     (alist-get 'path args)
                     (alist-get 'text args)
                     (alist-get 'keyword args))))
   (list :name "org_task_wait_for_change"
         :description "Block until the session task file changes past a baseline token or a timeout elapses, then return the change flag and current session view"
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "path" (mcp-emacs-server--prop "string" "Absolute path to the session task Org file")
                                "token" (mcp-emacs-server--prop "integer" "Baseline change token from a prior read; omit to return immediately")
                                "timeout" (mcp-emacs-server--prop "integer" "Timeout in seconds (default 30, capped at 300)"))
                  "required" (vector "path"))
         ;; Async: a wait can occupy the process filter for up to its
         ;; 300-second cap, so the request is deferred and answered from a
         ;; timer instead.  `:handler' stays as the synchronous fallback for
         ;; callers that dispatch directly.
         :async-handler (lambda (args done)
                          (mcp-emacs-org-task-wait-for-change-async
                           (alist-get 'path args)
                           (alist-get 'token args)
                           (alist-get 'timeout args)
                           done))
         :handler (lambda (args)
                    (mcp-emacs-org-task-wait-for-change
                     (alist-get 'path args)
                     (alist-get 'token args)
                     (alist-get 'timeout args))))
   (list :name "org_capture"
         :description "Capture an item into the Org inbox (org-default-notes-file unless mcp-emacs-gtd-inbox-file is set) as a new top-level TODO entry."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "title" (mcp-emacs-server--prop "string" "Heading text of the new entry")
                                "body" (mcp-emacs-server--prop "string" "Optional text below the heading")
                                "keyword" (mcp-emacs-server--prop "string" "TODO keyword; defaults to TODO, empty for a plain note")
                                "tags" (mcp-emacs-server--strings "Tags for the entry")
                                "file" (mcp-emacs-server--prop "string" "Capture into this Org file instead of the inbox"))
                  "required" (vector "title"))
         :handler (lambda (args)
                    (mcp-emacs-gtd-capture (alist-get 'title args) (alist-get 'body args)
                                           (alist-get 'keyword args)
                                           (append (alist-get 'tags args) nil)
                                           (alist-get 'file args))))
   (list :name "org_list_tasks"
         :description "List Org tasks across the agenda files (or one file), with file, line, keyword, priority, heading, tags, schedule, deadline and outline path. MATCH uses Org tags/property match syntax, e.g. \"@home/NEXT\", \"/WAIT\", \"+project-someday/!\". Without MATCH, lists all open tasks."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "match" (mcp-emacs-server--prop "string" "Org match string")
                                "file" (mcp-emacs-server--prop "string" "Limit to this Org file")
                                "include_done" (mcp-emacs-server--prop "boolean" "Without MATCH, also list finished tasks")))
         :handler (lambda (args)
                    (mcp-emacs-gtd-list-tasks (alist-get 'match args) (alist-get 'file args)
                                              (eq (alist-get 'include_done args) t))))
   (list :name "org_agenda"
         :description "Show the Org agenda (scheduled items, deadlines, overdue tasks) for a day or a week, as Emacs renders it."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "span" (mcp-emacs-server--obj "type" "string" "enum" (vector "day" "week")
                                                              "description" "Length of the agenda; default day")
                                "date" (mcp-emacs-server--prop "string" "First day as YYYY-MM-DD; default today")))
         :handler (lambda (args)
                    (mcp-emacs-gtd-agenda (alist-get 'span args) (alist-get 'date args))))
   (list :name "org_update_task"
         :description "Change an Org task found by file and heading text (pass line from org_list_tasks when headings repeat): TODO keyword, priority, tags, SCHEDULED or DEADLINE. Empty priority, scheduled or deadline removes it. Dates accept Org syntax such as 2026-12-20, +1w or \"fri 10:00\"."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "file" (mcp-emacs-server--prop "string" "Org file containing the task")
                                "heading" (mcp-emacs-server--prop "string" "Heading text without keyword, priority or tags")
                                "line" (mcp-emacs-server--prop "integer" "Line of the heading, to pick among duplicates")
                                "keyword" (mcp-emacs-server--prop "string" "New TODO keyword; empty removes it")
                                "priority" (mcp-emacs-server--prop "string" "Priority letter such as A; empty removes it")
                                "tags" (mcp-emacs-server--strings "Replace all tags with these")
                                "add_tags" (mcp-emacs-server--strings "Tags to add")
                                "remove_tags" (mcp-emacs-server--strings "Tags to remove")
                                "scheduled" (mcp-emacs-server--prop "string" "New SCHEDULED date; empty removes it")
                                "deadline" (mcp-emacs-server--prop "string" "New DEADLINE date; empty removes it"))
                  "required" (vector "file" "heading"))
         :handler (lambda (args)
                    (mcp-emacs-gtd-update (alist-get 'file args) (alist-get 'heading args)
                                          (alist-get 'line args) args)))
   (list :name "org_refile_targets"
         :description "List the refile targets from org-refile-targets, optionally filtered by a substring."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "query" (mcp-emacs-server--prop "string" "Only targets containing this text")))
         :handler (lambda (args) (mcp-emacs-gtd-refile-targets (alist-get 'query args))))
   (list :name "org_refile"
         :description "Move an Org task, found by file and heading text, below a target named as org_refile_targets lists it."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "file" (mcp-emacs-server--prop "string" "Org file containing the task")
                                "heading" (mcp-emacs-server--prop "string" "Heading text of the task")
                                "line" (mcp-emacs-server--prop "integer" "Line of the heading, to pick among duplicates")
                                "target" (mcp-emacs-server--prop "string" "Refile target name"))
                  "required" (vector "file" "heading" "target"))
         :handler (lambda (args)
                    (mcp-emacs-gtd-refile (alist-get 'file args) (alist-get 'heading args)
                                          (alist-get 'target args) (alist-get 'line args))))
   (list :name "org_clock_in"
         :description "Start the Org clock on a task found by file and heading text. Use get_current_clocked_task to see the running clock."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "file" (mcp-emacs-server--prop "string" "Org file containing the task")
                                "heading" (mcp-emacs-server--prop "string" "Heading text of the task")
                                "line" (mcp-emacs-server--prop "integer" "Line of the heading, to pick among duplicates"))
                  "required" (vector "file" "heading"))
         :handler (lambda (args)
                    (mcp-emacs-gtd-clock-in (alist-get 'file args) (alist-get 'heading args)
                                            (alist-get 'line args))))
   (list :name "org_clock_out"
         :description "Stop the running Org clock and report the task and the time clocked."
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-gtd-clock-out)))
   (list :name "org_weekly_review"
         :description "Summarise the agenda files for a GTD weekly review: unprocessed inbox items, stuck projects (per org-stuck-projects), overdue tasks, waiting-for items and next actions per @context."
         :schema (mcp-emacs-server--no-args)
         :handler (lambda (_args) (mcp-emacs-gtd-review)))
   (list :name "report_tooling_issue"
         :description "File a bug report or feature request about mcp-emacs itself: the MCP server's tools or a plugin skill, as a GitHub issue on gbastkowski/mcp-emacs. Use this when a tool or skill from this tooling misbehaves or is missing a feature. Not for issues in arbitrary project repositories."
         :schema (mcp-emacs-server--obj
                  "type" "object"
                  "properties" (mcp-emacs-server--obj
                                "title" (mcp-emacs-server--prop "string" "Short, specific issue title")
                                "description" (mcp-emacs-server--prop "string" "Issue body. Include what happened, expected behaviour, and reproduction steps when reporting a bug.")
                                "kind" (mcp-emacs-server--obj
                                        "type" "string"
                                        "description" "Category applied as a GitHub label: bug, feature, skill, or server"
                                        "enum" (vector "bug" "feature" "skill" "server")))
                  "required" (vector "title"))
         :handler (lambda (args)
                    (mcp-emacs-report-tooling-issue
                     (alist-get 'title args)
                     (alist-get 'description args)
                     (alist-get 'kind args)))))
  "List of tool descriptors.  Each is a plist with :name :description :schema :handler.")

(defvar mcp-emacs-server-extra-tools nil
  "Tool descriptors registered by optional modules (e.g. orgspec).
Same plist shape as `mcp-emacs-server--tools' (:name :description
:schema :handler).  Modules push their descriptors here at load time so
they are exposed without editing the core tool list.")

(defun mcp-emacs-server--all-tools ()
  "Return the core tools followed by any registered extra tools."
  (append mcp-emacs-server--tools mcp-emacs-server-extra-tools))

(defun mcp-emacs-server--find-tool (name)
  "Return the tool descriptor whose :name equals NAME, or nil."
  (seq-find (lambda (tool) (string= (plist-get tool :name) name))
            (mcp-emacs-server--all-tools)))

;;;; Resource registry

(defconst mcp-emacs-server--resources
  (list
   (list :uri "org-tasks://all"
         :name "org-tasks"
         :description "All TODO items from org-mode agenda files"
         :mime "text/plain"
         :reader (lambda () (mcp-emacs-get-org-tasks)))
   (list :uri "buffer://messages"
         :name "messages-buffer"
         :description "Live contents of the *Messages* buffer"
         :mime "text/plain"
         :reader (lambda () (mcp-emacs-get-buffer-text "*Messages*")))
   (list :uri "buffer://warnings"
         :name "warnings-buffer"
         :description "Live contents of the *Warnings* buffer"
         :mime "text/plain"
         :reader (lambda () (mcp-emacs-get-buffer-text "*Warnings*"))))
  "List of resource descriptors.  Each is a plist with :uri :name :description :mime :reader.")

(defun mcp-emacs-server--find-resource (uri)
  "Return the resource descriptor whose :uri equals URI, or nil."
  (seq-find (lambda (res) (string= (plist-get res :uri) uri))
            mcp-emacs-server--resources))

;;;; JSON-RPC dispatch

(defun mcp-emacs-server--tools-list ()
  "Return the JSON value for a tools/list result."
  (mcp-emacs-server--obj
   "tools"
   (apply #'vector
          (mapcar (lambda (tool)
                    (mcp-emacs-server--obj
                     "name" (plist-get tool :name)
                     "description" (plist-get tool :description)
                     "inputSchema" (plist-get tool :schema)))
                  (mcp-emacs-server--all-tools)))))

(defun mcp-emacs-server--text-result (text)
  "Wrap TEXT as a tools/call result value."
  (mcp-emacs-server--obj
   "content" (vector (mcp-emacs-server--obj
                      "type" "text"
                      "text" (format "%s" (or text ""))))))

(defun mcp-emacs-server--tools-call (params &optional completion)
  "Execute a tools/call request described by PARAMS, return the result value.
When PARAMS names a tool declaring an `:async-handler' and COMPLETION is
given, dispatch through that handler with a thunk feeding the tool's text
result into COMPLETION and return the symbol `deferred'.  An
`:async-handler' called without COMPLETION cannot be answered here, so
refuse loudly rather than starting the blocking `:handler'.  A
synchronous tool is funcalled as today and its text result returned
wrapped."
  (let* ((name (alist-get 'name params))
         (args (alist-get 'arguments params))
         (tool (mcp-emacs-server--find-tool name))
         (async (and tool (plist-get tool :async-handler))))
    (unless tool
      (error "Unknown tool: %s" name))
    (if async
        (progn
          (unless completion
            (error "Tool %s declares :async-handler; a completion callback is required" name))
          (funcall async args
                   (lambda (text)
                     (funcall completion text)))
          'deferred)
      (mcp-emacs-server--text-result
       (funcall (plist-get tool :handler) args)))))

(defun mcp-emacs-server--tools-call-async (params id send)
  "Start the async tools/call described by PARAMS for request ID.
Call SEND with the finished JSON-RPC response object once the tool
resolves.  Return non-nil when PARAMS named an async tool and the call was
started, nil when the tool is synchronous and should be dispatched
normally.

Async tools are for reviews a human has to answer: blocking the process
filter would leave Emacs without a command loop to answer them in.
Delegates to `mcp-emacs-server--tools-call', which carries the single
rule deciding sync vs async dispatch; the completion callback here wraps
the tool's text as the JSON-RPC response for ID."
  (let* ((name (alist-get 'name params))
         (tool (mcp-emacs-server--find-tool name))
         (async (and tool (plist-get tool :async-handler))))
    (when async
      (mcp-emacs-server--tools-call
       params
       (lambda (text)
         (funcall send (mcp-emacs-server--result
                        id (mcp-emacs-server--text-result text)))))
      t)))

(defun mcp-emacs-server--resources-list ()
  "Return the JSON value for a resources/list result."
  (mcp-emacs-server--obj
   "resources"
   (apply #'vector
          (mapcar (lambda (res)
                    (mcp-emacs-server--obj
                     "uri" (plist-get res :uri)
                     "name" (plist-get res :name)
                     "description" (plist-get res :description)
                     "mimeType" (plist-get res :mime)))
                  mcp-emacs-server--resources))))

(defun mcp-emacs-server--resources-read (params)
  "Execute a resources/read request described by PARAMS, return the result value."
  (let* ((uri (alist-get 'uri params))
         (res (mcp-emacs-server--find-resource uri)))
    (unless res
      (error "Unknown resource: %s" uri))
    (let ((text (funcall (plist-get res :reader))))
      (mcp-emacs-server--obj
       "contents" (vector (mcp-emacs-server--obj
                           "uri" uri
                           "mimeType" (plist-get res :mime)
                           "text" (format "%s" (or text ""))))))))

(defun mcp-emacs-server--dispatch (request &optional completion)
  "Dispatch a parsed JSON-RPC REQUEST alist, returning a response alist or nil.
Returns nil for notifications, which require no response.  COMPLETION,
when given, is passed on for tools/call: a tool declaring an
`:async-handler' then returns a response whose result is the symbol
`deferred' and delivers its text through COMPLETION instead of
blocking."
  (let ((id (alist-get 'id request))
        (method (alist-get 'method request))
        (params (alist-get 'params request)))
    (cond
     ((null method) nil)
     ((string= method "initialize")
      (mcp-emacs-server--result
       id (mcp-emacs-server--obj
           "protocolVersion" mcp-emacs-server-protocol-version
           "capabilities" (mcp-emacs-server--obj
                           "tools" (mcp-emacs-server--obj)
                           "resources" (mcp-emacs-server--obj))
           "serverInfo" (mcp-emacs-server--obj
                         "name" "mcp-emacs" "version" "1.0.0"))))
     ((string= method "tools/list")
      (mcp-emacs-server--result id (mcp-emacs-server--tools-list)))
     ((string= method "tools/call")
      (condition-case err
          (mcp-emacs-server--result
           id (mcp-emacs-server--tools-call params completion))
        (error (mcp-emacs-server--error id -32603 (error-message-string err)))))
     ((string= method "resources/list")
      (mcp-emacs-server--result id (mcp-emacs-server--resources-list)))
     ((string= method "resources/read")
      (condition-case err
          (mcp-emacs-server--result id (mcp-emacs-server--resources-read params))
        (error (mcp-emacs-server--error id -32603 (error-message-string err)))))
     ;; Notifications (id absent) need no reply.
     ((null id) nil)
     (t (mcp-emacs-server--error id -32601 (format "Method not found: %s" method))))))

(defun mcp-emacs-server--result (id result)
  "Build a JSON-RPC success response for ID carrying RESULT."
  (mcp-emacs-server--obj "jsonrpc" "2.0" "id" id "result" result))

(defun mcp-emacs-server--error (id code message)
  "Build a JSON-RPC error response for ID with CODE and MESSAGE."
  (mcp-emacs-server--obj
   "jsonrpc" "2.0" "id" id
   "error" (mcp-emacs-server--obj "code" code "message" message)))

;;;; HTTP handling

(defun mcp-emacs-server--parse-body (request)
  "Parse the JSON body of web-server REQUEST into an alist, or nil."
  (let ((body (and (slot-boundp request 'body) (oref request body))))
    (when (and body (not (string-empty-p body)))
      ;; web-server reads the socket with :coding no-conversion, so the
      ;; request body arrives as raw UTF-8 bytes; decode before JSON parsing
      ;; so non-ASCII reaches buffers as proper characters instead of raw
      ;; bytes that make Emacs prompt for a coding system on save.
      (setq body (decode-coding-string body 'utf-8))
      (let ((json-object-type 'alist)
            (json-array-type 'vector)
            (json-key-type 'symbol))
        (json-read-from-string body)))))

(defun mcp-emacs-server--release-connection (process)
  "Delete PROCESS and drop its entry from the owning server's request list.
Cleanup for a connection held open with `:keep-alive'.  `ws-filter' only
prunes its `requests' list on the path that deletes the process itself,
and it leaves a kept-alive request with `ws-active' set, so a request
whose callback never deletes the process leaks the entry forever: the
list only grows, every later filter call scans the dead entries, and
`ws-stop' still holds their processes.  Doing both here is what makes
abandoning a review cost nothing."
  (when-let* ((server (plist-get (process-plist process) :server)))
    (setf (ws-requests server)
          (cl-remove-if (lambda (r) (eq process (ws-process r)))
                        (ws-requests server))))
  (when (process-live-p process)
    (delete-process process)))

(defcustom mcp-emacs-server-permission-timeout 100
  "Seconds a permission decision waits for the human before denying.
Kept under the hook script's own `curl' deadline so the human's Emacs is
what times out first, and the model is told a human did not answer
rather than that the gate broke."
  :type 'integer
  :group 'mcp-emacs)

(defun mcp-emacs-server--gate-decision (decision reason)
  "Return the PreToolUse hook reply for DECISION with REASON.
DECISION is `allow', `deny' or `timeout'; only `allow' allows, so an
unrecognised value denies rather than falling open."
  (mcp-emacs-server--obj
   "hookSpecificOutput"
   (mcp-emacs-server--obj
    "hookEventName" "PreToolUse"
    "permissionDecision" (if (eq decision 'allow) "allow" "deny")
    "permissionDecisionReason" (or reason ""))))

(defun mcp-emacs-server--permission-gate (payload process)
  "Raise PAYLOAD as a permission decision and answer PROCESS with it.
PAYLOAD is the parsed `PreToolUse' hook body.  Returns non-nil when the
decision was raised and PROCESS must be held open; nil when the payload
was unusable, which the caller answers immediately."
  (let* ((tool (alist-get 'tool_name payload))
         (input (alist-get 'tool_input payload))
         (cwd (alist-get 'cwd payload))
         ;; `tool_use_id' identifies the call the CLI is blocked on, so it
         ;; is the natural key.  Falling back to a generated one keeps a
         ;; payload without it answerable instead of dropping it.
         (id (or (alist-get 'tool_use_id payload)
                 (format "gate-%s" (random (expt 2 32)))))
         (reply
          (lambda (decision reason)
            (unwind-protect
                (when (process-live-p process)
                  (let ((json (json-encode
                               (mcp-emacs-server--gate-decision
                                decision reason))))
                    (ws-response-header
                     process 200 '("Content-Type" . "application/json"))
                    (process-send-string process json)))
              (mcp-emacs-server--release-connection process)))))
    (when tool
      (condition-case err
          (progn
            (agent-permission-request
             id tool input
             :cwd cwd
             :timeout mcp-emacs-server-permission-timeout
             :resolve reply)
            t)
        ;; A gate that cannot even be raised must still answer, or the CLI
        ;; waits out its own timeout with no explanation.
        (error
         (funcall reply 'deny
                  (format "Permission gate could not be raised in Emacs: %s"
                          (error-message-string err)))
         t)))))

(defun mcp-emacs-server--handler (request)
  "Top-level `web-server' handler for an MCP REQUEST."
  (with-slots (process headers) request
    (let* ((is-post (assoc :POST headers))
           (path (cdr is-post))
           (rpc (ignore-errors (mcp-emacs-server--parse-body request))))
      (cond
       ;; The permission gate: not JSON-RPC, and not a tool -- the model
       ;; being gated must not be able to call it.  Held open like an async
       ;; tool, because a human answers it.
       ((and is-post (equal path "/permission-gate"))
        (if (and rpc (mcp-emacs-server--permission-gate rpc process))
            (throw 'close-connection :keep-alive)
          (let ((json (json-encode
                       (mcp-emacs-server--gate-decision
                        'deny "Permission gate received an unusable payload."))))
            (ws-response-header process 200
                                '("Content-Type" . "application/json"))
            (process-send-string process json))))
       ;; POST with a JSON-RPC body: the normal MCP request path.
       ((and is-post rpc)
        ;; Async tools (human-answered reviews) must not block the filter:
        ;; hold the connection open, return to the event loop, and write the
        ;; response from the tool's callback.  `:keep-alive' tells
        ;; `ws-filter' to leave this process undeleted.
        (if (and (equal (alist-get 'method rpc) "tools/call")
                 (alist-get 'id rpc)
                 (mcp-emacs-server--tools-call-async
                  (alist-get 'params rpc)
                  (alist-get 'id rpc)
                  (lambda (response)
                    ;; Answering a dead client is pointless, but releasing
                    ;; the connection is not: the cleanup sits outside the
                    ;; liveness check so a client that gave up waiting --
                    ;; a timed-out MCP call, a killed CLI -- still frees
                    ;; the socket and its request entry.
                    (unwind-protect
                        (when (process-live-p process)
                          (let ((json (json-encode response)))
                            (ws-response-header
                             process 200 '("Content-Type" . "application/json"))
                            (process-send-string process json)))
                      (mcp-emacs-server--release-connection process)))))
            (throw 'close-connection :keep-alive)
          (let* ((response (mcp-emacs-server--dispatch rpc)))
            (if response
                (let ((json (json-encode response)))
                  (ws-response-header process 200
                                      '("Content-Type" . "application/json"))
                  (process-send-string process json))
              ;; Notification: 202 Accepted, empty body.
              (ws-response-header process 202 '("Content-Type" . "application/json"))))))
       ;; Anything else: minimal health response.
       (t
        (ws-response-header process 200 '("Content-Type" . "text/plain"))
        (process-send-string process "mcp-emacs server\n"))))))

;;;; Lifecycle

;;;###autoload
(defun mcp-emacs-server-running-p ()
  "Return non-nil when the MCP HTTP server is running."
  (and mcp-emacs-server--process t))

;;;###autoload
(defun mcp-emacs-server-start ()
  "Start the MCP HTTP server on `mcp-emacs-server-port'."
  (interactive)
  (when (mcp-emacs-server-running-p)
    (mcp-emacs-server-stop))
  (setq mcp-emacs-server--process
        (ws-start
         '(((:GET . ".*") . mcp-emacs-server--handler)
           ((:POST . ".*") . mcp-emacs-server--handler))
         mcp-emacs-server-port))
  ;; The listening socket is a normal process; without this Emacs asks
  ;; "Active processes exist; kill them?" on quit.
  (let ((proc (ws-process mcp-emacs-server--process)))
    (when (processp proc)
      (set-process-query-on-exit-flag proc nil)))
  (message "mcp-emacs server listening on http://localhost:%d" mcp-emacs-server-port)
  mcp-emacs-server--process)

;;;###autoload
(defun mcp-emacs-server-ensure ()
  "Start the MCP server if it is not already running; return its URL.
Idempotent: safe to call repeatedly, e.g. from `config.el' on startup
or from a launcher script via `emacsclient --eval'."
  (interactive)
  (unless (mcp-emacs-server-running-p)
    (mcp-emacs-server-start))
  (format "http://localhost:%d/mcp" mcp-emacs-server-port))

;;;###autoload
(defun mcp-emacs-server-stop ()
  "Stop the MCP HTTP server if running."
  (interactive)
  (when (mcp-emacs-server-running-p)
    (ws-stop mcp-emacs-server--process)
    (setq mcp-emacs-server--process nil)
    (message "mcp-emacs server stopped")))

(provide 'mcp-emacs-server)

;; Optional modules that register onto `mcp-emacs-server-extra-tools' are
;; loaded here, *after* `provide': they require this file in turn, so
;; requiring them at the top would be circular.  Loading them at all is what
;; makes their tools exist before a client's initialize handshake reads the
;; tool list -- left to autoload they register only once something else
;; happens to call into them, which for a whole session is never, and the
;; client then never learns the tools are there.  Soft, so a checkout
;; without orgspec still serves the core tools.
(require 'orgspec-mcp nil t)

;;; mcp-emacs-server.el ends here
