# Example machine-local AWS Vault overrides
#
# Copy and customize for your own machine (never commit your customized copy to a public repo):
#   sudo cp aws-vault-local.example.zsh /usr/local/etc/aws-vault-local.zsh
#   sudo chown root:wheel /usr/local/etc/aws-vault-local.zsh   # macOS (use root:root on Linux)
#   sudo chmod 644 /usr/local/etc/aws-vault-local.zsh
#
# Automatically sourced by /usr/local/etc/aws-vault-helpers.zsh and preserved across updates.

# Default profile when running `aws-refresh` with no arguments
AWS_DEFAULT_REFRESH_PROFILE="myorg-dev"

# Glob patterns allowed for `aws-refresh` (agent-visible STS creds in ~/.aws/credentials).
# Never use a broad wildcard like 'myorg-prod-*' that could match prod write/live profiles.
AWS_REFRESH_ALLOWLIST=(myorg-dev 'myorg-dev-*' myorg-prod-ro 'myorg-prod-*-ro')

# Glob patterns blocked from `aws-env` (force per-command Touch ID via aws-run / with-profile)
AWS_ENV_BLOCKLIST=('*-prod' '*-prod-live' 'prod' '*-admin')

# Optional shortcuts for Node.js, deploy tools (`just`, `cdk`, `sls`), `boto3`, etc.
with-prod-ro() { NODE_ENV=prod aws-exec-profile myorg-prod-ro -- env AWS_PROFILE=myorg-prod-ro "$@"; }
with-prod()    { NODE_ENV=prod aws-exec-profile myorg-prod -- env AWS_PROFILE=myorg-prod "$@"; }
with-dev-ro()  { NODE_ENV=dev aws-exec-profile myorg-dev-ro -- env AWS_PROFILE=myorg-dev-ro "$@"; }
with-dev()     { NODE_ENV=dev aws-exec-profile myorg-dev -- env AWS_PROFILE=myorg-dev "$@"; }

# Optional: append your custom shortcuts to `aws-help` output
aws-help-local() {
  cat <<'LOCAL_HELP'

Local Shortcuts (Touch ID):
  with-prod-ro <cmd...>                 Run any command with NODE_ENV=prod + myorg-prod-ro
  with-prod <cmd...>                    Run any command with NODE_ENV=prod + myorg-prod (Write)
  with-dev-ro <cmd...>                  Run any command with NODE_ENV=dev + myorg-dev-ro
  with-dev <cmd...>                     Run any command with NODE_ENV=dev + myorg-dev
LOCAL_HELP
}
