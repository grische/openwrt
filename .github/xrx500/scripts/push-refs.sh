#!/usr/bin/env bash
# Push commits to branches of this repository in one atomic push, each with a
# lease on the commit the branch is expected to point to.
#
# Usage: push-refs.sh <git-dir> <failure.env> <sha>:<branch>:<expected>...
#
# <expected> is the full SHA the branch has to point to, or empty if the
# branch must not exist yet. If any branch has moved, nothing is pushed.
# <git-dir> is a repository that holds the commits, or a new directory. Commits
# it lacks are fetched from this repository first, which works when another
# branch already points to them.
#
# The push authenticates with XRX500_PUSH_TOKEN, a GitHub App installation
# token or a fine-grained personal access token with contents and workflows
# write access. GITHUB_REPOSITORY names the repository. XRX500_PUSH_URL
# replaces its URL, for tests against a local repository. On failure the script
# writes <failure.env> with class lease if a branch moved, or transient
# otherwise, and exits with 1.
set -euo pipefail

dir=$1
mkdir -p "$(dirname "$2")"
fenv=$(readlink -f "$2")
shift 2
url=${XRX500_PUSH_URL:-https://github.com/$GITHUB_REPOSITORY.git}
auth="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$XRX500_PUSH_TOKEN" | base64 -w0)"
echo "::add-mask::$(printf 'x-access-token:%s' "$XRX500_PUSH_TOKEN" | base64 -w0)"

mkdir -p "$dir"
cd "$dir"
[ -e .git ] || git init -q
log=$(mktemp)

fail() {
	{
		printf 'CLASS=%q\n' "$1"
		printf 'STAGE=%q\n' push
		printf 'MESSAGE=%q\n' "$2"
		printf 'LOG=%q\n' push.log
	} > "$fenv"
	cp "$log" "$(dirname "$fenv")/push.log"
	echo "::error::$2"
	exit 1
}

git_auth() {
	git -c "http.$url.extraheader=$auth" "$@"
}

specs=()
leases=()
for arg in "$@"; do
	sha=${arg%%:*}
	rest=${arg#*:}
	branch=${rest%%:*}
	expected=${rest#*:}
	if ! git cat-file -e "$sha^{commit}" 2>/dev/null; then
		git_auth fetch -q --depth=1 "$url" "$sha" >> "$log" 2>&1 ||
			fail transient "Cannot fetch $sha to push it."
	fi
	specs+=("$sha:refs/heads/$branch")
	leases+=("--force-with-lease=refs/heads/$branch:$expected")
done

if ! git_auth push --atomic "${leases[@]}" "$url" "${specs[@]}" >> "$log" 2>&1; then
	cat "$log"
	if grep -q 'stale info\|fetch first\|non-fast-forward' "$log"; then
		fail lease "A branch moved since the candidate was made, so nothing was pushed."
	fi
	fail transient "The push failed."
fi
cat "$log"
rm "$log"
