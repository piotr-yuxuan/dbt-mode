;;; dbt-lsp-alone-live-test.el --- dbt-mode with dbt-lsp-plus alone, on a real dbt-oss  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: EUPL-1.2 OR GPL-3.0-or-later

;;; Commentary:

;; These tests run the real dbt-lsp-plus alone, as it runs for a dbt 2
;; that lacks dbt lsp, such as dbt-oss, on a copy of the fixture, through
;; lsp-mode, as a user's commands do.  They need DBT_MODE_TEST_DBT to name
;; such a dbt, and DBT_MODE_TEST_PROXY the executable of dbt-lsp-plus,
;; and skip otherwise.  The proxy answers from the files and from its own
;; `dbt parse', run offline; dbt-mode asks dbt itself for the rest.  The
;; test of the modes runs it in front of dbt lsp, with a dbt that runs
;; it, the proprietary build, and skips otherwise.

;;; Code:

(require 'dbt-mode-test-helpers)
;; lsp-mode loads its own modules, such as lsp-lens, by their autoloads.
(load "lsp-mode-autoloads" nil t)
(require 'dbt-lsp)
(require 'dbt-node)
(require 'dbt-cli)

(defconst dbt-test-alone-dbt (getenv "DBT_MODE_TEST_DBT")
  "The dbt 2 executable of the live tests, or nil.")

(defconst dbt-test-alone-proxy (let ((proxy (getenv "DBT_MODE_TEST_PROXY")))
                                 (and proxy (not (string-empty-p proxy)) (expand-file-name proxy)))
  "The executable of dbt-lsp-plus, or nil; an empty value is none.")

(defmacro dbt-test-with-proxy (root answer &rest body)
  "Run BODY in models/marts/orders.sql of a fresh project ROOT, with dbt-lsp-plus.
ANSWER, unquoted, is what the dbt of the tests must answer of `dbt lsp
--help', as `dbt-project-command-answer' says: `lacks', and dbt-lsp-plus
runs alone, or `yes', and it runs in front of dbt lsp; another answer
skips.  dbt-mode runs dbt-lsp-plus by that name, from `exec-path': a
directory of its own holds a link to `dbt-test-alone-proxy'.  The server
stops afterwards, and the buffers of rows, lineage and nodes are
killed."
  (declare (indent 2) (debug (symbolp symbolp body)))
  `(progn
     (unless dbt-test-alone-dbt (ert-skip "no dbt 2 executable"))
     (unless dbt-test-alone-proxy (ert-skip "no dbt-lsp-plus"))
     ;; The reasons that the Makefile allows: dbt Core or a dbt that does
     ;; not answer lacks no dbt lsp as dbt-oss does.
     (let ((answer (let ((dbt-executable dbt-test-alone-dbt)) (dbt-project-command-answer "lsp"))))
       (unless (eq answer ',answer)
         (ert-skip (if (eq answer 'yes) "this dbt runs dbt lsp" "no dbt lsp in this dbt"))))
     (let ((bin (make-temp-file "dbt-lsp-plus" t)))
       (make-symbolic-link dbt-test-alone-proxy (expand-file-name "dbt-lsp-plus" bin))
       (unwind-protect
           (dbt-test-with-project ,root
             (let ((dbt-executable dbt-test-alone-dbt)
                   (dbt-lsp-proxy t)
                   (exec-path (cons bin exec-path))
                   (dbt-lsp-arguments (list "--profiles-dir" ,root))
                   (process-environment (cons (concat "DBT_PROFILES_DIR=" ,root) process-environment))
                   (lsp-session-file (expand-file-name "lsp-session" temporary-file-directory))
                   (lsp-enable-file-watchers nil)
                   (lsp-restart 'ignore)
                   (lsp-keep-workspace-alive nil)
                   (lsp-auto-guess-root nil)
                   (lsp-client-packages nil))
               (unwind-protect
                   (save-window-excursion
                     (switch-to-buffer (dbt-test-visit ,root "models/marts/orders.sql"))
                     (dbt-lsp)
                     (dbt-test-wait (lambda () (eq 'initialized (lsp--workspace-status (dbt-lsp-workspace)))) 120)
                     ,@body)
                 (dolist (workspace (lsp--session-workspaces (lsp-session)))
                   (lsp-workspace-shutdown workspace))
                 (dolist (buffer (buffer-list))
                   (when (string-match-p "\\`\\*dbt \\(?:rows\\|lineage\\|node\\): " (buffer-name buffer))
                     (kill-buffer buffer))))))
         (delete-directory bin t)))))

(defmacro dbt-test-with-proxy-alone (root &rest body)
  "Run BODY as `dbt-test-with-proxy', with dbt-lsp-plus alone for a dbt that lacks dbt lsp."
  (declare (indent 1) (debug (symbolp body)))
  `(dbt-test-with-proxy ,root lacks ,@body))

(defun dbt-test-alone-parsed ()
  "Wait until dbt-lsp-plus has parsed the project, as nodeInfo answers then."
  (dbt-test-wait (lambda ()
                   (hash-table-p (ignore-errors
                                   (lsp-request "workspace/executeCommand"
                                                (list :command "dbt-lsp-plus.nodeInfo"
                                                      :arguments ["model.shop.stg_orders"])))))
                 240))

(ert-deftest dbt-lsp-alone-live-runs-the-proxy-alone ()
  "With dbt-oss and dbt-lsp-plus, dbt-mode starts the proxy, which runs alone and answers from its parse.
It lists its own commands, none of dbt lsp's; C-c C-o shows its node;
C-c C-g asks its call hierarchy, a level at a time; C-c C-q says that
dbt-oss cannot format."
  (dbt-test-with-proxy-alone root
    (let ((commands (append (lsp-get (lsp-get (lsp--workspace-server-capabilities (dbt-lsp-workspace))
                                              :executeCommandProvider)
                                     :commands)
                            nil)))
      (should (member "dbt-lsp-plus.nodeInfo" commands))
      (should-not (seq-filter (lambda (command) (string-prefix-p "dbt." command)) commands)))
    (dbt-test-alone-parsed)
    (dbt-test-goto "ref('stg_orders')" 6)
    (execute-kbd-macro (kbd "C-c C-o"))
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt node: model.shop.stg_orders*")))
      (should (string-search "from dbt-lsp-plus" (buffer-string))))
    ;; C-c C-o selects the node's buffer.
    (switch-to-buffer (get-file-buffer (expand-file-name "models/marts/orders.sql" root)))
    (execute-kbd-macro (kbd "C-c C-g RET"))
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: orders*")))
      (dbt-test-wait (lambda () (assoc "upstream" (dbt-test-lineage-rows))))
      (should (equal header-line-format " Lineage of orders, to depth 2"))
      (should (member '("upstream" "1" "model" "stg_orders" "models/staging/stg_orders.sql") (dbt-test-lineage-rows))))
    (switch-to-buffer (get-file-buffer (expand-file-name "models/marts/orders.sql" root)))
    (should (string-prefix-p "This dbt cannot format"
                             (cadr (should-error (execute-kbd-macro (kbd "C-c C-q")) :type 'user-error))))))

(defun dbt-test-alone-xref (keys)
  "Press KEYS, M-. or M-?, at point, and return what xref shows.
Each item is (FILE LINE COLUMN), FILE relative to the project's root,
LINE from 1 and COLUMN from 0."
  (let* ((root (dbt-project-root))
         (position (point))
         shown
         (xref-show-xrefs-function (lambda (fetcher _alist) (setq shown (funcall fetcher))))
         (xref-show-definitions-function xref-show-xrefs-function))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (goto-char position)
      (execute-kbd-macro (kbd keys)))
    (mapcar (lambda (item)
              (let ((location (xref-item-location item)))
                (list (file-relative-name (xref-location-group location) root)
                      (xref-location-line location) (xref-file-location-column location))))
            shown)))

(ert-deftest dbt-lsp-alone-live-answers-what-it-lists ()
  "With dbt-lsp-plus alone, M-. and M-? on what version 2 of its flag lists go to it, from SQL and YAML.
M-. on a ref in a model leads to the model's file; M-? on it lists its
uses, the model's own among them; M-. on a doc in YAML, a file that
lsp-mode does not serve, lands on the doc's name, where dbt-mode would
land at the start of its line."
  (dbt-test-with-proxy-alone root
    (dbt-test-alone-parsed)
    (dbt-test-goto "ref('stg_orders')" 6)
    (should (equal (dbt-test-alone-xref "M-.") '(("models/staging/stg_orders.sql" 1 0))))
    (should (assoc "models/marts/orders.sql" (dbt-test-alone-xref "M-?")))
    (with-current-buffer (dbt-test-visit root "models/staging/_staging.yml")
      (dbt-properties-mode-maybe)
      (dbt-test-goto "doc(\"order_status\")" 6)
      (should (equal (dbt-test-alone-xref "M-.") '(("models/docs.md" 1 8)))))))

(ert-deftest dbt-lsp-alone-live-shows-a-failed-test-of-a-build ()
  "With dbt-lsp-plus alone, a build that fails a test shows as a diagnostic at the test's YAML entry.
As plan 009's second criterion asks: the proxy reads the run's results
alone too.  Then C-c C-p on a model that the build made asks dbt show."
  (dbt-test-with-proxy-alone root
    (dbt-test-alone-parsed)
    ;; order_id 1 twice: the test unique of stg_orders fails.
    (write-region "1,3,2018-01-05,placed,500\n" nil (expand-file-name "seeds/raw_orders.csv" root) 'append)
    (dbt-cli-run "build")
    (dbt-test-wait (lambda () (let ((buffer (get-buffer "*dbt shop: build*")))
                                (and buffer (not (get-buffer-process buffer)))))
                   300)
    (should (equal (dbt-test-wait (lambda ()
                                    (let (found)
                                      (maphash (lambda (file diagnostics)
                                                 (when (string-suffix-p "/_staging.yml" file)
                                                   (dolist (diagnostic diagnostics)
                                                     (push (lsp-get (lsp-get (lsp-get diagnostic :range) :start) :line)
                                                           found))))
                                               (lsp-diagnostics t))
                                      found))
                                  60)
                   ;; The line of `- unique', from 0.
                   '(8)))
    (switch-to-buffer (dbt-test-visit root "models/staging/stg_orders.sql"))
    (execute-kbd-macro (kbd "C-c C-p"))
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt rows: stg_orders*")) 120)
      (should (dbt-test-wait (lambda () tabulated-list-entries) 120)))))

(ert-deftest dbt-lsp-proxy-live-takes-the-modes-dbt-mode-sends ()
  "In front of dbt lsp, dbt-lsp-plus answers as the modes and the backend that dbt-mode sends it say.
Without options, it leaves a SQL ref to dbt lsp, announces its symbols,
which dbt lsp 2.0.9 lacks, and lists dbt lsp's commands; with
textDocument/definition in ours and textDocument/documentSymbol in dbt,
it answers the ref, and announces no symbols; with `dbt-lsp-proxy-alone',
it runs alone, without dbt lsp's commands, and answers the ref.  M-. on
the ref then visits the model through dbt-lsp-plus.  Alone, a method in
dbt is not announced, since dbt-lsp-plus's plan 020: with
textDocument/documentSymbol in dbt, no symbols."
  (pcase-dolist (`(,modes ,alone ,ref ,symbols ,list-nodes)
                 '((nil nil nil t t)
                   ((("textDocument/definition" . ours) ("textDocument/documentSymbol" . dbt)) nil t nil t)
                   (nil t t t nil)
                   ((("textDocument/documentSymbol" . dbt)) t t nil nil)))
    (let ((dbt-lsp-proxy-modes modes)
          (dbt-lsp-proxy-alone alone))
      (dbt-test-with-proxy root yes
        (should (eq (and (dbt-lsp-proxy-answers-p :definition "ref") t) ref))
        (should (eq (and (dbt-lsp-symbols-p) t) symbols))
        (should (eq (and (dbt-lsp-command-p "dbt.listNodes") t) list-nodes))
        (when ref
          (dbt-test-goto "ref('stg_orders')" 6)
          (execute-kbd-macro (kbd "M-."))
          (should (equal (file-relative-name buffer-file-name root) "models/staging/stg_orders.sql")))))))

(ert-deftest dbt-lsp-proxy-live-asks-its-own-commands ()
  "In front of dbt lsp, dbt-lsp-plus lists its own compile and show, which dbt-mode asks and dbt lsp answers through it.
C-c C-v shows the compiled SQL of a model; C-c C-p on a region, its rows.
lsp-mode's own log of the messages tells what dbt-mode asked."
  (dbt-test-with-proxy root yes
    (should (equal (dbt-lsp-runs "dbt.compileFile") "dbt-lsp-plus.compile"))
    (should (equal (dbt-lsp-runs "dbt.show") "dbt-lsp-plus.show"))
    (let ((lsp-log-io t))
      (execute-kbd-macro (kbd "C-c C-v"))
      (with-current-buffer (dbt-test-wait (lambda () (get-file-buffer (expand-file-name "target/compiled/shop/models/marts/orders.sql"
                                                                                         root)))
                                          120)
        (should-not (string-match-p "{{" (buffer-string))))
      (write-region "select 1 as n\n" nil (expand-file-name "analyses/one.sql" root))
      (switch-to-buffer (dbt-test-visit root "analyses/one.sql"))
      (let ((transient-mark-mode t))
        (push-mark (point-min) t t)
        (goto-char (point-max))
        (execute-kbd-macro (kbd "C-c C-p")))
      (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt rows: one/query*")) 120)
        (should (equal (mapcar (lambda (entry) (append (cadr entry) nil)) tabulated-list-entries) '(("1"))))))
    (let ((log (mapconcat (lambda (buffer) (with-current-buffer buffer (buffer-string)))
                          (seq-filter (lambda (buffer) (string-prefix-p "*lsp-log" (buffer-name buffer))) (buffer-list))
                          "\n"))
          (asked (lambda (command) (format "\"command\": *\"%s\"" (regexp-quote command)))))
      (dolist (command '("dbt-lsp-plus.compile" "dbt-lsp-plus.show"))
        (should (string-match-p (funcall asked command) log)))
      (dolist (command '("dbt.compileFile" "dbt.show"))
        (should-not (string-match-p (funcall asked command) log))))))

(provide 'dbt-lsp-alone-live-test)
;;; dbt-lsp-alone-live-test.el ends here
