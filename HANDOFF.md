# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now: delete what merged, finished or ended, because git holds what landed. Put all state under these three sections, including state you find elsewhere in the file. Write no rules, findings or history. The handoff extension restores these comments. -->

## State

<!-- Where the target branch and each open branch stand, by commit id; which checkout holds what, and the scratch paths that hold unfinished work; and what git cannot show, such as uncommitted or unpushed work, installed versions or a pending restart. List no merged branch and no landed commit. -->

- **`feat/deterministic-cbor`** is at `93da791`. The user wants new code kept off this branch. Merge nothing into it.
- **`feat/cbor-profile-options`** is at `a532cb2`. It is reviewed and not merged. Its checkout `/workspaces/.omp-wt/zerde-cbor-profile-options` may still exist (unverified). It is clean and can be removed with `worktree_remove`.
- **`fix/cbor-struct-key-self-described`** is at `6789a0f` and is stacked on `a532cb2`.
  - `6789a0f` is `6fa5979` plus one commit that changes only `HANDOFF.md`.
  - The branch holds the tag-55799 key fix, the adversarial-review fixes and the merged simplification, including `trusted_text` on CBOR stream reads.
  - The main checkout `/workspaces/zerde` is on this branch. This file is its only uncommitted change.
- **`planner/ShapeUnionPlan`** is the branch for the by-kind union feature. It has no commits yet and starts at `6fa5979`. Its checkout is `/workspaces/.omp-wt/zerde-ShapeUnionPlan`.
- **Design plan for the by-kind unions.** It is reviewed and approved, including an adversarial review. Every finding is closed.
  - It is in session artifact `ShapeUnionPlan-plan.md`. Find it with `ls -t /home/jake/.omp/agent/sessions/*/*/local/ShapeUnionPlan-plan.md`.
  - The same directory holds `shape-union-request.md` (the request and the first review), `shape-union-research.md` (prior art with links) and `union-by-kind-build-plan.md` (the execution plan).
  - At build time the design is committed as `plans/union-by-kind.md`, rewritten as current-state text.
- **The user's decisions for the by-kind unions:**
  - Integer or float follows the written form of the number, not its value.
  - The option is `serde.union_repr = .by_kind`.
  - A by-kind float payload writes JSON `2.0`.
  - Untyped paths (`resumable.Render`, `zerde.Value`, `json.valueWriter`, the transcoder) write a float `2.0` as `2`. This limit is documented, not fixed.
- **Code spike** of the number facts: `/workspaces/zerde/tmp/spikes/shape-numbers_test.zig`. It is scratch.
- **Verification of `6fa5979`.** Output is in `/workspaces/zerde/tmp/verify/`.
  - The full mutant run is done: `mutants-all.txt` holds 881 results, and 880 are killed. Mutant 275 survives. It drops `!self.trusted_text and` in the CBOR text check, and it survives on the base too.
  - CBOR benchmark: `cbor-{base,tip}-r{1,2,3}.txt` are complete. The base is `a532cb2`.
  - JSON benchmark: `json-base-r1` and `json-tip-r1` are complete. The other JSON rounds may be missing or cut off, because the job was cancelled.
  - No comparison has been done yet.
  - Checkouts: `/workspaces/.omp-wt/zerde-verify-tip` (detached at `6fa5979`) and `/workspaces/.omp-wt/zerde-verify-base` (detached at `a532cb2`).
- **Signoff tools:** the installed CLI is `/home/jake/.omp/plugins/cache/plugins/omp-marketplace___engineering___0.31.0/bin/signoff.ts`. The MCP commands `mcp__engineering_signoff_verify` and `mcp__engineering_signoff_ready` also work.
- **Stray file:** `/workspaces/.omp-wt/review-test.log` was left by a reviewer. omp refuses to let agents delete it. The user can run `rm /workspaces/.omp-wt/review-test.log`.
- Nothing is pushed.

## Next steps

<!-- The open steps in order, each with the command or file that starts it. Each request of the user that is not done is a step; keep it until it is done. A step that waits on the user or on an event names what it waits for. A step the user asked for or approved restates what they approved without quoting them; that line records the scope and is not the approval. Mark a claim nobody checked as unverified, and a fix nobody showed to work as a proposal. -->

1. **Wait for the user's answer on the build plan.** The plan is `union-by-kind-build-plan.md`, and it was submitted with `propose` in plan mode. Approving it is the user's approval to build the by-kind union design. If the user declines, do only step 2.
2. **Restart the cancelled job: finish the `6fa5979` benchmarks.**
   - In each checkout, first check that `git status --short` is empty. If it is not, run `git checkout -- src`.
   - Find each `tmp/verify/json-{base,tip}-r{1,2,3}.txt` that is missing, or that does not end with the `large` scenario's `roundtrip` rows. Rerun only those, from the matching checkout: `taskset -c 3 zig build bench-json -Doptimize=ReleaseFast > /workspaces/zerde/tmp/verify/<name>.txt 2>&1`. Run nothing else CPU-heavy while they run.
   - Compare medians of the zerde rows against the control row (`zbor` for CBOR, `std.json` for JSON). A row moved when the tip median differs from the base median by more than the spread of the three base rounds, and by more than the control moved.
   - If a row moved, add an entry to `bench/CBOR.md` or `bench/JSON.md` on a new branch `docs/bench-6fa5979` from `6789a0f`. Have a reviewer judge it, then merge it with `--no-ff` into `fix/cbor-struct-key-self-described`.
   - The full mutant run does not need a restart: it is finished.
3. **After approval, start the build.** Send the planner a message that starts with `Approvals:`. It states that the plan approval covers the design and the execution plan, and gives the three user answers from State.
   - The original planner agent ends with the session. If `agent://ShapeUnionPlan` cannot be messaged, start a new `planner` on the existing worktree, and give it the design plan file.
   - The planner runs `signoff verify`: tests, `python3 tests/mutants.py --check`, each new or changed mutant by index, examples, transcode and `bench-build`. It yields commit `T` after its reviewer approves.
4. **Verify `T`, in this order.**
   - Make checkouts with `worktree_add`: `by-kind-verify` at `T` and `by-kind-base` at `6fa5979`.
   - Benchmarks first: `json`, `cbor`, `wire` and `bulk`, three rounds per side with the order alternated, using `taskset -c 3 zig build bench-<f> -Doptimize=ReleaseFast`. A moved row goes to the planner, who commits its `bench/<FORMAT>.md` entry.
   - Then the full mutant run in `by-kind-verify`: `python3 tests/mutants.py > tmp/mutants-by-kind.log 2>&1`, in the background with `timeout: 0`. It takes 4–5 hours. Expect only mutant 275 to survive.
5. **Merge.** Run `mcp__engineering_signoff_ready` for `T` with base `6fa5979`. Then, in `/workspaces/zerde`, run `git merge --no-ff planner/ShapeUnionPlan` into `fix/cbor-struct-key-self-described`. Remove the planner, `by-kind-*`, `bench-entry`, `zerde-verify-tip` and `zerde-verify-base` checkouts with `worktree_remove`. Delete the merged branches with `branch_delete`.
6. **Report to the user once.** Give the merge commit, the build steps that ran and their results, and the mutant and benchmark results. Also give the facts the downstream project needs:
   - `serde.union_repr = .by_kind`.
   - The written-form number rule.
   - JSON `2.0` for a by-kind float.
   - The untyped-path limit.

   Committed text names no downstream project.
7. **Deferred by the user: BSON large parse.** zerde may be a few percent slower: raw medians were 73.0 ms on the old commit against 76.1 ms on the new one, and the ranges overlap. The candidate cause is `typed.readIntOf` (`anyerror!T`), which replaced the inline int read. Measure that read directly instead of running more full rounds. A full `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast` takes about 16 minutes. The earlier raw output is in `tmp/bench/focus/`; get ratios with `python3 tmp/bench/normalized.py tmp/bench/focus`.
8. **Not run, by the user's choice:** the big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu` but has never run. The user chose not to run it under qemu.

## Running

<!-- Each running job, agent, service and watcher, with its name, host, how to check it and the path of its output. -->

none
