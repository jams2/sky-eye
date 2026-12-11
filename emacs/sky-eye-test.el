;;; sky-eye-test.el --- Tests for sky-eye.el  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'sky-eye)
(require 'sky-eye-view)
(require 'sky-eye-forge)

(defun sky-eye-test--hunk (lines)
  "A hunk plist from LINES, each (TYPE OLD NEW TEXT)."
  (list :lines (mapcar (pcase-lambda (`(,type ,old ,new ,text))
                         (list :type type :oldLine old :newLine new :text text))
                       lines)))

(ert-deftest sky-eye-view-plan-places-ghosts-and-merges-ranges ()
  (let ((plan (sky-eye-view-plan
               (list :hunks
                     (list (sky-eye-test--hunk
                            '(("ctx" 10 10 "k") ("del" 11 nil "old")
                              ("add" nil 11 "new") ("add" nil 12 "x")
                              ("ctx" 12 13 "k")))
                           ;; touches the previous hunk, so the ranges merge
                           (sky-eye-test--hunk
                            '(("ctx" 13 14 "k") ("del" 14 nil "a") ("del" 15 nil "b")
                              ("ctx" 16 15 "k")))
                           ;; deletion at the end of the file anchors past it
                           (sky-eye-test--hunk
                            '(("ctx" 31 30 "k") ("del" 32 nil "tail"))))))))
    (should (equal (plist-get plan :ranges) '((10 . 15) (30 . 31))))
    (should (equal (plist-get plan :added) '(11 12)))
    (should (equal (plist-get plan :ghosts)
                   '((11 (11 . "old")) (15 (14 . "a") (15 . "b")) (31 (32 . "tail")))))
    (should (equal (plist-get plan :hunks) '(11 15 31)))))

(ert-deftest sky-eye-viewed-state-is-per-file ()
  "A chapter is viewed once every file is; an older bare chapter id means all."
  (let* ((root (make-temp-file "sky-eye-" t))
         (chapter '(:id "c1" :files ((:file "a.ts") (:file "b.ts"))))
         (other '(:id "c2" :files ((:file "x.ts")))))
    (unwind-protect
        (progn
          (sky-eye--toggle-file-viewed root "s" chapter "a.ts")
          (should-not (sky-eye--chapter-viewed-p root "s" chapter))
          (should (equal (sky-eye--viewed-label root "s" chapter) "1/2"))
          (sky-eye--toggle-file-viewed root "s" chapter "b.ts")
          (should (sky-eye--chapter-viewed-p root "s" chapter))
          (sky-eye--toggle-chapter-viewed root "s" chapter)
          (should-not (sky-eye--viewed-files root "s" chapter))
          (with-temp-file (sky-eye--viewed-file root "s") (prin1 '("c2") (current-buffer)))
          (should (sky-eye--chapter-viewed-p root "s" other)))
      (delete-directory root t))))

(ert-deftest sky-eye-forge-resolves-targets ()
  (let ((sky-eye-forge-host-alist '(("gitlab-work" gitlab . "git.torchbox.com"))))
    (dolist (case '(("git@git.torchbox.com:joshua.munn/agent-sandbox.git" nil
                     (:forge gitlab :host "git.torchbox.com" :project "joshua.munn/agent-sandbox"))
                    ("git@github.com:jams2/py-svg-hush.git" nil
                     (:forge github :host "github.com" :project "jams2/py-svg-hush"))
                    ("ssh://git@gitlab.com:2222/grp/sub/repo.git" nil
                     (:forge gitlab :host "gitlab.com" :project "grp/sub/repo"))
                    ("https://github.com/a/b" nil
                     (:forge github :host "github.com" :project "a/b"))
                    ("git@gitlab-work:afc/afc-wagtail.git" nil
                     (:forge gitlab :host "git.torchbox.com" :project "afc/afc-wagtail"))
                    ("git@gitlab-work:afc/afc-wagtail.git" (:host "other.example" :project "x/y")
                     (:forge gitlab :host "other.example" :project "x/y"))))
      (should (equal (sky-eye-forge-resolve (nth 0 case) (nth 1 case)) (nth 2 case))))
    (should-error (sky-eye-forge-resolve "not a remote") :type 'user-error)))

(defconst sky-eye-test--session
  '(:head "h1" :base "b1"
    :chapters ((:files ((:file "a.ts"
                         :hunks ((:oldStart 10 :newStart 10
                                  :lines ((:type "ctx" :oldLine 10 :newLine 10 :text "k")
                                          (:type "del" :oldLine 11 :text "old")
                                          (:type "add" :newLine 11 :text "new")
                                          (:type "add" :newLine 12 :text "x")
                                          (:type "ctx" :oldLine 12 :newLine 13 :text "k"))))))))))

(ert-deftest sky-eye-forge-builds-requests ()
  (let ((refs '(:base "B" :start "S" :head "H"))
        (rec (lambda (side line &optional end)
               (list :file "a.ts" :side side :line line :end-line end :text "c"))))
    (cl-flet ((pos (r) (plist-get (sky-eye-forge-gitlab-draft sky-eye-test--session r refs)
                                  :position)))
      ;; GitLab: added -> new_line, removed -> old_line, context -> both
      (should (equal (plist-get (pos (funcall rec 'new 11)) :new_line) 11))
      (should-not (plist-get (pos (funcall rec 'new 11)) :old_line))
      (should (equal (plist-get (pos (funcall rec 'old 11)) :old_line) 11))
      (should-not (plist-get (pos (funcall rec 'old 11)) :new_line))
      (let ((p (pos (funcall rec 'new 10))))
        (should (equal (list (plist-get p :old_line) (plist-get p :new_line)) '(10 10))))
      ;; a range carries both ends and the diff's running positions
      (let* ((range (plist-get (pos (funcall rec 'new 11 13)) :line_range))
             (end (plist-get range :end)))
        (should (equal (plist-get (plist-get range :start) :type) "new"))
        (should (equal (list (plist-get end :old_line) (plist-get end :new_line)) '(12 13)))
        (should (equal (plist-get end :line_code)
                       (format "%s_12_13" (secure-hash 'sha1 "a.ts")))))
      ;; nil must never reach the wire: json-serialize writes it as {}
      (should-not (string-match-p "{}" (json-serialize
                                        (sky-eye-forge-gitlab-draft
                                         sky-eye-test--session (funcall rec 'new 11 13) refs))))
      ;; outside every hunk: a position-less draft that names the line
      (let ((draft (sky-eye-forge-gitlab-draft sky-eye-test--session
                                               (funcall rec 'new 99) refs)))
        (should-not (plist-get draft :position))
        (should (string-prefix-p "`a.ts:99`" (plist-get draft :note)))))
    ;; GitHub: LEFT/RIGHT, a range gets start_line, no event (stays pending)
    (let* ((result (sky-eye-forge-github-review
                    sky-eye-test--session
                    (list (funcall rec 'new 10) (funcall rec 'old 11)
                          (funcall rec 'new 11 12) (funcall rec 'new 99))
                    "H"))
           (body (car result))
           (cs (append (plist-get body :comments) nil)))
      (should-not (plist-get body :event))
      (should (equal (plist-get body :commit_id) "H"))
      (should (equal (mapcar (lambda (c) (list (plist-get c :line) (plist-get c :side)
                                               (plist-get c :start_line)))
                             cs)
                     '((10 "RIGHT" nil) (11 "LEFT" nil) (12 "RIGHT" 11))))
      (should (= (length (cdr result)) 1)))))

(ert-deftest sky-eye-forge-guards-the-range ()
  (should-not (sky-eye-forge-range-problem '(:head "h1aaaaaaa" :base "b1aaaaaaa")
                                           "h1aaaaaaa" "b1aaaaaaa"))
  (should (string-match-p "head" (sky-eye-forge-range-problem
                                  '(:head "h1aaaaaaa" :base "b1aaaaaaa") "h2bbbbbbb" "b1aaaaaaa")))
  (should (string-match-p "merge base" (sky-eye-forge-range-problem
                                        '(:head "h1aaaaaaa" :base "b1aaaaaaa") "h1aaaaaaa" "b2bbbbbbb"))))

(ert-deftest sky-eye-target-rejects-files-outside-the-repo ()
  "An annotation on another project's file must not become a record."
  (let ((root (make-temp-file "sky-eye-root-" t))
        (other (make-temp-file "sky-eye-other" nil ".el" "a\nb\n")))
    (unwind-protect
        (with-current-buffer (find-file-noselect other)
          (should-error (sky-eye--file-target root 1 2) :type 'user-error))
      (delete-directory root t)
      (delete-file other))))

(ert-deftest sky-eye-records-stay-inside-the-review-repo ()
  "Another project's annotations must not become this review's records."
  (let ((ours (make-temp-file "sky-eye-ours-" t))
        (theirs (make-temp-file "sky-eye-theirs-" t)))
    (unwind-protect
        (progn
          (write-region "a\nb\n" nil (expand-file-name "f.txt" ours))
          (write-region "a\nb\n" nil (expand-file-name "f.txt" theirs))
          (with-current-buffer (find-file-noselect (expand-file-name "f.txt" theirs))
            (let ((sky-eye--current nil) (sky-eye--review-root ours))
              (should-error (sky-eye-target-for-region (current-buffer) 1 2)
                            :type 'user-error)))
          ;; the second line of defence: a record naming a file we do not have
          (let ((sky-eye-annotations-function
                 (lambda (_) (list '(:id "a" :state open :file "f.txt" :line 1)
                                   '(:id "b" :state open :file "ncbi/x.py" :line 1)
                                   '(:id "c" :state open :file "../other/f.txt" :line 1)))))
            (let ((found (sky-eye-forge--open-records ours "s")))
              (should (equal (mapcar (lambda (r) (plist-get r :id)) (car found)) '("a")))
              (should (= (cdr found) 2)))))
      (delete-directory ours t)
      (delete-directory theirs t))))

(ert-deftest sky-eye-published-ids-span-all-reviews ()
  "A comment published from one review must be seen as published from another."
  (let ((root (make-temp-file "sky-eye-pub-" t)))
    (unwind-protect
        (progn
          (dolist (sid '("s1" "s2"))
            (sky-eye--store-session root (format "{\"id\":\"%s\",\"chapters\":[]}" sid)))
          (sky-eye-forge--write-ledger root "s1" '(:number 1 :records (("a" . 11) ("b" . 12))))
          (sky-eye-forge--write-ledger root "s2" '(:number 2 :records (("c" . 21))))
          (let ((seen (sky-eye-forge--published-ids root)))
            (should (equal (sort (hash-table-keys seen) #'string<) '("a" "b" "c")))))
      (delete-directory root t))))

(ert-deftest sky-eye-publish-buffer-selects-toggles-and-refreshes ()
  "Skipped comments start off, a toggle survives a redraw, and n/p step by comment."
  (let* ((session `(:chapters ((:files ((:file "a.txt" :hunks
                                         ((:oldStart 1 :newStart 1
                                           ,@(sky-eye-test--hunk '(("add" nil 1 "x")))))))))))
         (records '((:id "in" :file "a.txt" :line 1 :side new :text "placed")
                    (:id "old" :file "a.txt" :line 1 :side new :text "again")
                    (:id "out" :file "a.txt" :line 9 :side new :text "unplaced")))
         (published (make-hash-table :test 'equal)))
    (puthash "old" t published)
    (cl-letf (((symbol-function 'sky-eye-forge--open-records) (lambda (&rest _) (cons records 0)))
              ((symbol-function 'sky-eye-forge--published-ids) (lambda (_) published))
              ((symbol-function 'sky-eye-forge--preflight)
               (lambda (&rest _) (list :session session :target '(:project "g/p" :forge gitlab)
                                       :number 3 :request '(:title "T") :ledger nil))))
      (with-temp-buffer
        (sky-eye-publish-mode)
        (setq sky-eye-publish--root "/r" sky-eye-publish--sid "s"
              sky-eye-publish--overrides (make-hash-table :test 'equal))
        (sky-eye-publish-refresh)
        (should (equal (plist-get sky-eye-publish--cands :reasons)
                       '(("old" . elsewhere) ("out" . unplaced))))
        (should (string-match-p "\\[x\\] a.txt:1\n.*placed" (buffer-string)))
        (should (= (length sky-eye-publish--starts) 3))
        (goto-char (nth 1 sky-eye-publish--starts))
        (sky-eye-publish-toggle)
        (should (sky-eye-publish--selected-p "old" (plist-get sky-eye-publish--cands :reasons)))
        (sky-eye-publish-refresh)
        (should (sky-eye-publish--selected-p "old" (plist-get sky-eye-publish--cands :reasons)))
        (goto-char (point-min))
        (sky-eye-publish-next)
        (should (= (point) (car sky-eye-publish--starts)))
        (sky-eye-publish-next)
        (sky-eye-publish-previous)
        (should (= (point) (car sky-eye-publish--starts)))))))

(provide 'sky-eye-test)
;;; sky-eye-test.el ends here
