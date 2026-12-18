# Handoff

<!-- This file hands the state of unfinished work to a session that has no memory of this one. Rewrite each section to the state now. Delete what merged, finished or ended. Move state that you find elsewhere in the file under these three sections. Write no rules, findings or history. -->

## State

<!-- Say where the target branch and each open branch stand, by commit id. Say which checkout holds what, and name the scratch paths that hold unfinished work. Add what git cannot show: uncommitted or unpushed work, installed versions and a pending restart. List no merged branch and no landed commit. -->

- **`next`**: its tip is `0684f76`. That commit merges the RFC 8785 JCS work, builder tip `675fc7e`. `next` is the branch that the user chose to collect all new work.
- **Main checkout:** `/workspaces/zerde` is on `next`. Its only uncommitted change is `HANDOFF.md`. No other worktree is open.
- **Branches:** the only local branches are `main` and `next`. `/workspaces/.omp-wt/zerde` is a symlink to the main checkout.
- **Nothing is pushed.** Nothing goes to upstream zerde, by the user's decision.
- **Checks on `675fc7e`, all passed:**
  - `zig build test`
  - `python3 tests/mutants.py --check`, with 1051 mutants and 0 stale.
  - `zig build examples`
  - `zig build transcode`
  - `zig build bench-build`
- **Full mutant run on `0684f76`:** all 1051 mutants were killed. 11 of them were killed by a timeout. Each of those 11 removes the step that moves a loop forward, so the timeout is a real kill. The log is `tmp/verify/mutants-0684f76.log`.
- **JCS API on `next`:**
  - `WriteConfig.canonical` works without an allocator.
  - `json.serializeCanonical` takes an allocator.
  - `json.canonicalize` and `json.canonicalizeWith`.
  - `json.verifyCanonical` and `json.isCanonical`, which need no allocator.
  - `value.serializeJsonCanonical`.
  - `zerde-transcode --canonical`.
- **Exact-value rule, decided by the user:** no path rounds a number. A number whose canonical text would not read back as the same value in its own type gets `error.InexactNumber`. Two examples: u64 2^60 is refused, and `canonicalize` refuses `9007199254740993`. A canonical write turns `-0` into `0`.
- **JCS costs:**
  - Canonical output is about 5% larger, because an `f32` is written as its f64 text.
  - A canonical write runs within ±4% of a plain write.
  - `verifyCanonical` reads about 1.1 GB/s on the large input.
- **Unverified:** the documentation skill says to delete a plan once its work is done. Nobody checked whether `plans/jcs.md` still exists on `next`.
- **Untagged unions and numbers, for the downstream project (numerai).** The user has not been sent these facts. The facts about `.by_kind` from an earlier session are out of date.
  - Select the feature with `serde.union_repr = .untagged`. The name `.by_kind` no longer exists.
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
- **Known slowdown:** the new float text makes YAML writes about 20% slower on small and medium inputs, and TOML writes 3–6% slower. The entries are in `bench/YAML.md` and `bench/TOML.md`.
- **Scratch:** you can delete all of it except `tmp/bench/focus/`, which holds the raw output for step 3.
  - `tmp/verify/` holds finished benchmark outputs and mutant logs.
  - `tmp/spikes/` holds finished prior-art spikes.
  - `tmp/simplify/` and `tmp/simplify-review/` hold the logs and probe of an earlier simplify pass.
- **Signoff tools:**
  - The working script is `/home/jake/.omp/plugins/cache/plugins/omp-marketplace___engineering___0.37.0/bin/signoff.ts`. The `0.31.0` path no longer exists.
  - `mcp__engineering_signoff_ready` works.
  - `mcp__engineering_signoff_verify` fails, because the project has no `.omp/signoff.json`. Record checks with `bun <script> run COMMIT checks -- sh -c '...'` instead.
- **Stray file:** a reviewer left `/workspaces/.omp-wt/review-test.log`, and omp refuses to let agents delete it. The user can run `rm /workspaces/.omp-wt/review-test.log`.
- **Not run, by the user's choice:** the big-endian branch of `vectorStep` in `src/bulk.zig` compiles for `s390x-linux-gnu`, but it has never run.
- **Busy machine:** the `numerai` project's jobs often load this machine.
  - Before a benchmark, check the per-core load in `/proc/stat`, and pin the run to an idle core with `taskset`.
  - Under load, `tests/mutants.py` can report `KILLED timeout` for a mutant that is not really killed. To confirm such a mutant, apply it by hand and run `zig build test` with no time limit.

## Next steps

<!-- List the open steps in order. Give each step the command or file that starts it. Keep each request of the user that is not done as a step until it is done. When a step waits on the user or on an event, name what it waits for. Restate what the user asked for or approved without quoting them: the line records the scope, not the approval. Mark a claim that nobody checked as unverified, and a fix that nobody showed to work as a proposal. -->

1. **Wait for the user's answer:** should `int_text` be built next? It lets a large integer travel exactly, as a JSON string. Its design is section (a) of `plans/api.md`. That design needs a review before anyone builds it.
2. **Send the user the facts about untagged unions and numbers for the downstream project.** The list is in State. Committed text must not name the downstream project.
3. **BSON large parse, deferred by the user:**
   - zerde may be a few percent slower. The raw medians were 73.0 ms on the old commit and 76.1 ms on the new one, and their ranges overlap.
   - The suspected cause is `typed.readIntOf` (`anyerror!T`), which replaced the inline integer read. This is unverified.
   - Measure that read on its own. A full `taskset -c 3 zig build bench-bson -Doptimize=ReleaseFast` run takes about 16 minutes.
   - To get ratios from the earlier raw output, run `python3 tmp/bench/normalized.py tmp/bench/focus`.

## Running

<!-- List each running job, agent, service and watcher. Give its name, its host, how to check it and the path of its output. -->

none
