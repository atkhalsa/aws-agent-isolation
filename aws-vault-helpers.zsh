# AWS Vault Helpers (Touch ID isolated via _awsprod)
#
# Install (root-owned so agents running as your user cannot tamper with it):
#   sudo mkdir -p /usr/local/etc
#   sudo cp aws-vault-helpers.zsh /usr/local/etc/aws-vault-helpers.zsh
#   sudo chown root:wheel /usr/local/etc/aws-vault-helpers.zsh
#   sudo chmod 644 /usr/local/etc/aws-vault-helpers.zsh
#
# Put machine-local overrides (allowlist, default profile, personal shortcuts) in:
#   /usr/local/etc/aws-vault-local.zsh  (root:wheel, chmod 644 — auto-sourced below)
#
# Then add one line to ~/.zshrc:
#   source /usr/local/etc/aws-vault-helpers.zsh

AWS_BIN="${AWS_BIN:-$(command -v aws)}"
AWS_VAULT_USER="${AWS_VAULT_USER:-_awsprod}"
AWS_VAULT_LOCAL_CONFIG="${AWS_VAULT_LOCAL_CONFIG:-/usr/local/etc/aws-vault-local.zsh}"

# Defaults (override in /usr/local/etc/aws-vault-local.zsh so updates never overwrite local settings)
AWS_DEFAULT_REFRESH_PROFILE="${AWS_DEFAULT_REFRESH_PROFILE:-myorg-dev}"
typeset -ga AWS_REFRESH_ALLOWLIST
AWS_REFRESH_ALLOWLIST=(myorg-dev 'myorg-dev-*' myorg-prod-ro 'myorg-prod-*-ro')
typeset -ga AWS_ENV_BLOCKLIST
AWS_ENV_BLOCKLIST=('*-prod' '*-prod-live' 'prod' '*-admin')

aws-vault-profiles() {
  (builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H "$AWS_BIN" configure list-profiles)
}

aws-vault-login() {
  local profile="${1:?Usage: aws-vault-login <profile>}"
  (builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H "$AWS_BIN" sso login --profile "$profile" --no-browser)
}

aws-vault-logout() {
  (builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H "$AWS_BIN" sso logout)
}

aws-run() {
  local profile="${1:?Usage: aws-run <profile> <aws args...>}"
  shift
  (builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H /usr/bin/env PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" "$AWS_BIN" --profile "$profile" "$@")
}

# Run any local script/debugger (Node.js, Python, Terraform, etc.) with temporary
# STS creds + AWS_REGION injected into ONLY that single process (never written to disk).
# Passes credentials over fd 3 so interactive debuggers (pdb, node --inspect) keep stdin.
aws-exec() {
  local profile="${1:?Usage: aws-exec <profile> -- <command...>}"
  shift
  [[ "$1" == "--" ]] && shift
  [[ $# -eq 0 ]] && { echo "Usage: aws-exec <profile> -- <command...>" >&2; return 1; }

  local out
  out="$(builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
    r="$("$1" configure get region --profile "$2" 2>/dev/null || true)"
    printf "%s\n" "$r"
    "$1" configure export-credentials --profile "$2" --format process
  ' _ "$AWS_BIN" "$profile")" || {
    echo "Session expired? Run: aws-vault-login $profile" >&2
    return 1
  }

  python3 -c '
import json, os, sys
with os.fdopen(3) as f:
    region = f.readline().strip()
    creds = json.load(f)
env = os.environ.copy()
env.pop("AWS_PROFILE", None)
env["AWS_ACCESS_KEY_ID"] = creds["AccessKeyId"]
env["AWS_SECRET_ACCESS_KEY"] = creds["SecretAccessKey"]
if creds.get("SessionToken"):
    env["AWS_SESSION_TOKEN"] = creds["SessionToken"]
if region:
    env.setdefault("AWS_REGION", region)
    env.setdefault("AWS_DEFAULT_REGION", region)
os.execvpe(sys.argv[1], sys.argv[1:], env)
' "$@" 3<<< "$out"
}

# Run unmodified scripts that hardcode `--profile <name>`, `AWS_PROFILE`, `aws-sdk` v2,
# or `fromIni({ profile })` without touching ~/.aws/. Creates a temporary 0700
# config/credentials dir for that single invocation and wipes it immediately on exit/Ctrl+C.
aws-exec-profile() {
  local profile="${1:?Usage: aws-exec-profile <profile> -- <command...>}"
  shift
  [[ "$1" == "--" ]] && shift
  [[ $# -eq 0 ]] && { echo "Usage: aws-exec-profile <profile> -- <command...>" >&2; return 1; }

  local out
  out="$(builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
    r="$("$1" configure get region --profile "$2" 2>/dev/null || true)"
    printf "%s\n" "$r"
    "$1" configure export-credentials --profile "$2" --format process
  ' _ "$AWS_BIN" "$profile")" || {
    echo "Session expired? Run: aws-vault-login $profile" >&2
    return 1
  }

  local tmpd
  tmpd="$(mktemp -d)"
  chmod 700 "$tmpd"
  {
    printf '%s' "$out" | python3 -c '
import json, os, sys
profile, tmpd = sys.argv[1], sys.argv[2]
region = sys.stdin.readline().strip()
creds = json.load(sys.stdin)

cred_path = os.path.join(tmpd, "credentials")
with open(cred_path, "w") as f:
    f.write("[" + profile + "]\n")
    f.write("aws_access_key_id = " + creds["AccessKeyId"] + "\n")
    f.write("aws_secret_access_key = " + creds["SecretAccessKey"] + "\n")
    if creds.get("SessionToken"):
        f.write("aws_session_token = " + creds["SessionToken"] + "\n")
os.chmod(cred_path, 0o600)

conf_path = os.path.join(tmpd, "config")
with open(conf_path, "w") as f:
    f.write("[profile " + profile + "]\n")
    if region:
        f.write("region = " + region + "\n")
    f.write("output = json\n")
os.chmod(conf_path, 0o600)
' "$profile" "$tmpd" || return 1

    /usr/bin/env \
      -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_PROFILE \
      AWS_SHARED_CREDENTIALS_FILE="$tmpd/credentials" \
      AWS_CONFIG_FILE="$tmpd/config" \
      AWS_SDK_LOAD_CONFIG=1 \
      "$@"
  } always {
    rm -rf "$tmpd"
  }
}

with-profile() {
  local profile="${1:?Usage: with-profile <profile> <command...>}"
  shift
  aws-exec-profile "$profile" -- "$@"
}

# Load dev or ReadOnly STS creds into ONLY the current terminal tab (invisible to other tabs/IDEs).
aws-env() {
  local profile="${1:?Usage: aws-env <profile>}"
  local pat
  for pat in "${AWS_ENV_BLOCKLIST[@]}"; do
    if [[ "$profile" == ${~pat} ]]; then
      echo "Blocked: use 'aws-run $profile ...' or 'aws-exec-profile $profile -- ...' instead." >&2
      return 1
    fi
  done

  # 1. If already minted as temp STS creds in ~/.aws/credentials (e.g. partner-dev-ro), load directly
  local local_out
  local_out="$(python3 - "$profile" <<'PY'
import configparser, os, shlex, sys
profile = sys.argv[1]
aws_dir = os.path.expanduser("~/.aws")
cred_path = os.path.join(aws_dir, "credentials")
if not os.path.exists(cred_path):
    sys.exit(1)
cfg = configparser.RawConfigParser()
cfg.read(cred_path)
if not cfg.has_section(profile):
    sys.exit(1)
ak = cfg.get(profile, "aws_access_key_id", fallback="")
sk = cfg.get(profile, "aws_secret_access_key", fallback="")
st = cfg.get(profile, "aws_session_token", fallback="")
if not (ak and sk and st):
    sys.exit(1)
print("export AWS_ACCESS_KEY_ID=" + shlex.quote(ak))
print("export AWS_SECRET_ACCESS_KEY=" + shlex.quote(sk))
print("export AWS_SESSION_TOKEN=" + shlex.quote(st))
conf_path = os.path.join(aws_dir, "config")
if os.path.exists(conf_path):
    ccfg = configparser.RawConfigParser()
    ccfg.read(conf_path)
    sec = "profile " + profile
    reg = ccfg.get(sec, "region", fallback="") if ccfg.has_section(sec) else ""
    if reg:
        print("export AWS_REGION=" + shlex.quote(reg))
        print("export AWS_DEFAULT_REGION=" + shlex.quote(reg))
PY
)" && {
    unset AWS_PROFILE AWS_CREDENTIAL_EXPIRATION
    eval "$local_out"
    export AWS_VAULT="$profile"
    echo "Loaded [$profile] from ~/.aws/credentials into this terminal tab"
    return 0
  }

  # 2. Otherwise fetch from vault (for *-ro IAM User profiles not in vault, auto-mint ReadOnly STS)
  local out
  out="$(builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
    if "$1" configure list-profiles | grep -Fxq "$2"; then
      r="$("$1" configure get region --profile "$2" 2>/dev/null || true)"
      [ -n "$r" ] && printf "export AWS_REGION=%s\nexport AWS_DEFAULT_REGION=%s\n" "$r" "$r"
      "$1" configure export-credentials --profile "$2" --format env
    elif [ "${2%-ro}" != "$2" ] && "$1" configure list-profiles | grep -Fxq "${2%-ro}"; then
      base="${2%-ro}"
      r="$("$1" configure get region --profile "$base" 2>/dev/null || true)"
      [ -n "$r" ] && printf "export AWS_REGION=%s\nexport AWS_DEFAULT_REGION=%s\n" "$r" "$r"
      "$1" sts get-federation-token \
        --profile "$base" \
        --name "tab-ro" \
        --policy-arns arn=arn:aws:iam::aws:policy/ReadOnlyAccess \
        --duration-seconds 14400 \
        --output json
    else
      echo "Profile $2 not found in vault." >&2
      exit 1
    fi
  ' _ "$AWS_BIN" "$profile")" || {
    echo "Session expired? Run: aws-vault-login $profile" >&2
    return 1
  }

  unset AWS_PROFILE AWS_CREDENTIAL_EXPIRATION
  if [[ "$out" == *'"Credentials"'* ]]; then
    local parsed
    parsed="$(printf '%s' "$out" | python3 -c '
import json, shlex, sys
lines = sys.stdin.read().splitlines()
env_lines = [l for l in lines if l.startswith("export ")]
json_str = "\n".join(l for l in lines if not l.startswith("export "))
c = json.loads(json_str)["Credentials"]
for l in env_lines:
    print(l)
print("export AWS_ACCESS_KEY_ID=" + shlex.quote(c["AccessKeyId"]))
print("export AWS_SECRET_ACCESS_KEY=" + shlex.quote(c["SecretAccessKey"]))
print("export AWS_SESSION_TOKEN=" + shlex.quote(c["SessionToken"]))
print("export AWS_CREDENTIAL_EXPIRATION=" + shlex.quote(str(c.get("Expiration", ""))))
')" || return 1
    eval "$parsed"
  else
    eval "$out"
  fi

  export AWS_VAULT="$profile"
  local local_exp="unknown"
  if [[ -n "${AWS_CREDENTIAL_EXPIRATION:-}" ]]; then
    local_exp="$(python3 -c 'from datetime import datetime; import sys; print(datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")).astimezone().strftime("%Y-%m-%d %I:%M:%S %p %Z"))' "$AWS_CREDENTIAL_EXPIRATION")"
  fi
  echo "Loaded [$profile] into this terminal tab only (expires $local_exp)"
}

aws-env-clear() {
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_CREDENTIAL_EXPIRATION AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_VAULT
  echo "Cleared AWS env vars from this terminal tab"
}

# Mint short-lived STS credentials into ~/.aws/credentials ONLY for allowlisted
# agent-safe profiles (visible to all local apps, IDEs, and coding agents).
aws-refresh() {
  local profile="${1:-$AWS_DEFAULT_REFRESH_PROFILE}"
  local allowed=0 pat
  for pat in "${AWS_REFRESH_ALLOWLIST[@]}"; do
    if [[ "$profile" == ${~pat} ]]; then
      allowed=1
      break
    fi
  done
  if (( ! allowed )); then
    echo "Blocked: '$profile' is not in AWS_REFRESH_ALLOWLIST (use aws-refresh-ro for static IAM Users, or aws-run / with-profile)." >&2
    return 1
  fi

  local out
  out="$(builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
    r="$("$1" configure get region --profile "$2" 2>/dev/null || true)"
    printf "%s\n" "$r"
    "$1" configure export-credentials --profile "$2" --format process
  ' _ "$AWS_BIN" "$profile")" || {
    echo "Session expired? Run: aws-vault-login $profile" >&2
    return 1
  }

  printf '%s' "$out" | python3 -c '
import configparser, json, os, sys
from datetime import datetime
profile = sys.argv[1]
region = sys.stdin.readline().strip()
data = json.load(sys.stdin)

aws_dir = os.path.expanduser("~/.aws")
os.makedirs(aws_dir, mode=0o700, exist_ok=True)

cred_path = os.path.join(aws_dir, "credentials")
cfg = configparser.RawConfigParser()
cfg.read(cred_path)
if not cfg.has_section(profile):
    cfg.add_section(profile)
cfg.set(profile, "aws_access_key_id", data["AccessKeyId"])
cfg.set(profile, "aws_secret_access_key", data["SecretAccessKey"])
cfg.set(profile, "aws_session_token", data["SessionToken"])
with open(cred_path, "w") as f:
    cfg.write(f)
os.chmod(cred_path, 0o600)

if region:
    conf_path = os.path.join(aws_dir, "config")
    ccfg = configparser.RawConfigParser()
    ccfg.read(conf_path)
    sec = "profile " + profile
    if not ccfg.has_section(sec):
        ccfg.add_section(sec)
    ccfg.set(sec, "region", region)
    with open(conf_path, "w") as f:
        ccfg.write(f)
    os.chmod(conf_path, 0o600)

exp = data.get("Expiration", "")
if exp:
    exp = datetime.fromisoformat(exp.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %I:%M:%S %p %Z")
print("Refreshed [" + profile + "] STS credentials (expires " + (exp or "unknown") + ")")
' "$profile"
}

# Mint cryptographically downscoped ReadOnly (or ViewOnly) temporary STS creds from
# a static IAM User profile (e.g., partner/client accounts without SSO).
# Usage: aws-refresh-ro <vault-profile> [target-profile] [duration-sec] [readonly|viewonly]
aws-refresh-ro() {
  local src_profile="${1:?Usage: aws-refresh-ro <vault-profile> [target-profile] [duration-sec] [readonly|viewonly]}"
  local dst_profile="${2:-${src_profile}-ro}"
  local duration="${3:-14400}"
  local mode="${4:-readonly}"

  local policy_arn="arn:aws:iam::aws:policy/ReadOnlyAccess"
  if [[ "$mode" == "viewonly" ]]; then
    policy_arn="arn:aws:iam::aws:policy/job-function/ViewOnlyAccess"
  fi

  local out
  out="$(builtin cd -q / && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
    r="$("$1" configure get region --profile "$2" 2>/dev/null || true)"
    printf "%s\n" "$r"
    "$1" sts get-federation-token \
      --profile "$2" \
      --name "agent-ro" \
      --policy-arns "arn=$4" \
      --duration-seconds "$3" \
      --output json
  ' _ "$AWS_BIN" "$src_profile" "$duration" "$policy_arn")" || return 1

  printf '%s' "$out" | python3 -c '
import configparser, json, os, sys
from datetime import datetime
dst, mode = sys.argv[1], sys.argv[2]
region = sys.stdin.readline().strip()
creds = json.load(sys.stdin)["Credentials"]

aws_dir = os.path.expanduser("~/.aws")
os.makedirs(aws_dir, mode=0o700, exist_ok=True)

cred_path = os.path.join(aws_dir, "credentials")
cfg = configparser.RawConfigParser()
cfg.read(cred_path)
if not cfg.has_section(dst):
    cfg.add_section(dst)
cfg.set(dst, "aws_access_key_id", creds["AccessKeyId"])
cfg.set(dst, "aws_secret_access_key", creds["SecretAccessKey"])
cfg.set(dst, "aws_session_token", creds["SessionToken"])
with open(cred_path, "w") as f:
    cfg.write(f)
os.chmod(cred_path, 0o600)

if region:
    conf_path = os.path.join(aws_dir, "config")
    ccfg = configparser.RawConfigParser()
    ccfg.read(conf_path)
    sec = "profile " + dst
    if not ccfg.has_section(sec):
        ccfg.add_section(sec)
    ccfg.set(sec, "region", region)
    with open(conf_path, "w") as f:
        ccfg.write(f)
    os.chmod(conf_path, 0o600)

exp = creds.get("Expiration", "")
if exp:
    exp = datetime.fromisoformat(exp.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %I:%M:%S %p %Z")
label = "ViewOnly" if mode == "viewonly" else "ReadOnly"
print("Minted [" + dst + "] " + label + " STS creds (expires " + (exp or "unknown") + ")")
' "$dst_profile" "$mode"
}

aws-clear() {
  local profile="${1:?Usage: aws-clear <profile>}"
  python3 -c '
import configparser, os, sys
profile = sys.argv[1]
path = os.path.expanduser("~/.aws/credentials")
if not os.path.exists(path):
    sys.exit(0)
cfg = configparser.RawConfigParser()
cfg.read(path)
if cfg.remove_section(profile):
    with open(path, "w") as f:
        cfg.write(f)
    os.chmod(path, 0o600)
    print("Removed [" + profile + "] from ~/.aws/credentials")
else:
    print("Profile [" + profile + "] not found in ~/.aws/credentials")
' "$profile"
}

# Interactive status summary (reads only normal ~/.aws — zero Touch ID prompt)
_aws_menu_status() {
  python3 - <<'PY'
import configparser, glob, os

aws_dir = os.path.expanduser("~/.aws")
cred_path = os.path.join(aws_dir, "credentials")
active, static_keys = [], []
if os.path.exists(cred_path):
    cfg = configparser.RawConfigParser()
    cfg.read(cred_path)
    for sec in cfg.sections():
        key = cfg.get(sec, "aws_access_key_id", fallback="")
        active.append(sec)
        if key.startswith("AKIA"):
            static_keys.append(sec)

sso_files = glob.glob(os.path.join(aws_dir, "sso", "cache", "*.json"))
tab_key = os.environ.get("AWS_ACCESS_KEY_ID", "")
tab_vault = os.environ.get("AWS_VAULT", "")
tab_reg = os.environ.get("AWS_REGION", "")
tab_label = tab_vault or (tab_key[:8] + "..." if tab_key else "")
tab_status = "(none)" if not tab_key else f"ACTIVE ({tab_label}{', ' + tab_reg if tab_reg else ''})"
print("  Active agent profiles : " + (", ".join(active) if active else "(none)"))
print("  Current tab env       : " + tab_status)
print("  Local SSO cache       : " + ("CLEAN" if not sso_files else f"WARNING ({len(sso_files)} file(s) in ~/.aws/sso/cache!)"))
print("  Static AKIA in ~/.aws : " + ("NONE" if not static_keys else "WARNING (" + ", ".join(static_keys) + ")"))
PY
}

# Arrow-key interactive selector (prints 0-based selected index to stdout; returns 1 on cancel).
# Uses /dev/tty directly so it works inside $(...) command substitution; falls back to
# numbered input if no TTY is available.
_aws_tui_select() {
  local title="$1"
  shift
  (( $# == 0 )) && return 1

  python3 - "$title" "$@" <<'PY'
import os, select, sys, termios, tty

title = sys.argv[1]
items = sys.argv[2:]

try:
    tty_fd = os.open("/dev/tty", os.O_RDWR)
except OSError:
    # Non-TTY fallback (e.g. piped input)
    if title:
        print(title, file=sys.stderr)
    for i, item in enumerate(items, 1):
        print(f"  {i}) {item}", file=sys.stderr)
    sys.stderr.write("Select number: ")
    sys.stderr.flush()
    line = sys.stdin.readline().strip()
    if line.isdigit() and 1 <= int(line) <= len(items):
        print(int(line) - 1)
        sys.exit(0)
    sys.exit(1)

def write_tty(s):
    os.write(tty_fd, s.encode("utf-8"))

idx = 0
top = 0
old = termios.tcgetattr(tty_fd)
lines_drawn = 0

def render(first=False):
    global lines_drawn, top
    try:
        term_h = os.get_terminal_size(tty_fd).lines
    except OSError:
        term_h = 24
    h_lines = title.splitlines() if title else []
    max_vis = max(5, min(len(items), term_h - len(h_lines) - 4))
    if idx < top:
        top = idx
    elif idx >= top + max_vis:
        top = idx - max_vis + 1
    vis = items[top:top + max_vis]

    buf = []
    if not first and lines_drawn:
        buf.append(f"\x1b[{lines_drawn}A")
    for hl in h_lines:
        buf.append(f"\r\x1b[2K{hl}\n")
    for offset, item in enumerate(vis):
        real_i = top + offset
        if real_i == idx:
            buf.append(f"\r\x1b[2K  \x1b[36;1m❯ {item}\x1b[0m\n")
        else:
            buf.append(f"\r\x1b[2K    {item}\n")
    scroll_info = f" [{idx + 1}/{len(items)}]" if len(items) > max_vis else ""
    buf.append(f"\r\x1b[2K  \x1b[2m(↑/↓ or j/k to move, Enter to select, q/Esc to cancel){scroll_info}\x1b[0m\n")
    lines_drawn = len(h_lines) + len(vis) + 1
    write_tty("".join(buf))

def clear_menu(summary=None):
    if lines_drawn:
        write_tty(f"\x1b[{lines_drawn}A\r\x1b[J")
    if summary:
        write_tty(summary + "\n")

selected = None
try:
    tty.setraw(tty_fd)
    write_tty("\x1b[?25l")
    render(first=True)
    while True:
        ch = os.read(tty_fd, 1)
        if ch in (b"\r", b"\n"):
            selected = idx
            break
        elif ch in (b"\x03", b"q", b"Q"):
            break
        elif ch == b"\x1b":
            if select.select([tty_fd], [], [], 0.05)[0]:
                seq = os.read(tty_fd, 2)
                if seq in (b"[A", b"OA"):
                    idx = (idx - 1) % len(items)
                    render()
                elif seq in (b"[B", b"OB"):
                    idx = (idx + 1) % len(items)
                    render()
            else:
                break
        elif ch == b"k":
            idx = (idx - 1) % len(items)
            render()
        elif ch == b"j":
            idx = (idx + 1) % len(items)
            render()
        elif b"1" <= ch <= b"9":
            n = int(ch.decode()) - 1
            if n < len(items):
                idx = n
                render()
finally:
    if selected is not None:
        label = title.splitlines()[0].strip() if title else "Selected"
        clear_menu(f"  \x1b[32m✓\x1b[0m {label} \x1b[1m{items[selected]}\x1b[0m")
    else:
        clear_menu()
    write_tty("\x1b[?25h")
    termios.tcsetattr(tty_fd, termios.TCSANOW, old)
    os.close(tty_fd)

if selected is None:
    sys.exit(1)
print(selected)
PY
}

_aws_pick_profile() {
  local prompt_label="${1:-Profile:}"
  local source_mode="${2:-vault}"   # local_config | local_creds | vault
  local -a profiles=()

  if [[ "$source_mode" == "local_config" ]]; then
    profiles=(${(f)"$(python3 -c '
import configparser, os
p = os.path.expanduser("~/.aws/config")
if os.path.exists(p):
    c = configparser.RawConfigParser()
    c.read(p)
    for s in c.sections():
        print(s[8:] if s.startswith("profile ") else s)
')"})
  elif [[ "$source_mode" == "local_creds" ]]; then
    profiles=(${(f)"$(python3 -c '
import configparser, os
p = os.path.expanduser("~/.aws/credentials")
if os.path.exists(p):
    c = configparser.RawConfigParser()
    c.read(p)
    for s in c.sections():
        print(s)
')"})
  fi

  local -a choices=("${profiles[@]}")
  local browse_label="[Browse all vault profiles (Touch ID)]"
  local custom_label="[Type custom profile name...]"
  if [[ "$source_mode" != "local_creds" ]]; then
    choices+=("$browse_label" "$custom_label")
  elif (( ${#choices[@]} == 0 )); then
    return 1
  fi

  local sel_idx chosen
  sel_idx="$(_aws_tui_select "$prompt_label" "${choices[@]}")" || return 1
  chosen="${choices[$((sel_idx + 1))]}"

  if [[ "$chosen" == "$browse_label" ]]; then
    echo "  Loading profiles from vault (Touch ID)..." >&2
    local -a vprofiles
    vprofiles=(${(f)"$(aws-vault-profiles)"}) || return 1
    (( ${#vprofiles[@]} == 0 )) && { echo "  No profiles found in vault." >&2; return 1; }
    sel_idx="$(_aws_tui_select "$prompt_label" "${vprofiles[@]}")" || return 1
    printf '%s\n' "${vprofiles[$((sel_idx + 1))]}"
  elif [[ "$chosen" == "$custom_label" ]]; then
    printf "  Enter profile name: " >&2
    read -r chosen
    [[ -z "$chosen" ]] && return 1
    printf '%s\n' "$chosen"
  else
    printf '%s\n' "$chosen"
  fi
}

# Daily interactive wizard (alias: awz)
aws-menu() {
  echo ""
  echo "=========================================="
  echo "  AWS Vault Wizard (Touch ID isolated)"
  echo "=========================================="
  _aws_menu_status
  echo ""

  local -a actions=(
    "SSO Login                      (aws-vault-login)"
    "Refresh SSO profile for agents (aws-refresh)"
    "Mint ReadOnly from IAM User    (aws-refresh-ro)"
    "Run local command with profile (with-profile / Node / just)"
    "Run single AWS CLI / SSM cmd   (aws-run — inside vault)"
    "Load dev/RO into this tab only (aws-env)"
    "Unload AWS env from this tab   (aws-env-clear)"
    "Clear temp agent profile       (aws-clear)"
    "List all vault profiles        (aws-vault-profiles)"
    "SSO Logout                     (aws-vault-logout)"
    "Quit"
  )

  local action_idx
  action_idx="$(_aws_tui_select "Action:" "${actions[@]}")" || return 0

  local profile cmd node_env dur_idx dur mode_idx mode extra_args
  case "$action_idx" in
    0)
      profile="$(_aws_pick_profile "SSO profile:" local_config)" || return 0
      aws-vault-login "$profile"
      ;;
    1)
      profile="$(_aws_pick_profile "Agent-safe SSO profile:" local_config)" || return 0
      aws-refresh "$profile"
      ;;
    2)
      profile="$(_aws_pick_profile "Vault IAM User profile:" vault)" || return 0
      local -a dur_labels=("4 hours (default)" "1 hour" "8 hours" "12 hours" "Custom seconds...")
      local -a dur_vals=("14400" "3600" "28800" "43200" "custom")
      dur_idx="$(_aws_tui_select "Duration:" "${dur_labels[@]}")" || return 0
      dur="${dur_vals[$((dur_idx + 1))]}"
      if [[ "$dur" == "custom" ]]; then
        printf "  Duration in seconds (900-129600): "
        read -r dur
        [[ -z "$dur" ]] && return 0
      fi
      local -a pol_labels=("ReadOnlyAccess (read config + S3/logs/DB data)" "ViewOnlyAccess (metadata only, no data reads)")
      mode_idx="$(_aws_tui_select "Policy:" "${pol_labels[@]}")" || return 0
      [[ "$mode_idx" == "1" ]] && mode="viewonly" || mode="readonly"
      aws-refresh-ro "$profile" "" "$dur" "$mode"
      ;;
    3)
      profile="$(_aws_pick_profile "Vault profile:" vault)" || return 0
      printf "  NODE_ENV (optional, Enter to skip, e.g. prod or dev): "
      read -r node_env
      printf "  Command to run (e.g. node scripts/test.js): "
      read -r cmd
      [[ -z "$cmd" ]] && return 0
      if [[ -n "$node_env" ]]; then
        NODE_ENV="$node_env" aws-exec-profile "$profile" -- env AWS_PROFILE="$profile" zsh -c "$cmd"
      else
        aws-exec-profile "$profile" -- env AWS_PROFILE="$profile" zsh -c "$cmd"
      fi
      ;;
    4)
      profile="$(_aws_pick_profile "Vault profile:" vault)" || return 0
      printf "  AWS CLI args (e.g. sts get-caller-identity): "
      read -r extra_args
      [[ -z "$extra_args" ]] && return 0
      local -a parsed
      parsed=(${(Q)${(z)extra_args}})
      aws-run "$profile" "${parsed[@]}"
      ;;
    5)
      profile="$(_aws_pick_profile "Dev/RO profile for this tab:" local_config)" || return 0
      aws-env "$profile"
      ;;
    6)
      aws-env-clear
      ;;
    7)
      profile="$(_aws_pick_profile "Temp profile to clear:" local_creds)" || { echo "  No active temp profiles to clear."; return 0; }
      aws-clear "$profile"
      ;;
    8)
      aws-vault-profiles
      ;;
    9)
      aws-vault-logout
      ;;
    10)
      return 0
      ;;
  esac
}

alias awz='aws-menu'

aws-help() {
  cat <<'HELP'
AWS Vault Helpers (Touch ID isolated via _awsprod)
==================================================

Interactive Wizard:
  awz / aws-menu                        Interactive menu + live credential status

SSO & Vault:
  aws-vault-profiles                    List all profiles inside /var/awsprod/.aws
  aws-vault-login <profile>             Log into SSO portal (e.g. aws-vault-login myorg-dev)
  aws-vault-logout                      End active SSO session in vault

For Agents & All Apps (writes temp STS creds to ~/.aws/credentials):
  aws-refresh [profile]                 Refresh allowlisted SSO profile
  aws-refresh-ro <src> [dst] [sec] [m]  Mint ReadOnly/ViewOnly STS creds from IAM User (default: 4h)
                                          e.g. aws-refresh-ro partner-dev
  aws-clear <profile>                   Remove temp profile from ~/.aws/credentials

For You Only (never touches ~/.aws/credentials; invisible to agent apps):
  with-profile <profile> <cmd...>       Run any unmodified script/tool (Node, just, aws, cdk, boto3)
                                          e.g. with-profile myorg-prod just deploy prod myorg-prod
  aws-exec <profile> -- <cmd...>        Run local code with STS env vars only (no temp files)
  aws-env <profile>                     Load dev/RO creds into current terminal tab only (blocks prod write)
  aws-env-clear                         Unload AWS env vars from current terminal tab
  aws-run <profile> <aws args...>       Run single AWS CLI command or SSM tunnel inside _awsprod
                                          e.g. aws-run myorg-prod ssm start-session --target i-...
HELP
  (( $+functions[aws-help-local] )) && aws-help-local
}

# Load optional machine-local overrides (root-owned, never committed to public repo)
[[ -r "$AWS_VAULT_LOCAL_CONFIG" ]] && source "$AWS_VAULT_LOCAL_CONFIG"
