# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now. Delete what merged, finished or ended. Move state that you find elsewhere in the file under these three sections. Write no rules, findings or history. Keep the file under 1,200 words. -->

## State

<!-- Say where the target branch and each open branch stand, by commit id. Say which checkout holds what, and name the scratch paths that hold unfinished work. Add what git cannot show: uncommitted or unpushed work, installed versions and a pending restart. List no merged branch and no landed commit. -->

- **`next`:** its tip was `75ae4ff` when this file was written. The user collects all new work on this branch. `main` was at `718abd1`.
- **Main checkout:** `/workspaces/zerde` is on `next`. Only `HANDOFF.md` has uncommitted edits. No other branch or worktree of this work is open.
- **Not pushed:** `next` is 32 commits ahead of `origin/next` (`309d39d`). The user wants no release, and nothing goes to upstream zerde.
- **Checks:** the four test modes, the examples, the transcoder, the benchmark build and the format check passed on `ec3050e`, which has the same tree as `75ae4ff`. All 1,383 mutants were killed on `9ee2872`. The commits after it change only the test build, the mutation script and its documents.
- **Speed since `309d39d`:** counted in processor instructions, because the host was too busy for times.
  - A ZON read takes 8% more, for the reader's own check of the tree.
  - The other formats are level or better.
  - Noisy timings showed TOML reads about 8% slower, with a level instruction count. This slowdown is unverified, and its cause is unknown.
- **Not checked:**
  - The wasm32 output was built but not run.
  - The big-endian branch of `vectorStep` in `src/bulk.zig` has never run, by the user's choice.
- **Untagged unions and numbers, facts for the downstream project.** The user has not been sent them as a list. They are older than the last changes, so check them first.
  - Select the feature with `serde.union_repr = .untagged`. The name `.by_kind` does not exist.
  - In JSON and CBOR, an untagged union picks the variant by how the number is written: `2` goes to the integer variant and `2.0` to the float variant.
  - An integer too large for the integer variant's type goes to the float variant.
  - A `usize`, `isize` or C integer variant next to a float variant is a compile error.
  - An untagged float payload writes JSON `2.0`.
  - To treat `2` and `2.0` as one number, a union needs a float variant and no integer variant.
  - A JSON integer field takes a whole number in any spelling. CBOR, MessagePack, BSON, YAML and TOML integer fields refuse floats.
  - `zerde.Value`, the pull readers and the hooks decide by how a number is written.
  - Unverified: `json.valueWriter`, `resumable.Render` and the transcoder write a JSON float `2.0` as `2`.
- **Scratch in `/workspaces/zerde/tmp/`:**
  - `redesign.md`: the proposal of the API redesign, with the decisions D1 to D5. `interop-audit.md` and `interop-audit/` are its evidence.
  - `kcov/`: `cov.py` and `runner.zig` map each test to the lines of `src/` that it runs. The full tool has never run. `tests-and-mutants-plan.md` is the reviewed design.
  - `mutdesign/`: measurements and logs of the mutant runs.
  - `secbench/`: the night benchmark (`night.sh`, `READY`). `icount.py`, `ic.py`, `probe.zig` and `pb.sh` count instructions. The `*-busy-host*` results are not usable.
  - `bench/focus/` and `bench/normalized.py`: needed by the BSON step and the night benchmark.
  - `adversarial/`: `lock`, and `heavy.sh COMMAND`, which runs one compile under the lock with a 2 GB cap.
  - `scrub/`, `rev-tip/`, `spikes/`, `rvprobe/`, `hashcheck/`, `zc/`, `zcg/`: 1.6 GB of older leftovers.
- **Tools:**
  - The host has Zig 0.17.1 and kcov 43. CI installs 0.17.0.
  - kcov reads the debug info of `zig test -fllvm` and not that of Zig's own backend.
  - The signoff script is `/home/jake/.omp/plugins/node_modules/omp-engineering/bin/signoff.ts`. The project has no `.omp/signoff.json`. Record checks with `bun SCRIPT run COMMIT checks -- COMMAND`, and read the gate with `bun SCRIPT ready COMMIT --for-merge BASE`.
- **Host:** other projects often load it heavily. Run heavy jobs under `flock /workspaces/zerde/tmp/adversarial/lock` with a memory cap: 3500 MB for the tests, 8 GB for a full mutant run. The head of `tests/mutants.py` shows its line. A job started with `systemd-run --user` keeps running when omp restarts.

## Next steps

<!-- List the open steps in order. Give each step the command or file that starts it. Keep each request of the user that is not done as a step until it is done. When a step waits on the user or on an event, name what it waits for. Restate what the user asked for or approved without quoting them: the line records the scope, not the approval. Mark a claim that nobody checked as unverified, and a fix that nobody showed to work as a proposal. -->

1. **Read the user's answers to four open questions,** and act on them:
   - Do Debug test builds keep debug info (up to 275 MB a compile, some 170 MB without)? Recommended: keep it.
   - Should the YAML writer quote strings such as `1_`, `1_.5` and `2001-01-01`, which YAML 1.1 parsers read as numbers or dates?
   - Should `docs/streaming.md` state that a resumable read of a fixed byte array whose length claims too much gives `error.LengthMismatch`, where a whole read gives `error.UnexpectedEndOfInput`?
   - May the older leftovers listed in State be deleted?
2. **Add the benchmark entries.** Wait for `/workspaces/zerde/tmp/secbench/DONE`. The night run compares `309d39d` with `75ae4ff`.
   - Read `summary.txt` and the raw output in `res/`. Look at TOML and ZON reads first.
   - Add an entry to `bench/<FORMAT>.md` only for a format that moved. State that the large case had 100,000 log entries, because the YAML one at full size needs more than 9 GB.
   - Ask the user about any slowdown. Then stop the timer.
3. **Merge or delete redundant and trivial tests,** and lower the memory of the tests further, as the user asked.
   - The design and its acceptance are in `plans/structure.md` (f). The split into three slices is in `tmp/kcov/tests-and-mutants-plan.md`, Part 3.
   - Start with `tmp/adversarial/heavy.sh python3 tmp/kcov/cov.py CHECKOUT OUT.json keys_tests`, which tries the coverage tool on one part.
   - `jcs_tests` and `slow_toml` have the largest test processes, some 95 MB each. See if their inputs can shrink.
4. **Share one control run between mutants with the same killing test.** The design is `plans/structure.md` (g). It would save about a third of the compiles, which is an estimate.
5. **API redesign as a proper fork,** wanted by the user as one design to approve before any build. The first part is that every format reads what other encoders write.
   - Put the decisions D1 to D5 of `tmp/redesign.md` to the user with `ask`.
   - Then write the detailed design of each part, and have a reviewer approve it.
   - Structural invariants come before runtime checks, and speed stays a goal.
6. **`int_text`:** wait for the user's answer if it is built. It lets a large integer travel exactly as a JSON string. The design is `plans/api.md` (a). It needs a review first, and it comes after the redesign.
7. **Send the user the facts about untagged unions and numbers.** Check the list in State against `src/untagged.zig` and `docs/` first. Committed text must not name the downstream project.
8. **BSON large parse, deferred by the user.** It may be a few percent slower than an older commit (medians of 73.0 and 76.1 ms, with ranges that overlap).
   - The suspected cause is `typed.readIntOf`, which is unverified.
   - Measure that read alone on an idle host. `python3 tmp/bench/normalized.py tmp/bench/focus` gives the earlier ratios.

## Running

<!-- List each running job, agent, service and watcher. Give its name, its host, how to check it and the path of its output. -->

- **`zerde-night-bench.timer`:** a systemd user unit on this WSL host. At 01:00 each night it starts `/workspaces/zerde/tmp/secbench/night.sh` with a 9 GB cap.
  - It measures only while the load average is below 4. It gives up at 07:00 and tries again the next night. It does nothing once `DONE` exists.
  - Check it with `systemctl --user list-timers zerde-night-bench.timer`.
  - The log is `/workspaces/zerde/tmp/secbench/night.log`. The results go to `res/` and `summary.txt` beside it.
  - Stop it with `systemctl --user stop zerde-night-bench.timer` after step 2. A restart of WSL removes it.
- No other job and no agent runs.
