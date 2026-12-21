;;; mcp-emacs-gtd.el --- GTD helpers over Org files -*- lexical-binding: t; -*-

;; Author: Gunnar Bastkowski
;; Version: 1.15.1
;; Package-Requires: ((emacs "28.1"))
;; Keywords: tools, outlines
;; URL: https://github.com/gbastkowski/mcp-emacs

;;; Commentary:

;; Helpers behind the GTD tools of the MCP server: capture to the inbox,
;; list and change tasks anywhere in the agenda files, show the agenda,
;; refile, clock, and summarise a weekly review.  They follow the user's
;; own Org configuration: `org-agenda-files', TODO keywords,
;; `org-refile-targets' and `org-stuck-projects'.
;;
;; A task is named by its file and heading text.  The line number from a
;; listing disambiguates headings that share a text.  A change is saved
;; when the buffer had no unsaved edits before, so unsaved human work is
;; never written along with it.

;;; Code:

(require 'org)
(require 'org-agenda)
(require 'org-clock)
(require 'org-refile nil t)
(require 'seq)
(require 'subr-x)

(defgroup mcp-emacs-gtd nil
  "GTD tools for the mcp-emacs server."
  :group 'mcp-emacs
  :prefix "mcp-emacs-gtd-")

(defcustom mcp-emacs-gtd-inbox-file nil
  "File new captures go to.  Nil means `org-default-notes-file'."
  :type '(choice (const :tag "org-default-notes-file" nil) file)
  :group 'mcp-emacs-gtd)

(defcustom mcp-emacs-gtd-inbox-regexp "inbox"
  "Agenda files whose name matches this regexp are inboxes in a review."
  :type 'regexp
  :group 'mcp-emacs-gtd)

(defcustom mcp-emacs-gtd-next-keywords '("NEXT")
  "TODO keywords that mark next actions."
  :type '(repeat string)
  :group 'mcp-emacs-gtd)

(defcustom mcp-emacs-gtd-waiting-keywords '("WAIT" "WAITING")
  "TODO keywords that mark items waiting for someone else."
  :type '(repeat string)
  :group 'mcp-emacs-gtd)

(defcustom mcp-emacs-gtd-save t
  "Whether to save a changed Org file that had no unsaved edits before."
  :type 'boolean
  :group 'mcp-emacs-gtd)

(defcustom mcp-emacs-gtd-limit 200
  "Most tasks a listing returns."
  :type 'integer
  :group 'mcp-emacs-gtd)

;;;; Finding tasks

(defun mcp-emacs-gtd--files (&optional file)
  "Return FILE, expanded, or every agenda file."
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((path (expand-file-name file)))
        (unless (file-readable-p path)
          (user-error "No such Org file: %s" file))
        (list path))
    (org-agenda-files t)))

(defun mcp-emacs-gtd--buffer (file)
  "Return the Org buffer visiting FILE."
  (let ((buffer (find-file-noselect (expand-file-name file))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'org-mode)
        (user-error "Not an Org file: %s" file)))
    buffer))

(defun mcp-emacs-gtd--heading ()
  "Return the heading at point without keyword, priority, tags or comment."
  (org-get-heading t t t t))

(defun mcp-emacs-gtd--locate (file heading &optional line)
  "Return a marker at the task HEADING in FILE.
LINE, when given, selects among headings with the same text."
  (unless (and (stringp heading) (not (string-empty-p heading)))
    (user-error "No heading was given"))
  (with-current-buffer (mcp-emacs-gtd--buffer file)
    (org-with-wide-buffer
     (let ((wanted (string-trim heading))
           matches)
       (goto-char (point-min))
       (while (re-search-forward org-heading-regexp nil t)
         (save-excursion
           (beginning-of-line)
           (when (equal (string-trim (mcp-emacs-gtd--heading)) wanted)
             (push (cons (line-number-at-pos) (point-marker)) matches))))
       (setq matches (nreverse matches))
       (cond
        ((null matches)
         (user-error "No heading %S in %s" heading file))
        ((and (integerp line) (assq line matches))
         (cdr (assq line matches)))
        ((null (cdr matches)) (cdar matches))
        (t (user-error "Heading %S occurs on lines %s of %s; pass the line"
                       heading (mapconcat (lambda (m) (number-to-string (car m)))
                                          matches ", ")
                       file)))))))

(defun mcp-emacs-gtd--describe ()
  "Describe the task at point on one line."
  (let ((keyword (org-get-todo-state))
        (priority (and (looking-at org-complex-heading-regexp) (match-string 3)))
        (tags (org-get-tags nil t))
        (scheduled (org-entry-get nil "SCHEDULED"))
        (deadline (org-entry-get nil "DEADLINE"))
        (path (org-get-outline-path)))
    (concat (format "%s:%d " (file-name-nondirectory (buffer-file-name))
                    (line-number-at-pos))
            (if keyword (concat keyword " ") "")
            (if priority (concat priority " ") "")
            (mcp-emacs-gtd--heading)
            (if tags (format " :%s:" (string-join tags ":")) "")
            (if scheduled (concat " SCHEDULED: " scheduled) "")
            (if deadline (concat " DEADLINE: " deadline) "")
            (if path (format " (in %s)" (string-join path " / ")) ""))))

(defun mcp-emacs-gtd--map (match files fn)
  "Call FN at each heading matching MATCH in FILES; collect non-nil results."
  (let (results)
    (dolist (file files)
      (with-current-buffer (mcp-emacs-gtd--buffer file)
        (org-with-wide-buffer
         (org-map-entries (lambda () (when-let* ((r (funcall fn))) (push r results)))
                          match 'file))))
    (nreverse results)))

(defun mcp-emacs-gtd--edit (marker fn)
  "Call FN at MARKER and save its buffer when it had no unsaved edits."
  (with-current-buffer (marker-buffer marker)
    (let ((clean (not (buffer-modified-p)))
          (org-inhibit-logging 'note))
      (prog1 (org-with-wide-buffer
              (goto-char marker)
              (org-back-to-heading t)
              (funcall fn))
        (when (and mcp-emacs-gtd-save clean (buffer-file-name) (buffer-modified-p))
          (save-buffer))))))

(defun mcp-emacs-gtd--lines (title lines &optional empty)
  "Format LINES under TITLE, or EMPTY when there are none."
  (if lines
      (let ((shown (seq-take lines mcp-emacs-gtd-limit)))
        (concat title (format " (%d)\n" (length lines))
                (mapconcat (lambda (line) (concat "- " line)) shown "\n")
                (when (> (length lines) (length shown))
                  (format "\n- … %d more" (- (length lines) (length shown))))))
    (concat title ": " (or empty "none"))))

;;;; Capture and listing

(defun mcp-emacs-gtd-capture (title &optional body keyword tags file)
  "Append a top-level TITLE entry to the inbox, or to FILE.
BODY becomes its text, KEYWORD its TODO keyword (default TODO, \"\" for
none) and TAGS (a list of strings) its tags."
  (let* ((title (string-trim (or title "")))
         (file (or file mcp-emacs-gtd-inbox-file org-default-notes-file))
         (keyword (if (null keyword) "TODO" keyword)))
    (when (string-empty-p title)
      (user-error "No title was given"))
    (unless file
      (user-error "No inbox file; set `mcp-emacs-gtd-inbox-file'"))
    (with-current-buffer (mcp-emacs-gtd--buffer file)
      (when (and (not (string-empty-p keyword))
                 (not (member keyword org-todo-keywords-1)))
        (user-error "Unknown TODO keyword %s; known: %s"
                    keyword (string-join org-todo-keywords-1 " ")))
      (let ((clean (not (buffer-modified-p))))
        (org-with-wide-buffer
         (goto-char (point-max))
         (unless (bolp) (insert "\n"))
         (insert "* " (if (string-empty-p keyword) "" (concat keyword " ")) title "\n")
         (forward-line -1)
         (when tags (org-set-tags tags))
         (when (and body (not (string-blank-p body)))
           (org-end-of-subtree t t)
           (insert (string-trim-right body) "\n")))
        (when (and mcp-emacs-gtd-save clean (buffer-file-name))
          (save-buffer))
        (format "Captured %S in %s" title (abbreviate-file-name (buffer-file-name)))))))

(defun mcp-emacs-gtd-list-tasks (&optional match file include-done)
  "List tasks matching the Org MATCH string in FILE or the agenda files.
Without MATCH list open tasks; INCLUDE-DONE also lists finished ones."
  (let* ((match (if (and match (not (string-empty-p match)))
                    match
                  (if include-done "TODO<>\"\"" "/!")))
         (tasks (mcp-emacs-gtd--map match (mcp-emacs-gtd--files file)
                                    #'mcp-emacs-gtd--describe)))
    (mcp-emacs-gtd--lines (format "Tasks matching %s" match) tasks)))

(defun mcp-emacs-gtd-agenda (&optional span date)
  "Return the agenda for SPAN (`day' or `week') from DATE (YYYY-MM-DD)."
  (let* ((span (if (equal span "week") 'week 'day))
         (start (and date (not (string-empty-p date))
                     (time-to-days (org-time-string-to-time date))))
         (org-agenda-buffer-name "*mcp-emacs-agenda*")
         (org-agenda-sticky nil)
         (org-agenda-window-setup 'current-window)
         (inhibit-message t))
    (save-window-excursion
      (org-agenda-list nil start span)
      (prog1 (string-trim (buffer-substring-no-properties (point-min) (point-max)))
        (kill-buffer)))))

;;;; Changing tasks

(defun mcp-emacs-gtd-update (file heading &optional line changes)
  "Change the task HEADING in FILE (at LINE when ambiguous).
CHANGES is an alist with any of `keyword', `priority', `tags',
`add_tags', `remove_tags', `scheduled' and `deadline'.  An empty
priority, scheduled or deadline removes it."
  (let-alist changes
    (mcp-emacs-gtd--edit
     (mcp-emacs-gtd--locate file heading line)
     (lambda ()
       (when .keyword
         (unless (member .keyword (cons "" org-todo-keywords-1))
           (user-error "Unknown TODO keyword %s; known: %s"
                       .keyword (string-join org-todo-keywords-1 " ")))
         (org-todo (if (string-empty-p .keyword) 'none .keyword)))
       (when .priority
         (if (string-empty-p .priority)
             (org-priority 'remove)
           (org-priority (string-to-char (upcase .priority)))))
       (when (or .tags .add_tags .remove_tags)
         (org-set-tags
          (seq-uniq
           (seq-difference (append (if .tags (append .tags nil) (org-get-tags nil t))
                                   (append .add_tags nil))
                           (append .remove_tags nil)))))
       (when .scheduled
         (if (string-empty-p .scheduled) (org-schedule '(4)) (org-schedule nil .scheduled)))
       (when .deadline
         (if (string-empty-p .deadline) (org-deadline '(4)) (org-deadline nil .deadline)))
       (concat "Updated " (mcp-emacs-gtd--describe))))))

(defun mcp-emacs-gtd--refile-targets (file)
  "Return `org-refile-targets' entries as seen from FILE, named by path."
  (with-current-buffer (mcp-emacs-gtd--buffer file)
    (let ((org-refile-use-outline-path 'file)
          (org-refile-use-cache nil))
      (org-refile-get-targets))))

(defun mcp-emacs-gtd-refile-targets (&optional query file)
  "List refile target names containing QUERY, as seen from FILE."
  (let* ((file (or file (car (mcp-emacs-gtd--files))))
         (names (seq-filter (lambda (name)
                              (or (null query) (string-empty-p query)
                                  (string-match-p (regexp-quote query) name)))
                            (mapcar #'car (mcp-emacs-gtd--refile-targets file)))))
    (mcp-emacs-gtd--lines "Refile targets" names)))

(defun mcp-emacs-gtd-refile (file heading target &optional line)
  "Move the task HEADING in FILE (at LINE when ambiguous) below TARGET.
TARGET is a refile target name as listed by `mcp-emacs-gtd-refile-targets'."
  (let* ((marker (mcp-emacs-gtd--locate file heading line))
         (targets (mcp-emacs-gtd--refile-targets file))
         (target-entry (or (assoc target targets)
                           (assoc (concat target "/") targets)))
         (target-buffer (and target-entry (find-buffer-visiting (nth 1 target-entry))))
         (target-clean (or (null target-buffer) (not (buffer-modified-p target-buffer)))))
    (unless target-entry
      (user-error "Unknown refile target %S; candidates: %s" target
                  (string-join (seq-take (seq-filter (lambda (name)
                                                       (string-match-p (regexp-quote target) name))
                                                     (mapcar #'car targets))
                                         10)
                               ", ")))
    (mcp-emacs-gtd--edit marker (lambda () (org-refile nil nil target-entry)))
    (when-let* ((buffer (find-buffer-visiting (nth 1 target-entry))))
      (with-current-buffer buffer
        (when (and mcp-emacs-gtd-save target-clean (buffer-modified-p))
          (save-buffer))))
    (format "Refiled %S to %s" heading (car target-entry))))

;;;; Clocking

(defun mcp-emacs-gtd-clock-in (file heading &optional line)
  "Start the clock on the task HEADING in FILE (at LINE when ambiguous)."
  (mcp-emacs-gtd--edit (mcp-emacs-gtd--locate file heading line)
                       (lambda () (org-clock-in) (concat "Clocked in: " heading))))

(defun mcp-emacs-gtd-clock-out ()
  "Stop the running clock and report the task and time."
  (unless (org-clocking-p)
    (user-error "No clock is running"))
  (let* ((marker (copy-marker org-clock-marker))
         (task org-clock-current-task)
         (minutes (org-clock-get-clocked-time)))
    (mcp-emacs-gtd--edit marker (lambda () (org-clock-out)))
    (format "Clocked out of %s after %s" task (org-duration-from-minutes minutes))))

;;;; Weekly review

(defun mcp-emacs-gtd--done-p ()
  "Return non-nil when the entry at point is finished."
  (member (org-get-todo-state) org-done-keywords))

(defun mcp-emacs-gtd--stuck ()
  "Describe the entry at point if `org-stuck-projects' calls it stuck."
  (pcase-let* ((`(,_match ,keywords ,tags ,regexp) org-stuck-projects)
               (end (save-excursion (org-end-of-subtree t) (point))))
    (unless (save-excursion
              (forward-line 1)
              (let ((found nil))
                (while (and (not found) (re-search-forward org-heading-regexp end t))
                  (save-excursion
                    (beginning-of-line)
                    (when (or (member (org-get-todo-state) keywords)
                              (seq-intersection (org-get-tags nil t) tags))
                      (setq found t))))
                (or found
                    (and regexp (not (string-empty-p regexp))
                         (save-excursion (re-search-forward regexp end t))))))
      (mcp-emacs-gtd--describe))))

(defun mcp-emacs-gtd-review ()
  "Summarise the agenda files for a weekly review."
  (let* ((files (mcp-emacs-gtd--files))
         (inboxes (seq-filter (lambda (f) (string-match-p mcp-emacs-gtd-inbox-regexp
                                                           (file-name-nondirectory f)))
                              files))
         (today (time-to-days nil))
         (inbox (mcp-emacs-gtd--map "LEVEL=1" inboxes
                                    (lambda () (unless (mcp-emacs-gtd--done-p)
                                                 (mcp-emacs-gtd--describe)))))
         (stuck (mcp-emacs-gtd--map (car org-stuck-projects) files #'mcp-emacs-gtd--stuck))
         (overdue (mcp-emacs-gtd--map
                   "/!" files
                   (lambda ()
                     (when (seq-some (lambda (property)
                                       (when-let* ((stamp (org-entry-get nil property)))
                                         (< (time-to-days (org-time-string-to-time stamp))
                                            today)))
                                     '("DEADLINE" "SCHEDULED"))
                       (mcp-emacs-gtd--describe)))))
         (waiting (mcp-emacs-gtd--map
                   "/!" files
                   (lambda () (when (member (org-get-todo-state) mcp-emacs-gtd-waiting-keywords)
                                (mcp-emacs-gtd--describe)))))
         (contexts (make-hash-table :test 'equal)))
    (mcp-emacs-gtd--map
     "/!" files
     (lambda ()
       (when (member (org-get-todo-state) mcp-emacs-gtd-next-keywords)
         (dolist (tag (or (seq-filter (lambda (tag) (string-prefix-p "@" tag))
                                      (org-get-tags))
                          '("no context")))
           (puthash tag (1+ (gethash tag contexts 0)) contexts)))
       nil))
    (string-join
     (list (mcp-emacs-gtd--lines "Inbox items to process" inbox "empty")
           (mcp-emacs-gtd--lines "Stuck projects" stuck)
           (mcp-emacs-gtd--lines "Overdue" overdue)
           (mcp-emacs-gtd--lines "Waiting for" waiting)
           (let (counts)
             (maphash (lambda (tag n) (push (format "%s: %d" tag n) counts)) contexts)
             (concat "Next actions by context: "
                     (if counts (string-join (sort counts #'string<) ", ") "none"))))
     "\n\n")))

(provide 'mcp-emacs-gtd)
;;; mcp-emacs-gtd.el ends here
