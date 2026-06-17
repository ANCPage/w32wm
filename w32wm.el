;;; w32wm.el --- Windows Window Manager for Emacs (EXWM-like) -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;; Author: w32wm contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: window-manager, windows, win32
;; URL: https://github.com/w32wm/w32wm

;;; Commentary:
;;
;; w32wm is a Windows-compatible EXWM-like extension for Emacs.
;; It embeds external application windows inside Emacs frames using
;; the Win32 SetParent API, exposed via a C dynamic module.
;;
;; Usage:
;;   M-x w32wm-launch  - Launch an exe and embed its window
;;   M-x w32wm-embed   - Embed an already-running window
;;   M-x w32wm-detach  - Un-embed a window, restoring it to normal
;;   M-x w32wm-list    - List all managed windows
;;
;; Keybindings (when configured):
;;   C-c w l  - w32wm-launch
;;   C-c w e  - w32wm-embed
;;   C-c w d  - w32wm-detach
;;   C-c w m  - w32wm-toggle-mode (line/char mode)
;;   C-c w a  - w32wm-launch-agy (quick-launch agy.exe)

;;; Code:

(require 'cl-lib)

;; ============================================================
;; 1. Module Loading
;; ============================================================

(defgroup w32wm nil
  "Windows Window Manager for Emacs."
  :group 'environment
  :prefix "w32wm-")

(defcustom w32wm-module-path
  (expand-file-name "w32wm-core.dll" (file-name-directory (or load-file-name buffer-file-name)))
  "Path to the w32wm-core dynamic module DLL."
  :type 'file
  :group 'w32wm)

(defcustom w32wm-default-program nil
  "Default program path for `w32wm-launch-agy'."
  :type '(choice (const nil) string)
  :group 'w32wm)

(defcustom w32wm-agy-default-args '("--sandbox" "--dangerously-skip-permissions")
  "Default arguments to pass to agy.exe."
  :type '(repeat string)
  :group 'w32wm)

(defcustom w32wm-process-wait-time 3.0
  "Seconds to wait for a launched process to create its window."
  :type 'number
  :group 'w32wm)

(defcustom w32wm-poll-interval 0.5
  "Seconds between polling for embedded window liveness."
  :type 'number
  :group 'w32wm)

(defcustom w32wm-char-mode-escape-key "C-c w"
  "Key prefix to escape char mode."
  :type 'string
  :group 'w32wm)

(defcustom w32wm-auto-char-mode t
  "If non-nil, automatically enter Char mode when selecting an embedded window."
  :type 'boolean
  :group 'w32wm)

(defvar w32wm--module-loaded nil
  "Non-nil if the w32wm-core module has been loaded.")

(defun w32wm--ensure-module ()
  "Load the w32wm-core dynamic module if not already loaded."
  (unless w32wm--module-loaded
    (unless (file-exists-p w32wm-module-path)
      (error "w32wm: Module not found at %s. Run `make' in ~/.emacs.d/ to compile"
             w32wm-module-path))
    (module-load w32wm-module-path)
    (unless (featurep 'w32wm-core)
      (error "w32wm: Module loaded but feature 'w32wm-core not provided"))
    (setq w32wm--module-loaded t)
    (message "w32wm: Native module loaded successfully")))

;; ============================================================
;; 2. Client Data Structure
;; ============================================================

(cl-defstruct (w32wm-client (:constructor w32wm-client--create))
  "Tracks an embedded window."
  buffer          ; Emacs buffer associated with this client
  hwnd            ; Native HWND (integer)
  pid             ; Process ID
  process         ; Emacs process object (if we launched it)
  original-style  ; Saved WS_* styles for restoration
  original-ex-style ; Saved WS_EX_* styles
  title           ; Window title at embed time
  mode            ; 'line or 'char
  timer           ; Liveness polling timer
  thread-attached ; Non-nil if AttachThreadInput was called
  emacs-tid       ; Emacs thread ID
  app-tid)        ; Application thread ID

(defvar w32wm--clients nil
  "List of active `w32wm-client' structs.")

;; ============================================================
;; 3. Buffer / Mode Setup
;; ============================================================

(defvar-local w32wm--buffer-client nil
  "The `w32wm-client' associated with this buffer, if any.")

(defvar w32wm-mode-map
  (let ((map (make-sparse-keymap)))
    ;; In line mode, most keys are consumed by Emacs.
    ;; Only specific keys get forwarded to the app.
    (define-key map (kbd "C-c w m") #'w32wm-toggle-mode)
    (define-key map (kbd "C-c w d") #'w32wm-detach)
    (define-key map (kbd "C-c w f") #'w32wm--focus-app)
    map)
  "Keymap for w32wm-mode (line mode).")

(defun w32wm--forward-key ()
  "Forward the last pressed key to the embedded application."
  (interactive)
  (when w32wm--buffer-client
    (let* ((hwnd (w32wm-client-hwnd w32wm--buffer-client))
           (event last-command-event)
           ;; Strip modifiers to map the base key
           (base-event (event-basic-type event)))
      (when (w32wm--is-window hwnd)
        (cond
         ;; 1. Characters and standard control keys (Enter, Backspace, etc.)
         ;; Sending ONLY WM_CHAR prevents duplicate keystrokes and bypassed the need for shift-state tracking.
         ((integerp event)
          (let ((stripped (logand event #x3FFFFF)))
            (if (not (zerop (logand event ?\M-\0)))
                ;; It has a Meta/Alt modifier
                (progn
                  (w32wm--post-message hwnd (symbol-value 'w32wm-WM-SYSKEYDOWN) stripped 0)
                  (w32wm--post-message hwnd (symbol-value 'w32wm-WM-SYSCHAR) stripped 0))
              ;; No Meta, just normal character
              (w32wm--post-message hwnd (symbol-value 'w32wm-WM-CHAR) stripped 0))))
         
         ;; 2. Special keys (Arrow keys, etc.) which don't generate WM_CHAR
         ((symbolp base-event)
          (let ((vk (pcase base-event
                      ('up 38) ('down 40) ('left 37) ('right 39)
                      ('prior 33) ('next 34) ('home 36) ('end 35)
                      ('insert 45) ('delete 46) ('backspace 8)
                      ('return 13) ('tab 9) ('escape 27)
                      ('f1 112) ('f2 113) ('f3 114) ('f4 115)
                      ('f5 116) ('f6 117) ('f7 118) ('f8 119)
                      ('f9 120) ('f10 121) ('f11 122) ('f12 123)
                      ('kp-0 96) ('kp-1 97) ('kp-2 98) ('kp-3 99)
                      ('kp-4 100) ('kp-5 101) ('kp-6 102) ('kp-7 103)
                      ('kp-8 104) ('kp-9 105) ('apps 93) ('pause 19)
                      ('print 44)
                      (_ nil))))
            (when vk
              ;; Sending ONLY WM_KEYDOWN for special keys prevents duplicate strokes
              ;; because conhost.exe translates both DOWN and UP into key events!
              (w32wm--post-message hwnd (symbol-value 'w32wm-WM-KEYDOWN) vk 0)))))))))

(defvar w32wm-char-mode-map
  (let ((map (make-sparse-keymap))
        (esc-map (make-sparse-keymap)))
    ;; Map the configured escape key to the escape map
    (define-key esc-map (kbd "m") #'w32wm-toggle-mode)
    (define-key esc-map (kbd "d") #'w32wm-detach)
    (define-key map (kbd w32wm-char-mode-escape-key) esc-map)
    
    ;; Explicitly map C-c C-c to send a literal SIGINT (Ctrl+C) to the terminal
    (define-key map (kbd "C-c C-c") (lambda () (interactive)
                                      (when w32wm--buffer-client
                                        (let ((hwnd (w32wm-client-hwnd w32wm--buffer-client)))
                                          (when (w32wm--is-window hwnd)
                                            (w32wm--post-message hwnd (symbol-value 'w32wm-WM-CHAR) 3 0))))))
    
    ;; Pass standard Emacs prefixes through to avoid clumsy window switching
    (define-key map (kbd "C-x") (lookup-key global-map (kbd "C-x")))
    (define-key map (kbd "M-x") (lookup-key global-map (kbd "M-x")))
    (define-key map (kbd "C-h") (lookup-key global-map (kbd "C-h")))
    (define-key map (kbd "C-g") #'keyboard-quit)

    ;; Explicitly bind mouse clicks so they don't get caught by [t]
    (define-key map [down-mouse-1] #'mouse-drag-region)
    (define-key map [mouse-1] #'mouse-set-point)
    (define-key map [down-mouse-2] #'mouse-drag-region)
    (define-key map [mouse-2] #'mouse-set-point)
    (define-key map [down-mouse-3] #'mouse-drag-region)
    (define-key map [mouse-3] #'mouse-set-point)

    ;; Forward all other keystrokes to the Win32 window
    (define-key map [t] #'w32wm--forward-key)
    map)
  "Keymap for w32wm char mode.")

(define-derived-mode w32wm-mode special-mode "W32WM"
  "Major mode for buffers containing embedded Windows applications.

\\{w32wm-mode-map}"
  :group 'w32wm
  (setq buffer-read-only t)
  (setq cursor-type nil)  ; Hide cursor in embedded window buffers
  (add-hook 'kill-buffer-hook #'w32wm--on-buffer-kill nil t)
  ;; Track window size changes
  (add-hook 'window-size-change-functions #'w32wm--on-window-resize nil))

(define-minor-mode w32wm-char-minor-mode
  "Minor mode for char-mode input passthrough to embedded app."
  :lighter " [Char]"
  :keymap w32wm-char-mode-map
  (when w32wm-char-minor-mode
    ;; Entering char mode: attach thread input and focus the app
    (when w32wm--buffer-client
      (w32wm--focus-app))))

;; ============================================================
;; 4. Core Embedding Logic
;; ============================================================

(defun w32wm--get-emacs-hwnd (&optional frame)
  "Get the native HWND of the Emacs FRAME."
  (let* ((f (or frame (selected-frame)))
         (hwnd-val (or (frame-parameter f 'outer-window-id)
                       (frame-parameter f 'window-id))))
    (cond
     ((stringp hwnd-val) (string-to-number hwnd-val))
     ((integerp hwnd-val) hwnd-val)
     (t 0))))

(defun w32wm--embed-hwnd (hwnd &optional process title)
  "Embed window HWND into the current Emacs frame.
PROCESS is the Emacs process object if we launched it.
TITLE is the window title to display."
  (w32wm--ensure-module)

  (let ((emacs-hwnd (w32wm--get-emacs-hwnd)))
    (when (zerop emacs-hwnd)
      (error "w32wm: Cannot determine Emacs frame HWND"))

    ;; Validate the target window
    (unless (w32wm--is-window hwnd)
      (error "w32wm: Target HWND %d is not a valid window" hwnd))

    ;; Get thread info
    (let* ((thread-info (w32wm--get-window-thread hwnd))
           (app-tid (car thread-info))
           (app-pid (cdr thread-info))
           (emacs-tid (w32wm--get-current-thread-id))
           ;; Save original styles
           (orig-style (w32wm--get-window-style hwnd))
           (orig-ex-style (w32wm--get-window-ex-style hwnd))
           (win-title (or title (w32wm--get-window-text hwnd)))
           (buf-name (format "*W32WM: %s*"
                             (if (string-empty-p win-title) 
                                 (format "PID:%d" app-pid)
                               win-title)))
           (buf (generate-new-buffer buf-name)))

      ;; Create the client struct
      (let ((client (w32wm-client--create
                     :buffer buf
                     :hwnd hwnd
                     :pid app-pid
                     :process process
                     :original-style orig-style
                     :original-ex-style orig-ex-style
                     :title win-title
                     :mode 'line
                     :emacs-tid emacs-tid
                     :app-tid app-tid)))

        ;; Set up the buffer
        (with-current-buffer buf
          (w32wm-mode)
          (setq w32wm--buffer-client client)
          (let ((inhibit-read-only t))
            (insert (format "╔══════════════════════════════════════╗\n"
                            )
                    (format "║  W32WM Embedded Window               ║\n")
                    (format "║  App: %-30s ║\n"
                            (truncate-string-to-width win-title 30))
                    (format "║  PID: %-30d ║\n" app-pid)
                    (format "║  HWND: %-29d ║\n" hwnd)
                    (format "║  Mode: %-29s ║\n" "LINE")
                    (format "╠══════════════════════════════════════╣\n")
                    (format "║  C-c w m : Toggle line/char mode     ║\n")
                    (format "║  C-c w d : Detach window             ║\n")
                    (format "║  C-c w f : Focus application         ║\n")
                    (format "╚══════════════════════════════════════╝\n"))))

        ;; Display the buffer in a window split
        (let* ((win (display-buffer buf '(display-buffer-pop-up-window
                                          (inhibit-same-window . t)))))

          ;; Now reparent the external window
          ;; 1. Strip window chrome (title bar, borders)
          (let ((new-style (logand orig-style
                                   (lognot (logior
                                            (symbol-value 'w32wm-WS-OVERLAPPEDWINDOW)
                                            (symbol-value 'w32wm-WS-POPUP))))))
            (setq new-style (logior new-style
                                    (symbol-value 'w32wm-WS-CHILD)
                                    (symbol-value 'w32wm-WS-VISIBLE)
                                    (symbol-value 'w32wm-WS-CLIPSIBLINGS)))
            (w32wm--set-window-style hwnd new-style))

          ;; 2. Set WS_CLIPCHILDREN on Emacs frame to reduce flicker
          (let* ((emacs-style (w32wm--get-window-style emacs-hwnd))
                 (new-emacs-style (logior emacs-style
                                          (symbol-value 'w32wm-WS-CLIPCHILDREN))))
            (w32wm--set-window-style emacs-hwnd new-emacs-style))

          ;; 3. Reparent
          (w32wm--set-parent hwnd emacs-hwnd)

          ;; 4. Position to fill the Emacs window area
          (when win
            (w32wm--fit-to-window client win))

          ;; 5. Show the window
          (w32wm--show-window hwnd (symbol-value 'w32wm-SW-SHOW))

          ;; 6. Apply frame change
          (w32wm--set-window-pos hwnd 0 0 0 0
                                 (logior (symbol-value 'w32wm-SWP-NOMOVE)
                                         (symbol-value 'w32wm-SWP-NOSIZE)
                                         (symbol-value 'w32wm-SWP-NOZORDER)
                                         (symbol-value 'w32wm-SWP-FRAMECHANGED)))

          ;; 7. Start liveness timer
          (setf (w32wm-client-timer client)
                (run-with-timer w32wm-poll-interval w32wm-poll-interval
                                #'w32wm--check-liveness client))

          ;; Register client
          (push client w32wm--clients)

          ;; Select the buffer
          (when win
            (select-window win))

          (message "w32wm: Embedded '%s' (HWND: %d, PID: %d)"
                   win-title hwnd app-pid)
          client)))))

(defun w32wm--fit-to-window (client &optional win)
  "Resize the embedded window of CLIENT to fill Emacs window WIN."
  (let* ((win (or win (get-buffer-window (w32wm-client-buffer client))))
         (hwnd (w32wm-client-hwnd client)))
    (when (and win (w32wm--is-window hwnd))
      ;; Get window pixel dimensions
      (let* ((edges (window-pixel-edges win))
             (body-edges (window-body-pixel-edges win))
             (x (nth 0 body-edges))
             (y (nth 1 body-edges))
             (w (- (nth 2 body-edges) x))
             (h (- (nth 3 body-edges) y))
             ;; Convert from frame-relative to be relative to the Emacs
             ;; client area. window-body-pixel-edges returns frame-relative
             ;; coords, but after SetParent the child coordinates are
             ;; relative to the Emacs frame's client area.
             )
        ;; Position embedded window to cover the Emacs window body
        (w32wm--move-window hwnd x y w h)))))

;; ============================================================
;; 5. Lifecycle Management
;; ============================================================

(defun w32wm--on-buffer-kill ()
  "Called when a w32wm buffer is killed. Detach the embedded window."
  (when w32wm--buffer-client
    (w32wm--detach-client w32wm--buffer-client t)))

(defun w32wm--detach-client (client &optional buffer-being-killed)
  "Detach the embedded window from CLIENT.
If BUFFER-BEING-KILLED is non-nil, don't try to kill the buffer."
  (w32wm--ensure-module)

  ;; Cancel timer
  (when (w32wm-client-timer client)
    (cancel-timer (w32wm-client-timer client))
    (setf (w32wm-client-timer client) nil))

  ;; Detach thread input if attached
  (when (w32wm-client-thread-attached client)
    (ignore-errors
      (w32wm--attach-thread-input
       (w32wm-client-emacs-tid client)
       (w32wm-client-app-tid client)
       nil))
    (setf (w32wm-client-thread-attached client) nil))

  (let ((hwnd (w32wm-client-hwnd client)))
    (when (w32wm--is-window hwnd)
      ;; Un-parent (set parent to desktop)
      (ignore-errors (w32wm--set-parent hwnd 0))

      ;; Restore original styles
      (ignore-errors
        (w32wm--set-window-style hwnd (w32wm-client-original-style client)))
      (ignore-errors
        (w32wm--set-window-ex-style hwnd (w32wm-client-original-ex-style client)))

      ;; Apply frame change and show
      (ignore-errors
        (w32wm--set-window-pos hwnd 0 0 0 0
                               (logior (symbol-value 'w32wm-SWP-NOMOVE)
                                       (symbol-value 'w32wm-SWP-NOSIZE)
                                       (symbol-value 'w32wm-SWP-NOZORDER)
                                       (symbol-value 'w32wm-SWP-FRAMECHANGED)
                                       (symbol-value 'w32wm-SWP-SHOWWINDOW))))
      (ignore-errors
        (w32wm--show-window hwnd (symbol-value 'w32wm-SW-RESTORE)))))

  ;; Remove from client list
  (setq w32wm--clients (delq client w32wm--clients))

  ;; Kill the buffer
  (unless buffer-being-killed
    (let ((buf (w32wm-client-buffer client)))
      (when (buffer-live-p buf)
        (kill-buffer buf))))

  (message "w32wm: Detached '%s'" (w32wm-client-title client)))

(defun w32wm--check-liveness (client)
  "Check if the embedded window of CLIENT is still alive."
  (let ((hwnd (w32wm-client-hwnd client)))
    (unless (w32wm--is-window hwnd)
      ;; Window is gone, clean up
      (message "w32wm: Window '%s' closed by application"
               (w32wm-client-title client))
      (w32wm--detach-client client))))

;; ============================================================
;; 6. Focus Management
;; ============================================================

(defun w32wm--attach-input (hwnd)
  "Attach thread input between Emacs and the window HWND."
  (let* ((thread-info (w32wm--get-window-thread hwnd))
         (app-tid (car thread-info))
         (emacs-tid (w32wm--get-current-thread-id)))
    (when (/= emacs-tid app-tid)
      (w32wm--attach-thread-input emacs-tid app-tid t))))

(defun w32wm--focus-app ()
  "Give keyboard focus to the embedded application in this buffer."
  (interactive)
  (when w32wm--buffer-client
    (let ((hwnd (w32wm-client-hwnd w32wm--buffer-client)))
      (when (w32wm--is-window hwnd)
        (w32wm--attach-input hwnd)
        (setf (w32wm-client-thread-attached w32wm--buffer-client) t)
        (w32wm--set-focus hwnd)
        ;; Forcefully tell the window it has focus to wake up conhost.exe
        (ignore-errors
          (w32wm--post-message hwnd 7 0 0) ;; WM_SETFOCUS
          (w32wm--post-message hwnd 6 1 0)) ;; WM_ACTIVATE
        (message "w32wm: Focus given to '%s'"
                 (w32wm-client-title w32wm--buffer-client))))))

;; ============================================================
;; 7. Window Resize Tracking
;; ============================================================

(defun w32wm--on-window-resize (frame)
  "Called when windows in FRAME are resized. Update embedded windows."
  (dolist (client w32wm--clients)
    (let ((buf (w32wm-client-buffer client)))
      (when (buffer-live-p buf)
        (let ((win (get-buffer-window buf frame)))
          (when win
            (w32wm--fit-to-window client win)))))))

;; ============================================================
;; 8. Interactive Commands
;; ============================================================

;;;###autoload
(defun w32wm-launch (program &optional args force-console)
  "Launch PROGRAM and embed its window in Emacs.
ARGS is an optional list of command-line arguments.
If FORCE-CONSOLE is non-nil, prefixes the launch with `conhost.exe` to bypass modern tabbed terminals."
  (interactive "fProgram to launch: ")
  (w32wm--ensure-module)

  (let* ((program (expand-file-name program))
         (proc-name (format "w32wm-%s" (file-name-nondirectory program)))
         ;; 1. Snapshot windows BEFORE launching
         (old-windows (w32wm--get-top-windows))
         ;; 2. Launch process fully detached (prevents Emacs from capturing stdout/stderr which causes blank consoles)
         (proc nil))
    
    (if force-console
        (w32-shell-execute "open" "conhost.exe" (format "\"%s\" %s" program (mapconcat #'identity args " ")))
      (w32-shell-execute "open" program (mapconcat #'identity args " ")))

    (message "w32wm: Launched %s, waiting for window..."
             (file-name-nondirectory program))

    ;; 3. Poll for new windows
    (let ((hwnd 0)
          (attempts 0)
          (max-attempts (ceiling (/ w32wm-process-wait-time 0.1))))
      (while (and (zerop hwnd) (< attempts max-attempts))
        (sit-for 0.1)
        (let* ((new-windows (w32wm--get-top-windows))
               (diff (cl-set-difference new-windows old-windows)))
          (if diff
              (setq hwnd (car diff))
            (setq attempts (1+ attempts)))))

      (if (zerop hwnd)
          (progn
            (message "w32wm: Could not find window for %s after %.1fs"
                     (file-name-nondirectory program) w32wm-process-wait-time)
            nil)
        (w32wm--embed-hwnd hwnd proc
                           (file-name-nondirectory program))))))

;;;###autoload
(defun w32wm-launch-agy ()
  "Quick-launch agy.exe embedded in Emacs."
  (interactive)
  (unless w32wm-default-program
    (error "w32wm: Set `w32wm-default-program' first"))
  (w32wm-launch w32wm-default-program w32wm-agy-default-args t))

;;;###autoload
(defun w32wm-embed ()
  "Embed an already-running window by selecting from visible windows."
  (interactive)
  (w32wm--ensure-module)

  ;; Use PowerShell to list visible windows with their handles
  (let* ((ps-output (shell-command-to-string
                     "powershell -NoProfile -Command \"Get-Process | Where-Object {$_.MainWindowTitle -ne ''} | Select-Object Id, MainWindowHandle, MainWindowTitle | Format-Table -HideTableHeaders -AutoSize\""))
         (lines (split-string (string-trim ps-output) "\n" t))
         (choices (mapcar
                   (lambda (line)
                     (let ((parts (split-string (string-trim line) "\\s+" t)))
                       (when (>= (length parts) 3)
                         (let ((pid (nth 0 parts))
                               (hwnd (nth 1 parts))
                               (title (string-join (nthcdr 2 parts) " ")))
                           (cons (format "[PID:%s HWND:%s] %s" pid hwnd title)
                                 (string-to-number hwnd))))))
                   lines))
         (choices (delq nil choices)))

    (unless choices
      (error "w32wm: No visible windows found"))

    (let* ((selection (completing-read "Embed window: " choices nil t))
           (hwnd (cdr (assoc selection choices))))
      (when hwnd
        (w32wm--embed-hwnd hwnd nil nil)))))

;;;###autoload
(defun w32wm-detach ()
  "Detach the embedded window in the current buffer."
  (interactive)
  (if w32wm--buffer-client
      (w32wm--detach-client w32wm--buffer-client)
    ;; If not in a w32wm buffer, let user pick
    (let* ((choices (mapcar
                     (lambda (c)
                       (cons (format "%s (HWND:%d)"
                                     (w32wm-client-title c)
                                     (w32wm-client-hwnd c))
                             c))
                     w32wm--clients))
           (selection (completing-read "Detach window: " choices nil t))
           (client (cdr (assoc selection choices))))
      (when client
        (w32wm--detach-client client)))))

;;;###autoload
(defun w32wm-toggle-mode ()
  "Toggle between line mode and char mode for the current embedded window."
  (interactive)
  (unless w32wm--buffer-client
    (error "w32wm: Not in a w32wm buffer"))

  (let ((client w32wm--buffer-client))
    (if (eq (w32wm-client-mode client) 'line)
        ;; Switch to char mode
        (progn
          (setf (w32wm-client-mode client) 'char)
          (w32wm-char-minor-mode 1)
          ;; Attach thread input and focus app
          (w32wm--attach-input (w32wm-client-hwnd client))
          (setf (w32wm-client-thread-attached client) t)
          (w32wm--set-focus (w32wm-client-hwnd client))
          ;; Update mode line indicator
          (let ((inhibit-read-only t))
            (save-excursion
              (goto-char (point-min))
              (when (re-search-forward "Mode: \\(LINE\\|CHAR\\)" nil t)
                (replace-match "Mode: CHAR"))))
          (message "w32wm: Char mode - keys go to application (C-c w m to toggle back)"))

      ;; Switch to line mode
      (setf (w32wm-client-mode client) 'line)
      (w32wm-char-minor-mode -1)
      ;; Detach thread input
      (when (w32wm-client-thread-attached client)
        (ignore-errors
          (w32wm--attach-thread-input
           (w32wm-client-emacs-tid client)
           (w32wm-client-app-tid client)
           nil))
        (setf (w32wm-client-thread-attached client) nil))
      ;; Update mode line indicator
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char (point-min))
          (when (re-search-forward "Mode: \\(LINE\\|CHAR\\)" nil t)
            (replace-match "Mode: LINE"))))
      (message "w32wm: Line mode - keys go to Emacs"))))

;;;###autoload
(defun w32wm-list ()
  "List all currently embedded windows."
  (interactive)
  (if (null w32wm--clients)
      (message "w32wm: No embedded windows")
    (let ((buf (get-buffer-create "*W32WM Windows*")))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert "W32WM Embedded Windows\n")
          (insert "======================\n\n")
          (insert (format "%-8s %-8s %-6s %-30s %s\n"
                          "HWND" "PID" "Mode" "Title" "Buffer"))
          (insert (make-string 78 ?─) "\n")
          (dolist (c w32wm--clients)
            (insert (format "%-8d %-8d %-6s %-30s %s\n"
                            (w32wm-client-hwnd c)
                            (w32wm-client-pid c)
                            (symbol-name (w32wm-client-mode c))
                            (truncate-string-to-width
                             (w32wm-client-title c) 30)
                            (buffer-name (w32wm-client-buffer c)))))))
      (display-buffer buf))))

;;;###autoload
(defun w32wm-detach-all ()
  "Detach all embedded windows."
  (interactive)
  (let ((clients (copy-sequence w32wm--clients)))
    (dolist (client clients)
      (ignore-errors (w32wm--detach-client client))))
  (message "w32wm: All windows detached"))

;; ============================================================
;; 9. Cleanup on Emacs Exit
;; ============================================================

(defun w32wm--cleanup-on-exit ()
  "Detach all embedded windows when Emacs exits."
  (ignore-errors (w32wm-detach-all)))

(add-hook 'kill-emacs-hook #'w32wm--cleanup-on-exit)

;; ============================================================
;; 10. Window Selection Change Hook (Focus)
;; ============================================================

(defun w32wm--on-window-selection-change (frame)
  "Handle window selection changes in FRAME for focus management."
  (let* ((win (frame-selected-window frame))
         (buf (window-buffer win)))
    
    ;; Aggressively detach inputs from all clients that are NOT currently selected
    (dolist (client w32wm--clients)
      (when (and (w32wm-client-thread-attached client)
                 (not (eq (w32wm-client-buffer client) buf)))
        (ignore-errors
          (w32wm--attach-thread-input
           (w32wm-client-emacs-tid client)
           (w32wm-client-app-tid client)
           nil))
        (setf (w32wm-client-thread-attached client) nil)))

    (when (buffer-live-p buf)
      (with-current-buffer buf
        (if w32wm--buffer-client
            (progn
              ;; Automatically switch to char mode if not already
              (when w32wm-auto-char-mode
                (unless (eq (w32wm-client-mode w32wm--buffer-client) 'char)
                  (setf (w32wm-client-mode w32wm--buffer-client) 'char)
                  (w32wm-char-minor-mode 1)
                  (save-excursion
                    (goto-char (point-min))
                    (when (re-search-forward "Mode: \\(LINE\\|CHAR\\)" nil t)
                      (replace-match "Mode: CHAR")))))
              ;; Focus the app
              (w32wm--focus-app))
          ;; Else, this is a normal Emacs buffer. Ensure Emacs regains OS focus.
          (let ((emacs-hwnd (w32wm--get-emacs-hwnd frame)))
            (when (and emacs-hwnd (> emacs-hwnd 0))
              (ignore-errors (w32wm--set-focus emacs-hwnd)))))))))

(add-hook 'window-selection-change-functions #'w32wm--on-window-selection-change)

;; ============================================================
;; 11. Window State Change Hook (Visibility)
;; ============================================================

(defun w32wm--on-window-state-change (frame)
  "Show or hide embedded windows based on buffer visibility in FRAME."
  (dolist (client w32wm--clients)
    (let* ((buf (w32wm-client-buffer client))
           (win (get-buffer-window buf frame))
           (hwnd (w32wm-client-hwnd client)))
      (when (w32wm--is-window hwnd)
        (if win
            (progn
              (w32wm--show-window hwnd (symbol-value 'w32wm-SW-SHOW))
              (w32wm--fit-to-window client win))
          (w32wm--show-window hwnd (symbol-value 'w32wm-SW-HIDE)))))))

(add-hook 'window-state-change-functions #'w32wm--on-window-state-change)

(provide 'w32wm)
;;; w32wm.el ends here
