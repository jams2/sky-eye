;;; sky-eye-forge.el --- Publish sky-eye comments to GitLab and GitHub  -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; Publishes the comments of a review (docs/emacs.md §8) as draft review
;; comments on a merge/pull request, then submits the review with a summary
;; and an action.  Talks to the forges through the `glab' and `gh' CLIs, which
;; carry the credentials.  Everything that builds a request is a pure
;; function; only `sky-eye-forge--run' touches a process.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'sky-eye)

(defcustom sky-eye-forge-remote "origin"
  "The git remote that points at the merge/pull request's project."
  :group 'sky-eye :type 'string)

(defcustom sky-eye-forge-host-alist nil
  "Map a remote's host, or ssh alias, to its forge and API host.
Each element is (REMOTE-HOST FORGE . API-HOST), FORGE being `gitlab' or
`github'.  Hosts not listed here are GitHub when they are github.com and
GitLab otherwise, on the host the remote names."
  :group 'sky-eye
  :type '(alist :key-type string :value-type (cons symbol string)))

(defcustom sky-eye-forge-target nil
  "Per-project override of the forge, as a plist (:forge :host :project).
Meant for a project's .dir-locals.el; omitted keys fall through to
`sky-eye-forge-host-alist' and the remote."
  :group 'sky-eye :type 'plist :safe #'listp)

(defcustom sky-eye-publish-include-replies nil
  "When non-nil, append a comment's replies to its draft as a quoted thread."
  :group 'sky-eye :type 'boolean)

;;;; Which forge, host and project (pure)

(defun sky-eye-forge--parse-remote (url)
  "Return (HOST . PROJECT-PATH) for the remote URL, or nil.
Handles scp-style git@host:path.git, ssh:// and https:// forms."
  (cond
   ((string-match "\\`[a-z][a-z0-9+.-]*://\\(?:[^@/]+@\\)?\\([^/:]+\\)\\(?::[0-9]+\\)?/\\(.+?\\)\\(?:\\.git\\)?/?\\'" url)
    (cons (match-string 1 url) (match-string 2 url)))
   ((string-match "\\`\\(?:[^@/]+@\\)?\\([^/:]+\\):\\(.+?\\)\\(?:\\.git\\)?/?\\'" url)
    (cons (match-string 1 url) (match-string 2 url)))))

(defun sky-eye-forge-resolve (remote-url &optional override)
  "Return the target plist (:forge :host :project) for REMOTE-URL.
OVERRIDE is a plist in the shape of `sky-eye-forge-target'; its keys win,
then `sky-eye-forge-host-alist', then the remote itself."
  (let* ((parsed (sky-eye-forge--parse-remote (or remote-url "")))
         (alias (car parsed))
         (mapped (cdr (assoc alias sky-eye-forge-host-alist)))
         (forge (or (plist-get override :forge)
                    (car mapped)
                    (and alias (if (equal alias "github.com") 'github 'gitlab))))
         (host (or (plist-get override :host) (cdr mapped) alias))
         (project (or (plist-get override :project) (cdr parsed))))
    (unless (and forge host project)
      (user-error "Cannot work out the forge from remote %S; set `sky-eye-forge-target'"
                  remote-url))
    (list :forge forge :host host :project project)))

;;;; Locating a comment in the session's diff (pure)

(defun sky-eye-forge--line-info (session file side line)
  "Find FILE's diff line SIDE (`old' or `new') number LINE in SESSION.
Return a plist: :type (\"add\", \"del\" or \"ctx\"), :old and :new, the line
numbers (nil where a side has none), and :code-old / :code-new, GitLab's
running positions for that line.  Nil when the line is in no hunk."
  (catch 'found
    (dolist (chapter (plist-get session :chapters))
      (dolist (slice (plist-get chapter :files))
        (when (equal (plist-get slice :file) file)
          (dolist (hunk (plist-get slice :hunks))
            (let ((old-pos (plist-get hunk :oldStart))
                  (new-pos (plist-get hunk :newStart)))
              (dolist (l (plist-get hunk :lines))
                (let ((type (plist-get l :type)))
                  (when (equal (if (eq side 'old) (plist-get l :oldLine) (plist-get l :newLine))
                               line)
                    (throw 'found
                           (list :type type :old (plist-get l :oldLine)
                                 :new (plist-get l :newLine)
                                 :code-old old-pos :code-new new-pos)))
                  (unless (equal type "add") (cl-incf old-pos))
                  (unless (equal type "del") (cl-incf new-pos)))))))))
    nil))

(defun sky-eye-forge--record-info (session record)
  "Return (START . END) line infos for RECORD's lines, or nil when unplaceable."
  (let* ((file (plist-get record :file))
         (side (plist-get record :side))
         (line (plist-get record :line))
         (end (or (plist-get record :end-line) line))
         (start-info (sky-eye-forge--line-info session file side line))
         (end-info (if (equal end line) start-info
                     (sky-eye-forge--line-info session file side end))))
    (and start-info end-info (cons start-info end-info))))

(defun sky-eye-forge--body (record)
  "The text to post for RECORD, with its replies when configured."
  (let ((text (plist-get record :text)))
    (if (and sky-eye-publish-include-replies (plist-get record :replies))
        (concat text "\n\n"
                (mapconcat (lambda (r)
                             (concat "> **" (car r) "**: "
                                     (replace-regexp-in-string "\n" "\n> " (cdr r))))
                           (plist-get record :replies) "\n\n"))
      text)))

(defun sky-eye-forge--unplaced-body (record)
  "Text for a RECORD whose lines are in no hunk of the session's diff."
  (format "`%s:%s`\n\n%s" (plist-get record :file) (plist-get record :line)
          (sky-eye-forge--body record)))

;;;; Request bodies (pure)

(defun sky-eye-forge--gl-lines (info)
  "GitLab position keys for the diff line INFO."
  (pcase (plist-get info :type)
    ("add" (list :new_line (plist-get info :new)))
    ("del" (list :old_line (plist-get info :old)))
    (_ (list :old_line (plist-get info :old) :new_line (plist-get info :new)))))

(defun sky-eye-forge--compact (plist)
  "PLIST without its nil values: `json-serialize' would write them as {}."
  (cl-loop for (k v) on plist by #'cddr when v append (list k v)))

(defun sky-eye-forge--gl-range-end (path info)
  "A `line_range' end for the diff line INFO of PATH."
  (let ((type (plist-get info :type)))
    (sky-eye-forge--compact
     (list :type (unless (equal type "ctx") (if (equal type "add") "new" "old"))
           :old_line (plist-get info :old) :new_line (plist-get info :new)
           :line_code (format "%s_%s_%s" (secure-hash 'sha1 path)
                              (plist-get info :code-old) (plist-get info :code-new))))))

(defun sky-eye-forge-gitlab-draft (session record refs)
  "The draft-note request body for RECORD, positioned from SESSION's hunks.
REFS is a plist (:base :start :head) of the merge request's latest version.
A record outside every hunk becomes a position-less draft naming file:line."
  (let ((pair (sky-eye-forge--record-info session record))
        (path (plist-get record :file)))
    (if (null pair)
        (list :note (sky-eye-forge--unplaced-body record))
      (let ((start (car pair)) (end (cdr pair)))
        (list :note (sky-eye-forge--body record)
              :position
              (append
               (list :position_type "text"
                     :base_sha (plist-get refs :base)
                     :start_sha (plist-get refs :start)
                     :head_sha (plist-get refs :head)
                     :old_path path :new_path path)
               (sky-eye-forge--gl-lines (if (eq start end) start end))
               (unless (eq start end)
                 (list :line_range
                       (list :start (sky-eye-forge--gl-range-end path start)
                             :end (sky-eye-forge--gl-range-end path end))))))))))

(defun sky-eye-forge-github-review (session records head-sha)
  "The request body for a pending GitHub review of RECORDS.
Return (BODY . UNPLACED): BODY is the JSON plist with no `event' (so the
review stays pending); UNPLACED lists the texts of records outside every hunk,
for the summary."
  (let (comments unplaced)
    (dolist (r records)
      (if-let* ((pair (sky-eye-forge--record-info session r)))
          (let* ((side (if (eq (plist-get r :side) 'old) "LEFT" "RIGHT"))
                 (first (if (eq (plist-get r :side) 'old) :old :new))
                 (start (plist-get (car pair) first))
                 (end (plist-get (cdr pair) first)))
            (push (append (list :path (plist-get r :file)
                                :body (sky-eye-forge--body r)
                                :line end :side side)
                          (unless (equal start end)
                            (list :start_line start :start_side side)))
                  comments))
        (push (sky-eye-forge--unplaced-body r) unplaced)))
    (cons (list :commit_id head-sha :comments (vconcat (nreverse comments)))
          (nreverse unplaced))))

;;;; Does the review match the merge/pull request? (pure)

(defun sky-eye-forge-range-problem (session head-sha base-sha)
  "Return a message when SESSION's range is not HEAD-SHA with base BASE-SHA.
Comment lines are only guaranteed to be in the forge's diff when the ranges
agree, so a mismatch refuses to publish.  Nil when they match."
  (cond
   ((not (equal (plist-get session :head) head-sha))
    (format "Review head %s is not the head of the merge/pull request (%s)"
            (substring (plist-get session :head) 0 7) (substring head-sha 0 7)))
   ((not (equal (plist-get session :base) base-sha))
    (format "Review base %s is not the merge base %s that the merge/pull request is diffed from (not the target branch's tip, which may be ahead of it)"
            (substring (plist-get session :base) 0 7) (substring base-sha 0 7)))))

;;;; Running the CLIs

(defun sky-eye-forge--json (string)
  "Parse STRING as JSON into plists and lists; nil when it is empty."
  (unless (string-blank-p string)
    (json-parse-string string :object-type 'plist :array-type 'list
                       :null-object nil :false-object nil)))

(defun sky-eye-forge--run (root program args &optional stdin timeout)
  "Run PROGRAM ARGS in ROOT, feeding STDIN; return its stdout.
`glab' can print its whole response and then not exit (it needs the working
directory to be a GitLab repo, so ROOT must be one), and ignores SIGTERM; a
process still alive at TIMEOUT seconds is killed with SIGKILL, and what it
printed is used when that parses as JSON.  Signals an error carrying stderr
otherwise."
  (let* ((default-directory root)
         (out (generate-new-buffer " *sky-eye-forge-out*"))
         (err (generate-new-buffer " *sky-eye-forge-err*"))
         (proc (make-process :name "sky-eye-forge" :buffer out :stderr err
                             :command (cons program args) :connection-type 'pipe
                             :noquery t :coding 'utf-8 :sentinel #'ignore))
         (deadline (+ (float-time) (or timeout 30)))
         hung)
    (unwind-protect
        (progn
          (when stdin
            (process-send-string proc stdin)
            (process-send-eof proc))
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output nil 0.05))
          (when (process-live-p proc)
            (setq hung t)
            (signal-process (process-id proc) 9)
            (sleep-for 0.1))
          (accept-process-output nil 0.05)
          (let ((stdout (with-current-buffer out (buffer-string)))
                (stderr (string-trim (with-current-buffer err (buffer-string)))))
            (cond
             (hung (if (ignore-errors (sky-eye-forge--json stdout))
                       stdout
                     (error "%s timed out after %ds" program (or timeout 30))))
             ((zerop (process-exit-status proc)) stdout)
             (t (error "%s failed: %s" program
                       (string-join (seq-remove #'string-empty-p
                                                (list stderr (string-trim stdout)))
                                    " | "))))))
      (kill-buffer out)
      (kill-buffer err))))

(defun sky-eye-forge--call (root target method endpoint &optional body)
  "Call the forge API of TARGET: METHOD ENDPOINT with BODY, a plist.
Return the parsed JSON response, or nil when it has no body."
  (let* ((glab (eq (plist-get target :forge) 'gitlab))
         (args (append (list "api" "--hostname" (plist-get target :host)
                             "-X" method)
                       (when body (list "-H" "Content-Type: application/json"
                                        "--input" "-"))
                       (list endpoint))))
    (sky-eye-forge--json
     (sky-eye-forge--run root (if glab "glab" "gh") args
                         (when body (decode-coding-string (json-serialize body) 'utf-8))))))

(defun sky-eye-forge--project (target)
  (url-hexify-string (plist-get target :project)))

;;;; Finding the merge/pull request

(defun sky-eye-forge--remote-url (root)
  (car (sky-eye--lines root "git" "remote" "get-url" sky-eye-forge-remote)))

(defun sky-eye-forge--override (root)
  "The value of `sky-eye-forge-target' as ROOT's .dir-locals.el sets it."
  (let ((default-directory root))
    (with-temp-buffer
      (hack-dir-local-variables-non-file-buffer)
      sky-eye-forge-target)))

(defun sky-eye-forge--find-request (root target head)
  "Return the merge/pull request of TARGET that contains commit HEAD.
Signals when there is none; asks when there are several."
  (let* ((glab (eq (plist-get target :forge) 'gitlab))
         (found (sky-eye-forge--call
                 root target "GET"
                 (if glab
                     (format "projects/%s/repository/commits/%s/merge_requests"
                             (sky-eye-forge--project target) head)
                   (format "repos/%s/commits/%s/pulls" (plist-get target :project) head))))
         (open (seq-filter (lambda (r) (member (plist-get r :state) '("opened" "open")))
                           found))
         (candidates (or open found))
         ;; a request whose own head is HEAD beats ones that merely contain it
         ;; (a stacked request's branch contains its parent's head)
         (exact (seq-filter (lambda (r) (equal (or (plist-get r :sha)
                                                   (plist-get (plist-get r :head) :sha))
                                               head))
                            candidates))
         (candidates (if (= (length exact) 1) exact candidates)))
    (cond
     ((null candidates)
      (user-error "No merge/pull request on %s/%s contains %s"
                  (plist-get target :host) (plist-get target :project)
                  (substring head 0 7)))
     ((null (cdr candidates)) (car candidates))
     (t (let* ((label (lambda (r) (format "%s %s" (or (plist-get r :iid) (plist-get r :number))
                                          (plist-get r :title))))
               (choice (completing-read "Merge/pull request: "
                                        (mapcar label candidates) nil t)))
          (seq-find (lambda (r) (equal (funcall label r) choice)) candidates))))))

(defun sky-eye-forge--request-refs (root target request)
  "Return (NUMBER HEAD-SHA BASE-SHA START-SHA) for REQUEST of TARGET.
BASE-SHA is the merge base the forge diffs against."
  (if (eq (plist-get target :forge) 'gitlab)
      (let* ((iid (plist-get request :iid))
             (v (car (sky-eye-forge--call
                      root target "GET"
                      (format "projects/%s/merge_requests/%s/versions"
                              (sky-eye-forge--project target) iid)))))
        (list iid (plist-get v :head_commit_sha) (plist-get v :base_commit_sha)
              (plist-get v :start_commit_sha)))
    (let* ((n (plist-get request :number))
           (head (plist-get (plist-get request :head) :sha))
           (base (plist-get (plist-get request :base) :sha))
           (cmp (sky-eye-forge--call
                 root target "GET"
                 (format "repos/%s/compare/%s...%s" (plist-get target :project) base head))))
      (list n head (plist-get (plist-get cmp :merge_base_commit) :sha) base))))

;;;; Starting a review from a merge/pull request

(defun sky-eye-forge--open-range (root base head full &optional label)
  "Show the review of BASE..HEAD (full shas) in ROOT, analysing it if needed.
An existing review is reopened; FULL forces a fresh, full analysis.  LABEL
describes it in `sky-eye-open-session'."
  (let ((id (concat base ".." head)))
    (if (and (file-exists-p (sky-eye--session-file root id)) (not full))
        (progn (when label (sky-eye--write-meta root id label))
               (sky-eye-overview root id))
      (sky-eye--analyze root base head full label))))

;;;###autoload
(defun sky-eye-review-pullreq (&optional full)
  "Review the merge/pull request that contains the checked-out commit.
The range is the forge's own, its merge base to its head, so comments
published later line up with the forge's diff.  With prefix argument FULL,
run the whole LLM pipeline."
  (interactive "P")
  (let* ((root (sky-eye--root))
         (url (or (sky-eye-forge--remote-url root)
                  (user-error "No git remote %S" sky-eye-forge-remote)))
         (target (sky-eye-forge-resolve url (sky-eye-forge--override root)))
         (checked-out (car (sky-eye--lines root "git" "rev-parse" "HEAD")))
         (request (sky-eye-forge--find-request root target checked-out))
         (refs (sky-eye-forge--request-refs root target request)))
    (unless (equal checked-out (nth 1 refs))
      (user-error "The merge/pull request's head is %s but %s is checked out; fetch and check out its head"
                  (substring (nth 1 refs) 0 7) (substring checked-out 0 7)))
    (sky-eye-forge--open-range
     root (nth 2 refs) (nth 1 refs) full
     (format "%s%s %s" (if (eq (plist-get target :forge) 'gitlab) "!" "#")
             (nth 0 refs) (or (plist-get request :title) "")))))

;;;; The ledger of what has been published

;; <session dir>/published.eld holds one plist for the request published to:
;; (:target (...) :number N :records ((ID . REMOTE-ID)...) :review ID
;;  :extra (TEXT...) :submitted BOOL).  A different request starts a new ledger
;; only after the old one is removed by hand.

(defun sky-eye-forge--ledger-file (root sid)
  (expand-file-name "published.eld" (sky-eye--session-dir root sid)))

(defun sky-eye-forge--read-ledger (root sid)
  (let ((file (sky-eye-forge--ledger-file root sid)))
    (when (file-exists-p file)
      (with-temp-buffer (insert-file-contents file) (read (current-buffer))))))

(defun sky-eye-forge--write-ledger (root sid ledger)
  (make-directory (sky-eye--session-dir root sid) t)
  (with-temp-file (sky-eye-forge--ledger-file root sid)
    (prin1 ledger (current-buffer))))

(defun sky-eye-forge--published-ids (root)
  "Hash table of the annotation ids published from any review in ROOT.
Annotations belong to files, not to a review, so a comment made during one
review is still open when the next review of the same files is published."
  (let ((seen (make-hash-table :test #'equal)))
    (dolist (sid (sky-eye--stored-ids root))
      (dolist (rec (plist-get (sky-eye-forge--read-ledger root sid) :records))
        (puthash (car rec) t seen)))
    seen))

(defun sky-eye-forge--same-request-p (ledger target number)
  (and (equal (plist-get ledger :number) number)
       (equal (plist-get (plist-get ledger :target) :host) (plist-get target :host))
       (equal (plist-get (plist-get ledger :target) :project) (plist-get target :project))))

;;;; Publishing

(defun sky-eye-forge--context ()
  "Return (ROOT SESSION-ID) of the open review."
  (let ((root (or (plist-get sky-eye--current :root) sky-eye--root-dir))
        (sid (or (plist-get sky-eye--current :session-id) sky-eye--session-id)))
    (unless (and root sid) (user-error "No review open; use `sky-eye-review'"))
    (list root sid)))

(defun sky-eye-forge--open-records (root sid)
  "Records of the backend's open comments that belong to review SID in ROOT.
The backend may hold annotations from every project, so the records are built
against ROOT, and any whose file is not in that repository is dropped; the
number dropped is returned as the cdr."
  (unless sky-eye-annotations-function
    (user-error "`sky-eye-annotations-function' is not set"))
  (let* ((sky-eye--review-root root)
         (sky-eye--review-session sid)
         (all (seq-filter (lambda (r) (and (eq (plist-get r :state) 'open)
                                           (plist-get r :file) (plist-get r :line)))
                          (funcall sky-eye-annotations-function nil)))
         (ours (seq-filter
                (lambda (r)
                  (let ((file (plist-get r :file)))
                    (and (not (file-name-absolute-p file))
                         (not (string-prefix-p ".." file))
                         (file-exists-p (expand-file-name file root)))))
                all)))
    (cons ours (- (length all) (length ours)))))

(defun sky-eye-forge--locate (root session)
  "Resolve the forge and find the merge/pull request of SESSION in ROOT.
Return (TARGET NUMBER REQUEST REFS), REFS being (NUMBER HEAD BASE START).
Signals when the review does not match the request."
  (let* ((url (or (sky-eye-forge--remote-url root)
                  (user-error "No git remote %S" sky-eye-forge-remote)))
         (target (sky-eye-forge-resolve url (sky-eye-forge--override root)))
         (_ (message "sky-eye: looking for the %s %s request..."
                     (plist-get target :host) (plist-get target :project)))
         (request (sky-eye-forge--find-request root target (plist-get session :head)))
         (refs (sky-eye-forge--request-refs root target request)))
    (when-let* ((problem (sky-eye-forge-range-problem session (nth 1 refs) (nth 2 refs))))
      (if (and (equal (plist-get session :head) (nth 1 refs))
               (y-or-n-p (format "%s.  Open the review with the right base now? " problem)))
          (progn (sky-eye-forge--open-range root (nth 2 refs) (nth 1 refs) nil)
                 (user-error "Opened the review of the merge request; run publish again from it"))
        (user-error "%s" problem)))
    (list target (nth 0 refs) request refs)))

(defun sky-eye-forge--me (root target)
  "The login name of the authenticated user on TARGET's host."
  (let ((u (sky-eye-forge--call root target "GET" "user")))
    (or (plist-get u :username) (plist-get u :login)
        (error "Not logged in to %s" (plist-get target :host)))))

(defvar sky-eye-publish--root)
(defvar sky-eye-publish--sid)
(defvar sky-eye-publish--overrides)

;;;###autoload
(defun sky-eye-publish ()
  "Review this review's open comments, then post them as drafts on its MR/PR.
Opens a buffer listing the comments; see `sky-eye-publish-mode'.  Nothing
becomes visible to others until the review is submitted, with `sky-eye-submit'
or on the forge's own page.

Comments already published from any review of this repository, and comments
on lines outside this review's diff, are listed as skipped; they are usually
left over from another review, and can be switched on in the buffer."
  (interactive)
  (pcase-let ((`(,root ,sid) (sky-eye-forge--context)))
    (sky-eye-forge--preflight root sid)
    (let ((buffer (get-buffer-create "*sky-eye publish*")))
      (with-current-buffer buffer
        (sky-eye-publish-mode)
        (setq sky-eye-publish--root root
              sky-eye-publish--sid sid
              sky-eye-publish--overrides (make-hash-table :test 'equal))
        (sky-eye-publish-refresh))
      (pop-to-buffer buffer))))

(defun sky-eye-forge--preflight (root sid)
  "Check that review SID in ROOT can be published; return what publishing needs.
Signals a `user-error' otherwise.  The plist has :session :target :number
:request :refs and :ledger."
  (let ((session (sky-eye--read-session root sid)))
    (sky-eye--check-head root session)
    (pcase-let* ((`(,target ,number ,request ,refs) (sky-eye-forge--locate root session))
                 (ledger (sky-eye-forge--read-ledger root sid)))
      (when (and ledger (not (sky-eye-forge--same-request-p ledger target number)))
        (user-error "Published comments belong to another request; remove %s to start over"
                    (sky-eye-forge--ledger-file root sid)))
      (when (plist-get ledger :submitted)
        (user-error "This review was already submitted to !%s" number))
      (unless (eq (plist-get target :forge) 'gitlab)
        (when (plist-get ledger :review)
          (user-error "A pending review already exists on #%s; submit or discard it first" number))
        (let ((me (sky-eye-forge--me root target)))
          (when (seq-some (lambda (rv) (and (equal (plist-get rv :state) "PENDING")
                                            (equal (plist-get (plist-get rv :user) :login) me)))
                          (sky-eye-forge--call
                           root target "GET"
                           (format "repos/%s/pulls/%s/reviews?per_page=100"
                                   (plist-get target :project) number)))
            (user-error "A pending review by you already exists on #%s; submit or discard it first"
                        number))))
      (list :session session :target target :number number :request request
            :refs refs :ledger ledger))))

(defun sky-eye-forge--candidates (root sid session ledger)
  "The open comments of review SID in ROOT not yet drafted, in diff order.
Return a plist: :records, and :reasons, an alist of (ID . REASON) for the ones
left out by default (REASON is `elsewhere' or `unplaced'); :foreign counts the
comments on files outside ROOT, which are never listed."
  (let* ((found (sky-eye-forge--open-records root sid))
         (done (mapcar #'car (plist-get ledger :records)))
         (published (sky-eye-forge--published-ids root))
         (files (cl-loop for chapter in (plist-get session :chapters)
                         append (mapcar (lambda (s) (plist-get s :file))
                                        (plist-get chapter :files))))
         (fresh (seq-remove (lambda (r) (member (plist-get r :id) done)) (car found)))
         (rank (lambda (r) (or (seq-position files (plist-get r :file)) (length files)))))
    (list :records (sort (copy-sequence fresh)
                         (lambda (a b)
                           (let ((ra (funcall rank a)) (rb (funcall rank b)))
                             (if (= ra rb)
                                 (< (or (plist-get a :line) 0) (or (plist-get b :line) 0))
                               (< ra rb)))))
          :reasons (delq nil
                         (mapcar (lambda (r)
                                   (cond ((gethash (plist-get r :id) published)
                                          (cons (plist-get r :id) 'elsewhere))
                                         ((not (sky-eye-forge--record-info session r))
                                          (cons (plist-get r :id) 'unplaced))))
                                 fresh))
          :foreign (cdr found))))

;;;; The publish buffer

(defface sky-eye-publish-skipped '((t :inherit shadow))
  "Face for comments left out of the publish list by default."
  :group 'sky-eye)

(defvar-local sky-eye-publish--root nil)
(defvar-local sky-eye-publish--sid nil)
(defvar-local sky-eye-publish--overrides nil
  "Hash of comment id to t or `off': what the user chose against the default.")
(defvar-local sky-eye-publish--shown nil
  "The digest of the comments as last fetched; see `sky-eye-publish--digest'.")
(defvar-local sky-eye-publish--starts nil "Buffer position of each entry's first line.")

(defvar sky-eye-publish-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map "n" #'sky-eye-publish-next)
    (define-key map "p" #'sky-eye-publish-previous)
    (define-key map "d" #'sky-eye-publish-toggle)
    (define-key map (kbd "RET") #'sky-eye-publish-visit)
    (define-key map "g" #'sky-eye-publish-refresh)
    (define-key map (kbd "C-c C-c") #'sky-eye-publish-post)
    (define-key map (kbd "C-c C-s") #'sky-eye-publish-post-and-submit)
    (define-key map (kbd "C-c C-k") #'sky-eye-publish-cancel)
    (define-key map "q" #'sky-eye-publish-cancel)
    map))

(define-derived-mode sky-eye-publish-mode special-mode "Sky-Eye-Publish"
  "Review the comments about to be posted as drafts.

\\{sky-eye-publish-mode-map}"
  (setq header-line-format
        " C-c C-c post  C-c C-s post+submit  d toggle  n/p move  RET visit  g refresh  q cancel"))

(defun sky-eye-publish--selected-p (id reasons)
  "Whether comment ID is to be posted, given the skip REASONS alist."
  (pcase (gethash id sky-eye-publish--overrides)
    ('t t)
    ('off nil)
    (_ (not (assoc id reasons)))))

(defun sky-eye-publish--insert-entry (record reasons)
  "Insert RECORD as an entry; REASONS gives the tag of a skipped one."
  (let* ((id (plist-get record :id))
         (reason (cdr (assoc id reasons)))
         (start (point))
         (line (plist-get record :line))
         (end (plist-get record :end-line))
         (body (replace-regexp-in-string "\n" "\n      " (sky-eye-forge--body record))))
    (insert (format "[%s] %s:%s%s%s\n      %s\n\n"
                    (if (sky-eye-publish--selected-p id reasons) "x" " ")
                    (plist-get record :file)
                    (if (eq (plist-get record :side) 'old) (format "-%s" line) line)
                    (if (and end (not (equal end line))) (format "-%s" end) "")
                    (pcase reason
                      ('elsewhere "  (already published elsewhere)")
                      ('unplaced "  (outside this diff)")
                      (_ ""))
                    body))
    (put-text-property start (point) 'sky-eye-record record)
    (when reason (add-face-text-property start (point) 'sky-eye-publish-skipped))
    (push start sky-eye-publish--starts)))

(defun sky-eye-publish--record-at-point ()
  (or (get-text-property (point) 'sky-eye-record)
      (user-error "No comment here")))

(defvar-local sky-eye-publish--pre nil "The preflight result the buffer was drawn from.")
(defvar-local sky-eye-publish--cands nil "The candidates the buffer was drawn from.")

(defun sky-eye-publish-refresh ()
  "Re-read the open comments and the ledger; keep toggles made so far."
  (interactive)
  (let ((pre (sky-eye-forge--preflight sky-eye-publish--root sky-eye-publish--sid)))
    (setq sky-eye-publish--pre pre
          sky-eye-publish--cands (sky-eye-forge--candidates
                                  sky-eye-publish--root sky-eye-publish--sid
                                  (plist-get pre :session) (plist-get pre :ledger))
          sky-eye-publish--shown (sky-eye-publish--digest sky-eye-publish--cands))
    (sky-eye-publish--draw)))

(defun sky-eye-publish--digest (cands)
  "The (ID . TEXT) of each of CANDS' records, to notice a change before posting."
  (mapcar (lambda (r) (cons (plist-get r :id) (plist-get r :text)))
          (plist-get cands :records)))

(defun sky-eye-publish--draw ()
  "Redraw the buffer from the last refresh, keeping point on its comment."
  (let* ((inhibit-read-only t)
         (pre sky-eye-publish--pre)
         (target (plist-get pre :target))
         (cands sky-eye-publish--cands)
         (records (plist-get cands :records))
         (reasons (plist-get cands :reasons))
         (keep (plist-get (get-text-property (point) 'sky-eye-record) :id))
         (main (seq-remove (lambda (r) (assoc (plist-get r :id) reasons)) records))
         (skipped (seq-filter (lambda (r) (assoc (plist-get r :id) reasons)) records)))
    (erase-buffer)
    (setq sky-eye-publish--starts nil)
    (insert (propertize (format "Draft comments for %s %s%s (%s)\n"
                                (plist-get target :project)
                                (if (eq (plist-get target :forge) 'gitlab) "!" "#")
                                (plist-get pre :number)
                                (or (plist-get (plist-get pre :request) :title) ""))
                        'face 'bold))
    (when (> (plist-get cands :foreign) 0)
      (insert (format "%d comment%s on files outside this repository not listed\n"
                      (plist-get cands :foreign) (if (= 1 (plist-get cands :foreign)) "" "s"))))
    (insert "\n")
    (unless records (insert "No new open comments.\n"))
    (dolist (r main) (sky-eye-publish--insert-entry r reasons))
    (when skipped
      (insert (propertize "Skipped (d to include)\n\n" 'face 'bold))
      (dolist (r skipped) (sky-eye-publish--insert-entry r reasons)))
    (setq sky-eye-publish--starts (nreverse sky-eye-publish--starts))
    (goto-char (or (and keep
                        (cl-loop for s in sky-eye-publish--starts
                                 when (equal (plist-get (get-text-property s 'sky-eye-record) :id)
                                             keep)
                                 return s))
                   (car sky-eye-publish--starts)
                   (point-min)))))

(defun sky-eye-publish-next ()
  "Move to the next comment."
  (interactive)
  (let ((s (seq-find (lambda (s) (> s (point))) sky-eye-publish--starts)))
    (if s (goto-char s) (user-error "Last comment"))))

(defun sky-eye-publish-previous ()
  "Move to the previous comment."
  (interactive)
  (let ((s (car (last (seq-filter (lambda (s) (< s (point))) sky-eye-publish--starts)))))
    (if s (goto-char s) (user-error "First comment"))))

(defun sky-eye-publish-toggle ()
  "Include or leave out the comment at point."
  (interactive)
  (let* ((id (plist-get (sky-eye-publish--record-at-point) :id))
         (current (save-excursion
                    (goto-char (cl-loop for s in sky-eye-publish--starts
                                        when (<= s (point)) maximize s))
                    (looking-at-p "\\[x\\]"))))
    (puthash id (if current 'off t) sky-eye-publish--overrides)
    (sky-eye-publish--draw)))

(defun sky-eye-publish-visit ()
  "Show the comment at point in its file."
  (interactive)
  (let ((r (sky-eye-publish--record-at-point)))
    (sky-eye--goto-entry (cons (expand-file-name (plist-get r :file) sky-eye-publish--root)
                               (plist-get r :line)))))

(defun sky-eye-publish-cancel ()
  "Close the publish buffer without posting."
  (interactive)
  (quit-window t))

(defun sky-eye-publish--post (then-submit)
  "Post the selected comments as drafts; with THEN-SUBMIT, go on to submit."
  (let* ((root sky-eye-publish--root)
         (sid sky-eye-publish--sid)
         (pre (sky-eye-forge--preflight root sid))
         (cands (sky-eye-forge--candidates root sid (plist-get pre :session)
                                           (plist-get pre :ledger)))
         (shown (sky-eye-publish--digest cands)))
    (unless (equal shown sky-eye-publish--shown)
      (sky-eye-publish-refresh)
      (user-error "The comments changed; check the refreshed list and post again"))
    (let ((records (seq-filter (lambda (r) (sky-eye-publish--selected-p
                                            (plist-get r :id) (plist-get cands :reasons)))
                               (plist-get cands :records))))
      (unless records (user-error "No comments selected"))
      (sky-eye-forge--post-drafts root sid pre records)
      (quit-window t)
      (when then-submit (sky-eye-submit)))))

(defun sky-eye-publish-post ()
  "Post the selected comments as drafts, leaving the review unsubmitted."
  (interactive)
  (sky-eye-publish--post nil))

(defun sky-eye-publish-post-and-submit ()
  "Post the selected comments as drafts, then submit the review."
  (interactive)
  (sky-eye-publish--post t))

(defun sky-eye-forge--post-drafts (root sid pre records)
  "Create a draft on the forge for each of RECORDS; PRE is from `--preflight'."
  (let* ((session (plist-get pre :session))
         (target (plist-get pre :target))
         (number (plist-get pre :number))
         (refs (plist-get pre :refs))
         (ledger (plist-get pre :ledger))
         (glab (eq (plist-get target :forge) 'gitlab))
         (record-done
          ;; after each draft, so a failure part-way cannot orphan one
          (lambda (id remote)
            (setq ledger (list :target target :number number
                               :records (append (plist-get ledger :records)
                                                (list (cons id remote)))
                               :review (plist-get ledger :review)
                               :extra (plist-get ledger :extra)))
            (sky-eye-forge--write-ledger root sid ledger)))
         (new (if glab
                  (sky-eye-forge--publish-gitlab root target number session records refs
                                                 record-done)
                (sky-eye-forge--publish-github root target number session records refs))))
    (when (plist-get new :review)
      (sky-eye-forge--write-ledger
       root sid (list :target target :number number :records (plist-get new :records)
                      :review (plist-get new :review) :extra (plist-get new :extra))))
    (message "sky-eye: %d draft%s created on %s %s%s; nothing is visible to others yet"
             (length records) (if (cdr records) "s" "")
             (plist-get target :project) (if glab "!" "#") number)))

(defun sky-eye-forge--publish-gitlab (root target number session records refs record-done)
  "Create a draft note per record, calling RECORD-DONE with (ID DRAFT-ID) for each.
A failure part-way names how many drafts exist; they stay in the ledger, so
publishing again carries on with the rest."
  (let ((gl-refs (list :head (nth 1 refs) :base (nth 2 refs) :start (nth 3 refs)))
        (made 0))
    (condition-case err
        (dolist (r records)
          (let ((draft (sky-eye-forge--call
                        root target "POST"
                        (format "projects/%s/merge_requests/%s/draft_notes"
                                (sky-eye-forge--project target) number)
                        (sky-eye-forge-gitlab-draft session r gl-refs))))
            (cl-incf made)
            (funcall record-done (plist-get r :id) (plist-get draft :id))))
      (error (error "Created %d of %d drafts, then: %s" made (length records)
                    (error-message-string err))))
    nil))

(defun sky-eye-forge--publish-github (root target number session records refs)
  "Create one pending review holding RECORDS; return (:records :review :extra)."
  (pcase-let* ((`(,body . ,unplaced) (sky-eye-forge-github-review session records (nth 1 refs)))
               (review (sky-eye-forge--call
                        root target "POST"
                        (format "repos/%s/pulls/%s/reviews" (plist-get target :project) number)
                        body))
               (placed (seq-filter (lambda (r) (sky-eye-forge--record-info session r)) records)))
    (list :records (mapcar (lambda (r) (cons (plist-get r :id) (plist-get review :id)))
                           placed)
          :review (plist-get review :id)
          :extra unplaced)))

;;;; Submitting

(defun sky-eye-forge--compose-summary ()
  "Ask for the review summary in a buffer; return it, empty for none."
  (let ((buffer (get-buffer-create "*sky-eye summary*")) accepted)
    (with-current-buffer buffer
      (erase-buffer)
      (text-mode)
      (use-local-map
       (let ((map (make-sparse-keymap)))
         (set-keymap-parent map text-mode-map)
         (define-key map (kbd "C-c C-c")
                     (lambda () (interactive) (setq accepted t) (exit-recursive-edit)))
         (define-key map (kbd "C-c C-k") #'exit-recursive-edit)
         map))
      (setq header-line-format " Review summary (empty for none): C-c C-c to continue, C-c C-k to cancel"))
    (save-window-excursion
      (pop-to-buffer buffer)
      (recursive-edit))
    (unless accepted (kill-buffer buffer) (user-error "Cancelled"))
    (prog1 (string-trim (with-current-buffer buffer (buffer-string)))
      (kill-buffer buffer))))

;;;###autoload
(defun sky-eye-submit ()
  "Submit the drafts of this review with a summary and an action.
The action is Comment, Request changes or Approve, as on the forge's own
review dialog."
  (interactive)
  (pcase-let* ((`(,root ,sid) (sky-eye-forge--context))
               (ledger (or (sky-eye-forge--read-ledger root sid)
                           (user-error "Nothing published yet; use `sky-eye-publish'")))
               (target (plist-get ledger :target))
               (number (plist-get ledger :number))
               (glab (eq (plist-get target :forge) 'gitlab)))
    (when (plist-get ledger :submitted) (user-error "Already submitted"))
    (let* ((summary (string-join (delq nil (list (let ((s (sky-eye-forge--compose-summary)))
                                                   (unless (string-empty-p s) s))
                                                 (when (plist-get ledger :extra)
                                                   (string-join (plist-get ledger :extra) "\n\n"))))
                                 "\n\n"))
           (action (intern (completing-read "Action: " '("comment" "request-changes" "approve")
                                            nil t nil nil "comment"))))
      (unless (y-or-n-p (format "Submit as %s on %s %s%s? " action
                                (plist-get target :project) (if glab "!" "#") number))
        (user-error "Cancelled"))
      (if glab
          (sky-eye-forge--submit-gitlab root target number ledger summary action)
        (sky-eye-forge--submit-github root target number ledger summary action))
      (sky-eye-forge--write-ledger root sid (plist-put (copy-sequence ledger) :submitted t))
      (message "sky-eye: review submitted (%s)" action))))

(defun sky-eye-forge--submit-gitlab (root target number ledger summary action)
  (let* ((project (sky-eye-forge--project target))
         (ids (delq nil (mapcar #'cdr (plist-get ledger :records)))))
    (sky-eye-forge--call
     root target "POST"
     (format "projects/%s/merge_requests/%s/draft_notes/bulk_publish" project number)
     (append (list :ids (vconcat ids))
             (unless (string-empty-p summary) (list :note summary))
             (pcase action
               ('comment (list :reviewer_state "reviewed"))
               ('request-changes (list :reviewer_state "requested_changes")))))
    (when (eq action 'approve)
      (sky-eye-forge--call root target "POST"
                           (format "projects/%s/merge_requests/%s/approve" project number)))))

(defun sky-eye-forge--submit-github (root target number ledger summary action)
  (sky-eye-forge--call
   root target "POST"
   (format "repos/%s/pulls/%s/reviews/%s/events" (plist-get target :project) number
           (plist-get ledger :review))
   (append (list :event (pcase action
                          ('comment "COMMENT") ('request-changes "REQUEST_CHANGES")
                          ('approve "APPROVE")))
           (unless (string-empty-p summary) (list :body summary)))))

(provide 'sky-eye-forge)
;;; sky-eye-forge.el ends here
