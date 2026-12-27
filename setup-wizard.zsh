#!/usr/bin/env zsh
# Backwards-compatible wrapper for setup-wizard.sh (supports macOS & Linux)
SCRIPT_DIR="${0:A:h}"
exec bash "$SCRIPT_DIR/setup-wizard.sh" "$@"
