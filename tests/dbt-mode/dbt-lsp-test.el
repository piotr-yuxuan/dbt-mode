;;; dbt-lsp-test.el --- dbt-lsp.el with a scripted dbt lsp  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: EUPL-1.2 OR GPL-3.0-or-later

;;; Commentary:

;; These tests run the client through lsp-mode, as a user's commands do,
;; against tests/bin/fake_dbt_lsp.py, which tests/bin/dbt runs for `dbt
;; lsp'.  Each test gives the server its answers, which follow the shape
;; that dbt lsp 2.0.9 gives them, and reads what the client sent in the
;; server's log.  They need python3, and no dbt.

;;; Code:

(require 'dbt-mode-test-helpers)
;; lsp-mode loads its own modules, such as lsp-lens, by their autoloads.
(load "lsp-mode-autoloads" nil t)
(require 'dbt-lsp)
(require 'cl-lib)
(require 'ert-x)
(require 'json)

(defconst dbt-lsp-test-dbt (expand-file-name "bin/dbt" dbt-test-directory)
  "The stand-in for dbt, whose `dbt lsp' is the scripted server.")

(defvar dbt-lsp-test-log nil
  "The log of the scripted server of the running test.")

(defvar dbt-lsp-test-executable nil
  "The dbt of `dbt-lsp-test-with-server' when non-nil, rather than `dbt-lsp-test-dbt'.")

(defvar dbt-lsp-test-watch-files nil
  "Whether lsp-mode watches files in `dbt-lsp-test-with-server', which it does not by default.")

(defvar dbt-lsp-test-messages-start nil
  "Where the messages of the running test start in the *Messages* buffer.")

(defmacro dbt-lsp-test-with-server (root answers &rest body)
  "Run BODY in models/marts/orders.sql of a fresh project ROOT, with dbt lsp.
The server is the scripted one, and stops afterwards.  ANSWERS,
evaluated with ROOT bound, is an alist from a method, or from
\"workspace/executeCommand COMMAND\", to its answer, as `json-encode'
writes it.  The buffers of rows and lineage are killed afterwards."
  (declare (indent 2) (debug (symbolp form body)))
  (let ((answers-file (make-symbol "answers-file")))
    `(dbt-test-with-project ,root
       (let* ((,answers-file (make-temp-file "dbt-lsp-answers" nil ".json" (json-encode (or ,answers (make-hash-table)))))
              (dbt-lsp-test-log (make-temp-file "dbt-lsp-log"))
              (dbt-lsp-test-messages-start (with-current-buffer (messages-buffer) (point-max)))
              (process-environment (append (list (concat "DBT_MODE_FAKE_ANSWERS=" ,answers-file)
                                                 (concat "DBT_MODE_FAKE_LOG=" dbt-lsp-test-log))
                                           process-environment))
              (dbt-executable (or dbt-lsp-test-executable dbt-lsp-test-dbt))
              (lsp--session nil)
              (lsp-session-file (make-temp-name (expand-file-name "lsp-session" temporary-file-directory)))
              (lsp-enable-file-watchers dbt-lsp-test-watch-files)
              (lsp-restart 'ignore)
              (lsp-keep-workspace-alive nil)
              (lsp-auto-guess-root nil)
              (lsp-client-packages nil))
         (unwind-protect
             (progn
               (dbt-test-visit ,root "models/marts/orders.sql")
               (dbt-lsp)
               (dbt-test-wait (lambda () (eq 'initialized (lsp--workspace-status (dbt-lsp-workspace)))))
               ,@body)
           (dolist (workspace (lsp--session-workspaces (lsp-session)))
             (lsp-workspace-shutdown workspace))
           (dolist (buffer (buffer-list))
             (when (string-match-p "\\`\\*dbt \\(?:rows\\|lineage\\): " (buffer-name buffer))
               (kill-buffer buffer)))
           (delete-file ,answers-file)
           (delete-file dbt-lsp-test-log))))))

(defun dbt-lsp-test-received ()
  "Return what the scripted server received: its arguments, then each message."
  (with-temp-buffer
    (insert-file-contents dbt-lsp-test-log)
    (mapcar (lambda (line) (json-parse-string line :object-type 'plist :null-object nil))
            (split-string (buffer-string) "\n" t))))

(defun dbt-lsp-test-methods ()
  "Return the methods that the scripted server received, in order.
A command is shown as \"workspace/executeCommand COMMAND\"."
  (delq nil (mapcar (lambda (message)
                      (let ((method (plist-get message :method)))
                        (if (equal method "workspace/executeCommand")
                            (concat method " " (plist-get (plist-get message :params) :command))
                          method)))
                    (dbt-lsp-test-received))))

(defun dbt-lsp-test-message (regexp)
  "Wait until a message of the running test matches REGEXP, and return it."
  (dbt-test-wait (lambda ()
                   (with-current-buffer (messages-buffer)
                     (save-excursion
                       (goto-char dbt-lsp-test-messages-start)
                       (and (re-search-forward (concat "^.*" regexp ".*$") nil t)
                            (match-string 0)))))))

(defun dbt-lsp-test-rows (name)
  "Return the rows of the buffer of results NAME, once it shows them.
The buffer is killed, so that the next preview makes a new one."
  (let ((buffer (dbt-test-wait (lambda () (get-buffer (format "*dbt rows: %s*" name))))))
    (prog1 (with-current-buffer buffer
             (mapcar (lambda (entry) (append (cadr entry) nil)) tabulated-list-entries))
      (kill-buffer buffer))))

(ert-deftest dbt-lsp-loads-without-the-commands-of-dbt ()
  "The client of dbt lsp takes the preview limit from the project model.
So it does not load dbt-cli, with transient and compile."
  (with-temp-buffer
    (should (eq 0 (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                                "-Q" "--batch" "-L" (file-name-directory (locate-library "dbt-lsp"))
                                "--eval" "(load \"lsp-mode-autoloads\" nil t)" "-l" "dbt-lsp"
                                "--eval" "(princ (list (featurep 'dbt-cli) dbt-preview-limit))")))
    (should (equal (buffer-string) "(nil 50)"))))

(ert-deftest dbt-lsp-runs-the-server-on-the-project ()
  "The server runs on the root of the project, with the options of dbt-lsp."
  (let ((dbt-lsp-enable-linter t)
        (dbt-lsp-arguments '("--profiles-dir" "/profiles")))
    (dbt-lsp-test-with-server root nil
      (should (equal (plist-get (car (dbt-lsp-test-received)) :argv)
                     (vector "lsp" "--project-dir" (directory-file-name root)
                             "--lint-enabled" "true" "--profiles-dir" "/profiles"))))))

(ert-deftest dbt-lsp-runs-a-nested-project-on-itself ()
  "A project nested in another, as the integration tests of a package, has its server."
  (dbt-lsp-test-with-server root nil
    (let ((nested (expand-file-name "integration_tests/" root)))
      (make-directory (expand-file-name "models" nested) t)
      (with-temp-file (expand-file-name "dbt_project.yml" nested)
        (insert "name: 'shop_tests'\nprofile: 'shop'\n"))
      (with-temp-file (expand-file-name "packages.yml" nested)
        (insert "packages:\n  - local: ../\n"))
      (with-temp-file (expand-file-name "models/uses_shop.sql" nested)
        (insert "select * from {{ ref('orders') }}\n"))
      (with-current-buffer (dbt-test-visit nested "models/uses_shop.sql")
        (dbt-lsp)
        (dbt-test-wait (lambda () (eq 'initialized (lsp--workspace-status (dbt-lsp-workspace)))))
        (should (equal (cadr (member "--project-dir" (process-command (lsp--workspace-cmd-proc (dbt-lsp-workspace)))))
                       (directory-file-name nested)))
        (should (equal (lsp--workspace-root (dbt-lsp-workspace)) (lsp-f-canonical nested)))))))

(ert-deftest dbt-lsp-asks-a-nested-project-s-own-server ()
  "From a buffer that no server serves, as the lineage's, the server asked is the project's, not an enclosing project's.
A package's integration_tests is a project of its own."
  (dbt-lsp-test-with-server root nil
    (let ((nested (expand-file-name "integration_tests/" root)))
      (make-directory nested t)
      (with-temp-file (expand-file-name "dbt_project.yml" nested)
        (insert "name: 'shop_tests'\nprofile: 'shop'\n"))
      (with-temp-buffer
        (setq default-directory root)
        (should (eq (dbt-lsp--project-workspace) (with-current-buffer (get-file-buffer (expand-file-name "models/marts/orders.sql" root))
                                                    (dbt-lsp-workspace))))
        (setq default-directory nested)
        (should-not (dbt-lsp--project-workspace))
        (should-not (dbt-lsp-command-p "dbt.show"))))))

(ert-deftest dbt-lsp-runs-a-server-for-each-project-of-a-repository ()
  "Two dbt projects of a repository get a server each, though lsp-mode guesses roots."
  (dbt-lsp-test-with-server root nil
    (let ((default-directory root))
      (should (eq 0 (call-process "git" nil nil nil "init" "-q"))))
    (copy-directory dbt-test-fixture (expand-file-name "other/" root) nil nil t)
    (let ((first (dbt-lsp-workspace))
          (lsp-auto-guess-root t))
      (with-current-buffer (dbt-test-visit root "other/models/marts/orders.sql")
        (dbt-lsp)
        (dbt-test-wait (lambda () (eq 'initialized (lsp--workspace-status (dbt-lsp-workspace)))))
        (should-not (eq (dbt-lsp-workspace) first))
        (should (equal (cadr (member "--project-dir" (process-command (lsp--workspace-cmd-proc (dbt-lsp-workspace)))))
                       (expand-file-name "other" root)))))))

(defmacro dbt-lsp-test-with-dbt (dbt script &rest body)
  "Run BODY with DBT bound to a fresh executable that runs the shell SCRIPT.
SCRIPT runs with the variable LOG naming the file calls in its directory."
  (declare (indent 2) (debug (symbolp form body)))
  `(let* ((,dbt (expand-file-name "dbt" (make-temp-file "dbt-lsp-probe" t))))
     (unwind-protect
         (progn
           (with-temp-file ,dbt
             (insert "#!/bin/sh\nLOG=" (shell-quote-argument (expand-file-name "calls" (file-name-directory ,dbt)))
                     "\n" ,script "\n"))
           (set-file-modes ,dbt #o755)
           ,@body)
       (delete-directory (file-name-directory ,dbt) t))))

(ert-deftest dbt-lsp-asks-dbt-once-whether-it-runs-a-server ()
  "dbt is asked once whether it has `dbt lsp', even when it has not."
  (dbt-lsp-test-with-dbt dbt "echo \"$*\" >> \"$LOG\"; exit 2"
    (let ((dbt-executable dbt))
      (should-not (dbt-lsp-server-p))
      (should-not (dbt-lsp-server-p)))
    (should (equal (dbt-test-file-text (file-name-directory dbt) "calls") "lsp --help\n"))))

(ert-deftest dbt-lsp-asks-dbt-about-each-command ()
  "dbt is asked about each command apart: it may run dbt lsp and not dbt format, whichever is asked first."
  (dbt-lsp-test-with-dbt dbt "echo \"$*\" >> \"$LOG\"; [ \"$1 $2\" = \"lsp --help\" ]"
    (let ((dbt-executable dbt))
      (should-not (dbt-project-command-p "format"))
      (should (dbt-project-command-p "lsp"))
      (should-not (dbt-project-command-p "format")))
    (should (equal (dbt-test-file-text (file-name-directory dbt) "calls") "format --help\nlsp --help\n")))
  (dbt-lsp-test-with-dbt dbt "[ \"$1 $2\" = \"lsp --help\" ]"
    (let ((dbt-executable dbt))
      (should (dbt-project-command-p "lsp"))
      (should-not (dbt-project-command-p "format")))))

(ert-deftest dbt-lsp-asks-a-replaced-dbt-again ()
  "A dbt replaced in place, as an upgrade from dbt-oss is, or a link pointed at another dbt, as a new profile does, is asked again.
The two dbts that the link names have one modification time, as the
files of the Nix store do: only their true names tell them apart."
  (dbt-lsp-test-with-dbt dbt "exit 2"
    (let ((dbt-executable dbt))
      (should-not (dbt-project-command-p "format"))
      (with-temp-file dbt (insert "#!/bin/sh\nexit 0\n"))
      (set-file-modes dbt #o755)
      (set-file-times dbt (time-add (current-time) 10))
      (should (dbt-project-command-p "format")))
    (let* ((directory (file-name-directory dbt))
           (profile (expand-file-name "profile" directory))
           (dbt-executable (expand-file-name "bin/dbt" profile)))
      (dolist (build '(("proprietary" . 0) ("oss" . 2)))
        (let ((file (expand-file-name (format "%s/bin/dbt" (car build)) directory)))
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert (format "#!/bin/sh\nexit %d\n" (cdr build))))
          (set-file-modes file #o755)
          (set-file-times file 1)))
      (make-symbolic-link (expand-file-name "proprietary" directory) profile)
      (should (dbt-project-command-p "format"))
      (delete-file profile)
      (make-symbolic-link (expand-file-name "oss" directory) profile)
      (should-not (dbt-project-command-p "format")))))

(defun dbt-lsp-test-oss-script ()
  "Return a script of dbt that lacks dbt lsp, dbt format and dbt lint, as dbt-oss.
It refuses them as dbt 2 refuses a command it lacks, exit 2 and clap's
message, and runs the other commands as the fake dbt does."
  (concat "case \"$1\" in lsp|format|lint) echo \"error: unrecognized subcommand '$1'\" >&2; exit 2 ;; esac\n"
          "exec " (shell-quote-argument dbt-lsp-test-dbt) " \"$@\""))

(defmacro dbt-lsp-test-alone (root answers &rest body)
  "Run BODY as `dbt-lsp-test-with-server', with dbt-oss and dbt-lsp-plus alone.
The dbt is that of `dbt-lsp-test-oss-script'; `dbt-lsp-proxy' is on, and
the fake dbt-lsp-plus of tests/bin, found on `exec-path', runs the
scripted server alone, as dbt-lsp-plus runs for a dbt that lacks dbt
lsp."
  (declare (indent 2) (debug (symbolp form body)))
  (let ((dbt (make-symbol "dbt")))
    `(dbt-lsp-test-with-dbt ,dbt (dbt-lsp-test-oss-script)
       (let ((dbt-lsp-test-executable ,dbt)
             (dbt-lsp-proxy t)
             (exec-path (cons (file-name-directory dbt-lsp-test-dbt) exec-path)))
         (dbt-lsp-test-with-server ,root ,answers ,@body)))))

(defun dbt-lsp-test-initialization-options ()
  "Return the initializationOptions of each initialize that the scripted server received, in order.
An initialize without them gives :none."
  (mapcar (lambda (message)
            (let ((params (plist-get message :params)))
              (if (plist-member params :initializationOptions) (plist-get params :initializationOptions) :none)))
          (seq-filter (lambda (message) (equal (plist-get message :method) "initialize")) (dbt-lsp-test-received))))

(ert-deftest dbt-lsp-sends-dbt-lsp-plus-its-modes ()
  "dbt-mode sends dbt-lsp-plus the modes that its options set, in initialize, and only what they set.
Each mode goes by its name, under its method's full name, the first
entry of a method counting, as in an alist; with no option set, with
`dbt-lsp-proxy' off, or with no dbt-lsp-plus to run, none go.  The fake
dbt-lsp-plus passes initialize on as it came, so the scripted server
logs what dbt-mode sent."
  (let ((proxy (cons (file-name-directory dbt-lsp-test-dbt) exec-path)))
    (dolist (case `((nil nil t ,proxy :none)
                    (nil dbt t ,proxy (:dbtLspPlus (:defaultMode "dbt")))
                    ((("textDocument/hover" . ours)) nil nil ,proxy :none)
                    ((("textDocument/hover" . ours)) merge t ,(list exec-directory) :none)))
      (let ((dbt-lsp-proxy-modes (nth 0 case))
            (dbt-lsp-proxy-default-mode (nth 1 case))
            (dbt-lsp-proxy (nth 2 case))
            (exec-path (nth 3 case)))
        (dbt-lsp-test-with-server root nil
          (should (equal (dbt-lsp-test-initialization-options) (list (nth 4 case)))))))
    (let ((dbt-lsp-proxy-modes '(("textDocument/definition" . ours) ("textDocument/hover" . dbt)
                                 ("textDocument/definition" . merge)))
          (dbt-lsp-proxy-default-mode 'merge)
          (dbt-lsp-proxy t)
          (exec-path proxy))
      (dbt-lsp-test-with-server root nil
        (let* ((settings (plist-get (car (dbt-lsp-test-initialization-options)) :dbtLspPlus))
               (modes (plist-get settings :modes)))
          (should (equal (plist-get settings :defaultMode) "merge"))
          (should (= (length modes) 4))
          (should (equal (plist-get modes :textDocument/definition) "ours"))
          (should (equal (plist-get modes :textDocument/hover) "dbt")))))))

(ert-deftest dbt-lsp-sends-the-modes-of-each-start ()
  "A change of the modes reaches dbt-lsp-plus when the server next starts: M-x lsp-workspace-restart sends them."
  (let ((dbt-lsp-proxy-modes '(("textDocument/hover" . ours)))
        (dbt-lsp-proxy t)
        (exec-path (cons (file-name-directory dbt-lsp-test-dbt) exec-path)))
    (dbt-lsp-test-with-server root nil
      (setq dbt-lsp-proxy-modes '(("textDocument/hover" . merge)))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (execute-kbd-macro (kbd "M-x lsp-workspace-restart RET")))
      (dbt-test-wait (lambda () (= 2 (length (dbt-lsp-test-initialization-options)))))
      (should (equal (mapcar (lambda (options) (plist-get (plist-get (plist-get options :dbtLspPlus) :modes)
                                                          :textDocument/hover))
                             (dbt-lsp-test-initialization-options))
                     '("ours" "merge"))))))

(ert-deftest dbt-lsp-runs-dbt-lsp-plus-alone-when-asked ()
  "With `dbt-lsp-proxy-alone', dbt-lsp-plus runs alone, though the dbt runs dbt lsp: dbt lsp's commands are not the server's.
dbt-mode starts it with --backend never before `--', and dbt lsp's
arguments after it, for the proxy's own dbt.  With `dbt-lsp-proxy' off,
or with no dbt-lsp-plus to run, the option does nothing."
  (let ((dbt-lsp-proxy-alone t)
        (dbt-lsp-arguments '("--profiles-dir" "/profiles")))
    (let ((dbt-lsp-proxy t)
          (exec-path (cons (file-name-directory dbt-lsp-test-dbt) exec-path)))
      (dbt-lsp-test-with-server root nil
        (should-not (dbt-lsp-command-p "dbt.listNodes"))
        (let ((argv (append (plist-get (car (dbt-lsp-test-received)) :argv) nil)))
          (should-not (member "--backend" argv))
          (should (equal (last argv 2) '("--profiles-dir" "/profiles"))))))
    (dolist (case `((nil ,(cons (file-name-directory dbt-lsp-test-dbt) exec-path)) (t ,(list exec-directory))))
      (let ((dbt-lsp-proxy (nth 0 case))
            (exec-path (nth 1 case)))
        (dbt-lsp-test-with-server root nil
          (should (dbt-lsp-command-p "dbt.listNodes"))
          (should-not (member "--backend" (append (plist-get (car (dbt-lsp-test-received)) :argv) nil))))))))

(ert-deftest dbt-lsp-starts-nothing-with-a-dbt-without-a-server ()
  "With a dbt that runs no dbt lsp, the hook starts nothing, which lsp-mode would warn about, and M-x dbt-lsp says why.
That is dbt-oss without dbt-lsp-plus, or with `dbt-lsp-proxy' on but no
dbt-lsp-plus to run, which the message names; a dbt Core 1.x, which
refuses dbt lsp otherwise than dbt 2 does, even with dbt-lsp-plus; and
no dbt at all."
  (dbt-test-with-project root
    (save-window-excursion
      (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
      (let* ((message "This dbt runs no dbt lsp: only the proprietary build of dbt 2 does, or dbt-lsp-plus, with dbt-lsp-proxy on, for dbt-oss")
             (proxy (file-name-directory dbt-lsp-test-dbt)))
        ;; No dbt-lsp-plus on an `exec-path' of Emacs's own programs only.
        (dolist (case `((,(dbt-lsp-test-oss-script) nil ,(cons proxy exec-path) ,message)
                        (,(dbt-lsp-test-oss-script) t ,(list exec-directory)
                         "No dbt-lsp-plus on exec-path, which runs alone for this dbt")
                        ("echo \"Error: No such command 'lsp'.\" >&2; exit 2" t ,(cons proxy exec-path) ,message)))
          (dbt-lsp-test-with-dbt dbt (nth 0 case)
            (let ((dbt-executable dbt)
                  (dbt-lsp-proxy (nth 1 case))
                  (exec-path (nth 2 case)))
              (dbt-lsp-deferred)
              (should-not (bound-and-true-p lsp--buffer-deferred))
              (should (equal (cadr (should-error (execute-kbd-macro (kbd "M-x dbt-lsp RET")) :type 'user-error))
                             (nth 3 case)))
              (should-not (dbt-lsp-workspace)))))
        (let ((dbt-executable "no-such-dbt")
              (dbt-lsp-proxy t)
              (exec-path (cons proxy exec-path)))
          (dbt-lsp-deferred)
          (should-not (bound-and-true-p lsp--buffer-deferred)))))))

(ert-deftest dbt-lsp-starts-dbt-lsp-plus-alone-for-dbt-oss ()
  "With dbt-oss and `dbt-lsp-proxy' on, dbt-mode starts dbt-lsp-plus, which runs alone.
The hook defers the start; M-x dbt-lsp starts it, with the same command
line as through dbt lsp, and the server lists none of dbt lsp's
commands."
  (dbt-lsp-test-with-dbt dbt (dbt-lsp-test-oss-script)
    (dbt-test-with-project root
      (let* ((dbt-executable dbt)
             (dbt-lsp-proxy t)
             (exec-path (cons (file-name-directory dbt-lsp-test-dbt) exec-path))
             (lsp--session nil)
             (lsp-session-file (make-temp-name (expand-file-name "lsp-session" temporary-file-directory)))
             (buffer (dbt-test-visit root "models/marts/orders.sql")))
        (unwind-protect
            (with-current-buffer buffer
              (dbt-lsp-deferred)
              (should lsp--buffer-deferred))
          (kill-buffer buffer)))))
  (dbt-lsp-test-alone root nil
    (should (equal (seq-take (process-command (lsp--workspace-cmd-proc (dbt-lsp-workspace))) 5)
                   (list "dbt-lsp-plus" "--" dbt-executable "lsp" "--project-dir")))
    (should (equal (lsp-get (lsp-get (lsp--workspace-server-capabilities (dbt-lsp-workspace)) :executeCommandProvider)
                            :commands)
                   ["dbt-lsp-plus.nodeInfo"]))))

(defun dbt-lsp-test-dbt-lsp-commands ()
  "Return the commands of dbt lsp that the scripted server was asked, as dbt.show."
  (seq-filter (lambda (method) (string-prefix-p "workspace/executeCommand dbt." method)) (dbt-lsp-test-methods)))

(ert-deftest dbt-lsp-alone-leaves-dbt-lsp-s-commands-to-dbt ()
  "With dbt-lsp-plus alone, the rows, a CTE's rows and the compiled SQL come from dbt, as without a server.
dbt-lsp-plus alone lists none of dbt lsp's commands, and fails them: C-c
C-p runs dbt show, on the model or the CTE's Jinja; C-c C-v asks for a
dbt compile first."
  (let ((process-environment (cons "FAKE_DBT_SUCCEED=1" process-environment)))
    (dbt-lsp-test-alone root nil
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (execute-kbd-macro (kbd "C-c C-p"))
        (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders*")))
        (dbt-test-goto "select * from {{ ref('stg_customers')")
        (execute-kbd-macro (kbd "C-u C-c C-p"))
        (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders/customers*")))
        (should (equal (cadr (should-error (execute-kbd-macro (kbd "C-c C-v")) :type 'user-error))
                       "Not compiled yet: run dbt compile, or start dbt lsp")))
      (should-not (dbt-lsp-test-dbt-lsp-commands))
      (dolist (name '("*dbt rows: orders*" "*dbt rows: orders/customers*"))
        (kill-buffer name)))))

(ert-deftest dbt-lsp-asks-dbt-lsp-plus-s-commands-before-dbt-lsp-s ()
  "Where dbt-lsp-plus lists its own commands, the rows, a CTE's rows, the compiled SQL and the lineage ask them, not dbt lsp's.
dbt-lsp-plus.show, .compile and .nodes answer in dbt lsp's shapes, from
dbt lsp when it runs; dbt lsp's own commands stay listed beside them."
  (dbt-lsp-test-with-server root
      `(("$commands" . ["dbt-lsp-plus.compile" "dbt-lsp-plus.show" "dbt-lsp-plus.nodes"])
        ("workspace/executeCommand dbt-lsp-plus.compile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))
         :error nil)
        ("workspace/executeCommand dbt-lsp-plus.show" :columns ["a"] :data [(:a "1")] :error nil)
        ("workspace/executeCommand dbt-lsp-plus.nodes"
         :nodes [(:unique_id "seed.shop.raw_orders" :name "raw_orders" :resource_type "seed"
                             :package_name "shop" :original_file_path "seeds/raw_orders.csv"
                             :depends_on (:nodes []))
                 (:unique_id "model.shop.stg_orders" :name "stg_orders" :resource_type "model"
                             :package_name "shop" :original_file_path "models/staging/stg_orders.sql"
                             :depends_on (:nodes ["seed.shop.raw_orders"]))]
         :error nil))
    (make-directory (expand-file-name "target/compiled/shop/models/marts/" root) t)
    (with-temp-file (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)
      (insert "with customers as (\n    select 1 as a\n)\nselect * from customers\n"))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (execute-kbd-macro (kbd "C-c C-p"))
      (should (equal (dbt-lsp-test-rows "orders") '(("1"))))
      (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
      (dbt-test-goto "select * from {{ ref('stg_customers')")
      (execute-kbd-macro (kbd "C-u C-c C-p"))
      (should (equal (dbt-lsp-test-rows "orders/customers") '(("1"))))
      (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
      (execute-kbd-macro (kbd "C-c C-v"))
      (dbt-test-wait (lambda () (get-file-buffer (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))))
      (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
      (execute-kbd-macro (kbd "C-c C-g stg_orders RET")))
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*")))
      (should (member '("upstream" "1" "seed" "raw_orders" "seeds/raw_orders.csv") (dbt-test-lineage-rows)))
      (kill-buffer))
    (should-not (dbt-lsp-test-dbt-lsp-commands))
    (dolist (command '("show" "compile" "nodes"))
      (should (member (concat "workspace/executeCommand dbt-lsp-plus." command) (dbt-lsp-test-methods))))
    (should (equal (dbt-lsp-runs "dbt.compileFile") "dbt-lsp-plus.compile"))))

(ert-deftest dbt-lsp-alone-asks-dbt-lsp-plus-none-of-dbt-s-commands ()
  "With dbt-lsp-plus alone, listing its compile and nodes, dbt-mode asks neither, and runs dbt itself as without a server.
Alone, they run dbt's CLI, which dbt-mode runs itself: C-c C-v reads
what dbt compile wrote, C-c C-p and a CTE's rows run dbt show."
  (let ((process-environment (cons "FAKE_DBT_SUCCEED=1" process-environment)))
    (dbt-lsp-test-alone root
        '(("$capabilities"
           . (:executeCommandProvider
              (:commands ["dbt-lsp-plus.nodeInfo" "dbt-lsp-plus.compile" "dbt-lsp-plus.nodes"]))))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (should (equal (cadr (should-error (execute-kbd-macro (kbd "C-c C-v")) :type 'user-error))
                       "Not compiled yet: run dbt compile, or start dbt lsp"))
        (execute-kbd-macro (kbd "C-c C-p"))
        (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders*")))
        (dbt-test-goto "select * from {{ ref('stg_customers')")
        (execute-kbd-macro (kbd "C-u C-c C-p"))
        (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders/customers*"))))
      (should-not (seq-filter (lambda (method) (string-prefix-p "workspace/executeCommand dbt" method))
                              (dbt-lsp-test-methods)))
      (should (equal (mapcar #'dbt-lsp-runs '("dbt.compileFile" "dbt.show" "dbt.listNodes"))
                     '("dbt.compileFile" "dbt.show" "dbt.listNodes")))
      (dolist (name '("*dbt rows: orders*" "*dbt rows: orders/customers*"))
        (kill-buffer name)))))

(ert-deftest dbt-lsp-asks-dbt-lsp-s-show-where-dbt-lsp-plus-lists-none ()
  "Where dbt-lsp-plus lists its compile and nodes but not its show, C-c C-p asks dbt lsp's dbt.show."
  (dbt-lsp-test-with-server root
      '(("$commands" . ["dbt-lsp-plus.compile" "dbt-lsp-plus.nodes"])
        ("workspace/executeCommand dbt.show" :columns ["a"] :data [(:a "1")] :error nil))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (execute-kbd-macro (kbd "C-c C-p")))
    (should (equal (dbt-lsp-test-rows "orders") '(("1"))))
    (should (member "workspace/executeCommand dbt.show" (dbt-lsp-test-methods)))))

(ert-deftest dbt-lsp-says-a-failed-command-of-dbt-lsp-plus ()
  "A failure of a command of dbt-lsp-plus, its error set and the rest null, is said, naming it; nothing shows.
The rows, the compiled SQL and the lineage stop there, as after a
failure of dbt lsp's own."
  (dolist (case '(("show" "C-c C-p" (:columns nil :data nil))
                  ("compile" "C-c C-v" (:file_uri nil))
                  ("nodes" "C-c C-g stg_orders RET" (:nodes []))))
    (dbt-lsp-test-with-server root
        `(("$commands" . [,(concat "dbt-lsp-plus." (nth 0 case))])
          (,(concat "workspace/executeCommand dbt-lsp-plus." (nth 0 case)) ,@(nth 2 case) :error "it broke"))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (execute-kbd-macro (kbd (nth 1 case))))
      (dbt-test-wait (lambda () (with-current-buffer (messages-buffer)
                                  (save-excursion
                                    (goto-char (point-max))
                                    (search-backward (format "dbt lsp: dbt-lsp-plus.%s failed: it broke" (nth 0 case))
                                                     dbt-lsp-test-messages-start t)))))
      (should-not (get-buffer "*dbt rows: orders*"))
      (should-not (get-buffer "*dbt lineage: stg_orders*")))))

(ert-deftest dbt-lsp-alone-lineage-falls-back-to-the-files ()
  "With dbt-lsp-plus alone, C-c C-g asks its call hierarchy; for a node it has no item of, the calls of the files.
dbt-lsp-plus alone lists no dbt.listNodes, which dbt lsp alone answers."
  (dbt-lsp-test-alone root (dbt-lsp-test-hierarchy root)
    (dbt-lineage "stg_orders")
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*")))
      (dbt-test-wait (lambda () (assoc "upstream" (dbt-test-lineage-rows))))
      ;; Asked a level at a time, as only the hierarchy is.
      (should (equal header-line-format " Lineage of stg_orders, to depth 2"))
      (kill-buffer)))
  (dbt-lsp-test-alone root '(("textDocument/prepareCallHierarchy" . []))
    (dbt-lineage "stg_orders")
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*")))
      (should (member '("upstream" "1" "seed" "raw_orders" "seeds/raw_orders.csv") (dbt-test-lineage-rows)))
      (kill-buffer))
    (should-not (dbt-lsp-test-dbt-lsp-commands))))

(ert-deftest dbt-lsp-alone-leaves-xref-and-eldoc-to-dbt-mode ()
  "With dbt-lsp-plus alone, M-. and M-? stay dbt-mode's where dbt lsp would answer, and eldoc speaks.
dbt-lsp-plus alone fails references on a column, which it does not
claim, and hovers only once it has an index; a source is the proxy's,
where it says it answers it."
  (dbt-lsp-test-alone root nil
    (dbt-test-goto "customers.first_name")
    (should (eq (xref-find-backend) 'dbt))
    (make-directory (expand-file-name "target" root))
    (write-region (concat "{\"nodes\": {\"model.shop.stg_orders\": {\"name\": \"stg_orders\","
                          " \"resource_type\": \"model\", \"package_name\": \"shop\","
                          " \"relation_name\": \"\\\"shop\\\".\\\"main\\\".\\\"stg_orders\\\"\","
                          " \"config\": {\"materialized\": \"view\"}}}}")
                  nil (expand-file-name "target/manifest.json" root))
    (dbt-project-manifest-node (expand-file-name "target/manifest.json" root) "model.shop.stg_orders")
    (dbt-test-goto "stg_orders')")
    (let ((said nil))
      (dbt-node-eldoc (lambda (text &rest _) (setq said text)))
      (should (string-search "view" said)))
    (goto-char (point-max))
    (insert "\n{{ source('raw', 'raw_orders') }}")
    (dbt-test-goto "raw_orders')")
    (should (dbt-mode--proxy-position :references (xref-backend-identifier-at-point 'dbt)))))

(ert-deftest dbt-lsp-alone-refuses-what-only-dbt-lsp-does ()
  "With dbt-lsp-plus alone, C-c C-q asks dbt format, which dbt-oss lacks; renaming a model and fixing lint issues say that no dbt lsp runs.
dbt-lsp-plus alone announces no formatting, no code action and no
rename of files, which dbt lsp does."
  (dbt-lsp-test-alone root nil
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (should (string-prefix-p "This dbt cannot format"
                               (cadr (should-error (execute-kbd-macro (kbd "C-c C-q")) :type 'user-error))))
      (should (equal (cadr (should-error (execute-kbd-macro (kbd "M-x dbt-lsp-rename-model RET RET")) :type 'user-error))
                     "No dbt lsp runs in this buffer"))
      (should (equal (cadr (should-error (execute-kbd-macro (kbd "M-x dbt-lsp-fix-all RET")) :type 'user-error))
                     "No dbt lsp runs in this buffer")))
    (should-not (seq-intersection '("textDocument/formatting" "textDocument/codeAction" "workspace/willRenameFiles")
                                  (dbt-lsp-test-methods)))))

(ert-deftest dbt-lsp-defers-the-server-of-a-dbt-that-has-one ()
  "With a dbt that runs dbt lsp, the hook defers the start of its server until the buffer shows."
  (dbt-lsp-test-with-dbt dbt "[ \"$1 $2\" = \"lsp --help\" ]"
    (dbt-test-with-project root
      (let* ((dbt-executable dbt)
             (lsp--session nil)
             (lsp-session-file (make-temp-name (expand-file-name "lsp-session" temporary-file-directory)))
             (buffer (dbt-test-visit root "models/marts/orders.sql")))
        (unwind-protect
            (with-current-buffer buffer
              (dbt-lsp-deferred)
              (should lsp--buffer-deferred))
          ;; Its start, once Emacs is idle, finds the buffer gone.
          (kill-buffer buffer))))))

(ert-deftest dbt-lsp-gives-up-on-a-dbt-that-does-not-answer ()
  "A dbt that does not say in time whether it has `dbt lsp' runs no server."
  (dbt-lsp-test-with-dbt dbt "exec sleep 20"
    (let ((dbt-executable dbt)
          (dbt-project--probe-seconds 1)
          (start (float-time)))
      (should-not (dbt-lsp-server-p))
      (should (< (- (float-time) start) 5)))))

(ert-deftest dbt-lsp-asks-again-a-dbt-that-did-not-answer ()
  "C-c C-q says that dbt did not answer in time whether it formats, and asks again at the next press, which then formats.
The question's message says so too, and what asks again."
  (dbt-lsp-test-with-dbt dbt (concat "case \"$1 $2\" in\n"
                                     "  \"format --help\") [ -e \"$LOG\" ] && exit 0; echo asked > \"$LOG\"; exec sleep 20 ;;\n"
                                     "  \"lsp --help\") exit 2 ;;\n"
                                     "esac\n"
                                     "exec " (shell-quote-argument (expand-file-name "bin/dbt" dbt-test-directory))
                                     " \"$@\"")
    (dbt-test-with-project root
      (save-window-excursion
        (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
        (let ((dbt-executable dbt)
              (dbt-project--probe-seconds 1)
              (process-environment (cons "FAKE_DBT_SUCCEED=1" process-environment))
              (start (with-current-buffer (messages-buffer) (point-max))))
          (should (equal (cadr (should-error (execute-kbd-macro (kbd "C-c C-q")) :type 'user-error))
                         "dbt did not answer dbt format --help in time: M-x dbt-format-buffer asks again"))
          (should (string-search "dbt did not answer dbt format --help within 1 s: M-x dbt-format-buffer or M-x dbt-lsp asks again"
                                 (with-current-buffer (messages-buffer) (buffer-substring start (point-max)))))
          (execute-kbd-macro (kbd "C-c C-q"))
          (dbt-test-wait (lambda () (string-prefix-p "-- formatted\n" (buffer-string)))))))))

(ert-deftest dbt-lsp-keeps-the-timeout-of-a-dbt-that-hangs ()
  "A dbt that hangs when asked whether it formats costs its wait once: neither format on save, nor its saves, nor dispatch asks again.
None says that it cannot format; dispatch says that it did not answer.
C-c C-q asks again whether it formats, but not whether it runs a
server, which the next file opened would wait for again."
  (dbt-lsp-test-with-dbt dbt "echo \"$*\" >> \"$LOG\"; exec sleep 20"
    (dbt-test-with-project root
      (save-window-excursion
        (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
        (let ((dbt-executable dbt)
              (dbt-project--probe-seconds 1)
              (dbt-mode--told-cannot-format nil)
              (start (with-current-buffer (messages-buffer) (point-max))))
          (dbt-format-on-save-mode 1)
          (dotimes (_ 2)
            (goto-char (point-min))
            (insert "-- edited\n")
            (let ((before (float-time)))
              (execute-kbd-macro (kbd "C-x C-s"))
              (should (< (- (float-time) before) 0.5))))
          (execute-kbd-macro (kbd "C-c C-d"))
          (let ((menu (with-current-buffer " *transient*" (buffer-string))))
            (execute-kbd-macro (kbd "C-g"))
            (should (string-search "= format (dbt did not answer)" menu))
            (should (string-search "L lint (dbt did not answer)" menu)))
          (should-not (string-search "cannot format" (with-current-buffer (messages-buffer)
                                                       (buffer-substring start (point-max)))))
          (should-not dbt-mode--told-cannot-format)
          (should-not (dbt-lsp-server-p))
          (should-error (execute-kbd-macro (kbd "C-c C-q")) :type 'user-error)
          (should-not (dbt-lsp-server-p)))))
    (should (equal (dbt-test-file-text (file-name-directory dbt) "calls")
                   "format --help\nlsp --help\nformat --help\n"))))

(ert-deftest dbt-lsp-asks-again-from-its-command ()
  "M-x dbt-lsp asks again a dbt that did not answer in time whether it runs a server, and says that it did not answer."
  (dbt-lsp-test-with-dbt dbt "echo \"$*\" >> \"$LOG\"; exec sleep 20"
    (dbt-test-with-project root
      (save-window-excursion
        (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
        (let ((dbt-executable dbt)
              (dbt-project--probe-seconds 1))
          (should-not (dbt-lsp-server-p))
          (should (equal (cadr (should-error (execute-kbd-macro (kbd "M-x dbt-lsp RET")) :type 'user-error))
                         "dbt did not answer dbt lsp --help in time: M-x dbt-lsp asks again")))))
    (should (equal (dbt-test-file-text (file-name-directory dbt) "calls") "lsp --help\nlsp --help\n"))))

(ert-deftest dbt-lsp-stops-asking-a-dbt-on-a-quit ()
  "A quit while dbt is asked whether it runs a command, as C-g in the first dispatch menu, stops the dbt it started."
  (dbt-lsp-test-with-dbt dbt "exec sleep 20"
    (let ((dbt-executable dbt)
          (timer (run-at-time 0.5 nil (lambda () (setq quit-flag t)))))
      (unwind-protect
          (should (eq (condition-case nil
                          (progn (dbt-project-command-p "lint") 'answered)
                        (quit 'quit))
                      'quit))
        (cancel-timer timer))
      (should-not (seq-find (lambda (process) (string-prefix-p "dbt lint --help" (process-name process)))
                            (process-list))))))

(ert-deftest dbt-lsp-formats-nothing-with-a-dbt-that-cannot ()
  "With a dbt that runs neither dbt lsp nor dbt format, such as dbt-oss, C-c C-q saves, then says it cannot format.
A save in `dbt-format-on-save-mode' stays as it is, with no message.
dbt is only asked whether it runs dbt format, once."
  (dbt-lsp-test-with-dbt dbt "echo \"$*\" >> \"$LOG\"; exit 2"
    (dbt-test-with-project root
      (save-window-excursion
        (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
        (let ((dbt-executable dbt))
          (goto-char (point-min))
          (insert "-- edited\n")
          (should (equal (cadr (should-error (execute-kbd-macro (kbd "C-c C-q")) :type 'user-error))
                         (concat "This dbt cannot format: it has no dbt format, which the proprietary build of dbt 2 runs"
                                 " (on dbt-oss, dbt system upgrade-distribution installs it)")))
          (should-not (buffer-modified-p))
          (goto-char (point-min))
          (insert "-- edited again\n")
          (dbt-format-on-save-mode 1)
          (let ((start (with-current-buffer (messages-buffer) (point-max))))
            (execute-kbd-macro (kbd "C-x C-s"))
            (should-not (string-search "format" (with-current-buffer (messages-buffer)
                                                  (buffer-substring start (point-max))))))
          (should (equal (dbt-test-file-text root "models/marts/orders.sql") (buffer-string))))))
    (should (equal (dbt-test-file-text (file-name-directory dbt) "calls") "format --help\n"))))

(ert-deftest dbt-lsp-says-once-that-format-on-save-cannot-format ()
  "With a dbt that cannot format, turning dbt-format-on-save-mode on says that saves stay as they are, once for that dbt.
From Lisp, as from `dbt-mode-hook', as by M-x.  Turning it off, on
again or on in another buffer says nothing; another dbt that cannot
format is told again; dbt 2's proprietary build is not, nor is the
lack of any dbt, which each save then says."
  (dbt-lsp-test-with-dbt dbt "exit 2"
    ;; dbt-oss, which refuses dbt format as dbt 2 does.
    (dbt-lsp-test-with-dbt other (dbt-lsp-test-oss-script)
      (dbt-test-with-project root
        (save-window-excursion
          (let ((dbt-mode--told-cannot-format nil)
                (said (lambda (keys)
                        (let ((start (with-current-buffer (messages-buffer)
                                       ;; A mark, as *Messages* folds a message that
                                       ;; repeats the last one into "[2 times]".
                                       (let ((inhibit-read-only t))
                                         (goto-char (point-max))
                                         (insert "--\n"))
                                       (point-max))))
                          (if keys (execute-kbd-macro (kbd keys)) (dbt-format-on-save-mode 1))
                          (string-search (concat "This dbt cannot format, so saves stay as they are: dbt format comes"
                                                 " with the proprietary build of dbt 2 (on dbt-oss, dbt system"
                                                 " upgrade-distribution installs it)")
                                         (with-current-buffer (messages-buffer)
                                           (buffer-substring start (point-max))))))))
            (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
            (let ((dbt-executable dbt))
              (should (funcall said nil))
              (should dbt-format-on-save-mode)
              (should-not (funcall said "M-x dbt-format-on-save-mode RET"))
              (should-not dbt-format-on-save-mode)
              (should-not (funcall said "M-x dbt-format-on-save-mode RET"))
              (should dbt-format-on-save-mode)
              (switch-to-buffer (dbt-test-visit root "models/marts/customers.sql"))
              (should-not (funcall said nil)))
            (dolist (case `((,other . t) (,dbt-lsp-test-dbt) (,(expand-file-name "no-dbt" root))))
              (let ((dbt-executable (car case)))
                (dbt-format-on-save-mode -1)
                (should (eq (and (funcall said "M-x dbt-format-on-save-mode RET") t) (cdr case)))))
            ;; One name, two executables, as per-project paths give them.
            (let ((dbt-mode--told-cannot-format nil)
                  (dbt-executable "dbt"))
              (dolist (directory (list (file-name-directory dbt) (file-name-directory other)))
                (let ((exec-path (list directory)))
                  (dbt-format-on-save-mode -1)
                  (should (funcall said nil)))))))))))

(ert-deftest dbt-lsp-dispatch-runs-only-what-this-dbt-has ()
  "With a dbt that cannot format, such as dbt-oss, dispatch shows lint and format inapt, says why, and runs neither.
dbt-oss answers `dbt lint --help', as this stand-in does, though its
lint only says that it needs the proprietary build.  With dbt 2's
proprietary build, both run, labelled as usual."
  (dbt-lsp-test-with-dbt dbt (format "case \"$1 $2\" in \"format --help\" | \"lsp --help\") exit 2 ;; esac\nexec %s \"$@\""
                                     (shell-quote-argument dbt-lsp-test-dbt))
    (dbt-test-with-project root
      (save-window-excursion
        (switch-to-buffer (dbt-test-visit root "models/marts/orders.sql"))
        (pcase-dolist (`(,executable ,runs) `((,dbt nil) (,dbt-lsp-test-dbt t)))
          (let ((dbt-executable executable))
            (execute-kbd-macro (kbd "C-c C-d"))
            (let ((menu (with-current-buffer " *transient*" (buffer-string))))
              (execute-kbd-macro (kbd "C-g"))
              (dolist (label '("L lint" "= format"))
                (should (string-search label menu))
                (should (eq (and (string-search (concat label " (proprietary dbt 2 only)") menu) t) (not runs)))))
            (dolist (command '(("L" . "lint") ("=" . "format")))
              (let ((buffer (format "*dbt shop: %s*" (cdr command))))
                (when (get-buffer buffer)
                  (kill-buffer buffer))
                (let ((start (with-current-buffer (messages-buffer) (point-max))))
                  (execute-kbd-macro (kbd (concat "C-c C-d " (car command))))
                  (should (eq (and (get-buffer buffer) t) runs))
                  (unless runs
                    ;; An inapt command leaves the menu open.
                    (should (string-search "Inapt command" (with-current-buffer (messages-buffer)
                                                             (buffer-substring start (point-max)))))
                    (execute-kbd-macro (kbd "C-g"))
                    (should-not (transient-active-prefix))))
                (when runs
                  (with-current-buffer buffer
                    (dbt-test-wait (lambda () (not (get-buffer-process (current-buffer)))))
                    (should (string-match-p (format "^arguments: %s " (cdr command)) (buffer-string))))
                  (kill-buffer buffer))))))))))

(ert-deftest dbt-lsp-adds-a-folder-only-for-a-server ()
  "The root of the project becomes a folder of the lsp session only if dbt runs a server.
The session persists its folders, so it would keep one it cannot use."
  (dbt-test-with-project root
    (let ((lsp--session nil)
          (lsp-session-file (make-temp-name (expand-file-name "lsp-session" temporary-file-directory))))
      (dbt-test-visit root "models/marts/orders.sql")
      (let ((dbt-executable (expand-file-name "no-dbt" root)))
        (dbt-lsp-add-project-folder))
      (should-not (lsp-session-folders (lsp-session)))
      (let ((dbt-executable dbt-lsp-test-dbt))
        (dbt-lsp-add-project-folder))
      (should (equal (lsp-session-folders (lsp-session)) (list (lsp-f-canonical root)))))))

(ert-deftest dbt-lsp-hides-formatting-from-lsp-mode ()
  "lsp-mode does not format by itself, as the server formats the file on disk.
Its one code action, which fixes and formats, is hidden too."
  (dbt-lsp-test-with-server root nil
    (should (lsp-feature? "textDocument/hover"))
    (should-not (lsp-feature? "textDocument/formatting"))
    (should-not (lsp-feature? "textDocument/rangeFormatting"))
    (should-not (lsp-feature? "textDocument/codeAction"))))

(ert-deftest dbt-lsp-takes-the-notifications-of-the-server ()
  "The notifications of the server's own raise no warning."
  (let ((start (with-current-buffer (get-buffer-create "*Warnings*") (point-max)))
        (warning-minimum-log-level :warning))
    (dbt-lsp-test-with-server root nil
      ;; The server answers in order, so its notifications came first.
      (lsp-request "textDocument/hover" (lsp--text-document-position-params))
      (should-not (string-match-p "Unknown notification"
                                  (with-current-buffer "*Warnings*" (buffer-substring start (point-max))))))))

(ert-deftest dbt-lsp-says-in-the-mode-line-when-the-server-compiles ()
  "While the server compiles, as it notifies, the mode line says so; once it stops, no more.
A start, background or not, says so; a completion ends it.  The
notifications come before the answer to a later request."
  (dbt-lsp-test-with-server root '(("$notifications" . ["dbt/lspCompileStart"]))
    (dbt-test-wait (lambda () dbt-mode-compiling))
    ;; In batch, `format-mode-line' formats nothing: what it would show,
    ;; kept within the spinner that lsp-mode adds around it.
    (should (string-search "(dbt-mode-compiling \" compiling\")" (format "%S" mode-line-process))))
  (dbt-lsp-test-with-server root '(("$notifications" . ["dbt/lspCompileStart" "dbt/lspCompileComplete"]))
    (lsp-request "textDocument/hover" (lsp--text-document-position-params))
    (should-not dbt-mode-compiling))
  (dbt-lsp-test-with-server root '(("$notifications" . ["dbt/lspCompileComplete" "dbt/lspBackgroundCompileStart"]))
    (lsp-request "textDocument/hover" (lsp--text-document-position-params))
    (should dbt-mode-compiling)
    (lsp-workspace-shutdown (dbt-lsp-workspace))
    (dbt-test-wait (lambda () (not dbt-mode-compiling)))))

(ert-deftest dbt-lsp-turns-off-lsp-mode-s-formatting-on-save ()
  "Set for other languages, lsp-mode's formatting and fixes on save log no error here."
  (let ((lsp-format-buffer-on-save t)
        (lsp-fix-all-on-save t))
    (dbt-lsp-test-with-server root nil
      (should-not lsp-format-buffer-on-save)
      (should-not lsp-fix-all-on-save)
      (insert " ")
      (save-buffer)
      (should-not (with-current-buffer (messages-buffer)
                    (string-search "before-save" (buffer-substring dbt-lsp-test-messages-start (point-max))))))))

(ert-deftest dbt-lsp-leaves-xref-to-dbt-mode-where-it-resolves ()
  "With the server, M-. and M-? on a ref or a snapshot are dbt-mode's; elsewhere, the server's.
Choosing the server reads nothing of the project."
  (dbt-lsp-test-with-server root nil
    (dbt-test-goto "ref('stg_orders')" 6)
    (should (eq (xref-find-backend) 'dbt))
    (dbt-project-forget (dbt-project-root))
    (dbt-test-goto "customers.first_name")
    (should (eq (xref-find-backend) 'xref-lsp))
    (should-not (seq-some (lambda (key) (equal (car key) root)) (hash-table-keys dbt-project--cache)))
    ;; dbt lsp alone: a source is dbt-mode's.
    (goto-char (point-max))
    (insert "\n{{ source('raw', 'raw_orders') }}")
    (dbt-test-goto "raw_orders')")
    (should (eq (xref-find-backend) 'dbt))
    (with-current-buffer (dbt-test-visit root "snapshots/orders_snapshot.sql")
      (dbt-lsp)
      (dbt-test-goto "orders_snapshot %}")
      (should (eq (xref-find-backend) 'dbt)))))

(ert-deftest dbt-lsp-leaves-yaml-to-dbt-mode ()
  "In a YAML file, which dbt lsp does not serve, M-. stays dbt-mode's, while dbt lsp runs on the project's SQL."
  (dbt-lsp-test-with-server root nil
    (with-current-buffer (dbt-test-visit root "models/staging/_staging.yml")
      (dbt-properties-mode-maybe)
      (should-not (dbt-lsp-workspace))
      (dbt-test-goto "name: stg_orders" 6)
      (should (eq (xref-find-backend) 'dbt))
      (should (equal (mapcar (lambda (item) (file-relative-name (xref-location-group (xref-item-location item)) root))
                             (xref-backend-definitions 'dbt (xref-backend-identifier-at-point 'dbt)))
                     '("models/staging/stg_orders.sql")))
      ;; dbt lsp alone announces no flag of dbt-lsp-plus.
      (should-not (member "textDocument/definition" (dbt-lsp-test-methods))))))

(ert-deftest dbt-lsp-leaves-sources-to-the-proxy-when-it-says-so ()
  "With dbt-lsp-plus listing sources for a request, that request on a source is the server's.
M-? goes to the server when references lists source, M-. when definition
does; the rest stays dbt-mode's.  dbt-lsp-plus runs the server, given
after --, when `dbt-lsp-proxy' is on, and dbt as found on `exec-path'."
  (let* ((bin (make-temp-file "dbt-lsp-plus" t))
         (exec-path (cons bin exec-path))
         (dbt-lsp-proxy t))
    (write-region "#!/bin/sh\nshift\nexec \"$@\"\n" nil (expand-file-name "dbt-lsp-plus" bin))
    (set-file-modes (expand-file-name "dbt-lsp-plus" bin) #o755)
    (unwind-protect
        (progn
          (dbt-lsp-test-with-server root
              `(("$experimental" . (:dbtLspPlus (:version 2 :references (:source ["sql" "yaml" "python"])
                                                 :rename (:source ["sql" "yaml" "python"]))))
                ("textDocument/references"
                 . [(:uri ,(lsp--path-to-uri (expand-file-name "models/marts/customers.sql" root))
                          :range (:start (:line 0 :character 0) :end (:line 0 :character 1)))]))
            (should (equal (seq-take (process-command (lsp--workspace-cmd-proc (dbt-lsp-workspace))) 3)
                           (list "dbt-lsp-plus" "--" dbt-lsp-test-dbt)))
            (goto-char (point-max))
            (insert "\n{{ source('raw', 'raw_orders') }}\n{{ source('raw', 'raw_customers') }}")
            (save-buffer)
            (dbt-test-goto "raw_orders')")
            (should (eq (xref-find-backend) 'dbt))
            (let* (shown
                   (xref-show-xrefs-function (lambda (fetcher _alist) (setq shown (funcall fetcher))))
                   (xref-show-definitions-function xref-show-xrefs-function))
              (save-window-excursion
                (switch-to-buffer (current-buffer))
                (execute-kbd-macro (kbd "M-?"))
                (should (equal (mapcar (lambda (item) (file-relative-name (xref-location-group (xref-item-location item)) root))
                                       shown)
                               '("models/marts/customers.sql")))
                (execute-kbd-macro (kbd "M-."))
                (should (equal (mapcar (lambda (item) (file-relative-name (xref-location-group (xref-item-location item)) root))
                                       shown)
                               '("models/staging/_sources.yml")))
                ;; A source typed at the prompt is not the one at point: dbt-mode's.
                (setq shown nil)
                (xref-find-references "source:raw/raw_customers")
                (should (equal (mapcar (lambda (item) (file-relative-name (xref-location-group (xref-item-location item)) root))
                                       shown)
                               '("models/marts/orders.sql")))
                ;; A ref stays dbt-mode's.
                (dbt-test-goto "ref('stg_orders')" 6)
                (execute-kbd-macro (kbd "M-?"))))
            (should (= 1 (seq-count (lambda (method) (equal method "textDocument/references")) (dbt-lsp-test-methods))))
            (should-not (member "textDocument/definition" (dbt-lsp-test-methods))))
          (dbt-lsp-test-with-server root
              `(("$experimental" . (:dbtLspPlus (:version 2 :definition (:source ["sql" "yaml" "python"]))))
                ("textDocument/definition"
                 . [(:uri ,(lsp--path-to-uri (expand-file-name "models/staging/_sources.yml" root))
                          :range (:start (:line 7 :character 8) :end (:line 7 :character 18)))]))
            (goto-char (point-max))
            (insert "\n{{ source('raw', 'raw_orders') }}")
            (dbt-test-goto "raw_orders')")
            (save-window-excursion
              (switch-to-buffer (current-buffer))
              (execute-kbd-macro (kbd "M-.")))
            (should (member "textDocument/definition" (dbt-lsp-test-methods)))
            ;; dbt, as found on exec-path, which dbt-lsp-plus does not search.
            (let ((dbt-executable (file-name-nondirectory dbt-lsp-test-dbt))
                  (exec-path (cons (file-name-directory dbt-lsp-test-dbt) exec-path)))
              (should (equal (seq-take (dbt-lsp--command) 3) (list "dbt-lsp-plus" "--" dbt-lsp-test-dbt))))))
      (delete-directory bin t))))

(defconst dbt-lsp-test-flag
  '(:version 2
    :definition (:source ["sql" "yaml" "python"] :ref ["yaml"] :doc ["yaml"] :entry ["yaml"] :test ["yaml"])
    :references (:source ["sql" "yaml" "python"])
    :rename (:source ["sql" "yaml" "python"] :cte ["sql"]))
  "experimental.dbtLspPlus as dbt-lsp-plus announces it in front of dbt lsp, at version 2.
As its plan 017 announced it on 2026-11-16: each kind of target that it
answers itself, with the places, by type of file, where it answers it.")

(defun dbt-lsp-test-position (root file text &optional offset)
  "Return the URI of FILE, under ROOT, and the position of TEXT in its saved text.
That is (URI LINE CHARACTER), from 0, of the first TEXT, OFFSET
characters on; CHARACTER counts characters."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents (expand-file-name file root)))
    (dbt-test-goto text offset)
    (list (lsp--path-to-uri (expand-file-name file root)) (1- (line-number-at-pos)) (- (point) (line-beginning-position)))))

(defun dbt-lsp-test-requests (method)
  "Return the position of each METHOD request that the scripted server received.
Each is (URI LINE CHARACTER), as `dbt-lsp-test-position' gives it."
  (mapcar (lambda (message)
            (let ((params (plist-get message :params)))
              (list (plist-get (plist-get params :textDocument) :uri)
                    (plist-get (plist-get params :position) :line)
                    (plist-get (plist-get params :position) :character))))
          (seq-filter (lambda (message) (equal (plist-get message :method) method)) (dbt-lsp-test-received))))

(defun dbt-lsp-test-xref (action)
  "Do ACTION in the current buffer, and return the files of what xref then shows.
ACTION is keys, such as \"M-.\", or a function of no argument, done at
point, which a window that showed the buffer before does not move.
Each file is relative to the project's root."
  (let* ((root (dbt-project-root))
         (position (point))
         shown
         (xref-show-xrefs-function (lambda (fetcher _alist) (setq shown (funcall fetcher))))
         (xref-show-definitions-function xref-show-xrefs-function))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (goto-char position)
      (if (stringp action) (execute-kbd-macro (kbd action)) (funcall action)))
    (mapcar (lambda (item) (file-relative-name (xref-location-group (xref-item-location item)) root)) shown)))

(defun dbt-lsp-test-declarations ()
  "Return whether each references request that the scripted server received asked for the declaration.
That is t, or :false as JSON's false reads."
  (mapcar (lambda (message) (plist-get (plist-get (plist-get message :params) :context) :includeDeclaration))
          (seq-filter (lambda (message) (equal (plist-get message :method) "textDocument/references"))
                      (dbt-lsp-test-received))))

(ert-deftest dbt-lsp-leaves-to-the-proxy-what-it-answers-in-yaml ()
  "In a YAML file, M-. and M-? on a target of a kind that dbt-lsp-plus lists at yaml are the project's server's.
The request names the YAML file, which lsp-mode does not serve, and the
start of the target's name, wherever point is on it: a doc, an entry's
name, a ref, a versioned ref, a table's name.  M-? asks for the
declaration too, unless `lsp-references-exclude-declaration' says not
to, as lsp-mode does."
  (dbt-lsp-test-with-server root
      `(("$experimental" . (:dbtLspPlus ,dbt-lsp-test-flag))
        ("textDocument/definition"
         . (:uri ,(lsp--path-to-uri (expand-file-name "models/docs.md" root))
                 :range (:start (:line 0 :character 8) :end (:line 0 :character 20))))
        ("textDocument/references"
         . [(:uri ,(lsp--path-to-uri (expand-file-name "models/marts/orders.sql" root))
                  :range (:start (:line 0 :character 0) :end (:line 0 :character 0)))]))
    (write-region (concat "version: 2\n\nmodels:\n  - name: customers\n    columns:\n      - name: customer_id\n"
                          "        data_tests:\n          - relationships:\n              arguments:\n"
                          "                to: ref('stg_orders')\n                field: order_id\n"
                          "          - relationships:\n              arguments:\n"
                          "                to: ref('stg_orders', v=1)\n                field: order_id\n")
                  nil (expand-file-name "models/marts/_marts.yml" root))
    (dbt-project-forget root)
    (dolist (case '(("models/staging/_staging.yml" "doc(\"order_status\")" 0 "order_status")
                    ("models/staging/_staging.yml" "doc(\"order_status\")" 4 "order_status")
                    ("models/staging/_staging.yml" "doc(\"order_status\")" 8 "order_status")
                    ("models/staging/_staging.yml" "- name: stg_orders" 0 "stg_orders")
                    ("models/staging/_staging.yml" "- name: stg_orders" 18 "stg_orders")
                    ("models/marts/_marts.yml" "ref('stg_orders')" 0 "stg_orders')")
                    ("models/marts/_marts.yml" "ref('stg_orders', v=1)" 0 "stg_orders', v=1")
                    ("models/staging/_sources.yml" "- name: raw_orders" 0 "raw_orders")))
      (with-current-buffer (dbt-test-visit root (nth 0 case))
        (dbt-properties-mode-maybe)
        (should-not (dbt-lsp-workspace))
        (dbt-test-goto (nth 1 case) (nth 2 case))
        (should (equal (dbt-lsp-test-xref "M-.") '("models/docs.md")))
        (should (equal (car (last (dbt-lsp-test-requests "textDocument/definition")))
                       (dbt-lsp-test-position root (nth 0 case) (nth 3 case))))))
    (should (= 8 (length (dbt-lsp-test-requests "textDocument/definition"))))
    (with-current-buffer (dbt-test-visit root "models/staging/_sources.yml")
      (dbt-test-goto "- name: raw_orders")
      (should (equal (dbt-lsp-test-xref "M-?") '("models/marts/orders.sql")))
      (let ((lsp-references-exclude-declaration t))
        (dbt-lsp-test-xref "M-?"))
      (should (equal (dbt-lsp-test-requests "textDocument/references")
                     (make-list 2 (dbt-lsp-test-position root "models/staging/_sources.yml" "raw_orders"))))
      (should (equal (dbt-lsp-test-declarations) '(t :false))))))

(ert-deftest dbt-lsp-counts-a-column-in-the-encoding-of-the-server ()
  "A request's column counts what the server's positionEncoding names: UTF-16 code units by default, UTF-8 bytes, or characters.
A rocket before the target, one character beyond the Basic Multilingual
Plane, is two UTF-16 code units and four UTF-8 bytes."
  (dolist (case '((nil . 1) ("utf-16" . 1) ("utf-8" . 3) ("utf-32" . 0)))
    (dbt-lsp-test-with-server root
        `(("$experimental" . (:dbtLspPlus ,dbt-lsp-test-flag))
          ,@(and (car case) `(("$capabilities" . (:positionEncoding ,(car case)))))
          ("textDocument/definition"
           . (:uri ,(lsp--path-to-uri (expand-file-name "models/docs.md" root))
                   :range (:start (:line 0 :character 8) :end (:line 0 :character 20)))))
      (let ((coding-system-for-write 'utf-8))
        (write-region (concat "version: 2\n\nmodels:\n  - name: orders\n"
                              "    description: '" (string #x1F680) " {{ doc(\"order_status\") }}'\n")
                      nil (expand-file-name "models/marts/_rocket.yml" root)))
      (dbt-project-forget root)
      (with-current-buffer (let ((coding-system-for-read 'utf-8)) (dbt-test-visit root "models/marts/_rocket.yml"))
        (dbt-properties-mode-maybe)
        (dbt-test-goto "doc(")
        (should (equal (dbt-lsp-test-xref "M-.") '("models/docs.md")))
        (pcase-let ((`(,uri ,line ,character) (dbt-lsp-test-position root "models/marts/_rocket.yml" "order_status")))
          (should (equal (dbt-lsp-test-requests "textDocument/definition")
                         (list (list uri line (+ character (cdr case)))))))))))

(ert-deftest dbt-lsp-keeps-what-the-proxy-does-not-answer ()
  "With dbt-lsp-plus in front of dbt lsp, M-. stays dbt-mode's where its flag lists no kind at that place.
A ref and a macro call in SQL, and a macro call in a description, which
the proxy answers alone only; a version's item, which has no name of its
own; a YAML buffer with unsaved changes, whose saved file the proxy
would read; an identifier typed at the prompt; and C-c C-f, which lists
every definition: none sends a definition request."
  (dbt-lsp-test-with-server root `(("$experimental" . (:dbtLspPlus ,dbt-lsp-test-flag)))
    (write-region "select 1" nil (expand-file-name "models/marts/dim_v1.sql" root))
    (write-region (concat "version: 2\n\nmodels:\n  - name: dim\n"
                          "    description: '{{ cents_to_dollars(\"amount\") }}'\n"
                          "    versions:\n      - v: 1\n")
                  nil (expand-file-name "models/marts/_dim.yml" root))
    (dbt-project-forget root)
    (dbt-test-goto "ref('stg_orders')" 6)
    (should (equal (dbt-lsp-test-xref "M-.") '("models/staging/stg_orders.sql")))
    (dbt-test-goto "is_positive")
    (should (equal (dbt-lsp-test-xref "M-.") '("dbt_packages/shop_utils/macros/is_positive.sql")))
    (with-current-buffer (dbt-test-visit root "models/marts/_dim.yml")
      (dbt-properties-mode-maybe)
      (dbt-test-goto "- v: 1")
      (should (equal (dbt-lsp-test-xref "M-.") '("models/marts/dim_v1.sql")))
      (dbt-test-goto "cents_to_dollars")
      (should (equal (dbt-lsp-test-xref "M-.") '("macros/cents_to_dollars.sql"))))
    (with-current-buffer (dbt-test-visit root "models/staging/_staging.yml")
      (dbt-properties-mode-maybe)
      (dbt-test-goto "doc(\"order_status\")" 6)
      (should (equal (dbt-lsp-test-xref (lambda () (dbt-find-resource "doc:order_status"))) '("models/docs.md")))
      (dbt-test-goto "- name: stg_customers")
      (should (equal (dbt-lsp-test-xref (lambda () (xref-find-definitions "doc:order_status"))) '("models/docs.md")))
      (goto-char (point-max))
      (insert "\n")
      (dbt-test-goto "doc(\"order_status\")" 6)
      (should (equal (dbt-lsp-test-xref "M-.") '("models/docs.md"))))
    (should-not (member "textDocument/definition" (dbt-lsp-test-methods)))))

(ert-deftest dbt-lsp-alone-leaves-refs-and-macros-to-the-proxy ()
  "With dbt-lsp-plus alone, M-. and M-? on a ref and on a macro, in SQL and in YAML, are its own.
dbt-lsp-plus alone lists ref and macro at sql and yaml: a ref and a
macro call in a model, a macro's own name in its tag, a macro call in a
description.  M-? asks for the declaration too, unless
`lsp-references-exclude-declaration' says not to, as lsp-mode does."
  (dbt-lsp-test-alone root
      `(("textDocument/definition"
         . (:uri ,(lsp--path-to-uri (expand-file-name "models/staging/stg_orders.sql" root))
                 :range (:start (:line 0 :character 0) :end (:line 0 :character 0))))
        ("textDocument/references"
         . [(:uri ,(lsp--path-to-uri (expand-file-name "models/marts/orders.sql" root))
                  :range (:start (:line 11 :character 26) :end (:line 11 :character 36)))]))
    (write-region (concat "version: 2\n\nmodels:\n  - name: orders\n"
                          "    description: '{{ cents_to_dollars(\"amount\") }}'\n")
                  nil (expand-file-name "models/marts/_marts.yml" root))
    (dbt-project-forget root)
    (dbt-test-goto "ref('stg_orders')")
    (should (equal (dbt-lsp-test-xref "M-.") '("models/staging/stg_orders.sql")))
    (dbt-test-goto "shop_utils.is_positive")
    (dbt-lsp-test-xref "M-.")
    (with-current-buffer (dbt-test-visit root "macros/cents_to_dollars.sql")
      (dbt-test-goto "cents_to_dollars")
      (dbt-lsp-test-xref "M-."))
    (with-current-buffer (dbt-test-visit root "models/marts/_marts.yml")
      (dbt-properties-mode-maybe)
      (dbt-test-goto "cents_to_dollars")
      (dbt-lsp-test-xref "M-."))
    (should (equal (dbt-lsp-test-requests "textDocument/definition")
                   (list (dbt-lsp-test-position root "models/marts/orders.sql" "stg_orders')")
                         (dbt-lsp-test-position root "models/marts/orders.sql" "is_positive")
                         (dbt-lsp-test-position root "macros/cents_to_dollars.sql" "cents_to_dollars")
                         (dbt-lsp-test-position root "models/marts/_marts.yml" "cents_to_dollars"))))
    (dbt-test-goto "ref('stg_orders')" 6)
    (should (equal (dbt-lsp-test-xref "M-?") '("models/marts/orders.sql")))
    (let ((lsp-references-exclude-declaration t))
      (dbt-lsp-test-xref "M-?"))
    (should (equal (dbt-lsp-test-declarations) '(t :false)))))

(defun dbt-lsp-test-leaves-tests-and-models (root)
  "Press M-. on the generic tests and unit test models of ROOT, and check that each asked dbt-lsp-plus.
ROOT has the YAML of `dbt-test-write-generic-tests'; point is at the
start of each line, and each request at the start of the name, after
its package and dot.  A doc in a single-quoted scalar, which dbt-lsp-plus
answers at yaml too, is asked at its name."
  (dbt-test-write-generic-tests root)
  (dbt-project-forget root)
  (let (expected)
    (pcase-dolist (`(,file ,text ,offset)
                   '(("models/marts/_marts.yml" "- is_even\n" 2)
                     ("models/marts/_marts.yml" "- shop_utils.is_even\n" 13)
                     ("models/marts/_marts.yml" "test_name: shop_utils.is_even" 22)
                     ("models/marts/_marts.yml" "- shop_utils.is_even:" 13)
                     ("models/marts/_marts.yml" "model: orders\n    given" 7)
                     ("dbt_packages/shop_utils/models/_utils.yml" "- root_only" 2)
                     ("dbt_packages/shop_utils/models/_utils.yml" "model: stg_orders" 7)))
      (with-current-buffer (dbt-test-visit root file)
        (dbt-properties-mode-maybe)
        (dbt-test-goto text)
        (forward-line 0)
        (should (equal (dbt-lsp-test-xref "M-.") '("dbt_packages/shop_utils/macros/is_even.sql")))
        (push (dbt-lsp-test-position root file text offset) expected)))
    ;; A doc in a single-quoted scalar, point on the call.
    (with-current-buffer (dbt-test-visit root "models/marts/_marts.yml")
      (dbt-test-goto "doc(''order_status")
      (dbt-lsp-test-xref "M-.")
      (push (dbt-lsp-test-position root "models/marts/_marts.yml" "order_status") expected))
    (should (equal (dbt-lsp-test-requests "textDocument/definition") (nreverse expected)))))

(ert-deftest dbt-lsp-leaves-generic-tests-and-unit-test-models-to-the-proxy ()
  "With dbt-lsp-plus, in front of dbt lsp or alone, M-. on a generic test or a unit test's model in YAML is its own.
Both list test and ref at yaml; a unit test's model is a ref."
  (let ((answers (lambda (root)
                   `(("textDocument/definition"
                      . (:uri ,(lsp--path-to-uri (expand-file-name "dbt_packages/shop_utils/macros/is_even.sql" root))
                              :range (:start (:line 0 :character 0) :end (:line 0 :character 0))))))))
    (dbt-lsp-test-with-server root `(("$experimental" . (:dbtLspPlus ,dbt-lsp-test-flag)) ,@(funcall answers root))
      (dbt-lsp-test-leaves-tests-and-models root))
    (dbt-lsp-test-alone root (funcall answers root)
      (dbt-lsp-test-leaves-tests-and-models root))))

(ert-deftest dbt-lsp-reads-version-2-of-the-proxy-s-flag-only ()
  "A flag of dbt-lsp-plus at another version, or of another shape, claims nothing: M-. stays dbt-mode's.
That is version 1, which named no places, a version 3, a flag without
definition, and a list of kinds where version 2 has an object of them."
  (dolist (flag '((:version 1 :definition ["source" "ref" "doc" "entry" "test"])
                  (:version 3 :definition (:source ["sql" "yaml"] :doc ["yaml"]))
                  (:version 2 :references (:source ["sql" "yaml"]))
                  (:version 2 :definition ["source" "doc"])))
    (dbt-lsp-test-with-server root `(("$experimental" . (:dbtLspPlus ,flag)))
      (goto-char (point-max))
      (insert "\n{{ source('raw', 'raw_orders') }}")
      (dbt-test-goto "raw_orders')")
      (should (equal (dbt-lsp-test-xref "M-.") '("models/staging/_sources.yml")))
      (with-current-buffer (dbt-test-visit root "models/staging/_staging.yml")
        (dbt-properties-mode-maybe)
        (dbt-test-goto "doc(\"order_status\")" 6)
        (should (equal (dbt-lsp-test-xref "M-.") '("models/docs.md"))))
      (should-not (member "textDocument/definition" (dbt-lsp-test-methods))))))

(ert-deftest dbt-lsp-says-when-the-proxy-fails-a-definition ()
  "When dbt-lsp-plus answers a definition with nothing, an error, or not in time, M-. says so and shows nothing.
Nothing is xref's own message; an error and a timeout name the request."
  (dolist (case '((() "No definitions found for: doc:order_status")
                  ((("$errors" . (("textDocument/definition" . (:code -32603 :message "it broke")))))
                   "dbt-lsp-plus: textDocument/definition failed: it broke")
                  ((("$delays" . (("textDocument/definition" . 3))))
                   "dbt-lsp-plus: textDocument/definition failed: Timeout")))
    (dbt-lsp-test-with-server root `(("$experimental" . (:dbtLspPlus ,dbt-lsp-test-flag)) ,@(car case))
      (with-current-buffer (dbt-test-visit root "models/staging/_staging.yml")
        (dbt-properties-mode-maybe)
        (dbt-test-goto "doc(\"order_status\")" 6)
        (let ((lsp-response-timeout 1))
          (should (string-prefix-p (cadr case)
                                   (cadr (should-error (dbt-lsp-test-xref "M-.") :type 'user-error)))))))))

(ert-deftest dbt-lsp-show-shows-null-true-numbers-and-strings ()
  "The rows of a model show null as NULL, true, numbers and strings as such.
lsp-mode reads false as it reads null, so false shows as NULL too."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show"
         :columns ["n" "f" "t" "z" "s" "x"]
         :data [(:n nil :f :json-false :t t :z 0 :s "text" :x 1.5)
                (:n "a" :f "b" :t "c" :z "d" :s "e" :x "f")]
         :error nil))
    (let ((dbt-preview-limit 7))
      (dbt-lsp-show))
    (should (equal (dbt-lsp-test-rows "orders")
                   '(("NULL" "NULL" "true" "0" "text" "1.5") ("a" "b" "c" "d" "e" "f"))))
    (let ((params (plist-get (car (last (dbt-lsp-test-received))) :params)))
      (should (equal (plist-get params :command) "dbt.show"))
      (should (equal (aref (plist-get params :arguments) 0)
                     (list :uri (lsp--buffer-uri) :limit 7))))))

(ert-deftest dbt-lsp-show-shows-no-rows ()
  "A query of no rows shows its columns and no row."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show" :columns ["a"] :data [] :error nil))
    (dbt-lsp-show "select 1 as a where false")
    (should (equal (dbt-lsp-test-rows "query") nil))))

(ert-deftest dbt-lsp-show-shows-each-row-on-one-line ()
  "A nested value shows as JSON, and a newline in a string as \\n."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show"
         :columns ["s" "l" "nl"]
         :data [(:s (:a "1" :b nil) :l ["1" "2"] :nl "line1\nline2")]
         :error nil))
    (dbt-lsp-show)
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders*")))
      (should (equal (count-lines (point-min) (point-max)) 1)))
    (should (equal (dbt-lsp-test-rows "orders")
                   '(("{\"a\":\"1\",\"b\":null}" "[\"1\",\"2\"]" "line1\\nline2"))))))

(ert-deftest dbt-lsp-show-says-when-there-is-nothing-to-show ()
  "When the server answers no columns, as for a macro, no table shows."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show" :columns nil :data nil :error nil))
    (dbt-lsp-show)
    (dbt-lsp-test-message "dbt lsp: dbt\\.show has no rows to show for orders")
    (should-not (get-buffer "*dbt rows: orders*"))))

(ert-deftest dbt-lsp-asks-again-for-rows-from-the-model-s-file ()
  "g in the rows asks the server again, once the model's buffer is gone too;
for a CTE, the model is compiled again first."
  (dbt-lsp-test-with-server root
      `(("workspace/executeCommand dbt.show" :columns ["n"] :data [(:n 1)] :error nil)
        ("workspace/executeCommand dbt.compileFile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))
         :error nil))
    (let ((compiled (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)))
      (make-directory (file-name-directory compiled) t)
      (copy-file (expand-file-name "models/marts/orders.sql" root) compiled))
    ;; Another buffer of the project keeps the server running.
    (with-current-buffer (dbt-test-visit root "models/staging/stg_orders.sql")
      (dbt-lsp))
    (dbt-lsp-show)
    (dbt-lsp-preview-cte "customers")
    (let ((orders (current-buffer)))
      (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders/customers*")))
        (let ((compiles (seq-count (lambda (method) (equal method "workspace/executeCommand dbt.compileFile"))
                                   (dbt-lsp-test-methods))))
          (revert-buffer)
          (dbt-test-wait (lambda () (> (seq-count (lambda (method) (equal method "workspace/executeCommand dbt.compileFile"))
                                                  (dbt-lsp-test-methods))
                                       compiles)))))
      (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt rows: orders*")))
        (kill-buffer orders)
        (let ((asked (length (dbt-lsp-test-methods))))
          (revert-buffer)
          (dbt-test-wait (lambda () (> (length (dbt-lsp-test-methods)) asked))))))))

(ert-deftest dbt-lsp-compiles-again-on-save-while-the-compiled-sql-shows ()
  "With the compiled SQL beside it, saving the model has the server compile it again."
  (dbt-lsp-test-with-server root
      `(("workspace/executeCommand dbt.compileFile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))
         :error nil))
    (let ((compiled (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))
          (compiles (lambda () (seq-count (lambda (method) (equal method "workspace/executeCommand dbt.compileFile"))
                                          (dbt-lsp-test-methods)))))
      (make-directory (file-name-directory compiled) t)
      (write-region "select 1\n" nil compiled)
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (dbt-visit-compiled)
        (dbt-test-wait (lambda () (get-file-buffer compiled)))
        (should dbt-compiled-follow-mode)
        (let ((before (funcall compiles)))
          (insert " ")
          (save-buffer)
          (dbt-test-wait (lambda () (> (funcall compiles) before))))))))

(ert-deftest dbt-lsp-compile-file-shows-the-compiled-sql ()
  "C-c C-v shows, read-only, the file of compiled SQL that the server names."
  (dbt-lsp-test-with-server root
      `(("workspace/executeCommand dbt.compileFile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))
         :error nil))
    (make-directory (expand-file-name "target/compiled/shop/models/marts/" root) t)
    (with-temp-file (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)
      (insert "select 1 as compiled\n"))
    (dbt-lsp-compile-file)
    (with-current-buffer (dbt-test-wait (lambda () (get-file-buffer (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))))
      (should buffer-read-only)
      (should (equal (buffer-string) "select 1 as compiled\n"))
      (should (get-buffer-window (current-buffer) t)))))

(ert-deftest dbt-lsp-compile-file-shows-what-changed-on-disk-without-asking ()
  "Compiling again shows the compiled SQL anew, with no question in between."
  (dbt-lsp-test-with-server root
      `(("workspace/executeCommand dbt.compileFile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))))
    (let ((compiled (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))
          (questions nil))
      (make-directory (file-name-directory compiled) t)
      (with-temp-file compiled (insert "select 1 as a\n"))
      (dbt-lsp-compile-file)
      (dbt-test-wait (lambda () (get-file-buffer compiled)))
      (with-temp-file compiled (insert "select 2 as a\n"))
      (set-file-times compiled (time-add nil 10))
      ;; A question would come from the process filter, in the user's way.
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (prompt) (push prompt questions) t)))
        (dbt-lsp-compile-file)
        (dbt-test-wait (lambda () (with-current-buffer (get-file-buffer compiled)
                                    (equal (buffer-string) "select 2 as a\n")))))
      (should-not questions))))

(ert-deftest dbt-lsp-compiles-and-shows-the-buffer-saved ()
  "The server reads the file on disk, so the buffer is saved before it compiles or shows."
  (dbt-lsp-test-with-server root
      `(("workspace/executeCommand dbt.compileFile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)))
        ("workspace/executeCommand dbt.show" :columns ["a"] :data [(:a "1")]))
    (make-directory (expand-file-name "target/compiled/shop/models/marts/" root) t)
    (with-temp-file (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)
      (insert "select 1 as a\n"))
    (goto-char (point-max))
    (insert "-- compiled\n")
    (dbt-lsp-compile-file)
    (dbt-test-wait (lambda () (get-file-buffer (expand-file-name "target/compiled/shop/models/marts/orders.sql" root))))
    (insert "-- shown\n")
    (dbt-lsp-show)
    (should (equal (dbt-lsp-test-rows "orders") '(("1"))))
    (should-not (buffer-modified-p))
    (should (string-suffix-p "-- compiled\n-- shown\n" (dbt-test-file-text root "models/marts/orders.sql")))
    (should (member "workspace/executeCommand dbt.show"
                    (member "textDocument/didSave"
                            (member "workspace/executeCommand dbt.compileFile"
                                    (member "textDocument/didSave" (dbt-lsp-test-methods))))))))

(ert-deftest dbt-lsp-previews-a-file-that-is-no-model ()
  "With the server, C-c C-p shows the rows of any file it shows, such as a singular test."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show" :columns ["n"] :data [(:n "1")] :error nil))
    (save-window-excursion
      (switch-to-buffer (dbt-test-visit root "tests/assert_positive_amount.sql"))
      (dbt-lsp)
      (execute-kbd-macro (kbd "C-c C-p"))
      (should (equal (dbt-lsp-test-rows "assert_positive_amount") '(("1")))))))

(ert-deftest dbt-lsp-diffs-the-rows-of-a-model-with-a-state ()
  "With the server, the data diff's query goes to dbt.show, as a preview's does."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show" :columns ["dbt_diff" "n"] :data [(:dbt_diff "only in target dev" :n "1")]
         :error nil))
    (dbt-data-diff (dbt-test-write-state root))
    (should (equal (dbt-lsp-test-rows "orders/diff") '(("only in target dev" "1"))))
    (should (string-search "dbt_diff_there as (select {{ dbt_diff_columns }} from \"db\".\"prod\".\"orders\")"
                           (plist-get (aref (plist-get (plist-get (car (last (dbt-lsp-test-received))) :params)
                                                       :arguments)
                                            0)
                                      :inline)))))

(ert-deftest dbt-lsp-preview-cte-shows-the-rows-of-a-lens ()
  "The code lens of a CTE shows the rows of that CTE of the compiled SQL."
  (dbt-lsp-test-with-server root
      `(("workspace/executeCommand dbt.compileFile"
         :file_uri ,(lsp--path-to-uri (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)))
        ("workspace/executeCommand dbt.show" :columns ["a"] :data [(:a "1")]))
    (make-directory (expand-file-name "target/compiled/shop/models/marts/" root) t)
    (with-temp-file (expand-file-name "target/compiled/shop/models/marts/orders.sql" root)
      (insert "with customers as (\n    select 1 as a\n)\nselect * from customers\n"))
    (lsp--execute-command
     (json-parse-string (json-encode (list :command "dbt.previewCte"
                                           :arguments (vector buffer-file-name '(:name "customers"))))
                        :null-object nil :false-object :json-false))
    (should (equal (dbt-lsp-test-rows "orders/customers") '(("1"))))
    (should (string-match-p "select 1 as a"
                            (plist-get (aref (plist-get (plist-get (car (last (dbt-lsp-test-received))) :params)
                                                        :arguments)
                                             0)
                                       :inline)))))

(ert-deftest dbt-lsp-lineage-shows-the-nodes-of-the-server ()
  "C-c C-g shows the nodes that the server lists, files in their packages.
A node of a package that dbt-mode does not know has no file."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.listNodes"
         :nodes [(:unique_id "seed.shop.raw_orders" :name "raw_orders" :resource_type "seed"
                             :package_name "shop" :original_file_path "seeds/raw_orders.csv"
                             :depends_on (:nodes []))
                 (:unique_id "model.shop.stg_orders" :name "stg_orders" :resource_type "model"
                             :package_name "shop" :original_file_path "models/staging/stg_orders.sql"
                             :depends_on (:nodes ["seed.shop.raw_orders"]))
                 (:unique_id "model.shop_utils.util" :name "util" :resource_type "model"
                             :package_name "shop_utils" :original_file_path "models/util.sql"
                             :depends_on (:nodes ["model.shop.stg_orders"]))
                 ;; As those of dbt_internal_packages: dbt-mode does not
                 ;; know where its package is.
                 (:unique_id "model.dbt_adapters.internal" :name "internal" :resource_type "model"
                             :package_name "dbt_adapters" :original_file_path "models/internal.sql"
                             :depends_on (:nodes ["model.shop_utils.util"]))]
         :error nil))
    (dbt-lsp-lineage "stg_orders" "model.shop.stg_orders")
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*")))
      (should (equal (dbt-test-lineage-rows)
                     '(("upstream" "1" "seed" "raw_orders" "seeds/raw_orders.csv")
                       ("downstream" "1" "model" "util" "dbt_packages/shop_utils/models/util.sql")
                       ("downstream" "2" "model" "internal" "")))))
    (should (equal (aref (plist-get (plist-get (car (last (dbt-lsp-test-received))) :params) :arguments) 0)
                   "+stg_orders+"))))

(defun dbt-lsp-test-item (root id file &optional line)
  "Return the call hierarchy item of the node ID, in FILE of ROOT, at LINE.
LINE is 0 by default; the shape is dbt-lsp-plus's."
  (let ((range `(:start (:line ,(or line 0) :character 0) :end (:line ,(or line 0) :character 0))))
    `(:name ,(car (last (split-string id "\\."))) :kind 5 :detail ,id
            :uri ,(concat "file://" (expand-file-name file root)) :range ,range :selectionRange ,range
            :data (:uniqueId ,id :resourceType ,(car (split-string id "\\."))))))

(defun dbt-lsp-test-hierarchy (root)
  "Return the answers of a server that gives a call hierarchy of ROOT.
It is the lineage of stg_orders: stg_orders calls the seed raw_orders
and the macro cents_to_dollars, at its third line; orders,
orders_snapshot and order_counts call it, then customers calls orders,
and customer_ltv, which has no file, customers."
  (let ((item (lambda (id file &optional line) (dbt-lsp-test-item root id file line))))
    `(("$capabilities" (callHierarchyProvider . t))
      ("textDocument/prepareCallHierarchy"
       . [,(funcall item "model.shop.stg_orders" "models/staging/stg_orders.sql")])
      ("callHierarchy/outgoingCalls model.shop.stg_orders"
       . [(:to ,(funcall item "seed.shop.raw_orders" "seeds/raw_orders.csv") :fromRanges [])
          (:to ,(funcall item "macro.shop.cents_to_dollars" "macros/cents_to_dollars.sql" 2) :fromRanges [])])
      ("callHierarchy/incomingCalls model.shop.stg_orders"
       . [(:from ,(funcall item "model.shop.orders" "models/marts/orders.sql") :fromRanges [])
          (:from ,(funcall item "snapshot.shop.orders_snapshot" "snapshots/orders_snapshot.sql") :fromRanges [])
          (:from ,(funcall item "analysis.shop.order_counts" "analyses/order_counts.sql") :fromRanges [])])
      ("callHierarchy/incomingCalls model.shop.orders"
       . [(:from ,(funcall item "model.shop.customers" "models/marts/customers.sql") :fromRanges [])])
      ("callHierarchy/incomingCalls model.shop.customers"
       . [(:from ,(funcall item "model.shop.customer_ltv" "models/marts/customer_ltv.sql") :fromRanges [])]))))

(defun dbt-lsp-test-calls ()
  "Return the calls that the scripted server was asked, as (METHOD ID), in order."
  (delq nil (mapcar (lambda (message)
                      (when (string-prefix-p "callHierarchy/" (or (plist-get message :method) ""))
                        (list (plist-get message :method)
                              (plist-get (plist-get (plist-get (plist-get message :params) :item) :data) :uniqueId))))
                    (dbt-lsp-test-received))))

(ert-deftest dbt-lsp-lineage-asks-the-call-hierarchy ()
  "With a server that announces a call hierarchy, as dbt-lsp-plus, C-c C-g asks it, two levels deep.
The node's item comes from the start of its line in its file; outgoing
calls give its upstream, incoming calls its downstream.  A macro shows
with m, and RET visits it at its line; + asks one level more."
  (dbt-lsp-test-with-server root (dbt-lsp-test-hierarchy root)
    (dbt-lineage "stg_orders")
    (save-window-excursion
      (switch-to-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*"))))
      (dbt-test-wait (lambda () (dbt-test-lineage-rows)))
      (should (equal (dbt-test-lineage-rows)
                     '(("upstream" "1" "seed" "raw_orders" "seeds/raw_orders.csv")
                       ("downstream" "1" "model" "orders" "models/marts/orders.sql")
                       ("downstream" "2" "model" "customers" "models/marts/customers.sql")
                       ("downstream" "1" "snapshot" "orders_snapshot" "snapshots/orders_snapshot.sql")
                       ("downstream" "1" "analysis" "order_counts" "analyses/order_counts.sql"))))
      (should (equal header-line-format " Lineage of stg_orders, to depth 2"))
      (let ((prepare (seq-find (lambda (message)
                                 (equal (plist-get message :method) "textDocument/prepareCallHierarchy"))
                               (dbt-lsp-test-received))))
        (should (equal (plist-get (plist-get prepare :params) :position) '(:line 0 :character 0)))
        (should (string-suffix-p "models/staging/stg_orders.sql"
                                 (plist-get (plist-get (plist-get prepare :params) :textDocument) :uri))))
      (should (equal (dbt-lsp-test-calls)
                     '(("callHierarchy/outgoingCalls" "model.shop.stg_orders")
                       ("callHierarchy/incomingCalls" "model.shop.stg_orders")
                       ("callHierarchy/outgoingCalls" "seed.shop.raw_orders")
                       ("callHierarchy/outgoingCalls" "macro.shop.cents_to_dollars")
                       ("callHierarchy/incomingCalls" "model.shop.orders")
                       ("callHierarchy/incomingCalls" "snapshot.shop.orders_snapshot")
                       ("callHierarchy/incomingCalls" "analysis.shop.order_counts"))))
      (execute-kbd-macro (kbd "m"))
      (should (member '("upstream" "1" "macro" "cents_to_dollars" "macros/cents_to_dollars.sql")
                      (dbt-test-lineage-rows)))
      (goto-char (point-min))
      (search-forward "cents_to_dollars")
      (execute-kbd-macro (kbd "RET"))
      (should (equal (file-relative-name buffer-file-name root) "macros/cents_to_dollars.sql"))
      (should (= (line-number-at-pos) 3))
      (switch-to-buffer "*dbt lineage: stg_orders*")
      (execute-kbd-macro (kbd "+"))
      (should (equal header-line-format " Lineage of stg_orders, to depth 3"))
      (dbt-test-wait (lambda () (member '("downstream" "3" "model" "customer_ltv" "") (dbt-test-lineage-rows))))
      (should (equal (car (last (dbt-lsp-test-calls))) '("callHierarchy/incomingCalls" "model.shop.customers"))))))

(ert-deftest dbt-lsp-lineage-goes-on-past-a-call-that-fails ()
  "A call of a level that fails is said, and the other calls of the level go on.
The calls of orders fail, so customers is missing; those of
orders_snapshot give snapshot_report, at the second level."
  (dbt-lsp-test-with-server root
      (append `(("$errors" . (("callHierarchy/incomingCalls model.shop.orders"
                               . ((code . -32603) (message . "No graph yet")))))
                ("callHierarchy/incomingCalls snapshot.shop.orders_snapshot"
                 . [(:from ,(dbt-lsp-test-item root "model.shop.snapshot_report" "models/marts/snapshot_report.sql")
                           :fromRanges [])]))
              (dbt-lsp-test-hierarchy root))
    (dbt-lineage "stg_orders")
    (dbt-lsp-test-message "dbt lsp: callHierarchy/incomingCalls failed: No graph yet")
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*")))
      (dbt-test-wait (lambda () (member '("downstream" "2" "model" "snapshot_report" "") (dbt-test-lineage-rows))))
      (should-not (member "customers" (mapcar (lambda (row) (nth 3 row)) (dbt-test-lineage-rows)))))))

(ert-deftest dbt-lsp-lineage-says-what-it-cannot-read ()
  "An answer of the call hierarchy that dbt-mode cannot read is said."
  (dbt-lsp-test-with-server root
      (cons '("callHierarchy/outgoingCalls model.shop.stg_orders" . [((to . 3))])
            (assoc-delete-all "callHierarchy/outgoingCalls model.shop.stg_orders" (dbt-lsp-test-hierarchy root)))
    (dbt-lineage "stg_orders")
    (dbt-lsp-test-message "dbt lsp: callHierarchy/outgoingCalls answered what dbt-mode cannot read")))

(ert-deftest dbt-lsp-lineage-lists-the-nodes-without-an-item ()
  "Without an item of the node, as for a snapshot whose block does not start its line, dbt lsp lists the nodes."
  (dbt-lsp-test-with-server root
      (append '(("textDocument/prepareCallHierarchy" . [])
                ("workspace/executeCommand dbt.listNodes"
                 :nodes [(:unique_id "seed.shop.raw_orders" :name "raw_orders" :resource_type "seed"
                                     :package_name "shop" :original_file_path "seeds/raw_orders.csv"
                                     :depends_on (:nodes []))
                         (:unique_id "model.shop.stg_orders" :name "stg_orders" :resource_type "model"
                                     :package_name "shop" :original_file_path "models/staging/stg_orders.sql"
                                     :depends_on (:nodes ["seed.shop.raw_orders"]))]
                 :error nil))
              (assoc-delete-all "textDocument/prepareCallHierarchy" (dbt-lsp-test-hierarchy root)))
    (dbt-lineage "stg_orders")
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: stg_orders*")))
      (should (equal (dbt-test-lineage-rows) '(("upstream" "1" "seed" "raw_orders" "seeds/raw_orders.csv"))))
      (should (equal header-line-format " Lineage of stg_orders, at every depth")))
    (should (member "workspace/executeCommand dbt.listNodes" (dbt-lsp-test-methods)))
    (should-not (dbt-lsp-test-calls))))

(ert-deftest dbt-lsp-rename-model-refuses-what-dbt-would-not-take ()
  "Renaming a model refuses a name that is not one, or that another resource has.
dbt names the models, seeds and snapshots of a package apart, wherever
their files are."
  (dbt-lsp-test-with-server root nil
    (with-current-buffer (dbt-test-visit root "models/staging/stg_customers.sql")
      (dbt-lsp)
      (should-error (dbt-lsp-rename-model "2fast") :type 'user-error)
      (should-error (dbt-lsp-rename-model "stg-clients") :type 'user-error)
      (should-error (dbt-lsp-rename-model "stg_orders") :type 'user-error)
      (should-error (dbt-lsp-rename-model "orders") :type 'user-error)
      (should-error (dbt-lsp-rename-model "raw_orders") :type 'user-error)
      (should-error (dbt-lsp-rename-model "orders_snapshot") :type 'user-error)
      (should (equal buffer-file-name (expand-file-name "models/staging/stg_customers.sql" root))))
    (should-not (member "workspace/willRenameFiles" (dbt-lsp-test-methods)))))

(ert-deftest dbt-lsp-rename-model-renames-the-file ()
  "Renaming a model renames its file, which lsp-mode tells the server first.
The new name is then taken, before any buffer is saved."
  (dbt-lsp-test-with-server root nil
    (with-current-buffer (dbt-test-visit root "models/staging/stg_customers.sql")
      (dbt-lsp)
      (dbt-lsp-rename-model "stg_clients")
      (should (equal buffer-file-name (expand-file-name "models/staging/stg_clients.sql" root)))
      (should-not (file-exists-p (expand-file-name "models/staging/stg_customers.sql" root))))
    (should (member "workspace/willRenameFiles" (dbt-lsp-test-methods)))
    (should-error (dbt-lsp-rename-model "stg_clients") :type 'user-error)
    (should (equal buffer-file-name (expand-file-name "models/marts/orders.sql" root)))))

(ert-deftest dbt-lsp-rename-model-lists-the-uses-the-server-leaves ()
  "The uses that still name a renamed model are listed; a version is not renamed.
The server edits the ref of orders.sql and that of a CTE named as the
model, in their buffers; the uses it leaves are listed wherever they
are, in a visited buffer or a file, the renamed file included."
  (dbt-lsp-test-with-server root
      `(("workspace/willRenameFiles"
         . (:changes ((,(lsp--path-to-uri (expand-file-name "models/marts/orders.sql" root))
                       . [(:range (:start (:line 11 :character 26) :end (:line 11 :character 36))
                                  :newText "stg_sales")])
                      (,(lsp--path-to-uri (expand-file-name "models/marts/recent.sql" root))
                       . [(:range (:start (:line 0 :character 42) :end (:line 0 :character 52))
                                  :newText "stg_sales")])))))
    (write-region "with stg_orders as (select * from {{ ref('stg_orders') }})\nselect * from stg_orders\n" nil
                  (expand-file-name "models/marts/recent.sql" root))
    (write-region "-- formerly {{ ref('stg_orders') }}\n" nil
                  (expand-file-name "models/staging/stg_orders.sql" root) t)
    (dbt-project-forget root)
    (dbt-test-visit root "analyses/order_counts.sql")
    (with-current-buffer (dbt-test-visit root "models/staging/stg_orders.sql")
      (dbt-lsp)
      (let* (shown
             (xref-show-xrefs-function (lambda (fetcher _alist) (setq shown (funcall fetcher)))))
        (dbt-lsp-rename-model "stg_sales")
        (should (equal (sort (mapcar (lambda (item)
                                       (let ((location (xref-item-location item)))
                                         (format "%s:%d" (file-relative-name (xref-location-group location) root)
                                                 (xref-location-line location))))
                                     shown))
                       '("analyses/order_counts.sql:1" "models/staging/_staging.yml:4"
                         "models/staging/stg_sales.sql:18" "snapshots/orders_snapshot.sql:3"
                         "tests/assert_positive_amount.sql:1")))
        (dbt-lsp-test-message "5 uses still name stg_orders, which dbt lsp leaves")))
    (dolist (file '("dim_v1" "dim_v2"))
      (write-region "select 1" nil (expand-file-name (format "models/marts/%s.sql" file) root)))
    (write-region "models:\n  - name: dim\n    versions:\n      - v: 1\n      - v: 2\n" nil
                  (expand-file-name "models/marts/_dim.yml" root))
    (dbt-project-forget root)
    (with-current-buffer (dbt-test-visit root "models/marts/dim_v2.sql")
      (dbt-lsp)
      (should-error (dbt-lsp-rename-model "dim_clients") :type 'user-error)
      (should (file-exists-p (expand-file-name "models/marts/dim_v2.sql" root))))))

(ert-deftest dbt-lsp-formats-on-c-c-c-q-and-after-each-save ()
  "With the server, C-c C-q saves, then formats; on save, the formatted buffer is saved too.
In `dbt-format-on-save-mode', a save has the server format the file,
and the buffer is saved again; a failure is a message, and the save
stands."
  (dbt-lsp-test-with-server root
      '(("textDocument/formatting"
         . [(:range (:start (:line 0 :character 0) :end (:line 0 :character 0)) :newText "-- formatted\n")]))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (goto-char (point-min))
      (insert "-- edited\n")
      (execute-kbd-macro (kbd "C-c C-q"))
      (should (string-prefix-p "-- edited\n" (dbt-test-file-text root "models/marts/orders.sql")))
      ;; The server answers while Emacs goes on.
      (dbt-test-wait (lambda () (string-prefix-p "-- formatted\n-- edited\n" (buffer-string))))
      (dbt-format-on-save-mode 1)
      (execute-kbd-macro (kbd "C-x C-s"))
      (dbt-test-wait (lambda () (string-prefix-p "-- formatted\n-- formatted\n-- edited\n"
                                                 (dbt-test-file-text root "models/marts/orders.sql"))))
      (should-not (buffer-modified-p))
      ;; C-c C-q formats once, its save included.
      (goto-char (point-min))
      (insert "-- again\n")
      (execute-kbd-macro (kbd "C-c C-q"))
      (dbt-test-wait (lambda () (not (string-prefix-p "-- again\n" (buffer-string)))))
      ;; A second format would come within this time.
      (accept-process-output nil 0.3)
      (should (string-prefix-p "-- formatted\n-- again\n" (buffer-string)))))
  (dbt-lsp-test-with-server root '(("textDocument/formatting" . "not edits"))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (dbt-format-on-save-mode 1)
      (goto-char (point-min))
      (insert "-- edited\n")
      (execute-kbd-macro (kbd "C-x C-s"))
      (should-not (buffer-modified-p))
      (should (string-prefix-p "-- edited\n" (dbt-test-file-text root "models/marts/orders.sql")))
      (dbt-lsp-test-message "dbt could not format orders\\.sql"))))

(ert-deftest dbt-lsp-format-buffer-saves-then-formats ()
  "Formatting saves the buffer, then applies the edits of the server."
  (dbt-lsp-test-with-server root
      '(("textDocument/formatting"
         . [(:range (:start (:line 0 :character 0) :end (:line 0 :character 0)) :newText "-- formatted\n")]))
    (goto-char (point-min))
    (insert "-- unsaved\n")
    (dbt-lsp-format-buffer)
    (should (string-prefix-p "-- unsaved\n" (dbt-test-file-text root "models/marts/orders.sql")))
    (dbt-test-wait (lambda () (string-prefix-p "-- formatted\n-- unsaved\n" (buffer-string))))
    (should (member "textDocument/didSave"
                    (member "textDocument/didChange" (dbt-lsp-test-methods))))
    (should (member "textDocument/formatting"
                    (member "textDocument/didSave" (dbt-lsp-test-methods))))))

(ert-deftest dbt-lsp-formats-while-emacs-goes-on ()
  "C-c C-q returns before the server answers; text typed meanwhile wins, unformatted, which a message says."
  (dbt-lsp-test-with-server root
      '(("$delays" ("textDocument/formatting" . 1))
        ("textDocument/formatting"
         . [(:range (:start (:line 0 :character 0) :end (:line 0 :character 0)) :newText "-- formatted\n")]))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (goto-char (point-min))
      (insert "-- edited\n")
      (execute-kbd-macro (kbd "C-c C-q"))
      (should (string-prefix-p "-- edited\n" (buffer-string)))
      (should-not (buffer-modified-p))
      (execute-kbd-macro (kbd "x"))
      (dbt-lsp-test-message "dbt formatted orders\\.sql as saved: your edits since win, unformatted")
      (should (string-prefix-p "-- edited\nx" (buffer-string)))
      (should (buffer-modified-p)))))

(ert-deftest dbt-lsp-fix-all-saves-then-fixes ()
  "Fixing the lint issues saves the buffer, then applies the edits of the server."
  (dbt-lsp-test-with-server root
      `(("textDocument/codeAction"
         . [(:title "Fix all auto-fixable lint issues and format document" :kind "source.fixAll"
                    :edit (:changes ((,(lsp--path-to-uri (expand-file-name "models/marts/orders.sql" root))
                                      . [(:range (:start (:line 0 :character 0) :end (:line 0 :character 0))
                                                 :newText "-- fixed\n")]))))]))
    (goto-char (point-min))
    (insert "-- unsaved\n")
    (dbt-lsp-fix-all)
    (should (string-prefix-p "-- unsaved\n" (dbt-test-file-text root "models/marts/orders.sql")))
    (should (string-prefix-p "-- fixed\n-- unsaved\n" (buffer-string)))
    (should (member "textDocument/codeAction"
                    (member "textDocument/didSave" (dbt-lsp-test-methods))))))

;; What the server answers is checked before it is read.

(ert-deftest dbt-lsp-names-the-command-of-an-answer-it-cannot-read ()
  "An answer of an unexpected shape is reported with its command, and changes nothing."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.show" :columns 3 :data [])
        ("workspace/executeCommand dbt.compileFile" :file_uri 7)
        ("workspace/executeCommand dbt.listNodes" . ["model.shop.orders"])
        ("textDocument/formatting" . [(:range 3 :newText "x")]))
    (dbt-lsp-show)
    (dbt-lsp-test-message "dbt lsp: dbt\\.show answered what dbt-mode cannot read: {\"columns\":3")
    (dbt-lsp-compile-file)
    (dbt-lsp-test-message "dbt lsp: dbt\\.compileFile answered what dbt-mode cannot read")
    (dbt-lsp-lineage "orders" "model.shop.orders")
    (dbt-lsp-test-message "dbt lsp: dbt\\.listNodes answered what dbt-mode cannot read")
    (let ((text (buffer-string)))
      (dbt-lsp-format-buffer)
      (dbt-lsp-test-message "dbt could not format orders\\.sql: dbt lsp: textDocument/formatting answered what dbt-mode cannot read")
      (should (equal (buffer-string) text)))
    (should-not (get-buffer "*dbt rows: orders*"))
    (should-not (get-buffer "*dbt lineage: orders*"))))

(ert-deftest dbt-lsp-lineage-asks-again-without-the-model-buffer ()
  "g in the lineage asks the server again, once the model's buffer is gone too."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.listNodes"
         :nodes [(:unique_id "model.shop.orders" :name "orders" :resource_type "model"
                             :package_name "shop" :original_file_path "models/marts/orders.sql"
                             :depends_on (:nodes []))]
         :error nil))
    ;; Another buffer of the project keeps the server running.
    (with-current-buffer (dbt-test-visit root "models/staging/stg_orders.sql")
      (dbt-lsp))
    (dbt-lsp-lineage "orders" "model.shop.orders")
    (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt lineage: orders*")))
      (kill-buffer (get-file-buffer (expand-file-name "models/marts/orders.sql" root)))
      (let ((asked (length (dbt-lsp-test-methods))))
        (revert-buffer)
        (dbt-test-wait (lambda () (> (length (dbt-lsp-test-methods)) asked)))))))

(ert-deftest dbt-lsp-names-the-node-it-cannot-read ()
  "A node of an unexpected shape among those of the lineage is reported."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.listNodes"
         :nodes [(:unique_id "model.shop.orders" :name "orders" :resource_type "model"
                             :package_name "shop" :original_file_path "models/marts/orders.sql"
                             :depends_on (:nodes [3]))]))
    (dbt-lsp-lineage "orders" "model.shop.orders")
    (dbt-lsp-test-message "dbt lsp: dbt\\.listNodes answered what dbt-mode cannot read")
    (should-not (get-buffer "*dbt lineage: orders*"))))

(ert-deftest dbt-lsp-says-when-the-server-answers-nothing-or-fails ()
  "A command that the server answers with null, or with an error, says so."
  (dbt-lsp-test-with-server root
      '(("workspace/executeCommand dbt.listNodes" :error "No nodes found" :nodes []))
    (dbt-lsp-show)
    (dbt-lsp-test-message "dbt lsp: dbt\\.show answered nothing")
    (dbt-lsp-lineage "orders" "model.shop.orders")
    (dbt-lsp-test-message "dbt lsp: dbt\\.listNodes failed: No nodes found")
    (should-not (get-buffer "*dbt rows: orders*"))))

(ert-deftest dbt-lsp-names-the-lens-it-cannot-read ()
  "A code lens of a CTE whose arguments are not a file and a CTE is reported."
  (dbt-lsp-test-with-server root nil
    (should (string-match-p "\\`dbt lsp: dbt\\.previewCte answered what dbt-mode cannot read"
                            (error-message-string
                             (should-error
                              (lsp--execute-command
                               (json-parse-string (json-encode (list :command "dbt.previewCte"
                                                                     :arguments (vector buffer-file-name)))
                                                  :null-object nil :false-object :json-false))))))))

(ert-deftest dbt-lsp-describes-a-node-from-dbt-lsp-plus ()
  "With a server that lists dbt-lsp-plus.nodeInfo, C-c C-o shows its node, with the proxy's summary, relation and tests.
A test, no node of the index, is no link; g asks the proxy again; a
null relation, as the proxy gives a disabled node, shows none.  Its
error, -32803 until the proxy's first parse, shows its reason; its null
answer, no such node, says so; then the manifest serves, as without the
proxy.  A server that does not list the command, as dbt lsp alone,
leaves the node to the manifest; eldoc of dbt-mode's own steps aside
for dbt lsp's hover."
  (let ((node '((unique_id . "model.shop.stg_orders") (name . "stg_orders") (resource_type . "model")
                (package_name . "shop") (summary . "view \"shop\".\"main\".\"stg_orders\"\ntags daily")
                (relation . "\"shop\".\"main\".\"stg_orders\"") (relation_name . "elsewhere")
                (tests . ["test.shop.not_null_stg_orders_order_id.81cfe2fe64"])
                (config . ((materialized . "view"))))))
    (dbt-lsp-test-with-server root `(("$commands" . ["dbt-lsp-plus.nodeInfo"])
                                     ("workspace/executeCommand dbt-lsp-plus.nodeInfo" . ,node))
      (switch-to-buffer (current-buffer))
      (dbt-test-goto "stg_orders')")
      (execute-kbd-macro (kbd "C-c C-o"))
      (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt node: model.shop.stg_orders*")))
        (should (equal (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n")
                       '("stg_orders, a model of shop"
                         "view \"shop\".\"main\".\"stg_orders\""
                         "tags daily"
                         "from dbt-lsp-plus"
                         ""
                         "Configuration"
                         "  relation      \"shop\".\"main\".\"stg_orders\""
                         "  materialized  view"
                         "Tests"
                         "  not_null_stg_orders_order_id"
                         "Used by, in the index"
                         "  analysis  order_counts"
                         "  model     orders"
                         "  snapshot  orders_snapshot"
                         "")))
        ;; A test is no node of the index: RET says so.
        (switch-to-buffer (current-buffer))
        (goto-char (point-min))
        (search-forward "not_null_stg_orders_order_id")
        (should (equal (cadr (should-error (execute-kbd-macro (kbd "RET")) :type 'user-error))
                       "No file or node here"))
        ;; g asks the proxy again, which has the node, not the manifest,
        ;; which this project lacks.
        (let ((inhibit-read-only t))
          (erase-buffer))
        (execute-kbd-macro (kbd "g"))
        (dbt-test-wait (lambda () (string-search "from dbt-lsp-plus" (buffer-string))))
        (kill-buffer)))
    ;; The proxy's null relation, as for a disabled node, is no relation.
    (dbt-lsp-test-with-server root `(("$commands" . ["dbt-lsp-plus.nodeInfo"])
                                     ("workspace/executeCommand dbt-lsp-plus.nodeInfo"
                                      . ,(append '((relation) (disabled . t))
                                                 (assq-delete-all 'relation (copy-alist node)))))
      (switch-to-buffer (current-buffer))
      (dbt-test-goto "stg_orders')")
      (execute-kbd-macro (kbd "C-c C-o"))
      (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt node: model.shop.stg_orders*")))
        (should-not (string-search "relation" (buffer-string)))
        (should (string-search "  disabled      yes" (buffer-string)))
        (kill-buffer)))
    (dolist (case '(((("$commands" . ["dbt-lsp-plus.nodeInfo"])
                      ("$errors" . (("workspace/executeCommand dbt-lsp-plus.nodeInfo"
                                     . ((code . -32803) (message . "No index yet: dbt parse runs"))))))
                     . "nodeInfo failed: No index yet: dbt parse runs")
                    ((("$commands" . ["dbt-lsp-plus.nodeInfo"])) . "nodeInfo answered nothing")))
      (dbt-lsp-test-with-server root (car case)
        (make-directory (expand-file-name "target" root))
        (write-region (concat "{\"nodes\": {\"model.shop.stg_orders\": {\"name\": \"stg_orders\","
                              " \"resource_type\": \"model\", \"package_name\": \"shop\"}}}")
                      nil (expand-file-name "target/manifest.json" root))
        (switch-to-buffer (current-buffer))
        (dbt-test-goto "stg_orders')")
        (execute-kbd-macro (kbd "C-c C-o"))
        (should (dbt-lsp-test-message (cdr case)))
        (with-current-buffer (dbt-test-wait (lambda () (get-buffer "*dbt node: model.shop.stg_orders*")))
          (should (string-prefix-p "stg_orders, a model of shop\nfrom target/manifest.json" (buffer-string)))
          (kill-buffer))))
    (dbt-lsp-test-with-server root nil
      (make-directory (expand-file-name "target" root))
      (write-region (concat "{\"nodes\": {\"model.shop.stg_orders\": {\"name\": \"stg_orders\","
                            " \"resource_type\": \"model\", \"package_name\": \"shop\"}}}")
                    nil (expand-file-name "target/manifest.json" root))
      (switch-to-buffer (current-buffer))
      (dbt-test-goto "stg_orders')")
      (execute-kbd-macro (kbd "C-c C-o"))
      (with-current-buffer "*dbt node: model.shop.stg_orders*"
        (should (string-prefix-p "stg_orders, a model of shop\nfrom target/manifest.json" (buffer-string)))
        (kill-buffer))
      ;; The manifest is held, but the server's hover says more.
      (let ((said nil))
        (dbt-node-eldoc (lambda (text &rest _) (setq said text)))
        (should-not said)))))

(ert-deftest dbt-lsp-says-that-the-manifest-is-missing-after-nodeinfo ()
  "When nodeInfo fails and the project has no manifest, C-c C-o says both, as messages, and signals nothing."
  (dbt-lsp-test-with-server root '(("$commands" . ["dbt-lsp-plus.nodeInfo"])
                                   ("$errors" . (("workspace/executeCommand dbt-lsp-plus.nodeInfo"
                                                  . ((code . -32803) (message . "No index yet: dbt parse runs"))))))
    (switch-to-buffer (current-buffer))
    (dbt-test-goto "stg_orders')")
    (let ((debug-on-error t))
      (execute-kbd-macro (kbd "C-c C-o"))
      (should (dbt-lsp-test-message "nodeInfo failed: No index yet: dbt parse runs"))
      (should (dbt-lsp-test-message "No readable target/manifest.json: run dbt parse first")))
    (should-not (with-current-buffer (messages-buffer)
                  (save-excursion
                    (goto-char dbt-lsp-test-messages-start)
                    (search-forward "Error processing message" nil t))))))

(ert-deftest dbt-lsp-breadcrumb-adds-its-symbols-to-lsp-mode-line ()
  "With dbt lsp alone, which announces no document symbols, dbt-breadcrumb-mode adds its own after lsp-mode's line.
lsp-mode turns its breadcrumbs on in each buffer it manages, and draws
the directories and the file without symbols; the header line then
names the file once, then the CTE and the block at point."
  (dbt-lsp-test-with-server root nil
    (save-window-excursion
      ;; Each command ends in the selected window's buffer.
      (switch-to-buffer (current-buffer))
      (should (bound-and-true-p lsp-headerline-breadcrumb-mode))
      (dbt-test-goto "where orders.order_date")
      (execute-kbd-macro (kbd "M-x dbt-breadcrumb-mode RET"))
      (execute-kbd-macro (kbd "C-e"))
      (ert-run-idle-timers)
      (let ((line (dbt-test-mode-line header-line-format)))
        (should (string-match-p "marts.* orders\\.sql > final > if is_incremental()\\'" line))
        (should (= 2 (length (split-string line "orders\\.sql"))))))))

(ert-deftest dbt-lsp-breadcrumb-steps-aside-for-the-symbols-of-the-server ()
  "With a server that announces document symbols, as dbt-lsp-plus does, the header line is lsp-mode's alone.
dbt-breadcrumb-mode on, the CTE at point is named once, as the server's
symbols name it, and nothing follows it."
  (dbt-lsp-test-with-server root
      (let ((range (lambda (start end) `(:start (:line ,start :character 0) :end (:line ,end :character 1)))))
        `(("$capabilities" (documentSymbolProvider . t))
          ("textDocument/documentSymbol"
           . [(:name "orders" :kind 23 :range ,(funcall range 10 12) :selectionRange ,(funcall range 10 10))
              (:name "final" :kind 23 :range ,(funcall range 18 30) :selectionRange ,(funcall range 18 18))])))
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (dbt-test-goto "where orders.order_date")
      (execute-kbd-macro (kbd "M-x dbt-breadcrumb-mode RET"))
      ;; lsp-mode asks for the symbols once idle, and draws them the next time.
      (ert-run-idle-timers)
      (dbt-test-wait (lambda () lsp--document-symbols))
      (execute-kbd-macro (kbd "C-e"))
      (ert-run-idle-timers)
      (let ((line (dbt-test-mode-line header-line-format)))
        (should (string-match-p "marts.* orders\\.sql .*final\\'" line))
        (should (= 2 (length (split-string line "final"))))))))

(ert-deftest dbt-lsp-breadcrumb-shows-its-own-without-lsp-mode-breadcrumbs ()
  "With a server that announces document symbols but lsp-mode's breadcrumbs off, dbt-breadcrumb-mode shows its whole line."
  (let ((lsp-headerline-breadcrumb-enable nil))
    (dbt-lsp-test-with-server root '(("$capabilities" (documentSymbolProvider . t)))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (should-not (bound-and-true-p lsp-headerline-breadcrumb-mode))
        (dbt-test-goto "where orders.order_date")
        (execute-kbd-macro (kbd "M-x dbt-breadcrumb-mode RET"))
        (execute-kbd-macro (kbd "C-e"))
        (ert-run-idle-timers)
        (should (equal (dbt-test-mode-line header-line-format)
                       " models > marts > orders.sql > final > if is_incremental()"))))))

(defconst dbt-lsp-test-watcher
  '("$requests" . [((method . "client/registerCapability")
                    (params (registrations . [((id . "watch") (method . "workspace/didChangeWatchedFiles")
                                               (registerOptions (watchers . [((globPattern . "**/*"))])))])))])
  "The answer that has the scripted server ask for a watcher of every file.
dbt lsp 2.0.9 asks for it right after `initialized'.")

(ert-deftest dbt-lsp-keeps-the-watchers-out-of-dbt-outputs ()
  "lsp-mode's file watchers, which dbt lsp asks for, report a model's change but nothing under the project's logs or target.
dbt writes there at each run and dbt lsp at each compilation: at each
event, dbt-lsp-plus would list the graph again, and dbt lsp compile.
The user's own entries of the option stay, and the directories logs and
target elsewhere are watched as before."
  (let ((dbt-lsp-test-watch-files t)
        (lsp-file-watch-ignored-directories (list "[/\\\\]\\.git\\'")))
    (dbt-lsp-test-with-server root (list dbt-lsp-test-watcher)
      (dbt-test-wait (lambda () (lsp--registered-capability "workspace/didChangeWatchedFiles")))
      (dolist (file '("logs/dbt.log" "target/run_results.json" "models/marts/new_model.sql"))
        (make-directory (file-name-directory (expand-file-name file root)) t)
        (write-region "select 1\n" nil (expand-file-name file root)))
      (let ((changed (lambda ()
                       (mapcan (lambda (message)
                                 (and (equal (plist-get message :method) "workspace/didChangeWatchedFiles")
                                      (mapcar (lambda (change) (plist-get change :uri))
                                              (plist-get (plist-get message :params) :changes))))
                               (dbt-lsp-test-received)))))
        ;; In batch, Emacs reads file notifications only as events.
        (dbt-test-wait (lambda () (or (seq-find (lambda (uri) (string-suffix-p "/models/marts/new_model.sql" uri))
                                                (funcall changed))
                                      (ignore (read-event nil nil 0.1)))))
        ;; The events of logs and target come first, if any come.
        (dotimes (_ 10)
          (read-event nil nil 0.1))
        (should-not (seq-find (lambda (uri)
                                (seq-some (lambda (directory)
                                            (string-prefix-p (expand-file-name directory (file-truename root))
                                                             (lsp--uri-to-path uri)))
                                          '("logs/" "target/")))
                              (funcall changed))))
      (should (member "[/\\\\]\\.git\\'" lsp-file-watch-ignored-directories))
      ;; Another project's logs, or a directory logs of this one's models,
      ;; are watched as before.
      (dolist (directory (list "/elsewhere/logs" (expand-file-name "models/logs" (file-truename root))))
        (should-not (seq-find (lambda (regexp) (string-match-p regexp directory)) lsp-file-watch-ignored-directories))))))

(ert-deftest dbt-lsp-keeps-the-watchers-out-by-true-names ()
  "A project opened through a symbolic link has its logs, target and target-path kept out by their true names.
lsp-mode watches, and matches, the true names of directories, as on
macOS, where /var is /private/var; the name of a root may hold
characters special to regexps.  It holds for a server that lsp-mode's
own command starts, not only `dbt-lsp'."
  (dbt-lsp-test-with-server root nil
    (let* ((project (expand-file-name "a+b[c]/" root))
           (link (make-temp-name (expand-file-name "dbt-link" temporary-file-directory)))
           (lsp-file-watch-ignored-directories nil)
           (buffer nil))
      (make-directory (expand-file-name "models" project) t)
      (write-region "name: 'linked'\nprofile: 'shop'\ntarget-path: 'build'\n" nil (expand-file-name "dbt_project.yml" project))
      (write-region "select 1 as id\n" nil (expand-file-name "models/one.sql" project))
      (make-symbolic-link (directory-file-name project) link)
      (unwind-protect
          (with-current-buffer (setq buffer (find-file-noselect (expand-file-name "models/one.sql" link)))
            (should (string-prefix-p link buffer-file-name))
            ;; lsp-mode's own command, as M-x lsp or a restart starts it.
            (dbt-lsp-add-project-folder)
            (lsp)
            (dbt-test-wait (lambda () (eq 'initialized (lsp--workspace-status (dbt-lsp-workspace)))))
            (dolist (directory '("logs" "target" "build"))
              (should (seq-find (lambda (regexp) (string-match-p regexp (expand-file-name directory (file-truename project))))
                                lsp-file-watch-ignored-directories))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))
        (delete-file link)))))

(provide 'dbt-lsp-test)
;;; dbt-lsp-test.el ends here
