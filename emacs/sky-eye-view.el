;;; sky-eye-view.el --- Real-file chapter view  -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; Shows a chapter's hunks in the real file at head (docs/emacs.md §3).
;; `sky-eye-view-plan' turns a slice's hunks into line ranges, added
;; lines and the deleted lines to show as ghosts; `sky-eye-view-mode'
;; draws that plan with overlays only, so the buffer text never changes
;; and annotation anchors stay valid.

;;; Code:

(require 'cl-lib)
(require 'diff-mode)
(require 'seq)
(require 'subr-x)

(defgroup sky-eye nil "Chaptered diff review." :group 'tools)

(declare-function sky-eye-next-hunk "sky-eye")
(declare-function sky-eye-previous-hunk "sky-eye")
(declare-function sky-eye-next-chapter "sky-eye")
(declare-function sky-eye-previous-chapter "sky-eye")
(declare-function sky-eye-toggle-viewed "sky-eye")
(declare-function sky-eye-toggle-chapter-viewed "sky-eye")
(declare-function sky-eye-quit "sky-eye")
(declare-function sky-eye-show-panel "sky-eye")
(declare-function sky-eye-show-overview "sky-eye")
(declare-function sky-eye-annotate "sky-eye")

;;;; Planning (pure)

(defun sky-eye-view--merge-ranges (ranges)
  "Sort RANGES and merge those that overlap or touch."
  (let (merged)
    (dolist (r (sort (copy-sequence ranges) (lambda (a b) (< (car a) (car b)))))
      (if (and merged (<= (car r) (1+ (cdar merged))))
          (setcdr (car merged) (max (cdar merged) (cdr r)))
        (push (cons (car r) (cdr r)) merged)))
    (nreverse merged)))

(defun sky-eye-view-plan (slice)
  "Return the view plan for SLICE, a file slice plist from the session JSON.

The plan has :ranges, the visible new-side line ranges; :added, the added
new-side lines; :ghosts, an alist from an anchor line to the deleted
lines (OLD-LINE . TEXT) removed just before it; and :hunks, the first
changed new-side line of each hunk.  A deletion run anchors to the next
new-side line, or one past the last when the hunk ends with it."
  (let (ranges added ghosts starts)
    (dolist (hunk (plist-get slice :hunks))
      (let (lo hi last start pending)
        (dolist (line (plist-get hunk :lines))
          (let ((n (plist-get line :newLine))
                (type (plist-get line :type)))
            (when n
              (setq lo (min (or lo n) n)
                    hi (max (or hi n) n)
                    last n)
              (when pending
                (push (cons n (nreverse pending)) ghosts)
                (setq pending nil start (or start n)))
              (when (equal type "add")
                (push n added)
                (setq start (or start n))))
            (when (equal type "del")
              (push (cons (plist-get line :oldLine) (plist-get line :text))
                    pending))))
        (when pending
          (let ((anchor (1+ (or last (plist-get hunk :newStart) 0))))
            (push (cons anchor (nreverse pending)) ghosts)
            (setq start (or start anchor)
                  lo (min (or lo anchor) anchor)
                  hi (max (or hi anchor) anchor))))
        (when lo (push (cons lo hi) ranges))
        (when start (push start starts))))
    (list :ranges (sky-eye-view--merge-ranges ranges)
          :added (nreverse added)
          :ghosts (nreverse ghosts)
          :hunks (nreverse starts))))

(defun sky-eye-view-render-slice (slice)
  "Render SLICE, which has no file at head, as text for a generated file.

Deleted lines show with their old line numbers; a slice with no textual
hunks (a binary file) gets a one-line stub."
  (concat
   (format "# %s (%s)\n" (plist-get slice :file) (plist-get slice :status))
   (if-let* ((hunks (plist-get slice :hunks)))
       (mapconcat
        (lambda (hunk)
          (concat "\n" (or (plist-get hunk :header) "@@") "\n"
                  (mapconcat
                   (lambda (line)
                     (format "%6s | %s%s"
                             (or (plist-get line :oldLine) "")
                             (pcase (plist-get line :type)
                               ("add" "+") ("del" "-") (_ " "))
                             (plist-get line :text)))
                   (plist-get hunk :lines) "\n")
                  "\n"))
        hunks "")
     "\n(no textual changes)\n")))

;;;; Drawing

(defcustom sky-eye-view-highlight-additions nil
  "When non-nil, tint added lines with the `diff-added' face.
Off by default: the `+' in the margin marks them, and a background tint
hides syntax highlighting and the active region.  Deleted ghost lines are
always tinted.  Takes effect when a chapter is opened or folds are toggled."
  :group 'sky-eye :type 'boolean)

(defcustom sky-eye-view-max-ghost-lines 6
  "Most deleted lines shown in a block before the rest are summarised.
A block is drawn as one string at one position, and Emacs cannot scroll
partway into a string: a block taller than the window stops the scroll wheel
and `scroll-up-command'.  The rest of a long block is behind a summary line;
`sky-eye-view-show-deleted' shows all of it.  Nil shows every line."
  :group 'sky-eye :type '(choice (const :tag "All lines" nil) integer))

(defcustom sky-eye-view-hide-deleted nil
  "When non-nil, a chapter opens with its deleted lines hidden.
`sky-eye-view-toggle-deleted' flips it per buffer."
  :group 'sky-eye :type 'boolean)

(defface sky-eye-mark-focus '((t :inherit warning :weight bold)) "Focus mark." :group 'sky-eye)
(defface sky-eye-mark-glance '((t :inherit shadow)) "Glance mark." :group 'sky-eye)
(defface sky-eye-mark-safe '((t :inherit success)) "Safe mark." :group 'sky-eye)

(defvar-local sky-eye-view--slice nil "The slice this buffer shows.")
(defvar-local sky-eye-view--marks nil "Alist of new-side line to mark name.")
(defvar-local sky-eye-view--plan nil "The plan drawn in this buffer.")
(defvar-local sky-eye-view--deleted-hidden nil
  "Non-nil when the deleted ghost lines are not drawn in this buffer.")
(defvar-local sky-eye-view--folded t "Non-nil when unchanged regions are folded.")

(defun sky-eye-view--glyph (name)
  (pcase name
    ("focus" (propertize "!" 'face 'sky-eye-mark-focus))
    ("glance" (propertize "~" 'face 'sky-eye-mark-glance))
    ("safe" (propertize "." 'face 'sky-eye-mark-safe))
    (_ (propertize (upcase (substring name 0 1)) 'face 'shadow))))

(defun sky-eye-view--bol (line)
  "Return the start of LINE, or `point-max' when LINE is past the end."
  (save-excursion
    (goto-char (point-min))
    (if (zerop (forward-line (1- line))) (point) (point-max))))

(defun sky-eye-view--last-line ()
  "Return the number of the last line of the buffer."
  (save-excursion
    (goto-char (point-max))
    (if (and (bolp) (> (point) (point-min)))
        (1- (line-number-at-pos))
      (line-number-at-pos))))

(defun sky-eye-view--overlay (beg end &rest props)
  (let ((ov (make-overlay beg end nil t nil)))
    (overlay-put ov 'sky-eye-view t)
    (while props (overlay-put ov (pop props) (pop props)))
    ov))

(defun sky-eye-view--margin (text)
  (propertize " " 'display `((margin left-margin) ,text)))

(defun sky-eye-view--draw-folds (ranges last)
  "Fold the line gaps outside RANGES, in a buffer of LAST lines."
  (let ((next 1))
    (dolist (r (append ranges (list (cons (1+ last) (1+ last)))))
      (let ((gap-end (1- (min (car r) (1+ last)))))
        (when (>= gap-end next)
          (sky-eye-view--overlay
           (sky-eye-view--bol next) (sky-eye-view--bol (1+ gap-end))
           'sky-eye-fold t
           'display (propertize
                     (format "... %d unchanged line%s ...\n" (1+ (- gap-end next))
                             (if (= gap-end next) "" "s"))
                     'face 'shadow))))
      (setq next (1+ (cdr r))))))

(defun sky-eye-view--ghost-line (d)
  (concat (sky-eye-view--margin "-")
          (propertize (concat (cdr d) "\n") 'face '(:inherit diff-removed :extend t))))

(defun sky-eye-view--ghost-text (deleted)
  "The text drawn for the deleted lines DELETED, capped at the option.
Each line carries its own `-' margin marker."
  (let* ((cap sky-eye-view-max-ghost-lines)
         (shown (if (and cap (> (length deleted) cap)) (seq-take deleted cap) deleted))
         (hidden (- (length deleted) (length shown))))
    (concat (mapconcat #'sky-eye-view--ghost-line shown "")
            (when (> hidden 0)
              (propertize (format "  ... %d more deleted line%s (C-c C-d shows all)\n"
                                  hidden (if (= hidden 1) "" "s"))
                          'face '(:inherit shadow :extend t))))))

(defun sky-eye-view-show-deleted ()
  "Show every deleted line above this line in another window, and select it.\n`q` there closes it."
  (interactive)
  (let* ((bol (line-beginning-position))
         (ghosts (or (seq-some (lambda (ov) (overlay-get ov 'sky-eye-ghosts))
                               (overlays-in bol bol))
                     (user-error "No deleted lines above this line")))
         (buffer (get-buffer-create "*sky-eye deleted*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (d ghosts)
          (insert (propertize (format "%6s | -%s\n" (car d) (cdr d))
                              'face 'diff-removed)))
        (goto-char (point-min)))
      (special-mode))
    (pop-to-buffer buffer)))

(defun sky-eye-view--line-margin (line added)
  "The margin string for buffer line LINE, given the ADDED line numbers."
  (let ((mark (cdr (assq line sky-eye-view--marks))))
    (sky-eye-view--margin
     (concat (if (memq line added) "+" " ")
             (if mark (sky-eye-view--glyph mark) " ")))))

(defun sky-eye-view--draw ()
  "Draw `sky-eye-view--plan' as overlays."
  (let* ((plan sky-eye-view--plan)
         (last (sky-eye-view--last-line))
         (added (plist-get plan :added))
         (lines (seq-uniq (sort (append added (mapcar #'car sky-eye-view--marks)) #'<)))
         (shown-ghosts (unless sky-eye-view--deleted-hidden
                         (mapcar #'car (plist-get plan :ghosts)))))
    (dolist (line lines)
      (when (<= line last)
        (let ((mark (cdr (assq line sky-eye-view--marks))))
          (sky-eye-view--overlay
           (sky-eye-view--bol line) (sky-eye-view--bol (1+ line))
           'face (when (and sky-eye-view-highlight-additions (memq line added))
                   '(:inherit diff-added :extend t))
           ;; a margin string binds to the first screen line at its position,
           ;; which would be the first ghost line above this one: the ghost
           ;; overlay draws this line's margin after its own text instead
           'before-string
           (unless (memq line shown-ghosts)
             (sky-eye-view--line-margin line added))))))
    (pcase-dolist (`(,anchor . ,deleted) (plist-get plan :ghosts))
      (let* ((pos (sky-eye-view--bol anchor))
             ;; past the last line of a file with no trailing newline
             (lead (if (and (= pos (point-max)) (> pos (point-min))
                            (not (eq (char-before pos) ?\n)))
                       "\n" "")))
        (sky-eye-view--overlay
         pos pos
         'sky-eye-ghosts deleted
         ;; hidden blocks keep the overlay (and its property) so `C-c C-d' and
         ;; the deleted-line picker still find the lines
         'before-string (unless sky-eye-view--deleted-hidden
                          (concat lead (sky-eye-view--ghost-text deleted)
                         (when (<= anchor last)
                           (sky-eye-view--line-margin anchor added)))))))
    (when sky-eye-view--folded
      (sky-eye-view--draw-folds (plist-get plan :ranges) last))))

(defun sky-eye-view--redraw ()
  (remove-overlays (point-min) (point-max) 'sky-eye-view t)
  (sky-eye-view--draw))

(defun sky-eye-view--margins ()
  (dolist (win (get-buffer-window-list nil nil t))
    (set-window-margins win 2)))

(defun sky-eye-view-toggle-deleted ()
  "Show or hide the deleted lines in this buffer."
  (interactive)
  (setq sky-eye-view--deleted-hidden (not sky-eye-view--deleted-hidden))
  (sky-eye-view--redraw)
  (message "Deleted lines %s" (if sky-eye-view--deleted-hidden "hidden" "shown")))

(defun sky-eye-view-toggle-folds ()
  "Show or hide the unchanged regions between the hunks."
  (interactive)
  (setq sky-eye-view--folded (not sky-eye-view--folded))
  (sky-eye-view--redraw))

(defvar sky-eye-view-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-n") #'sky-eye-next-hunk)
    (define-key map (kbd "C-c C-p") #'sky-eye-previous-hunk)
    (define-key map (kbd "C-c C-f") #'sky-eye-next-chapter)
    (define-key map (kbd "C-c C-b") #'sky-eye-previous-chapter)
    (define-key map (kbd "C-c C-v") #'sky-eye-toggle-viewed)
    (define-key map (kbd "C-c C-S-v") #'sky-eye-toggle-chapter-viewed)
    (define-key map (kbd "C-c C-w") #'sky-eye-show-panel)
    (define-key map (kbd "C-c C-q") #'sky-eye-quit)
    (define-key map (kbd "C-c C-z") #'sky-eye-view-toggle-folds)
    (define-key map (kbd "C-c C-d") #'sky-eye-view-show-deleted)
    (define-key map (kbd "C-c C-x") #'sky-eye-view-toggle-deleted)
    (define-key map (kbd "C-c C-o") #'sky-eye-show-overview)
    (define-key map (kbd "C-c C-c") #'sky-eye-annotate)
    map)
  "Keys for a file shown by a chapter; real files keep plain letters free.")

(define-minor-mode sky-eye-view-mode
  "Show only a chapter's hunks in this file, with deletions as ghost lines.
Set `sky-eye-view--slice' and `sky-eye-view--marks' first (see
`sky-eye-view-enter')."
  :lighter " Eye"
  :keymap sky-eye-view-mode-map
  (cond
   (sky-eye-view-mode
    (when (buffer-modified-p)
      (setq sky-eye-view-mode nil)
      (user-error "Buffer has unsaved changes; line numbers would not match the review"))
    (setq sky-eye-view--plan (sky-eye-view-plan sky-eye-view--slice)
          left-margin-width 2)
    (sky-eye-view--redraw)
    (sky-eye-view--margins)
    (add-hook 'window-configuration-change-hook #'sky-eye-view--margins nil t))
   (t
    (remove-overlays (point-min) (point-max) 'sky-eye-view t)
    (setq left-margin-width 0)
    (sky-eye-view--margins)
    (remove-hook 'window-configuration-change-hook #'sky-eye-view--margins t))))

(defun sky-eye-view-enter (buffer slice marks)
  "Turn on `sky-eye-view-mode' in BUFFER for SLICE with MARKS."
  (with-current-buffer buffer
    (setq sky-eye-view--slice slice
          sky-eye-view--marks marks
          sky-eye-view--folded t
          sky-eye-view--deleted-hidden sky-eye-view-hide-deleted)
    (sky-eye-view-mode 1)))

(provide 'sky-eye-view)
;;; sky-eye-view.el ends here
