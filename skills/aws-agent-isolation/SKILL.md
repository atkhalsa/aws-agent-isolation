---
name: aws-agent-isolation
description: >-
  Audit local AWS CLI credential exposure to AI coding agents and enforce safe
  AWS usage rules on macOS and Linux. Use when a user asks to secure or audit
  their local ~/.aws setup, isolate prod/client AWS accounts from agents, or
  when operating in an environment protected by aws-agent-isolation (_awsprod).
---

# AWS Agent Isolation Skill

Use this skill to:
1. Follow strict AWS access guardrails when running in an isolated environment.
2. Help users audit local `~/.aws` exposure to AI coding agents (read-only, zero secrets printed).
3. Guide users to set up OS-level isolation (`_awsprod` + `sudo` Touch ID / PAM + STS downscoping) in their own terminal.

---

## Mandatory Agent AWS Access Rules

Always follow these rules when working with AWS locally:
- **Only use AWS profiles currently present in `~/.aws/credentials`** (e.g., `dev` or `*-ro` temporary STS profiles).
- **Never run** `sudo`, `aws-run`, `aws-exec`, `aws-exec-profile`, `with-profile`, `aws-vault-*`, or `aws sso login`.
- **Never read or print secret values** from `~/.aws/credentials` or `~/.aws/sso/cache`.
- **If AWS returns `ExpiredToken`, `InvalidClientTokenId`, or missing profile errors**, stop immediately and ask the user to refresh the profile in their terminal (e.g., `aws-refresh <profile>` for SSO or `aws-refresh-ro <profile>` for static IAM Users).

---

## Read-Only Exposure Audit

When a user asks to check whether their local AWS setup is exposed to AI coding agents, run the read-only audit (never prints secret keys or tokens):

- If this repository is cloned locally:
  ```bash
  ./setup-wizard.sh --audit
  ```
- If `aws-vault-helpers.zsh` is already installed:
  ```bash
  aws-audit
  ```
- Or directly from GitHub (read-only, modifies nothing):
  ```bash
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.sh)" -- --audit
  ```

### What the Audit Checks
1. **Shared AWS SSO token cache (`~/.aws/sso/cache/*.json`):** A live SSO token grants `sso:GetRoleCredentials` for *every* account assigned to the Identity Center user (including `prod`), even if `prod` is removed from `~/.aws/config`.
2. **Static `AKIA...` IAM User keys in `~/.aws/credentials`:** Long-lived keys readable by every process running as the user.
3. **Exposed `prod` / `admin` / `sso-session` / `role_arn` profiles in `~/.aws/config`.**
4. **Shell environment variables** (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`).
5. **Vault isolation status** (`_awsprod` user, `/var/awsprod` `0700` boundary, root-owned `/usr/local/etc/aws-vault-helpers.zsh`).

---

## Guiding Setup & Daily Usage

Do **not** run `setup-wizard.sh` with `sudo` yourself—give the user the command to run in their own interactive terminal:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/atkhalsa/aws-agent-isolation/main/install.sh)"
```

### Quick Reference for the User
- `awz` / `aws-menu` — Arrow-key interactive menu + live status
- `aws-vault-login <profile>` — Log into SSO inside `_awsprod`
- `aws-refresh <profile>` — Mint temporary STS creds for allowlisted `dev` / `*-ro` SSO profiles
- `aws-refresh-ro <iam-user-profile>` — Downscope a static IAM User to `ReadOnlyAccess` or `ViewOnlyAccess` STS creds via `sts:GetFederationToken`
- `with-profile <profile> <cmd...>` — Run unmodified scripts (`node`, `just`, `cdk`, `aws`, `boto3`) with an ephemeral `0700` profile dir
- `aws-run <profile> <aws args...>` — Run AWS CLI / SSM tunnels directly inside `_awsprod`
- `aws-clear <profile>` — Remove a temporary profile from `~/.aws/credentials`
