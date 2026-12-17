;;; mcp-emacs-gtd-test.el --- GTD tool tests -*- lexical-binding: t; -*-

(add-to-list 'load-path (expand-file-name "elisp"))
(add-to-list 'load-path (expand-file-name "test"))
(require 'test-helper)
(require 'mcp-emacs-gtd)

(let* ((root (file-name-as-directory (make-temp-file "mcp-gtd-" t)))
       (inbox (expand-file-name "inbox-test.org" root))
       (projects (expand-file-name "projects.org" root))
       (org-agenda-files (list inbox projects))
       (org-default-notes-file inbox)
       (org-todo-keywords '((sequence "TODO(t)" "NEXT(n)" "WAIT(w)" "|" "DONE(d)" "KILL(k)")))
       (org-refile-targets `((,projects :maxlevel . 2)))
       (org-stuck-projects '("+LEVEL=1+project/-DONE" ("TODO" "NEXT") nil ""))
       (org-log-done 'time)
       (mcp-emacs-gtd-inbox-file nil))
  (unwind-protect
      (progn
        (with-temp-file inbox (insert "* TODO Call plumber\n"))
        (with-temp-file projects
          (insert "* Garden :project:\n** NEXT Buy seeds :@errand:\n"
                  "SCHEDULED: <2000-01-03 Mon>\n"
                  "** WAIT Neighbour returns ladder\n"
                  "* Tax return :project:\n** DONE Collect receipts\n"
                  "* Review\n** TODO Same\n** TODO Same\n"))
        (describe "org_capture"
          (it "appends a TODO entry with tags and body to the inbox and saves it"
            (mcp-emacs-gtd-capture "Renew passport" "Expires in March." nil '("@home"))
            (with-current-buffer (find-buffer-visiting inbox)
              (check (buffer-modified-p) nil))
            (check-that (string-match-p
                         "^\\* TODO Renew passport[ \t]+:@home:\nExpires in March.\n"
                         (with-temp-buffer (insert-file-contents inbox) (buffer-string)))))
          (it "refuses an unknown keyword"
            (check-that (condition-case nil
                            (progn (mcp-emacs-gtd-capture "x" nil "MAYBE") nil)
                          (user-error t)))))
        (describe "org_list_tasks"
          (it "lists open tasks with their file, line, keyword and outline path"
            (let ((out (mcp-emacs-gtd-list-tasks)))
              (check-that (string-search "projects.org:2 NEXT Buy seeds :@errand:" out))
              (check-that (string-search "(in Garden)" out))
              (check (string-search "Collect receipts" out) nil)))
          (it "accepts Org match syntax for GTD lists"
            (let ((out (mcp-emacs-gtd-list-tasks "/WAIT")))
              (check-that (string-search "Neighbour returns ladder" out))
              (check (string-search "Buy seeds" out) nil))))
        (describe "org_update_task"
          (it "changes keyword, priority, tags and deadline of a task by heading"
            (mcp-emacs-gtd-update projects "Buy seeds" nil
                                  '((keyword . "TODO") (priority . "A")
                                    (add_tags . ["garden"]) (deadline . "2030-05-01")))
            (let ((out (mcp-emacs-gtd-list-tasks "garden")))
              (check-that (string-search "TODO [#A] Buy seeds :@errand:garden:" out))
              (check-that (string-search "DEADLINE: <2030-05-01" out))))
          (it "removes a schedule with an empty value"
            (mcp-emacs-gtd-update projects "Buy seeds" nil '((scheduled . "")))
            (check (string-search "SCHEDULED" (mcp-emacs-gtd-list-tasks "garden")) nil))
          (it "asks for the line when headings repeat, and uses it"
            (check-that (string-search "lines 8, 9"
                                       (condition-case err
                                           (progn (mcp-emacs-gtd-update projects "Same" nil
                                                                        '((keyword . "NEXT")))
                                                  "")
                                         (user-error (error-message-string err)))))
            (mcp-emacs-gtd-update projects "Same" 9 '((keyword . "NEXT")))
            (check-that (string-search "projects.org:9 NEXT Same" (mcp-emacs-gtd-list-tasks)))))
        (describe "org_refile"
          (it "lists targets from org-refile-targets"
            (check-that (string-search "projects.org/Garden"
                                       (mcp-emacs-gtd-refile-targets "Garden"))))
          (it "moves an inbox item below a project and saves both files"
            (mcp-emacs-gtd-refile inbox "Call plumber" "projects.org/Garden")
            (check (string-search "Call plumber"
                                  (with-temp-buffer (insert-file-contents inbox) (buffer-string)))
                   nil)
            (check-that (string-search "(in Garden)"
                                       (mcp-emacs-gtd-list-tasks "/TODO" projects)))))
        (describe "org_clock_in and org_clock_out"
          (it "clocks a task in and out"
            (mcp-emacs-gtd-clock-in projects "Call plumber")
            (check-that (org-clocking-p))
            (check-that (string-prefix-p "Clocked out of Call plumber" (mcp-emacs-gtd-clock-out)))
            (check (org-clocking-p) nil)))
        (describe "org_weekly_review"
          (let ((review (mcp-emacs-gtd-review)))
            (it "lists unprocessed inbox items"
              (check-that (string-search "Inbox items to process (1)" review))
              (check-that (string-search "Renew passport" review)))
            (it "finds projects without a next action"
              (check-that (string-search "Tax return" review))
              (check (string-search "Garden :project:" (car (split-string review "Overdue"))) nil))
            (it "lists waiting-for items"
              (check-that (string-search "Waiting for (1)" review)))))
        (describe "org_agenda"
          (it "renders the week's agenda including the deadline"
            (check-that (string-search "Buy seeds" (mcp-emacs-gtd-agenda "week" "2030-04-29"))))))
    (dolist (file (list inbox projects))
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))
    (delete-directory root t)))

(test-helper-summary)
;;; mcp-emacs-gtd-test.el ends here
