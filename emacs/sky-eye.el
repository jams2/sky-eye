;;; sky-eye.el --- Chaptered diff review in Emacs  -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;;
;; An Emacs front end for sky-eye reviews (docs/emacs.md).  `sky-eye
;; analyze' (Node) builds the chapters; this package runs it
;; asynchronously, keeps its own copy of the session under
;; `.sky-eye/emacs/<session-id>/', and lists the chapters.  It never reads
;; or writes the web app's sessions.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'sky-eye-view)

(defcustom sky-eye-program "sky-eye"
  "Executable that provides the `analyze' subcommand."
  :group 'sky-eye
  :type 'string)

(defcustom sky-eye-annotation-setup-function nil
  "Called with a buffer showing a chapter, to enable the annotation backend."
  :group 'sky-eye
  :type '(choice (const nil) function))

(defcustom sky-eye-annotate-function nil
  "Called with (BUFFER BEG END TARGET) to comment on a region.
TARGET is a plist: :session :chapter :file :side :line :end-line."
  :group 'sky-eye
  :type '(choice (const nil) function))

(defcustom sky-eye-annotations-function nil
  "Called with a chapter id (or nil for all); returns annotation records.
Each record is a plist: :id :chapter :file :side :line :end-line :text
:author :state (`open' or `resolved') and optionally :replies, a list of
\(AUTHOR . TEXT).  `sky-eye-target-for-region' recovers the location
fields from an annotation's region."
  :group 'sky-eye
  :type '(choice (const nil) function))

(defcustom sky-eye-annotation-list-function nil
  "Called with no arguments to open the backend's own annotation browser."
  :group 'sky-eye
  :type '(choice (const nil) function))

(defvar sky-eye--code-window nil
  "The window the review shows code in; every link and jump reuses it.")

;;;; Repo and store

(defun sky-eye--root ()
  "Return the root of the repo containing `default-directory'."
  (or (locate-dominating-file
       default-directory
       (lambda (dir)
         (or (file-exists-p (expand-file-name ".git" dir))
             (file-directory-p (expand-file-name ".jj" dir)))))
      (user-error "Not in a git or jj repository")))

(defun sky-eye--jj-p (root)
  "Non-nil when ROOT is a jj repo (jj wins for colocated repos)."
  (file-directory-p (expand-file-name ".jj" root)))

(defun sky-eye--session-dir (root id)
  "Return the directory holding the stored copy of session ID under ROOT."
  (expand-file-name (concat ".sky-eye/emacs/" id "/") root))

(defun sky-eye--session-file (root id)
  (expand-file-name "session.json" (sky-eye--session-dir root id)))

(defun sky-eye--read-session (root id)
  "Read the stored copy of session ID under ROOT."
  (with-temp-buffer
    (insert-file-contents (sky-eye--session-file root id))
    (goto-char (point-min))
    (json-parse-buffer :object-type 'plist :array-type 'list
                       :null-object nil :false-object nil)))

(defun sky-eye--stored-ids (root)
  "Return the ids of the sessions stored under ROOT."
  (let ((dir (expand-file-name ".sky-eye/emacs/" root)))
    (when (file-directory-p dir)
      (seq-filter (lambda (id) (file-exists-p (sky-eye--session-file root id)))
                  (directory-files dir nil "\\`[^.]")))))

;;;; Viewed state

;; viewed.eld holds ((CHAPTER-ID FILE...) ...): the files of each chapter
;; marked viewed.  A chapter counts as viewed when every one of its files
;; is.  A bare CHAPTER-ID string (an older format) means all of its files.

(defun sky-eye--viewed-file (root id)
  (expand-file-name "viewed.eld" (sky-eye--session-dir root id)))

(defun sky-eye--viewed-alist (root id)
  (let ((file (sky-eye--viewed-file root id)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun sky-eye--chapter-files (chapter)
  (mapcar (lambda (slice) (plist-get slice :file)) (plist-get chapter :files)))

(defun sky-eye--viewed-files (root id chapter)
  "Return the files of CHAPTER marked viewed in session ID."
  (let ((entry (seq-find (lambda (e)
                           (equal (if (consp e) (car e) e) (plist-get chapter :id)))
                         (sky-eye--viewed-alist root id))))
    (cond ((null entry) nil)
          ((stringp entry) (sky-eye--chapter-files chapter))
          (t (cdr entry)))))

(defun sky-eye--chapter-viewed-p (root id chapter)
  "Non-nil when every file of CHAPTER is viewed."
  (let ((all (sky-eye--chapter-files chapter)))
    (and all (null (seq-difference all (sky-eye--viewed-files root id chapter))))))

(defun sky-eye--set-viewed (root id chapter files)
  "Record FILES as the viewed files of CHAPTER."
  (let* ((cid (plist-get chapter :id))
         (rest (seq-remove (lambda (e) (equal (if (consp e) (car e) e) cid))
                           (sky-eye--viewed-alist root id))))
    (make-directory (sky-eye--session-dir root id) t)
    (with-temp-file (sky-eye--viewed-file root id)
      (prin1 (if files (cons (cons cid files) rest) rest) (current-buffer)))))

(defun sky-eye--toggle-file-viewed (root id chapter file)
  (let ((files (sky-eye--viewed-files root id chapter)))
    (sky-eye--set-viewed root id chapter
                         (if (member file files)
                             (remove file files)
                           (cons file files)))))

(defun sky-eye--toggle-chapter-viewed (root id chapter)
  "Mark every file of CHAPTER viewed, or clear them when all already are."
  (sky-eye--set-viewed root id chapter
                       (unless (sky-eye--chapter-viewed-p root id chapter)
                         (sky-eye--chapter-files chapter))))

;;;; Refs

(defun sky-eye--lines (root program &rest args)
  "Return the output lines of PROGRAM ARGS run in ROOT, or nil on failure."
  (let ((default-directory root))
    (with-temp-buffer
      (when (zerop (apply #'process-file program nil t nil args))
        (split-string (buffer-string) "\n" t)))))

(defun sky-eye--ref-candidates (root)
  "Return refs to complete over: branches then recent commits."
  (if (sky-eye--jj-p root)
      (append '("@" "trunk()")
              (sky-eye--lines root "jj" "bookmark" "list" "-T" "name ++ \"\\n\""))
    (append (sky-eye--lines root "git" "for-each-ref" "--format=%(refname:short)"
                            "refs/heads" "refs/remotes")
            (mapcar (lambda (l) (car (split-string l " ")))
                    (sky-eye--lines root "git" "log" "-n" "20"
                                    "--format=%h %s")))))

(defun sky-eye--default-base (root candidates)
  "Return (BRANCH . MERGE-BASE) of HEAD with the repo's default branch, or nil.
The merge base, not the branch tip, is what a merge/pull request diffs
against, so it is the base that lines up with the forge (docs/emacs.md §8).
Only git is resolved; jj has no default."
  (unless (sky-eye--jj-p root)
    (when-let* ((branch (seq-find (lambda (c) (member c candidates))
                                  '("origin/main" "main" "origin/master" "master")))
                (base (car (sky-eye--lines root "git" "merge-base" "HEAD" branch))))
      (cons branch base))))

(defun sky-eye--guess-id (root base head)
  "Return the session id BASE..HEAD would get in ROOT, or nil when unknown.
Only git is resolved here; for jj the id is known after analysis."
  (unless (sky-eye--jj-p root)
    (let ((ids (mapcar (lambda (ref)
                         (car (sky-eye--lines root "git" "rev-parse" "--verify"
                                              (concat ref "^{commit}"))))
                       (list base head))))
      (when (cl-every #'identity ids)
        (concat (car ids) ".." (cadr ids))))))

;;;; Running analyze

(defun sky-eye--meta-file (root id)
  (expand-file-name "meta.eld" (sky-eye--session-dir root id)))

(defun sky-eye--write-meta (root id label)
  "Remember LABEL, a human description, for session ID."
  (make-directory (sky-eye--session-dir root id) t)
  (with-temp-file (sky-eye--meta-file root id)
    (prin1 (list :label label) (current-buffer))))

(defun sky-eye--read-meta (root id)
  (let ((file (sky-eye--meta-file root id)))
    (when (file-exists-p file)
      (with-temp-buffer (insert-file-contents file) (read (current-buffer))))))

(defun sky-eye--store-session (root json &optional label)
  "Write session JSON for ROOT, remembering LABEL; return its id."
  (let* ((session (with-temp-buffer
                    (insert json)
                    (goto-char (point-min))
                    (json-parse-buffer :object-type 'plist :array-type 'list
                                       :null-object nil :false-object nil)))
         (id (plist-get session :id)))
    (make-directory (sky-eye--session-dir root id) t)
    (with-temp-file (sky-eye--session-file root id)
      (insert json))
    (when label (sky-eye--write-meta root id label))
    id))

(defun sky-eye--progress-filter (_proc output)
  "Show `progress N/M' lines from the analyze stderr stream OUTPUT."
  (when (string-match "progress \\([0-9]+\\)/\\([0-9]+\\)" output)
    (message "sky-eye: analysing chapter %s of %s"
             (match-string 1 output) (match-string 2 output))))

(defun sky-eye--analyze (root base head full &optional label)
  "Run `sky-eye analyze' for BASE..HEAD in ROOT asynchronously, then show it.
FULL runs the whole pipeline; otherwise only the rules marks.  LABEL describes
the review in `sky-eye-open-session'."
  (let* ((out (generate-new-buffer " *sky-eye-out*"))
         (err (generate-new-buffer " *sky-eye-err*"))
         (default-directory root)
         (proc (make-process
                :name "sky-eye-analyze" :buffer out :stderr err :noquery t
                :command `(,sky-eye-program "analyze" "--base" ,base "--head" ,head
                           ,@(unless full '("--skip-analysis")))
                :sentinel
                (lambda (p _event)
                  (when (memq (process-status p) '(exit signal))
                    (unwind-protect
                        (if (zerop (process-exit-status p))
                            (let ((id (sky-eye--store-session
                                       root (with-current-buffer out (buffer-string)) label)))
                              (message "sky-eye: review ready")
                              (sky-eye-overview root id))
                          (message "sky-eye: analyze failed: %s"
                                   (string-trim (with-current-buffer err (buffer-string)))))
                      (kill-buffer out)
                      (kill-buffer err)))))))
    (set-process-filter (get-buffer-process err) #'sky-eye--progress-filter)
    (message "sky-eye: analysing %s..%s" base head)
    proc))

;;;###autoload
(defun sky-eye-review (&optional full)
  "Review a base..head diff: analyse it in the background, then show chapters.
With prefix argument FULL, run the whole LLM pipeline instead of the fast
rules-only analysis.  A review of the same range is reused unless you ask
to replace it."
  (interactive "P")
  (let* ((root (sky-eye--root))
         (candidates (sky-eye--ref-candidates root))
         (default (sky-eye--default-base root candidates))
         (base (completing-read
                (if default
                    (format "Base (default: merge base with %s, %s): "
                            (car default) (substring (cdr default) 0 7))
                  "Base: ")
                candidates nil nil nil nil (cdr default)))
         (head (completing-read "Head: " candidates nil nil nil nil
                                (if (sky-eye--jj-p root) "@" "HEAD")))
         (id (sky-eye--guess-id root base head)))
    (if (and id (file-exists-p (sky-eye--session-file root id))
             (not (y-or-n-p "A review of this range exists; replace it (viewed state is kept)? ")))
        (sky-eye-overview root id)
      (sky-eye--analyze root base head full))))

;;;###autoload
(defun sky-eye--ago (time)
  "A short relative age for TIME, such as \"3d ago\"."
  (let ((s (float-time (time-since time))))
    (cond ((< s 3600) (format "%dm ago" (max 1 (/ s 60))))
          ((< s 86400) (format "%dh ago" (/ s 3600)))
          ((< s (* 14 86400)) (format "%dd ago" (/ s 86400)))
          (t (format-time-string "%Y-%m-%d" time)))))

(defun sky-eye--ref-name (ref sha)
  "REF if it is a name; nil when it is just SHA or a full hash."
  (and ref (not (equal ref sha)) (not (string-match-p "\\`[0-9a-f]\\{40\\}\\'" ref)) ref))

(defun sky-eye--describe-session (root id)
  "A one-line human description of stored session ID: what it reviews."
  (let* ((meta (sky-eye--read-meta root id))
         (session (sky-eye--read-session root id))
         (head (plist-get session :head))
         (base-name (sky-eye--ref-name (plist-get session :baseRef) (plist-get session :base)))
         (head-name (sky-eye--ref-name (plist-get session :headRef) head))
         (subject (and (not (plist-get meta :label))
                       (car (sky-eye--lines root "git" "log" "-1" "--format=%s" head)))))
    (or (plist-get meta :label)
        (string-join
         (delq nil (list (if (or head-name base-name)
                             (format "%s → %s" (or head-name (substring head 0 7))
                                     (or base-name (substring (plist-get session :base) 0 7)))
                           (format "%s..%s" (substring (plist-get session :base) 0 7)
                                   (substring head 0 7)))
                         subject))
         "  "))))

(defun sky-eye--session-candidates (root)
  "Alist of (DISPLAY . ID) for the stored sessions of ROOT, newest first."
  (let* ((ids (sort (sky-eye--stored-ids root)
                    (lambda (a b)
                      (time-less-p
                       (file-attribute-modification-time
                        (file-attributes (sky-eye--session-file root b)))
                       (file-attribute-modification-time
                        (file-attributes (sky-eye--session-file root a)))))))
         (rows (mapcar
                (lambda (id)
                  (let ((session (sky-eye--read-session root id)))
                    (list id (sky-eye--describe-session root id)
                          (format "%d chapter%s, %s" (length (plist-get session :chapters))
                                  (if (= 1 (length (plist-get session :chapters))) "" "s")
                                  (sky-eye--ago (file-attribute-modification-time
                                                 (file-attributes (sky-eye--session-file root id))))))))
                ids))
         (seen (make-hash-table :test #'equal)))
    (dolist (r rows) (cl-incf (gethash (nth 1 r) seen 0)))
    (mapcar (lambda (r)
              (cons (format "%s  [%s%s]" (nth 1 r) (nth 2 r)
                            ;; identical descriptions: tell them apart by range
                            (if (> (gethash (nth 1 r) seen) 1)
                                (format ", %s" (let ((id (nth 0 r)))
                                                 (format "%s..%s" (substring id 0 7)
                                                         (substring (cadr (split-string id "\\.\\.")) 0 7))))
                              ""))
                    (car r)))
            rows)))

;;;###autoload
(defun sky-eye-open-session ()
  "Reopen a stored review, newest first; needs no analysis."
  (interactive)
  (let* ((root (sky-eye--root))
         (candidates (or (sky-eye--session-candidates root)
                         (user-error "No stored reviews")))
         (choice (completing-read
                  "Review: "
                  (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity)
                                   (cycle-sort-function . identity))
                      (complete-with-action action candidates string pred)))
                  nil t)))
    (sky-eye-overview root (cdr (assoc choice candidates)))))

;;;; Overview

(defvar-local sky-eye--root-dir nil)
(defvar-local sky-eye--session-id nil)

(defun sky-eye--changed-lines (chapter)
  "Return (ADDED . DELETED) line counts of CHAPTER."
  (let ((add 0) (del 0))
    (dolist (slice (plist-get chapter :files))
      (dolist (hunk (plist-get slice :hunks))
        (dolist (line (plist-get hunk :lines))
          (pcase (plist-get line :type)
            ("add" (cl-incf add))
            ("del" (cl-incf del))))))
    (cons add del)))

(defun sky-eye--strongest-mark (chapter)
  "Return CHAPTER's strongest attention mark name, or the empty string."
  (let ((names (mapcar (lambda (m) (plist-get m :mark))
                       (plist-get chapter :attention))))
    (or (seq-find (lambda (n) (member n names)) '("focus" "glance" "safe"))
        (car names) "")))

(defvar sky-eye-overview-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'sky-eye-overview-visit)
    (define-key map "v" #'sky-eye-overview-toggle-viewed)
    (define-key map "Q" #'sky-eye-quit)
    map))

(define-derived-mode sky-eye-overview-mode tabulated-list-mode "Sky-Eye"
  "Chapters of a sky-eye review, in review-reading order."
  (setq tabulated-list-format
        [("Chapter" 56 nil) ("Files" 6 nil :right-align t) ("+/-" 10 nil)
         ("Viewed" 7 nil) ("Mark" 7 nil)]
        tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'sky-eye--overview-refresh nil t))

(defun sky-eye--viewed-label (root id chapter)
  "Return the overview's Viewed cell for CHAPTER: yes, N/M or empty."
  (let ((done (length (seq-intersection (sky-eye--chapter-files chapter)
                                        (sky-eye--viewed-files root id chapter))))
        (total (length (sky-eye--chapter-files chapter))))
    (cond ((and (> total 0) (= done total)) "yes")
          ((> done 0) (format "%d/%d" done total))
          (t ""))))

(defun sky-eye--overview-refresh ()
  (let ((session (sky-eye--read-session sky-eye--root-dir sky-eye--session-id)))
    (setq tabulated-list-entries
          (mapcar
           (lambda (chapter)
             (let ((id (plist-get chapter :id))
                   (delta (sky-eye--changed-lines chapter)))
               (list id
                     (vector (or (plist-get chapter :title)
                                 (plist-get (car (plist-get chapter :files)) :file))
                             (number-to-string (length (plist-get chapter :files)))
                             (format "+%d -%d" (car delta) (cdr delta))
                             (sky-eye--viewed-label sky-eye--root-dir
                                                    sky-eye--session-id chapter)
                             (sky-eye--strongest-mark chapter)))))
           (plist-get session :chapters))
          header-line-format
          (format " %s  %d chapters"
                  (or (plist-get session :label) sky-eye--session-id)
                  (length tabulated-list-entries)))))

(defun sky-eye-overview (root id)
  "Show the overview buffer for session ID under ROOT."
  (with-current-buffer (get-buffer-create (format "*sky-eye: %s*" id))
    (sky-eye-overview-mode)
    (setq sky-eye--root-dir root sky-eye--session-id id)
    (sky-eye--overview-refresh)
    (tabulated-list-print)
    (if (and (window-live-p sky-eye--code-window)
             (eq (selected-window) sky-eye--code-window))
        (switch-to-buffer (current-buffer))
      (pop-to-buffer (current-buffer)))))

(defun sky-eye--chapter (session chapter-id)
  (seq-find (lambda (c) (equal (plist-get c :id) chapter-id))
            (plist-get session :chapters)))

(defun sky-eye--check-head (root session)
  "Signal a `user-error' unless SESSION's head is checked out in ROOT."
  (unless (sky-eye--jj-p root)
    (let ((current (car (sky-eye--lines root "git" "rev-parse" "HEAD"))))
      (unless (equal current (plist-get session :head))
        (user-error "Head %s is not checked out; check it out to review"
                    (substring (plist-get session :head) 0 7))))))

(defun sky-eye-overview-visit ()
  "Open the chapter at point."
  (interactive)
  (sky-eye--open-chapter sky-eye--root-dir sky-eye--session-id
                         (or (tabulated-list-get-id) (user-error "No chapter here"))))

(defun sky-eye-overview-toggle-viewed ()
  "Toggle the viewed state of the whole chapter at point."
  (interactive)
  (let ((chapter (sky-eye--chapter
                  (sky-eye--read-session sky-eye--root-dir sky-eye--session-id)
                  (or (tabulated-list-get-id) (user-error "No chapter here")))))
    (sky-eye--toggle-chapter-viewed sky-eye--root-dir sky-eye--session-id chapter)
    (revert-buffer)))

;;;; Opening a chapter

(defvar sky-eye--review-root nil
  "Bound by publishing to the root of the review being published.
Turning an annotation into a record must resolve it against this repository,
not the repository of the annotated file, or another project's annotations
would be taken for this review's.")

(defvar sky-eye--review-session nil
  "Bound by publishing to the id of the review being published.")

(defvar sky-eye--panel-key nil "The (FILE HUNK) last highlighted in the panel.")

(defvar sky-eye--current nil
  "Plist describing the open chapter: :root :session-id :chapter-id :hunks.
:hunks is a list of (FILE . LINE), in chapter order.")

(defun sky-eye--slice-generated-p (slice)
  "Non-nil when SLICE has no file at head (deleted, or binary: no hunks)."
  (or (equal (plist-get slice :status) "deleted")
      (null (plist-get slice :hunks))))

(defun sky-eye--slice-path (root session-id chapter-id n)
  (expand-file-name (format "%s-%d.slice" chapter-id n)
                    (sky-eye--session-dir root session-id)))

(defun sky-eye--write-slice (path slice)
  "Write the generated text of SLICE to PATH unless it is unchanged."
  (let ((text (sky-eye-view-render-slice slice)))
    (unless (and (file-exists-p path)
                 (equal text (with-temp-buffer (insert-file-contents path)
                                               (buffer-string))))
      (make-directory (file-name-directory path) t)
      (with-temp-file path (insert text))
      (when-let* ((buffer (find-buffer-visiting path)))
        (with-current-buffer buffer (revert-buffer t t t))))
    path))

(defun sky-eye--mark-rank (name)
  (or (seq-position '("focus" "glance" "safe") name) 3))

(defun sky-eye--marks-for (chapter file)
  "Return an alist of new-side line to strongest mark name for FILE."
  (let (marks)
    (dolist (m (plist-get chapter :attention))
      (when (and (equal (plist-get m :file) file) (equal (plist-get m :side) "new"))
        (let* ((line (plist-get m :line))
               (old (assq line marks)))
          (cond ((null old) (push (cons line (plist-get m :mark)) marks))
                ((< (sky-eye--mark-rank (plist-get m :mark))
                    (sky-eye--mark-rank (cdr old)))
                 (setcdr old (plist-get m :mark)))))))
    marks))

(defun sky-eye--drifted-p (root file)
  "Non-nil when FILE in ROOT differs from the checked-out head."
  (unless (sky-eye--jj-p root)
    (let ((default-directory root))
      (not (zerop (process-file "git" nil nil nil "diff" "--quiet" "HEAD" "--" file))))))

(defun sky-eye--close-chapter ()
  "Remove the chapter view from the buffers of the open chapter."
  (dolist (hunk (plist-get sky-eye--current :hunks))
    (when-let* ((buffer (find-buffer-visiting (car hunk))))
      (with-current-buffer buffer
        (when sky-eye-view-mode (sky-eye-view-mode -1))))))

(defun sky-eye--open-chapter (root session-id chapter-id)
  "Show CHAPTER-ID of SESSION-ID: its files at head, and the side panel."
  (let* ((session (sky-eye--read-session root session-id))
         (chapter (or (sky-eye--chapter session chapter-id)
                      (user-error "Chapter %s not in session" chapter-id)))
         (n 0) hunks first)
    (sky-eye--check-head root session)
    (sky-eye--close-chapter)
    (dolist (slice (plist-get chapter :files))
      (cl-incf n)
      (let* ((file (plist-get slice :file))
             (generated (sky-eye--slice-generated-p slice))
             (path (if generated
                       (sky-eye--write-slice
                        (sky-eye--slice-path root session-id chapter-id n) slice)
                     (expand-file-name file root)))
             (buffer (find-file-noselect path)))
        (setq first (or first path))
        (cond
         (generated
          (push (cons path 1) hunks)
          (sky-eye--setup-buffer buffer))
         (t
          (when (sky-eye--drifted-p root file)
            (lwarn 'sky-eye :warning "%s differs from head; hunks may not line up" file))
          (condition-case err
              (progn
                (sky-eye-view-enter buffer slice (sky-eye--marks-for chapter file))
                (sky-eye--setup-buffer buffer)
                (dolist (line (plist-get (buffer-local-value 'sky-eye-view--plan buffer)
                                         :hunks))
                  (push (cons path line) hunks)))
            (user-error (lwarn 'sky-eye :warning "%s: %s" file (error-message-string err))))))))
    (setq sky-eye--current (list :root root :session-id session-id
                                 :chapter-id chapter-id :hunks (nreverse hunks)))
    (when first
      (sky-eye--goto-entry (car (plist-get sky-eye--current :hunks))))
    (setq sky-eye--panel-key nil)
    (sky-eye--show-panel)
    (add-hook 'post-command-hook #'sky-eye--sync-panel)
    (sky-eye--sync-panel)))

(defun sky-eye--setup-buffer (buffer)
  (when sky-eye-annotation-setup-function
    (funcall sky-eye-annotation-setup-function buffer)))

(defun sky-eye--composing-p (buffer)
  "Return non-nil when BUFFER is an annotation compose buffer."
  (and (boundp 'annotate/-compose)
       (buffer-local-value 'annotate/-compose buffer)))

(defun sky-eye--code-window ()
  "Return the review's code window, leaving it the only non-side window.
Windows showing an annotation compose buffer are kept.
The first time, that is the selected window (or the first non-side one when
the panel is selected); afterwards the same window is reused, even when the
user has split the frame since, so the layout stays code | panel."
  (let ((win (cond
              ((window-live-p sky-eye--code-window) sky-eye--code-window)
              ((not (window-parameter (selected-window) 'window-side))
               (selected-window))
              (t (or (seq-find (lambda (w) (not (window-parameter w 'window-side)))
                               (window-list nil 'no-minibuf))
                     (get-largest-window))))))
    (dolist (w (window-list nil 'no-minibuf))
      (unless (or (eq w win) (window-parameter w 'window-side)
                  (sky-eye--composing-p (window-buffer w)))
        (delete-window w)))
    (setq sky-eye--code-window win)))

(defun sky-eye--goto-entry (entry)
  "Show ENTRY, a (FILE . LINE) pair, in the code window."
  (when entry
    (select-window (sky-eye--code-window))
    (switch-to-buffer (find-file-noselect (car entry)))
    (goto-char (point-min))
    (forward-line (1- (cdr entry)))))

;;;; Stepping

(defun sky-eye--require-current ()
  (or sky-eye--current (user-error "No chapter open; use `sky-eye-review'")))

(defun sky-eye--goto-hunk (delta)
  "Move DELTA hunks (1 or -1) through the chapter, across its files."
  (let* ((entries (plist-get (sky-eye--require-current) :hunks))
         (here (buffer-file-name))
         (line (line-number-at-pos))
         (idx (cl-loop for e in entries for i from 0
                       when (and (equal (car e) here) (<= (cdr e) line))
                       maximize i))
         (target (if (> delta 0)
                     (if idx (1+ idx) 0)
                   (cond ((null idx) (1- (length entries)))
                         ((< (cdr (nth idx entries)) line) idx)
                         (t (1- idx))))))
    (if (< -1 target (length entries))
        (sky-eye--goto-entry (nth target entries))
      (user-error (if (> delta 0) "Last hunk" "First hunk")))))

(defun sky-eye-next-hunk () "Go to the next hunk of the chapter." (interactive) (sky-eye--goto-hunk 1))
(defun sky-eye-previous-hunk () "Go to the previous hunk of the chapter." (interactive) (sky-eye--goto-hunk -1))

(defun sky-eye--step-chapter (delta)
  (let* ((cur (sky-eye--require-current))
         (root (plist-get cur :root))
         (id (plist-get cur :session-id))
         (ids (mapcar (lambda (c) (plist-get c :id))
                      (plist-get (sky-eye--read-session root id) :chapters)))
         (target (+ (seq-position ids (plist-get cur :chapter-id)) delta)))
    (if (< -1 target (length ids))
        (sky-eye--open-chapter root id (nth target ids))
      (user-error (if (> delta 0) "Last chapter" "First chapter")))))

(defun sky-eye-next-chapter () "Open the next chapter." (interactive) (sky-eye--step-chapter 1))
(defun sky-eye-previous-chapter () "Open the previous chapter." (interactive) (sky-eye--step-chapter -1))

(defun sky-eye--buffer-file ()
  "Return the repo-relative file the current buffer shows, if it is a slice's."
  (if (derived-mode-p 'sky-eye-slice-mode)
      (save-excursion
        (goto-char (point-min))
        (when (looking-at "# \\(.*\\) (\\(?:modified\\|added\\|deleted\\))$")
          (match-string-no-properties 1)))
    (when buffer-file-name
      (file-relative-name buffer-file-name
                          (plist-get sky-eye--current :root)))))

(defun sky-eye--current-chapter ()
  (let ((cur (sky-eye--require-current)))
    (sky-eye--chapter (sky-eye--read-session (plist-get cur :root)
                                             (plist-get cur :session-id))
                      (plist-get cur :chapter-id))))

(defun sky-eye--refresh-after-viewed ()
  (setq sky-eye--panel-key nil)
  (sky-eye--show-panel)
  (sky-eye--sync-panel))

(defun sky-eye-toggle-viewed ()
  "Toggle the viewed state of the file in this buffer, within the open chapter."
  (interactive)
  (let* ((cur (sky-eye--require-current))
         (chapter (sky-eye--current-chapter))
         (file (sky-eye--buffer-file)))
    (unless (member file (sky-eye--chapter-files chapter))
      (user-error "This file is not part of the open chapter"))
    (sky-eye--toggle-file-viewed (plist-get cur :root) (plist-get cur :session-id)
                                 chapter file)
    (message "%s %s" file
             (if (member file (sky-eye--viewed-files (plist-get cur :root)
                                                     (plist-get cur :session-id)
                                                     chapter))
                 "viewed" "not viewed"))
    (sky-eye--refresh-after-viewed)))

(defun sky-eye-toggle-chapter-viewed ()
  "Toggle the viewed state of every file in the open chapter."
  (interactive)
  (let ((cur (sky-eye--require-current)))
    (sky-eye--toggle-chapter-viewed (plist-get cur :root) (plist-get cur :session-id)
                                    (sky-eye--current-chapter))
    (sky-eye--refresh-after-viewed)))

(defun sky-eye-show-overview ()
  "Show the overview of the open chapter's session in the code window."
  (interactive)
  (let ((cur (sky-eye--require-current)))
    (select-window (sky-eye--code-window))
    (sky-eye-overview (plist-get cur :root) (plist-get cur :session-id))))

;;;; Side panel

(defvar sky-eye-panel-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map "q" #'sky-eye-quit)
    (define-key map "v" #'sky-eye-panel-toggle-file-viewed)
    (define-key map "V" #'sky-eye-toggle-chapter-viewed)
    map))

(define-derived-mode sky-eye-panel-mode special-mode "Sky-Eye-Chapter"
  "The narrative and file list of the open chapter."
  (visual-line-mode 1))

(defun sky-eye-panel-toggle-file-viewed ()
  "Toggle the viewed state of the file on this line of the panel."
  (interactive)
  (let* ((cur (sky-eye--require-current))
         (path (or (get-text-property (line-beginning-position) 'sky-eye-file)
                   (user-error "Not on a file line")))
         (chapter (sky-eye--current-chapter))
         (file (file-relative-name path (plist-get cur :root))))
    ;; a generated slice's path is not the file's: find the slice by its path
    (unless (member file (sky-eye--chapter-files chapter))
      (setq file (plist-get
                  (seq-find (lambda (s) (equal (sky-eye--slice-path
                                                (plist-get cur :root) (plist-get cur :session-id)
                                                (plist-get cur :chapter-id)
                                                (1+ (seq-position (plist-get chapter :files) s)))
                                               path))
                            (plist-get chapter :files))
                  :file)))
    (sky-eye--toggle-file-viewed (plist-get cur :root) (plist-get cur :session-id)
                                 chapter file)
    (let ((line (line-number-at-pos)))
      (sky-eye--refresh-after-viewed)
      (with-current-buffer "*sky-eye chapter*"
        (goto-char (point-min)) (forward-line (1- line))))))

(defun sky-eye--insert-button (label entry)
  (insert-text-button label 'follow-link t
                      'action (lambda (_) (sky-eye--goto-entry entry))))

(defun sky-eye--show-panel ()
  "Render and show the side panel for the open chapter."
  (let* ((cur (sky-eye--require-current))
         (root (plist-get cur :root))
         (sid (plist-get cur :session-id))
         (session (sky-eye--read-session root sid))
         (ids (mapcar (lambda (c) (plist-get c :id)) (plist-get session :chapters)))
         (chapter (sky-eye--chapter session (plist-get cur :chapter-id)))
         (viewed (sky-eye--viewed-files root sid chapter))
         (narrative (plist-get chapter :narrative))
         (buffer (get-buffer-create "*sky-eye chapter*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (sky-eye-panel-mode)
        (insert (format "Chapter %d/%d%s\n%s\n\n"
                        (1+ (seq-position ids (plist-get chapter :id))) (length ids)
                        (if (sky-eye--chapter-viewed-p root sid chapter)
                            "  [viewed]" "")
                        (propertize (or (plist-get chapter :title) "(untitled)")
                                    'face 'bold)))
        (insert (if (member narrative '(nil "" "unanalyzed"))
                    "(no narrative)" narrative)
                "\n\nFiles\n")
        (let ((n 0))
          (dolist (slice (plist-get chapter :files))
            (cl-incf n)
            (let* ((file (plist-get slice :file))
                   (generated (sky-eye--slice-generated-p slice))
                   (path (if generated
                             (sky-eye--slice-path root sid (plist-get chapter :id) n)
                           (expand-file-name file root)))
                   (entries (seq-filter (lambda (e) (equal (car e) path))
                                        (plist-get cur :hunks)))
                   (start (point)))
              (insert (format "  [%s] %s " (if (member file viewed) "x" " ")
                              (pcase (plist-get slice :status)
                                ("added" "A") ("deleted" "D") (_ "M"))))
              (sky-eye--insert-button file (car entries))
              (insert (if generated "  (generated)" "") "\n")
              (put-text-property start (point) 'sky-eye-file path)
              (dolist (e entries)
                (setq start (point))
                (insert "      ")
                (sky-eye--insert-button (format "line %d" (cdr e)) e)
                (insert "\n")
                (put-text-property start (point) 'sky-eye-hunk e)))))
        (goto-char (point-min))))
    (display-buffer-in-side-window
     buffer '((side . right) (slot . 0) (window-width . 42)))))

(defun sky-eye--highlight-panel (path hunk)
  "Highlight the lines of PATH and HUNK in the panel, and scroll to them."
  (when-let* ((buffer (get-buffer "*sky-eye chapter*")))
    (with-current-buffer buffer
      (remove-overlays (point-min) (point-max) 'sky-eye-panel t)
      (let (target)
        (save-excursion
          (goto-char (point-min))
          (while (not (eobp))
            (let ((end (line-beginning-position 2)))
              (cond
               ((equal (get-text-property (point) 'sky-eye-file) path)
                (let ((ov (make-overlay (point) end)))
                  (overlay-put ov 'sky-eye-panel t)
                  (overlay-put ov 'face '(:inherit highlight :weight bold :extend t)))
                (setq target (or target (point))))
               ((and hunk (equal (get-text-property (point) 'sky-eye-hunk) hunk))
                (let ((ov (make-overlay (point) end)))
                  (overlay-put ov 'sky-eye-panel t)
                  (overlay-put ov 'face '(:inherit secondary-selection :extend t))
                  (setq target (point))))))
            (forward-line 1)))
        (when-let* ((win (get-buffer-window buffer)))
          (when target (set-window-point win target)))))))

(defun sky-eye--sync-panel ()
  "Highlight in the panel the file and hunk the current buffer shows."
  (when (and sky-eye--current buffer-file-name (not (minibufferp)))
    (let* ((path buffer-file-name)
           (entries (seq-filter (lambda (e) (equal (car e) path))
                                (plist-get sky-eye--current :hunks))))
      (when entries
        (let* ((line (line-number-at-pos))
               (hunk (or (car (last (seq-filter (lambda (e) (<= (cdr e) line)) entries)))
                         (car entries)))
               (key (list path hunk)))
          (unless (equal key sky-eye--panel-key)
            (setq sky-eye--panel-key key)
            (sky-eye--highlight-panel path hunk)))))))

(defun sky-eye-show-panel ()
  "Reopen the side panel of the open chapter if it was closed."
  (interactive)
  (sky-eye--require-current)
  (setq sky-eye--panel-key nil)
  (sky-eye--show-panel)
  (sky-eye--sync-panel))

(defun sky-eye-quit ()
  "Close the review: drop the chapter views, the side panel and the overview.
Stored reviews and viewed state are kept; `sky-eye-open-session' reopens one."
  (interactive)
  (remove-hook 'post-command-hook #'sky-eye--sync-panel)
  (sky-eye--close-chapter)
  (dolist (hunk (plist-get sky-eye--current :hunks))
    (when-let* ((buffer (find-buffer-visiting (car hunk))))
      (when (and (string-suffix-p ".slice" (car hunk)) (not (buffer-modified-p buffer)))
        (kill-buffer buffer))))
  (when-let* ((panel (get-buffer "*sky-eye chapter*")))
    (when-let* ((win (get-buffer-window panel)))
      (delete-window win))
    (kill-buffer panel))
  (dolist (buffer (buffer-list))
    (when (with-current-buffer buffer (derived-mode-p 'sky-eye-overview-mode))
      (kill-buffer buffer)))
  (setq sky-eye--current nil sky-eye--panel-key nil sky-eye--code-window nil)
  (message "sky-eye: review closed"))

;;;; Annotating

(define-derived-mode sky-eye-slice-mode special-mode "Sky-Eye-Slice"
  "A generated file for a slice that has no file at head."
  (setq font-lock-defaults
        '((("^# .*$" 0 'font-lock-comment-face)
           ("^@@.*$" 0 'diff-hunk-header)
           ("^\\( *[0-9]+ |\\) \\(-.*\\)$" (1 'shadow) (2 'diff-removed)))))
  (sky-eye--setup-buffer (current-buffer)))

;;;###autoload
(add-to-list 'auto-mode-alist
             '("/\\.sky-eye/emacs/.*\\.slice\\'" . sky-eye-slice-mode))

(defun sky-eye--slice-target (beg end)
  "Target for the deleted lines between BEG and END of a generated file."
  (let (file first last done)
    (save-excursion
      (goto-char (point-min))
      (when (looking-at "# \\(.*\\) (\\(?:modified\\|added\\|deleted\\))$")
        (setq file (match-string-no-properties 1)))
      (goto-char beg)
      (beginning-of-line)
      (while (and (not done) (<= (point) end))
        (when (looking-at "^ *\\([0-9]+\\) | -")
          (let ((n (string-to-number (match-string 1))))
            (setq first (or first n) last n)))
        (setq done (not (zerop (forward-line 1))))))
    (unless (and file first)
      (user-error "No deleted line in region"))
    (list :file file :side 'old :line first :end-line last)))

(defun sky-eye--file-target (root beg end)
  "Target for lines BEG..END of a real file; the end is clamped to the hunk."
  (unless (file-in-directory-p buffer-file-name root)
    (user-error "%s is outside the repository under review" buffer-file-name))
  (let* ((line (line-number-at-pos beg))
         (end-line (line-number-at-pos
                    (if (and (> end beg) (eq (char-before end) ?\n)) (1- end) end)))
         (range (seq-find (lambda (r) (<= (car r) line (cdr r)))
                          (plist-get sky-eye-view--plan :ranges))))
    (list :file (file-relative-name buffer-file-name root) :side 'new :line line
          :end-line (if range (min end-line (cdr range)) end-line))))

(defun sky-eye--region-target (beg end)
  "Return the location part of the target for BEG..END in the current buffer."
  (if (derived-mode-p 'sky-eye-slice-mode)
      (sky-eye--slice-target beg end)
    (sky-eye--file-target (or sky-eye--review-root
                              (plist-get sky-eye--current :root)
                              (sky-eye--root))
                          beg end)))

(defun sky-eye--ghosts-at (pos)
  "Return the deleted lines shown just before the line at POS."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position)))
      (seq-some (lambda (ov) (overlay-get ov 'sky-eye-ghosts))
                (overlays-in bol bol)))))

(defun sky-eye-annotate (&optional pick-deleted)
  "Comment on the region, or the line at point, through the backend.
With prefix argument PICK-DELETED, comment on one of the deleted lines shown
just above this line; the comment is anchored to this line with `old' side."
  (interactive "P")
  (unless sky-eye-annotate-function
    (user-error "`sky-eye-annotate-function' is not set"))
  (let* ((cur (sky-eye--require-current))
         (beg (if (use-region-p) (region-beginning) (line-beginning-position)))
         (end (if (use-region-p) (region-end) (line-end-position)))
         (location (sky-eye--region-target beg end)))
    (when pick-deleted
      (let* ((ghosts (or (sky-eye--ghosts-at beg)
                         (user-error "No deleted lines above this line")))
             (choice (completing-read
                      "Deleted line: "
                      (mapcar (lambda (d) (format "%d: %s" (car d) (cdr d))) ghosts)
                      nil t))
             (old (string-to-number choice)))
        (setq location (plist-put (plist-put (plist-put location :side 'old)
                                             :line old)
                                  :end-line old))))
    ;; deactivate even when the backend signals (overlap, cancelled prompt)
    (unwind-protect
        (funcall sky-eye-annotate-function (current-buffer) beg end
                 (append (list :session (plist-get cur :session-id)
                               :chapter (plist-get cur :chapter-id))
                         location))
      (deactivate-mark))))

(defun sky-eye-list-annotations ()
  "Open the annotation backend's own browser."
  (interactive)
  (if sky-eye-annotation-list-function
      (funcall sky-eye-annotation-list-function)
    (user-error "`sky-eye-annotation-list-function' is not set")))

(defun sky-eye--chapter-owning (session file line)
  "Return the id of the chapter of SESSION that shows FILE at LINE, or nil."
  (plist-get
   (seq-find
    (lambda (chapter)
      (seq-some (lambda (slice)
                  (and (equal (plist-get slice :file) file)
                       (seq-some (lambda (r) (<= (car r) line (cdr r)))
                                 (plist-get (sky-eye-view-plan slice) :ranges))))
                (plist-get chapter :files)))
    (plist-get session :chapters))
   :id))

(defun sky-eye-target-for-region (buffer beg end)
  "Return the target plist for the region BEG..END of BUFFER.
For a backend's `sky-eye-annotations-function' to locate an existing
annotation.  The session is the open chapter's, else the newest stored one."
  (with-current-buffer buffer
    (let* ((root (or sky-eye--review-root (plist-get sky-eye--current :root)
                     (sky-eye--root)))
           (sid (or sky-eye--review-session (plist-get sky-eye--current :session-id)
                    (car (sort (sky-eye--stored-ids root)
                               (lambda (a b)
                                 (time-less-p
                                  (file-attribute-modification-time
                                   (file-attributes (sky-eye--session-file root b)))
                                  (file-attribute-modification-time
                                   (file-attributes (sky-eye--session-file root a)))))))))
           (location (sky-eye--region-target beg end))
           (chapter (if (derived-mode-p 'sky-eye-slice-mode)
                        (car (split-string (file-name-base buffer-file-name) "-"))
                      (and sid (sky-eye--chapter-owning
                                (sky-eye--read-session root sid)
                                (plist-get location :file)
                                (plist-get location :line))))))
      (append (list :session sid :chapter chapter) location))))

(autoload 'sky-eye-publish "sky-eye-forge" nil t)
(autoload 'sky-eye-submit "sky-eye-forge" nil t)
(autoload 'sky-eye-review-pullreq "sky-eye-forge" nil t)

(provide 'sky-eye)
;;; sky-eye.el ends here
