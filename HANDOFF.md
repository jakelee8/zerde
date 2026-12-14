# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now: delete what merged, finished or ended, because git holds what landed. Put all state under these three sections, including state you find elsewhere in the file. Write no rules, findings or history. The handoff extension restores these comments. -->

## State

<!-- Where the target branch and each open branch stand, by commit id; which checkout holds what, and the scratch paths that hold unfinished work; and what git cannot show, such as uncommitted or unpushed work, installed versions or a pending restart. List no merged branch and no landed commit. -->

- **`next`** is at `423497a`. It holds all of the fork's work:
  - `feat/cbor-profile-options` (`a532cb2`).
  - `fix/cbor-struct-key-self-described` (`7e77610`), which includes the CBOR bench entry for `6fa5979`.
  - `origin/zig-0.17`.
  - The by-kind union feature (merge `ade80e2`) and its simplify pass (merge `423497a`).
  - On `423497a`, `zig build test` passes and `python3 tests/mutants.py --check` reports 925 mutants, 0 stale.
- **Merge target:** the user chose `next` as the branch that collects all new work.
- **`fix/cbor-struct-key-self-described`** is at `7e77610`.
  - The main checkout `/workspaces/zerde` is on this branch.
  - `HANDOFF.md` is its only uncommitted change.
- **`feat/deterministic-cbor`** is at `93da791`. The user wants new code kept off this branch. Merge nothing into it.
- **Old local branches:** `feat/detailed-diagnostics`, `docs/bench-diag-wording`, `fix/library-review`, `plan/wire-fixes` and `omp/task/WireBuild`.
  - They are copies from before the history was rewritten, and their work is in `next` under new commit ids.
  - The only differences are commit hashes in bench logs and plans, and four lines in `tests/typed_tests.zig`.
  - They are not deleted. Delete them only after the user says yes.
- **Mutant 275 survives in `src/cbor.zig`.**
  - The mutant drops `!self.trusted_text and` from `if (!self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;`.
  - It survives on `6fa5979` and on the by-kind tip `b813377`.
  - Every other mutant (924 of 925) is killed. The log is `/workspaces/zerde/tmp/verify/mutants-by-kind.log`.
- **Facts about the by-kind feature for the downstream project.** The user has not been sent these.
  - Select the feature with `serde.union_repr = .by_kind`.
  - A number reads as an integer or a float by its written form, not by its value.
  - A by-kind float payload writes JSON `2.0`.
  - Untyped paths (`resumable.Render`, `zerde.Value`, `json.valueWriter`, the transcoder) write a float `2.0` as `2`. This limit is documented, not fixed.
- **Checkouts:**
  - `/workspaces/.omp-wt/zerde-cbor-profile-options` is on `feat/cbor-profile-options`. It is clean and merged into `next`, so it can be removed with `worktree_remove`.
  - `/workspaces/.omp-wt/zerde-bench-new` and `/workspaces/.omp-wt/zerde-bench-old` exist, with 5 scratch files each. Their origin is unverified.
- **Scratch:**
  - `/workspaces/zerde/tmp/verify/` holds the benchmark outputs and mutant logs. The `rerun/` subdirectory holds the by-kind benchmark rerun. All of it is finished and can be deleted.
  - `/workspaces/zerde/tmp/spikes/shape-numbers_test.zig` is a scratch spike.
- **Signoff tools:** `mcp__engineering_signoff_ready` works. `mcp__engineering_signoff_verify` fails, because the project has no `.omp/signoff.json`. Record checks with `bun /home/jake/.omp/plugins/cache/plugins/omp-marketplace___engineering___0.31.0/bin/signoff.ts run COMMIT checks -- sh -c '...'`.
- **Stray file:** a reviewer left `/workspaces/.omp-wt/review-test.log`. omp refuses to let agents delete it. The user can run `rm /workspaces/.omp-wt/review-test.log`.
- **Not run, by the user's choice:** the big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu` but has never run. The user chose not to run it under qemu.
- **Busy machine:** another project's jobs (`numerai`) often load it, so check the per-core load before you run benchmarks.
- Nothing is pushed.

## Next steps

<!-- The open steps in order, each with the command or file that starts it. Each request of the user that is not done is a step; keep it until it is done. A step that waits on the user or on an event names what it waits for. A step the user asked for or approved restates what they approved without quoting them; that line records the scope and is not the approval. Mark a claim nobody checked as unverified, and a fix nobody showed to work as a proposal. -->

1. **Wait for the user's answer:** should a test kill mutant 275 in `src/cbor.zig`? The recommendation is yes, as one small test with its review.
   - If yes, give it to a `builder` from `next`.
   - Its check is `python3 tests/mutants.py 275`, which must report KILLED.
   - Merge it into `next` with `git merge --no-ff`.
2. **Give the user the by-kind facts for the downstream project.** The list is in State. Committed text names no downstream project.
3. **Ask the user about cleanup:**
   - Delete the five old pre-rewrite branches?
   - Remove `/workspaces/.omp-wt/zerde-cbor-profile-options`?
   - Remove `zerde-bench-new` and `zerde-bench-old`?
4. **Deferred by the user: BSON large parse.**
   - zerde may be a few percent slower. Raw medians were 73.0 ms on the old commit and 76.1 ms on the new one, and the ranges overlap.
   - The suspected cause is `typed.readIntOf` (`anyerror!T`), which replaced the inline int read. This is unverified.
   - Measure that read directly instead of running more full rounds. A full `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast` takes about 16 minutes.
   - The earlier raw output is in `tmp/bench/focus/`. Get ratios with `python3 tmp/bench/normalized.py tmp/bench/focus`.

## Running

<!-- Each running job, agent, service and watcher, with its name, host, how to check it and the path of its output. -->

none
