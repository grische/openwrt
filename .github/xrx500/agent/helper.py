#!/usr/bin/env python3
"""Helpers of xrx500-ai.sh that parse untrusted input.

Usage:
  helper.py meta <meta.json>
      Check a failure bundle's meta.json and print its fields as shell
      assignments. Every value is checked against a strict pattern, so the
      output is safe to eval.
  helper.py runs <workflow-path> <events> <repository> <branch> <max-age-days>
      Read the JSON of a workflow runs listing on stdin and print
      "<run-id> <head-sha>" for each failed run that the trusted workflow on
      the default branch started.
  helper.py unzip <zip> <dir>
      Unpack an artifact. Refuses absolute paths, "..", links and archives
      larger than 512 MiB unpacked.
  helper.py stream <container> <log> <result.json>
      Read the stream-json output of claude -p on stdin, write it to <log>
      and summarise the run in <result.json>. Kills <container> if the
      session starts with an MCP server or an MCP tool.
"""

import datetime
import json
import re
import shlex
import subprocess
import sys
import zipfile

SHA = re.compile(r"^[0-9a-f]{40}$")
CLASSES = {"rebase-conflict", "kernel-patch", "config-seed", "build",
           "package-regression", "lease", "no-pin", "transient"}
STAGES = {"main", "ci", "pin", "snapshot", "fetch", "kernel-gate", "config-seed",
          "push", "promote", "unknown", "main-rebase", "ci-rebase"}
PATH = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._+,@=-]*(/[A-Za-z0-9_][A-Za-z0-9._+,@=-]*)*$")
PATCH = re.compile(r"^target/linux/[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*\.patch$")
PREFIX = re.compile(r"^([a-z0-9][a-z0-9-]*/)*$")
RUN_ID = re.compile(r"^[0-9]{1,20}$")


def die(msg):
    print("helper.py: " + msg, file=sys.stderr)
    sys.exit(2)


def meta(path):
    with open(path) as f:
        d = json.load(f)
    if d.get("format") != 1:
        die("meta.json has an unknown format")

    out = {}

    def put(key, value, pattern=None, allowed=None):
        if value is None or value == "":
            out[key] = ""
            return
        if not isinstance(value, str):
            die("%s is not a string" % key)
        if allowed is not None and value not in allowed:
            die("%s has the unknown value %r" % (key, value))
        if pattern is not None and not pattern.match(value):
            die("%s does not have the expected form: %r" % (key, value))
        if ".." in value.split("/"):
            die("%s contains ..: %r" % (key, value))
        out[key] = value

    def sub(name):
        v = d.get(name) or {}
        if not isinstance(v, dict):
            die("%s is not an object" % name)
        return v

    put("M_CLASS", d.get("class"), allowed=CLASSES)
    if not out["M_CLASS"]:
        die("meta.json has no class")
    put("M_STAGE", d.get("stage"), allowed=STAGES)
    put("M_REPOSITORY", d.get("repository"), re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))
    put("M_RUN_ID", d.get("run_id"), RUN_ID)
    put("M_BUILD_RUN_ID", d.get("build_run_id"), RUN_ID)
    put("M_PREFIX", d.get("prefix"), PREFIX)
    base, main, ci = sub("base"), sub("main_line"), sub("ci")
    failing, cand, snap = sub("failing"), sub("candidate"), sub("snapshot")
    put("M_SNAPSHOT", snap.get("revision"), re.compile(r"^r[0-9]+-[0-9a-f]+$"))
    put("M_SNAPSHOT_COMMIT", snap.get("commit"), SHA)
    put("M_SNAPSHOT_TARGET", snap.get("target"), re.compile(r"^[a-z0-9_-]+/[a-z0-9_-]+$"))
    put("M_MODE", base.get("mode"), allowed={"rebase", "keep"})
    put("M_FEEDS", base.get("feeds"), allowed={"snapshot", "date"})
    put("M_BASE_OLD", base.get("old"), SHA)
    put("M_BASE_NEW", base.get("new"), SHA)
    put("M_MAIN_OLD", main.get("old"), SHA)
    put("M_MAIN_NEW", main.get("new"), SHA)
    put("M_CI_OLD", ci.get("old"), SHA)
    put("M_CI_FROM", ci.get("commits_from"), SHA)
    put("M_CI_TO", ci.get("commits_to"), SHA)
    put("M_COMMIT", failing.get("commit"), SHA)
    put("M_PATCH", failing.get("patch"), PATCH)
    put("M_REVERSES", failing.get("reverses"), allowed={"yes", "no"})
    put("M_LOG", failing.get("log"), PATH)
    files = failing.get("files") or []
    if not isinstance(files, list) or len(files) > 200:
        die("failing.files is not a short list")
    for f in files:
        if not isinstance(f, str) or not PATH.match(f) or ".." in f.split("/"):
            die("failing.files has the unexpected path %r" % (f,))
    out["M_FILES"] = " ".join(files)
    put("M_CAND_NEXT", cand.get("next"), SHA)
    put("M_CAND_CI_NEXT", cand.get("ci_next"), SHA)
    put("M_CAND_BUNDLE", cand.get("bundle"), allowed={"candidate.bundle"})
    for k in sorted(out):
        print("%s=%s" % (k, shlex.quote(out[k])))


def runs(wf_path, events, repo, branch, max_age):
    data = json.load(sys.stdin)
    allowed = set(events.split(","))
    oldest = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=int(max_age))
    for r in data.get("workflow_runs", []):
        head_repo = (r.get("head_repository") or {}).get("full_name")
        created = datetime.datetime.fromisoformat(r["created_at"].replace("Z", "+00:00"))
        if (r.get("path") == wf_path and r.get("event") in allowed and
                head_repo == repo and r.get("head_branch") == branch and
                r.get("status") == "completed" and r.get("conclusion") == "failure" and
                created >= oldest and RUN_ID.match(str(r.get("id"))) and
                SHA.match(r.get("head_sha", ""))):
            print(r["id"], r["head_sha"])


def unzip(zpath, dest):
    total = 0
    with zipfile.ZipFile(zpath) as z:
        for i in z.infolist():
            name = i.filename
            if name.startswith("/") or ".." in name.split("/") or "\\" in name:
                die("the artifact holds the unsafe path %r" % name)
            # The upper bits of external_attr hold the Unix mode. A link
            # could point out of the bundle.
            if (i.external_attr >> 16) & 0o170000 == 0o120000:
                die("the artifact holds the link %r" % name)
            total += i.file_size
            if total > 512 << 20:
                die("the artifact is larger than 512 MiB unpacked")
        z.extractall(dest)


# Texts of a refused request because the subscription's limit is used up.
LIMIT = re.compile(r"hit your .*limit|usage limit|limit reached|out of usage|"
                   r"reached your .*limit|rate.?limit", re.I)


def stream(container, log_path, result_path):
    res = {"model": None, "tools": [], "mcp_servers": [], "violation": None,
           "subtype": None, "is_error": None, "num_turns": None, "text": "",
           "usage_limit": False, "resets_at": None, "cost_usd": None,
           "permission_denials": 0}
    with open(log_path, "w") as log:
        for line in sys.stdin:
            log.write(line)
            log.flush()
            try:
                ev = json.loads(line)
            except ValueError:
                if LIMIT.search(line):
                    res["usage_limit"] = True
                continue
            if not isinstance(ev, dict):
                continue
            t = ev.get("type")
            if t == "system" and ev.get("subtype") == "init":
                res["model"] = ev.get("model")
                res["tools"] = ev.get("tools") or []
                res["mcp_servers"] = ev.get("mcp_servers") or []
                mcp_tools = [x for x in res["tools"] if str(x).startswith("mcp__")]
                if res["mcp_servers"] or mcp_tools:
                    res["violation"] = "the session started with MCP servers or tools"
                    subprocess.run(["docker", "kill", container], capture_output=True)
            elif t == "rate_limit_event":
                info = ev.get("rate_limit_info") or {}
                if info.get("status") == "rejected" and info.get("overageStatus") != "allowed":
                    res["resets_at"] = info.get("resetsAt") or res["resets_at"]
            elif t == "assistant":
                err = ev.get("error")
                if err in ("rate_limit", "billing_error"):
                    res["usage_limit"] = True
            elif t == "result":
                res["subtype"] = ev.get("subtype")
                res["is_error"] = ev.get("is_error")
                res["num_turns"] = ev.get("num_turns")
                res["text"] = ev.get("result") or ""
                res["cost_usd"] = ev.get("total_cost_usd")
                res["permission_denials"] = len(ev.get("permission_denials") or [])
                if ev.get("is_error") and LIMIT.search(res["text"] + " " + " ".join(
                        str(e) for e in ev.get("errors") or [])):
                    res["usage_limit"] = True
    if res["usage_limit"] and not res["resets_at"]:
        m = re.search(r"\|(\d{10})\b", res["text"])
        if m:
            res["resets_at"] = int(m.group(1))
    with open(result_path, "w") as f:
        json.dump(res, f, indent=2)
        f.write("\n")


def main():
    if len(sys.argv) < 2:
        die(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "meta" and len(args) == 1:
        meta(*args)
    elif cmd == "runs" and len(args) == 5:
        runs(*args)
    elif cmd == "unzip" and len(args) == 2:
        unzip(*args)
    elif cmd == "stream" and len(args) == 3:
        stream(*args)
    else:
        die(__doc__)


if __name__ == "__main__":
    main()
