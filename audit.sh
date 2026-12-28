#!/usr/bin/env bash
# Read-only security audit: checks whether local ~/.aws credentials/tokens are exposed to AI agents.
# Never prints secret keys or tokens, never modifies files, and never invokes sudo.
set -euo pipefail

python3 - <<'PY'
import configparser, datetime, glob, json, os, pwd, stat

aws_dir = os.path.expanduser("~/.aws")
issues = []
warnings = []
ok_notes = []

print("")
print("==============================================================")
print("  AWS Agent Isolation — Local Exposure Audit (read-only)")
print("==============================================================")

# 1. Check ~/.aws/sso/cache for live or cached SSO bearer tokens
sso_cache_dir = os.path.join(aws_dir, "sso", "cache")
sso_files = glob.glob(os.path.join(sso_cache_dir, "*.json"))
live_sso = 0
expired_sso = 0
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
    issues.append(
        f"LIVE AWS SSO token(s) in ~/.aws/sso/cache ({live_sso} active) — "
        "any local agent can call `aws sso get-role-credentials` for EVERY account "
        "assigned to your Identity Center user (including prod)!"
    )
elif expired_sso:
    warnings.append(f"Expired SSO token file(s) left in ~/.aws/sso/cache ({expired_sso}). Clean with: rm -rf ~/.aws/sso/cache")
else:
    ok_notes.append("No AWS SSO bearer tokens in ~/.aws/sso/cache")

# 2. Check ~/.aws/credentials for static AKIA keys and temp ASIA tokens
cred_path = os.path.join(aws_dir, "credentials")
static_profiles = []
temp_profiles = []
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
    issues.append(
        f"Static IAM User key(s) (AKIA...) in ~/.aws/credentials: {', '.join(static_profiles)} — "
        "readable by any local agent."
    )
else:
    ok_notes.append("No static AKIA keys in ~/.aws/credentials")

if temp_profiles:
    ok_notes.append(f"Active temporary STS profile(s) in ~/.aws/credentials: {', '.join(temp_profiles)}")

# 3. Check ~/.aws/config for sso-sessions, sso profiles, role chains, and prod/admin profiles
conf_path = os.path.join(aws_dir, "config")
sso_sessions = []
sso_profiles = []
prod_write_profiles = []
role_profiles = []
if os.path.exists(conf_path):
    ccfg = configparser.RawConfigParser()
    ccfg.read(conf_path)
    for sec in ccfg.sections():
        if sec.startswith("sso-session "):
            sso_sessions.append(sec[12:])
            continue
        name = sec[8:] if sec.startswith("profile ") else sec
        items = dict(ccfg.items(sec))
        if "sso_session" in items or "sso_start_url" in items:
            sso_profiles.append(name)
        if "role_arn" in items:
            role_profiles.append(name)
        low = name.lower()
        if any(tok in low for tok in ("prod", "admin", "live")) and not low.endswith("-ro"):
            prod_write_profiles.append(name)

if sso_sessions or sso_profiles:
    issues.append(
        f"SSO config present in normal ~/.aws/config "
        f"(sessions: {len(sso_sessions)}, profiles: {', '.join(sso_profiles) or 'none'}) — "
        "running `aws sso login` as your user will expose an org-wide SSO token to agents."
    )
else:
    ok_notes.append("No SSO sessions/profiles in normal ~/.aws/config")

if prod_write_profiles:
    issues.append(
        f"Prod/admin write profile(s) exposed in normal ~/.aws/config: {', '.join(prod_write_profiles)}"
    )
else:
    ok_notes.append("No prod/admin write profiles in normal ~/.aws/config")

if role_profiles:
    warnings.append(
        f"Assumed-role profile(s) in ~/.aws/config: {', '.join(role_profiles)} — "
        "verify none can assume into prod/partner accounts."
    )

# 4. Check shell environment variables
if os.environ.get("AWS_ACCESS_KEY_ID"):
    ak = os.environ["AWS_ACCESS_KEY_ID"]
    kind = "static AKIA" if ak.startswith("AKIA") else "temporary STS"
    vault_name = os.environ.get("AWS_VAULT", "")
    extra = f" ({vault_name})" if vault_name else ""
    warnings.append(
        f"AWS_ACCESS_KEY_ID ({kind}{extra}) is currently exported in this shell — "
        "child processes/agents launched from this tab will inherit it."
    )

# 5. Check OS vault isolation status
vault_user = os.environ.get("AWS_VAULT_USER", "_awsprod")
try:
    pwd.getpwnam(vault_user)
    ok_notes.append(f"Vault user '{vault_user}' exists")
    if os.path.exists("/var/awsprod"):
        try:
            os.listdir("/var/awsprod")
            issues.append("/var/awsprod is readable by your normal user! Fix permissions: sudo chmod 700 /var/awsprod")
        except PermissionError:
            ok_notes.append("/var/awsprod is properly locked (Permission denied to normal user/agents)")
except KeyError:
    warnings.append(f"Vault user '{vault_user}' is not set up yet")

helpers_path = "/usr/local/etc/aws-vault-helpers.zsh"
if os.path.exists(helpers_path):
    st = os.stat(helpers_path)
    if st.st_uid == 0 and not (st.st_mode & (stat.S_IWGRP | stat.S_IWOTH)):
        ok_notes.append(f"{helpers_path} is installed and root-owned (tamper-resistant)")
    else:
        warnings.append(f"{helpers_path} is writable by non-root! Fix with: sudo chown root:wheel (or root:root) && sudo chmod 644")

# Print report
print("")
if issues:
    print("  [HIGH RISK — EXPOSED TO LOCAL AGENTS]")
    for msg in issues:
        print(f"    ✗ {msg}")
    print("")

if warnings:
    print("  [WARNINGS]")
    for msg in warnings:
        print(f"    ! {msg}")
    print("")

if ok_notes:
    print("  [OK]")
    for msg in ok_notes:
        print(f"    ✓ {msg}")
    print("")

if issues:
    print("  Verdict: AT RISK — run ./setup-wizard.sh to isolate prod/SSO/partner credentials.")
    raise SystemExit(1)
elif warnings:
    print("  Verdict: MOSTLY ISOLATED — review warnings above.")
else:
    print("  Verdict: PROTECTED — local AWS surface is cleanly isolated from AI agents.")
PY
