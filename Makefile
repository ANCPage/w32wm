# w32wm Makefile - Build the Emacs dynamic module for Win32 window management
#
# Usage:
#   make              - Build w32wm-core.dll
#   make clean        - Remove build artifacts
#
# Prerequisites:
#   - MinGW-w64 gcc (installed via: winget install BrechtSanders.WinLibs.POSIX.UCRT)
#   - Emacs 30+ with emacs-module.h

CC ?= gcc
EMACS_INCLUDE ?= "C:/Program Files/Emacs/emacs-30.1/include"

CFLAGS = -shared -O2 -Wall -Wno-cast-function-type
LIBS = -luser32 -lkernel32

TARGET = w32wm-core.dll
SOURCE = w32wm-core.c

.PHONY: all clean

all: $(TARGET)

$(TARGET): $(SOURCE)
	$(CC) $(CFLAGS) -I$(EMACS_INCLUDE) -o $@ $< $(LIBS)
	@echo "Build successful: $(TARGET)"

clean:
	-del /f $(TARGET) 2>nul
	@echo "Cleaned."
