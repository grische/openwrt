#!/usr/bin/env python3
"""Check the commits of an AI fix before anything is pushed.

Usage: validate-fix.py <git-dir> <class> <range-base> <start> <head>
           [--allow <path>]... [--model <model-id>] [--email <address>]

<start> is the commit the agent started from and <head> its result. The
commits <range-base>..<start> are the ones a fix may target. The script
prints one line per finding and exits with
  0  the fix passes
  1  the fix is rejected
  3  the agent added no commit, so there is only its diagnosis

A fix passes only if all of these hold.
- <head> descends from <start>, without merges, with at most 20 commits.
- Every commit is a "fixup! " or "amend! " of exactly one commit of the
  range, matched by the full subject.
- Every commit has one "Assisted-by: Claude:<model-id>" trailer and one
  "Fix-class: <class>" trailer, and no Signed-off-by or Co-developed-by.
- Every commit has the author and committer address given with --email.
- Every changed path is a regular file that the class allows, and the owner
  or one of its fixups already changed it.
- Nothing under .github/ changes, except .github/xrx500/config.seed and
  .github/xrx500/shard.config where the class allows them.

<git-dir> must be a repository this script may trust. Never run it in the
agent's own clone, whose configuration the agent controls.
"""

import os
import re
import subprocess
import sys

MAX_COMMITS = 20
PREFIX = re.compile(r"^(fixup|amend|squash)! ")

ALLOW = {
    "kernel-patch": [r"target/linux/intel-mips/patches-6\.18/[^/]+\.patch"],
    "rebase-conflict": [r"(?!\.github/).+"],
    "config-seed": [r"\.github/xrx500/config\.seed"],
    "build": [r"target/linux/intel-mips/.+", r"package/.+",
              r"\.github/xrx500/config\.seed", r"\.github/xrx500/shard\.config"],
}
GITHUB_ALLOWED = {".github/xrx500/config.seed", ".github/xrx500/shard.config"}


def git(gitdir, *args):
    env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
    return subprocess.run(["git", "--git-dir", gitdir, "-c", "core.hooksPath=/dev/null",
                           *args], check=True, capture_output=True, env=env).stdout


def strip(subject):
    while PREFIX.match(subject):
        subject = PREFIX.sub("", subject, count=1)
    return subject


def changes(gitdir, commit):
    """(old mode, new mode, status, path) of each change of a commit."""
    out = git(gitdir, "diff-tree", "-r", "-z", "--no-renames", "--no-commit-id",
              "--root", commit)
    fields = out.split(b"\0")
    res = []
    i = 0
    while i + 1 < len(fields):
        meta = fields[i].decode()
        path = fields[i + 1].decode("utf-8", "replace")
        if not meta.startswith(":"):
            break
        old_mode, new_mode, _, _, status = meta[1:].split(" ")
        res.append((old_mode, new_mode, status, path))
        i += 2
    return res


def main():
    args = sys.argv[1:]
    opts = {"allow": [], "model": None, "email": None}
    pos = []
    while args:
        a = args.pop(0)
        if a in ("--allow", "--model", "--email"):
            v = args.pop(0)
            if a == "--allow":
                opts["allow"].append(v)
            else:
                opts[a[2:]] = v
        else:
            pos.append(a)
    if len(pos) != 5:
        print(__doc__, file=sys.stderr)
        return 2
    gitdir, cls, range_base, start, head = pos
    if cls not in ALLOW:
        print("REJECT: the class %s gets no AI fix" % cls)
        return 1
    allowed = [re.compile("^(%s)$" % p) for p in ALLOW[cls]]
    allowed += [re.compile("^%s$" % re.escape(p)) for p in opts["allow"]]

    findings = []

    def reject(msg):
        findings.append("REJECT: " + msg)

    start = git(gitdir, "rev-parse", "--verify", start + "^{commit}").decode().strip()
    head = git(gitdir, "rev-parse", "--verify", head + "^{commit}").decode().strip()
    if subprocess.run(["git", "--git-dir", gitdir, "merge-base", "--is-ancestor", start, head]
                      ).returncode != 0:
        print("REJECT: the result %s does not descend from the start %s" % (head, start))
        return 1
    commits = git(gitdir, "rev-list", "--reverse", "%s..%s" % (start, head)).decode().split()
    if not commits:
        print("NO-FIX: the agent added no commit")
        return 3
    if len(commits) > MAX_COMMITS:
        print("REJECT: %d commits, more than %d" % (len(commits), MAX_COMMITS))
        return 1
    merges = git(gitdir, "rev-list", "--merges", "%s..%s" % (start, head)).decode().split()
    if merges:
        reject("merge commits: %s" % " ".join(merges))

    # The owners: each commit of the range without a prefix, with the files
    # that it and its fixups in the range change.
    owners, files = {}, {}
    for line in git(gitdir, "log", "--format=%H %s", "%s..%s" % (range_base, start)).decode().splitlines():
        sha, _, subject = line.partition(" ")
        key = strip(subject)
        if key == subject:
            owners.setdefault(key, []).append(sha)
        files.setdefault(key, set()).update(c[3] for c in changes(gitdir, sha))

    for c in commits:
        short = c[:10]
        subject = git(gitdir, "log", "-1", "--format=%s", c).decode().rstrip("\n")
        body = git(gitdir, "log", "-1", "--format=%B", c).decode()
        m = re.match(r"^(fixup|amend)! (.+)$", subject)
        if not m:
            reject("%s is not a fixup! or amend! commit: %s" % (short, subject))
            continue
        target = strip(m.group(2))
        if len(owners.get(target, [])) != 1:
            reject("%s targets %r, which is not exactly one commit of %s..%s"
                   % (short, target, range_base[:10], start[:10]))
            continue
        trailers = subprocess.run(["git", "interpret-trailers", "--parse"], input=body.encode(),
                                  check=True, capture_output=True).stdout.decode().splitlines()
        assisted = [t for t in trailers if t.lower().startswith("assisted-by:")]
        fixclass = [t for t in trailers if t.lower().startswith("fix-class:")]
        if len(assisted) != 1 or not re.match(r"^Assisted-by: Claude:claude-[a-z0-9.-]+$", assisted[0]):
            reject("%s needs exactly one trailer Assisted-by: Claude:<model-id>" % short)
        elif opts["model"] and assisted[0] != "Assisted-by: Claude:" + opts["model"]:
            reject("%s names %s, but the agent ran %s" % (short, assisted[0], opts["model"]))
        if fixclass != ["Fix-class: " + cls]:
            reject("%s needs exactly one trailer Fix-class: %s" % (short, cls))
        for line in body.splitlines():
            if re.match(r"^\s*(signed-off-by|co-developed-by|co-authored-by):", line, re.I):
                reject("%s carries %r" % (short, line.strip()))
        if opts["email"]:
            emails = git(gitdir, "log", "-1", "--format=%ae%n%ce", c).decode().split()
            if emails != [opts["email"], opts["email"]]:
                reject("%s has the author or committer %s, not %s"
                       % (short, " and ".join(emails), opts["email"]))
        for old_mode, new_mode, status, path in changes(gitdir, c):
            if new_mode not in ("100644", "000000") or old_mode not in ("100644", "000000"):
                reject("%s changes %s with mode %s to %s, not a regular file"
                       % (short, path, old_mode, new_mode))
            if path.startswith(".github/") and path not in GITHUB_ALLOWED:
                reject("%s changes %s under .github/" % (short, path))
            elif not any(p.match(path) for p in allowed):
                reject("%s changes %s, which the class %s does not allow" % (short, path, cls))
            elif path not in files.get(target, set()):
                reject("%s changes %s, which its owner %r does not change" % (short, path, target))

    for f in findings:
        print(f)
    if findings:
        return 1
    print("PASS: %d commits" % len(commits))
    return 0


if __name__ == "__main__":
    sys.exit(main())
