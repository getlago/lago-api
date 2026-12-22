#!/usr/bin/env bash
# Refreshes app/config/signup/disposable_domains.txt from the disposable-email-domains blocklist (CC0).
# Needs the GitHub CLI (gh), signed in or with GH_TOKEN set. Run it from the repository root.
#
# Usage: scripts/update_signup_disposable_domains.sh [sha]
# Takes the list as of the given upstream commit, or the latest one by default.
set -euo pipefail

REPO="disposable-email-domains/disposable-email-domains"
FILE="disposable_email_blocklist.conf"
TARGET="app/config/signup/disposable_domains.txt"

# The last commit that changed the list, as of the given one. An unknown sha fails here, before anything is written.
commit=$(gh api "repos/$REPO/commits?per_page=1&path=$FILE${1:+&sha=$1}" --jq '.[0] | .sha + " " + .commit.committer.date')
read -r sha date <<<"$commit"
body=$(gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/$FILE?ref=$sha")

# A truncated or empty download would silently let every disposable domain through.
count=$(grep -cv '^[[:space:]]*\(#\|$\)' <<<"$body" || true)
if [ "$count" -lt 5000 ]; then
  echo "Refusing to write $TARGET: only $count domains in $REPO@$sha" >&2
  exit 1
fi

{
  echo "# Disposable email domains refused by self-serve signup, on top of the email_data gem lists."
  echo "# Copied from https://github.com/$REPO (CC0) by scripts/update_signup_disposable_domains.sh: do not edit by hand."
  echo "# Company domains refused by mistake go into LAGO_SIGNUP_ALLOWED_EMAIL_DOMAINS, never here."
  echo "# Source: $REPO@$sha ($date), $count domains."
  printf '%s\n' "$body"
} >"$TARGET"

echo "Wrote $count domains from $REPO@$sha to $TARGET"
