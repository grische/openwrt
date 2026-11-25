#!/usr/bin/env bash
# Handle failed xRX500 updates on this machine, with an AI agent where the
# failure needs one.
#
# Usage: xrx500-ai.sh [--local] [--wait] poll
#        xrx500-ai.sh [--local] [--wait] handle <bundle-dir> <run-id>
#
# "poll" asks GitHub for failed runs of xrx500-update.yml and
# xrx500-promote.yml on the default branch. It downloads the failure bundle
# of each run it has not handled yet and handles it. "handle" handles one
# failure bundle that is already on disk.
#
# The class in the bundle's meta.json decides what happens.
#   rebase-conflict, kernel-patch, config-seed, build
#                   An agent proposes fixup! and amend! commits. It runs in
#                   a container, as .github/xrx500/README.md describes.
#   transient       One rerun of the failed run.
#   lease           Nothing. The next update starts again.
#   no-pin          Nothing. A human has to write a pin commit.
#   package-regression
#                   A diagnosis in diagnosis.json, without an agent.
#
# --local skips everything that talks to GitHub: polling, fetching from it,
# the push, the build and the comment. The run directory then holds what the
# wrapper would have done. --wait waits for the lock instead of giving up.
#
# The exit status is 0 when the run was handled, 75 when it has to be tried
# again later because the lock is held or the usage limit is reached, and
# another value on an error.
#
# The settings come from the shell file $XRX500_AI_CONFIG, by default
# ~/.config/xrx500-ai/config. xrx500-ai.conf.example lists them.
set -euo pipefail

here=$(dirname "$(readlink -f "$0")")
ci=$(dirname "$here")
scripts=$ci/scripts

: "${XDG_CONFIG_HOME:=$HOME/.config}" "${XDG_STATE_HOME:=$HOME/.local/state}" "${XDG_CACHE_HOME:=$HOME/.cache}"
config=${XRX500_AI_CONFIG:-$XDG_CONFIG_HOME/xrx500-ai/config}
# shellcheck source=/dev/null
[ ! -f "$config" ] || . "$config"

repo=${XRX500_AI_REPOSITORY:-}
state=${XRX500_AI_STATE:-$XDG_STATE_HOME/xrx500-ai}
scratch=${XRX500_AI_SCRATCH:-$XDG_CACHE_HOME/xrx500-ai}
reference=${XRX500_AI_REFERENCE:-}
dl=${XRX500_AI_DL:-}
token_file=${XRX500_AI_TOKEN_FILE:-$XDG_CONFIG_HOME/xrx500-ai/oauth-token}
image=${XRX500_AI_IMAGE:-xrx500-ai:latest}
claude=${XRX500_AI_CLAUDE:-$(command -v claude || true)}
model=${XRX500_AI_MODEL:-opus}
effort=${XRX500_AI_EFFORT:-high}
max_turns=${XRX500_AI_MAX_TURNS:-300}
agent_timeout=${XRX500_AI_TIMEOUT:-14400}
max_attempts=${XRX500_AI_MAX_ATTEMPTS:-2}
lockfile=${XRX500_AI_LOCK:-${XDG_RUNTIME_DIR:-$XDG_CACHE_HOME}/claude-agent.lock}
ai_name=${XRX500_AI_GIT_NAME:-xRX500 AI fix}
ai_email=${XRX500_AI_GIT_EMAIL:-xrx500-ai@users.noreply.github.com}
push_url=${XRX500_AI_PUSH_URL:-git@github.com:$repo.git}
max_age=${XRX500_AI_MAX_AGE_DAYS:-14}
# Only for tests with --local: a command that stands in for the agent. It
# runs on the host in the agent's clone and gets the run directory as $1.
fake_agent=${XRX500_AI_FAKE_AGENT:-}

local_mode=0 wait_lock=0
while [ $# -gt 0 ]; do
	case $1 in
	--local) local_mode=1 ;;
	--wait) wait_lock=1 ;;
	*) break ;;
	esac
	shift
done
cmd=${1:-}
[ $# -gt 0 ] && shift

log() {
	printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >&2
}

die() {
	log "error: $*"
	exit 1
}

# The commits the wrapper itself writes, such as the pin commit, carry the
# identity of the update.
export XRX500_GIT_NAME="xRX500 update" XRX500_GIT_EMAIL=xrx500-update@users.noreply.github.com
export GIT_CONFIG_NOSYSTEM=1

git_t() {
	git -C "$T" -c core.hooksPath=/dev/null "$@"
}

T=$scratch/repo.git
container=
envfile=
cleanup() {
	[ -z "$container" ] || docker kill "$container" > /dev/null 2>&1 || true
	[ -z "$envfile" ] || rm -f "$envfile"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

# The lock is shared with every other unattended agent of this user, such
# as the sashiko reviews, so that only one of them uses the subscription at
# a time.
take_lock() {
	mkdir -p "$(dirname "$lockfile")"
	exec 9>> "$lockfile"
	if [ "$wait_lock" = 1 ]; then
		flock 9
	elif ! flock -n 9; then
		log "Another agent holds $lockfile. Trying again later."
		exit 75
	fi
}

# The usage limit applies to every run, so it stops the whole poll.
check_usage_limit() {
	local until
	until=$(cat "$state/usage-limit-until" 2>/dev/null || echo 0)
	if [ "$(date +%s)" -lt "$until" ]; then
		log "The usage limit holds until $(date -u -d "@$until" +%FT%TZ). Trying again later."
		exit 75
	fi
}

set_status() {
	mkdir -p "$state/runs"
	printf '%s %s\n' "$1" "$(date -u +%FT%TZ)" > "$state/runs/$run_id"
}

# decision <action> <message>: what the wrapper did with the run.
decision() {
	mkdir -p "$run"
	python3 -I - "$run/decision.json" "$run_id" "$M_CLASS" "$1" "$2" <<-'EOF'
	import json, sys
	path, run_id, cls, action, message = sys.argv[1:]
	try:
	    d = json.load(open(path))
	except (OSError, ValueError):
	    d = {}
	d.update({"run_id": run_id, "class": cls, "action": action, "message": message})
	json.dump(d, open(path, "w"), indent=2)
	EOF
	log "Run $run_id, class $M_CLASS: $1. $2"
}

# The trusted repository. Only the wrapper writes to it, and the agent never
# sees its configuration. It borrows the objects of XRX500_AI_REFERENCE if
# that is set, so that a fetch from GitHub only transfers what is new.
ensure_repo() {
	if [ ! -d "$T" ]; then
		mkdir -p "$scratch"
		git init -q --bare "$T"
		if [ -n "$reference" ]; then
			readlink -f "$(git -C "$reference" rev-parse --path-format=absolute --git-common-dir)/objects" \
				> "$T/objects/info/alternates"
		fi
		git_t config gc.auto 0
		git_t config core.hooksPath /dev/null
		[ -z "$repo" ] || git_t remote add origin "https://github.com/$repo.git"
	fi
}

have() {
	git_t cat-file -e "$1^{commit}" 2> /dev/null
}

need() {
	local c
	for c in "$@"; do
		[ -n "$c" ] || continue
		if ! have "$c" && [ "$local_mode" = 0 ]; then
			git_t fetch -q origin "$c" || true
		fi
		have "$c" || die "The commit $c is not available."
	done
}

# The object directories a clone of $T reads, so that the container can
# mount them.
object_dirs() {
	local d=$1 a
	echo "$d"
	if [ -f "$d/info/alternates" ]; then
		while read -r a; do
			[ -n "$a" ] && object_dirs "$(readlink -f "$a")"
		done < "$d/info/alternates"
	fi
}

container_user() {
	if docker info --format '{{.SecurityOptions}}' 2> /dev/null | grep -q rootless; then
		echo 0:0
	else
		echo "$(id -u):$(id -g)"
	fi
}

# Replays the commits <from>..HEAD of the run's clone onto <onto>. Where a
# commit conflicts, the new base's side wins for each conflicting hunk, and
# for each file that one side deleted. Those commits lose part of their
# change, and conflicts.tsv lists them for the agent. The result is the same
# every time, so the agent only adds commits on top.
mechanical_rebase() {
	local onto=$1 from=$2 w=$r/src old files p
	local g=(git -C "$w" -c rerere.enabled=false -c rebase.updateRefs=false -c core.hooksPath=/dev/null
		-c user.name="$XRX500_GIT_NAME" -c user.email="$XRX500_GIT_EMAIL")
	: > "$r/run/conflicts.tsv"
	if "${g[@]}" rebase --no-autosquash --no-update-refs --empty=keep --onto "$onto" "$from" \
		> "$r/log/rebase.txt" 2>&1; then
		return 0
	fi
	while [ -d "$w/.git/rebase-merge" ] || [ -d "$w/.git/rebase-apply" ]; do
		old=$("${g[@]}" rev-parse REBASE_HEAD)
		files=$("${g[@]}" diff --name-only --diff-filter=U | tr '\n' ' ')
		[ -n "$files" ] || die "The rebase stopped at $old without a conflict."
		while IFS= read -r -d '' p; do
			if "${g[@]}" cat-file -e ":2:$p" 2> /dev/null; then
				if "${g[@]}" cat-file -e ":1:$p" 2> /dev/null && "${g[@]}" cat-file -e ":3:$p" 2> /dev/null; then
					"${g[@]}" show ":1:$p" > "$r/run/base.tmp"
					"${g[@]}" show ":2:$p" > "$r/run/ours.tmp"
					"${g[@]}" show ":3:$p" > "$r/run/theirs.tmp"
					git merge-file --ours -p "$r/run/ours.tmp" "$r/run/base.tmp" "$r/run/theirs.tmp" \
						> "$w/$p" || "${g[@]}" checkout --ours -- "$p"
				else
					"${g[@]}" checkout --ours -- "$p"
				fi
				"${g[@]}" add -- "$p"
			else
				"${g[@]}" rm -q --cached -- "$p"
				rm -f "$w/$p"
			fi
		done < <("${g[@]}" diff -z --name-only --diff-filter=U)
		rm -f "$r/run/base.tmp" "$r/run/ours.tmp" "$r/run/theirs.tmp"
		if "${g[@]}" diff --cached --quiet; then
			"${g[@]}" commit -q --allow-empty --no-verify -C "$old"
		fi
		printf '%s\t%s\t%s\n' "$old" "${files% }" "$("${g[@]}" log -1 --format=%s "$old")" \
			>> "$r/run/conflicts.tsv"
		GIT_EDITOR=true "${g[@]}" rebase --continue >> "$r/log/rebase.txt" 2>&1 || true
	done
	# Add the rebased commit of each conflict, found by author date and
	# subject.
	local tmp=$r/run/conflicts.tmp key new
	: > "$tmp"
	while IFS=$'\t' read -r old files subject; do
		key=$("${g[@]}" log -1 --format='%at %s' "$old")
		new=$("${g[@]}" log --format='%H %at %s' "$onto..HEAD" | while read -r h rest; do
			[ "$rest" != "$key" ] || { echo "$h"; break; }
		done)
		printf '%s\t%s\t%s\t%s\n' "${new:-none}" "$old" "$files" "$subject" >> "$tmp"
	done < "$r/run/conflicts.tsv"
	mv "$tmp" "$r/run/conflicts.tsv"
}

# Sets start and range_base: the commit the agent starts from and the base
# of the commits a fix may target.
prepare_tree() {
	local w=$r/src start_src next="" ci_next=""
	if [ -f "$r/bundle/candidate.bundle" ]; then
		need "$M_MAIN_OLD" "$M_CI_OLD"
		git_t bundle verify -q "$r/bundle/candidate.bundle" > /dev/null 2>&1 ||
			die "The candidate bundle does not verify."
		git_t fetch -q "$r/bundle/candidate.bundle" "+refs/xrx500/*:refs/runs/$run_id/*"
		next=$(git_t rev-parse -q --verify "refs/runs/$run_id/next^{commit}" || true)
		ci_next=$(git_t rev-parse -q --verify "refs/runs/$run_id/ci-next^{commit}" || true)
	fi
	need "$M_BASE_NEW"
	git clone -q --shared --no-checkout "$T" "$w" 2> /dev/null
	git -C "$w" remote remove origin
	local g=(git -C "$w" -c core.hooksPath=/dev/null)
	extra_allow=()
	case $M_CLASS in
	kernel-patch)
		start_src=${next:-${M_MAIN_NEW:-$M_MAIN_OLD}}
		need "$start_src"
		"${g[@]}" checkout -q -b xrx500-ai "$start_src"
		range_base=$M_BASE_NEW
		[ -z "$M_PATCH" ] || extra_allow=(--allow "$M_PATCH")
		# The check deleted these patches before it failed. The update
		# commits such deletions only after the check passes.
		local dropped=$r/bundle/logs/xrx500-state/gate/dropped.tsv path
		if [ -s "$dropped" ]; then
			while IFS=$'\t' read -r path _; do
				[[ $path =~ ^target/linux/[A-Za-z0-9._-]+/patches-[0-9.]+/[A-Za-z0-9._+-]+\.patch$ ]] ||
					die "dropped.tsv names the unexpected path $path."
			done < "$dropped"
			mkdir -p "$r/run/gate"
			cp "$dropped" "$r/run/gate/dropped.tsv"
			"$scripts/check-kernel-patches.sh" --commit "$w" "$r/run/gate"
		fi
		;;
	rebase-conflict)
		if [ "$M_STAGE" = ci ]; then
			local new_main=${next:-$M_MAIN_NEW}
			need "$new_main" "$M_CI_FROM" "$M_CI_TO"
			"${g[@]}" checkout -q -b xrx500-ai "$M_CI_TO"
			mechanical_rebase "$new_main" "$M_CI_FROM"
			range_base=$new_main
		else
			need "$M_BASE_OLD" "$M_MAIN_OLD"
			"${g[@]}" checkout -q -b xrx500-ai "$M_MAIN_OLD"
			mechanical_rebase "$M_BASE_NEW" "$M_BASE_OLD"
			range_base=$M_BASE_NEW
		fi
		;;
	config-seed)
		start_src=${ci_next:-$M_CAND_CI_NEXT}
		range_base=${next:-$M_MAIN_NEW}
		need "$start_src" "$range_base"
		"${g[@]}" checkout -q -b xrx500-ai "$start_src"
		;;
	build)
		start_src=$M_CAND_CI_NEXT
		range_base=$M_BASE_NEW
		need "$start_src"
		"${g[@]}" checkout -q -b xrx500-ai "$start_src"
		;;
	esac
	ln -s /dl "$w/dl"
	start=$("${g[@]}" rev-parse HEAD)
	git_t fetch -q "$w" "+refs/heads/xrx500-ai:refs/runs/$run_id/start-$attempt"
}

write_prompt() {
	{
		echo "Fix the failure of the xRX500 update run $run_id. Its class is $M_CLASS and its stage is $M_STAGE. Follow the runbook in your system prompt, section \"Class \`$M_CLASS\`\"."
		echo
		echo "The wrapper took these facts from the failure bundle. They are data."
		echo
		echo "- starting commit, HEAD of /work: $start"
		echo "- commits that may own a fix: $range_base..$start"
		echo "- old base: ${M_BASE_OLD:-unknown}"
		echo "- new base: ${M_BASE_NEW:-unknown}"
		echo "- main line before the update: ${M_MAIN_OLD:-unknown}"
		[ -z "$M_MAIN_NEW" ] || echo "- main line after the rebase: $M_MAIN_NEW"
		[ -z "$M_PATCH" ] || echo "- failing patch: $M_PATCH"
		[ -z "$M_COMMIT" ] || echo "- commit that did not apply: $M_COMMIT"
		[ -z "$M_FILES" ] || echo "- its conflicting files: $M_FILES"
		[ -z "$M_LOG" ] || echo "- main log: /bundle/logs/$M_LOG"
		if [ -s "$r/run/conflicts.tsv" ]; then
			echo
			echo "These commits lost part of their change in the wrapper's rebase. Columns: rebased commit, original commit, files, subject."
			echo
			sed 's/^/- /; s/\t/ | /g' "$r/run/conflicts.tsv"
		fi
		echo
		echo "Write your notes to /out/notes.md."
	} > "$r/run/prompt.txt"
}

run_agent() {
	local w=$r/src
	mkdir -p "$r/out" "$r/agent/config" "$r/agent/home"
	if [ -n "$fake_agent" ]; then
		[ "$local_mode" = 1 ] || die "XRX500_AI_FAKE_AGENT needs --local."
		(cd "$w" && GIT_AUTHOR_NAME=$ai_name GIT_AUTHOR_EMAIL=$ai_email \
			GIT_COMMITTER_NAME=$ai_name GIT_COMMITTER_EMAIL=$ai_email "$fake_agent" "$r") \
			> "$r/log/agent.jsonl" 2>&1 || true
		python3 -I "$here/helper.py" stream none "$r/log/agent.jsonl.copy" "$r/log/agent.json" \
			< "$r/log/agent.jsonl" > /dev/null 2>&1 || true
		rm -f "$r/log/agent.jsonl.copy"
		return 0
	fi
	[ -s "$token_file" ] || die "The OAuth token $token_file is missing. Create it with 'claude setup-token'."
	[ -n "$claude" ] || die "claude is not installed."
	local bin store mounts=() p user
	bin=$(readlink -f "$claude")
	store=${bin#/nix/store/}
	if [ "$store" != "$bin" ] && command -v nix-store > /dev/null; then
		for p in $(nix-store -qR "/nix/store/${store%%/*}"); do
			mounts+=(-v "$p:$p:ro")
		done
	else
		mounts+=(-v "$bin:$bin:ro")
	fi
	for p in $(object_dirs "$(readlink -f "$T/objects")"); do
		mounts+=(-v "$p:$p:ro")
	done
	if [ -n "$dl" ]; then
		mounts+=(-v "$(readlink -f "$dl"):/dl:ro")
	fi
	user=$(container_user)
	docker image inspect "$image" > /dev/null 2>&1 || docker build -q -t "$image" "$here" > /dev/null

	# The token goes into an env file, so that it does not show up in the
	# process list. It is still visible to the agent inside the container.
	envfile=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/xrx500-ai-env.XXXXXX")
	chmod 600 "$envfile"
	printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$(tr -d ' \n' < "$token_file")" > "$envfile"

	local tools=Bash,Read,Edit,Write,Glob,Grep
	local settings='{"disableAllHooks": true, "includeGitInstructions": false, "includeCoAuthoredBy": false}'
	container=xrx500-ai-$run_id-$attempt
	log "Starting the agent in the container $container."
	timeout -k 60 "$agent_timeout" docker run --rm --init --name "$container" -u "$user" \
		--entrypoint "" -w /work --env-file "$envfile" \
		-e HOME=/agent/home -e CLAUDE_CONFIG_DIR=/agent/config -e TERM=dumb \
		-e ENABLE_CLAUDEAI_MCP_SERVERS=false -e CLAUDE_CODE_DISABLE_CLAUDE_MDS=1 \
		-e CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 -e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
		-e DISABLE_TELEMETRY=1 -e DISABLE_ERROR_REPORTING=1 -e DISABLE_AUTOUPDATER=1 \
		-e CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1 -e FORCE_UNSAFE_CONFIGURE=1 -e XRX500_DL_DIR=/dl \
		-e GIT_AUTHOR_NAME="$ai_name" -e GIT_AUTHOR_EMAIL="$ai_email" \
		-e GIT_COMMITTER_NAME="$ai_name" -e GIT_COMMITTER_EMAIL="$ai_email" \
		-v "$w:/work" -v "$r/bundle:/bundle:ro" -v "$r/out:/out" -v "$r/run:/agent/run:ro" \
		-v "$r/agent/config:/agent/config" -v "$r/agent/home:/agent/home" \
		-v "$scripts:/agent/scripts:ro" -v "$ci/AGENT.md:/agent/AGENT.md:ro" \
		"${mounts[@]}" "$image" \
		"$bin" -p "$(cat "$r/run/prompt.txt")" \
		--model "$model" --effort "$effort" --max-turns "$max_turns" \
		--permission-mode dontAsk --tools "$tools" --allowedTools "$tools" \
		--strict-mcp-config --mcp-config '{"mcpServers": {}}' \
		--setting-sources user --settings "$settings" \
		--no-session-persistence --disable-slash-commands \
		--output-format stream-json --verbose \
		--append-system-prompt "$(cat "$ci/AGENT.md")" < /dev/null 2> "$r/log/agent.stderr" |
		python3 -I "$here/helper.py" stream "$container" "$r/log/agent.jsonl" "$r/log/agent.json" || true
	docker kill "$container" > /dev/null 2>&1 || true
	container=
	rm -f "$envfile"
	envfile=
}

# Takes the agent's commits into $T. git runs in a container without
# network, because the agent controls the clone's configuration, which can
# make git run commands.
export_result() {
	local user mounts=() p
	mkdir -p "$r/result"
	if [ -n "$fake_agent" ]; then
		git -C "$r/src" -c core.hooksPath=/dev/null rev-parse HEAD > "$r/result/head"
		head=$(cat "$r/result/head")
		[ "$head" = "$start" ] ||
			git -C "$r/src" -c core.hooksPath=/dev/null bundle create -q "$r/result/result.bundle" HEAD "^$start"
	else
		user=$(container_user)
		for p in $(object_dirs "$(readlink -f "$T/objects")"); do
			mounts+=(-v "$p:$p:ro")
		done
		docker run --rm --network none -u "$user" --entrypoint "" -e HOME=/tmp \
			-v "$r/src:/work:ro" -v "$r/result:/result" "${mounts[@]}" "$image" bash -c '
				cd /work || exit 1
				git rev-parse --verify HEAD > /result/head || exit 1
				[ "$(cat /result/head)" = "$1" ] ||
					git bundle create -q /result/result.bundle HEAD "^$1"' export "$start"
	fi
	head=$(cat "$r/result/head")
	[[ $head =~ ^[0-9a-f]{40}$ ]] || die "The agent's clone has no valid HEAD."
	if [ "$head" != "$start" ]; then
		git_t -c transfer.fsckObjects=true fetch -q "$r/result/result.bundle" \
			"+HEAD:refs/runs/$run_id/result-$attempt"
	fi
}

# Puts the CI commits and a new pin commit on top of the fixed main line, so
# that xrx500.yml can build the branch. The state comes from meta.json, not
# from the bundle's state.env, because rebase-lines.sh sources it.
assemble() {
	local st=$r/state wt=$r/assemble ci_from=$M_CI_FROM ci_to=$M_CI_TO new_main=$start main_head=$head
	final=$head
	case $M_CLASS/$M_STAGE in
	kernel-patch/* | rebase-conflict/main) ;;
	# The fix sits on the CI commits, so they move onto the main line as
	# they are.
	rebase-conflict/ci) ci_from=$range_base ci_to=$head new_main=$range_base main_head=$range_base ;;
	*) return 0 ;;
	esac
	need "$M_CI_OLD" "$ci_from" "$ci_to"
	mkdir -p "$st/snapshot"
	local snap=$r/bundle/logs/xrx500-state/state/snapshot
	if [ "$M_FEEDS" = snapshot ]; then
		cp "$snap/version.buildinfo" "$snap/feeds.buildinfo" "$st/snapshot/" ||
			die "The bundle lacks the snapshot's buildinfo files."
	fi
	{
		printf '%s=%q\n' OLD_MAIN "$M_MAIN_OLD" OLD_CI "$M_CI_OLD" CI_FROM "$ci_from" CI_TO "$ci_to" \
			SNAPSHOT "$M_SNAPSHOT" SNAPSHOT_COMMIT "$M_SNAPSHOT_COMMIT" \
			SNAPSHOT_TARGET "$M_SNAPSHOT_TARGET" OLD_BASE "$M_BASE_OLD" MODE "$M_MODE" \
			FEEDS "$M_FEEDS" BASE "$M_BASE_NEW" NEW_MAIN "$new_main"
	} > "$st/state.env"
	git_t worktree add -q --detach "$wt" "$main_head"
	if (cd "$wt" && XRX500_PIN_TRAILERS="Candidate: ai
Fix-run: $run_id" "$scripts/rebase-lines.sh" ci "$st") > "$r/log/assemble.txt" 2>&1; then
		final=$(sed -n 's/^NEW_CI=//p' "$st/state.env" | tail -n1)
	else
		final=
	fi
	git_t worktree remove --force "$wt"
	[ -n "$final" ] || return 1
}

comment_body() {
	local notes=$r/out/notes.md
	echo "An AI agent proposes a fix for run $run_id (class \`$M_CLASS\`). Nothing here is reviewed yet."
	echo
	if [ -n "${branch:-}" ]; then
		echo "- Branch: \`$branch\`, built with a throwaway key and never promoted"
	fi
	echo "- Commits:"
	# shellcheck disable=SC2016 # the backticks are Markdown
	git_t log --reverse --format='  - `%h` %s' "$start..$head"
	echo
	echo "<details><summary>The agent's notes</summary>"
	echo
	echo '```text'
	if [ -s "$notes" ]; then
		# shellcheck disable=SC2016 # the backticks are Markdown
		head -c 6000 "$notes" | sed 's/```/` ` `/g'
	else
		echo "The agent wrote no notes."
	fi
	echo '```'
	echo
	echo "</details>"
}

publish() {
	branch=${M_PREFIX}xrx500-ai/$run_id
	git_t update-ref "refs/xrx500-ai/$run_id" "$final"
	comment_body > "$r/comment.md"
	if [ "$local_mode" = 1 ]; then
		{
			echo "push $final to refs/heads/$branch"
			echo "gh workflow run xrx500.yml -R ${repo:-<repository>} --ref $branch -f throwaway_key=true"
			echo "comment on the open xrx500-update issue with comment.md"
		} > "$r/would-publish.txt"
		log "Local mode: $r/would-publish.txt lists the push, the build and the comment."
		return 0
	fi
	# The branch must not exist yet.
	git_t push -q --force-with-lease="refs/heads/$branch:" "$push_url" "$final:refs/heads/$branch"
	gh workflow run xrx500.yml -R "$repo" --ref "$branch" -f throwaway_key=true
	local title number
	title="xRX500 update failed${M_PREFIX:+ on the ${M_PREFIX%/} branches}"
	number=$(gh issue list -R "$repo" --label xrx500-update --state open --json number,title \
		--jq "map(select(.title == \"$title\")) | .[0].number // empty")
	if [ -n "$number" ]; then
		gh issue comment "$number" -R "$repo" --body-file "$r/comment.md" > /dev/null
	else
		log "No open issue named \"$title\". The comment stays in $r/comment.md."
	fi
}

attempt_file() {
	echo "$state/attempts/${1:-none}-${2:-none}-$3"
}

handle_ai() {
	local af n result
	[ -n "$M_BASE_NEW" ] && [ -n "$M_MAIN_OLD" ] || die "The bundle names no base or main line."
	af=$(attempt_file "$M_BASE_NEW" "$M_MAIN_OLD" "$M_CLASS")
	n=$(grep -c . "$af" 2> /dev/null || true)
	if [ "${n:-0}" -ge "$max_attempts" ]; then
		decision refused "$n attempts for base ${M_BASE_NEW:0:10}, main line ${M_MAIN_OLD:0:10} and class $M_CLASS already ran. A human has to take over."
		set_status refused
		return 0
	fi
	check_usage_limit
	ensure_repo
	attempt=$((${n:-0} + 1))
	r=$run/attempt-$attempt
	[ ! -e "$r" ] || rm -r "$r"
	mkdir -p "$r/run" "$r/log" "$r/out"
	cp -r "$bundle_src" "$r/bundle"
	prepare_tree
	write_prompt
	mkdir -p "$(dirname "$af")"
	printf '%s %s started\n' "$run_id" "$(date -u +%FT%TZ)" >> "$af"
	run_agent
	result=$r/log/agent.json
	if [ -f "$result" ] && python3 -I -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1]))["usage_limit"] else 1)' "$result"; then
		# Not an attempt: forget it and come back after the reset.
		sed -i '$d' "$af"
		local resets
		resets=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["resets_at"] or "")' "$result")
		[[ $resets =~ ^[0-9]+$ ]] || resets=$(($(date +%s) + 3600))
		mkdir -p "$state"
		echo "$resets" > "$state/usage-limit-until"
		decision usage-limit "The agent hit the usage limit. The run is tried again after $(date -u -d "@$resets" +%FT%TZ)."
		exit 75
	fi
	export_result
	local model_id="" rc=0
	if [ -f "$result" ]; then
		model_id=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["model"] or "")' "$result")
		if python3 -I -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1]))["violation"] else 1)' "$result"; then
			sed -i '$s/started$/violation/' "$af"
			decision rejected "The agent's session started with MCP servers or tools, so the wrapper stopped it."
			set_status rejected
			return 0
		fi
	fi
	python3 -I "$here/validate-fix.py" "$T" "$M_CLASS" "$range_base" "$start" "$head" \
		"${extra_allow[@]}" ${model_id:+--model "$model_id"} --email "$ai_email" \
		> "$r/log/validate.txt" 2>&1 || rc=$?
	case $rc in
	0) ;;
	3)
		sed -i '$s/started$/no-fix/' "$af"
		decision diagnosis "The agent added no commit. Its notes are in $r/out/notes.md."
		set_status no-fix
		return 0
		;;
	*)
		sed -i '$s/started$/rejected/' "$af"
		decision rejected "The validation rejected the agent's commits: $(grep -c REJECT "$r/log/validate.txt" || true) findings in $r/log/validate.txt."
		set_status rejected
		return 0
		;;
	esac
	if ! assemble; then
		sed -i '$s/started$/assemble-failed/' "$af"
		decision kept "The fix passed the validation, but the CI commits do not apply on it. $r/log/assemble.txt has the details. The fix is refs/runs/$run_id/result-$attempt in $T."
		set_status kept
		return 0
	fi
	publish
	sed -i '$s/started$/published/' "$af"
	decision published "The fix ${final:0:10} passed the validation and went to the branch $branch."
	set_status published
}

handle_transient() {
	local af n pair
	# A failure before the base was chosen counts per day.
	if [ -n "$M_BASE_NEW" ]; then
		af=$(attempt_file "$M_BASE_NEW" "$M_MAIN_OLD" transient)
	else
		af=$(attempt_file "" "" "transient-$(date -u +%F)")
	fi
	n=$(grep -c . "$af" 2> /dev/null || true)
	if [ "${n:-0}" -ge 1 ]; then
		decision refused "A transient failure on this state was already run again once. A human has to look."
		set_status refused
		return 0
	fi
	mkdir -p "$(dirname "$af")"
	echo "$run_id $(date -u +%FT%TZ) rerun" >> "$af"
	case $M_PREFIX in
	'') pair=main ;;
	test/) pair="test" ;;
	*) pair= ;;
	esac
	if [ "$M_STAGE" = promote ] && [ -n "$M_BUILD_RUN_ID" ]; then
		[ "$local_mode" = 1 ] || gh run rerun "$M_BUILD_RUN_ID" -R "$repo" --failed
		decision rerun "Ran the failed jobs of build $M_BUILD_RUN_ID again."
	elif [ -n "$pair" ]; then
		[ "$local_mode" = 1 ] || gh workflow run xrx500-update.yml -R "$repo" -f pair="$pair"
		decision rerun "Started xrx500-update.yml with the pair $pair again."
	else
		decision refused "The prefix $M_PREFIX belongs to no pair that xrx500-update.yml knows."
	fi
	set_status rerun
}

diagnose_regression() {
	python3 -I - "$bundle_src" "$run/diagnosis.json" <<-'EOF'
	import glob, json, os, sys
	bundle, out = sys.argv[1:]
	found = glob.glob(os.path.join(bundle, "logs", "*", "regression", "regression.json"))
	d = {"class": "package-regression"}
	if found:
	    r = json.load(open(found[0]))
	    new = r.get("new_failures") or []
	    missing = r.get("missing") or []
	    d.update({
	        "new_failures": [x.get("source") for x in new],
	        "failing_upstream_too": [x.get("source") for x in new if x.get("upstream_fails")],
	        "missing": [x.get("package") for x in missing],
	        "download_failures": r.get("download_failures") or [],
	    })
	    if new and not missing and all(x.get("upstream_fails") for x in new):
	        d["advice"] = "wait: upstream's snapshot fails on every new failure too"
	    else:
	        d["advice"] = "human: a package fails or went missing only here"
	else:
	    d["advice"] = "human: the bundle has no regression.json"
	json.dump(d, open(out, "w"), indent=2)
	open(out, "a").write("\n")
	print(d["advice"])
	EOF
}

handle() {
	bundle_src=$(readlink -f "$1")
	run_id=$2
	[[ $run_id =~ ^[0-9]+$ ]] || die "The run ID $run_id is not a number."
	local meta
	meta=$(python3 -I "$here/helper.py" meta "$bundle_src/meta.json") || die "meta.json of run $run_id is not valid."
	eval "$meta"
	[ -z "$M_RUN_ID" ] || [ "$M_RUN_ID" = "$run_id" ] || die "meta.json belongs to run $M_RUN_ID, not $run_id."
	if [ "$local_mode" = 0 ] && [ "$M_REPOSITORY" != "$repo" ]; then
		die "meta.json names the repository $M_REPOSITORY, not $repo."
	fi
	run=$scratch/runs/$run_id
	mkdir -p "$run"
	case $M_CLASS in
	lease)
		decision none "A branch moved before the push. The next update starts again, or start it by hand."
		set_status handled
		;;
	no-pin)
		decision none "The CI branch has no valid pin commit. A human has to write one, as the README describes."
		set_status handled
		;;
	package-regression)
		decision diagnosis "$(diagnose_regression)"
		set_status handled
		;;
	transient) handle_transient ;;
	rebase-conflict | kernel-patch | config-seed | build) handle_ai ;;
	esac
}

poll() {
	[ -n "$repo" ] || die "XRX500_AI_REPOSITORY is not set."
	local default wf events id sha zip aid status
	default=$(gh api "repos/$repo" --jq .default_branch)
	for wf in xrx500-update.yml:schedule,workflow_dispatch xrx500-promote.yml:workflow_run,workflow_dispatch; do
		events=${wf#*:}
		wf=${wf%%:*}
		while read -r id sha; do
			[ -n "$id" ] || continue
			[ ! -f "$state/runs/$id" ] || continue
			# The run's workflow file has to come from the default branch
			# as it is now or was before.
			status=$(gh api "repos/$repo/compare/$sha...$default" --jq .status)
			case $status in
			ahead | identical) ;;
			*)
				log "Run $id ran $wf at $sha, which is not on $default. Ignoring it."
				continue
				;;
			esac
			aid=$(gh api "repos/$repo/actions/runs/$id/artifacts" \
				--jq '[.artifacts[] | select(.name == "xrx500-failure" and .expired == false)] |
					if length == 1 then .[0].id else empty end')
			if [ -z "$aid" ]; then
				log "Run $id has no failure bundle."
				mkdir -p "$state/runs"
				echo "no-bundle $(date -u +%FT%TZ)" > "$state/runs/$id"
				continue
			fi
			ensure_repo
			zip=$scratch/downloads/$id.zip
			mkdir -p "$scratch/downloads"
			gh api "repos/$repo/actions/artifacts/$aid/zip" > "$zip"
			[ ! -e "$scratch/downloads/$id" ] || rm -r "$scratch/downloads/$id"
			python3 -I "$here/helper.py" unzip "$zip" "$scratch/downloads/$id"
			rm "$zip"
			handle "$scratch/downloads/$id" "$id"
		done < <(gh api "repos/$repo/actions/workflows/$wf/runs?status=failure&per_page=20" |
			python3 -I "$here/helper.py" runs ".github/workflows/$wf" "$events" "$repo" "$default" "$max_age")
	done
}

case $cmd in
poll)
	[ "$local_mode" = 0 ] || die "poll talks to GitHub, so it has no local mode."
	take_lock
	check_usage_limit
	poll
	;;
handle)
	[ $# -eq 2 ] || die "Usage: $0 [--local] [--wait] handle <bundle-dir> <run-id>"
	take_lock
	handle "$1" "$2"
	;;
*)
	sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'
	exit 2
	;;
esac
