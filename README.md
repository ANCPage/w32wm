# w32wm

A native Windows Window Manager (EXWM-like) extension for GNU Emacs.

`w32wm` allows you to embed native Windows applications (like browsers, terminal emulators, or chat clients) directly inside Emacs frames. It achieves this using a compiled C dynamic module that interfaces with the Win32 API (`SetParent`, `MoveWindow`, etc.).

## Prerequisites

- **Emacs 30.1+** with dynamic module support (`--with-modules`).
- **Windows 10/11**.
- **MinGW-w64** (or another GCC-compatible compiler on Windows) if you are building the DLL from source.

## Installation

### With use-package and straight.el

```elisp
(use-package w32wm
  :straight (w32wm :type git :host github :repo "w32wm/w32wm"
                   :pre-build ("make"))
  :config
  ;; Optionally set a default program for quick-launch
  (setq w32wm-default-program "C:/path/to/your/app.exe")
  
  ;; Keybindings
  (global-set-key (kbd "C-c w l") #'w32wm-launch)
  (global-set-key (kbd "C-c w e") #'w32wm-embed)
  (global-set-key (kbd "C-c w d") #'w32wm-detach)
  (global-set-key (kbd "C-c w m") #'w32wm-toggle-mode)
  (global-set-key (kbd "C-c w w") #'w32wm-list))
```

### Manual Installation

1. Clone the repository:
   ```shell
   git clone https://github.com/w32wm/w32wm.git ~/.emacs.d/w32wm
   ```
2. Compile the DLL:
   ```shell
   cd ~/.emacs.d/w32wm
   make
   ```
3. Add to your `init.el`:
   ```elisp
   (add-to-list 'load-path (expand-file-name "w32wm" user-emacs-directory))
   (require 'w32wm)
   ```

## Usage

- `M-x w32wm-launch`: Launch a program (e.g. `cmd.exe`) and embed its window in the current Emacs buffer.
- `M-x w32wm-embed`: Select a currently running Windows application and embed it.
- `M-x w32wm-detach`: Detach the embedded window and restore it to the Windows desktop.
- `M-x w32wm-toggle-mode`: Toggle between "Line Mode" (Emacs intercepts most keystrokes) and "Char Mode" (Input is forwarded directly to the application). Note: without a low-level keyboard hook, Char mode relies on native Windows focus mechanics.

## Pre-compiled Binaries
If you cannot compile the C module locally, you can download `w32wm-core.dll` from the Releases page and place it in the `w32wm` directory.
