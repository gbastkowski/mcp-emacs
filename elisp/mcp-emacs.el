;;; mcp-emacs.el --- Helper functions for MCP Emacs -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.14.0
;; Package-Requires: ((emacs "28.1"))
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

;; Helper entry points invoked by the MCP server; load this file and
;; ensure the Emacs server is running before starting the MCP server.

;;; Code:

(require 'subr-x nil t)
(require 'org nil t)
(require 'org-agenda nil t)
(require 'ediff nil t)
(require 'diff nil t)
(require 'agent-propose)

(defvar ediff-control-buffer)
(defvar ediff-quit-hook)
(declare-function ediff-buffers "ediff" (buffer-a buffer-b &optional startup-hooks job-name))
(declare-function ediff-really-quit "ediff-util" (reverse-default-keep-variants))
;; agent-backend is a soft dependency here: only the client modes load it,
;; so the review resolution consults it behind an `fboundp' guard.
(declare-function agent-backend--visible-conversation "agent-backend" ())

;; magit and with-editor are soft dependencies: the `git_commit' helpers
;; below defer to magit's commit dialog and refuse clearly when magit is
;; not installed, so these symbols are only referenced from behind that
;; load guard.  The declarations keep the byte-compiled file clean when
;; magit is absent (as it is in the batch test Emacs).
(defvar with-editor-post-finish-hook)
(defvar with-editor-post-cancel-hook)
(defvar with-editor-filter-visit-hook)
(defvar with-editor-cancel-query-functions)
(declare-function magit-commit-create "magit-commit" (&optional args))
(declare-function magit-commit-message-buffer "magit-commit" ())
(declare-function magit-git-lines "magit-git" (&rest args))
(declare-function magit-rev-parse "magit-git" (&rest args))
(declare-function with-editor-cancel "with-editor" (force))

(defun mcp-emacs--current-buffer ()
  "Return the buffer associated with the currently selected window."
  (window-buffer (frame-selected-window (selected-frame))))

(defun mcp-emacs-get-buffer-content ()
  "Return the full text of the current buffer without properties."
  (with-current-buffer (mcp-emacs--current-buffer)
    (buffer-substring-no-properties (point-min) (point-max))))

(defun mcp-emacs-get-buffer-filename ()
  "Return the filename associated with the current buffer, or nil."
  (with-current-buffer (mcp-emacs--current-buffer)
    (buffer-file-name)))

(defun mcp-emacs-get-selection ()
  "Return the active region text for the current buffer, or nil."
  (with-current-buffer (mcp-emacs--current-buffer)
    (when (use-region-p)
      (buffer-substring-no-properties (region-beginning) (region-end)))))

(defun mcp-emacs-open-file (path)
  "Open PATH in the current window and return PATH."
  (find-file path)
  path)

(defun mcp-emacs--line-column-position (line column)
  "Return buffer position for 1-based LINE and COLUMN."
  (let ((line (if (and (integerp line) (> line 0)) line 1))
        (column (if (and (integerp column) (> column 0)) column 1)))
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- line))
      (let* ((line-start (line-beginning-position))
             (line-end (line-end-position))
             (line-length (- line-end line-start))
             (offset (min (max 0 (1- column)) line-length)))
        (+ line-start offset)))))

(defun mcp-emacs--normalize-position (pos)
  "Normalize an imenu position POS to a numeric buffer position."
  (cond
   ((markerp pos) (marker-position pos))
   ((overlayp pos) (overlay-start pos))
   ((numberp pos) pos)
   ((and (consp pos) (numberp (car pos))) (car pos))
   (t nil)))

(defun mcp-emacs--find-imenu-position (target entries)
  "Find TARGET in imenu ENTRIES and return its position."
  (catch 'mcp-emacs--found
    (dolist (entry entries nil)
      (cond
       ((or (null entry)
            (and (stringp (car entry))
                 (string-prefix-p "*" (car entry))))
        nil)
       ((and (consp entry) (imenu--subalist-p entry))
        (let ((child (mcp-emacs--find-imenu-position target (cdr entry))))
          (when child (throw 'mcp-emacs--found child))))
       ((and (consp entry)
             (stringp (car entry))
             (string= target (car entry)))
        (let ((pos (mcp-emacs--normalize-position (cdr entry))))
          (when pos (throw 'mcp-emacs--found pos))))))))

(defun mcp-emacs--goto-function (name)
  "Jump to imenu entry NAME and return non-nil when found."
  (when (and (stringp name)
             (not (string-empty-p name))
             (require 'imenu nil t))
    (let* ((index (imenu--make-index-alist t))
           (pos (mcp-emacs--find-imenu-position name index)))
      (when pos
        (goto-char pos)
        t))))

(defun mcp-emacs-goto-location (line column function-name)
  "Move point to LINE/COLUMN or FUNCTION-NAME in the current buffer."
  (let* ((buffer (mcp-emacs--current-buffer))
         (line (if (and (integerp line) (> line 0)) line nil))
         (column (if (and (integerp column) (> column 0)) column nil))
         (fn (and (stringp function-name)
                  (not (string-empty-p function-name))
                  function-name)))
    (with-current-buffer buffer
      (cond
       (fn
        (unless (mcp-emacs--goto-function fn)
          (error "Function %s not found" fn))
        (when column (move-to-column (1- column) t))
        (recenter)
        (format "Moved to function %s (line %d, column %d)"
                fn
                (line-number-at-pos)
                (1+ (current-column))))
       (line
        (goto-char (point-min))
        (forward-line (1- line))
        (when column (move-to-column (1- column) t))
        (recenter)
        (format "Moved to line %d, column %d" (line-number-at-pos) (1+ (current-column))))
       (t
        (error "Either line or function-name must be provided"))))))

(defun mcp-emacs-toggle-org-todo (state)
  "Toggle the TODO state at the current heading. When STATE is non-nil, set it explicitly."
  (unless (derived-mode-p 'org-mode)
    (error "Not in an org buffer"))
  (save-excursion
    (org-back-to-heading t)
    (let* ((current (org-get-todo-state))
           (next (cond
                  ((and (stringp state) (not (string-empty-p state))) state)
                  ((null state) (or (org-get-todo-state) (car org-todo-keywords-1)))
                  (t nil))))
      (if next
          (progn
            (org-todo next)
            (format "Set TODO state to %s" next))
        (org-todo 'next)
        (format "Advanced TODO state%s"
                (if current (format " (now %s)" (org-get-todo-state)) ""))))))

(defun mcp-emacs-get-current-clocked-task ()
  "Return the heading of the currently clocked Org task, or nil when no clock is active."
  (when (org-clocking-p)
    (let ((marker (and (boundp 'org-clock-marker) org-clock-marker)))
      (when (and marker (marker-buffer marker))
        (with-current-buffer (marker-buffer marker)
          (save-excursion
           (goto-char marker)
           (org-back-to-heading t)
           (org-get-heading t t t t)))))))

(defun mcp-emacs-get-current-task-at-point ()
  "Return the heading of the Org task at point, or nil when point is not in a task context."
  (with-current-buffer (mcp-emacs--current-buffer)
    (when (derived-mode-p 'org-mode)
      (save-excursion
        (org-back-to-heading t)
        (when (org-get-todo-state)
          (org-get-heading t t t t))))))

(defun mcp-emacs-edit-file-region (path start-line start-column end-line end-column replacement save)
  "Replace the text in PATH between START and END with REPLACEMENT.
START-LINE/START-COLUMN and END-LINE/END-COLUMN are 1-based coordinates."
  (unless (and (stringp path) (not (string-empty-p path)))
    (error "Path must be a non-empty string"))
  (let* ((buffer (or (get-file-buffer path) (find-file-noselect path)))
         (s-line (if (and (integerp start-line) (> start-line 0)) start-line 1))
         (s-col (if (and (integerp start-column) (> start-column 0)) start-column 1))
         (e-line (if (and (integerp end-line) (> end-line 0)) end-line 1))
         (e-col (if (and (integerp end-column) (> end-column 0)) end-column 1))
         (text (or replacement "")))
    (with-current-buffer buffer
      (let ((start (mcp-emacs--line-column-position s-line s-col))
            (end (mcp-emacs--line-column-position e-line e-col)))
        (when (> start end)
          (error "Start position %d:%d must be before end position %d:%d" s-line s-col e-line e-col))
        (let ((inhibit-read-only t))
          (save-excursion
            (goto-char start)
            (delete-region start end)
            (insert text)))
        (when save (save-buffer))
        (format "Edited %s at %d:%d-%d:%d%s"
                path
                s-line
                s-col
                e-line
                e-col
                (if save " (saved)" ""))))))

(defun mcp-emacs-insert-at-point (text replace-selection)
  "Insert TEXT at point. When REPLACE-SELECTION is non-nil and a region is active, replace it."
  (let ((buffer (mcp-emacs--current-buffer))
        (payload (or text "")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (had-selection (use-region-p))
            (inserted-length (length payload)))
        (if (and replace-selection had-selection)
            (let ((start (region-beginning))
                  (end (region-end)))
              (delete-region start end)
              (goto-char start)
              (insert payload)
              (format "Replaced selection (%d chars) with %d chars"
                      (- end start)
                      inserted-length))
          (progn
            (insert payload)
            (if replace-selection
                (format "No selection active; inserted %d chars at point" inserted-length)
              (format "Inserted %d chars at point" inserted-length))))))))

(defun mcp-emacs-save-buffer ()
  "Save the current buffer if it is visiting a file."
  (with-current-buffer (mcp-emacs--current-buffer)
    (if (buffer-file-name)
        (progn
          (save-buffer)
          (format "Saved buffer: %s" (buffer-name)))
      "Current buffer is not visiting a file")))

(defun mcp-emacs-close-buffer (save)
  "Close the current buffer, saving when SAVE is non-nil."
  (with-current-buffer (mcp-emacs--current-buffer)
    (let ((name (buffer-name)))
      (cond
       ((and save (not (buffer-file-name)))
        "Current buffer is not visiting a file")
       ((and (buffer-modified-p) (not save))
        "Buffer has unsaved changes")
       (t
        (when save
          (save-buffer))
        (kill-buffer (current-buffer))
        (format "Closed buffer: %s" name))))))

(defun mcp-emacs-switch-buffer (name)
  "Switch to the buffer named NAME."
  (let ((buffer (get-buffer name)))
    (if buffer
        (progn
          (switch-to-buffer buffer)
          (format "Switched to buffer: %s" (buffer-name buffer)))
      "Buffer not found")))

(defun mcp-emacs-get-flycheck-info ()
  "Return flycheck messages at point, or a status message."
  (with-current-buffer (mcp-emacs--current-buffer)
    (if (bound-and-true-p flycheck-mode)
        (let ((errors (flycheck-overlay-errors-at (point))))
          (if errors
              (mapconcat
               (lambda (err)
                 (format "%s: %s [%s]"
                         (flycheck-error-level err)
                         (flycheck-error-message err)
                         (flycheck-error-checker err)))
               errors
               "\n")
            "No flycheck messages at point"))
      (or (let ((msgs (mcp-emacs--flymake-diagnostics-at (point))))
            (when msgs (mapconcat #'identity msgs "\n")))
          "Flycheck mode not active"))))

(defun mcp-emacs--flymake-diagnostics-at (pos)
  "Return flymake diagnostic strings at POS, or nil."
  (when (and (fboundp 'flymake-diagnostics) (bound-and-true-p flymake-mode))
    (mapcar
     (lambda (d)
       (format "%s: %s"
               (flymake-diagnostic-type d)
               (flymake-diagnostic-text d)))
     (flymake-diagnostics pos))))

(defun mcp-emacs--buffer-diagnostics (buffer)
  "Return the code-diagnostics lines for BUFFER, or nil when none apply.
Detects the active checker (Flycheck or Flymake).  Returns nil when
neither is active or the buffer has no diagnostics, so callers can decide
how to present an empty result."
  (with-current-buffer buffer
    (cond
     ((bound-and-true-p flycheck-mode)
      (let ((errors (flycheck-current-errors)))
        (when errors
          (mapconcat
           (lambda (err)
             (format "%s:%s: %s: %s [%s]"
                     (or (flycheck-error-line err) "?")
                     (or (flycheck-error-column err) "?")
                     (flycheck-error-level err)
                     (flycheck-error-message err)
                     (flycheck-error-checker err)))
           errors
           "\n"))))
     ((bound-and-true-p flymake-mode)
      (let ((diags (flymake-diagnostics)))
        (when diags
          (mapconcat
           (lambda (d)
             (format "%s: %s: %s"
                     (line-number-at-pos (flymake-diagnostic-beg d))
                     (flymake-diagnostic-type d)
                     (flymake-diagnostic-text d)))
           diags
           "\n"))))
     (t nil))))

(defun mcp-emacs-get-buffer-diagnostics ()
  "Return the code diagnostics for the current buffer via Flycheck or Flymake.
Detects which backend is active; returns a status message when neither is
active or there are no diagnostics."
  (let ((buffer (mcp-emacs--current-buffer)))
    (or (mcp-emacs--buffer-diagnostics buffer)
        (with-current-buffer buffer
          (if (or (bound-and-true-p flycheck-mode)
                  (bound-and-true-p flymake-mode))
              "No diagnostics in buffer"
            "Neither Flycheck nor Flymake is active")))))

(defun mcp-emacs-get-project-diagnostics ()
  "Aggregate code diagnostics across the current project.
Collects Flycheck/Flymake diagnostics from every live buffer whose file
is under the project root; because eglot feeds diagnostics through
Flymake, LSP diagnostics are included for managed open buffers.  Files
that are not open in a buffer are not covered.  Returns a status message
when not inside a project or when nothing is found."
  (condition-case err
      (if (not (require 'project nil t))
          "project.el is not available"
        (let ((proj (with-current-buffer (mcp-emacs--current-buffer)
                      (project-current))))
          (if (not proj)
              "Not inside a project"
            (let* ((root (expand-file-name (project-root proj)))
                   (sections
                    (delq nil
                          (mapcar
                           (lambda (buf)
                             (with-current-buffer buf
                               (when (and buffer-file-name
                                          (string-prefix-p
                                           root (expand-file-name buffer-file-name)))
                                 (when-let ((lines (mcp-emacs--buffer-diagnostics buf)))
                                   (format "%s:\n%s" buffer-file-name lines)))))
                           (buffer-list)))))
              (if sections
                  (string-join sections "\n\n")
                "No diagnostics in open project buffers")))))
    (error (error-message-string err))))

(defun mcp-emacs-get-error-context ()
  "Summarize recent error-related buffers."
  (let* ((max-chars 2000)
         (known-buffers '("*Backtrace*" "*Compile-Log*" "*compilation*" "*Messages*" "*Warnings*" "*Async-native-compile-log*"))
         (dynamic (let (matches)
                    (dolist (buf (buffer-list) matches)
                      (let ((name (buffer-name buf)))
                        (when (and name
                                   (string-match-p "\\(error\\|warning\\|backtrace\\|compile\\|log\\)" (downcase name)))
                          (push name matches))))))
         (targets (delete-dups (append known-buffers dynamic)))
         (results '()))
    (dolist (name targets)
      (when-let ((buf (get-buffer name)))
        (with-current-buffer buf
          (let* ((raw (buffer-substring-no-properties (point-min) (point-max)))
                 (snippet (if (> (length raw) max-chars)
                              (concat (substring raw 0 max-chars) "\n... [truncated]")
                            raw))
                 (trimmed (string-trim snippet)))
            (push (format "Buffer: %s\n%s"
                          name
                          (if (string-empty-p trimmed)
                              "[Buffer is empty]"
                            trimmed))
                  results)))))
    (if results
        (mapconcat #'identity (nreverse results) "\n\n---\n\n")
      "No error-related buffers were found.")))

(defun mcp-emacs-get-buffer-text (name)
  "Return the full text of buffer NAME."
  (let ((buf (get-buffer name)))
    (if (not buf)
        (format "[Buffer %s not found]" name)
      (with-current-buffer buf
        (let* ((raw (buffer-substring-no-properties (point-min) (point-max)))
               (trimmed (string-trim raw)))
          (if (string-empty-p trimmed)
              "[Buffer is empty]"
            raw))))))

(defun mcp-emacs-get-org-tasks ()
  "Return formatted org-mode tasks from agenda files."
  (let ((result '()))
    (org-map-entries
     (lambda ()
       (let* ((heading (org-get-heading t t t t))
              (todo-state (org-get-todo-state))
              (tags (org-get-tags))
              (file (buffer-file-name))
              (priority (org-get-priority (thing-at-point 'line)))
              (scheduled (org-get-scheduled-time (point)))
              (deadline (org-get-deadline-time (point))))
         (when todo-state
           (push (format "* [%s] %s%s%s\n  File: %s%s%s"
                         todo-state
                         (if (> priority 0)
                             (format "[#%c] " (org-priority-to-value priority))
                           "")
                         heading
                         (if tags (format " :%s:" (mapconcat #'identity tags ":")) "")
                         file
                         (if scheduled (format "\n  SCHEDULED: %s" (format-time-string "%Y-%m-%d %a" scheduled)) "")
                         (if deadline (format "\n  DEADLINE: %s" (format-time-string "%Y-%m-%d %a" deadline)) ""))
                 result))))
     t
     'agenda)
    (if result
        (mapconcat #'identity (reverse result) "\n\n")
      "No tasks found")))

(defun mcp-emacs-get-env-vars ()
  "Return Emacs environment variables as a newline-delimited string."
  (let* ((entries (copy-sequence process-environment))
         (sorted (sort entries #'string-lessp)))
    (if sorted
        (mapconcat #'identity sorted "\n")
      "Environment is empty")))

(defun mcp-emacs--format-list (items)
  "Format ITEMS as a bullet list."
  (if items
      (mapconcat (lambda (item) (format "  - %s" item)) items "\n")
    "  [none]"))

(defun mcp-emacs--check-commands (commands)
  "Return availability strings for COMMANDS."
  (mapcar
   (lambda (cmd)
     (format "%s: %s"
             cmd
             (if (executable-find cmd)
                 "FOUND"
               "MISSING")))
   commands))

(defun mcp-emacs--collect-lsp-workspaces ()
  "Collect LSP workspaces from active lsp-mode buffers."
  (when (require 'lsp-mode nil t)
    (let ((seen (make-hash-table :test 'eq))
          (entries '()))
      (dolist (buf (buffer-list))
        (with-current-buffer buf
          (when (and (boundp 'lsp-mode) lsp-mode (fboundp 'lsp-workspaces))
            (dolist (ws (lsp-workspaces))
              (unless (gethash ws seen)
                (puthash ws t seen)
                (push (mcp-emacs--describe-workspace ws) entries))))))
      (nreverse entries))))

(defun mcp-emacs--describe-workspace (workspace)
  "Return a human-readable summary for WORKSPACE."
  (let* ((client (when (fboundp 'lsp--workspace-client)
                   (lsp--workspace-client workspace)))
         (server (when (and client (fboundp 'lsp--client-server-id))
                   (lsp--client-server-id client)))
         (root (when (fboundp 'lsp--workspace-root)
                 (lsp--workspace-root workspace)))
         (status (when (fboundp 'lsp--workspace-status)
                   (lsp--workspace-status workspace))))
    (format "%s (root: %s, status: %s)"
            (or server "unknown")
            (or root "?")
            (or status "unknown"))))

(defun mcp-emacs-diagnose ()
  "Return a diagnostic report about the current Emacs session."
  (let* ((basic (list
                 (format "Emacs version: %s" emacs-version)
                 (format "System type: %s" system-type)
                 (format "System configuration: %s" system-configuration)
                 (when (boundp 'doom-version)
                   (format "Doom version: %s" doom-version))))
         (exec (mapcar (lambda (path) (format "  - %s" path)) exec-path))
         (commands '("semgrep" "deno" "typescript-language-server" "metals"))
         (command-results (mcp-emacs--check-commands commands))
         (workspaces (mcp-emacs--collect-lsp-workspaces))
         (sections (list
                    (concat "Basic Info:\n"
                            (mcp-emacs--format-list (delq nil basic)))
                    (concat "exec-path:\n"
                            (if exec
                                (mapconcat #'identity exec "\n")
                              "  [empty]"))
                    (concat "Command availability:\n"
                            (mcp-emacs--format-list command-results))
                    (concat "LSP workspaces:\n"
                            (if workspaces
                                (mcp-emacs--format-list workspaces)
                              "  [none detected or lsp-mode not active]")))))
    (mapconcat #'identity sections "\n\n")))

(defun mcp-emacs--flatten-imenu (entries prefix)
  "Flatten imenu ENTRIES into (name . position) pairs, prefixing nested names with PREFIX."
  (let (result)
    (dolist (entry entries (nreverse result))
      (cond
       ((null entry) nil)
       ((and (stringp (car entry)) (string-prefix-p "*" (car entry))) nil)
       ((and (consp entry) (imenu--subalist-p entry))
        (setq result
              (nconc (nreverse (mcp-emacs--flatten-imenu
                                (cdr entry)
                                (concat prefix (car entry) "/")))
                     result)))
       ((and (consp entry) (stringp (car entry)))
        (let ((pos (mcp-emacs--normalize-position (cdr entry))))
          (when pos
            (push (cons (concat prefix (car entry)) pos) result))))))))

(defun mcp-emacs-imenu-list-symbols ()
  "List the current buffer's symbols (functions, classes, variables) with line numbers."
  (with-current-buffer (mcp-emacs--current-buffer)
    (if (not (require 'imenu nil t))
        "imenu is not available"
      (let* ((index (ignore-errors (imenu--make-index-alist t)))
             (flat (and index (mcp-emacs--flatten-imenu index ""))))
        (if flat
            (mapconcat
             (lambda (pair)
               (format "%d: %s"
                       (line-number-at-pos (cdr pair))
                       (car pair)))
             (sort flat (lambda (a b) (< (cdr a) (cdr b))))
             "\n")
          "No symbols found in buffer")))))

(defun mcp-emacs--xref-format (items)
  "Format xref ITEMS as file:line: summary lines."
  (if (not items)
      "No matches found"
    (mapconcat
     (lambda (item)
       (let* ((summary (substring-no-properties (xref-item-summary item)))
              (loc (xref-item-location item))
              (file (ignore-errors (xref-location-group loc)))
              (line (ignore-errors (xref-location-line loc))))
         (format "%s:%s: %s"
                 (or file "?")
                 (or line "?")
                 summary)))
     items
     "\n")))

(defun mcp-emacs-xref-find-references (identifier)
  "Find references to IDENTIFIER (or the symbol at point) via xref."
  (with-current-buffer (mcp-emacs--current-buffer)
    (unless (require 'xref nil t)
      (error "xref is not available"))
    (let* ((backend (xref-find-backend))
           (id (if (and (stringp identifier) (not (string-empty-p identifier)))
                   identifier
                 (xref-backend-identifier-at-point backend))))
      (unless id
        (error "No identifier given or found at point"))
      (mcp-emacs--xref-format
       (xref-backend-references backend id)))))

(defun mcp-emacs-xref-find-apropos (pattern)
  "Find symbols matching PATTERN across the project via xref apropos."
  (with-current-buffer (mcp-emacs--current-buffer)
    (unless (require 'xref nil t)
      (error "xref is not available"))
    (unless (and (stringp pattern) (not (string-empty-p pattern)))
      (error "A non-empty pattern is required"))
    (mcp-emacs--xref-format
     (xref-backend-apropos (xref-find-backend) pattern))))

(defun mcp-emacs-project-info ()
  "Return an overview of the current project: root, active file, and size."
  (with-current-buffer (mcp-emacs--current-buffer)
    (if (not (require 'project nil t))
        "project.el is not available"
      (let ((proj (project-current)))
        (if (not proj)
            "Not inside a project"
          (let* ((root (project-root proj))
                 (file (buffer-file-name))
                 (files (ignore-errors (project-files proj)))
                 (count (length files)))
            (string-join
             (delq nil
                   (list (format "Project root: %s" root)
                         (when file (format "Active file: %s" file))
                         (format "Tracked files: %d" count)))
             "\n")))))))

(defun mcp-emacs-treesit-info ()
  "Return tree-sitter node info at point: node type, range, and ancestor chain."
  (with-current-buffer (mcp-emacs--current-buffer)
    (cond
     ((not (and (fboundp 'treesit-available-p) (treesit-available-p)))
      "Tree-sitter is not available in this Emacs")
     ((not (treesit-parser-list))
      "No tree-sitter parser active in this buffer")
     (t
      (let ((node (treesit-node-at (point))))
        (if (not node)
            "No tree-sitter node at point"
          (let (chain)
            (let ((n node))
              (while n
                (push (format "%s [%d-%d]"
                              (treesit-node-type n)
                              (treesit-node-start n)
                              (treesit-node-end n))
                      chain)
                (setq n (treesit-node-parent n))))
            (format "Node at point: %s\nAncestors (leaf -> root):\n%s"
                    (treesit-node-type node)
                    (mapconcat (lambda (s) (concat "  " s))
                               (nreverse chain)
                               "\n")))))))))

;;;; Org task session sync
;;
;; A "session task file" is an Org file whose first top-level heading is
;; the task.  Its TODO keyword is the *session status*; its `SESSION'
;; property holds the session id (a plain label).  Child headings of the
;; task are the TODO checklist items.  Progress notes are appended to the
;; task's body; new items are appended as children under the task
;; heading.  The AI mutates only items it can identify (by `ID'/
;; `CUSTOM_ID' property, else heading text) and never reorders, deletes,
;; or rewrites human-authored items.  All edits go through the live
;; buffer; nothing saves to disk unless a tool is defined to save.

(defun mcp-emacs-org-task--buffer-for-path (path)
  "Return the live Org buffer for PATH, opening it if needed.
Signal a `user-error' with a friendly message when PATH is not a
readable file so callers can surface plain text instead of a raw error."
  (unless (and (stringp path) (not (string-empty-p path)))
    (user-error "No task file path was provided"))
  (let ((expanded (expand-file-name path)))
    (or (get-file-buffer expanded)
        (if (file-readable-p expanded)
            (find-file-noselect expanded)
          (user-error "Task file is not readable: %s" path)))))

(defun mcp-emacs-org-task--token ()
  "Return the change token for the current buffer.
The token is the buffer's `buffer-chars-modified-tick', which advances
on every edit, so a caller can detect subsequent changes."
  (buffer-chars-modified-tick))

(defun mcp-emacs-org-task--goto-task ()
  "Move point to the first task heading in the current buffer.
Return non-nil on success, nil when the buffer has no heading."
  (goto-char (point-min))
  (or (org-at-heading-p)
      (outline-next-heading)))

(defun mcp-emacs-org-task--item-id ()
  "Return the ID or CUSTOM_ID property of the heading at point, or nil."
  (or (org-entry-get (point) "ID")
      (org-entry-get (point) "CUSTOM_ID")))

(defun mcp-emacs-org-task--item-headings ()
  "Return the direct child headings of the task as (id . heading) pairs."
  (save-excursion
    (when (mcp-emacs-org-task--goto-task)
      (let ((items '())
            (task-level (org-current-level)))
        (org-map-entries
         (lambda ()
           (when (= (org-current-level) (1+ task-level))
             (push (cons (mcp-emacs-org-task--item-id)
                         (org-get-heading t t t t))
                   items)))
         nil 'tree)
        (nreverse items)))))

(defun mcp-emacs-org-task--find-item (ref)
  "Move point to the child item identified by REF, or return nil.
REF matches an item's ID/CUSTOM_ID property when present, otherwise
its heading text.  Point is left on the matching heading on success."
  (when (and (stringp ref) (not (string-empty-p ref))
             (mcp-emacs-org-task--goto-task))
    (let ((task-level (org-current-level))
          (found nil))
      (save-restriction
        (org-narrow-to-subtree)
        (goto-char (point-min))
        (org-map-entries
         (lambda ()
           (when (and (not found)
                      (= (org-current-level) (1+ task-level))
                      (or (equal ref (mcp-emacs-org-task--item-id))
                          (equal ref (org-get-heading t t t t))))
             (setq found (point))))
         nil 'tree))
      (when found
        (goto-char found)
        t))))

(defun mcp-emacs-org-task-read (path)
  "Return a structured, readable summary of the session task file at PATH.
Reflects live buffer state, including unsaved edits.  Returns friendly
plain text for a missing/invalid path or a file with no task heading."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (save-excursion
          (if (not (mcp-emacs-org-task--goto-task))
              "No task heading found in file"
            (let* ((heading (org-get-heading t t t t))
                   (status (or (org-get-todo-state) "(no status)"))
                   (session (or (org-entry-get (point) "SESSION") "(no session id)"))
                   (items (mcp-emacs-org-task--item-headings))
                   (lines
                    (list (format "Task: %s" heading)
                          (format "Session: %s" session)
                          (format "Status: %s" status)
                          "TODO:")))
              (if (null items)
                  (setq lines (append lines (list "  [empty checklist]")))
                (save-excursion
                  (mcp-emacs-org-task--goto-task)
                  (let ((task-level (org-current-level)))
                    (org-map-entries
                     (lambda ()
                       (when (= (org-current-level) (1+ task-level))
                         (setq lines
                               (append lines
                                       (list (format "  - [%s] %s"
                                                     (or (org-get-todo-state) " ")
                                                     (org-get-heading t t t t)))))))
                     nil 'tree))))
              (setq lines (append lines
                                  (list (format "Token: %d"
                                                (mcp-emacs-org-task--token)))))
              (mapconcat #'identity lines "\n")))))
    (user-error (error-message-string err))))

(defvar mcp-emacs-org-task-event-functions nil
  "Abnormal hook run with (EVENT) after an org-task write succeeds.
EVENT is a plist: `:kind' (`session-status' / `item-status' / `note' /
`item-added'), `:path', and kind-specific keys.

These are **observations, not commands**.  The Org file is the aggregate
and owns this state (issue #39); an event says \"Org changed\", and
nothing may reconstruct state by replaying the log.  The point is that
the human's edits and the AI's writes land in one shared record, not
that the record becomes a second source of truth.

Only successful writes emit -- a rejected keyword or an item that could
not be identified changed nothing, so there is nothing to observe.")

(defun mcp-emacs-org-task--emit (kind path &rest props)
  "Run `mcp-emacs-org-task-event-functions' for a KIND change to PATH.
PROPS are extra plist keys.  Errors in a subscriber are swallowed: an
observer must never break the write it is observing."
  (let ((event (append (list :kind kind :path path) props)))
    (condition-case err
        (run-hook-with-args 'mcp-emacs-org-task-event-functions event)
      (error (message "org-task event subscriber failed: %s"
                      (error-message-string err))))))

(defun mcp-emacs-org-task-set-session-status (path status)
  "Set the session STATUS (an Org keyword) of the task file at PATH.
Reject a keyword not in `org-todo-keywords-1', leaving the status
unchanged.  Edits the live buffer only; does not save."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (unless (and (stringp status) (not (string-empty-p status)))
          (user-error "No status keyword was provided"))
        (unless (member status org-todo-keywords-1)
          (user-error "Unrecognized status keyword: %s" status))
        (save-excursion
          (if (not (mcp-emacs-org-task--goto-task))
              "No task heading found in file"
            (org-todo status)
            (mcp-emacs-org-task--emit 'session-status path :status status)
            (format "Set session status to %s" status))))
    (user-error (error-message-string err))))

(defun mcp-emacs-org-task-set-item-status (path ref status)
  "Set the Org keyword of the item identified by REF in PATH to STATUS.
No change is made when the item cannot be identified.  Only the matched
item is touched.  Edits the live buffer only; does not save."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (unless (and (stringp status) (not (string-empty-p status)))
          (user-error "No status keyword was provided"))
        (unless (member status org-todo-keywords-1)
          (user-error "Unrecognized status keyword: %s" status))
        (save-excursion
          (if (mcp-emacs-org-task--find-item ref)
              (progn
                (org-todo status)
                (mcp-emacs-org-task--emit 'item-status path
                                          :ref ref :status status)
                (format "Set item %S to %s" ref status))
            (format "TODO item not found: %s" ref))))
    (user-error (error-message-string err))))

(defun mcp-emacs-org-task-append-note (path note)
  "Append NOTE to the body of the task in PATH, after existing content.
Existing human content is left untouched.  Edits the live buffer only;
does not save."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (unless (and (stringp note) (not (string-empty-p note)))
          (user-error "No note text was provided"))
        (save-excursion
          (if (not (mcp-emacs-org-task--goto-task))
              "No task heading found in file"
            ;; Insert after the task's own body but before the first
            ;; child heading, leaving existing body content in place.
            (let ((task-level (org-current-level))
                  (limit (save-excursion (org-end-of-subtree t t) (point))))
              (org-end-of-meta-data t)
              (if (re-search-forward org-heading-regexp limit t)
                  (goto-char (match-beginning 0))
                (goto-char limit))
              (let ((inhibit-read-only t))
                (unless (bolp) (insert "\n"))
                (insert note "\n")))
            (mcp-emacs-org-task--emit 'note path :text note)
            "Appended progress note")))
    (user-error (error-message-string err))))

(defun mcp-emacs-org-task-append-item (path text keyword)
  "Append a new child TODO item TEXT under the task heading in PATH.
KEYWORD, when non-nil, sets the item's Org keyword; it defaults to the
first configured TODO keyword.  Existing items keep their order and
content.  Edits the live buffer only; does not save."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (unless (and (stringp text) (not (string-empty-p text)))
          (user-error "No item text was provided"))
        (let ((kw (cond
                   ((and (stringp keyword) (not (string-empty-p keyword)))
                    (unless (member keyword org-todo-keywords-1)
                      (user-error "Unrecognized status keyword: %s" keyword))
                    keyword)
                   (t (car org-todo-keywords-1)))))
          (save-excursion
            (if (not (mcp-emacs-org-task--goto-task))
                "No task heading found in file"
              (let ((task-level (org-current-level))
                    (inhibit-read-only t))
                ;; Move to the end of the task subtree and insert a new
                ;; child heading, leaving existing children in place.
                (org-end-of-subtree t t)
                (unless (bolp) (insert "\n"))
                (insert (make-string (1+ task-level) ?*) " " kw " " text "\n")
                (mcp-emacs-org-task--emit 'item-added path
                                          :text text :status kw)
                (format "Appended TODO item: %s %s" kw text))))))
    (user-error (error-message-string err))))

(defcustom mcp-emacs-org-task-wait-default-timeout 30
  "Default timeout, in seconds, for `mcp-emacs-org-task-wait-for-change'."
  :type 'integer
  :group 'mcp-emacs)

(defcustom mcp-emacs-org-task-wait-max-timeout 300
  "Maximum timeout, in seconds, for `mcp-emacs-org-task-wait-for-change'."
  :type 'integer
  :group 'mcp-emacs)

(defconst mcp-emacs-org-task-wait-poll-interval 0.2
  "Seconds between change checks while waiting, yielding to the event loop.")

(defun mcp-emacs--wait-tick (seconds)
  "Yield to the event loop for SECONDS while a tool call waits.

Deliberately not `accept-process-output': tool handlers run
synchronously from the web server's process filter (`ws-call-handler'),
and `accept-process-output' will not re-enter the filter of the process
it is already filtering, so it returns at once instead of waiting.  The
enclosing poll loop then spins at 100% CPU for its whole timeout.

`sit-for' yields the event loop proper, so timers, redisplay, ediff and
other tool calls all keep running.  It also returns immediately when
input is pending, which would bring the spin back, so fall through to
`sleep-for' in that case: the wait is what matters here, not staying
responsive to a keystroke we are not going to read.

A warning for anyone waiting on a *human* through this tick: do not.
`sleep-for' blocks without consuming input, so a pending event stays
pending and every later tick takes the same branch.  Under a process
filter, where Emacs binds `inhibit-quit' to t, that is an
uninterruptible hang -- and if the thing being waited for is a keypress
(an ediff review), it is a deadlock, because the keystroke that would
end the wait is what stops it being read.  Draining the input here does
not help: requeueing it for the command loop restores the very condition
`sit-for' declines on.  Human-answered tools must use `:async-handler'
instead -- return to the event loop and answer from a callback, as
`mcp-emacs-apply-diff-async' does."
  (unless (sit-for seconds)
    (sleep-for seconds)))

(defun mcp-emacs--org-task-wait-result (changed path)
  "Format the wait result for PATH, saying whether it CHANGED.
CHANGED non-nil renders as \"Changed: yes\", nil as \"Changed: no\"; either
way the current session view follows.  Shared by the synchronous and the
timer-driven waits so the two cannot drift in output format."
  (format "Changed: %s\n%s"
          (if changed "yes" "no")
          (mcp-emacs-org-task-read path)))

(defun mcp-emacs-org-task-wait-for-change (path token timeout)
  "Wait until the session file at PATH changes past TOKEN, or TIMEOUT elapses.
TOKEN is a baseline change token from a prior read; when nil or already
stale, return immediately.  TIMEOUT is in seconds, defaulting to
`mcp-emacs-org-task-wait-default-timeout' and capped at
`mcp-emacs-org-task-wait-max-timeout'.  Waiting yields to the Emacs event
loop so edits and other tool calls keep processing.  Returns plain text:
a change indication, the new token, and the current session view."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (let* ((baseline (cond
                          ((integerp token) token)
                          ((and (stringp token) (not (string-empty-p token)))
                           (string-to-number token))
                          (t nil)))
               (secs (min mcp-emacs-org-task-wait-max-timeout
                          (if (and (numberp timeout) (> timeout 0))
                              timeout
                            mcp-emacs-org-task-wait-default-timeout)))
               (deadline (+ (float-time) secs)))
          ;; Wait only while the tick still matches the baseline.  A nil
          ;; baseline or an already-advanced tick returns immediately.
          (while (and baseline
                      (= (mcp-emacs-org-task--token) baseline)
                      (< (float-time) deadline))
            (mcp-emacs--wait-tick mcp-emacs-org-task-wait-poll-interval))
          (let ((changed (or (null baseline)
                             (/= (mcp-emacs-org-task--token) baseline))))
            (mcp-emacs--org-task-wait-result changed path))))
    (user-error (error-message-string err))))

(defun mcp-emacs-org-task-wait-for-change-async (path token timeout on-done)
  "Wait for the session file at PATH to change past TOKEN, without blocking.
Like `mcp-emacs-org-task-wait-for-change', but returns to the Emacs event
loop immediately and calls ON-DONE with the result text exactly once --
the same \"Changed: yes/no\" indication and session view the synchronous
function returns -- either when a poll timer observes the change or when
TIMEOUT elapses.  ON-DONE is called with one argument, the result string.

This exists because the synchronous wait runs inline in the web server's
process filter and can hold it for up to its cap.  A wait on a file-change
token needs no command loop, so a poll timer and a bounding timer can
answer the deferred request from the event loop instead.

TOKEN is a baseline change token from a prior read; a nil or already stale
token is answered at once.  TIMEOUT is in seconds, defaulting to
`mcp-emacs-org-task-wait-default-timeout' and capped at
`mcp-emacs-org-task-wait-max-timeout'.  Returns nil."
  (condition-case err
      (with-current-buffer (mcp-emacs-org-task--buffer-for-path path)
        (unless (derived-mode-p 'org-mode)
          (user-error "Not an Org file: %s" path))
        (let* ((buffer (current-buffer))
               (baseline (cond
                          ((integerp token) token)
                          ((and (stringp token) (not (string-empty-p token)))
                           (string-to-number token))
                          (t nil)))
               (secs (min mcp-emacs-org-task-wait-max-timeout
                          (if (and (numberp timeout) (> timeout 0))
                              timeout
                            mcp-emacs-org-task-wait-default-timeout)))
               ;; Guards single delivery: the poll timer and the bounding
               ;; timer race, and whichever arrives first must be the only
               ;; answer.
               (done (list nil))
               poll-timer timeout-timer)
          (let ((finish
                 (lambda (changed)
                   (unless (car done)
                     (setcar done t)
                     (when poll-timer (cancel-timer poll-timer))
                     (when timeout-timer (cancel-timer timeout-timer))
                     (funcall on-done
                              (mcp-emacs--org-task-wait-result changed path))))))
            (if (or (null baseline)
                    (/= (with-current-buffer buffer
                          (mcp-emacs-org-task--token))
                        baseline))
                ;; Nothing to wait for: no baseline, or already advanced.
                (funcall finish t)
              ;; Poll without looping: the callback re-checks the token and
              ;; resolves the wait when it moves past the baseline.
              (setq poll-timer
                    (run-with-timer
                     mcp-emacs-org-task-wait-poll-interval
                     mcp-emacs-org-task-wait-poll-interval
                     (lambda ()
                       (when (and (buffer-live-p buffer)
                                  (/= (with-current-buffer buffer
                                        (mcp-emacs-org-task--token))
                                      baseline))
                         (funcall finish t)))))
              ;; Bounding timer: if no change arrives, answer no-change and
              ;; cancel the poller.
              (setq timeout-timer
                    (run-with-timer
                     secs nil
                     (lambda ()
                       (funcall finish nil))))))
          nil))
    (error (funcall on-done (error-message-string err)) nil)))

;;; Editor-state tools

(defun mcp-emacs-list-open-editors ()
  "Return a text listing of file-visiting buffers.
Each line is PATH\\tBUFFER-NAME\\tdirty|clean.  Returns a header line
noting no open editors when none exist."
  (let ((entries
         (delq nil
               (mapcar
                (lambda (buf)
                  (with-current-buffer buf
                    (when buffer-file-name
                      (format "%s\t%s\t%s"
                              buffer-file-name
                              (buffer-name)
                              (if (buffer-modified-p) "dirty" "clean")))))
                (buffer-list)))))
    (if entries
        (mapconcat #'identity entries "\n")
      "No open editors.")))

(defun mcp-emacs-check-document-dirty (path)
  "Report whether the buffer visiting PATH has unsaved changes.
When no live buffer visits PATH, report that the document is not open."
  (condition-case err
      (let* ((file (expand-file-name path))
             (buf (find-buffer-visiting file)))
        (cond
         ((null buf) (format "Not open: %s" file))
         ((buffer-modified-p buf) (format "Dirty: %s" file))
         (t (format "Clean: %s" file))))
    (error (error-message-string err))))

;;; Interactive diff/apply

(defcustom mcp-emacs-apply-diff-default-timeout 120
  "Default timeout, in seconds, for `mcp-emacs-apply-diff'."
  :type 'integer
  :group 'mcp-emacs)

(defcustom mcp-emacs-apply-diff-max-timeout 600
  "Maximum timeout, in seconds, for `mcp-emacs-apply-diff'."
  :type 'integer
  :group 'mcp-emacs)

(defcustom mcp-emacs-ediff-window-direction 'plain
  "Where the ediff diff review is placed in the frame.
`plain' keeps the historical behaviour: ediff's own single-frame plain
layout, filling the current frame.  The directional values place the
review with `display-buffer-in-direction' before ediff starts, mirroring
`mcp-emacs-run-window-direction'.  In every case the pre-review window
configuration is saved and restored when the review ends, so the user's
layout — including side windows such as Treemacs — comes back."
  :type '(choice (const plain) (const right) (const left)
                 (const above) (const below))
  :group 'mcp-emacs)

(defcustom mcp-emacs-apply-diff-inline-limit 40
  "Line count at or below which an apply_diff review renders inline.
A diff whose unified-diff output has at most this many lines is shown as
text in the conversation buffer, with accept/reject/jump keys bound
locally, instead of opening a full ediff session; a larger diff keeps
the ediff path.  Set to 0 to force ediff for everything.  A negative
value (use -1) renders every producible diff inline, whatever its size;
ediff stays the forced fallback when no conversation buffer can take the
review, and stays reachable per diff via the jump key (C-c C-e)."
  :type '(choice (const :tag "Always inline (any size)" -1) integer)
  :group 'mcp-emacs)

(defun mcp-emacs--apply-diff-accept (buffer-a buffer-b entry-content result)
  "Record an accept decision for an apply-diff session.
Apply the proposal in BUFFER-B to BUFFER-A when BUFFER-A is still at
ENTRY-CONTENT (an untouched review); otherwise keep BUFFER-A's
hand-edited content.  Save BUFFER-A when it visits a file and is
modified, so `applied' means the file on disk holds that content.  Set
the RESULT cell's car to `applied'."
  (when (buffer-live-p buffer-a)
    (with-current-buffer buffer-a
      (when (string= (buffer-substring-no-properties (point-min) (point-max))
                     entry-content)
        (erase-buffer)
        (insert-buffer-substring buffer-b))
      (when (and buffer-file-name (buffer-modified-p))
        (save-buffer))))
  (setcar result 'applied))

(defun mcp-emacs--apply-diff-reject (result)
  "Record a reject decision for an apply-diff session in the RESULT cell."
  (setcar result 'rejected))

(defvar ediff-window-setup-function)
(defvar ediff-split-window-function)

(defun mcp-emacs--ediff-review (buffer-a buffer-b entry-content result
                                         &optional on-resolve tab-name)
  "Start an ediff review of BUFFER-A against proposal BUFFER-B.

Bind explicit accept/reject in the ediff control buffer and record the
decision in the RESULT cell (a one-element list): accept copies BUFFER-B
into BUFFER-A unless BUFFER-A was hand-edited away from ENTRY-CONTENT,
and sets the car to `applied'; reject (and a bare `q' quit) leaves
BUFFER-A untouched and sets it to `rejected'.

When ON-RESOLVE is non-nil it is called with no arguments once, after the
decision is recorded and the session has quit, with the RESULT car set.
This lets deferred callers (the IDE `openDiff' flow) respond
asynchronously; the synchronous `mcp-emacs-apply-diff' caller instead
polls the RESULT cell and passes no ON-RESOLVE.

TAB-NAME, when given, renames the ediff control buffer to
\"*mcp diff: TAB-NAME*\" (done in the setup hook, since ediff overwrites
its own suffix during setup) so concurrent reviews are distinguishable;
if that name is taken, ediff's own unique name is kept.

Side windows (e.g. Treemacs) are deleted and ediff is forced into its
plain, single-frame window layout before setup; otherwise `ediff-buffers'
can abort when the selected window is a side or dedicated window, leaving
no control buffer.  The window configuration in force before any of that
is captured up front and restored once when the review ends (the single
quit path), so the user's layout — side windows included — comes back;
this holds for both callers.  `mcp-emacs-ediff-window-direction' selects
placement; `plain' keeps the historical full-frame layout.

Return the ediff control buffer (or nil) so callers can force-quit it on
timeout."
  ;; Capture the layout before touching any window, so the quit hook can
  ;; put it all back -- including side windows we are about to delete.
  (let ((winconf (current-window-configuration))
        control
        (ediff-window-setup-function 'ediff-setup-windows-plain)
        (ediff-split-window-function 'split-window-horizontally))
    ;; A side or dedicated window cannot be split, which aborts ediff setup
    ;; before the control buffer exists.  Remove side windows first and pin
    ;; ediff to its plain layout so the control panel lands in this frame.
    (dolist (window (window-list))
      (when (window-parameter window 'window-side)
        (ignore-errors (delete-window window))))
    ;; Optional predictable placement: give ediff a single window in the
    ;; chosen direction to run in, instead of whatever the frame holds.
    (unless (eq mcp-emacs-ediff-window-direction 'plain)
      (ignore-errors
        (select-window
         (display-buffer-in-direction
          buffer-a `((direction . ,mcp-emacs-ediff-window-direction))))))
    (condition-case err
        (ediff-buffers
     buffer-a buffer-b
     (list (lambda ()
             (setq control ediff-control-buffer)
             ;; Give the control buffer a tab-scoped name.  Ediff derives
             ;; its own name (and clobbers `ediff-control-buffer-suffix')
             ;; during setup, so the only reliable point to inject TAB-NAME
             ;; is here, once the control buffer exists.  Fall back to the
             ;; ediff-chosen name if that name is already taken.
             (when tab-name
               (let ((wanted (format "*mcp diff: %s*" tab-name)))
                 (unless (get-buffer wanted)
                   (with-current-buffer ediff-control-buffer
                     (rename-buffer wanted)))))
             (with-current-buffer ediff-control-buffer
               ;; Accept/reject record the decision, then quit.  The
               ;; quit hook below is the single place that fires
               ;; ON-RESOLVE, so it runs exactly once whether the human
               ;; used a key binding or a bare `q'.
               (local-set-key
                (kbd "C-c C-c")
                (lambda ()
                  (interactive)
                  (mcp-emacs--apply-diff-accept
                   buffer-a buffer-b entry-content result)
                  (ediff-really-quit nil)))
               (local-set-key
                (kbd "C-c C-k")
                (lambda ()
                  (interactive)
                  (mcp-emacs--apply-diff-reject result)
                  (ediff-really-quit nil)))
               (setq-local
                ediff-quit-hook
                (list (lambda ()
                        ;; Any quit without an explicit accept
                        ;; (e.g. plain `q') is a rejection.
                        (unless (car result)
                          (setcar result 'rejected))
                        ;; Restore the pre-review layout exactly once (this
                        ;; hook is ediff's single quit path), bringing back
                        ;; any side windows the setup removed.
                        (ignore-errors (set-window-configuration winconf))
                        (when on-resolve (funcall on-resolve)))))
               (message
                "mcp diff: C-c C-c to accept, C-c C-k (or q) to reject")))))
      ;; If ediff setup itself failed (before the quit hook could ever
      ;; run), restore the layout here so a failed review does not leave
      ;; the user's side windows deleted, then re-signal.
      (error (ignore-errors (set-window-configuration winconf))
             (signal (car err) (cdr err))))
    control))

(defvar diff-command)

(defun mcp-emacs--apply-diff-unified (buffer-a buffer-b)
  "Return the unified diff text between BUFFER-A and BUFFER-B, or nil.
Writes both buffers to temp files and runs the `diff' program
synchronously with `-u', so the result is exactly the unified diff --
no command line or status trailer.  Returns nil when the run fails (the
`diff' program missing, say), so callers can fall back to ediff; an
empty string means the buffers are identical."
  (let ((file-a (make-temp-file "mcp-apply-diff-a-"))
        (file-b (make-temp-file "mcp-apply-diff-b-")))
    (unwind-protect
        (progn
          (with-current-buffer buffer-a
            (write-region (point-min) (point-max) file-a nil 'no-message))
          (with-current-buffer buffer-b
            (write-region (point-min) (point-max) file-b nil 'no-message))
          (condition-case nil
              (let ((buf (generate-new-buffer " *mcp-apply-diff-unified*")))
                (unwind-protect
                    (progn
                      (call-process diff-command nil buf nil
                                    "-u" file-a file-b)
                      (with-current-buffer buf
                        (buffer-substring-no-properties
                         (point-min) (point-max))))
                  (when (buffer-live-p buf) (kill-buffer buf))))
            (error nil)))
      (delete-file file-a)
      (delete-file file-b))))

(defun mcp-emacs--apply-diff-inline-p (diff-text)
  "Return non-nil when DIFF-TEXT fits the inline review limit.
`mcp-emacs-apply-diff-inline-limit' holds the cutoff: a unified diff
with at most that many lines renders inline.  A negative limit makes
every producible diff render inline, whatever its size.  Nil DIFF-TEXT
\(the diff could not be produced) is treated as too large, so ediff
stays the fallback."
  (and diff-text
       (or (< mcp-emacs-apply-diff-inline-limit 0)
           (<= (length (split-string diff-text "\n" t))
               mcp-emacs-apply-diff-inline-limit))))

(defun mcp-emacs--apply-diff-conversation-buffer (from)
  "Return the conversation buffer an inline review renders into.
FROM is the buffer the review was started from (the caller's current
buffer).  It is used as is when it is an agent conversation buffer.
Otherwise -- a foreign request, such as an MCP-over-HTTP session, where
FROM carries no conversation -- a live conversation buffer that is
visible on screen is preferred first, so the review renders where the
human can actually see it; the currently selected window's buffer is
only the fallback when no conversation is visible, and only when it is
not a file buffer, which for a Claude turn is the conversation buffer
the apply_diff request belongs to.  Returns nil when neither is usable,
so the review falls back to ediff rather than landing in an arbitrary
file."
  (or (and (buffer-live-p from)
           (with-current-buffer from
             (when (derived-mode-p 'agent-backend-mode) from)))
      (and (fboundp 'agent-backend--visible-conversation)
           (agent-backend--visible-conversation))
      (let ((window-buffer (mcp-emacs--current-buffer)))
        (and (buffer-live-p window-buffer)
             (not (with-current-buffer window-buffer buffer-file-name))
             window-buffer))))

(defvar mcp-emacs--apply-diff-inline-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'mcp-emacs--apply-diff-inline-accept)
    (define-key map (kbd "C-c C-k") #'mcp-emacs--apply-diff-inline-reject)
    (define-key map (kbd "C-c C-e") #'mcp-emacs--apply-diff-inline-jump)
    (define-key map (kbd "TAB") #'mcp-emacs--apply-diff-inline-tab)
    map)
  "Keymap for `mcp-emacs--apply-diff-inline-mode'.")

(defvar-local mcp-emacs--apply-diff-inline-data nil
  "Session state of the inline apply-diff review in this buffer.
A plist holding :buffer-a, :buffer-b, :entry-content, :result,
:on-resolve and the shared :claimed/:control cells; nil when no inline
review is on screen here.")

(defun mcp-emacs--apply-diff-inline-teardown ()
  "Disable the inline review in the current buffer and clear its state.
Marks the review claimed so a stale keypress cannot act on a finished
review; a no-op when no inline review is active here."
  (let ((st mcp-emacs--apply-diff-inline-data))
    (when st
      (setcar (plist-get st :claimed) t)
      ;; Revert the fold scaffolding a large inline diff set up: restore the
      ;; pre-review `outline-regexp' and minor-mode state so the conversation
      ;; buffer is left as it was.
      (let ((outline-state (plist-get st :outline)))
        (when outline-state
          (setq-local outline-regexp (nth 1 outline-state))
          (unless (car outline-state)
            (outline-minor-mode -1))))
      (mcp-emacs--apply-diff-inline-mode -1)
      (setq-local mcp-emacs--apply-diff-inline-data nil))))

(defun mcp-emacs--apply-diff-inline-accept ()
  "Accept the inline apply-diff review in this conversation buffer.
Applies the proposal exactly as the ediff accept does
\(`mcp-emacs--apply-diff-accept'), then delivers the outcome once; a
review already claimed elsewhere (a jump to ediff, a timeout) does
nothing."
  (interactive)
  (let ((st mcp-emacs--apply-diff-inline-data)
        (on-resolve nil))
    (when (and st (not (car (plist-get st :claimed))))
      (setcar (plist-get st :claimed) t)
      (mcp-emacs--apply-diff-accept (plist-get st :buffer-a)
                                    (plist-get st :buffer-b)
                                    (plist-get st :entry-content)
                                    (plist-get st :result))
      (setq on-resolve (plist-get st :on-resolve))
      (mcp-emacs--apply-diff-inline-teardown)
      (when on-resolve (funcall on-resolve)))))

(defun mcp-emacs--apply-diff-inline-reject ()
  "Reject the inline apply-diff review in this conversation buffer.
Leaves the file untouched (`mcp-emacs--apply-diff-reject') and delivers
the rejected outcome once; a review already claimed elsewhere does
nothing."
  (interactive)
  (let ((st mcp-emacs--apply-diff-inline-data)
        (on-resolve nil))
    (when (and st (not (car (plist-get st :claimed))))
      (setcar (plist-get st :claimed) t)
      (mcp-emacs--apply-diff-reject (plist-get st :result))
      (setq on-resolve (plist-get st :on-resolve))
      (mcp-emacs--apply-diff-inline-teardown)
      (when on-resolve (funcall on-resolve)))))

(defun mcp-emacs--apply-diff-inline-jump ()
  "Jump from the inline review to a full ediff session.
Starts `mcp-emacs--ediff-review' against the same two buffers and the
same result cell, so the human can do the full compare/merge and reach
the same accept/reject outcome; whichever surface resolves first is the
only outcome delivered."
  (interactive)
  (let ((st mcp-emacs--apply-diff-inline-data)
        (conv (current-buffer)))
    (when (and st (not (car (plist-get st :claimed))))
      (setcar (plist-get st :claimed) t)
      (let* ((on-resolve (plist-get st :on-resolve))
             (control-cell (plist-get st :control))
             (ctl (mcp-emacs--ediff-review
                   (plist-get st :buffer-a)
                   (plist-get st :buffer-b)
                   (plist-get st :entry-content)
                   (plist-get st :result)
                   on-resolve)))
        (setcar control-cell ctl))
      ;; ediff has switched windows and buffers by now; tear the inline
      ;; surface down in the conversation it lived in.
      (with-current-buffer conv
        (mcp-emacs--apply-diff-inline-teardown)))))

(define-minor-mode mcp-emacs--apply-diff-inline-mode
  "Minor mode active while an inline apply-diff review is on screen.
Turned on by `mcp-emacs--inline-review' when a diff renders in a
conversation buffer, and off again the moment the review resolves or is
dismissed.  C-c C-c accepts, C-c C-k rejects, C-c C-e jumps to a full
ediff session."
  :lighter " diff"
  :keymap mcp-emacs--apply-diff-inline-mode-map)

(defvar outline-minor-mode)
(defvar outline-regexp)

(defconst mcp-emacs--apply-diff-outline-regexp "^@@ "
  "Outline regexp marking diff hunk headers as foldable headings.
`mcp-emacs--inline-review' sets this as the conversation buffer's
`outline-regexp' while a large inline diff is on screen, so each
unified-diff hunk header (\"@@ -N +M @@\") is an outline heading the
human can collapse; the buffer's previous regexp and minor-mode state
are restored when the review resolves.")

(defun mcp-emacs--apply-diff-inline-hunk-header-p ()
  "Non-nil when point is on a hunk header of the inline diff review."
  (save-excursion
    (beginning-of-line)
    (looking-at-p mcp-emacs--apply-diff-outline-regexp)))

(defun mcp-emacs--apply-diff-inline-tab ()
  "Show or hide the diff hunk at point, else leave TAB to the buffer.
Only a folded large diff needs this: its hunk headers are outline
headings through `outline-regexp', but the conversation buffer is an
org buffer (issue #127), whose own TAB (`org-cycle') looks for stars and
therefore cannot reach a hunk.  The direction is decided by
`invisible-p' rather than by `outline-invisible-p', because org flags
its folds with its own `invisible' value, which the outline commands do
not otherwise recognise."
  (interactive)
  (if (and (plist-get mcp-emacs--apply-diff-inline-data :outline)
           (mcp-emacs--apply-diff-inline-hunk-header-p))
      (save-excursion
        (forward-line 1)
        (if (invisible-p (point))
            (outline-show-subtree)
          (outline-hide-subtree)))
    ;; Not on a hunk header: TAB keeps whatever the buffer's major mode
    ;; gave it (tool expansion in the client modes).
    (let ((command (lookup-key (current-local-map) (kbd "TAB"))))
      (if (commandp command)
          (call-interactively command)
        (user-error "No TAB command in this buffer")))))

(defun mcp-emacs--inline-review (buffer-a buffer-b entry-content result
                                   &optional on-resolve diff-text)
  "Render an apply-diff review inline in the conversation buffer.
Displays the unified diff (DIFF-TEXT, or computed from BUFFER-A's entry
content against BUFFER-B) as text with the file path in the conversation
buffer the review was started from, and turns on
`mcp-emacs--apply-diff-inline-mode' so accept/reject/jump keys are
bound locally.  A diff above `mcp-emacs-apply-diff-inline-limit'
renders folded: its hunk headers become outline headings the human can
collapse, and the conversation buffer's prior outline state is restored
when the review resolves.  Accepting applies the proposal exactly as the
ediff accept does (`mcp-emacs--apply-diff-accept') and reports the same
outcome via ON-RESOLVE; rejecting leaves the file alone; the jump key
starts `mcp-emacs--ediff-review' on the same two buffers and result
cell, so whichever surface the human resolves first is the only answer.
When no conversation buffer is available, falls back to
`mcp-emacs--ediff-review' so the review still happens.
Returns the review handle callers force-close on timeout: the dismiss
function for the inline surface, or the ediff control buffer when it
fell back."
  (let ((conv (mcp-emacs--apply-diff-conversation-buffer (current-buffer))))
    (if (not (and conv (buffer-live-p conv)))
        (mcp-emacs--ediff-review buffer-a buffer-b entry-content result
                                 on-resolve)
      (let* ((text (or diff-text
                       (mcp-emacs--apply-diff-unified buffer-a buffer-b)))
             ;; A diff above the inline limit would dump an unreadable wall
             ;; into the conversation; it is folded hunk by hunk instead.
             (fold-p (and text
                          (> (length (split-string text "\n" t))
                             mcp-emacs-apply-diff-inline-limit)))
             (claimed (list nil))
             (control-cell (list nil))
             (st (list :buffer-a buffer-a :buffer-b buffer-b
                       :entry-content entry-content :result result
                       :on-resolve on-resolve
                       :claimed claimed :control control-cell)))
        (condition-case nil
            (progn
              (with-current-buffer conv
                (let ((inhibit-read-only t))
                  (goto-char (point-max))
                  (insert (format "── apply_diff review: %s ──\n"
                                  (or (buffer-file-name buffer-a)
                                      (buffer-name buffer-a)))
                          (or text "")
                          (if (and text (string-empty-p text))
                              "(no differences)\n" "")
                          (if fold-p
                              "C-c C-c accept, C-c C-k reject, C-c C-e ediff, TAB folds a hunk\n"
                            "C-c C-c accept, C-c C-k reject, C-c C-e ediff\n")))
                (setq-local mcp-emacs--apply-diff-inline-data st)
                (mcp-emacs--apply-diff-inline-mode 1)
                ;; The prior outline state goes into the session plist so the
                ;; teardown can put the buffer back.
                (when fold-p
                  (plist-put st :outline
                             (list outline-minor-mode outline-regexp))
                  (unless outline-minor-mode (outline-minor-mode 1))
                  (setq-local outline-regexp
                              mcp-emacs--apply-diff-outline-regexp)))
              (message
               "mcp diff: C-c C-c to accept, C-c C-k to reject, C-c C-e for ediff")
              ;; The timeout path: claim + tear down the inline surface,
              ;; and force-quit any ediff the jump key started.
              (lambda ()
                (when (buffer-live-p conv)
                  (with-current-buffer conv
                    (when mcp-emacs--apply-diff-inline-data
                      (mcp-emacs--apply-diff-inline-teardown))
                    (let ((ctl (car control-cell)))
                      (when (and ctl (buffer-live-p ctl))
                        (with-current-buffer ctl
                          (if (fboundp 'ediff-really-quit)
                              (ignore-errors (ediff-really-quit nil))
                            (kill-buffer ctl)))
                        ;; A jumped-to ediff must not strand its stacked
                        ;; panels when the review times out.
                        (mcp-emacs--apply-diff-kill-ediff-scratch-buffers)))))))
          (error
           ;; The conversation could not take the review; do not lose it.
           (mcp-emacs--ediff-review buffer-a buffer-b entry-content result
                                    on-resolve)))))))

(defun mcp-emacs--apply-diff-review (buffer-a buffer-b entry-content result
                                      &optional on-resolve)
  "Start an apply-diff review of BUFFER-A against proposal BUFFER-B.
Gate on `mcp-emacs-apply-diff-inline-limit': a small diff
\(`mcp-emacs--apply-diff-inline-p') renders inline in the conversation
buffer; a larger one -- or one too big to diff -- opens
`mcp-emacs--ediff-review' as before.  ON-RESOLVE, when given, is handed
to whichever surface starts and is called once after the decision is
recorded.  Returns the review handle callers force-close on timeout: the
ediff control buffer, or the dismiss function the inline review
returned."
  (let ((diff-text (mcp-emacs--apply-diff-unified buffer-a buffer-b)))
    (if (mcp-emacs--apply-diff-inline-p diff-text)
        (mcp-emacs--inline-review buffer-a buffer-b entry-content result
                                  on-resolve diff-text)
      (mcp-emacs--ediff-review buffer-a buffer-b entry-content result
                               on-resolve))))

(defun mcp-emacs--apply-diff-kill-ediff-scratch-buffers ()
  "Kill the ediff scratch buffers a force-closed review may leave.
Reclaims the diff, fine-diff and errors panels `ediff-buffers' created
for a session, so a review that never went through the control panel
cannot strand a stacked panel set.  Guarded on liveness: killing a
missing buffer is a no-op."
  (dolist (name '("*ediff-diff*" "*ediff-fine-diff*" "*ediff-errors*"))
    (let ((buffer (get-buffer name)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun mcp-emacs--apply-diff-force-quit (handle)
  "Force-close an apply-diff review HANDLE on timeout.
HANDLE is either the ediff control buffer `mcp-emacs--ediff-review'
returned, or the dismiss function the inline review returned.  A
function handle tears the inline surface down and force-quits any ediff
the jump key started; an ediff handle closes the control buffer and
reclaims the session's scratch buffers -- so a timeout cannot orphan
either surface or leave a stacked panel set behind.  Closing is a no-op
once the review resolved; the caller reports `timeout' regardless."
  (cond
   ((functionp handle) (ignore-errors (funcall handle)))
   ((and handle (buffer-live-p handle))
    (with-current-buffer handle
      (if (fboundp 'ediff-really-quit)
          (ignore-errors (ediff-really-quit nil))
        (kill-buffer handle)))
    (mcp-emacs--apply-diff-kill-ediff-scratch-buffers))))

(defun mcp-emacs-apply-diff-async (path new-content timeout on-done)
  "Review NEW-CONTENT against the file at PATH without blocking.
Start the review -- inline in the conversation buffer when the diff fits
`mcp-emacs-apply-diff-inline-limit', ediff otherwise -- and return
immediately; ON-DONE is called with one argument -- the outcome string,
in the same format `mcp-emacs-apply-diff' returns -- once the human
accepts or rejects, or when TIMEOUT elapses.

This exists because the synchronous variant cannot be resolved by a human
when it is served from a process filter: Emacs runs filters with
`inhibit-quit' bound to t and no command loop to answer the review's
keys, so the review is displayed but its keys are dead.  Returning to
the event loop instead -- and answering the request from the review's
resolution -- keeps the keys live.  See `mcp-emacs-server--handler' for
the HTTP side of the deferral.

TIMEOUT is capped at `mcp-emacs-apply-diff-max-timeout' and defaults to
`mcp-emacs-apply-diff-default-timeout'."
  (condition-case err
      (let* ((file (expand-file-name path))
             (buffer-a (find-file-noselect file))
             (entry-content (with-current-buffer buffer-a
                              (buffer-substring-no-properties
                               (point-min) (point-max))))
             (buffer-b (generate-new-buffer
                        (format "*mcp-apply-diff: %s*"
                                (file-name-nondirectory file))))
             (result (list nil))
             (secs (min mcp-emacs-apply-diff-max-timeout
                        (if (and (numberp timeout) (> timeout 0))
                            timeout
                          mcp-emacs-apply-diff-default-timeout)))
             ;; Guards single delivery: the quit hook and the timeout timer
             ;; race, and whichever arrives first must be the only answer.
             (done (list nil))
             control timer)
        (with-current-buffer buffer-b
          (insert new-content)
          (let ((mode (assoc-default file auto-mode-alist 'string-match)))
            (when (functionp mode) (ignore-errors (funcall mode)))))
        (let ((finish
               (lambda (outcome)
                 (unless (car done)
                   (setcar done t)
                   (when timer (cancel-timer timer))
                   (when (buffer-live-p buffer-b) (kill-buffer buffer-b))
                   (funcall on-done outcome)))))
          (setq control
                (mcp-emacs--apply-diff-review
                 buffer-a buffer-b entry-content result
                 (lambda ()
                   (funcall
                    finish
                    (if (eq (car result) 'applied)
                        (format "Status: applied\n%s"
                                (with-current-buffer buffer-a
                                  (buffer-substring-no-properties
                                   (point-min) (point-max))))
                      "Status: rejected")))))
          ;; Timeout arms only after setup succeeded, so a failed review
          ;; cannot leave a timer pointing at a dead session.
          (setq timer
                (run-at-time
                 secs nil
                 (lambda ()
                   ;; Claim the outcome before forcing the close: the
                   ;; force-close runs the ediff quit hook (or tears down
                   ;; the inline surface), which would otherwise record an
                   ;; implicit `rejected' and answer first.  Delivering
                   ;; the timeout here makes that finish the no-op, so
                   ;; `timeout' is what the caller sees.
                   (funcall finish "Status: timeout")
                   (mcp-emacs--apply-diff-force-quit control)))))
        nil)
    (error (funcall on-done (error-message-string err)) nil)))

(defun mcp-emacs-apply-diff (path new-content timeout)
  "Present NEW-CONTENT as a proposed change to the file at PATH.
A small diff (at or below `mcp-emacs-apply-diff-inline-limit'
unified-diff lines) renders inline in the conversation buffer; a larger
one opens an `ediff-buffers' session comparing the file's current
content against NEW-CONTENT.  In both cases the function blocks
cooperatively until the human resolves it or TIMEOUT elapses, then
returns the outcome.  The buffer visiting PATH is Buffer A; the
proposal is a temporary Buffer B.  On accept the proposal (or the
human's edited version) is applied to Buffer A and written to disk, and
the final content is returned; a reject (or a bare quit) leaves the
file unchanged.  On timeout the review surface is abandoned and the
file left untouched.
TIMEOUT is capped at `mcp-emacs-apply-diff-max-timeout' and defaults to
`mcp-emacs-apply-diff-default-timeout'.

Refuses to run under a process filter.  The wait needs a command loop to
deliver the human's keypress to ediff, and a filter has none -- Emacs
binds `inhibit-quit' to t there, so the review would display with dead
keys, ignore `C-g', and freeze Emacs until the timeout expired.  Callers
reaching this from a filter want `mcp-emacs-apply-diff-async'."
  (when inhibit-quit
    (error (concat "apply_diff cannot run synchronously here: no command "
                   "loop to answer the review (use mcp-emacs-apply-diff-async)")))
  (condition-case err
      (let* ((file (expand-file-name path))
             (buffer-a (find-file-noselect file))
             (entry-content (with-current-buffer buffer-a
                              (buffer-substring-no-properties
                               (point-min) (point-max))))
             (buffer-b (generate-new-buffer
                        (format "*mcp-apply-diff: %s*"
                                (file-name-nondirectory file))))
             ;; Per-call result cell captured by the quit hook closure.
             (result (list nil))
             (secs (min mcp-emacs-apply-diff-max-timeout
                        (if (and (numberp timeout) (> timeout 0))
                            timeout
                          mcp-emacs-apply-diff-default-timeout)))
             control)
        (with-current-buffer buffer-b
          (insert new-content)
          (let ((mode (assoc-default file auto-mode-alist 'string-match)))
            (when (functionp mode) (ignore-errors (funcall mode)))))
        (unwind-protect
            (progn
              (setq control
                    (mcp-emacs--apply-diff-review
                     buffer-a buffer-b entry-content result))
              ;; Cooperative wait: yield so the review (ediff or inline),
              ;; edits, and other tool calls keep processing until the
              ;; human quits or we time out.
              (let ((deadline (+ (float-time) secs)))
                (while (and (null (car result))
                            (< (float-time) deadline))
                  (mcp-emacs--wait-tick
                   mcp-emacs-org-task-wait-poll-interval)))
              (cond
               ((eq (car result) 'applied)
                (format "Status: applied\n%s"
                        (with-current-buffer buffer-a
                          (buffer-substring-no-properties
                           (point-min) (point-max)))))
               ((eq (car result) 'rejected) "Status: rejected")
               (t
                ;; Timeout: force-close the live review surface -- the
                ;; ediff control buffer or the inline review.
                (mcp-emacs--apply-diff-force-quit control)
                "Status: timeout")))
          ;; The window configuration is saved and restored inside
          ;; `mcp-emacs--ediff-review' now, for both callers.
          (when (buffer-live-p buffer-b) (kill-buffer buffer-b))))
    (error (error-message-string err))))

;;; Interactive commit via magit

;; The commit tool is the same shape as apply_diff: a proposal the human
;; answers.  magit drives the dialog through the `with-editor' package
;; (`magit-commit-create' runs `git commit' with $GIT_EDITOR served as an
;; Emacs session), so the dialog buffer -- `.git/COMMIT_EDITMSG' -- shows
;; up asynchronously shortly after the command returns, and the resolve
;; hooks are installed buffer-locally there once `with-editor' visits it
;; (`with-editor-filter-visit-hook').  C-c C-c is `with-editor-finish',
;; C-c C-k is `with-editor-cancel'; no new keys are needed.

(defcustom mcp-emacs-git-commit-default-timeout 120
  "Default timeout, in seconds, for `mcp-emacs-git-commit'."
  :type 'integer
  :group 'mcp-emacs)

(defcustom mcp-emacs-git-commit-max-timeout 600
  "Maximum timeout, in seconds, for `mcp-emacs-git-commit'."
  :type 'integer
  :group 'mcp-emacs)

(defun mcp-emacs-git-commit-async (message timeout on-done)
  "Propose MESSAGE for a commit via magit's dialog, without blocking.
Open magit's commit dialog with MESSAGE prefilled in the commit buffer
and return immediately; ON-DONE is called with one argument -- the
outcome string, in the same format `mcp-emacs-git-commit' returns --
once the human confirms, aborts, or TIMEOUT elapses.

A human answers this the way they answer an ediff review, so it cannot
be resolved from a process filter: Emacs runs filters with
`inhibit-quit' bound to t and no command loop, so the dialog would
render with dead keys.  Returning to the event loop and answering from
the with-editor hooks keeps the dialog interactive.  See
`mcp-emacs-server--handler' for the HTTP side of the deferral.

Refuses clearly instead of half-working: when magit is not loadable the
answer is \"Status: magit unavailable\", and when nothing is staged the
answer is \"Status: nothing staged\" -- the tool never stages on the
human's behalf.  A confirmation answers \"Status: committed\" plus the
new commit's SHA, read after a short beat because git creates the
commit object asynchronously once with-editor signals it.  An abort
answers \"Status: aborted\"; it is the fail-closed path, never a
fallback to a background `git commit'.  A timeout abandons the dialog
fail-closed (magit's own cancel, not a commit) and answers
\"Status: timeout\".  In every case ON-DONE is called at most once, and
the timer and dialog hooks are cleaned up once a decision is in.

TIMEOUT is capped at `mcp-emacs-git-commit-max-timeout' and defaults to
`mcp-emacs-git-commit-default-timeout'."
  (condition-case err
      (progn
        (if (not (condition-case nil
                     (progn (require 'magit) t)
                   (error nil)))
            (funcall on-done "Status: magit unavailable")
          ;; magit is loaded; its symbols are safe to touch from here on
          ;; (the absence branch above never references one).
          (let* ((secs (min mcp-emacs-git-commit-max-timeout
                            (if (and (numberp timeout) (> timeout 0))
                                timeout
                              mcp-emacs-git-commit-default-timeout)))
                 (staged (magit-git-lines "diff" "--cached" "--name-only")))
            (if (null staged)
                (funcall on-done "Status: nothing staged")
              (let ((head (magit-rev-parse "HEAD"))
                    (done (list nil))   ; single-delivery latch
                    (buf (list nil))    ; the commit buffer, once it appears
                    timer sha-timer filter resolve-finish resolve-abort finish)
                (setq finish
                      (lambda (outcome)
                        ;; The resolve hooks and the timeout timer race;
                        ;; whichever arrives first is the only answer.
                        (unless (car done)
                          (setcar done t)
                          (when timer (cancel-timer timer))
                          (when sha-timer (cancel-timer sha-timer))
                          (remove-hook 'with-editor-filter-visit-hook filter)
                          (when (and buf (buffer-live-p (car buf)))
                            (with-current-buffer (car buf)
                              (remove-hook 'with-editor-post-finish-hook
                                           resolve-finish t)
                              (remove-hook 'with-editor-post-cancel-hook
                                           resolve-abort t)))
                          (funcall on-done outcome))))
                (setq filter
                      (lambda ()
                        ;; with-editor runs this hook for every editor
                        ;; session it spins up -- including concurrent
                        ;; ones -- so act only on this dialog's commit
                        ;; buffer and then step aside.
                        (let ((commit (ignore-errors
                                        (magit-commit-message-buffer))))
                          (when (and commit (eq commit (current-buffer)))
                            (setcar buf (current-buffer))
                            (remove-hook 'with-editor-filter-visit-hook
                                         filter)
                            ;; The commit buffer only exists now, so the
                            ;; buffer-local resolve hooks are installed
                            ;; here rather than up front.
                            (add-hook 'with-editor-post-finish-hook
                                      resolve-finish nil t)
                            (add-hook 'with-editor-post-cancel-hook
                                      resolve-abort nil t)
                            ;; Replace magit's template with the proposal.
                            (erase-buffer)
                            (insert message)
                            (goto-char (point-min))))))
                (setq resolve-finish
                      (lambda ()
                        ;; `with-editor-finish' signals git and the commit
                        ;; object is created asynchronously a moment later,
                        ;; so read HEAD after a short beat; a HEAD that
                        ;; differs from the pre-dialog one is the new SHA.
                        (setq sha-timer
                              (run-at-time
                               0.5 nil
                               (lambda ()
                                 (let ((new-head (magit-rev-parse "HEAD")))
                                   (funcall
                                    finish
                                    (if (and new-head
                                             (not (equal new-head head)))
                                        (format "Status: committed\n%s"
                                                new-head)
                                      "Status: committed"))))))))
                (setq resolve-abort
                      (lambda ()
                        ;; `with-editor-cancel' has already aborted git's
                        ;; pending commit; report it, never commit behind
                        ;; the human's back.
                        (funcall finish "Status: aborted")))
                (magit-commit-create)
                ;; The visit cannot race ahead of this: with-editor
                ;; materializes the commit buffer from the child git
                ;; process's output, which is only processed once this
                ;; function returns to the event loop.  Installing the
                ;; prefill hook (and arming the timeout) only after the
                ;; dialog launched keeps a failed launch from leaving a
                ;; stale hook or timer behind it.
                (add-hook 'with-editor-filter-visit-hook filter)
                (setq timer
                      (run-at-time
                       secs nil
                       (lambda ()
                         ;; Abandon the dialog fail-closed: magit's own
                         ;; cancel is an abort, never a commit.  with-editor
                         ;; blocks plain kills, so fall back to one only
                         ;; when with-editor is unavailable.
                         (let ((live (car buf)))
                           (when (and live (buffer-live-p live))
                             (if (fboundp 'with-editor-cancel)
                                 (with-current-buffer live
                                   (let ((with-editor-cancel-query-functions
                                          nil))
                                     (ignore-errors (with-editor-cancel nil))))
                               (ignore-errors (kill-buffer live)))))
                         (funcall finish "Status: timeout"))))))))
        nil)
    (error (funcall on-done (error-message-string err)) nil)))

(defun mcp-emacs-git-commit (message timeout)
  "Propose MESSAGE for a commit via magit's dialog, blocking.
Open magit's commit dialog prefilled with MESSAGE and block
cooperatively until the human confirms, edits first, or aborts, or
TIMEOUT elapses, then return the outcome.  Returns the same status
strings `mcp-emacs-git-commit-async' hands its callback, including the
new commit's SHA after a confirmation.
TIMEOUT is capped at `mcp-emacs-git-commit-max-timeout' and defaults to
`mcp-emacs-git-commit-default-timeout'.

Refuses to run under a process filter.  The wait needs a command loop
to deliver the human's keypress to the dialog, and a filter has none --
Emacs binds `inhibit-quit' to t there, so the dialog would show with
dead keys and freeze Emacs until the timeout expired.  Callers reaching
this from a filter want `mcp-emacs-git-commit-async'."
  (when inhibit-quit
    (error (concat "git_commit cannot run synchronously here: no command "
                   "loop to answer the dialog (use mcp-emacs-git-commit-async)")))
  (let* ((secs (min mcp-emacs-git-commit-max-timeout
                    (if (and (numberp timeout) (> timeout 0))
                        timeout
                      mcp-emacs-git-commit-default-timeout)))
         (result (list nil))
         ;; The async helper answers from its own timeout timer at SECS;
         ;; the extra second is grace so that answer wins the poll.
         (deadline (+ (float-time) secs 1)))
    (mcp-emacs-git-commit-async
     message timeout
     (lambda (outcome) (setcar result outcome)))
    (while (and (null (car result)) (< (float-time) deadline))
      (mcp-emacs--wait-tick mcp-emacs-org-task-wait-poll-interval))
    (or (car result) "Status: timeout")))

;;; Editable draft review (propose_text)

;; The propose_text tool is the same shape as apply_diff and git_commit: a
;; proposal the human answers.  The difference is the surface: there is no
;; file to compare and no magit dialog -- the draft itself is the review
;; buffer, editable in place, and accepting returns whatever text the human
;; ended up with.  `agent-propose' owns the buffer and its single-answer
;; registry; these helpers are the MCP-facing wrapper around it.

(defcustom mcp-emacs-propose-text-default-timeout 120
  "Default timeout, in seconds, for `mcp-emacs-propose-text'."
  :type 'integer
  :group 'mcp-emacs)

(defcustom mcp-emacs-propose-text-max-timeout 600
  "Maximum timeout, in seconds, for `mcp-emacs-propose-text'."
  :type 'integer
  :group 'mcp-emacs)

(defvar mcp-emacs-propose-text--counter 0
  "Counter supplying unique registry ids to `mcp-emacs-propose-text-async'.
Each call's proposal is entered in `agent-propose--pending' under its own
id; an id already pending signals, so concurrent proposals need ids that
cannot collide.")

(defun mcp-emacs-propose-text-async (text label timeout on-done)
  "Raise TEXT in an editable review buffer for the human, without blocking.
Open `agent-propose-request' with TEXT shown and return immediately;
ON-DONE is called with one argument -- the outcome string, in the same
format `mcp-emacs-propose-text' returns -- once the human accepts,
rejects, or TIMEOUT elapses.  An accept answers with the buffer's final
text exactly (edited or not); a reject answers \"Status: rejected\"; a
timeout answers \"Status: timeout\".

This exists because the synchronous variant cannot be resolved by a human
when it is served from a process filter: Emacs runs filters with
`inhibit-quit' bound to t and no command loop for the review buffer, so
the buffer is displayed but its keys are dead.  Returning to the event
loop instead -- and answering the request from the proposal's resolve
continuation -- keeps the buffer editable.  See
`mcp-emacs-server--handler' for the HTTP side of the deferral.

LABEL names the proposal for the human (e.g. \"MR description\") and is
shown in the review buffer's header line; nil is fine.  TIMEOUT is capped
at `mcp-emacs-propose-text-max-timeout' and defaults to
`mcp-emacs-propose-text-default-timeout'."
  (condition-case err
      (let* ((id (format "propose-%d"
                         (setq mcp-emacs-propose-text--counter
                               (1+ mcp-emacs-propose-text--counter))))
             (secs (min mcp-emacs-propose-text-max-timeout
                        (if (and (numberp timeout) (> timeout 0))
                            timeout
                          mcp-emacs-propose-text-default-timeout)))
             ;; Guards single delivery: the human's answer and the timeout
             ;; timer race, and whichever arrives first must be the only
             ;; answer.  `agent-propose-request' arms that timer itself; a
             ;; late fire is a registry no-op, since the answered proposal
             ;; is already removed.
             (result (list nil)))
        (let ((finish
               (lambda (outcome)
                 (unless (car result)
                   (setcar result outcome)
                   (funcall on-done outcome)))))
          (agent-propose-request
           id text
           :label label
           :timeout secs
           :resolve (lambda (answer)
                      (funcall finish
                               (cond
                                ((eq answer 'reject) "Status: rejected")
                                ((eq answer 'timeout) "Status: timeout")
                                (t answer))))))
        nil)
    (error (funcall on-done (error-message-string err)) nil)))

(defun mcp-emacs-propose-text (text label timeout)
  "Raise TEXT in an editable review buffer and block until it is answered.
Open `agent-propose-request' with TEXT shown, wait cooperatively until the
human accepts it -- possibly after editing it in the buffer -- rejects it,
or TIMEOUT elapses, then return the outcome.  An accept returns the
buffer's final text exactly as the human left it; a reject returns
\"Status: rejected\"; a timeout returns \"Status: timeout\", leaving
nothing applied.
LABEL is a name for the proposal shown in the review buffer's header line.
TIMEOUT is capped at `mcp-emacs-propose-text-max-timeout' and defaults to
`mcp-emacs-propose-text-default-timeout'.

Refuses to run under a process filter.  The wait needs a command loop to
deliver the human's edits and keys to the review buffer, and a filter has
none -- Emacs binds `inhibit-quit' to t there, so the review would show
with dead keys and freeze Emacs until the timeout expired.  Callers
reaching this from a filter want `mcp-emacs-propose-text-async'."
  (when inhibit-quit
    (error (concat "propose_text cannot run synchronously here: no command "
                   "loop to answer the review (use mcp-emacs-propose-text-async)")))
  (let* ((secs (min mcp-emacs-propose-text-max-timeout
                    (if (and (numberp timeout) (> timeout 0))
                        timeout
                      mcp-emacs-propose-text-default-timeout)))
         (result (list nil))
         ;; The async helper answers from its own timeout timer at SECS;
         ;; the extra second is grace so that answer wins the poll.
         (deadline (+ (float-time) secs 1)))
    (mcp-emacs-propose-text-async
     text label timeout
     (lambda (outcome) (setcar result outcome)))
    (while (and (null (car result)) (< (float-time) deadline))
      (mcp-emacs--wait-tick mcp-emacs-org-task-wait-poll-interval))
    (or (car result) "Status: timeout")))

;;; Project / workspace tools

;; These use built-in project.el as the base and opportunistically use
;; projectile when it is loaded; projectile symbols are referenced only
;; behind a `featurep' guard so no hard dependency is introduced.
(declare-function projectile-known-projects "projectile" ())
(declare-function projectile-project-files "projectile" (project-dir))
(declare-function projectile-project-root "projectile" (&optional dir))
(declare-function project-remember-project "project" (pr &optional no-write))

(defun mcp-emacs-get-workspace-folders ()
  "Return the project/workspace roots Emacs knows about, one per line."
  (condition-case err
      (let ((roots
             (if (featurep 'projectile)
                 (projectile-known-projects)
               (when (require 'project nil t)
                 (project-known-project-roots)))))
        (if roots
            (string-join roots "\n")
          "No known workspace folders"))
    (error (error-message-string err))))

(defun mcp-emacs-list-project-files ()
  "Return the files tracked in the current project, one per line."
  (condition-case err
      (if (featurep 'projectile)
          (let ((root (projectile-project-root)))
            (if (not root)
                "Not inside a project"
              (let ((files (projectile-project-files root)))
                (if files (string-join files "\n") "No files in project"))))
        (if (not (require 'project nil t))
            "project.el is not available"
          (let ((proj (with-current-buffer (mcp-emacs--current-buffer)
                        (project-current))))
            (if (not proj)
                "Not inside a project"
              (let ((files (ignore-errors (project-files proj))))
                (if files (string-join files "\n") "No files in project"))))))
    (error (error-message-string err))))

(defun mcp-emacs-switch-project (path)
  "Switch Emacs's active project to PATH (a project root).
Open the root in a `dired' buffer so subsequent tools that read the
current buffer resolve to that project, and register it with project.el's
known-projects list.  Programmatic (never prompts).  Return a status
string; leave the active project unchanged when PATH is not a project."
  (condition-case err
      (let ((dir (and path (file-name-as-directory (expand-file-name path)))))
        (cond
         ((or (null dir) (not (file-directory-p dir)))
          (format "Not a directory: %s" path))
         ((not (require 'project nil t))
          "project.el is not available")
         ((not (project-current nil dir))
          (format "Not a project: %s" dir))
         (t
          (when (fboundp 'project-remember-project)
            (ignore-errors (project-remember-project (project-current nil dir))))
          (dired dir)
          (format "Switched project to %s" dir))))
    (error (error-message-string err))))

(defun mcp-emacs-find-file-in-project (name)
  "Resolve NAME against the current project's files and open the match.
Return the resolved path, or a status string when there is no match."
  (condition-case err
      (if (not (require 'project nil t))
          "project.el is not available"
        (let ((proj (with-current-buffer (mcp-emacs--current-buffer)
                      (project-current))))
          (if (not proj)
              "Not inside a project"
            (let* ((files (ignore-errors (project-files proj)))
                   (match (seq-find
                           (lambda (f)
                             (or (string= (file-name-nondirectory f) name)
                                 (string-suffix-p (concat "/" name) f)))
                           files)))
              (if match
                  (progn (find-file match) match)
                (format "No file matching %s in project" name))))))
    (error (error-message-string err))))

(provide 'mcp-emacs)

;;; mcp-emacs.el ends here
