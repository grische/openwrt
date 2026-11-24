#!/usr/bin/env bash
# Check that the kernel patches of the xRX500 target apply, as the real build
# applies them, and drop the ones that the stable kernel already contains.
#
# Usage: check-kernel-patches.sh <openwrt-dir> <out-dir> <base>
#        check-kernel-patches.sh --commit <openwrt-dir> <out-dir>
#
# The first form runs `make target/linux/prepare V=s` for intel-mips. That
# applies every generic and target patch with scripts/patch-kernel.sh, which
# calls `patch -f -p1`, so offsets and fuzz pass exactly as in the build.
# It runs best in OpenWrt's tools container, ghcr.io/openwrt/tools, whose
# prebuilt host tools it links in from /prebuilt_tools the way upstream's
# kernel patch check does. Outside that container it uses the host tools of
# the tree, or the system's if the tree has none.
#
# A patch that fails is applied in reverse on the tree that the patches before
# it leave. If that succeeds without fuzz, the kernel already contains the
# change, usually from a stable release. The patch is then deleted from the
# tree, if the main line added or changed it since <base>, and the check runs
# again. Any other failure fails the check.
#
# <out-dir> receives
#   result        "pass" or "fail"
#   dropped.tsv   <path> <tab> <kernel version> <tab> <subject> for every
#                 deleted patch
#   prepare-<n>.log  the log of every run
#   failure.env   on failure, the class and the failing patch
#   failed/       on a patch failure, the patch, the output of patch, its
#                 rejects and whether it applies in reverse
# The check never commits. The second form, run outside the container,
# commits every deletion of dropped.tsv as a commit of its own.
#
# Environment:
#   XRX500_DL_DIR  the download folder, default dl/ of the tree
#   XRX500_GIT_NAME, XRX500_GIT_EMAIL  the author of the drop commits
set -euo pipefail

if [ "${1:-}" = --commit ]; then
	out=$(readlink -f "$3")
	cd "$2"
	export GIT_AUTHOR_NAME=${XRX500_GIT_NAME:-xRX500 update}
	export GIT_AUTHOR_EMAIL=${XRX500_GIT_EMAIL:-xrx500-update@users.noreply.github.com}
	export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
	[ -s "$out/dropped.tsv" ] || exit 0
	while IFS=$'\t' read -r path version subject; do
		git rm -q --ignore-unmatch -- "$path"
		dir=${path#target/linux/}
		prefix=${dir%%/*}
		msg=$(mktemp)
		{
			echo "$prefix: drop a patch that Linux $version contains"
			echo
			fmt -w 72 <<-EOF
			Linux $version contains the change of $(basename "$path") ("$subject"). The patch no longer applies. It applies in reverse without fuzz on the tree that the patches before it leave, so the kernel already has its change. check-kernel-patches.sh dropped it in an automated update.
			EOF
		} > "$msg"
		git -c core.hooksPath=/dev/null commit -q --cleanup=verbatim -F "$msg"
		rm "$msg"
	done < "$out/dropped.tsv"
	exit 0
fi

if [ $# -ne 3 ]; then
	echo "Usage: $0 <openwrt-dir> <out-dir> <base>" >&2
	exit 2
fi
mkdir -p "$2"
out=$(readlink -f "$2")
base=$3
cd "$1"
rm -rf "$out/failed" "$out/failure.env"
: > "$out/dropped.tsv"
echo fail > "$out/result"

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
	} > "$out/failure.env"
	exit 1
}

# Upstream's check links the prebuilt tools the same way. The links point
# into the container, so they go again when the check ends.
links=()
cleanup() {
	for l in "${links[@]}"; do
		rm -f "$l"
	done
}
trap cleanup EXIT
if [ -d /prebuilt_tools ] && [ ! -e staging_dir/host ] && [ ! -e build_dir/host ]; then
	mkdir -p staging_dir build_dir
	ln -s /prebuilt_tools/staging_dir/host staging_dir/host
	ln -s /prebuilt_tools/build_dir/host build_dir/host
	links=(staging_dir/host build_dir/host)
	./scripts/ext-tools.sh --refresh
fi

{
	echo CONFIG_TARGET_intel_mips=y
	echo CONFIG_TARGET_intel_mips_xrx500=y
	echo CONFIG_DEVEL=y
	if [ -n "${XRX500_DL_DIR:-}" ]; then
		echo "CONFIG_DOWNLOAD_FOLDER=\"$XRX500_DL_DIR\""
	fi
} > .config
make defconfig > "$out/defconfig.log" 2>&1 ||
	fail transient kernel-gate "make defconfig failed before the kernel patch check."

# The kernel version that a patch directory such as patches-6.18 is for.
kernel_version() {
	local ver=${1##*-}
	echo "$ver$(sed -n "s/^LINUX_VERSION-$ver = //p" "target/linux/generic/kernel-$ver")"
}

# Called by patch-kernel.sh in place of patch, with its arguments and the
# patch on stdin. It applies a patch only if a dry run succeeds, so the tree
# stays as the patches before a failing one leave it. For a failing patch it
# tries the reverse, without fuzz, and stops.
wrapper=$out/patch-wrapper
cat > "$wrapper" <<'EOF'
#!/usr/bin/env bash
set -u
p=$(mktemp)
cat > "$p"
if patch --dry-run "$@" < "$p" > /dev/null 2>&1; then
	patch "$@" < "$p"
	rc=$?
	rm -f "$p"
	exit "$rc"
fi
mkdir -p "$XRX500_GATE_FAILED"
cp "$p" "$XRX500_GATE_FAILED/failing.patch"
patch --dry-run "$@" < "$p" > "$XRX500_GATE_FAILED/patch-output.txt" 2>&1
if patch -R --dry-run --fuzz=0 "$@" < "$p" > "$XRX500_GATE_FAILED/reverse-output.txt" 2>&1; then
	echo yes > "$XRX500_GATE_FAILED/reverses"
else
	echo no > "$XRX500_GATE_FAILED/reverses"
fi
rm -f "$p"
exit 1
EOF
chmod +x "$wrapper"

linux_dir() {
	find build_dir -maxdepth 3 -type d -path 'build_dir/target-*/linux-*/linux-*' | head -n1
}

run=0
while :; do
	run=$((run + 1))
	if [ "$run" -gt 20 ]; then
		fail kernel-patch kernel-gate "The check dropped 19 patches and still fails. That needs a human."
	fi
	log=$out/prepare-$run.log
	make target/linux/clean > /dev/null 2>&1 || true
	if make target/linux/prepare V=s > "$log" 2>&1; then
		echo pass > "$out/result"
		echo "The kernel patches apply."
		exit 0
	fi

	patch=$(sed -n 's/^Patch failed!  Please fix \(.*\)!$/\1/p' "$log" | tail -n1)
	if [ -z "$patch" ]; then
		if grep -q 'Download failed\|No more mirrors to try' "$log"; then
			fail transient kernel-gate "The kernel source failed to download." "LOG=prepare-$run.log"
		fi
		fail kernel-patch kernel-gate "make target/linux/prepare failed, but not on a patch." "LOG=prepare-$run.log"
	fi
	# patch-kernel.sh prints the path as make passed it. A relative path is
	# relative to the target's directory. git needs it relative to the tree.
	case $patch in
	/*) rel=$(readlink -f "$patch") ;;
	*) rel=$(readlink -f "target/linux/intel-mips/$patch") ;;
	esac
	rel=${rel#"$(pwd -P)"/}

	mkdir -p "$out/failed/rejects"
	ldir=$(linux_dir)
	if [ -n "$ldir" ]; then
		(cd "$ldir" && find . -name '*.rej' -exec cp --parents {} "$out/failed/rejects/" \;)
	fi

	# The second run stops in front of the failing patch and checks whether
	# the tree already contains it.
	make target/linux/clean > /dev/null 2>&1 || true
	XRX500_GATE_FAILED=$out/failed \
		make target/linux/prepare V=s PATCH="$wrapper" > "$out/prepare-$run-check.log" 2>&1 || true
	again=$(sed -n 's/^Patch failed!  Please fix \(.*\)!$/\1/p' "$out/prepare-$run-check.log" | tail -n1)
	reverses=$(cat "$out/failed/reverses" 2>/dev/null || echo no)
	echo "$rel" > "$out/failed/path"

	# The container runs as root on a checkout that root does not own.
	owned=no
	rc=0
	git -c safe.directory='*' diff --quiet "$base" HEAD -- "$rel" || rc=$?
	case $rc in
	0) ;;
	1) owned=yes ;;
	*) fail transient kernel-gate "git cannot compare $rel with the base $base." ;;
	esac
	series=no
	if [ -e "$(dirname "$rel")/series" ]; then
		series=yes
	fi
	if [ "$again" = "$patch" ] && [ "$reverses" = yes ] && [ "$owned" = yes ] && [ "$series" = no ]; then
		dir=$(dirname "$rel")
		version=$(kernel_version "$dir")
		subject=$(sed -n 's/^Subject: *\(\[[^]]*\] *\)\?//p' "$rel" | head -n1)
		printf '%s\t%s\t%s\n' "$rel" "$version" "${subject:-$(basename "$rel")}" >> "$out/dropped.tsv"
		echo "::warning::Linux $version contains $rel, so the check drops it."
		rm "$rel"
		rm -rf "$out/failed"
		continue
	fi

	why="It does not apply in reverse without fuzz either."
	if [ "$again" != "$patch" ]; then
		why="The run that checks the reverse stopped at ${again:-no patch} instead."
	elif [ "$reverses" = yes ] && [ "$owned" = no ]; then
		why="It applies in reverse, but it is upstream's patch."
	elif [ "$reverses" = yes ]; then
		why="It applies in reverse, but its directory has a series file."
	fi
	fail kernel-patch kernel-gate "$rel does not apply. $why" \
		"PATCH=$rel" "REVERSES=$reverses" "LOG=prepare-$run.log"
done
