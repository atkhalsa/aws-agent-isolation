#!/usr/bin/env bash
# Interactive Setup Wizard (macOS & Linux): Isolate AWS CLI prod/partner credentials from AI agents.
# Safe & idempotent: backs up ~/.aws before making changes and skips already-configured steps.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "${1:-}" = "--audit" ]; then
  exec bash "$SCRIPT_DIR/audit.sh"
fi

HELPERS_SRC="$SCRIPT_DIR/aws-vault-helpers.zsh"
AGENT_RULES_SCRIPT="$SCRIPT_DIR/install-agent-rules.zsh"
VAULT_USER="_awsprod"
VAULT_HOME="/var/awsprod"
INSTALL_PATH="/usr/local/etc/aws-vault-helpers.zsh"
LOCAL_CONFIG_PATH="/usr/local/etc/aws-vault-local.zsh"

OS="$(uname -s)"
case "$OS" in
  Darwin)
    ROOT_GROUP="wheel"
    AUTH_DESC="Touch ID (macOS sudo)"
    ;;
  Linux)
    ROOT_GROUP="root"
    AUTH_DESC="sudo password / fingerprint / YubiKey"
    ;;
  *)
    echo "Error: Unsupported OS '$OS' (supported: macOS and Linux)." >&2
    exit 1
    ;;
esac

# --- Preflight checks ---
for cmd in aws python3 sudo visudo; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' not found." >&2
    exit 1
  fi
done

if [ "$OS" = "Darwin" ] && ! command -v dscl >/dev/null 2>&1; then
  echo "Error: Required command 'dscl' not found." >&2
  exit 1
fi
if [ "$OS" = "Linux" ] && ! command -v useradd >/dev/null 2>&1; then
  echo "Error: Required command 'useradd' not found." >&2
  exit 1
fi

if [ ! -f "$HELPERS_SRC" ]; then
  echo "Error: Could not find $HELPERS_SRC next to this script." >&2
  exit 1
fi

echo ""
echo "=============================================================="
echo "  AWS Agent Isolation — Interactive Setup Wizard ($OS)"
echo "=============================================================="
echo "This wizard will:"
if [ "$OS" = "Darwin" ]; then
  echo "  1) Enable Touch ID for sudo (/etc/pam.d/sudo_local)"
else
  echo "  1) Check sudo authentication (password / PAM fingerprint / YubiKey)"
fi
echo "  2) Create hidden system user '$VAULT_USER' with 0700 home '$VAULT_HOME'"
echo "  3) Require fresh $AUTH_DESC on every '$VAULT_USER' command (timestamp_timeout=0)"
echo "  4) Back up ~/.aws, move master config/creds into '$VAULT_HOME/.aws', and"
echo "     let you choose which dev/RO profiles remain visible to AI agents"
echo "  5) Install root-owned helpers to '$INSTALL_PATH' + local config '$LOCAL_CONFIG_PATH'"
echo "     and wire into ~/.zshrc and/or ~/.bashrc"
echo "  6) Optionally install global AWS rules for AI coding agents"
echo ""
printf "Proceed? [y/N]: "
read -r confirm
case "$confirm" in
  [yY]|[yY][eE][sS]) ;;
  *) echo "Aborted."; exit 0 ;;
esac

# --- Step 1: Sudo authentication gate ---
echo ""
echo "=== Step 1/6: Configure sudo authentication ==="
if [ "$OS" = "Darwin" ]; then
  if [ -f /etc/pam.d/sudo_local ] && grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_tid\.so' /etc/pam.d/sudo_local; then
    echo "  Touch ID already enabled in /etc/pam.d/sudo_local."
  elif [ -f /etc/pam.d/sudo_local.template ]; then
    sudo cp /etc/pam.d/sudo_local.template /etc/pam.d/sudo_local
    sudo sed -i '' 's/^#auth/auth/' /etc/pam.d/sudo_local
    echo "  Enabled pam_tid.so in /etc/pam.d/sudo_local."
  else
    printf 'auth       sufficient     pam_tid.so\n' | sudo tee /etc/pam.d/sudo_local >/dev/null
    echo "  Created /etc/pam.d/sudo_local with pam_tid.so."
  fi
else
  if grep -Eq 'pam_fprintd\.so|pam_u2f\.so' /etc/pam.d/sudo /etc/pam.d/common-auth /etc/pam.d/system-auth 2>/dev/null; then
    echo "  Biometric / hardware-key PAM module already detected for sudo."
  else
    echo "  Using standard Linux sudo password prompt to gate every vault call."
    echo "  (Optional: configure pam_fprintd.so for fingerprint or pam_u2f.so for YubiKey.)"
  fi
fi

# --- Step 2: Create hidden system user _awsprod ---
echo ""
echo "=== Step 2/6: Hidden system vault user ($VAULT_USER) ==="
if id "$VAULT_USER" >/dev/null 2>&1; then
  echo "  User '$VAULT_USER' already exists."
else
  if [ "$OS" = "Darwin" ]; then
    AWS_UID="$(python3 - <<'PY'
import subprocess
out = subprocess.check_output(["dscl", ".", "-list", "/Users", "UniqueID"], text=True)
used = {int(line.split()[1]) for line in out.splitlines() if len(line.split()) >= 2 and line.split()[1].isdigit()}
for uid in range(450, 499):
    if uid not in used:
        print(uid)
        break
else:
    raise SystemExit("No unused UID available in 450-498")
PY
)"
    echo "  Creating hidden user '$VAULT_USER' (UID $AWS_UID)..."
    sudo dscl . -create "/Users/$VAULT_USER"
    sudo dscl . -create "/Users/$VAULT_USER" UniqueID "$AWS_UID"
    sudo dscl . -create "/Users/$VAULT_USER" PrimaryGroupID 65534
    sudo dscl . -create "/Users/$VAULT_USER" UserShell /usr/bin/false
    sudo dscl . -create "/Users/$VAULT_USER" NFSHomeDirectory "$VAULT_HOME"
    sudo dscl . -create "/Users/$VAULT_USER" IsHidden 1
  else
    NOLOGIN="/usr/sbin/nologin"
    [ -x "$NOLOGIN" ] || NOLOGIN="/sbin/nologin"
    [ -x "$NOLOGIN" ] || NOLOGIN="/bin/false"
    echo "  Creating system user '$VAULT_USER' (shell: $NOLOGIN)..."
    sudo useradd --system --user-group --home-dir "$VAULT_HOME" --create-home --shell "$NOLOGIN" "$VAULT_USER"
  fi
fi

VAULT_GROUP="$(id -gn "$VAULT_USER")"
sudo mkdir -p "$VAULT_HOME/.aws"
sudo chown -R "${VAULT_USER}:${VAULT_GROUP}" "$VAULT_HOME"
sudo chmod 700 "$VAULT_HOME" "$VAULT_HOME/.aws"
echo "  Secured $VAULT_HOME (owner ${VAULT_USER}:${VAULT_GROUP}, mode 700)."

# --- Step 3: Zero-timeout sudoers rule ---
echo ""
echo "=== Step 3/6: Enforce fresh authentication on every $VAULT_USER call ==="
TMP_SUDOERS="$(mktemp)"
printf 'Defaults>%s timestamp_timeout=0\n' "$VAULT_USER" > "$TMP_SUDOERS"
if sudo visudo -cf "$TMP_SUDOERS" >/dev/null 2>&1; then
  sudo mkdir -p /etc/sudoers.d
  sudo cp "$TMP_SUDOERS" /etc/sudoers.d/awsprod
  sudo chown "root:${ROOT_GROUP}" /etc/sudoers.d/awsprod
  sudo chmod 440 /etc/sudoers.d/awsprod
  rm -f "$TMP_SUDOERS"
  echo "  Installed /etc/sudoers.d/awsprod (validated with visudo)."
  if [ "$OS" = "Linux" ] && ! sudo grep -Eq '^[@#]includedir[[:space:]]+/etc/sudoers\.d' /etc/sudoers 2>/dev/null; then
    echo "  WARNING: /etc/sudoers does not appear to include /etc/sudoers.d — verify with 'sudo visudo'." >&2
  fi
else
  rm -f "$TMP_SUDOERS"
  echo "Error: sudoers validation failed; aborting." >&2
  exit 1
fi

# --- Step 4: Backup, copy to vault, and interactively prune normal ~/.aws ---
echo ""
echo "=== Step 4/6: Migrate ~/.aws into $VAULT_HOME/.aws ==="
BACKUP_DIR=""
if [ -d "$HOME/.aws" ]; then
  BACKUP_DIR="$HOME/.aws.backup.$(date +%Y%m%d-%H%M%S)"
  cp -a "$HOME/.aws" "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  echo "  Backed up ~/.aws -> $BACKUP_DIR"

  if [ -f "$HOME/.aws/config" ]; then
    if sudo test -f "$VAULT_HOME/.aws/config"; then
      printf "  %s/.aws/config already exists. Overwrite with current ~/.aws/config? [y/N]: " "$VAULT_HOME"
      read -r ow
      case "$ow" in
        [yY]|[yY][eE][sS]) sudo cp "$HOME/.aws/config" "$VAULT_HOME/.aws/config" ;;
      esac
    else
      sudo cp "$HOME/.aws/config" "$VAULT_HOME/.aws/config"
    fi
  fi

  if [ -f "$HOME/.aws/credentials" ]; then
    if sudo test -f "$VAULT_HOME/.aws/credentials"; then
      printf "  %s/.aws/credentials already exists. Overwrite with current ~/.aws/credentials? [y/N]: " "$VAULT_HOME"
      read -r owc
      case "$owc" in
        [yY]|[yY][eE][sS]) sudo cp "$HOME/.aws/credentials" "$VAULT_HOME/.aws/credentials" ;;
      esac
    else
      sudo cp "$HOME/.aws/credentials" "$VAULT_HOME/.aws/credentials"
    fi
  fi

  sudo chown -R "${VAULT_USER}:${VAULT_GROUP}" "$VAULT_HOME/.aws"
  sudo find "$VAULT_HOME/.aws" -maxdepth 1 -type f -exec chmod 600 {} +
  echo "  Copied master AWS files into $VAULT_HOME/.aws (mode 600)."
else
  echo "  No ~/.aws directory found yet; you can populate $VAULT_HOME/.aws/config later."
fi

VAULT_SUMMARY="$(sudo python3 - "$VAULT_HOME/.aws" <<'PY'
import configparser, json, os, sys

aws_dir = sys.argv[1]
conf = configparser.RawConfigParser()
cred = configparser.RawConfigParser()
if os.path.exists(os.path.join(aws_dir, "config")):
    conf.read(os.path.join(aws_dir, "config"))
if os.path.exists(os.path.join(aws_dir, "credentials")):
    cred.read(os.path.join(aws_dir, "credentials"))

profiles = {}
for sec in conf.sections():
    if sec.startswith("sso-session "):
        continue
    name = sec[8:] if sec.startswith("profile ") else sec
    items = dict(conf.items(sec))
    kind = "sso" if ("sso_session" in items or "sso_start_url" in items) else ("role" if "role_arn" in items else "config")
    profiles[name] = {"name": name, "kind": kind, "region": items.get("region", "")}

for sec in cred.sections():
    key = cred.get(sec, "aws_access_key_id", fallback="")
    entry = profiles.setdefault(sec, {"name": sec, "kind": "creds", "region": ""})
    if key.startswith("AKIA"):
        entry["kind"] = "iam-user-AKIA"
    elif key.startswith("ASIA") and entry["kind"] == "creds":
        entry["kind"] = "temp-STS"

print(json.dumps(list(profiles.values())))
PY
)"

ALLOWLIST_ITEMS=""
DEFAULT_REFRESH_PROFILE=""

if [ "$VAULT_SUMMARY" != "[]" ]; then
  echo ""
  echo "  Detected profiles in your vault:"
  python3 - "$VAULT_SUMMARY" <<'PY'
import json, sys
items = json.loads(sys.argv[1])
for i, p in enumerate(items, 1):
    name, kind, region = p["name"], p["kind"], p["region"] or "-"
    note = ""
    if kind == "iam-user-AKIA":
        note = "  [static key — keep in vault; use aws-refresh-ro for agents]"
    elif "prod" in name.lower() and not name.lower().endswith("-ro"):
        note = "  [PROD WRITE — keep vault-only!]"
    elif kind == "sso" and ("dev" in name.lower() or name.lower().endswith("-ro")):
        note = "  (safe candidate for aws-refresh)"
    print(f"    {i:2d}) {name:<28} type={kind:<14} region={region}{note}")
PY
  echo ""
  echo "  Which SSO/role profiles should be ALLOWED in 'aws-refresh' for AI agents?"
  echo "  (Enter comma-separated numbers, e.g. '1,3', or press Enter for none):"
  printf "  Allowlisted numbers: "
  read -r sel_nums

  if [ -n "$sel_nums" ]; then
    SELECTED_JSON="$(python3 - "$VAULT_SUMMARY" "$sel_nums" <<'PY'
import json, sys
items = json.loads(sys.argv[1])
chosen = []
for tok in sys.argv[2].replace(" ", ",").split(","):
    tok = tok.strip()
    if tok.isdigit():
        idx = int(tok) - 1
        if 0 <= idx < len(items):
            p = items[idx]
            if p["kind"] == "iam-user-AKIA":
                print(f"Skipping '{p['name']}' (static AKIA key — use aws-refresh-ro instead)", file=sys.stderr)
            else:
                chosen.append(p)
print(json.dumps(chosen))
PY
)"
    ALLOWLIST_ITEMS="$(python3 -c 'import json,shlex,sys; print(" ".join(shlex.quote(p["name"]) for p in json.loads(sys.argv[1])))' "$SELECTED_JSON")"
    DEFAULT_REFRESH_PROFILE="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d[0]["name"] if d else "")' "$SELECTED_JSON")"

    echo ""
    printf "  Prune normal ~/.aws/config to ONLY region stubs for those profiles, clear ~/.aws/credentials, and wipe ~/.aws/sso/cache? [Y/n]: "
    read -r do_prune
    case "$do_prune" in
      [nN]|[nN][oO]) ;;
      *)
        python3 - "$SELECTED_JSON" <<'PY'
import json, os, sys
chosen = json.loads(sys.argv[1])
aws_dir = os.path.expanduser("~/.aws")
os.makedirs(aws_dir, mode=0o700, exist_ok=True)
conf_path = os.path.join(aws_dir, "config")
with open(conf_path, "w") as f:
    for p in chosen:
        f.write(f"[profile {p['name']}]\n")
        if p.get("region"):
            f.write(f"region = {p['region']}\n")
        f.write("output = json\n\n")
os.chmod(conf_path, 0o600)
PY
        rm -f "$HOME/.aws/credentials"
        rm -rf "$HOME/.aws/sso/cache" "$HOME/.aws/cli/cache"
        echo "  Pruned ~/.aws/config, cleared ~/.aws/credentials, and wiped SSO/CLI caches."
        ;;
    esac
  else
    printf "  Clear ~/.aws/config, ~/.aws/credentials, and ~/.aws/sso/cache so agents start with zero AWS access? [y/N]: "
    read -r clear_all
    case "$clear_all" in
      [yY]|[yY][eE][sS])
        mkdir -p "$HOME/.aws" && chmod 700 "$HOME/.aws"
        : > "$HOME/.aws/config" && chmod 600 "$HOME/.aws/config"
        rm -f "$HOME/.aws/credentials"
        rm -rf "$HOME/.aws/sso/cache" "$HOME/.aws/cli/cache"
        echo "  Cleared normal ~/.aws/ completely."
        ;;
    esac
  fi
fi

# --- Step 5: Install root-owned helper script + local overrides ---
echo ""
echo "=== Step 5/6: Install $INSTALL_PATH & $LOCAL_CONFIG_PATH ==="
bash -n "$HELPERS_SRC"
command -v zsh >/dev/null 2>&1 && zsh -n "$HELPERS_SRC"
sudo mkdir -p /usr/local/etc
sudo cp "$HELPERS_SRC" "$INSTALL_PATH"
sudo chown "root:${ROOT_GROUP}" "$INSTALL_PATH"
sudo chmod 644 "$INSTALL_PATH"
echo "  Installed $INSTALL_PATH (root:${ROOT_GROUP}, mode 644)."

WRITE_LOCAL="y"
if sudo test -f "$LOCAL_CONFIG_PATH"; then
  printf "  %s already exists. Overwrite it with your newly selected allowlist? [y/N]: " "$LOCAL_CONFIG_PATH"
  read -r WRITE_LOCAL
fi

case "$WRITE_LOCAL" in
  [yY]|[yY][eE][sS])
    TMP_LOCAL="$(mktemp)"
    {
      echo "# Machine-local AWS Vault overrides (root:${ROOT_GROUP}, chmod 644 — never committed to Git)"
      echo "# Survives future updates to $INSTALL_PATH."
      echo ""
      if [ -n "$DEFAULT_REFRESH_PROFILE" ]; then
        printf 'AWS_DEFAULT_REFRESH_PROFILE=%q\n' "$DEFAULT_REFRESH_PROFILE"
      fi
      if [ -n "$ALLOWLIST_ITEMS" ]; then
        printf 'AWS_REFRESH_ALLOWLIST=(%s)\n' "$ALLOWLIST_ITEMS"
      else
        echo 'AWS_REFRESH_ALLOWLIST=()'
      fi
      echo ""
      echo "# Add personal shortcuts below (optional), e.g.:"
      echo "# with-prod-ro() { NODE_ENV=prod aws-exec-profile myorg-prod-ro -- env AWS_PROFILE=myorg-prod-ro \"\$@\"; }"
      echo "# with-prod()    { NODE_ENV=prod aws-exec-profile myorg-prod -- env AWS_PROFILE=myorg-prod \"\$@\"; }"
      echo "# aws-help-local() { cat <<'LOCAL_HELP'"
      echo "# Local Shortcuts:"
      echo "#   with-prod-ro <cmd...>   Run with prod ReadOnly"
      echo "# LOCAL_HELP"
      echo "# }"
    } > "$TMP_LOCAL"
    bash -n "$TMP_LOCAL"
    sudo cp "$TMP_LOCAL" "$LOCAL_CONFIG_PATH"
    sudo chown "root:${ROOT_GROUP}" "$LOCAL_CONFIG_PATH"
    sudo chmod 644 "$LOCAL_CONFIG_PATH"
    rm -f "$TMP_LOCAL"
    echo "  Installed $LOCAL_CONFIG_PATH (root:${ROOT_GROUP}, mode 644)."
    ;;
  *)
    echo "  Preserved existing $LOCAL_CONFIG_PATH."
    ;;
esac

# Wire into ~/.zshrc and/or ~/.bashrc
wire_rc() {
  local rc="$1"
  touch "$rc"
  if grep -Fq "source $INSTALL_PATH" "$rc"; then
    echo "  $rc already sources $INSTALL_PATH."
  else
    printf '\n# AWS Vault Helpers (OS-isolated)\nsource %s\n' "$INSTALL_PATH" >> "$rc"
    echo "  Added 'source $INSTALL_PATH' to $rc."
  fi
}

WIRED_ANY=0
if [ -f "$HOME/.zshrc" ] || [ "$(basename "${SHELL:-}")" = "zsh" ]; then
  wire_rc "$HOME/.zshrc"
  WIRED_ANY=1
fi
if [ -f "$HOME/.bashrc" ] || [ "$(basename "${SHELL:-}")" = "bash" ]; then
  wire_rc "$HOME/.bashrc"
  WIRED_ANY=1
fi
if [ "$WIRED_ANY" -eq 0 ]; then
  wire_rc "$HOME/.bashrc"
fi

# --- Step 6: Optional AI agent global rules ---
echo ""
echo "=== Step 6/6: AI coding agent global rules ==="
if [ -f "$AGENT_RULES_SCRIPT" ]; then
  printf "  Install global AWS Access Rules for Antigravity, Claude Code, Codex, and Grok? [Y/n]: "
  read -r do_rules
  case "$do_rules" in
    [nN]|[nN][oO]) ;;
    *) bash "$AGENT_RULES_SCRIPT" ;;
  esac
fi

# --- Final verification ---
echo ""
echo "=============================================================="
echo "  Setup Complete — Security Check"
echo "=============================================================="
echo "  Normal aws profiles : $(aws configure list-profiles 2>/dev/null | tr '\n' ' ' || echo '(none)')"
if grep -q 'AKIA' "$HOME/.aws/credentials" 2>/dev/null; then
  echo "  Static AKIA keys    : WARNING — AKIA still found in ~/.aws/credentials!"
else
  echo "  Static AKIA keys    : Clean (none in ~/.aws/credentials)"
fi
if [ -d "$HOME/.aws/sso/cache" ] && [ -n "$(ls -A "$HOME/.aws/sso/cache" 2>/dev/null)" ]; then
  echo "  Local SSO cache     : WARNING — files still in ~/.aws/sso/cache!"
else
  echo "  Local SSO cache     : Clean"
fi
echo ""
echo "Next steps:"
if [ "$(basename "${SHELL:-}")" = "bash" ]; then
  echo "  1) Reload your shell:     source ~/.bashrc"
else
  echo "  1) Reload your shell:     source ~/.zshrc"
fi
echo "  2) Launch the daily menu: awz"
echo "  3) Log into SSO:          aws-vault-login <your-profile>"
if [ -n "$BACKUP_DIR" ]; then
  echo ""
  echo "IMPORTANT: Once you've verified everything works, delete your plaintext backup:"
  echo "  rm -rf \"$BACKUP_DIR\""
fi
