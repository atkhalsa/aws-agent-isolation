#!/usr/bin/env zsh
# Interactive macOS Setup Wizard: Isolate AWS CLI prod/partner credentials from AI agents.
# Safe & idempotent: backs up ~/.aws before making changes and skips already-configured steps.
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
HELPERS_SRC="$SCRIPT_DIR/aws-vault-helpers.zsh"
AGENT_RULES_SCRIPT="$SCRIPT_DIR/install-agent-rules.zsh"
VAULT_USER="_awsprod"
VAULT_HOME="/var/awsprod"
INSTALL_PATH="/usr/local/etc/aws-vault-helpers.zsh"
LOCAL_CONFIG_PATH="/usr/local/etc/aws-vault-local.zsh"

# --- Preflight checks ---
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: This setup wizard is designed for macOS." >&2
  exit 1
fi

for cmd in aws python3 sudo dscl visudo; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' not found." >&2
    exit 1
  fi
done

if [[ ! -f "$HELPERS_SRC" ]]; then
  echo "Error: Could not find $HELPERS_SRC next to this script." >&2
  exit 1
fi

echo ""
echo "=============================================================="
echo "  AWS Agent Isolation — Interactive macOS Setup Wizard"
echo "=============================================================="
echo "This wizard will:"
echo "  1) Enable Touch ID for sudo (/etc/pam.d/sudo_local)"
echo "  2) Create hidden macOS user '$VAULT_USER' with 0700 home '$VAULT_HOME'"
echo "  3) Require fresh Touch ID on every '$VAULT_USER' command (timestamp_timeout=0)"
echo "  4) Back up ~/.aws, move master config/creds into '$VAULT_HOME/.aws', and"
echo "     let you choose which dev/RO profiles remain visible to AI agents"
echo "  5) Install root-owned helpers to '$INSTALL_PATH' + add 1 line to ~/.zshrc"
echo "  6) Optionally install global AWS rules for AI coding agents"
echo ""
printf "Proceed? [y/N]: "
read -r confirm
[[ "${confirm:l}" == "y" || "${confirm:l}" == "yes" ]] || { echo "Aborted."; exit 0; }

# --- Step 1: Touch ID for sudo ---
echo ""
echo "=== Step 1/6: Enable Touch ID for sudo ==="
if [[ -f /etc/pam.d/sudo_local ]] && grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_tid\.so' /etc/pam.d/sudo_local; then
  echo "  Already enabled in /etc/pam.d/sudo_local."
elif [[ -f /etc/pam.d/sudo_local.template ]]; then
  sudo cp /etc/pam.d/sudo_local.template /etc/pam.d/sudo_local
  sudo sed -i '' 's/^#auth/auth/' /etc/pam.d/sudo_local
  echo "  Enabled pam_tid.so in /etc/pam.d/sudo_local."
else
  printf 'auth       sufficient     pam_tid.so\n' | sudo tee /etc/pam.d/sudo_local >/dev/null
  echo "  Created /etc/pam.d/sudo_local with pam_tid.so."
fi

# --- Step 2: Create hidden _awsprod user ---
echo ""
echo "=== Step 2/6: Hidden macOS vault user ($VAULT_USER) ==="
if id "$VAULT_USER" >/dev/null 2>&1; then
  echo "  User '$VAULT_USER' already exists."
else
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
fi

sudo mkdir -p "$VAULT_HOME/.aws"
sudo chown -R "${VAULT_USER}:nobody" "$VAULT_HOME"
sudo chmod 700 "$VAULT_HOME" "$VAULT_HOME/.aws"
echo "  Secured $VAULT_HOME (owner ${VAULT_USER}:nobody, mode 700)."

# --- Step 3: Zero-timeout sudoers rule ---
echo ""
echo "=== Step 3/6: Enforce Touch ID on every $VAULT_USER call ==="
TMP_SUDOERS="$(mktemp)"
printf 'Defaults>%s timestamp_timeout=0\n' "$VAULT_USER" > "$TMP_SUDOERS"
if sudo visudo -cf "$TMP_SUDOERS" >/dev/null 2>&1; then
  sudo cp "$TMP_SUDOERS" /etc/sudoers.d/awsprod
  sudo chown root:wheel /etc/sudoers.d/awsprod
  sudo chmod 440 /etc/sudoers.d/awsprod
  rm -f "$TMP_SUDOERS"
  echo "  Installed /etc/sudoers.d/awsprod (validated with visudo)."
else
  rm -f "$TMP_SUDOERS"
  echo "Error: sudoers validation failed; aborting." >&2
  exit 1
fi

# --- Step 4: Backup, copy to vault, and interactively prune normal ~/.aws ---
echo ""
echo "=== Step 4/6: Migrate ~/.aws into $VAULT_HOME/.aws ==="
BACKUP_DIR=""
if [[ -d ~/.aws ]]; then
  BACKUP_DIR="$HOME/.aws.backup.$(date +%Y%m%d-%H%M%S)"
  cp -a ~/.aws "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  echo "  Backed up ~/.aws -> $BACKUP_DIR"

  if [[ -f ~/.aws/config ]]; then
    if sudo test -f "$VAULT_HOME/.aws/config"; then
      printf "  $VAULT_HOME/.aws/config already exists. Overwrite with current ~/.aws/config? [y/N]: "
      read -r ow
      if [[ "${ow:l}" == "y" || "${ow:l}" == "yes" ]]; then
        sudo cp ~/.aws/config "$VAULT_HOME/.aws/config"
      fi
    else
      sudo cp ~/.aws/config "$VAULT_HOME/.aws/config"
    fi
  fi

  if [[ -f ~/.aws/credentials ]]; then
    if sudo test -f "$VAULT_HOME/.aws/credentials"; then
      printf "  $VAULT_HOME/.aws/credentials already exists. Overwrite with current ~/.aws/credentials? [y/N]: "
      read -r owc
      if [[ "${owc:l}" == "y" || "${owc:l}" == "yes" ]]; then
        sudo cp ~/.aws/credentials "$VAULT_HOME/.aws/credentials"
      fi
    else
      sudo cp ~/.aws/credentials "$VAULT_HOME/.aws/credentials"
    fi
  fi

  sudo chown -R "${VAULT_USER}:nobody" "$VAULT_HOME/.aws"
  sudo find "$VAULT_HOME/.aws" -maxdepth 1 -type f -exec chmod 600 {} +
  echo "  Copied master AWS files into $VAULT_HOME/.aws (mode 600)."
else
  echo "  No ~/.aws directory found yet; you can populate $VAULT_HOME/.aws/config later."
fi

# Discover profiles from vault config/credentials (without exposing secrets)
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

if [[ "$VAULT_SUMMARY" != "[]" ]]; then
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

  if [[ -n "$sel_nums" ]]; then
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
    if [[ "${do_prune:l}" != "n" && "${do_prune:l}" != "no" ]]; then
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
      rm -f ~/.aws/credentials
      rm -rf ~/.aws/sso/cache ~/.aws/cli/cache
      echo "  Pruned ~/.aws/config, cleared ~/.aws/credentials, and wiped SSO/CLI caches."
    fi
  else
    printf "  Clear ~/.aws/config, ~/.aws/credentials, and ~/.aws/sso/cache so agents start with zero AWS access? [y/N]: "
    read -r clear_all
    if [[ "${clear_all:l}" == "y" || "${clear_all:l}" == "yes" ]]; then
      mkdir -p ~/.aws && chmod 700 ~/.aws
      : > ~/.aws/config && chmod 600 ~/.aws/config
      rm -f ~/.aws/credentials
      rm -rf ~/.aws/sso/cache ~/.aws/cli/cache
      echo "  Cleared normal ~/.aws/ completely."
    fi
  fi
fi

# --- Step 5: Install root-owned helper script + local overrides ---
echo ""
echo "=== Step 5/6: Install $INSTALL_PATH & $LOCAL_CONFIG_PATH ==="
zsh -n "$HELPERS_SRC"
sudo mkdir -p /usr/local/etc
sudo cp "$HELPERS_SRC" "$INSTALL_PATH"
sudo chown root:wheel "$INSTALL_PATH"
sudo chmod 644 "$INSTALL_PATH"
echo "  Installed $INSTALL_PATH (root:wheel, mode 644)."

WRITE_LOCAL="y"
if sudo test -f "$LOCAL_CONFIG_PATH"; then
  printf "  $LOCAL_CONFIG_PATH already exists. Overwrite it with your newly selected allowlist? [y/N]: "
  read -r WRITE_LOCAL
fi

if [[ "${WRITE_LOCAL:l}" == "y" || "${WRITE_LOCAL:l}" == "yes" ]]; then
  TMP_LOCAL="$(mktemp)"
  {
    echo "# Machine-local AWS Vault overrides (root:wheel, chmod 644 — never committed to Git)"
    echo "# Survives future updates to $INSTALL_PATH."
    echo ""
    if [[ -n "$DEFAULT_REFRESH_PROFILE" ]]; then
      printf 'AWS_DEFAULT_REFRESH_PROFILE=%q\n' "$DEFAULT_REFRESH_PROFILE"
    fi
    if [[ -n "$ALLOWLIST_ITEMS" ]]; then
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
  zsh -n "$TMP_LOCAL"
  sudo cp "$TMP_LOCAL" "$LOCAL_CONFIG_PATH"
  sudo chown root:wheel "$LOCAL_CONFIG_PATH"
  sudo chmod 644 "$LOCAL_CONFIG_PATH"
  rm -f "$TMP_LOCAL"
  echo "  Installed $LOCAL_CONFIG_PATH (root:wheel, mode 644)."
else
  echo "  Preserved existing $LOCAL_CONFIG_PATH."
fi

# Wire into ~/.zshrc
touch ~/.zshrc
if grep -Fq "source $INSTALL_PATH" ~/.zshrc; then
  echo "  ~/.zshrc already sources $INSTALL_PATH."
else
  printf '\n# AWS Vault Helpers (Touch ID isolated)\nsource %s\n' "$INSTALL_PATH" >> ~/.zshrc
  echo "  Added 'source $INSTALL_PATH' to ~/.zshrc."
fi

# --- Step 6: Optional AI agent global rules ---
echo ""
echo "=== Step 6/6: AI coding agent global rules ==="
if [[ -f "$AGENT_RULES_SCRIPT" ]]; then
  printf "  Install global AWS Access Rules for Antigravity, Claude Code, Codex, and Grok? [Y/n]: "
  read -r do_rules
  if [[ "${do_rules:l}" != "n" && "${do_rules:l}" != "no" ]]; then
    zsh "$AGENT_RULES_SCRIPT"
  fi
fi

# --- Final verification ---
echo ""
echo "=============================================================="
echo "  Setup Complete — Security Check"
echo "=============================================================="
echo "  Normal aws profiles : $(aws configure list-profiles 2>/dev/null | tr '\n' ' ' || echo '(none)')"
if grep -q 'AKIA' ~/.aws/credentials 2>/dev/null; then
  echo "  Static AKIA keys    : WARNING — AKIA still found in ~/.aws/credentials!"
else
  echo "  Static AKIA keys    : Clean (none in ~/.aws/credentials)"
fi
if [[ -d ~/.aws/sso/cache ]] && [[ -n "$(ls -A ~/.aws/sso/cache 2>/dev/null)" ]]; then
  echo "  Local SSO cache     : WARNING — files still in ~/.aws/sso/cache!"
else
  echo "  Local SSO cache     : Clean"
fi
echo ""
echo "Next steps:"
echo "  1) Reload your shell:     source ~/.zshrc"
echo "  2) Launch the daily menu: awz"
echo "  3) Log into SSO:          aws-vault-login <your-profile>"
if [[ -n "$BACKUP_DIR" ]]; then
  echo ""
  echo "IMPORTANT: Once you've verified everything works, delete your plaintext backup:"
  echo "  rm -rf \"$BACKUP_DIR\""
fi
