#!/usr/bin/env bash
# Open or update the issue that reports a failed xRX500 update or promotion.
#
# Usage: report-issue.sh <bundle-dir>
#
# There is one open issue per branch prefix, with the label xrx500-update. Its
# text is the summary of the latest failure, and every failure adds a comment.
# The issue only reports. Nothing reads it back, and it is locked so that only
# collaborators can comment.
#
# Needs gh with GH_TOKEN, which needs issues: write, and GITHUB_REPOSITORY.
set -euo pipefail

bundle=$1
repo=$GITHUB_REPOSITORY
label=xrx500-update
prefix=${XRX500_PREFIX:-}
title="xRX500 update failed${prefix:+ on the ${prefix%/} branches}"

gh label create "$label" -R "$repo" --color d93f0b \
	--description "Failures of the automated xRX500 update" > /dev/null 2>&1 || true

class=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["class"])' "$bundle/meta.json")
body=$(mktemp)
{
	cat "$bundle/summary.md"
	echo
	echo "Updated by run ${GITHUB_RUN_ID:-unknown}. .github/xrx500/README.md on the CI branch describes the classes."
} > "$body"

number=$(gh issue list -R "$repo" --label "$label" --state open --json number,title \
	--jq "map(select(.title == \"$title\")) | .[0].number // empty")
if [ -z "$number" ]; then
	url=$(gh issue create -R "$repo" --title "$title" --label "$label" --body-file "$body")
	number=${url##*/}
	gh api -X PUT "repos/$repo/issues/$number/lock" > /dev/null ||
		echo "::warning::Cannot lock issue #$number."
else
	gh issue edit "$number" -R "$repo" --body-file "$body" > /dev/null
	gh issue comment "$number" -R "$repo" \
		--body "Run ${GITHUB_RUN_ID:-unknown} failed with class \`$class\`." > /dev/null ||
		echo "::warning::Cannot comment on issue #$number."
fi
rm "$body"
echo "Reported in issue #$number."
