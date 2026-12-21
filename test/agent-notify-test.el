;;; agent-notify-test.el --- Conversation notification tests -*- lexical-binding: t; -*-

(add-to-list 'load-path (expand-file-name "elisp"))
(add-to-list 'load-path (expand-file-name "test"))
(require 'test-helper)
(require 'agent-notify)

(let* ((sound (make-temp-file "agent-notify-" nil ".mp3"))
       (agent-notify-done-sound sound)
       (agent-notify-request-sound nil)
       (agent-notify-when 'unfocused)
       (agent-backend-event-functions nil)
       notified played watched)
  (unwind-protect
      (cl-letf (((symbol-function 'agent-notify--desktop)
                 (lambda (title message _buffer) (push (list title message) notified)))
                ((symbol-function 'start-process)
                 (lambda (_name _buffer &rest command) (push command played) nil))
                ((symbol-function 'agent-notify--watched-p) (lambda (_buffer) watched)))
        (with-temp-buffer
          (rename-buffer "*opencode:ses_1*" t)
          (setq default-directory "/tmp/project/")
          (describe "agent-notify-mode"
            (it "stays quiet until it is turned on"
              (agent-backend--publish (current-buffer) '(:kind finished))
              (check notified nil))
            (agent-notify-mode 1)
            (it "notifies and plays the done sound when a reply arrives"
              (agent-backend--publish (current-buffer) '(:kind finished))
              (check (car notified) '("project" "Response ready"))
              (check (car played) (append agent-notify-sound-command (list sound))))
            (it "notifies about requests without a sound when none is set"
              (setq played nil)
              (agent-backend--publish (current-buffer) '(:kind permission-request))
              (check (car notified) '("project" "Permission needed"))
              (check played nil))
            (it "ignores streaming text and interrupts"
              (setq notified nil)
              (agent-backend--publish (current-buffer) '(:kind text :text "hi"))
              (agent-backend--publish (current-buffer) '(:kind interrupted))
              (check notified nil))
            (it "stays quiet while you are looking at the conversation"
              (setq watched t)
              (agent-backend--publish (current-buffer) '(:kind finished))
              (check notified nil))
            (it "notifies anyway when set to always"
              (let ((agent-notify-when 'always))
                (agent-backend--publish (current-buffer) '(:kind finished))
                (check (length notified) 1)))
            (agent-notify-mode -1)
            (it "stops when turned off"
              (setq watched nil notified nil)
              (agent-backend--publish (current-buffer) '(:kind finished))
              (check notified nil)))))
    (agent-notify-mode -1)
    (delete-file sound)))

(test-helper-summary)
;;; agent-notify-test.el ends here
