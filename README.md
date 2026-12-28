# Securing Local AWS CLI Profiles from AI Coding Agents (macOS & Linux)

This bundle isolates production and partner/client AWS credentials behind an **OS user boundary + `sudo` authentication** (Touch ID on macOS; password, `pam_fprintd`, or YubiKey `pam_u2f` on Linux), while keeping everyday `dev` and `ReadOnly` workflows seamless for AI coding agents (Antigravity, Claude Code, Codex, Cursor, Grok).

Works in both **`zsh`** and **`bash`** on **macOS** and **Linux** (Ubuntu, Debian, Fedora, RHEL, Arch, WSL2).

---

## Quick Start

### 0. Check your current exposure first (2-second read-only audit)

Before changing anything, scan your local `~/.aws` for live SSO tokens, static `AKIA` keys, and exposed prod/admin profiles (never prints secrets, needs no `sudo`):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.sh)" -- --audit
```

### 1. One-time setup (macOS & Linux)

**One-line install (`curl`):**
```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.sh)"
```

**Or clone & inspect first (recommended if you want to review scripts before running):**
```bash
git clone https://github.com/atkhalsa/aws-agent-isolation.git
cd aws-agent-isolation
./setup-wizard.sh
```

The setup wizard automatically:
- Backs up your existing `~/.aws` first
- **macOS:** Enables Touch ID for `sudo` (`/etc/pam.d/sudo_local`, survives macOS updates) and creates hidden user `_awsprod` via `dscl`
- **Linux:** Creates system user `_awsprod` via `useradd --system` and checks PAM `sudo` configuration (`fprintd` / `pam_u2f` / password)
- Locks `/var/awsprod` (`0700`) and enforces `timestamp_timeout=0` on `_awsprod` via `/etc/sudoers.d/awsprod` (fresh auth prompt every time)
- Copies your master `~/.aws` into `/var/awsprod/.aws`, inspects every profile, and lets you interactively pick which `dev`/`*-ro` profiles agents are allowed to refresh
- Installs root-owned `/usr/local/etc/aws-vault-helpers.zsh` + `/usr/local/etc/aws-vault-local.zsh` (`chmod 644` so agents can't tamper with them) and wires `~/.zshrc` and/or `~/.bashrc`
- Optionally installs global AWS Access Rules for Antigravity, Claude Code (+ `permissions.deny`), Codex CLI, and Grok Build

### 2. Daily use (no commands to memorize!)

After reloading your shell (`source ~/.zshrc` or `source ~/.bashrc`), run **`awz`** (or `aws-menu`):

```bash
awz
```

It shows your live credential status (active agent profiles, active tab env, clean SSO cache, zero static `AKIA` keys) with an **arrow-key interactive menu** (`↑`/`↓` or `j`/`k`, `Enter` to select, `q`/`Esc` to cancel):
- SSO login (`aws-vault-login`)
- Refreshing `dev` / `ReadOnly` SSO profiles for agents (`aws-refresh`)
- Minting downscoped `ReadOnly` or `ViewOnly` STS tokens from partner IAM User `AKIA` keys (`aws-refresh-ro`, 4h default)
- Running unmodified scripts (`node`, `just`, `cdk`, `aws`, `boto3`) with a vault profile (`with-profile` / `aws-exec-profile`)
- Opening isolated AWS CLI / SSM tunnels inside `_awsprod` (`aws-run`)
- Loading/unloading a dev or ReadOnly profile into just the current terminal tab (`aws-env` / `aws-env-clear`, with native **Starship** `AWS_VAULT` prompt support)
- Clearing temporary agent credentials (`aws-clear`)

---

## Why Simply Hiding `prod` from `~/.aws/config` Isn't Enough

1. **The AWS SSO shared-token trap:** When you run `aws sso login`, AWS CLI writes a plaintext SSO bearer token to `~/.aws/sso/cache/*.json` (hardcoded under `$HOME`). That token is scoped to your **entire IAM Identity Center user**, not one profile. If your SSO user can access both `dev` and `prod`, logging into `dev` lets any process running as your user call `aws sso get-role-credentials` to mint `prod` admin keys—even if `[profile prod]` is deleted from `~/.aws/config`.
2. **Static IAM User keys (`AKIA...`):** Partner/client IAM User keys sitting in `~/.aws/credentials` are readable by every local agent running under your user.

---

## Architecture Overview

```text
[Browser + MFA]
      │  1. aws-vault-login <profile>  (Touch ID / sudo)
      ▼
/var/awsprod/.aws/          ← owned by _awsprod (chmod 700); agents get Permission denied
  ├── config                ← ALL SSO sessions, prod profiles, partner profiles
  ├── credentials           ← static partner AKIA keys (if any)
  └── sso/cache/*.json      ← master SSO token
      │
      ├──► aws-refresh <dev/ro>       (sudo) → writes scoped STS keys to ~/.aws/credentials
      ├──► aws-refresh-ro <iam-user>  (sudo) → downscopes IAM User to ReadOnly/ViewOnly STS
      ├──► with-profile <p> <cmd...>  (sudo) → ephemeral 0700 config/creds for ONE command
      ├──► aws-exec <p> -- <cmd...>   (sudo) → injects STS env vars + AWS_REGION for ONE process
      └──► aws-run <p> <aws args...>  (sudo) → runs AWS CLI / SSM directly inside _awsprod
```

### Three Security Barriers
1. **OS kernel file permissions:** Agents run as your user and get `Permission denied` on `/var/awsprod/.aws/` (`0700`, `_awsprod`).
2. **Zero-timeout `sudo`:** Invoking `_awsprod` always requires fresh authentication (`timestamp_timeout=0` — Touch ID on macOS, password/fingerprint/YubiKey on Linux), preventing agents from invoking it or piggybacking on a prior `sudo`.
3. **Cryptographic separation:** Normal `~/.aws/credentials` only ever holds short-lived STS tokens (`ASIA...`) scoped to `dev` or `ReadOnlyAccess`/`ViewOnlyAccess`—never your SSO OIDC token, never `prod` write roles, and never static `AKIA...` keys.

---

## Command Cheat Sheet (Direct CLI)

| Task | Command | Who can see the creds? |
|---|---|---|
| **Interactive wizard** | `awz` *(or `aws-menu`)* | Shows live status + arrow-key menu |
| **Log into SSO** | `aws-vault-login myorg-dev` | Only `_awsprod` vault |
| **Give agents `dev` / `*-ro` SSO access** | `aws-refresh myorg-dev` | All local apps, IDEs, agents (`~/.aws/credentials`) |
| **Give agents partner ReadOnly access** *(from IAM User)* | `aws-refresh-ro partner-dev` | All local apps/agents under `[partner-dev-ro]` (4h default; enforced by AWS STS) |
| **Clean up a temporary agent profile** | `aws-clear partner-dev-ro` | Removes it from `~/.aws/credentials` |
| **Run unmodified scripts / `just` / Node / `boto3`** | `with-profile myorg-prod just deploy prod myorg-prod` | Ephemeral `0700` temp dir for that command only (sets `AWS_SDK_LOAD_CONFIG=1`, auto-wiped on exit) |
| **Run a prod CLI command or SSM tunnel** | `aws-run myorg-prod ssm start-session --target i-...` | Only `_awsprod` (never enters your user's env or disk) |
| **Load / unload dev or RO in current tab only** | `aws-env myorg-prod-ro` / `aws-env-clear` | Current terminal tab only (sets `AWS_VAULT` for Starship prompt) |
| **End SSO session** | `aws-vault-logout` | Revokes vault SSO token |

Run `aws-help` anytime for a quick reminder.

---

## Files Included

- `audit.sh` — Read-only local exposure checker (no `sudo`, never prints secrets).
- `install.sh` *(and `install.zsh`)* — Remote `curl` bootstrapper for macOS & Linux (supports `--audit`, full setup, or `--update`).
- `setup-wizard.sh` *(and `setup-wizard.zsh`)* — Interactive macOS & Linux one-time setup wizard (safe backup + idempotent; also supports `--audit`).
- `aws-vault-helpers.zsh` — Generic root-owned helpers (`zsh` & `bash` compatible) + `awz` / `aws-menu` arrow-key wizard + `aws-audit` (auto-sources `/usr/local/etc/aws-vault-local.zsh` if present).
- `aws-vault-local.example.zsh` — Template for `/usr/local/etc/aws-vault-local.zsh` (custom allowlists, `with-*` shortcuts, and `aws-help-local`).
- `install-agent-rules.zsh` — Idempotent global AWS Access Rules installer for Antigravity, Claude Code (+ `permissions.deny`), Codex CLI, and Grok Build.
- `skills/aws-agent-isolation/SKILL.md` — Installable Agent Skill so coding agents know the AWS Access Rules and can run the read-only exposure audit.

### Install as an Agent Skill *(optional)*
Teach your coding agents the AWS Access Rules and read-only audit workflow automatically:

```bash
npx skills add atkhalsa/aws-agent-isolation
```

### Updating Later (Preserves Personal Config)
All machine-specific settings (`AWS_DEFAULT_REFRESH_PROFILE`, `AWS_REFRESH_ALLOWLIST`, personal `with-*` shortcuts, and optional `aws-help-local`) live in **`/usr/local/etc/aws-vault-local.zsh`** (`chmod 644`, owned by `root`). Update `/usr/local/etc/aws-vault-helpers.zsh` anytime without touching your local config:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.sh)" -- --update
source ~/.zshrc   # or: source ~/.bashrc
```

---

## Linux Optional Tip: Biometric / Hardware Key for `sudo`

On Linux, `sudo` prompts for your password on every `_awsprod` call by default. For a macOS Touch ID-like experience, you can optionally enable:
- **Fingerprint reader:** install `fprintd` / `libpam-fprintd` and enable fingerprint auth via `sudo pam-auth-update` (Ubuntu/Debian) or `authselect enable-feature with-fingerprint` (Fedora/RHEL).
- **YubiKey / FIDO2 tap:** install `libpam-u2f` (`pamu2fcfg`) and add `auth sufficient pam_u2f.so` at the top of `/etc/pam.d/sudo`.

---

## Security Notes & Verification

- **Delete your backup after verifying:** `setup-wizard.sh` creates `~/.aws.backup.<timestamp>` before pruning. Once `aws-vault-login`, `aws-refresh`, and `aws-run` work, delete that backup (`rm -rf ~/.aws.backup.*`) so no plaintext keys remain on disk.
- **Longer ReadOnly SSO sessions:** For SSO profiles (`aws-refresh`), session duration is set in **AWS IAM Identity Center → Permission sets → Session duration** (1–12h). For IAM User profiles (`aws-refresh-ro`), default duration is 4h (`14400`s) and supports up to 36h.
- **`ReadOnlyAccess` vs `ViewOnlyAccess`:** `ReadOnlyAccess` blocks all writes/mutations but allows reading S3/CloudWatch/DB data. Choose `ViewOnlyAccess` in `awz` (or `aws-refresh-ro partner-dev "" 14400 viewonly`) when agents only need infrastructure metadata.
- **IAM cross-account check:** Verify your `dev` IAM role cannot `sts:AssumeRole` into `prod` or partner accounts.
- **Never approve unexpected auth prompts:** If Touch ID or `sudo` prompts when *you* didn't run an `aws-*` / `with-profile` command, cancel it immediately.

---

## License

[MIT](./LICENSE)
