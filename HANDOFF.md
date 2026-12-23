# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now. Delete what merged, finished or ended. Move state that you find elsewhere in the file under these three sections. Write no rules, findings or history. -->

## State

<!-- Say where the target branch and each open branch stand, by commit id. Say which checkout holds what, and name the scratch paths that hold unfinished work. Add what git cannot show: uncommitted or unpushed work, installed versions and a pending restart. List no merged branch and no landed commit. -->

- **`next`**: its tip was `ddc7803` when this file was written. `next` is the branch that the user chose to collect all new work. The release hardening is complete on it, and no decision of the user about it is open.
- **Main checkout:** `/workspaces/zerde` is on `next`, with no uncommitted change apart from `HANDOFF.md`. This work has no other worktree open.
- **Branches:** the only local branches are `main` and `next`.
- **Not pushed:** `origin/next` was at `faf2ac7` when the hardening started, and nothing was pushed since. The user wants no release, and nothing goes to upstream zerde.
- **Checks on `be34c44`, the reviewed commit that `ddc7803` merges, all passed:**
  - `zig build test` in Debug, ReleaseSafe, ReleaseFast and for `-Dtarget=x86-linux-musl`.
  - `zig build examples`, `zig build transcode`, `zig build bench-build` and the format check.
  - `python3 tests/mutants.py --check`, with 1310 mutants and 0 stale.
- **Mutants:** all were killed, across several commits of the hardening. 14 of the first 1308 were killed by the time limit. Mutants 229 and 231 survived once and were killed when run again, and the cause is unknown.
- **Wide fuzz:** 200,000 mutated documents for each of the eight formats passed in ReleaseSafe on the YAML fix. Only a code comment and docs changed after it.
- **Not checked:**
  - The wasm32 output was built but not run.
  - BSON, MessagePack and CBOR were not compared with a second implementation.
  - The big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu` but has never run, by the user's choice.
  - One `bench-wire` run showed CBOR window writes 4% to 6% slower. It was not repeated, and `bench/WIRE.md` has no entry for it.
  - Nobody checked whether `plans/jcs.md` still exists on `next`. The documentation skill says to delete a plan once its work is done.
- **Untagged unions and numbers, for the downstream project (numerai).** The user has not been sent these facts as a list. They were recorded before the hardening, so check them against the code and `docs/` first.
  - Select the feature with `serde.union_repr = .untagged`. The name `.by_kind` does not exist.
  - In JSON and CBOR, an untagged union picks a number's variant by how the number is written:
    - `2` goes to the integer variant. `2.0` goes to the float variant.
    - An integer too large for the integer variant's type goes to the float variant.
    - A `usize`, `isize` or C integer variant next to a float variant is a compile error.
  - An untagged float payload writes JSON `2.0`, as serde_json and Python do.
  - To treat `2` and `2.0` as one number, a union needs a float variant and no integer variant.
  - A JSON integer field takes a whole number in any spelling, such as `2.0` or `1e2`.
  - CBOR, MessagePack, BSON, YAML and TOML integer fields refuse floats.
  - `zerde.Value`, the pull readers and the hooks decide by how a number is written.
  - Unverified: `json.valueWriter`, `resumable.Render` and the transcoder write a JSON float `2.0` as `2`.
- **Scratch in `/workspaces/zerde/tmp/`:**
  - `bench/focus/` and `bench/normalized.py` hold the raw output and the script for step 3. Keep them.
  - `base-proposal.md` and `data-model-options-plan.md` are older files. No record shows whether either is finished, so they were kept.
- **Tools:**
  - The host has Zig 0.17.1. CI installs 0.17.0.
  - The signoff script is `/home/jake/.omp/plugins/cache/plugins/omp-marketplace___engineering___0.39.0/bin/signoff.ts`. A plugin update changes the version in that path.
  - The project has no `.omp/signoff.json`. Checks were recorded with `bun <script> run COMMIT checks -- bash SCRIPT`, and the merge gate was read with `bun <script> ready COMMIT --for-merge BASE`.
- **Host memory:** other projects share this WSL host, and it has run out of memory. The user asked that work here does not use up its memory.
  - The Zig compiler needs more than 6 GB for the ReleaseSafe suite. The full check script passed under a 9 GB cap.
  - The cap was `systemd-run --user` with `-p MemoryMax=9G -p MemorySwapMax=0`.
  - `tests/mutants.py` limits each process of a run to 4 GiB of address space.
  - `zig build bench-yaml` ended with exit 143 under a 7 GB cap, before its large scenario finished.
- **Stray file:** a reviewer left `/workspaces/.omp-wt/review-test.log`, and omp refuses to let agents delete it. Nobody checked whether it still exists. The user can run `rm /workspaces/.omp-wt/review-test.log`.

## Next steps

<!-- List the open steps in order. Give each step the command or file that starts it. Keep each request of the user that is not done as a step until it is done. When a step waits on the user or on an event, name what it waits for. Restate what the user asked for or approved without quoting them: the line records the scope, not the approval. Mark a claim that nobody checked as unverified, and a fix that nobody showed to work as a proposal. -->

1. **Wait for the user's answer:** should `int_text` be built next? It lets a large integer travel exactly, as a JSON string. Its design is section (a) of `plans/api.md`. That design predates the hardening, and it needs a review before anyone builds it.
2. **Send the user the facts about untagged unions and numbers for the downstream project.** The list is in State. Check it against `src/untagged.zig` and `docs/` first. Committed text must not name the downstream project.
3. **BSON large parse, deferred by the user:**
   - zerde may be a few percent slower than an older commit. The raw medians were 73.0 ms and 76.1 ms, and their ranges overlap. Both were measured before the hardening.
   - The suspected cause is `typed.readIntOf` (`anyerror!T`), which replaced the inline integer read. This is unverified.
   - Measure that read on its own, on an idle core. A full `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast` run takes about 16 minutes.
   - To get ratios from the earlier raw output, run `python3 tmp/bench/normalized.py tmp/bench/focus`.

## Running

<!-- List each running job, agent, service and watcher. Give its name, its host, how to check it and the path of its output. -->

none
