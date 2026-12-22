#!/usr/bin/env bash
# Decide whether a finished xRX500 build is promoted.
#
# Usage: promote-check.sh <build-run-id> <out-dir>
#
# A build is promoted only if all of this holds:
#   - It is a dispatched run of xrx500.yml in this repository, on the
#     candidate branch intel-mips-xrx500-ci-next or test/intel-mips-xrx500-ci-next.
#   - A successful run of xrx500-update.yml on the default branch recorded its
#     head commit in pending.json, and the candidate branch still points there.
#   - Every job of the build succeeded, and no package shard ran out of time.
#   - It signed with the key of the last promoted build.
#   - The image, signed-feed and ImageBuilder checks ran successfully.
#   - No target package failed to build or download.
#
# <out-dir> receives
#   promote.env   PROMOTE=yes|no, PREFIX, REASON, and for yes the SHAs and
#                 leases of the push
#   pending.json  the matching pending.json
#   report/       the build's report artifact
#   baseline/     the last promoted build's report, from the release
#   latest.json   the new latest.json, for yes
#   failure.env   when the build failed or regressed. The script then exits
#                 with 1.
# A run that is not a candidate gives PROMOTE=no and exits with 0.
#
# Needs gh with GH_TOKEN (actions: read) and GITHUB_REPOSITORY.
set -euo pipefail

scripts=$(dirname "$(readlink -f "$0")")
id=$1
mkdir -p "$2"
out=$(readlink -f "$2")
repo=$GITHUB_REPOSITORY
rm -f "$out/promote.env" "$out/failure.env" "$out/latest.json" "$out/pending.json"

env_out() {
	printf '%s=%q\n' "$1" "$2" >> "$out/promote.env"
}

nothing() {
	echo "Not promoting run $id: $1"
	env_out PROMOTE no
	env_out REASON "$1"
	exit 0
}

# fail <class> <message>, plus KEY=value pairs for failure.env.
fail() {
	local class=$1 message=$2
	shift 2
	echo "::error::$message"
	{
		printf 'CLASS=%q\n' "$class"
		printf 'STAGE=%q\n' promote
		printf 'MESSAGE=%q\n' "$message"
		printf 'CANDIDATE_NEXT=%q\n' "${next:-}"
		printf 'CANDIDATE_CI_NEXT=%q\n' "${head_sha:-}"
		for kv in "$@"; do
			printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"
		done
	} > "$out/failure.env"
	env_out PROMOTE no
	env_out REASON "$message"
	exit 1
}

json() {
	python3 -c 'import json, sys
d = json.load(sys.stdin)
for k in sys.argv[1:]:
    d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)' "$@"
}

run=$(gh api "repos/$repo/actions/runs/$id")
path=$(json path <<< "$run")
event=$(json event <<< "$run")
head_branch=$(json head_branch <<< "$run")
head_sha=$(json head_sha <<< "$run")
head_repo=$(json head_repository full_name <<< "$run")
status=$(json status <<< "$run")
conclusion=$(json conclusion <<< "$run")
title=$(json display_title <<< "$run")

case $path in
.github/workflows/xrx500.yml|.github/workflows/xrx500.yml@*) ;;
*) nothing "it is a run of $path, not of xrx500.yml." ;;
esac
[ "$event" = workflow_dispatch ] || nothing "it was started by $event, not by a dispatch."
[ "$head_repo" = "$repo" ] || nothing "it ran on $head_repo."
case $head_branch in
intel-mips-xrx500-ci-next) prefix= ;;
test/intel-mips-xrx500-ci-next) prefix=test/ ;;
*) nothing "it ran on $head_branch, which is not a candidate branch." ;;
esac
env_out PREFIX "$prefix"
[ "$status" = completed ] || nothing "it has not completed."
case $title in
*throwaway*) nothing "it signed with a throwaway key." ;;
esac

# The newest successful update runs on the default branch. Each that pushed a
# candidate left a pending.json.
default=$(gh api "repos/$repo" --jq .default_branch)
found=
for uid in $(gh api "repos/$repo/actions/workflows/xrx500-update.yml/runs?branch=$default&status=success&per_page=20" \
	--jq '.workflow_runs[] | select(.event == "schedule" or .event == "workflow_dispatch") | .id'); do
	tmp=$(mktemp -d)
	if gh run download "$uid" -R "$repo" -n xrx500-pending -D "$tmp" > /dev/null 2>&1 &&
	   [ "$(json ci_next < "$tmp/pending.json")" = "$head_sha" ] &&
	   [ "$(json prefix < "$tmp/pending.json")" = "$prefix" ]; then
		cp "$tmp/pending.json" "$out/pending.json"
		found=$uid
	fi
	rm -r "$tmp"
	[ -z "$found" ] || break
done
[ -n "$found" ] || nothing "no update run recorded $head_sha as its candidate."
next=$(json next < "$out/pending.json")
current=$(gh api "repos/$repo/git/ref/heads/$head_branch" --jq .object.sha)
[ "$current" = "$head_sha" ] || nothing "$head_branch has moved on to $current."

if [ "$conclusion" = cancelled ]; then
	nothing "it was cancelled."
fi

# Every job has to succeed, the package shards included.
gh api --paginate "repos/$repo/actions/runs/$id/jobs?per_page=100" \
	--jq '.jobs[] | [.id, .conclusion, .name] | @tsv' > "$out/jobs.tsv"
bad=$(awk -F'\t' '$2 != "success"' "$out/jobs.tsv")
if [ "$conclusion" != success ] || [ -n "$bad" ]; then
	mkdir -p "$out/job-logs"
	transient=no
	while IFS=$'\t' read -r jid _ name; do
		[ -n "$jid" ] || continue
		log=$out/job-logs/$jid.txt
		gh api "repos/$repo/actions/jobs/$jid/logs" 2>/dev/null | tail -n 300 > "$log" || true
		if grep -qE 'No space left on device|has exceeded the maximum execution time|The runner has received a shutdown signal|lost communication with the server' "$log"; then
			transient=yes
		fi
		echo "$name" >> "$out/failed-jobs.txt"
	done <<< "$bad"
	jobs=$(paste -sd, "$out/failed-jobs.txt" 2>/dev/null || true)
	if [ "$transient" = yes ]; then
		fail transient "The build failed on the runner: disk space, time limit or a lost runner." "JOBS=$jobs"
	fi
	fail build "The build failed in ${jobs:-a job}." "JOBS=$jobs"
fi

# A successful workflow alone does not prove that the image checks ran: a
# job or step can be skipped while the workflow still succeeds.
require_steps() {
	local name=$1 steps=$2 jid
	local -a ids
	shift 2
	mapfile -t ids < <(awk -F'\t' -v name="$name" '$3 == name { print $1 }' "$out/jobs.tsv")
	[ "${#ids[@]}" -eq 1 ] || fail build "The build did not complete the required image checks."
	jid=${ids[0]}
	gh api "repos/$repo/actions/jobs/$jid" \
		--jq '.steps[] | select(.conclusion == "success") | .name' > "$out/$steps" ||
		fail build "The build did not complete the required image checks."
	for name in "$@"; do
		grep -qxF -- "$name" "$out/$steps" ||
			fail build "The build did not complete the required image checks."
	done
}
require_steps "Images, kernel modules, SDK and ImageBuilder" target-steps.txt \
	"Check the images"
require_steps "Sign and assemble the download tree" assemble-steps.txt \
	"Assemble, index and sign" "Build images with the ImageBuilder"

report=$(gh api "repos/$repo/actions/runs/$id/artifacts?per_page=100" \
	--jq '.artifacts[].name | select(test("^openwrt-.*-intel-mips-xrx500-report$"))' | head -n1)
[ -n "$report" ] || fail build "The build has no report artifact."
revision=${report#openwrt-}
revision=${revision%-intel-mips-xrx500-report}
rm -rf "$out/report" "$out/baseline"
gh run download "$id" -R "$repo" -n "$report" -D "$out/report"

[ -f "$out/report/failed.txt" ] && [ -f "$out/report/packages.tsv" ] &&
	[ -f "$out/report/public-key.pem" ] || fail build "The build report is incomplete."

if grep -q 'ran out of time' "$out/report/failed.txt" 2>/dev/null; then
	fail transient "A package shard ran out of time, so packages are missing." "LOG=report/failed.txt"
fi

tag=${prefix}xrx500-latest
mkdir -p "$out/baseline"
gh release download "$tag" -R "$repo" -D "$out/baseline" \
	-p failed.txt -p packages.tsv -p public-key.pem > /dev/null 2>&1 || true

if [ -f "$out/baseline/public-key.pem" ] &&
   ! cmp -s "$out/baseline/public-key.pem" "$out/report/public-key.pem"; then
	fail build "The build signed with another key than the last promoted build." "LOG=report/public-key.pem"
fi

if ! "$scripts/compare-packages.py" --images-only "$out/baseline" "$out/report" "$out/regression"; then
	fail package-regression "The target build has failed packages." \
		"LOG=regression/regression.txt"
fi

python3 - "$out/pending.json" "$out/latest.json" "$id" "$revision" "$found" <<'EOF'
import datetime
import json
import sys

pending = json.load(open(sys.argv[1]))
json.dump({
    "run_id": int(sys.argv[3]),
    "revision": sys.argv[4],
    "snapshot": pending["snapshot"],
    "main_line": pending["next"],
    "ci_sha": pending["ci_next"],
    "promoted_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "base": pending["base"],
    "update_run_id": int(sys.argv[5]),
}, open(sys.argv[2], "w"), indent=2)
EOF

env_out PROMOTE yes
env_out NEXT "$next"
env_out CI_NEXT "$head_sha"
env_out MAIN_EXPECTED "$(json main_line_old < "$out/pending.json")"
env_out CI_EXPECTED "$(json ci_old < "$out/pending.json")"
env_out REVISION "$revision"
echo "Promoting run $id: main line $next, CI branch $head_sha."
