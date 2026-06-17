# w32wm

A native Windows Window Manager (EXWM-like) extension for GNU Emacs.

`w32wm` allows you to embed native Windows applications (like browsers, terminal emulators, or chat clients) directly inside Emacs frames. It achieves this using a compiled C dynamic module that interfaces with the Win32 API (`SetParent`, `MoveWindow`, etc.).

## Prerequisites

- **Emacs 30.1+** with dynamic module support (`--with-modules`).
- **Windows 10/11**.
- **MinGW-w64** (or another GCC-compatible compiler on Windows) if you are building the DLL from source.

## Installation

### With use-package and straight.el

If you use `straight.el`, you can install it directly from GitHub:

```elisp
(use-package w32wm
  :straight (w32wm :type git :host github :repo "ANCPage/w32wm")
  :config
  ;; Define the default executable (like agy.exe or cmd.exe)
  (setq w32wm-default-program "C:/Users/Austin/AppData/Local/agy/bin/agy.exe")
  
  ;; Keybindings
  (global-set-key (kbd "C-c w a") #'w32wm-launch-agy)
  (global-set-key (kbd "C-c w l") #'w32wm-launch)
  (global-set-key (kbd "C-c w e") #'w32wm-embed)
  (global-set-key (kbd "C-c w d") #'w32wm-detach)
  (global-set-key (kbd "C-c w m") #'w32wm-toggle-mode)
  (global-set-key (kbd "C-c w w") #'w32wm-list))
```

*Note: You must download the `w32wm-core.dll` from the Releases page and place it into the cloned directory, or compile it locally.*

### Manual Installation (Windows System Native)

1. Clone the repository into your preferred projects folder or `.emacs.d`:
   ```powershell
   git clone https://github.com/ANCPage/w32wm.git D:\Development\Projects\w32wm
   ```
2. Download the pre-compiled `w32wm-core.dll` from the [Releases](https://github.com/ANCPage/w32wm/releases) tab and place it in the folder.
3. Add the following to your `init.el` (adjust the path to where you cloned it):

```elisp
(when (eq system-type 'windows-nt)
  (add-to-list 'load-path "D:/Development/Projects/w32wm")
  (require 'w32wm nil t)
  (when (featurep 'w32wm)
    ;; Default program for quick-launch (e.g., Antigravity CLI)
    (setq w32wm-default-program "C:/Users/Austin/AppData/Local/agy/bin/agy.exe")
    
    ;; Keybindings under C-c w prefix
    (global-set-key (kbd "C-c w a") #'w32wm-launch-agy)
    (global-set-key (kbd "C-c w l") #'w32wm-launch)
    (global-set-key (kbd "C-c w e") #'w32wm-embed)
    (global-set-key (kbd "C-c w d") #'w32wm-detach)
    (global-set-key (kbd "C-c w m") #'w32wm-toggle-mode)
    (global-set-key (kbd "C-c w w") #'w32wm-list)))
```

## Usage

- `M-x w32wm-launch`: Launch a program (e.g. `cmd.exe`) and embed its window in the current Emacs buffer.
- `M-x w32wm-embed`: Select a currently running Windows application and embed it.
- `M-x w32wm-detach`: Detach the embedded window and restore it to the Windows desktop.
- `M-x w32wm-toggle-mode`: Toggle between "Line Mode" (Emacs intercepts most keystrokes) and "Char Mode" (Input is forwarded directly to the application). Note: without a low-level keyboard hook, Char mode relies on native Windows focus mechanics.

## Pre-compiled Binaries
If you cannot compile the C module locally, you can download `w32wm-core.dll` from the Releases page and place it in the `w32wm` directory.
