#!/usr/bin/env python3
"""Compare the packages of a candidate build with the last promoted build.

Usage: compare-packages.py [--offline] [--images-only] <baseline-dir> <current-dir> <out-dir>

Both directories hold the failed.txt and packages.tsv of a build report. A
missing baseline directory or file means that nothing was promoted yet, and
then nothing counts as a regression.

A regression is
  - a source that failed to build and did not fail in the baseline, or
  - a package that the baseline had and the candidate lacks, unless its
    source failed to download or upstream's mips_24kc feeds lack it as well.
A source that failed to download is not a regression. OpenWrt's source mirror
fails for a while at times, and the next update tries again.

For each regression the script also asks downloads.openwrt.org whether
upstream's snapshot build fails on the same source. Such a regression still
counts, and the report marks it as failing upstream too. --offline skips all
requests to downloads.openwrt.org.

With --images-only, package comparisons are informational and a target-job
build or download failure blocks promotion. The caller must separately check
the images, signed feeds and ImageBuilder smoke tests.

<out-dir> receives regression.json and regression.txt. The script exits with
1 if there is a regression and with 0 otherwise.
"""

import json
import os
import re
import sys
import urllib.request

ARCH = "mips_24kc"
DOWNLOADS = "https://downloads.openwrt.org/snapshots"
ERROR = re.compile(r"ERROR: (\S+)(?: \[host\])? failed to (build|download)")
TIMEOUT = re.compile(r"^(\S+) ran out of time")


def read_failed(path, job=None):
    """The failed sources by kind, and the shards that ran out of time."""
    failed = {"build": set(), "download": set()}
    timed_out = set()
    if not os.path.exists(path):
        return failed, timed_out
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if job and not line.startswith(job + ":"):
                continue
            m = ERROR.search(line)
            if m:
                failed[m.group(2)].add(m.group(1))
                continue
            m = TIMEOUT.match(line)
            if m:
                timed_out.add(m.group(1))
    # A source that failed to build in one job and to download in another
    # did build nowhere, so it counts as a build failure.
    failed["download"] -= failed["build"]
    return failed, timed_out


def read_packages(path):
    """Package name to source. Reports before the source column map to None."""
    pkgs = {}
    if not os.path.exists(path):
        return pkgs
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            cols = line.rstrip("\n").split("\t")
            if len(cols) >= 4:
                pkgs[cols[2]] = cols[3]
            elif cols and cols[0]:
                # <feed>/<name>-<version>.apk. An apk version has no dash
                # except the one in front of an optional release -r<n>.
                name = re.sub(r"\.apk$", "", cols[0].split("/", 1)[-1])
                name = re.sub(r"-r\d+$", "", name)
                pkgs[name.rsplit("-", 1)[0]] = None
    return pkgs


def feed_of(path):
    """The feed of a source path such as package/feeds/packages/foo."""
    parts = path.split("/")
    if len(parts) >= 4 and parts[:2] == ["package", "feeds"]:
        return parts[2]
    return "base"


def fetch(url):
    try:
        with urllib.request.urlopen(url, timeout=60) as r:
            return r.read().decode("utf-8", errors="replace")
    except OSError:
        return None


def upstream_failing(feed, cache):
    """The sources that upstream's snapshot failed to build in one feed."""
    if feed not in cache:
        page = fetch("%s/faillogs/%s/%s/" % (DOWNLOADS, ARCH, feed))
        cache[feed] = set(re.findall(r'href="([^"/?]+)/"', page or ""))
    return cache[feed]


def upstream_names():
    """The package names in upstream's snapshot feeds, or None if unknown."""
    names = set()
    for feed in ("base", "packages", "luci", "routing", "telephony", "video"):
        page = fetch("%s/packages/%s/%s/index.json" % (DOWNLOADS, ARCH, feed))
        if page is None:
            return None
        names.update(json.loads(page).get("packages", {}))
    return names


def main():
    args = sys.argv[1:]
    images_only = "--images-only" in args
    offline = "--offline" in args or images_only
    args = [a for a in args if a not in ("--offline", "--images-only")]
    if len(args) != 3:
        sys.exit(__doc__.strip().splitlines()[2])
    base_dir, cur_dir, out = args
    os.makedirs(out, exist_ok=True)

    have_baseline = os.path.exists(os.path.join(base_dir, "packages.tsv"))
    base_failed, _ = read_failed(os.path.join(base_dir, "failed.txt"))
    cur_failed, timed_out = read_failed(os.path.join(cur_dir, "failed.txt"))
    target_failed, _ = read_failed(os.path.join(cur_dir, "failed.txt"), job="target")
    base_pkgs = read_packages(os.path.join(base_dir, "packages.tsv"))
    cur_pkgs = read_packages(os.path.join(cur_dir, "packages.tsv"))

    result = {
        "baseline": have_baseline,
        "new_failures": [],
        "missing": [],
        "explained": [],
        "download_failures": sorted(cur_failed["download"]),
        "timed_out": sorted(timed_out),
        "target_failures": [
            {"source": p, "kind": kind}
            for kind in ("build", "download") for p in sorted(target_failed[kind])
        ],
    }
    if have_baseline:
        known = base_failed["build"] | base_failed["download"]
        result["new_failures"] = [{"source": p} for p in sorted(cur_failed["build"] - known)]

        cur_sources = {os.path.basename(p): kind
                       for kind in ("build", "download") for p in cur_failed[kind]}
        upstream = None if offline else upstream_names()
        for name in sorted(set(base_pkgs) - set(cur_pkgs)):
            src = base_pkgs[name]
            if src and src in cur_sources:
                why = "its source failed to %s" % cur_sources[src]
                result["explained"].append({"package": name, "source": src, "why": why})
            elif upstream is not None and name not in upstream:
                result["explained"].append({"package": name, "source": src,
                                            "why": "upstream's feeds lack it too"})
            else:
                result["missing"].append({"package": name, "source": src})

        cache = {}
        for item in result["new_failures"]:
            feed = feed_of(item["source"])
            item["upstream_fails"] = None if offline else \
                os.path.basename(item["source"]) in upstream_failing(feed, cache)

    with open(os.path.join(out, "regression.json"), "w") as f:
        json.dump(result, f, indent=2)
        f.write("\n")

    lines = []
    if images_only:
        lines.append("Package comparisons are informational; target failures block promotion.")
        for item in result["target_failures"]:
            lines.append("Target failure: %s failed to %s." % (item["source"], item["kind"]))
    if not have_baseline:
        lines.append("No promoted build to compare with, so nothing counts as a regression.")
    for item in result["new_failures"]:
        note = " Upstream's snapshot fails on it too." if item["upstream_fails"] else ""
        lines.append("New failure: %s.%s" % (item["source"], note))
    for item in result["missing"]:
        lines.append("Missing package: %s (source %s)." % (item["package"], item["source"] or "unknown"))
    for item in result["explained"]:
        lines.append("Not a regression: %s is missing, because %s." % (item["package"], item["why"]))
    for src in result["download_failures"]:
        lines.append("Failed to download, not a regression: %s." % src)
    with open(os.path.join(out, "regression.txt"), "w") as f:
        f.write("\n".join(lines) + ("\n" if lines else ""))
    print("\n".join(lines) if lines else "No regression.")
    if images_only:
        sys.exit(1 if result["target_failures"] else 0)
    sys.exit(1 if result["new_failures"] or result["missing"] else 0)


if __name__ == "__main__":
    main()
