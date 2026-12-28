#!/usr/bin/env bash
# Backwards-compatible curl bootstrapper (supports macOS & Linux, bash & zsh)
set -euo pipefail

REPO="${AWS_AGENT_ISOLATION_REPO:-atkhalsa/aws-agent-isolation}"
BRANCH="${AWS_AGENT_ISOLATION_BRANCH:-main}"
TARBALL_URL="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"

OS="$(uname -s)"
case "$OS" in
  Darwin) ROOT_GROUP="wheel" ;;
  Linux)  ROOT_GROUP="root" ;;
  *)
    echo "Error: Unsupported OS '$OS' (supported: macOS and Linux)." >&2
    exit 1
    ;;
esac

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT INT TERM

echo "Downloading ${REPO} (${BRANCH})..."
curl -fsSL "$TARBALL_URL" | tar -xz -C "$TMPD"
SRC_DIR="$(find "$TMPD" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [ -z "$SRC_DIR" ] || [ ! -f "$SRC_DIR/setup-wizard.sh" ]; then
  echo "Error: Failed to extract repository archive." >&2
  exit 1
fi

if [ "${1:-}" = "--audit" ]; then
  bash "$SRC_DIR/audit.sh"
elif [ "${1:-}" = "--update" ]; then
  bash -n "$SRC_DIR/aws-vault-helpers.zsh"
  command -v zsh >/dev/null 2>&1 && zsh -n "$SRC_DIR/aws-vault-helpers.zsh"
  sudo mkdir -p /usr/local/etc
  sudo cp "$SRC_DIR/aws-vault-helpers.zsh" /usr/local/etc/aws-vault-helpers.zsh
  sudo chown "root:${ROOT_GROUP}" /usr/local/etc/aws-vault-helpers.zsh
  sudo chmod 644 /usr/local/etc/aws-vault-helpers.zsh
  echo "Updated /usr/local/etc/aws-vault-helpers.zsh (preserved /usr/local/etc/aws-vault-local.zsh)."
  echo "Run: source ~/.zshrc  (or: source ~/.bashrc)"
else
  chmod +x "$SRC_DIR/setup-wizard.sh" "$SRC_DIR/setup-wizard.zsh" "$SRC_DIR/install-agent-rules.zsh"
  bash "$SRC_DIR/setup-wizard.sh" </dev/tty
fi
