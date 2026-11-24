#!/usr/bin/env bash
# The deterministic part of an xRX500 update: choose the base, rebase the main
# line and the CI commits, pin the feeds, check the kernel patches and the
# configuration, and bundle the candidate.
#
# Usage: update-check.sh <openwrt-dir> <out-dir>
#
# <openwrt-dir> is a clone of this repository with full history. The script
# fetches upstream into it and moves its HEAD.
#
# <out-dir> receives
#   result.env        SKIP=yes|no, SKIP_REASON, and the SHAs of the candidate
#   candidate.json    the candidate, for pending.json
#   candidate.bundle  the branches refs/xrx500/next and refs/xrx500/ci-next,
#                     except one that the current main line or CI branch
#                     already contains. Those two are its prerequisites.
#   summary.md        for the run summary
#   state/            rebase-lines.sh's state directory
#   gate/             check-kernel-patches.sh's output directory
#   config/           the logs of the configuration check
#   failure.env       on failure, the class of the failure and what failed
# The script exits with 1 on a failure that failure.env describes.
#
# Environment:
#   XRX500_PREFIX        the prefix of every branch name, "test/" for the test
#                        pair, empty for the real branches
#   XRX500_REMOTE        the remote of this repository, default origin
#   XRX500_UPSTREAM_URL  default https://github.com/openwrt/openwrt.git
#   XRX500_REPOSITORY    owner/name of this repository. With it the script
#                        asks the GitHub API whether a candidate build or an
#                        AI candidate is open, through gh and GH_TOKEN.
#   XRX500_LATEST        latest.json of the last promotion, if there is one
#   XRX500_WEIGHTS       weights.tsv of the last promotion, if there is one
#   XRX500_GATE_IMAGE    the image for the kernel patch check, default
#                        ghcr.io/openwrt/tools:latest. "none" runs it here.
#   XRX500_DL_DIR        a download folder for the kernel patch check
#   XRX500_SKIP_CONFIG   1 skips the configuration check, for local tests
# and the variables of rebase-lines.sh.
set -euo pipefail

scripts=$(dirname "$(readlink -f "$0")")
mkdir -p "$2"
out=$(readlink -f "$2")
cd "$1"
rm -rf "$out/state" "$out/gate" "$out/config"
rm -f "$out/failure.env" "$out/result.env" "$out/candidate.json" "$out/candidate.bundle" "$out/summary.md"

prefix=${XRX500_PREFIX:-}
remote=${XRX500_REMOTE:-origin}
upstream_url=${XRX500_UPSTREAM_URL:-https://github.com/openwrt/openwrt.git}
repo=${XRX500_REPOSITORY:-}
gate_image=${XRX500_GATE_IMAGE:-ghcr.io/openwrt/tools:latest}
main_branch=${prefix}intel-mips-xrx500
ci_branch=${prefix}intel-mips-xrx500-ci
next_branch=${prefix}intel-mips-xrx500-next
ci_next_branch=${prefix}intel-mips-xrx500-ci-next
ai_prefix=${prefix}xrx500-ai/
if [ -n "${XRX500_WEIGHTS:-}" ] && [ ! -s "$XRX500_WEIGHTS" ]; then
	unset XRX500_WEIGHTS
fi

result() {
	printf '%s=%q\n' "$1" "$2" >> "$out/result.env"
}

skip() {
	echo "Skipping this update: $1"
	result SKIP yes
	result SKIP_REASON "$1"
	echo "Skipped: $1" >> "$out/summary.md"
	exit 0
}

# Copies a failure.env into out/ and stops. LOG in it is relative to out/.
failed() {
	[ "$1" -ef "$out/failure.env" ] || cp "$1" "$out/failure.env"
	result SKIP no
	exit 1
}

fail() {
	echo "::error::$3"
	{
		printf 'CLASS=%q\n' "$1"
		printf 'STAGE=%q\n' "$2"
		printf 'MESSAGE=%q\n' "$3"
	} > "$out/failure.env"
	result SKIP no
	exit 1
}

# Bundles the candidate refs that hold new commits. git bundle leaves out a
# ref whose commit the prerequisites already contain, and it refuses to write
# a bundle without any ref.
bundle() {
	local refs=() r
	for r in "$@"; do
		if ! git merge-base --is-ancestor "$r" "$OLD_MAIN" &&
		   ! git merge-base --is-ancestor "$r" "$OLD_CI"; then
			refs+=("$r")
		fi
	done
	[ ${#refs[@]} -gt 0 ] || return 0
	git bundle create -q "$out/candidate.bundle" "${refs[@]}" "^$OLD_MAIN" "^$OLD_CI"
}

# The API reports a run in one of several states before it completes.
runs_open() {
	local wf=$1 branch=$2 n=0 s
	for s in queued in_progress waiting requested pending; do
		n=$((n + $(gh api "repos/$repo/actions/workflows/$wf/runs?status=$s&per_page=1${branch:+&branch=$branch}" --jq .total_count)))
	done
	echo "$n"
}

if [ -n "$repo" ]; then
	if [ "$(runs_open xrx500.yml "$ci_next_branch")" -gt 0 ]; then
		skip "a build of $ci_next_branch is still running."
	fi
	if [ "$(runs_open xrx500-promote.yml "")" -gt 0 ]; then
		skip "a promotion is still running."
	fi
fi

git remote get-url xrx500-upstream > /dev/null 2>&1 || git remote add xrx500-upstream "$upstream_url"
git fetch -q --no-tags xrx500-upstream +refs/heads/main:refs/remotes/xrx500-upstream/main ||
	fail transient fetch "Cannot fetch upstream main."
for b in "$main_branch" "$ci_branch"; do
	git fetch -q --no-tags "$remote" "+refs/heads/$b:refs/remotes/$remote/$b" ||
		fail transient fetch "Cannot fetch $b."
done
# The push leases on these, so a missing branch is recorded as empty.
next_old=$(git ls-remote "$remote" "refs/heads/$next_branch" | cut -f1)
ci_next_old=$(git ls-remote "$remote" "refs/heads/$ci_next_branch" | cut -f1)

export XRX500_UPSTREAM=xrx500-upstream/main
export XRX500_MAIN=$remote/$main_branch
export XRX500_CI=$remote/$ci_branch
state=$out/state
if ! "$scripts/rebase-lines.sh" main "$state"; then
	[ -f "$state/failure.env" ] || fail transient main-rebase "rebase-lines.sh main failed without a failure.env."
	sed 's|^LOG=|LOG=state/|' "$state/failure.env" > "$out/failure.env"
	failed "$out/failure.env"
fi
cp "$state/summary.md" "$out/summary.md"
# shellcheck source=/dev/null
. "$state/state.env"

# The cycle has nothing to do if the last promotion built this main line and
# CI branch, and the base stays.
if [ -n "${XRX500_LATEST:-}" ] && [ -s "$XRX500_LATEST" ]; then
	read -r latest_main latest_ci < <(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get("main_line", ""), d.get("ci_sha", ""))' "$XRX500_LATEST")
	if [ "$MODE" = keep ] && [ "$OLD_MAIN" = "$latest_main" ] && [ "$OLD_CI" = "$latest_ci" ]; then
		skip "the last promotion already built this main line and CI branch on this base."
	fi
fi

# An AI candidate is a branch xrx500-ai/<run-id>. The run is the failed run it
# answers, and that run's failure bundle names the base and the main line it
# failed on.
if [ -n "$repo" ]; then
	while read -r ref; do
		[ -n "$ref" ] || continue
		id=${ref#refs/heads/"$ai_prefix"}
		case $id in
		*[!0-9]*|'') continue ;;
		esac
		tmp=$(mktemp -d)
		if gh run download "$id" -R "$repo" -n xrx500-failure -D "$tmp" > /dev/null 2>&1 &&
		   [ -f "$tmp/meta.json" ]; then
			read -r ai_base ai_main < <(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(d["base"]["new"] or "-", d["main_line"]["old"] or "-")' "$tmp/meta.json")
			rm -r "$tmp"
			if [ "$ai_base" = "$BASE" ] && [ "$ai_main" = "$OLD_MAIN" ]; then
				skip "the AI candidate ${ref#refs/heads/} is open for this base and main line."
			fi
		else
			rm -r "$tmp"
		fi
	done < <(git ls-remote "$remote" "refs/heads/$ai_prefix*" | cut -f2)
fi

# The kernel patch check runs in the tools container as root, as in
# upstream's check. The image's entrypoint would switch to its buildbot user,
# so it is replaced, as GitHub does for a job container. With a rootful docker
# the files the check writes are handed back to this user afterwards.
gate=$out/gate
mkdir -p "$gate"
status=0
if [ "$gate_image" = none ]; then
	"$scripts/check-kernel-patches.sh" . "$gate" "$BASE" || status=$?
else
	owner="$(id -u):$(id -g)"
	if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
		owner=0:0
	fi
	common=$(readlink -f "$(git rev-parse --git-common-dir)")
	mounts=(-v "$PWD:$PWD" -v "$out:$out" -v "$scripts:$scripts:ro")
	case $common in
	"$PWD"/*) ;;
	*) mounts+=(-v "$common:$common:ro") ;;
	esac
	if [ -n "${XRX500_DL_DIR:-}" ]; then
		mounts+=(-v "$XRX500_DL_DIR:$XRX500_DL_DIR")
	fi
	docker run --rm -u 0 --entrypoint bash "${mounts[@]}" -w "$PWD" -e XRX500_DL_DIR -e HOME=/tmp \
		"$gate_image" -c '
			"$1/check-kernel-patches.sh" "$2" "$3" "$4"
			rc=$?
			chown -R "$5" "$2" "$3"
			exit "$rc"' gate "$scripts" "$PWD" "$gate" "$BASE" "$owner" || status=$?
fi
if [ "$status" -ne 0 ]; then
	[ -f "$gate/failure.env" ] || fail transient kernel-gate "The kernel patch check failed without a failure.env."
	# The AI works on the main line as the check saw it.
	git update-ref refs/xrx500/next HEAD
	bundle refs/xrx500/next
	sed 's|^LOG=|LOG=gate/|' "$gate/failure.env" > "$out/failure.env"
	failed "$out/failure.env"
fi
"$scripts/check-kernel-patches.sh" --commit . "$gate"
if [ -s "$gate/dropped.tsv" ]; then
	{
		echo
		echo "The kernel patch check dropped these patches, because the kernel contains them:"
		echo
		# shellcheck disable=SC2016 # the backticks are Markdown
		cut -f1,2 "$gate/dropped.tsv" | sed 's/^\(.*\)\t\(.*\)$/- `\1` (Linux \2)/'
	} >> "$out/summary.md"
fi

if ! "$scripts/rebase-lines.sh" ci "$state"; then
	[ -f "$state/failure.env" ] || fail transient ci-rebase "rebase-lines.sh ci failed without a failure.env."
	git update-ref refs/xrx500/next "$(sed -n 's/^NEW_MAIN=//p' "$state/state.env" | tail -n1)"
	bundle refs/xrx500/next
	sed 's|^LOG=|LOG=state/|' "$state/failure.env" > "$out/failure.env"
	failed "$out/failure.env"
fi
# shellcheck source=/dev/null
. "$state/state.env"
sed -n '/^The CI branch/,$p' "$state/summary.md" | { echo; cat; } >> "$out/summary.md"
git update-ref refs/xrx500/next "$NEW_MAIN"
git update-ref refs/xrx500/ci-next "$NEW_CI"
bundle refs/xrx500/next refs/xrx500/ci-next

# The configuration check needs the feeds of the candidate and clang.
if [ "${XRX500_SKIP_CONFIG:-0}" != 1 ]; then
	cfg=$out/config
	mkdir -p "$cfg"
	cp .github/xrx500/feeds.conf feeds.conf
	if ! { ./scripts/feeds update -a && ./scripts/feeds install -a; } > "$cfg/feeds.log" 2>&1; then
		cat > "$out/failure.env" <<-EOF
		CLASS=transient
		STAGE=config-seed
		MESSAGE='The feeds of the candidate failed to update.'
		LOG=config/feeds.log
		EOF
		failed "$out/failure.env"
	fi
	if ! .github/xrx500/scripts/configure-target.sh . https://example.invalid/xrx500 > "$cfg/configure.log" 2>&1; then
		cat > "$out/failure.env" <<-EOF
		CLASS=config-seed
		STAGE=config-seed
		MESSAGE='A line of config.seed did not survive make defconfig.'
		LOG=config/configure.log
		EOF
		failed "$out/failure.env"
	fi
	rm feeds.conf
fi

python3 - "$out/candidate.json" <<EOF
import json, sys
json.dump({
    "format": 1,
    "prefix": "$prefix",
    "snapshot": "$SNAPSHOT",
    "snapshot_commit": "$SNAPSHOT_COMMIT",
    "base": "$BASE",
    "mode": "$MODE",
    "feeds": "$FEEDS",
    "main_line_old": "$OLD_MAIN",
    "ci_old": "$OLD_CI",
    "next": "$NEW_MAIN",
    "ci_next": "$NEW_CI",
    "next_old": "$next_old",
    "ci_next_old": "$ci_next_old",
}, open(sys.argv[1], "w"), indent=2)
EOF
result SKIP no
result NEW_MAIN "$NEW_MAIN"
result NEW_CI "$NEW_CI"
echo "Candidate: main line $NEW_MAIN, CI branch $NEW_CI."
