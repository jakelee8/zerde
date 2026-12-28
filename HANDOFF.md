# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now. Delete what merged, finished or ended. Move state that you find elsewhere in the file under these three sections. Write no rules, findings or history. Keep the file under 1,200 words. -->

## State

<!-- Say where the target branch and each open branch stand, by commit id. Say which checkout holds what, and name the scratch paths that hold unfinished work. Add what git cannot show: uncommitted or unpushed work, installed versions and a pending restart. List no merged branch and no landed commit. -->

- **`next`:** its tip is `ae862db`, and `origin/next` is at the same commit. The user pushed it. The user collects all new work on this branch. `main` is the only other branch.
- **Main checkout:** `/workspaces/zerde` is on `next` and was clean. No other worktree of this work is open.
- **Push and release:** the user pushed `next` by hand. No release was asked for, and nothing goes to the original project (`leostera/zerde`).
- **Design records:** `docs/design.md` holds the rules, the decisions with their reasons, the rejected alternatives and the inputs that stay refused.
- **Checks:**
  - All `commit` and `integration` checks passed on `2e7a0b7`, which has the same content as the tip `ae862db`.
  - `tests/mutants.py` has 2,232 mutants. The last run of all mutants was on `6b93a8a`. The mutants that are new or changed since then were run and killed.
- **Speed, open points:**
  - A YAML parse takes 3% to 7% longer at `b097446` than at `75ae4ff`. The main agent chose the constant stack over this speed, and told the user that it can be reversed. The cause in the processor is unknown.
  - A binary write of the medium and large document takes 5% to 6% longer at `b097446` than at `75ae4ff`, with 0.05% more instructions in the whole benchmark. The cause is unknown.
  - At `a895e93` against `cac07ce`, the binary write of those two documents takes 4% to 5% longer again, and the TOML write 6% to 8%. Their instruction counts are level, and the `zig-toml` control moved by a similar amount, so code placement is the likely cause. `bench/` has no entry for it. The raw output is in `tmp/uuid-bench/res`.
  - The bulk and wasm benchmarks were not measured again, although `src/bulk.zig` changed.
- **Not checked:** the wasm32 output was built and not run. The big-endian branch of `vectorStep` in `src/bulk.zig` has never run, by the user's choice.
- **Version and fingerprint:** `build.zig.zon` keeps the name `zerde` and the original's fingerprint. Both the version and the fingerprint change with the first release only.
- **Standing decision of the user:** every issue that is found gets fixed, without a question each time. A fix that changes something the user decided still needs a question.
- **Scratch in `/workspaces/zerde/tmp/`:**
  - `bench-last/`: `run.sh` measures every format on a quiet host. Set the commits in it and in `READY`, and delete `DONE`, before a new run. `gen.py` and `entries.py` make the tables, and `res/` has the raw output of the entries.
  - `uuid-bench/`: `run.sh` and `res/`, the run records that the message of `2e7a0b7` cites. The builds were deleted.
  - `uuid-mutants.log` and `plan-uuid-v2.md`: the mutant log and the approved plan of the UUID work, which is merged.
  - `secbench/`: `icount.py`, `ic.py` and `probe.zig` count instructions and cycles.
  - `kcov/`: `cov.py` and `runner.zig` show which lines of `src/` each test runs.
  - `fewertests/deleted.md`: each deleted test and the test that covers it.
  - `interop-audit.md`, `interop-audit/`, `encoders/` and `decisions.md`: evidence of the redesign.
  - `CommonOptions/mut.log` and `CommonOptions/mut-new-order.log`: run records that a commit message cites.
  - `scrub/`, `spikes/`, `rvprobe/`, `secscan/`, `mutdesign/`, `simplify/`, `verify/` and the loose `*.diff` and `*.log` files: older leftovers.
- **Tools:** the host has Zig 0.17.1 and kcov 43, and CI installs 0.17.0. The signoff script is `/home/jake/.omp/plugins/node_modules/omp-engineering/bin/signoff.ts`, and it reads `.omp/signoff.json`. `tests/alone.sh` runs one build at a time on the host. The `engineering` plugin is at 0.43.0.
- **Restart:** none is pending.

## Next steps

<!-- List the open steps in order. Give each step the command or file that starts it. Keep each request of the user that is not done as a step until it is done. When a step waits on the user or on an event, name what it waits for. Restate what the user asked for or approved without quoting them: the line records the scope, not the approval. Mark a claim that nobody checked as unverified, and a fix that nobody showed to work as a proposal. -->

1. **Tell the AttoDB agent that the push is done.** Write to `agent://2402078` (project `/workspaces/chariflora`). It asked for the commit when `next` has both additions and is pushed, and it waits for that final answer.
   - The commit is `ae862db` on `origin/next`.
   - It already has the description: `deny_byte_lists`, `bytes = .uuid`, `zerde.Uuid`, the new `Value` variant `uuid` and the `wire.decode` fix. It was told that the commit was not pushed.
   - If that session is gone, look for it with `read agent://peers?all`.
   - Committed text of zerde must not name that project.
2. **CI runs, waiting for the user's answer.** The question is whether to build them next.
   - The user accepted both earlier, without a date: a 10-minute fuzz run whose findings are kept as corpus files, and a weekly run of all mutants with a limit of 2 hours.
   - The recommendation was the weekly mutant run first, because six mutants had survived unnoticed with stale hints.
   - The design is `plans/structure.md` (e), and (c) for a shared fuzz layer. A change of a workflow also changes the files that `AGENTS.md` names under "Workflows and docs".
3. **Fix the small defects that are still open,** by the user's standing decision:
   - A TOML write of an empty list of structs by position whose member takes only null compiles and writes `[]`, while a list with items fails with `error.TomlNullUnsupported`. A test pins this behavior.
   - `Diagnostic.value_out_of_range` keeps `i128` limits, so a bound outside that range is left out of the message.
   - The entry `3e20163` in `bench/BIN.md` says that the harness took the minimum. `bench/bin.zig` has a harness of its own that reported a mean, so the statement is probably wrong. No raw output of that run exists.
4. **Measure the bulk and wasm benchmarks** on a quiet host, `75ae4ff` against the tip of `next`, with `zerde-bench bulk` and `zerde-bench wasm`. The two names are unverified. Add an entry only for a row that moved.
5. **Find the cause of the slower binary write,** and of the YAML parse if the user wants its speed back.
   - For the binary write, build a probe with the types of `bench/bin.zig`. An earlier probe with another document showed no difference.
   - For YAML, the known alternative is recursion with smaller steps, which needs about 216 KiB of stack. The entry `5c78f7e` in `bench/YAML.md` lists what was excluded.
6. **Proposal, not asked for by the user:** give the benchmark harness a quick mode that takes the minimum with fewer iterations, in `bench/common.zig` and `bench/bin.zig`. Each recorded run now patches both files by script. Ask the user first.
7. **Deferred designs,** with no request to build them: `plans/api.md` (d) to (g) and `plans/streaming.md` (a) to (d), (f) and (g).
8. **Older scratch:** ask the user whether the leftovers listed in State may be deleted.

## Running

<!-- List each running job, agent, service and watcher. Give its name, its host, how to check it and the path of its output. -->

- No job, service or timer of this work runs. `zerde-night-bench.timer` is stopped.
- The reviewer agent `ByteListsUuidReview` is idle, and its work is finished.
