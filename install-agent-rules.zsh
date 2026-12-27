#!/usr/bin/env bash
# Idempotently installs global AWS Access Rules across common local AI coding agents (macOS & Linux).
# Safe to re-run: preserves existing rules/settings and avoids duplicates.
set -euo pipefail

RULE_BLOCK=$(cat <<'RULE'
## AWS Access Rules
- Only use AWS profiles currently present in `~/.aws/credentials` (e.g. dev or `*-ro` profiles).
- Never run `sudo`, `aws-run`, `aws-exec`, `aws-vault-*`, or `aws sso login`.
- If AWS returns `ExpiredToken` or missing profile errors, stop and ask me to refresh the profile.
RULE
)

append_if_missing() {
  local file="$1"
  mkdir -p "$(dirname "$file")"
  touch "$file"
  if grep -q "## AWS Access Rules" "$file"; then
    echo "Already present: $file"
  else
    printf '\n%s\n' "$RULE_BLOCK" >> "$file"
    echo "Updated: $file"
  fi
}

# 1. Antigravity (global)
append_if_missing ~/.gemini/config/GEMINI.md

# 2. Claude Code (global instructions + merge permissions.deny safely)
append_if_missing ~/.claude/CLAUDE.md
python3 - <<'PY'
import json, os

path = os.path.expanduser("~/.claude/settings.json")
os.makedirs(os.path.dirname(path), exist_ok=True)
data = {}
if os.path.exists(path):
    with open(path) as f:
        content = f.read().strip()
        if content:
            data = json.loads(content)

deny_list = [
    "Bash(sudo *)",
    "Bash(aws-run*)",
    "Bash(aws-exec*)",
    "Bash(aws-vault-*)",
    "Bash(aws sso login*)",
]
perms = data.setdefault("permissions", {})
deny = perms.setdefault("deny", [])
for rule in deny_list:
    if rule not in deny:
        deny.append(rule)

with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print("Updated: ~/.claude/settings.json")
PY

# 3. Codex CLI (global)
append_if_missing ~/.codex/AGENTS.md

# 4. Grok Build / Grok CLI (global)
append_if_missing ~/.grok/AGENTS.md

echo ""
echo "Done! For Cursor, paste the 4 lines below into Settings -> Rules -> User Rules:"
echo ""
printf '%s\n' "$RULE_BLOCK"
