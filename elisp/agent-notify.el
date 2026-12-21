;;; agent-notify.el --- Notify when an agent conversation needs you -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.15.2
;; Package-Requires: ((emacs "28.1"))
;; Keywords: tools
;; URL: https://github.com/gbastkowski/mcp-emacs

;;; Commentary:

;; Turn on `agent-notify-mode' to get a desktop notification, and
;; optionally a sound, when a conversation finishes its reply or asks
;; for a permission or an answer.  Conversations you are looking at in
;; a focused Emacs frame stay quiet.

;;; Code:

(require 'agent-backend)
(require 'subr-x)

(declare-function notifications-notify "notifications" (&rest params))

(defgroup agent-notify nil
  "Notifications for agent conversations."
  :group 'agent-backend
  :prefix "agent-notify-")

(defcustom agent-notify-done-sound nil
  "Sound file played when a reply has arrived, or nil for silence."
  :type '(choice (const :tag "No sound" nil) file))

(defcustom agent-notify-request-sound nil
  "Sound file played when a conversation asks for permission or an answer."
  :type '(choice (const :tag "No sound" nil) file))

(defcustom agent-notify-sound-command
  (if (eq system-type 'darwin) '("afplay") '("paplay"))
  "Command and arguments that play a sound file given as the last argument."
  :type '(repeat string))

(defcustom agent-notify-when 'unfocused
  "When to notify.
`unfocused' skips conversations shown in a focused Emacs frame;
`always' notifies regardless."
  :type '(choice (const unfocused) (const always)))

(defun agent-notify--watched-p (buffer)
  "Return non-nil when BUFFER is shown in a frame that has focus."
  (seq-some (lambda (window) (eq (frame-focus-state (window-frame window)) t))
            (get-buffer-window-list buffer nil t)))

(defun agent-notify--title (buffer)
  "Return the name of the project BUFFER's conversation works in."
  (with-current-buffer buffer
    (file-name-nondirectory
     (directory-file-name
      (or (and (bound-and-true-p agent-backend--instance)
               (agent-backend-project-root agent-backend--instance))
          default-directory)))))

(defun agent-notify-visit (name)
  "Show the conversation buffer NAME and raise its frame."
  (when-let* ((buffer (get-buffer name)))
    (select-frame-set-input-focus (window-frame (display-buffer buffer)))
    (pop-to-buffer buffer)))

(defun agent-notify--desktop (title message buffer)
  "Show a desktop notification with TITLE and MESSAGE for BUFFER."
  (cond
   ((executable-find "terminal-notifier")
    (let ((visit (format "(agent-notify-visit %S)" (buffer-name buffer))))
      (apply #'start-process "agent-notify" nil "terminal-notifier"
             "-title" title "-message" message
             "-group" (concat "emacs-agent-" (buffer-name buffer))
             (append (and (eq system-type 'darwin) '("-activate" "org.gnu.Emacs"))
                     (when-let* ((client (executable-find "emacsclient")))
                       (list "-execute"
                             (concat (shell-quote-argument client) " --eval "
                                     (shell-quote-argument visit))))))))
   ((eq system-type 'darwin)
    (start-process "agent-notify" nil "osascript" "-e"
                   (format "display notification %S with title %S" message title)))
   ((require 'notifications nil t)
    (notifications-notify :title title :body message))
   (t (message "%s: %s" title message))))

(defun agent-notify--play (file)
  "Play sound FILE in the background, if it exists."
  (when (and file agent-notify-sound-command (file-readable-p file))
    (apply #'start-process "agent-notify-sound" nil
           (append agent-notify-sound-command (list (expand-file-name file))))))

(defun agent-notify--on-event (buffer event)
  "Notify about EVENT from conversation BUFFER when it needs attention."
  (when-let* ((what (pcase (plist-get event :kind)
                      ('finished '("Response ready" . done))
                      ('permission-request '("Permission needed" . request))
                      ('question-request '("Question waiting" . request))))
              ((buffer-live-p buffer))
              ((or (eq agent-notify-when 'always)
                   (not (agent-notify--watched-p buffer)))))
    (ignore-errors
      (agent-notify--desktop (agent-notify--title buffer) (car what) buffer))
    (ignore-errors
      (agent-notify--play (if (eq (cdr what) 'done)
                              agent-notify-done-sound
                            agent-notify-request-sound)))))

;;;###autoload
(define-minor-mode agent-notify-mode
  "Notify when an agent conversation has replied or needs input."
  :global t
  :group 'agent-notify
  (if agent-notify-mode
      (add-hook 'agent-backend-event-functions #'agent-notify--on-event)
    (remove-hook 'agent-backend-event-functions #'agent-notify--on-event)))

(provide 'agent-notify)
;;; agent-notify.el ends here
