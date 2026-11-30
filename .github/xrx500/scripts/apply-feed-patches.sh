#!/usr/bin/env bash
set -euo pipefail

ci=$(dirname "$(readlink -f "$0")")/..
root=$(readlink -f "$1")
package=$root/feeds/video/frameworks/qt5/qt5script

if [ ! -d "$package" ]; then
	echo "::error::${package#"$root"/} is missing after installing the video feed."
	exit 1
fi

mkdir -p "$package/patches"
cp "$ci/patches/video/qt5script/100-fix-mips-musl-sgidefs.patch" \
	"$package/patches/"
