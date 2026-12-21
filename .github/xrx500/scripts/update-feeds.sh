#!/usr/bin/env bash
# Re-pin feeds.conf, either to the last commit of each feed before a point in
# time or to the feeds of an OpenWrt snapshot build.
#
# Usage: update-feeds.sh <upstream-commit|date>
#        update-feeds.sh --snapshot [<target>|<dir>]
#
# Pass the upstream OpenWrt commit the branch is based on. Its committer date
# then selects the feed commits, which keeps the feeds as close as possible to
# what upstream built against at that time. Run it from the OpenWrt checkout.
#
# With --snapshot the feeds take the commits that the latest snapshot build of
# <target> used, lantiq/xrx200 by default. The build lists them in its
# feeds.buildinfo. A <dir> with a feeds.buildinfo and a version.buildinfo is
# read instead of the download server. rebase-lines.sh passes the files of the
# snapshot it based the core on, so the core and the feeds come from the same
# snapshot.
set -euo pipefail

ci=$(dirname "$(readlink -f "$0")")/..
conf=$ci/feeds.conf
snapshots=${XRX500_SNAPSHOT_URL:-https://downloads.openwrt.org/snapshots/targets}

tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT

revision=
if [ "${1:-}" = --snapshot ]; then
	src=${2:-lantiq/xrx200}
	if [ -d "$src" ]; then
		cp "$src/feeds.buildinfo" "$src/version.buildinfo" "$tmp/"
	else
		for f in feeds.buildinfo version.buildinfo; do
			curl -sSf --retry 3 -o "$tmp/$f" "$snapshots/$src/$f"
		done
	fi
	revision=$(head -n1 "$tmp/version.buildinfo")
	what="OpenWrt snapshot $revision"
elif git rev-parse -q --verify "$1^{commit}" >/dev/null; then
	when=$(git log -1 --format=%cI "$1")
	what="the upstream commit the branch is based on ($(git log -1 --format='%h, %cs' "$1"))"
else
	when=$1
	what="$1"
fi

# The snapshot names its feeds with git.openwrt.org URLs, while feeds.conf
# uses the GitHub mirrors. The feeds are therefore matched by name.
snapshot_rev() {
	sed -n "s|^src-git[a-z-]* $1 [^^;]*^\([0-9a-f]\{40\}\)\$|\1|p" "$tmp/feeds.buildinfo"
}

{
	if [ -n "$revision" ]; then
		echo "# Feeds for the xRX500 CI build, pinned to the feeds of $what."
		echo "# Refresh with scripts/update-feeds.sh --snapshot after rebasing onto a newer"
		echo "# snapshot."
	else
		echo "# Feeds for the xRX500 CI build, pinned to the last commit of each feed before"
		echo "# $what."
		echo "# Refresh with scripts/update-feeds.sh after rebasing onto a newer upstream."
	fi
	grep '^src-git ' "$conf" | while read -r _ name url; do
		url=${url%%^*}
		git clone -q --bare --filter=blob:none "$url" "$tmp/$name"
		if [ -n "$revision" ]; then
			rev=$(snapshot_rev "$name")
			if [ -z "$rev" ]; then
				echo "The feeds.buildinfo of $revision has no commit for the feed $name." >&2
				exit 1
			fi
			# The commit has to be on the default branch of the mirror.
			# That confirms that the name matched the repository the
			# snapshot used.
			if ! git --git-dir="$tmp/$name" merge-base --is-ancestor "$rev" HEAD 2>/dev/null; then
				echo "The commit $rev of the feed $name is not on the default branch of $url." >&2
				exit 1
			fi
		else
			rev=$(git --git-dir="$tmp/$name" rev-list -1 --before="$when" HEAD)
		fi
		echo "src-git $name $url^$rev"
	done
} > "$tmp/feeds.conf"

mv "$tmp/feeds.conf" "$conf"
cat "$conf"
