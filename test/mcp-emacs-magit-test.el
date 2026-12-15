;;; mcp-emacs-magit-test.el --- Commit message suggestion tests -*- lexical-binding: t; -*-

(add-to-list 'load-path (expand-file-name "elisp"))
(add-to-list 'load-path (expand-file-name "test"))
(require 'test-helper)
(require 'mcp-emacs-magit)

(defvar git-commit-setup-hook nil)

(defun mcp-emacs-magit-test--wait (ready)
  "Return non-nil if READY becomes true while handling process output."
  (let ((deadline (+ (float-time) 5)))
    (while (and (not (funcall ready)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall ready)))

(let* ((root (file-name-as-directory (make-temp-file "mcp-magit-" t)))
       (default-directory root)
       (edit-message (expand-file-name ".git/COMMIT_EDITMSG" root))
       (mcp-emacs-magit-message-mode nil)
       (git-commit-setup-hook nil)
       callback prompt)
  (unwind-protect
      (progn
        (unless (zerop (call-process "git" nil nil nil "init" "-q"))
          (error "Could not initialize Git fixture"))
        (write-region "staged version\n" nil "change.txt" nil 'silent)
        (unless (zerop (call-process "git" nil nil nil "add" "--" "change.txt"))
          (error "Could not stage Git fixture"))
        (write-region "unstaged edit\n" nil "change.txt" nil 'silent)
        (write-region "Use an imperative subject.\n" nil "AGENTS.md" nil 'silent)
        (cl-letf (((symbol-function 'magit-toplevel) (lambda (&rest _) root))
                  ((symbol-function 'mcp-emacs-magit--generate)
                   (lambda (text reply) (setq prompt text callback reply))))
          (describe "Magit commit message suggestions"
            (with-temp-buffer
              (setq-local buffer-file-name edit-message
                          git-commit-mode t
                          comment-start "#")
              (insert "\n# Git instructions\n")
              (it "requires opt-in and uses the staged patch through the setup hook"
                (run-hooks 'git-commit-setup-hook)
                (check callback nil)
                (mcp-emacs-magit-message-mode 1)
                (run-hooks 'git-commit-setup-hook)
                (check-that (mcp-emacs-magit-test--wait (lambda () callback)))
                (check-that (string-search "\n+staged version" prompt))
                (check (string-match-p "unstaged edit" prompt) nil)
                (check-that (string-search "Use an imperative subject." prompt)))
              (it "keeps the suggestion outside the message until explicitly accepted"
                (funcall callback "Add the staged file\n\nExplain the change.")
                (check (buffer-string) "\n# Git instructions\n")
                (check-that (overlayp mcp-emacs-magit--preview))
                (mcp-emacs-magit-accept-suggestion)
                (check (buffer-string)
                       "Add the staged file\n\nExplain the change.\n\n\n# Git instructions\n")
                (check mcp-emacs-magit--preview nil)))
            (with-temp-buffer
              (setq-local buffer-file-name edit-message
                          git-commit-mode t
                          comment-start ";")
              (insert "\n; Git instructions\n"
                      "; ------------------------ >8 ------------------------\n"
                      "diff --git c/file i/file\n+commit patch\n"
                      "; --------------------------------------------------\n"
                      "diff --git i/file w/file\n+unstaged edit\n")
              (it "uses Git's prospective patch and skips the double-verbose unstaged patch"
                (setq callback nil)
                (run-hooks 'git-commit-setup-hook)
                (check-that (mcp-emacs-magit-test--wait (lambda () callback)))
                (check-that (string-search "+commit patch" prompt))
                (check (string-search "unstaged edit" prompt) nil))
              (it "discards a late response after the user starts writing"
                (goto-char (point-min))
                (insert "My own message")
                (funcall callback "Late suggestion")
                (check mcp-emacs-magit--preview nil)
                (check-that (string-prefix-p "My own message" (buffer-string))))
              (it "skips prefilled commit messages"
                (setq callback nil)
                (cl-letf (((symbol-function 'magit-toplevel)
                           (lambda (&rest _) (error "Must not look up project"))))
                  (run-hooks 'git-commit-setup-hook))
                (check callback nil))))))
    (mcp-emacs-magit-message-mode -1)
    (delete-directory root t)))

(require 'opencode-client)

(describe "OpenCode commit message generation"
  (it "asks for text without creating an agent session"
    (let ((agent-backend-preference 'opencode)
          (backend (make-instance 'opencode-client-backend))
          request answer)
      (cl-letf (((symbol-function 'opencode-client--registered-backend)
                 (lambda () backend))
                ((symbol-function 'opencode-client--request)
                 (lambda (method path body connection then _else)
                   (setq request (list method path body connection))
                   (funcall then '((data . ((text . "Summarize the change"))))))))
        (mcp-emacs-magit--generate "Commit prompt" (lambda (text) (setq answer text))))
      (check request (list 'post "/api/experimental/generate/text"
                           '((prompt . "Commit prompt")) backend))
      (check answer "Summarize the change"))))

(test-helper-summary)
;;; mcp-emacs-magit-test.el ends here
