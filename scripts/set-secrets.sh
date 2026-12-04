#!/usr/bin/env bash
# One-time: load the App Store Connect key into the repo's GitHub secrets.
# Run from anywhere on the Mac:  bash scripts/set-secrets.sh [path/to/AuthKey_XXXX.p8]
set -euo pipefail
REPO=shieldyguy/phobros

command -v gh >/dev/null || { echo "Needs the GitHub CLI: brew install gh && gh auth login"; exit 1; }

KEY="${1:-$(ls -t ~/Downloads/AuthKey_*.p8 2>/dev/null | head -1)}"
[ -f "$KEY" ] || { echo "No AuthKey_*.p8 found. Pass its path as the first argument."; exit 1; }

KEY_ID=$(basename "$KEY" .p8); KEY_ID=${KEY_ID#AuthKey_}
echo "Key file: $KEY  (Key ID $KEY_ID)"
read -rp "Issuer ID (top of the Integrations > App Store Connect API page): " ISSUER
read -rp "Team ID (developer.apple.com/account > Membership details): " TEAM

gh secret set ASC_KEY_P8    -R "$REPO" < "$KEY"
gh secret set ASC_KEY_ID    -R "$REPO" -b "$KEY_ID"
gh secret set ASC_ISSUER_ID -R "$REPO" -b "$ISSUER"
gh secret set APPLE_TEAM_ID -R "$REPO" -b "$TEAM"
echo "Done. Kicking off a build..."
gh workflow run testflight.yml -R "$REPO" && echo "Watch it: gh run watch -R $REPO"
