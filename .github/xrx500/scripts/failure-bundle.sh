#!/usr/bin/env bash
# Write the failure bundle of a failed xRX500 update or promotion.
#
# Usage: failure-bundle.sh <bundle-dir> <failure.env> [<state.env>] [<path>...]
#        failure-bundle.sh --collect <in-dir> <bundle-dir>
#
# <failure.env> names the class and what failed. <state.env> is
# rebase-lines.sh's state, if the run got that far. Each <path> is a file or a
# directory that goes into logs/ of the bundle, such as a state directory with
# its logs. A path named candidate.bundle goes to the top of the bundle.
#
# --collect takes everything from the state artifacts that the jobs of a run
# uploaded to <in-dir>: xrx500-state from the check job and xrx500-push-state
# from the push job. The failure.env of the push job wins, because the push
# only runs after a successful check. Without any failure.env the run failed
# outside the scripts, and the bundle says so with the class transient.
#
# The bundle holds
#   meta.json         what failed and on which state. Its keys are listed in
#                     .github/xrx500/README.md.
#   summary.md        the same for people, used as the issue text
#   logs/             the logs and outputs that explain the failure
#   candidate.bundle  the candidate branches as far as the run built them, if
#                     there are any
#
# The run is taken from GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT
# and GITHUB_WORKFLOW, the branch prefix from XRX500_PREFIX, and the build run
# of a failed promotion from XRX500_BUILD_RUN_ID.
set -euo pipefail

if [ "${1:-}" = --collect ]; then
	in=$2
	check=$in/xrx500-state
	push=$in/xrx500-push-state
	# download-artifact extracts a single matching artifact directly into in.
	if [ -d "$in" ] && [ ! -d "$check" ] && [ ! -d "$push" ]; then
		check=$in
	fi
	tmp=$(mktemp -d)
	# LOG in a failure.env is relative to its job's state directory, which
	# lands in logs/ under the name of its artifact.
	if [ -f "$push/failure.env" ]; then
		sed "s|^LOG=|LOG=${push##*/}/|" "$push/failure.env" > "$tmp/failure.env"
	elif [ -f "$check/failure.env" ]; then
		sed "s|^LOG=|LOG=${check##*/}/|" "$check/failure.env" > "$tmp/failure.env"
	else
		cat > "$tmp/failure.env" <<-'EOF'
		CLASS=transient
		STAGE=unknown
		MESSAGE='The run failed outside its scripts. The run log has the details.'
		EOF
	fi
	# The candidate of a failed push or promotion. A promotion has no
	# state.env, so its base and old branches come from pending.json too.
	# The weekly update needs them to match an AI candidate to its base.
	for j in "$check/candidate.json" "$check/pending.json"; do
		[ -f "$j" ] || continue
		python3 - "$j" >> "$tmp/failure.env" <<-'EOF'
		import json, shlex, sys
		d = json.load(open(sys.argv[1]))
		for k, v in (("CANDIDATE_NEXT", "next"), ("CANDIDATE_CI_NEXT", "ci_next"),
		             ("BASE", "base"), ("OLD_MAIN", "main_line_old"),
		             ("OLD_CI", "ci_old"), ("SNAPSHOT", "snapshot")):
		    if d.get(v):
		        print("%s=%s" % (k, shlex.quote(d[v])))
		EOF
		break
	done
	args=("$3" "$tmp/failure.env")
	[ ! -f "$check/state/state.env" ] || args+=("$check/state/state.env")
	"$0" "${args[@]}" "$check/candidate.bundle" "$check" "$push"
	rm -r "$tmp"
	exit 0
fi

bundle=$1
fenv=$2
shift 2
senv=
if [ $# -gt 0 ] && [ "${1##*/}" = state.env ]; then
	senv=$1
	shift
fi
mkdir -p "$bundle/logs"

for p in "$@"; do
	[ -e "$p" ] || continue
	if [ "${p##*/}" = candidate.bundle ]; then
		cp "$p" "$bundle/"
	else
		cp -r "$p" "$bundle/logs/"
	fi
done
# The candidate bundle is not a log, wherever it was found.
find "$bundle/logs" -name candidate.bundle -delete

(
	set -a
	# shellcheck source=/dev/null
	[ -z "$senv" ] || . "$senv"
	# shellcheck source=/dev/null
	. "$fenv"
	set +a
	python3 - "$bundle" <<'EOF'
import json
import os
import sys

bundle = sys.argv[1]
e = os.environ.get


def opt(key):
    return e(key) or None


meta = {
    "format": 1,
    "class": e("CLASS", "transient"),
    "stage": e("STAGE", "unknown"),
    "message": e("MESSAGE", ""),
    "repository": opt("GITHUB_REPOSITORY"),
    "workflow": opt("GITHUB_WORKFLOW"),
    "run_id": opt("GITHUB_RUN_ID"),
    "run_attempt": opt("GITHUB_RUN_ATTEMPT"),
    "build_run_id": opt("XRX500_BUILD_RUN_ID"),
    "prefix": e("XRX500_PREFIX", ""),
    "snapshot": {
        "revision": opt("SNAPSHOT"),
        "commit": opt("SNAPSHOT_COMMIT"),
        "target": opt("SNAPSHOT_TARGET"),
    },
    "base": {
        "old": opt("OLD_BASE"),
        "new": opt("BASE"),
        "mode": opt("MODE"),
        "feeds": opt("FEEDS"),
    },
    "main_line": {"old": opt("OLD_MAIN"), "new": opt("NEW_MAIN")},
    "ci": {
        "old": opt("OLD_CI"),
        "new": opt("NEW_CI"),
        "commits_from": opt("CI_FROM"),
        "commits_to": opt("CI_TO"),
    },
    "failing": {
        "commit": opt("COMMIT"),
        "files": (e("FILES") or "").split(),
        "patch": opt("PATCH"),
        "reverses": opt("REVERSES"),
        "log": opt("LOG"),
        "jobs": (e("JOBS") or "").split(",") if e("JOBS") else [],
    },
    "candidate": {
        "bundle": "candidate.bundle"
        if os.path.exists(os.path.join(bundle, "candidate.bundle")) else None,
        "next": opt("CANDIDATE_NEXT"),
        "ci_next": opt("CANDIDATE_CI_NEXT"),
    },
}
with open(os.path.join(bundle, "meta.json"), "w") as f:
    json.dump(meta, f, indent=2)
    f.write("\n")

run_url = None
if meta["repository"] and meta["run_id"]:
    run_url = "https://github.com/%s/actions/runs/%s" % (meta["repository"], meta["run_id"])


def short(sha):
    return "`%s`" % sha[:10] if sha else "none"


lines = [
    "**Class:** `%s` in stage `%s`" % (meta["class"], meta["stage"]),
    "",
    meta["message"],
    "",
    "| | |",
    "| --- | --- |",
]
if run_url:
    lines.append("| Run | %s |" % run_url)
if meta["build_run_id"]:
    lines.append("| Build run | https://github.com/%s/actions/runs/%s |"
                 % (meta["repository"], meta["build_run_id"]))
if meta["snapshot"]["revision"]:
    lines.append("| Snapshot | `%s` |" % meta["snapshot"]["revision"])
if meta["base"]["new"]:
    lines.append("| Base | %s (was %s, %s) |" % (short(meta["base"]["new"]),
                 short(meta["base"]["old"]), meta["base"]["mode"]))
lines.append("| Main line | %s to %s |" % (short(meta["main_line"]["old"]),
             short(meta["main_line"]["new"])))
lines.append("| CI branch | %s to %s |" % (short(meta["ci"]["old"]),
             short(meta["ci"]["new"])))
f = meta["failing"]
if f["commit"]:
    lines.append("| Failing commit | %s |" % short(f["commit"]))
if f["files"]:
    lines.append("| Files | %s |" % ", ".join("`%s`" % x for x in f["files"]))
if f["patch"]:
    lines.append("| Patch | `%s` |" % f["patch"])
if f["jobs"]:
    lines.append("| Jobs | %s |" % ", ".join(f["jobs"]))
lines += ["", "The failure bundle is the artifact `xrx500-failure` of this run."]
with open(os.path.join(bundle, "summary.md"), "w") as out:
    out.write("\n".join(lines) + "\n")
EOF
)
cat "$bundle/summary.md"
