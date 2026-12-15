# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now: delete what merged, finished or ended, because git holds what landed. Put all state under these three sections, including state you find elsewhere in the file. Write no rules, findings or history. The handoff extension restores these comments. -->

## State

<!-- Where the target branch and each open branch stand, by commit id; which checkout holds what, and the scratch paths that hold unfinished work; and what git cannot show, such as uncommitted or unpushed work, installed versions or a pending restart. List no merged branch and no landed commit. -->

- **`next`** holds two merges:
  - `planner/NumbersByValue` (tip `46885163`).
  - `simplify/numbers` (tip `3cb7e90`), merged on top of it. The id of the newer merge commit was not recorded. Run `git log -1 next` to see it.
- `next` holds all of the fork's work, and the user chose it as the branch that collects all new work.
- The main checkout `/workspaces/zerde` is on `next`. Its working tree was clean before the last merge.
- **Checks:**
  - Passed on `3cb7e90`:
    - `zig build test`
    - `python3 tests/mutants.py --check`, which reported 983 mutants and 0 stale.
  - Not run on the merge commit itself.
  - Last run on `46885163`, not on `3cb7e90`:
    - `zig build examples`
    - `zig build transcode`
    - `zig build bench-build`
  - `signoff ready 3cb7e90 --for-merge 1fe7c58` passed.
- **Mutants:**
  - The 22 mutants on the code that `3cb7e90` changed were all killed.
  - Mutants 893, 906 and 924 hit the script's two-minute limit. Each was then confirmed by hand without that limit.
  - The full mutant set has not run since `3804098`.
- Nothing is pushed. The user said that nothing goes to upstream zerde.
- **Branches:** the only local branches are `main` and `next`. `/workspaces/.omp-wt/zerde` is a symlink to the main checkout.
- **Archived tips:** these refs keep the tips of deleted branches. Restore one with `git branch NAME refs/archive/2026-12-14/NAME`.
  - `refs/archive/2026-12-14/{docs/bench-diag-wording, feat/detailed-diagnostics, fix/library-review, omp/task/WireBuild, plan/wire-fixes}` are copies from before the history rewrite. Their work is in `next`.
  - `refs/archive/2026-12-14/test/kill-mutant-275` is a cherry-pick that a reviewed rebase replaced.
- **Local git setting:** `.git/info/exclude` now lists `__pycache__/`. Importing `tests/mutants.py` from Python makes that directory.
- **Facts about untagged unions and numbers for the downstream project (numerai).** An earlier session's facts about `.by_kind` are out of date. The user has not been sent these.
  - Select the feature with `serde.union_repr = .untagged`. The old name `.by_kind` no longer exists.
  - In JSON and CBOR, an untagged union picks a number's variant by how the number is written:
    - `2` goes to the integer variant, and `2.0` to the float variant.
    - An integer too large for the integer variant's type goes to the float variant.
    - A `usize`, `isize` or C integer variant next to a float variant is a compile error.
  - An untagged float payload writes JSON `2.0`, as serde_json and Python do.
  - A union that must treat `2` and `2.0` as one number needs a float variant and no integer variant.
  - A JSON integer field takes a whole number in any spelling, such as `2.0` or `1e2`.
  - CBOR, MessagePack, BSON, YAML and TOML integer fields still refuse floats.
  - `zerde.Value`, the pull readers and hooks still decide by how a number is written.
  - Unverified: `json.valueWriter`, `resumable.Render` and the transcoder still write a JSON float `2.0` as `2`.
- **Known limit of the merged work:** YAML writes are about 20% slower on small and medium inputs, and TOML writes 3–6% slower. The new float text causes this. The entries are in `bench/YAML.md` and `bench/TOML.md`.
- **Scratch:** all of it can be deleted except `tmp/bench/focus/`, which holds the raw output for step 2.
  - `/workspaces/zerde/tmp/verify/` holds finished benchmark outputs and mutant logs.
  - `/workspaces/zerde/tmp/spikes/` holds the finished prior-art spikes:
    - `serde/`, in Rust (`cargo run -q --offline`)
    - `go/`
    - `review/`
    - `shape-numbers_test.zig` and `zon_std.zig`
  - `/workspaces/zerde/tmp/simplify/` holds the simplify pass's diffs and mutant logs.
  - `/workspaces/zerde/tmp/simplify-review/` holds the reviewer's `probe.zig` for the parseInt premise.
- **Signoff tools:**
  - `mcp__engineering_signoff_ready` works.
  - `mcp__engineering_signoff_verify` fails, because the project has no `.omp/signoff.json`. Record checks with this command instead: `bun /home/jake/.omp/plugins/cache/plugins/omp-marketplace___engineering___0.31.0/bin/signoff.ts run COMMIT checks -- sh -c '...'`.
  - A reviewer's premise needs its `check` recorded with `signoff.ts run COMMIT P1 -- …` before `ready` passes.
- **Stray file:** a reviewer left `/workspaces/.omp-wt/review-test.log`. omp refuses to let agents delete it. The user can run `rm /workspaces/.omp-wt/review-test.log`.
- **Not run, by the user's choice:** the big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu` but has never run. The user chose not to run it under qemu.
- **Busy machine:** another project's jobs (`numerai`) often load it.
  - Before a benchmark, check the per-core load from `/proc/stat`, and pin the run to an idle core with `taskset`.
  - Under load, `tests/mutants.py` can hit its two-minute limit and report `KILLED timeout`, which is not a real kill. Confirm such a mutant by hand: apply it, then run `zig build test` without a time limit.
- **omp task list (unverified):** a planner revived with a `write` to `agent://ID` did not appear in the task list, though `proc://` showed it running. This looks like an omp display bug. The user has not reported it.

## Next steps

<!-- The open steps in order, each with the command or file that starts it. Each request of the user that is not done is a step; keep it until it is done. A step that waits on the user or on an event names what it waits for. A step the user asked for or approved restates what they approved without quoting them; that line records the scope and is not the approval. Mark a claim nobody checked as unverified, and a fix nobody showed to work as a proposal. -->

1. **Give the user the facts about untagged unions and numbers for the downstream project.** The list is in State. Committed text names no downstream project.
2. **Deferred by the user: BSON large parse.**
   - zerde may be a few percent slower. Raw medians were 73.0 ms on the old commit and 76.1 ms on the new one, and the ranges overlap.
   - The suspected cause is `typed.readIntOf` (`anyerror!T`), which replaced the inline int read. This is unverified.
   - Measure that read directly instead of running more full rounds. A full `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast` takes about 16 minutes.
   - Get ratios from the earlier raw output with `python3 tmp/bench/normalized.py tmp/bench/focus`.

## Running

<!-- Each running job, agent, service and watcher, with its name, host, how to check it and the path of its output. -->

none
