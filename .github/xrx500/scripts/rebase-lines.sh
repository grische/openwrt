#!/usr/bin/env bash
# Rebase the xRX500 main line and the CI commits for an update, and write the
# pin commit.
#
# Usage: rebase-lines.sh main <state-dir>
#        rebase-lines.sh ci <state-dir>
#
# Run it in a clean OpenWrt checkout that holds the refs below. Both steps
# move HEAD of that checkout.
#
# The tip of the CI branch is the pin commit. It holds feeds.conf and
# weights.tsv, and its trailers name the snapshot, the main-line commit the CI
# commits sit on, the CI branch it replaced and the kind of candidate. The CI
# commits are therefore Main-line..pin^.
#
# "main" checks the pin commit and chooses the base. The base is the snapshot
# if the main line is based on an older upstream commit. Otherwise the main
# line keeps its base, for example after the user rebased it onto a newer
# upstream. "main" rebases the main line onto the base if needed and leaves
# HEAD on the result. check-kernel-patches.sh may add commits on top of it.
#
# "ci" rebases the CI commits onto HEAD, pins the feeds and adds the new pin
# commit. With the snapshot as base, the feeds are the ones the snapshot
# used. With a newer base, they are the last commits before the base's date.
#
# <state-dir> receives
#   state.env    the SHAs and the choice of base, in shell syntax
#   summary.md   the same for the run summary
#   dropped.txt  the main-line commits the rebase dropped, because upstream
#                already has them
#   snapshot/    the snapshot's version.buildinfo and feeds.buildinfo
#   failure.env  on failure, the class of the failure and what failed. Its
#                LOG is relative to <state-dir>.
#   logs/        the logs that explain a failure
# A failure exits with 1 and leaves failure.env. Other errors exit with 2.
#
# Environment:
#   XRX500_UPSTREAM         upstream main, default upstream/main
#   XRX500_MAIN             the main line, default origin/intel-mips-xrx500
#   XRX500_CI               the CI branch, default origin/intel-mips-xrx500-ci
#   XRX500_SNAPSHOT_TARGET  the snapshot target, default lantiq/xrx200
#   XRX500_SNAPSHOT_URL     default https://downloads.openwrt.org/snapshots/targets
#   XRX500_SNAPSHOT_DIR     a directory with the snapshot's version.buildinfo
#                           and feeds.buildinfo, read instead of the server
#   XRX500_CI_COMMITS       <from>..<to>, the CI commits of a CI branch that
#                           has no pin commit yet. Only for the first pin.
#   XRX500_WEIGHTS          a weights.tsv for the pin commit. Without it the
#                           pin commit keeps the file of the previous pin.
#   XRX500_PIN_TRAILERS     more trailer lines for the pin commit
#   XRX500_GIT_NAME, XRX500_GIT_EMAIL
#                           the committer of the rebased commits and the
#                           author of the pin commit
# shellcheck disable=SC2153 # the upper-case variables come from state.env
set -euo pipefail

step=${1:-}
state=${2:-}
if [ -z "$state" ] || { [ "$step" != main ] && [ "$step" != ci ]; }; then
	echo "Usage: $0 main|ci <state-dir>" >&2
	exit 2
fi
mkdir -p "$state/logs"
state=$(readlink -f "$state")

upstream=${XRX500_UPSTREAM:-upstream/main}
main=${XRX500_MAIN:-origin/intel-mips-xrx500}
ci=${XRX500_CI:-origin/intel-mips-xrx500-ci}
target=${XRX500_SNAPSHOT_TARGET:-lantiq/xrx200}
snapshots=${XRX500_SNAPSHOT_URL:-https://downloads.openwrt.org/snapshots/targets}
export GIT_COMMITTER_NAME=${XRX500_GIT_NAME:-xRX500 update}
export GIT_COMMITTER_EMAIL=${XRX500_GIT_EMAIL:-xrx500-update@users.noreply.github.com}

# rebase.updateRefs would move other local branches that point into the
# rebased range, and rebase.autoSquash would squash the fixup! commits that
# wait for review. A user's rerere cache must not resolve conflicts either.
rebase() {
	git -c rerere.enabled=false -c rebase.updateRefs=false -c core.hooksPath=/dev/null \
		rebase --no-autosquash --no-update-refs --no-autostash "$@"
}

set_state() {
	printf '%s=%q\n' "$1" "$2" >> "$state/state.env"
}

# fail <class> <stage> <message>, plus KEY=value pairs for failure.env.
fail() {
	echo "::error::$3"
	{
		printf 'CLASS=%q\n' "$1"
		printf 'STAGE=%q\n' "$2"
		printf 'MESSAGE=%q\n' "$3"
		shift 3
		for kv in "$@"; do
			printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"
		done
	} > "$state/failure.env"
	exit 1
}

# A conflict leaves the rebase stopped. Keep what an analysis needs, then
# abort it.
rebase_conflict() {
	local stage=$1 commit files
	commit=$(git rev-parse -q --verify REBASE_HEAD || echo unknown)
	files=$(git diff --name-only --diff-filter=U | tr '\n' ' ')
	git status > "$state/logs/$stage-status.txt" 2>&1 || true
	git diff > "$state/logs/$stage-conflict.diff" 2>&1 || true
	if [ "$commit" != unknown ]; then
		git show --stat --format=fuller "$commit" > "$state/logs/$stage-commit.txt" 2>&1 || true
	fi
	git rebase --abort || true
	fail rebase-conflict "$stage" \
		"$(git log -1 --format='%h ("%s")' "$commit" 2>/dev/null || echo "A commit") does not apply in the $stage step." \
		"COMMIT=$commit" "FILES=${files% }" "LOG=logs/$stage-conflict.diff"
}

if ! git diff --quiet || ! git diff --cached --quiet; then
	echo "The checkout has local changes." >&2
	exit 2
fi

trailer() {
	git log -1 --format=%B "$1" | git interpret-trailers --parse |
		sed -n "s/^$2: *//p" | tail -n1
}

if [ "$step" = main ]; then
	: > "$state/state.env"
	rm -f "$state/failure.env"
	old_main=$(git rev-parse --verify "$main^{commit}")
	old_ci=$(git rev-parse --verify "$ci^{commit}")
	set_state OLD_MAIN "$old_main"
	set_state OLD_CI "$old_ci"

	if [ -n "${XRX500_CI_COMMITS:-}" ]; then
		ci_from=$(git rev-parse --verify "${XRX500_CI_COMMITS%%..*}^{commit}")
		ci_to=$(git rev-parse --verify "${XRX500_CI_COMMITS#*..}^{commit}")
	else
		pin_main=$(trailer "$old_ci" Main-line)
		candidate=$(trailer "$old_ci" Candidate)
		# The pin commit changes nothing but these two files. A commit
		# that only copied its trailers would change more.
		other=$(git diff --name-only "$old_ci^" "$old_ci" |
			grep -vxF -e .github/xrx500/feeds.conf -e .github/xrx500/weights.tsv || true)
		if [ -z "$pin_main" ] || [ "$candidate" != update ] || [ -n "$other" ] ||
		   ! git rev-parse -q --verify "$pin_main^{commit}" >/dev/null ||
		   ! git merge-base --is-ancestor "$pin_main" "$old_ci^"; then
			git log -1 --format=fuller "$old_ci" > "$state/logs/ci-tip.txt"
			fail no-pin pin "The tip of $ci is not a pin commit with a Main-line trailer that is its ancestor." \
				"COMMIT=$old_ci"
		fi
		ci_from=$(git rev-parse "$pin_main^{commit}")
		ci_to=$(git rev-parse "$old_ci^")
	fi
	set_state CI_FROM "$ci_from"
	set_state CI_TO "$ci_to"

	snap=$state/snapshot
	mkdir -p "$snap"
	if [ -n "${XRX500_SNAPSHOT_DIR:-}" ]; then
		cp "$XRX500_SNAPSHOT_DIR/version.buildinfo" "$XRX500_SNAPSHOT_DIR/feeds.buildinfo" "$snap/"
	else
		for f in version.buildinfo feeds.buildinfo; do
			curl -sSf --retry 3 -o "$snap/$f" "$snapshots/$target/$f" ||
				fail transient snapshot "Cannot download $snapshots/$target/$f."
		done
	fi
	revision=$(head -n1 "$snap/version.buildinfo")
	case $revision in
	r[0-9]*-[0-9a-f]*) ;;
	*) fail transient snapshot "The snapshot's version.buildinfo holds '$revision', not a revision." ;;
	esac
	snap_commit=$(git rev-parse -q --verify "${revision##*-}^{commit}" || true)
	if [ -z "$snap_commit" ] || ! git merge-base --is-ancestor "$snap_commit" "$upstream"; then
		fail transient snapshot "The snapshot commit ${revision##*-} is not on $upstream."
	fi
	set_state SNAPSHOT "$revision"
	set_state SNAPSHOT_COMMIT "$snap_commit"
	set_state SNAPSHOT_TARGET "$target"

	old_base=$(git merge-base "$old_main" "$upstream")
	set_state OLD_BASE "$old_base"
	if [ "$old_base" = "$snap_commit" ]; then
		mode=keep feeds=snapshot base=$old_base
	elif git merge-base --is-ancestor "$old_base" "$snap_commit"; then
		mode=rebase feeds=snapshot base=$snap_commit
	else
		mode=keep feeds=date base=$old_base
	fi
	set_state MODE "$mode"
	set_state FEEDS "$feeds"
	set_state BASE "$base"

	git checkout -q --detach "$old_main"
	: > "$state/dropped.txt"
	if [ "$mode" = rebase ]; then
		if ! rebase --onto "$base" "$old_base" > "$state/logs/main-rebase.txt" 2>&1; then
			rebase_conflict main
		fi
		# range-diff marks a commit that has no counterpart after the
		# rebase with "<" and "-:". Those are the ones upstream has.
		# range-diff refuses an empty range, so an empty result means that
		# the rebase dropped every commit.
		if [ "$(git rev-parse HEAD)" = "$base" ]; then
			git log --reverse --format='%h %s' "$old_base..$old_main" > "$state/dropped.txt"
		elif [ "$old_main" != "$old_base" ]; then
			git range-diff --no-color "$old_base..$old_main" "$base..HEAD" |
				sed -n 's/^ *[0-9]*: *\([0-9a-f]*\) < *-: *-* *\(.*\)$/\1 \2/p' > "$state/dropped.txt"
		fi
	fi
	new_main=$(git rev-parse HEAD)
	set_state NEW_MAIN "$new_main"

	{
		echo "| | |"
		echo "| --- | --- |"
		echo "| Snapshot | \`$revision\` ($target) |"
		echo "| Old base | \`$(git log -1 --format='%h %cs' "$old_base")\` |"
		echo "| Base | \`$(git log -1 --format='%h %cs' "$base")\` |"
		case $mode/$feeds in
		rebase/*) echo "| Choice | The main line moves onto the snapshot. The feeds are the snapshot's. |" ;;
		keep/snapshot) echo "| Choice | The main line is already based on the snapshot. The feeds are the snapshot's. |" ;;
		keep/date) echo "| Choice | The main line is based on a newer upstream commit than the snapshot and keeps it. The feeds are pinned to the base's date. |" ;;
		esac
		echo "| Main line | \`$(git rev-parse --short "$old_main")\` to \`$(git rev-parse --short "$new_main")\` |"
		echo
		if [ -s "$state/dropped.txt" ]; then
			echo "The rebase dropped these commits, because upstream already has them:"
			echo
			# shellcheck disable=SC2016 # the backticks are Markdown
			sed 's/^\([0-9a-f]*\) \(.*\)$/- `\1` \2/' "$state/dropped.txt"
		else
			echo "The rebase dropped no commit."
		fi
	} > "$state/summary.md"
	exit 0
fi

# The ci step. state.env sets the upper-case variables.
# shellcheck source=/dev/null
. "$state/state.env"
new_main=$(git rev-parse HEAD)
if ! git merge-base --is-ancestor "$NEW_MAIN" "$new_main"; then
	echo "HEAD is not based on the main line of the main step, $NEW_MAIN." >&2
	exit 2
fi
set_state NEW_MAIN "$new_main"

git checkout -q --detach "$CI_TO"
if [ "$CI_FROM" != "$new_main" ]; then
	if ! rebase --onto "$new_main" "$CI_FROM" > "$state/logs/ci-rebase.txt" 2>&1; then
		rebase_conflict ci
	fi
fi

update_feeds=.github/xrx500/scripts/update-feeds.sh
if [ "$FEEDS" = snapshot ]; then
	"$update_feeds" --snapshot "$state/snapshot" > "$state/logs/update-feeds.txt" 2>&1 ||
		fail transient pin "update-feeds.sh could not pin the feeds to the snapshot."
else
	"$update_feeds" "$BASE" > "$state/logs/update-feeds.txt" 2>&1 ||
		fail transient pin "update-feeds.sh could not pin the feeds to the date of the base."
fi

weights=.github/xrx500/weights.tsv
if [ -n "${XRX500_WEIGHTS:-}" ]; then
	cp "$XRX500_WEIGHTS" "$weights"
elif [ -z "${XRX500_CI_COMMITS:-}" ] && git cat-file -e "$OLD_CI:$weights" 2>/dev/null; then
	git show "$OLD_CI:$weights" > "$weights"
fi
git add .github/xrx500/feeds.conf
[ ! -e "$weights" ] || git add "$weights"

base_desc=$(git log -1 --format='%h ("%s", %cs)' "$BASE")
case $MODE/$FEEDS in
rebase/*)
	subject="ci: pin the xRX500 build to OpenWrt snapshot $SNAPSHOT"
	body="The main line is rebased onto upstream commit $base_desc. The snapshot $SNAPSHOT of $SNAPSHOT_TARGET was built from that commit. The feeds are pinned to the commits that the snapshot used."
	;;
keep/snapshot)
	subject="ci: pin the xRX500 build to OpenWrt snapshot $SNAPSHOT"
	body="The main line is based on upstream commit $base_desc. The snapshot $SNAPSHOT of $SNAPSHOT_TARGET was built from that commit. The feeds are pinned to the commits that the snapshot used."
	;;
keep/date)
	subject="ci: pin the xRX500 feeds to the date of upstream $(git rev-parse --short "$BASE")"
	body="The main line is based on upstream commit $base_desc. The latest snapshot of $SNAPSHOT_TARGET is $SNAPSHOT. It is not based on a newer commit, so the main line keeps its base. The feeds are pinned to their last commits before the date of the base."
	;;
esac

msg=$(mktemp)
{
	echo "$subject"
	echo
	fmt -w 72 <<< "$body"
	echo
	fmt -w 72 <<< "rebase-lines.sh writes this commit in every update and replaces the pin commit of the previous one."
	echo
	echo "Snapshot: $SNAPSHOT"
	echo "Main-line: $new_main"
	echo "Prev-ci: $OLD_CI"
	echo "Candidate: update"
	if [ -n "${XRX500_PIN_TRAILERS:-}" ]; then
		printf '%s\n' "$XRX500_PIN_TRAILERS"
	fi
} > "$msg"
GIT_AUTHOR_NAME=$GIT_COMMITTER_NAME GIT_AUTHOR_EMAIL=$GIT_COMMITTER_EMAIL \
	git -c core.hooksPath=/dev/null commit -q --allow-empty --cleanup=verbatim -F "$msg"
rm "$msg"
new_ci=$(git rev-parse HEAD)
set_state NEW_CI "$new_ci"

{
	echo
	echo "The CI branch \`$(git rev-parse --short "$new_ci")\` replaces \`$(git rev-parse --short "$OLD_CI")\`. Its feeds:"
	echo
	echo '```'
	cat .github/xrx500/feeds.conf
	echo '```'
} >> "$state/summary.md"
