# Automation

This is the default branch of this fork. It holds only the workflows that
GitHub runs from the default branch: scheduled workflows and those started
by `workflow_run`. Their logic lives on the branches they work on.

`master` mirrors upstream OpenWrt unchanged.

| Workflow | Starts | Logic and documentation |
| --- | --- | --- |
| `xrx500-update.yml` | Mondays at 03:37 UTC, or by dispatch | `.github/xrx500` on `intel-mips-xrx500-ci` |
| `xrx500-promote.yml` | After each run of the xRX500 release build, or by dispatch | `.github/xrx500` on `intel-mips-xrx500-ci` |
