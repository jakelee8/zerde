# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now: delete what merged, finished or ended, because git holds what landed. Put all state under these three sections, including state you find elsewhere in the file. Write no rules, findings or history. The handoff extension restores these comments. -->

## State

<!-- Where the target branch and each open branch stand, by commit id; which checkout holds what, and the scratch paths that hold unfinished work; and what git cannot show, such as uncommitted or unpushed work, installed versions or a pending restart. List no merged branch and no landed commit. -->

- **`next`** is at `3f0964c`. It holds all of the fork's work, and the user chose it as the branch that collects all new work.
  - The main checkout `/workspaces/zerde` is on `next`. Its working tree is clean.
  - On the same tree, `zig build test` passes and `python3 tests/mutants.py --check` reports 925 mutants and 0 stale. Every mutant in the last full run is killed.
  - `next` is 222 commits ahead of `origin/main`. Nothing is pushed.
- **Branches:** the only local branches are `main` and `next`. The only worktree is the main checkout. `/workspaces/.omp-wt/zerde` is a symlink to the main checkout.
- **Archived tips:** these refs keep the tips of deleted branches. Restore one with `git branch NAME refs/archive/2026-12-14/NAME`.
  - `refs/archive/2026-12-14/{docs/bench-diag-wording, feat/detailed-diagnostics, fix/library-review, omp/task/WireBuild, plan/wire-fixes}` are copies from before the history rewrite. Their work is in `next`.
  - `refs/archive/2026-12-14/test/kill-mutant-275` is a cherry-pick that a reviewed rebase replaced.
- **Facts about the by-kind feature for the downstream project.** The user has not been sent these.
  - Select the feature with `serde.union_repr = .by_kind`.
  - A number reads as an integer or a float by its written form, not by its value.
  - A by-kind float payload writes JSON `2.0`.
  - Untyped paths (`resumable.Render`, `zerde.Value`, `json.valueWriter`, the transcoder) write a float `2.0` as `2`. This limit is documented, not fixed.
- **Scratch:**
  - `/workspaces/zerde/tmp/verify/` holds finished benchmark outputs and mutant logs (`rerun/` holds the by-kind rerun). It can be deleted.
  - `/workspaces/zerde/tmp/spikes/shape-numbers_test.zig` is a scratch spike.
- **Signoff tools:** `mcp__engineering_signoff_ready` works. `mcp__engineering_signoff_verify` fails, because the project has no `.omp/signoff.json`. Record checks with `bun /home/jake/.omp/plugins/cache/plugins/omp-marketplace___engineering___0.31.0/bin/signoff.ts run COMMIT checks -- sh -c '...'`.
- **Stray file:** a reviewer left `/workspaces/.omp-wt/review-test.log`. omp refuses to let agents delete it. The user can run `rm /workspaces/.omp-wt/review-test.log`.
- **Not run, by the user's choice:** the big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu` but has never run. The user chose not to run it under qemu.
- **Busy machine:** another project's jobs (`numerai`) often load it. Before a benchmark, check the per-core load from `/proc/stat` and pin the run with `taskset` to an idle core.
- **omp task list:** a planner that was revived with a `write` to `agent://ID` did not show in the task list, while `proc://` showed it running. It looks like an omp display bug. This is unverified, and the user has not reported it.

## Next steps

<!-- The open steps in order, each with the command or file that starts it. Each request of the user that is not done is a step; keep it until it is done. A step that waits on the user or on an event names what it waits for. A step the user asked for or approved restates what they approved without quoting them; that line records the scope and is not the approval. Mark a claim nobody checked as unverified, and a fix nobody showed to work as a proposal. -->

1. **Give the user the by-kind facts for the downstream project.** The list is in State. Committed text names no downstream project.
2. **Deferred by the user: BSON large parse.**
   - zerde may be a few percent slower. Raw medians were 73.0 ms on the old commit and 76.1 ms on the new one, and the ranges overlap.
   - The suspected cause is `typed.readIntOf` (`anyerror!T`), which replaced the inline int read. This is unverified.
   - Measure that read directly instead of running more full rounds. A full `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast` takes about 16 minutes.
   - The earlier raw output is in `tmp/bench/focus/`. Get ratios with `python3 tmp/bench/normalized.py tmp/bench/focus`.

## Running

<!-- Each running job, agent, service and watcher, with its name, host, how to check it and the path of its output. -->

none
