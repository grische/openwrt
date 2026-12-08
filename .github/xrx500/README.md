# xRX500 release build

`.github/workflows/xrx500.yml` builds OpenWrt for the Intel MIPS xRX500 target
(AVM FRITZ!Box 7560, 7580, 7583 VDSL, 7590, 7590 AX and 7590 AX v2). A run
produces the images for all six boards, every kernel module, the SDK, the
ImageBuilder and every package of the base, packages, luci, routing, telephony
and video feeds, all signed with one key.

The workflow only starts by dispatch. The weekly update starts it on each
candidate, as described under "Keeping the branch current".

```sh
gh workflow run xrx500.yml -R grische/openwrt --ref intel-mips-xrx500-ci
```

The packages have to come from this build. This tree builds without MIPS16,
while upstream's `mips_24kc` packages use it, so those die with a bus error on
these boards.

## Repository settings

| Kind                            | Name              | Value                                                    |
| ------------------------------- | ----------------- | -------------------------------------------------------- |
| Environment                     | `xrx500-sign`     | Deployment branches `intel-mips-xrx500-ci` and `intel-mips-xrx500-ci-next` only |
| Secret of `xrx500-sign`         | `XRX500_APK_KEY`  | The apk signing key, a PEM-encoded P-256 private key     |
| Variable                        | `XRX500_REPO_URL` | The URL the download tree is served from, e.g. `https://example.org/xrx500/snapshots` |
| Variable                        | `XRX500_SHARDS`   | Optional. The number of package jobs, 20 by default      |

A run fails in its first minute if the key or the URL is missing.

The two jobs that sign run in the environment `xrx500-sign`, so only the CI
branches get the key. The key must not also exist as a repository secret,
because every branch could read that. A dispatch with `throwaway_key` builds
any other branch, such as an AI candidate. It skips the environment and signs
with a key made for that run. Its run name ends in "with a throwaway key", and
the promotion never promotes such a run.

Create the key once and keep a copy somewhere safe. Every image trusts exactly
this key, so a new key means users have to reflash or install the new public
key by hand.

```sh
openssl ecparam -name prime256v1 -genkey -noout -out xrx500-apk-key.pem
gh secret set XRX500_APK_KEY -R grische/openwrt --env xrx500-sign < xrx500-apk-key.pem
gh variable set XRX500_REPO_URL -R grische/openwrt --body https://example.org/xrx500/snapshots
```

`XRX500_REPO_URL` becomes `CONFIG_VERSION_REPO`, so it is baked into the images.
They fetch packages from `<url>/targets/intel-mips/xrx500/packages/` and
`<url>/packages/mips_24kc/<feed>/`, the same layout as downloads.openwrt.org.

## How a run is split

1. **target** builds the host tools, the toolchain, the kernel, all kernel
   modules (`CONFIG_ALL_KMODS`), the target-specific packages
   (`CONFIG_ALL_NONSHARED`), the images, the SDK and the ImageBuilder. It also
   splits the shared packages into shards with `scripts/plan-shards.py`.
2. **packages** builds one shard per job in the SDK. Each shard installs every
   feed and selects its own packages. It also selects every package of each
   source these need at build time or at runtime, because the build of a source
   can depend on which of its packages are selected. A full build selects them
   all as well. libpcap only supports remote capture if rpcapd is selected, for
   example, and the variants of libwebsockets install the same library. Kconfig
   adds the rest, such as hidden packages. The SDK turns every package the
   target job built into a default, so a shard drops those defaults first. Only
   the kernel's own modules keep theirs, because nothing else defines them in
   the SDK. The shard then turns off every other package that is on but not in
   its list, while package options keep their defaults. Every shard rebuilds
   the dependencies of its packages, so the planner packs packages that share
   expensive builds (Rust, Go, Python and so on) into the same shard. OpenWrt's
   source mirror sometimes fails for a while, so a failed source download gets
   three more attempts after growing pauses. A source that still fails is
   listed as failed to download. A shard stops after 300 minutes so that what
   it built is still uploaded, and the run summary names any shard that ran out
   of time. `shard.config` holds settings that every shard applies on top of
   the target configuration. It turns off Mesa's LLVM drivers, because LLVM
   alone takes about four hours of a runner and these boards have no GPU. It
   also turns off two Vulkan drivers that would pull in Mesa's Vulkan build
   regardless. It also lists hidden symbols that depend on disabled settings,
   so the planner does not select their build dependencies. Each shard checks
   after `defconfig` that these settings are still disabled.
3. **assemble** merges everything, indexes and signs every feed, and fails
   unless `apk verify` accepts each index with the public key. Most packages
   arrive from several jobs, and their build options can depend on what else
   their job selected. A package that a board's image holds comes from the
   target job, because the images were built with it. The rootfs tarball of
   each board lists these packages. Any other package comes from the shard
   that owns its source, because that shard selects all of the source's
   packages. The target job only selects what the images and the kernel
   modules need, so its copy of tc-tiny lacks libmnl, for example. After the
   upload assemble unpacks the ImageBuilder, points it at the assembled tree
   and builds an image with LuCI for every board, as a user would.

The target job takes about three hours and the shards up to five and a half
more. Packages that fail to build do not fail the run. The summary of the
assemble job lists them by job, including failed host builds.

## Output

| Artifact                                     | Contents                                                     |
| -------------------------------------------- | ------------------------------------------------------------ |
| `openwrt-<rev>-intel-mips-xrx500-targets`    | `targets/intel-mips/xrx500/` with the images, `packages/` (kernel modules and target packages), the SDK, the ImageBuilder, `profiles.json` and `sha256sums` |
| `openwrt-<rev>-intel-mips-xrx500-packages`   | `packages/mips_24kc/<feed>/` for every feed                   |
| `openwrt-<rev>-intel-mips-xrx500-report`     | `failed.txt`, `packages.tsv` with the file, job, name and source of each feed package, `weights.tsv` and `public-key.pem`, not meant for hosting |

The first two unpack side by side into the directory `XRX500_REPO_URL` points
at. Replace the previous tree rather than merging into it, or packages from
older runs pile up next to the index.

```sh
gh run download <run-id> -R grische/openwrt -p 'openwrt-*-targets' -p 'openwrt-*-packages' -D dl
rsync -a --delete dl/*-targets/targets/ host:/srv/xrx500/snapshots/targets/
rsync -a --delete dl/*-packages/packages/ host:/srv/xrx500/snapshots/packages/
```

Artifacts expire after the repository's retention period, 90 days by default.

## Shard weights

Without measurements the planner estimates build times from a short list of
known heavy sources. Every run measures the real CPU time of each build step
and the report artifact carries the result as `weights.tsv`. A promotion
uploads it to the release `xrx500-latest`, and the next update puts it into its
pin commit as `.github/xrx500/weights.tsv`. The next plan then balances the
shards on measured times. Sources a run did not reach keep their estimate. A
promotion never takes a run with timed-out shards, so a hand-copied file from
such a run is the only way to get its partial measurements into the plan.
The planner divides CPU time by 3.3, the number of CPUs a 4-core runner kept
busy on average in the first measured run.

## Keeping the branch current

The branches are updated once a week without help. AI only comes in when a
deterministic step fails, and its fixes never reach the branches without a
review.

| Branch                       | Role                                                                    |
| ---------------------------- | ----------------------------------------------------------------------- |
| `intel-mips-xrx500`          | The main line: the target and its fixes on an upstream commit           |
| `intel-mips-xrx500-ci`       | The main line, the CI commits and the pin commit of the last promoted build |
| `intel-mips-xrx500-next`     | The main line of the current candidate                                  |
| `intel-mips-xrx500-ci-next`  | The CI branch of the current candidate, which `xrx500.yml` builds       |
| `xrx500-ai/<run-id>`         | A proposed fix for the failure of run `<run-id>`, never promoted        |

Every name can take the prefix `test/`. The test pair then runs the whole cycle
without touching the real branches.

### The cycle

1. `xrx500-update.yml` on the default branch runs on Mondays at 03:37 UTC, or
   by dispatch. Its `check` job checks out the scripts of this branch and
   does the following.
   - It stops if a build of `intel-mips-xrx500-ci-next` or a promotion is
     still running.
   - `rebase-lines.sh main` checks the pin commit, chooses the base and
     rebases the main line onto it.
   - It stops if the last promotion already built this main line and CI
     branch on the same base. It also stops if an AI candidate is open for the
     same base and main line.
   - `check-kernel-patches.sh` applies the kernel patches in OpenWrt's tools
     container.
   - `rebase-lines.sh ci` rebases the CI commits, pins the feeds and writes
     the new pin commit.
   - `configure-target.sh` checks `config.seed` with the candidate's feeds.
   - The candidate leaves the job as a git bundle.
2. Its `push` job pushes the candidate to `intel-mips-xrx500-next` and
   `intel-mips-xrx500-ci-next`. It records the candidate in the artifact
   `xrx500-pending` and starts `xrx500.yml` on `intel-mips-xrx500-ci-next`.
3. When that build completes, `xrx500-promote.yml` checks it with
   `promote-check.sh`. If all checks pass, it pushes the candidate to
   `intel-mips-xrx500` and `intel-mips-xrx500-ci` in one atomic push. It then
   updates the release `xrx500-latest`.

A run without changes builds nothing.

### Choosing the base

The old base is the merge base of `intel-mips-xrx500` and upstream `main`. The
latest snapshot is the one of `lantiq/xrx200` on downloads.openwrt.org. Its
`version.buildinfo` names the upstream commit it was built from.

- If the old base is an ancestor of the snapshot's commit, the main line moves
  onto the snapshot's commit. The feeds are pinned to the ones in the
  snapshot's `feeds.buildinfo`.
- If the old base is the snapshot's commit, the main line stays and the feeds
  are the snapshot's.
- Otherwise the main line stays on its base, for example after it was rebased
  onto a newer upstream commit by hand. The feeds are pinned to their last
  commits before the date of that base.

The run summary lists the main-line commits that the rebase dropped because
upstream already has them. The rebase uses no rerere cache and never squashes
`fixup!` commits.

### The pin commit

The top commit of `intel-mips-xrx500-ci` is the pin commit. Every update
writes a new one and drops the old one. It changes only `feeds.conf` and
`weights.tsv`, and it ends in these trailers.

```
Snapshot: r38534-ce245c8739
Main-line: <the main-line commit the CI commits sit on>
Prev-ci: <the CI branch this one replaced>
Candidate: update
```

The CI commits are therefore `Main-line..pin^`. A tip without these trailers,
with a `Main-line` that is not its ancestor or with other changes fails the
update with the class `no-pin`. That happens after the CI branch was rewritten
by hand. Write a new pin commit on top of the rewritten branch in a clean
checkout, then push it.

```sh
export XRX500_MAIN=origin/intel-mips-xrx500 XRX500_CI=origin/intel-mips-xrx500-ci
export XRX500_CI_COMMITS=origin/intel-mips-xrx500..<tip-of-the-ci-commits>
.github/xrx500/scripts/rebase-lines.sh main /tmp/pin
.github/xrx500/scripts/rebase-lines.sh ci /tmp/pin
```

### The kernel patch check

`check-kernel-patches.sh` runs `make target/linux/prepare V=s` for this target
in `ghcr.io/openwrt/tools`, as upstream's kernel patch check does. The make
target applies the patches with `patch -f -p1`, so offsets and fuzz pass
exactly as in the build. If a patch fails, a second run stops in front of it
and applies it in reverse without fuzz. If that works and the main line added
or changed the patch, the kernel already contains it. The check then deletes
the patch and runs again. The update commits each deletion on the main line
with the kernel version in its message. Every other failure fails the update.

### Failures

A failed update or promotion uploads a failure bundle, the artifact
`xrx500-failure` of its run. It also opens or updates one issue with the label
`xrx500-update`. The issue only reports. Nothing reads it back, and it is
locked to collaborators.

| Class                | Cause                                                       | Handling |
| -------------------- | ----------------------------------------------------------- | -------- |
| `rebase-conflict`    | A main-line or CI commit does not apply on the new base     | AI fix   |
| `kernel-patch`       | A kernel patch fails and the kernel does not contain it     | AI fix   |
| `config-seed`        | A line of `config.seed` does not survive `make defconfig`   | AI fix   |
| `build`              | A job of the build failed, or the build used another key    | AI fix   |
| `package-regression` | A target package failed to build or download | Inspect the target build logs. |
| `lease`              | A branch moved between the candidate and the push           | Run again |
| `no-pin`             | The tip of the CI branch is not a valid pin commit          | Human    |
| `transient`          | A download, a full disk, a time limit or a lost runner      | Run again once |

The bundle holds these files.

| File               | Contents |
| ------------------ | -------- |
| `meta.json`        | What failed and on which state, described below |
| `summary.md`       | The same for people, also the issue text |
| `logs/`            | The state directories of the jobs: `state/` of `rebase-lines.sh` with the conflict diff, `gate/` of the kernel patch check with the failing patch and its rejects, `config/`, or the build's report and failed job logs |
| `candidate.bundle` | The candidate branches as far as the run built them, if any: `refs/xrx500/next` and `refs/xrx500/ci-next`. Its prerequisites are the old main line and CI branch. |

`meta.json` has the format 1 and these keys. A value the run did not reach is
`null`.

| Key | Meaning |
| --- | ------- |
| `class`, `stage`, `message` | The class above, the step that failed and one sentence |
| `repository`, `workflow`, `run_id`, `run_attempt` | The failed run |
| `build_run_id` | For a failed promotion, the build it checked |
| `prefix` | `""` or `"test/"` |
| `snapshot.revision`, `snapshot.commit`, `snapshot.target` | The snapshot |
| `base.old`, `base.new`, `base.mode`, `base.feeds` | The bases, `rebase` or `keep`, and `snapshot` or `date` |
| `main_line.old`, `main_line.new` | The main line before and after the rebase |
| `ci.old`, `ci.new`, `ci.commits_from`, `ci.commits_to` | The CI branch before and after, and the range of the CI commits |
| `failing.commit`, `failing.files` | The commit that did not apply and its conflicting files |
| `failing.patch`, `failing.reverses` | The kernel patch that failed, and `yes` or `no` for its reverse |
| `failing.log`, `failing.jobs` | The log, relative to `logs/`, and the failed jobs of a build |
| `candidate.bundle`, `candidate.next`, `candidate.ci_next` | The bundle file and the candidate's commits |

An AI fix goes to a branch `xrx500-ai/<run-id>`, where `<run-id>` is the run
of the failure bundle. While such a branch exists for the same base and main
line, the weekly update skips. A build of that branch uses a throwaway key and
is never promoted.

### The AI fix

`agent/xrx500-ai.sh` handles the failures on a local machine, not on GitHub.
A fix of a kernel patch or a build needs a tree with its tools built, the
shared download folder and enough time to check the result. A GitHub runner
starts from nothing and stops after six hours. A systemd user timer starts
the wrapper every hour. The wrapper is deterministic. Only the step in the
middle is an AI agent, and its result counts only after the wrapper has
checked it.

1. **Find the failures.** The wrapper lists the failed runs of
   `xrx500-update.yml` and `xrx500-promote.yml` of the last 14 days through
   `gh api`. It takes a run only if its workflow file is the expected one,
   its event is the cron, a dispatch or the build's completion, it ran in
   this repository on the default branch, and its head commit is on the
   default branch. It downloads only the artifact `xrx500-failure`. It never
   reads the text of the issue. Each run is handled once. The directory
   `~/.local/state/xrx500-ai/runs/` records which.
2. **Choose by class.**

   | Class | Handling |
   | ----- | -------- |
   | `rebase-conflict`, `kernel-patch`, `config-seed`, `build` | The agent |
   | `transient` | One rerun: the update is dispatched again, or the failed jobs of the build run again |
   | `lease` | Nothing. The next update starts again. |
   | `no-pin` | Nothing. A human writes a pin commit. |
   | `package-regression` | `diagnosis.json` in the run directory, without the agent |

3. **Count the attempts.** The agent runs at most twice for the same base,
   main line and class. A third failure is left to a human. A run that hits
   the subscription's usage limit does not count. The wrapper then waits
   until the limit resets and exits with 75, and the next start of the timer
   tries again.
4. **Take the lock.** Every unattended agent of this user takes the lock
   `$XDG_RUNTIME_DIR/claude-agent.lock` with `flock`, the sashiko reviews
   included. So only one of them uses the subscription at a time. The timer
   gives up while another agent holds the lock and tries again an hour
   later. `--wait` waits instead.
5. **Prepare the tree.** The wrapper keeps a bare repository of its own,
   `~/.cache/xrx500-ai/repo.git`, which only it writes to. Each run gets a
   new clone that borrows its objects. The agent starts from a commit that
   depends on the class.

   | Class | Starting commit | A fix may target |
   | ----- | --------------- | ---------------- |
   | `kernel-patch` | The rebased main line from the bundle, plus the patches the check already dropped | The main line |
   | `rebase-conflict` | The line rebased onto the new base by the wrapper. Where a commit conflicts, the new base's side of each conflicting hunk wins, so that commit loses part of its change. | The rebased line |
   | `config-seed` | The candidate CI branch from the bundle | The CI commits |
   | `build` | The CI branch that the build built | The main line and the CI commits |

6. **Run the agent.** The agent follows `AGENT.md`, which the wrapper
   appends to its system prompt. It adds `fixup!` or `amend!` commits and
   writes notes. It runs in the container described below, for at most four
   hours and 300 turns.
7. **Check the result.** git in a container without network writes the new
   commits into a bundle, which the wrapper fetches into its repository.
   `agent/validate-fix.py` then checks them there.
   - The result descends from the starting commit, without merges.
   - Every commit is a `fixup!` or `amend!` of exactly one commit that the
     table above allows.
   - Every commit has one `Assisted-by: Claude:<model-id>` trailer with the
     model that ran, and one `Fix-class:` trailer with the class. It has no
     `Signed-off-by`.
   - Every changed file is a regular file that its target commit already
     changes. The class limits the files further: `kernel-patch` only
     allows the patches of `patches-6.18` and the failing patch,
     `config-seed` only `config.seed`, and `build` only
     `target/linux/intel-mips/`, `package/`, `config.seed` and
     `shard.config`. No other file under `.github/` may change.

   A rejected fix stays in the run directory and is not pushed.
8. **Publish it.** The wrapper puts the CI commits and a new pin commit on
   top of a fixed main line. The pin commit ends in `Candidate: ai`, so the
   update would never take that branch as its CI branch. The wrapper pushes
   the result to `xrx500-ai/<run-id>` with its own credentials, starts
   `xrx500.yml` there with `throwaway_key`, and comments on the failure
   issue with the branch, the commits and the agent's notes.

The maintainer reviews the commits on `xrx500-ai/<run-id>`. A changed kernel
patch also needs a RAM boot of a FRITZ!Box 7560 or 7590 over serial. The
maintainer then moves the commits onto the main line, adds a sign-off and
squashes them there by hand. Then the AI branch is deleted. The next update
builds the result with the real key and promotes it as usual.

#### Isolation

The agent and every command it runs live in a container of the image that
`agent/Dockerfile` builds. That is `ghcr.io/openwrt/tools` with clang and
LLVM added. The container sees only these paths.

| Path | Access |
| ---- | ------ |
| `/work`, the run's clone | read and write |
| `/bundle`, the failure bundle | read-only |
| `/agent/scripts`, the scripts of this checkout | read-only |
| `/dl`, the download folder | read-only |
| `/out` for the notes, and an empty `HOME` and Claude configuration | read and write |
| The object directories that the clone borrows | read-only |
| The Nix store paths of the `claude` binary | read-only |

The agent runs `claude -p` with a dedicated configuration directory that
starts empty. It has no MCP servers (`--strict-mcp-config` with an empty
list, and the claude.ai connectors turned off), no `CLAUDE.md`, no memory,
no hooks and no settings from the tree. Only the tools Bash, Read, Edit,
Write, Glob and Grep exist, and `--permission-mode dontAsk` refuses anything
else. If the session reports an MCP server or tool after all, the wrapper
stops it and discards the run. The push, the build and the comment happen
outside the container with this user's credentials. The agent's commits are
read only through a bundle, because git would run commands from the clone's
configuration, which the agent controls.

This protects the lab's power switches and serial consoles, the GitHub
token, the SSH keys, the user's Claude configuration and the rest of the
home directory. The agent cannot push or reach the issue.

It does not protect these.

- The subscription's OAuth token is visible to the agent. It is in the
  container's environment, because Claude Code needs it there. Use a token
  made with `claude setup-token` for this purpose only, so that it can be
  revoked on its own. Do not copy `.credentials.json`, which also holds the
  refresh token and the tokens of MCP servers.
- The container has full network access, because the API, the feeds and
  kernel.org need it. The agent could send the token or what it reads to
  any host. It reads only public sources and the objects of the reference
  clone, if one is set.
- The agent runs as root inside the container. With rootless Docker that is
  this user's UID outside, limited to the mounted paths.
- The check covers the shape of the commits, not their content. A commit
  that passes may still be wrong or malicious within the allowed files. The
  throwaway key and the review protect the releases, not the check.

Claude Code's own sandbox was not chosen. It confines only the commands of
the Bash tool, while Read and Edit would still see the whole home directory.
Running `claude` on the host with an empty configuration directory has the
same gap.

#### Installing

The steps run once on the machine of the AI fix. Nothing in them changes
GitHub.

1. Check out the CI branch where it stays, for example with
   `git worktree add --detach ~/xrx500-ai/ci origin/intel-mips-xrx500-ci`.
   The timer runs the wrapper from there. Update the checkout by hand after
   a review, never automatically.
2. Create a token with `claude setup-token` and store it in
   `~/.config/xrx500-ai/oauth-token` with mode 600.
3. Copy `agent/xrx500-ai.conf.example` to `~/.config/xrx500-ai/config` and
   set at least `XRX500_AI_REPOSITORY`. `XRX500_AI_DL` and
   `XRX500_AI_REFERENCE` save downloads.
4. Make sure `gh` is logged in and that `git push` to `XRX500_AI_PUSH_URL`
   works without a prompt from a systemd unit.
5. Build the image with `docker build -t xrx500-ai:latest
   ~/xrx500-ai/ci/.github/xrx500/agent`. The wrapper also builds it when it
   is missing.
6. Copy `agent/systemd/xrx500-ai.service` and `xrx500-ai.timer` to
   `~/.config/systemd/user/`, replace `@CHECKOUT@` with the checkout, and
   check `PATH` and `DOCKER_HOST` in the service.
7. Run `systemctl --user daemon-reload` and `systemctl --user enable --now
   xrx500-ai.timer`. `loginctl enable-linger` keeps the timer running
   without a login session.

A run's files are in `~/.cache/xrx500-ai/runs/<run-id>/`. `decision.json`
says what happened. `attempt-<n>/log/` holds the agent's session as
`agent.jsonl`, the validation and the assembly, and `attempt-<n>/out/notes.md`
holds its notes. To handle a run again, delete its file in
`~/.local/state/xrx500-ai/runs/`.

`--local` handles a bundle on disk without GitHub. It skips the push, the
build and the comment, and writes what it would do into the run directory.

```sh
.github/xrx500/agent/xrx500-ai.sh --local handle <bundle-dir> <run-id>
```

### Promotion

`promote-check.sh` only promotes a build that passes all of these checks.
The promotion workflow takes its scripts from the currently promoted CI
branch of the branch pair, not from the unpromoted candidate.

- It is a dispatched run of `xrx500.yml` on `intel-mips-xrx500-ci-next`, and
  its head commit is the one a successful update recorded in
  `xrx500-pending`.
- The branch still points to that commit.
- Every job succeeded, the package shards included, and no shard ran out of
  time.
- The target job completed its image checks, and assembly completed both
  signed-feed verification and the ImageBuilder smoke tests.
- Its public key equals the one of the last promoted build.
- No package in the target job failed to build or download. Package shard
  failures and changes since the last promotion remain in the comparison
  report but do not block images that pass these checks. Optional packages
  installed later may therefore be missing from the new feeds.

The push then moves both branches with `--atomic` and a lease on each. The
lease names the commit the update saw, so a branch that moved since then
stops the push with the class `lease`.

A build can also be promoted by hand, for example after a rerun of a failed
job. The same checks apply.

```sh
gh workflow run xrx500-promote.yml -R grische/openwrt -f run_id=<run-id>
```

### Publishing

The release `xrx500-latest` holds the state of the last promotion.

| Asset            | Contents |
| ---------------- | -------- |
| `latest.json`    | The promoted build |
| `failed.txt`, `packages.tsv`, `public-key.pem` | The baseline for the next promotion |
| `weights.tsv`    | The build times for the next pin commit |

```json
{
  "run_id": 1234567890,
  "revision": "r38534+22-8be31bcd7a",
  "snapshot": "r38534-ce245c8739",
  "main_line": "<sha>",
  "ci_sha": "<sha>",
  "promoted_at": "2026-11-30T09:12:00Z",
  "base": "<sha>",
  "update_run_id": 1234567800
}
```

freifunkMUC's daily job reads `latest.json`. When `run_id` changed, it runs
`xrx500-downloader <run_id>`. The baseline lives in the release, so it does
not expire with the artifacts.

### Settings for the automation

| Kind                       | Name                     | Value |
| -------------------------- | ------------------------ | ----- |
| Environment                | `xrx500-push`            | Deployment branch: the default branch only |
| Variable                   | `XRX500_APP_CLIENT_ID`   | The client ID of a GitHub App with read and write access to contents, workflows and actions, installed on this repository |
| Secret of `xrx500-push`    | `XRX500_APP_PRIVATE_KEY` | The private key of that App |
| Secret of `xrx500-push`    | `XRX500_PUSH_TOKEN`      | Instead of the App: a fine-grained personal access token with the same access |

The push needs this token, because the `GITHUB_TOKEN` cannot push commits that
change `.github/workflows/`. A build that the `GITHUB_TOKEN` starts would not
start the promotion either.

- Rulesets limit updates of `intel-mips-xrx500`, `intel-mips-xrx500-ci`,
  `intel-mips-xrx500-next`, `intel-mips-xrx500-ci-next` and the tag
  `xrx500-latest` to the App, with the user as bypass.
- Upstream's `kernel.yml`, `packages.yml`, `tools.yml`, `toolchain.yml` and
  `push-containers.yml` are disabled in this fork with `gh workflow disable`.
- Scheduled workflows are enabled in this fork. Each promotion enables
  `xrx500-update.yml` again, because GitHub disables a scheduled workflow
  after 60 days without activity.

For the test pair, create `test/intel-mips-xrx500` and
`test/intel-mips-xrx500-ci` from the real branches. Allow
`test/intel-mips-xrx500-ci-next` in the deployment branches of `xrx500-sign`
for the duration of the test. Then start the update with the pair `test`.

```sh
gh workflow run xrx500-update.yml -R grische/openwrt -f pair=test
```

### By hand

The scripts also run in a local clone. `rebase-lines.sh` and
`check-kernel-patches.sh` describe their environment variables. A cycle
without the GitHub API, in a clone with `origin` and full history:

```sh
XRX500_GATE_IMAGE=ghcr.io/openwrt/tools:latest \
	.github/xrx500/scripts/update-check.sh . /tmp/update
```

One of the commits changes something outside `.github/xrx500/`. It drops
`DEFAULT := n` from the boards in `target/linux/intel-mips/image/seale.mk`,
because the ImageBuilder refuses to build a board that is off by default.

## Files

| File                          | Purpose                                                            |
| ----------------------------- | ------------------------------------------------------------------ |
| `config.seed`                 | The target build's configuration, checked line by line after `make defconfig` |
| `feeds.conf`                  | The feeds, pinned to commits                                       |
| `shard.config`                | Settings every package shard applies on top of the target's        |
| `weights.tsv`                 | Optional. Measured build times for the shard plan                  |
| `scripts/prepare-runner.sh`   | Frees disk space and installs the build dependencies               |
| `scripts/setup-key.sh`        | Installs the signing key where the build expects it                |
| `scripts/configure-target.sh` | Writes and checks the target `.config`                             |
| `scripts/plan-shards.py`      | Splits the shared packages into shards                             |
| `scripts/build-shard.sh`      | Builds one shard in the SDK                                        |
| `scripts/collect-weights.py`  | Turns the shards' build times into `weights.tsv`                   |
| `scripts/check-images.sh`     | Fails unless every board has all of its images                     |
| `scripts/assemble.sh`         | Merges, indexes, signs and verifies the download tree              |
| `scripts/pick-packages.py`    | Picks the copy of every package that goes into the feeds           |
| `scripts/ib-smoke.sh`         | Builds every board in the ImageBuilder against the assembled tree  |
| `scripts/report-errors.sh`    | Prints the logs of failed packages                                 |
| `scripts/update-feeds.sh`     | Re-pins `feeds.conf`                                               |
| `scripts/rebase-lines.sh`     | Chooses the base, rebases both lines and writes the pin commit     |
| `scripts/check-kernel-patches.sh` | Applies the kernel patches and drops those the kernel contains |
| `scripts/update-check.sh`     | Runs the check job of the weekly update                            |
| `scripts/push-refs.sh`        | Pushes several branches atomically, each with a lease              |
| `scripts/promote-check.sh`    | Decides whether a build is promoted                                |
| `scripts/compare-packages.py` | Compares a build's packages with the last promoted build's         |
| `scripts/failure-bundle.sh`   | Writes the failure bundle                                          |
| `scripts/report-issue.sh`     | Opens or updates the failure issue                                 |
| `AGENT.md`                    | The runbook of the AI agent                                        |
| `agent/xrx500-ai.sh`          | Handles failed updates on the local machine, with the agent where needed |
| `agent/validate-fix.py`       | Checks the agent's commits before anything is pushed               |
| `agent/helper.py`             | Parses meta.json, the runs listing, the artifact and the agent's output |
| `agent/Dockerfile`            | The agent's container                                              |
| `agent/xrx500-ai.conf.example` | The settings of the wrapper                                       |
| `agent/systemd/`              | The user unit and the hourly timer of the wrapper                  |
