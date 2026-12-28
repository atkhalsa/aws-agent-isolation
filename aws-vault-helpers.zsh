# AWS Vault Helpers (OS-isolated via _awsprod + Touch ID on macOS / sudo on Linux)
# Works in both zsh and bash on macOS and Linux.
#
# Install (root-owned so agents running as your user cannot tamper with it):
#   sudo mkdir -p /usr/local/etc
#   sudo cp aws-vault-helpers.zsh /usr/local/etc/aws-vault-helpers.zsh
#   sudo chown root:wheel /usr/local/etc/aws-vault-helpers.zsh   # macOS (root:root on Linux)
#   sudo chmod 644 /usr/local/etc/aws-vault-helpers.zsh
#
# Put machine-local overrides (allowlist, default profile, personal shortcuts) in:
#   /usr/local/etc/aws-vault-local.zsh  (root-owned, chmod 644 — auto-sourced below)
#
# Then add one line to ~/.zshrc or ~/.bashrc:
#   source /usr/local/etc/aws-vault-helpers.zsh

AWS_BIN="${AWS_BIN:-$(command -v aws 2>/dev/null || echo /usr/local/bin/aws)}"
AWS_VAULT_USER="${AWS_VAULT_USER:-_awsprod}"
AWS_VAULT_LOCAL_CONFIG="${AWS_VAULT_LOCAL_CONFIG:-/usr/local/etc/aws-vault-local.zsh}"

# Defaults (override in /usr/local/etc/aws-vault-local.zsh so updates never overwrite local settings)
AWS_DEFAULT_REFRESH_PROFILE="${AWS_DEFAULT_REFRESH_PROFILE:-myorg-dev}"
AWS_REFRESH_ALLOWLIST=(myorg-dev 'myorg-dev-*' myorg-prod-ro 'myorg-prod-*-ro')
AWS_ENV_BLOCKLIST=('*-prod' '*-prod-live' 'prod' '*-admin')

# Quietly cd to / inside subshells without firing zsh chpwd hooks (nvm/fnm/direnv)
_aws_cd_root() {
  if [ -n "${ZSH_VERSION:-}" ]; then
    builtin cd -q /
  else
    builtin cd / >/dev/null 2>&1
  fi
}

_aws_vault_path() {
  local bin_dir
  bin_dir="$(dirname "$AWS_BIN")"
  printf '%s:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin' "$bin_dir"
}

_aws_matches_any() {
  python3 -c '
import fnmatch, sys
target = sys.argv[1]
sys.exit(0 if any(fnmatch.fnmatchcase(target, p) for p in sys.argv[2:]) else 1)
' "$@"
}

aws-vault-profiles() {
  (_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H "$AWS_BIN" configure list-profiles)
}

aws-vault-login() {
  local profile="${1:?Usage: aws-vault-login <profile>}"
  (_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H "$AWS_BIN" sso login --profile "$profile" --no-browser)
}

aws-vault-logout() {
  (_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H "$AWS_BIN" sso logout)
}

aws-run() {
  local profile="${1:?Usage: aws-run <profile> <aws args...>}"
  shift
  (_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H /usr/bin/env PATH="$(_aws_vault_path)" "$AWS_BIN" --profile "$profile" "$@")
}

# Run any local script/debugger (Node.js, Python, Terraform, etc.) with temporary
# STS creds + AWS_REGION injected into ONLY that single process (never written to disk).
# Passes credentials over fd 3 so interactive debuggers (pdb, node --inspect) keep stdin.
aws-exec() {
  local profile="${1:?Usage: aws-exec <profile> -- <command...>}"
  shift
  [ "${1:-}" = "--" ] && shift
  if [ $# -eq 0 ]; then
    echo "Usage: aws-exec <profile> -- <command...>" >&2
    return 1
  fi

  local out
  out="$(_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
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
  [ "${1:-}" = "--" ] && shift
  if [ $# -eq 0 ]; then
    echo "Usage: aws-exec-profile <profile> -- <command...>" >&2
    return 1
  fi

  local out
  out="$(_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
    r="$("$1" configure get region --profile "$2" 2>/dev/null || true)"
    printf "%s\n" "$r"
    "$1" configure export-credentials --profile "$2" --format process
  ' _ "$AWS_BIN" "$profile")" || {
    echo "Session expired? Run: aws-vault-login $profile" >&2
    return 1
  }

  (
    tmpd="$(mktemp -d)"
    trap 'rm -rf "$tmpd"' EXIT INT TERM
    chmod 700 "$tmpd"

    printf '%s' "$out" | python3 -c '
import json, os, sys
profile, tmpd = sys.argv[1], sys.argv[2]
region = sys.stdin.readline().strip()
creds = json.load(sys.stdin)

sections = [profile] if profile == "default" else [profile, "default"]
cred_path = os.path.join(tmpd, "credentials")
with open(cred_path, "w") as f:
    for sec in sections:
        f.write("[" + sec + "]\n")
        f.write("aws_access_key_id = " + creds["AccessKeyId"] + "\n")
        f.write("aws_secret_access_key = " + creds["SecretAccessKey"] + "\n")
        if creds.get("SessionToken"):
            f.write("aws_session_token = " + creds["SessionToken"] + "\n")
        f.write("\n")
os.chmod(cred_path, 0o600)

conf_path = os.path.join(tmpd, "config")
with open(conf_path, "w") as f:
    for sec in sections:
        header = "[default]" if sec == "default" else "[profile " + sec + "]"
        f.write(header + "\n")
        if region:
            f.write("region = " + region + "\n")
        f.write("output = json\n\n")
os.chmod(conf_path, 0o600)
' "$profile" "$tmpd" || exit 1

    /usr/bin/env \
      -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
      AWS_PROFILE="$profile" \
      AWS_SHARED_CREDENTIALS_FILE="$tmpd/credentials" \
      AWS_CONFIG_FILE="$tmpd/config" \
      AWS_SDK_LOAD_CONFIG=1 \
      "$@"
  )
}

with-profile() {
  local profile="${1:?Usage: with-profile <profile> <command...>}"
  shift
  aws-exec-profile "$profile" -- "$@"
}

# Load dev or ReadOnly STS creds into ONLY the current terminal tab (invisible to other tabs/IDEs).
aws-env() {
  local profile="${1:?Usage: aws-env <profile>}"
  if [ ${#AWS_ENV_BLOCKLIST[@]} -gt 0 ] && _aws_matches_any "$profile" "${AWS_ENV_BLOCKLIST[@]}"; then
    echo "Blocked: use 'aws-run $profile ...' or 'aws-exec-profile $profile -- ...' instead." >&2
    return 1
  fi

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
  out="$(_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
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
  case "$out" in
    *'"Credentials"'*)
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
      ;;
    *)
      eval "$out"
      ;;
  esac

  export AWS_VAULT="$profile"
  local local_exp="unknown"
  if [ -n "${AWS_CREDENTIAL_EXPIRATION:-}" ]; then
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
  if [ ${#AWS_REFRESH_ALLOWLIST[@]} -eq 0 ] || ! _aws_matches_any "$profile" "${AWS_REFRESH_ALLOWLIST[@]}"; then
    echo "Blocked: '$profile' is not in AWS_REFRESH_ALLOWLIST (use aws-refresh-ro for static IAM Users, or aws-run / with-profile)." >&2
    return 1
  fi

  local out
  out="$(_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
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
  if [ "$mode" = "viewonly" ]; then
    policy_arn="arn:aws:iam::aws:policy/job-function/ViewOnlyAccess"
  fi

  local out
  out="$(_aws_cd_root && sudo -k -u "$AWS_VAULT_USER" -H /bin/sh -c '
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

# Interactive status summary (reads only normal ~/.aws — zero sudo prompt)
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

# Arrow-key interactive selector (works in both bash and zsh on macOS & Linux).
# Mode: "index" prints 0-based index; "value" prints the selected item text.
_aws_tui_select() {
  local mode="$1"
  local title="$2"
  shift 2
  [ $# -eq 0 ] && return 1

  python3 - "$mode" "$title" "$@" <<'PY'
import os, select, sys, termios, tty

mode = sys.argv[1]
title = sys.argv[2]
items = sys.argv[3:]

try:
    tty_fd = os.open("/dev/tty", os.O_RDWR)
except OSError:
    if title:
        print(title, file=sys.stderr)
    for i, item in enumerate(items, 1):
        print(f"  {i}) {item}", file=sys.stderr)
    sys.stderr.write("Select number: ")
    sys.stderr.flush()
    line = sys.stdin.readline().strip()
    if line.isdigit() and 1 <= int(line) <= len(items):
        sel = int(line) - 1
        print(items[sel] if mode == "value" else sel)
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
print(items[selected] if mode == "value" else selected)
PY
}

_aws_pick_profile() {
  local prompt_label="${1:-Profile:}"
  local source_mode="${2:-vault}"   # local_config | local_creds | vault
  local line
  local profiles=()

  if [ "$source_mode" = "local_config" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && profiles+=("$line")
    done < <(python3 -c '
import configparser, os
p = os.path.expanduser("~/.aws/config")
if os.path.exists(p):
    c = configparser.RawConfigParser()
    c.read(p)
    for s in c.sections():
        print(s[8:] if s.startswith("profile ") else s)
')
  elif [ "$source_mode" = "local_creds" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && profiles+=("$line")
    done < <(python3 -c '
import configparser, os
p = os.path.expanduser("~/.aws/credentials")
if os.path.exists(p):
    c = configparser.RawConfigParser()
    c.read(p)
    for s in c.sections():
        print(s)
')
  fi

  local choices=()
  if [ ${#profiles[@]} -gt 0 ]; then
    choices=("${profiles[@]}")
  fi
  local browse_label="[Browse all vault profiles (sudo / Touch ID)]"
  local custom_label="[Type custom profile name...]"
  if [ "$source_mode" != "local_creds" ]; then
    choices+=("$browse_label" "$custom_label")
  elif [ ${#choices[@]} -eq 0 ]; then
    return 1
  fi

  local chosen
  chosen="$(_aws_tui_select value "$prompt_label" "${choices[@]}")" || return 1

  if [ "$chosen" = "$browse_label" ]; then
    echo "  Loading profiles from vault..." >&2
    local vprofiles=()
    while IFS= read -r line; do
      [ -n "$line" ] && vprofiles+=("$line")
    done < <(aws-vault-profiles)
    if [ ${#vprofiles[@]} -eq 0 ]; then
      echo "  No profiles found in vault." >&2
      return 1
    fi
    chosen="$(_aws_tui_select value "$prompt_label" "${vprofiles[@]}")" || return 1
    printf '%s\n' "$chosen"
  elif [ "$chosen" = "$custom_label" ]; then
    printf "  Enter profile name: " >&2
    read -r chosen
    [ -z "$chosen" ] && return 1
    printf '%s\n' "$chosen"
  else
    printf '%s\n' "$chosen"
  fi
}

# Daily interactive wizard (alias: awz)
aws-menu() {
  echo ""
  echo "=========================================="
  echo "  AWS Vault Wizard (OS-isolated)"
  echo "=========================================="
  _aws_menu_status
  echo ""

  local actions=(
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
  action_idx="$(_aws_tui_select index "Action:" "${actions[@]}")" || return 0

  local profile cmd node_env dur_choice dur mode_idx mode extra_args user_shell
  user_shell="${SHELL:-/bin/sh}"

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
      dur_choice="$(_aws_tui_select value "Duration:" "4 hours (default)" "1 hour" "8 hours" "12 hours" "Custom seconds...")" || return 0
      case "$dur_choice" in
        "1 hour")  dur=3600 ;;
        "4 hours"*) dur=14400 ;;
        "8 hours") dur=28800 ;;
        "12 hours") dur=43200 ;;
        *)
          printf "  Duration in seconds (900-129600): "
          read -r dur
          [ -z "$dur" ] && return 0
          ;;
      esac
      mode_idx="$(_aws_tui_select index "Policy:" "ReadOnlyAccess (read config + S3/logs/DB data)" "ViewOnlyAccess (metadata only, no data reads)")" || return 0
      [ "$mode_idx" = "1" ] && mode="viewonly" || mode="readonly"
      aws-refresh-ro "$profile" "" "$dur" "$mode"
      ;;
    3)
      profile="$(_aws_pick_profile "Vault profile:" vault)" || return 0
      printf "  NODE_ENV (optional, Enter to skip, e.g. prod or dev): "
      read -r node_env
      printf "  Command to run (e.g. node scripts/test.js): "
      read -r cmd
      [ -z "$cmd" ] && return 0
      if [ -n "$node_env" ]; then
        NODE_ENV="$node_env" aws-exec-profile "$profile" -- env AWS_PROFILE="$profile" "$user_shell" -c "$cmd"
      else
        aws-exec-profile "$profile" -- env AWS_PROFILE="$profile" "$user_shell" -c "$cmd"
      fi
      ;;
    4)
      profile="$(_aws_pick_profile "Vault profile:" vault)" || return 0
      printf "  AWS CLI args (e.g. sts get-caller-identity): "
      read -r extra_args
      [ -z "$extra_args" ] && return 0
      python3 -c '
import os, shlex, sys
vault_user, aws_bin, vpath, profile, raw = sys.argv[1:6]
args = shlex.split(raw)
os.chdir("/")
os.execvp("sudo", ["sudo", "-k", "-u", vault_user, "-H", "/usr/bin/env", "PATH=" + vpath, aws_bin, "--profile", profile] + args)
' "$AWS_VAULT_USER" "$AWS_BIN" "$(_aws_vault_path)" "$profile" "$extra_args"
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

# Read-only local exposure audit (no sudo, never prints secrets)
aws-audit() {
  python3 - <<'PY'
import configparser, datetime, glob, json, os, pwd, stat

aws_dir = os.path.expanduser("~/.aws")
issues, warnings, ok_notes = [], [], []

sso_files = glob.glob(os.path.join(aws_dir, "sso", "cache", "*.json"))
live_sso = expired_sso = 0
now = datetime.datetime.now(datetime.timezone.utc)
for sf in sso_files:
    try:
        with open(sf) as f:
            data = json.load(f)
        if "accessToken" not in data:
            continue
        exp_raw = data.get("expiresAt", "")
        if exp_raw:
            exp_dt = datetime.datetime.fromisoformat(exp_raw.replace("Z", "+00:00"))
            if exp_dt.tzinfo is None:
                exp_dt = exp_dt.replace(tzinfo=datetime.timezone.utc)
            if exp_dt > now:
                live_sso += 1
            else:
                expired_sso += 1
        else:
            live_sso += 1
    except Exception:
        pass

if live_sso:
    issues.append(f"LIVE AWS SSO token(s) in ~/.aws/sso/cache ({live_sso}) — can mint creds for ALL SSO accounts!")
elif expired_sso:
    warnings.append(f"Expired SSO cache file(s) ({expired_sso}). Clean with: rm -rf ~/.aws/sso/cache")
else:
    ok_notes.append("No SSO bearer tokens in ~/.aws/sso/cache")

cred_path = os.path.join(aws_dir, "credentials")
static_profiles, temp_profiles = [], []
if os.path.exists(cred_path):
    cfg = configparser.RawConfigParser()
    cfg.read(cred_path)
    for sec in cfg.sections():
        ak = cfg.get(sec, "aws_access_key_id", fallback="")
        if ak.startswith("AKIA"):
            static_profiles.append(sec)
        elif ak.startswith("ASIA"):
            temp_profiles.append(sec)

if static_profiles:
    issues.append("Static AKIA key(s) in ~/.aws/credentials: " + ", ".join(static_profiles))
else:
    ok_notes.append("No static AKIA keys in ~/.aws/credentials")
if temp_profiles:
    ok_notes.append("Active temp STS profile(s): " + ", ".join(temp_profiles))

conf_path = os.path.join(aws_dir, "config")
sso_confs, prod_write = [], []
if os.path.exists(conf_path):
    ccfg = configparser.RawConfigParser()
    ccfg.read(conf_path)
    for sec in ccfg.sections():
        if sec.startswith("sso-session "):
            sso_confs.append(sec)
            continue
        name = sec[8:] if sec.startswith("profile ") else sec
        items = dict(ccfg.items(sec))
        if "sso_session" in items or "sso_start_url" in items:
            sso_confs.append(name)
        low = name.lower()
        if any(t in low for t in ("prod", "admin", "live")) and not low.endswith("-ro"):
            prod_write.append(name)

if sso_confs:
    issues.append("SSO config in normal ~/.aws/config: " + ", ".join(sso_confs))
else:
    ok_notes.append("No SSO config in normal ~/.aws/config")
if prod_write:
    issues.append("Prod/admin write profile(s) in normal ~/.aws/config: " + ", ".join(prod_write))
else:
    ok_notes.append("No prod/admin write profiles in normal ~/.aws/config")

if os.environ.get("AWS_ACCESS_KEY_ID"):
    warnings.append("AWS_ACCESS_KEY_ID is exported in this shell (run aws-env-clear when done)")

vault_user = os.environ.get("AWS_VAULT_USER", "_awsprod")
try:
    pwd.getpwnam(vault_user)
    if os.path.exists("/var/awsprod"):
        try:
            os.listdir("/var/awsprod")
            issues.append("/var/awsprod is readable by normal user (fix: sudo chmod 700 /var/awsprod)")
        except PermissionError:
            ok_notes.append("/var/awsprod is locked (Permission denied to normal user/agents)")
except KeyError:
    warnings.append(f"Vault user '{vault_user}' not found")

for m in issues:
    print("  ✗ " + m)
for m in warnings:
    print("  ! " + m)
for m in ok_notes:
    print("  ✓ " + m)
if issues:
    raise SystemExit(1)
PY
}

alias awz='aws-menu'

aws-help() {
  cat <<'HELP'
AWS Vault Helpers (OS-isolated via _awsprod)
============================================

Interactive Wizard & Audit:
  awz / aws-menu                        Arrow-key menu + live credential status
  aws-audit                             Read-only check for exposed SSO/AKIA/prod creds in ~/.aws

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
  type aws-help-local >/dev/null 2>&1 && aws-help-local
}

# Load optional machine-local overrides (root-owned, never committed to public repo)
[ -r "$AWS_VAULT_LOCAL_CONFIG" ] && source "$AWS_VAULT_LOCAL_CONFIG"
