#!/usr/bin/env zsh
# Remote bootstrapper for https://github.com/atkhalsa/aws-agent-isolation
#
# Full interactive setup:
#   zsh -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.zsh)"
#
# Update helpers only (preserves /usr/local/etc/aws-vault-local.zsh):
#   zsh -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.zsh)" -- --update
set -euo pipefail

REPO="${AWS_AGENT_ISOLATION_REPO:-atkhalsa/aws-agent-isolation}"
BRANCH="${AWS_AGENT_ISOLATION_BRANCH:-main}"
TARBALL_URL="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: macOS is required." >&2
  exit 1
fi

TMPD="$(mktemp -d)"
{
  echo "Downloading ${REPO} (${BRANCH})..."
  curl -fsSL "$TARBALL_URL" | tar -xz -C "$TMPD"
  SRC_DIR="$(find "$TMPD" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  if [[ -z "$SRC_DIR" || ! -f "$SRC_DIR/setup-wizard.zsh" ]]; then
    echo "Error: Failed to extract repository archive." >&2
    exit 1
  fi

  if [[ "${1:-}" == "--update" ]]; then
    zsh -n "$SRC_DIR/aws-vault-helpers.zsh"
    sudo mkdir -p /usr/local/etc
    sudo cp "$SRC_DIR/aws-vault-helpers.zsh" /usr/local/etc/aws-vault-helpers.zsh
    sudo chown root:wheel /usr/local/etc/aws-vault-helpers.zsh
    sudo chmod 644 /usr/local/etc/aws-vault-helpers.zsh
    echo "Updated /usr/local/etc/aws-vault-helpers.zsh (preserved /usr/local/etc/aws-vault-local.zsh)."
    echo "Run: source ~/.zshrc"
  else
    chmod +x "$SRC_DIR/setup-wizard.zsh" "$SRC_DIR/install-agent-rules.zsh"
    zsh "$SRC_DIR/setup-wizard.zsh" </dev/tty
  fi
} always {
  rm -rf "$TMPD"
}
