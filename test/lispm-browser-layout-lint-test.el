;;; lispm-browser-layout-lint-test.el --- Layout and autoload lint checks  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ryan.K
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Automated package-layout lint for `lispm-browser':
;; 1. Enforce `lisp/lispm-browser.el' as the sole entry file under `lisp/',
;;    zero loose `.el' files directly in `src/', and Emacs 31+ `package-vc'
;;    directory selection returning `lisp/'.
;; 2. Verify 1:1 parity between `;;;###autoload' definitions in `src/*/*.el'
;;    and top-level `;;;###autoload (autoload ...)' declarations in
;;    `lisp/lispm-browser.el'.
;; 3. Verify bare `emacs -Q -L lisp' loading and `package-quickstart' autoload
;;    activation without Makefile `-L src/*' flags.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'loaddefs-gen)
(require 'package)
(require 'package-vc)

(defconst lispm-browser-layout-lint--repo
  (directory-file-name
   (file-name-directory
    (directory-file-name
     (file-name-directory (or load-file-name buffer-file-name)))))
  "Repository root directory of `lispm-browser'.")

(defun lispm-browser-layout-lint--scan-nested-autoloads (src-dir)
  "Return sorted `(SYM FILE INTERACTIVE MACRO)' entries under SRC-DIR."
  (let (entries)
    (dolist (file (directory-files-recursively src-dir "\\.el\\'"))
      (let ((lib (file-name-base file)))
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (while (re-search-forward "^;;;###autoload[ \t]*$" nil t)
            (forward-line 1)
            (let* ((form (read (current-buffer)))
                   (head (car-safe form))
                   (sym (cadr form))
                   (is-macro (eq head 'defmacro))
                   (is-interactive
                    (and (not is-macro)
                         (cl-some (lambda (sub) (eq (car-safe sub) 'interactive))
                                  (cdddr form)))))
              (when (and (symbolp sym)
                         (memq head '(defun cl-defun defmacro cl-defmacro)))
                (push (list sym lib (and is-interactive t) (and is-macro t))
                      entries)))))))
    (sort entries (lambda (a b) (string< (symbol-name (car a)) (symbol-name (car b)))))))

(defun lispm-browser-layout-lint--scan-entry-autoloads (entry-file)
  "Return sorted `(SYM FILE INTERACTIVE MACRO)' entries declared in ENTRY-FILE."
  (let (entries)
    (with-temp-buffer
      (insert-file-contents entry-file)
      (goto-char (point-min))
      (while (re-search-forward "^;;;###autoload[ \t]+\\((autoload .+)\\)$" nil t)
        (let* ((form (car (read-from-string (match-string 1))))
               (sym (cadr (nth 1 form)))
               (lib (nth 2 form))
               (interactive (and (nth 4 form) t))
               (type-arg (nth 5 form))
               (is-macro (equal type-arg '(quote macro))))
          (push (list sym lib interactive is-macro (nth 3 form)) entries))))
    (sort entries (lambda (a b) (string< (symbol-name (car a)) (symbol-name (car b)))))))

(ert-deftest lispm-browser-layout-lint-directory-and-package-vc ()
  "`lisp/' holds only `lispm-browser.el', `src/' has no loose `.el', and `package-vc' picks `lisp/'."
  (let* ((repo lispm-browser-layout-lint--repo)
         (lisp-dir (expand-file-name "lisp" repo))
         (src-dir (expand-file-name "src" repo))
         (lisp-els (cl-remove-if
                    (lambda (f)
                      (member f '("lispm-browser-autoloads.el" "lispm-browser-pkg.el")))
                    (sort (directory-files lisp-dir nil "\\.el\\'") #'string<)))
         (src-loose-els (directory-files src-dir nil "\\.el\\'")))
    (should (equal lisp-els '("lispm-browser.el")))
    (should-not src-loose-els)
    (when (fboundp 'package-vc--checkout-dir)
      (let* ((desc (package-desc-create :name 'lispm-browser :dir repo))
             (selected (package-vc--checkout-dir desc t)))
        (should (equal (directory-file-name (expand-file-name selected))
                       (directory-file-name (expand-file-name lisp-dir))))))))

(ert-deftest lispm-browser-layout-lint-autoload-parity ()
  "`lisp/lispm-browser.el' autoloads match `src/*/*.el' `;;;###autoload' cookies 1:1."
  (let* ((repo lispm-browser-layout-lint--repo)
         (expected (lispm-browser-layout-lint--scan-nested-autoloads
                    (expand-file-name "src" repo)))
         (declared (lispm-browser-layout-lint--scan-entry-autoloads
                    (expand-file-name "lisp/lispm-browser.el" repo))))
    (should expected)
    (should (equal (mapcar (lambda (entry) (cl-subseq entry 0 4)) declared)
                   expected))
    (dolist (entry declared)
      (let ((doc (nth 4 entry)))
        (should (and (stringp doc) (not (string-empty-p (string-trim doc)))))))))

(ert-deftest lispm-browser-layout-lint-quickstart-and-isolated-load ()
  "Bare `-L lisp' and `package-quickstart' activation resolve all `src/*' layers and paths."
  (let* ((repo lispm-browser-layout-lint--repo)
         (lisp-dir (expand-file-name "lisp" repo))
         (src-dir (expand-file-name "src" repo))
         (emacs-exe (expand-file-name invocation-name invocation-directory))
         (tmp (make-temp-file "lispm-browser-lint-" t)))
    (unwind-protect
        (progn
          ;; 1. Bare `-L lisp -l lispm-browser' resolves all nested layers and repo dirs.
          (with-temp-buffer
            (let ((code (call-process
                         emacs-exe nil t nil
                         "-Q" "--batch" "-L" lisp-dir "-l" "lispm-browser"
                         "--eval"
                         "(progn (require (quote lispm-browser-places)) (require (quote lispm-browser-hints)) (require (quote lispm-browser-extensions)) (require (quote lispm-browser-proxy)) (when (and (file-directory-p lispm-browser-extensions-source-directory) (file-directory-p lispm-browser-skill-directory)) (princ \"ISOLATED_OK\")))")))
              (should (eql code 0))
              (should (string-match-p "ISOLATED_OK" (buffer-string)))))
          ;; 2. `loaddefs-generate' + `package-quickstart.el' exposes all autoloads before require.
          (let* ((pkg-root (expand-file-name "pkg" tmp))
                 (pkg-lisp (expand-file-name "lisp" pkg-root))
                 (pkg-autoloads (expand-file-name "lispm-browser-autoloads.el" pkg-lisp))
                 (qs-file (expand-file-name "package-quickstart.el" tmp)))
            (make-directory pkg-lisp t)
            (copy-file (expand-file-name "lispm-browser.el" lisp-dir)
                       (expand-file-name "lispm-browser.el" pkg-lisp) t)
            (copy-directory src-dir (expand-file-name "src" pkg-root) t t nil)
            (loaddefs-generate pkg-lisp pkg-autoloads)
            (with-temp-file qs-file
              (insert ";;; package-quickstart.el -*- lexical-binding: t; -*-\n")
              (insert (format "(let ((load-file-name %S))\n" pkg-autoloads))
              (insert-file-contents pkg-autoloads)
              (goto-char (point-max))
              (insert "\n)\n"))
            (with-temp-buffer
              (let ((code (call-process
                           emacs-exe nil t nil
                           "-Q" "--batch" "-L" pkg-lisp "-l" qs-file
                           "--eval"
                           "(progn (require (quote cl-lib)) (let ((syms (quote (lispm-browser-extensions lispm-browser-extensions-list lispm-browser-extensions-load-unpacked lispm-browser-extensions-press lispm-browser-extensions-store lispm-browser-set-proxy)))) (unless (cl-every (lambda (s) (eq (car-safe (symbol-function s)) (quote autoload))) syms) (error \"Missing autoloads\")) (autoload-do-load (symbol-function (quote lispm-browser-set-proxy))) (autoload-do-load (symbol-function (quote lispm-browser-extensions))) (when (cl-every (lambda (s) (and (fboundp s) (not (eq (car-safe (symbol-function s)) (quote autoload))))) syms) (princ \"QUICKSTART_OK\"))))")))
                (should (eql code 0))
                (should (string-match-p "QUICKSTART_OK" (buffer-string)))))))
      (delete-directory tmp t))))

(provide 'lispm-browser-layout-lint-test)
;;; lispm-browser-layout-lint-test.el ends here
