# lua5.cr — benchmark plan

The benchmarks here are not about "showing off a number"; they serve three purposes:

1. **Regression tracking** — interpreter changes must not slow it down
   unnoticed. Results are recorded in JSON and compared against a baseline.
2. **Phase checkpoints** — PLAN.md goes AST interpreter → VM → JIT. The same
   suite at every phase gives a measurable answer: "the VM is X times faster
   than the interpreter, the JIT Y times". This is the success criterion for phases 3 and 5.
3. **Comparison with references** — LuaJIT (jit on and jit off) and Lua 5.1 on the same
   scripts. Not to catch up (we aren't catching up, see PLAN), but to see
   the real gap and understand where we lose the most.

---

## References

| Reference       | Purpose                                                       |
|-----------------|---------------------------------------------------------------|
| `luajit`        | upper bound on performance                                    |
| `luajit -j off` | the LuaJIT interpreter — a fair "interpreter-level" yardstick |
| `lua5.1`        | historical baseline (what GSC ran on)                         |

All results are normalized to `luajit -j off` = 1.0, with absolute seconds
printed alongside. Normalizing to the LuaJIT *interpreter* is fairer than to the
JIT: our VM is also an interpreter, and an "interpreter versus
interpreter" comparison shows the quality of dispatch, not the absence of a JIT.

## Measurement methodology

### Time: external wall-clock

- The harness runs the **executable** (`bin/lua5`, `luajit`, `lua5.1`)
  with the benchmark script and measures process time with `Clock.monotonic`.
  The same mechanism for every VM, so the comparison is fair.
- **Empty-script calibration**: the time to run `return` is subtracted
  (our startup overhead is known to be larger — the Crystal runtime takes longer
  to initialize than the C one).
- Inside the script: the hot loop itself and `os.clock()` at the end; the harness cross-checks
  internal and external time (a discrepancy > 10% = suspected I/O or
  a stall in the runtime).

### Statistics

- Each benchmark: **1 warmup + N runs** (N = 5 by default).
- Report: `min` and `median`; `min` is the primary metric (the Benchmarks
  Game standard: minimum = least noise), median is a sanity check.
- Coefficient of variation > 5% → the result is marked `unstable` and is
  excluded from the baseline comparison.
- Benchmark duration is chosen so that on the fastest reference
  (`luajit`) it runs **at least 0.1 s** — otherwise we measure timer granularity
  and process startup overhead.

### Control checksum (correctness guard)

Each benchmark script accumulates the result of its computation (a float sum or a hash
of strings) and prints `CHECKSUM <value>` as its last line. The harness
compares the checksum across **all** VMs. A mismatch = the benchmark FAILED, not
a "slow result": a benchmark that computes something different from the references
isn't measuring speed. This extends the differential tests from PLAN.md, but on
performance scripts.

### Environment (Linux)

- Build with `crystal build --release --no-debug` only. A debug build
  is flagged in the results and discarded.
- `taskset -c <core>` — a pinned core, not #0 (interrupts land there).
- The `performance` governor, laptop on mains power. Turbo can't be disabled
  without root, so just record it: the environment is written to the result JSON
  (CPU, governor, build, date), and comparing "today against the baseline" only
  makes sense on the same machine.
- **Zero I/O** in the hot loop (`print` only the checksum at the end).
- `math.randomseed(42)` at the start of every script, if random is used.

On macOS (no `timeout(1)` and no `/proc`) the harness switches on its own to
spawn + KILL on a deadline and `sysctl` for the CPU string; the references are built
locally in `bench/vendor` (`lua-5.1.5` from the lua.org tarball, LuaJIT via
`make install PREFIX=bench/vendor/luajit`; building it requires
`MACOSX_DEPLOYMENT_TARGET=$(sw_vers -productVersion)`).

---

## Benchmark suite

They live in `bench/*.lua`, one file = one benchmark. The script text is **identical**
for all VMs (pure 5.1 semantics, no `jit.*`).

### Micro — isolated operations

| File           | What it stresses                                                       |
|----------------|------------------------------------------------------------------------|
| `call.lua`     | function calls (0/3 arguments), tail recursion                         |
| `arith.lua`    | int/double arithmetic, comparisons                                     |
| `str.lua`      | `..` concatenation, `string.format`, `string.rep`                      |
| `table.lua`    | table creation, array part vs hash part, insertion/removal             |
| `closure.lua`  | closures, upvalue mutation                                             |
| `meta.lua`     | `__index` (table/function), `__add`, `__call`, `__eq`                  |
| `patterns.lua` | `gsub`/`gmatch`/`find` on ~100 KB of text — the lstrlib pattern engine |
| `varargs.lua`  | `select('#', ...)`, `unpack`, vararg forwarding                        |
| `sort.lua`     | `table.sort` with a comparator (stresses callbacks from the VM)        |

### Kernels — Benchmarks Game / lua-benchmarks classics

| File               | What it stresses                                              |
|--------------------|---------------------------------------------------------------|
| `nbody.lua`        | double math, arrays                                           |
| `binary-trees.lua` | table allocation + GC                                         |
| `fannkuch.lua`     | integer loops, arrays                                         |
| `spectral.lua`     | nested loops, calls                                           |
| `mandelbrot.lua`   | tight numeric loop                                            |
| `nsieve.lua`       | bit operations, large tables                                  |
| `matrix.lua`       | naive multiplication — double indexing                        |
| `jsonish.lua`      | serializing a deep table to strings — a typical game workload |

Code sources: github.com/keplerproject/lua-benchmarks (real-world,
long battle-tested), the lua-users wiki (the LuaPerformance page) and ports of the
Benchmarks Game, adapted to pure 5.1 and identical warmup loops.

### Macro — "game" scenarios

The reason the project exists. We write these ourselves, modeled on the real workload of
xray-16 (`db.storage`/xr_logic, script_callback_ex, luabind classes,
news_manager, task_manager, mod coroutines). They live in `bench/xray/`;
the harness looks for a script there first, then in the vendor suite. "Random" is
a pure LCG in Lua (the `math.random` sequences of PUC Lua and LuaJIT
differ → the checksums would diverge), so the output is deterministic and identical
on all VMs.

| File             | Scenario                                                                                                                                                              |
|------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `xr-update.lua`  | a smart-terrain "frame": `db.storage[npc_id]`, pairs iteration, filtering, updates, target selection by scanning, delete/insert (rehash)                              |
| `events.lua`     | callback dispatcher (analogue of `script_callback_ex`): thousands of closures, subscribing/unsubscribing on the fly, string-keyed lookup                              |
| `oop.lua`        | `Entity → NPC → Stalker` / `Monster` hierarchy built on `setmetatable`: polymorphic calls, super, methods through 3 levels of `__index` (analogue of luabind classes) |
| `spawn.lua`      | churn of small tables: hash+array+nested+string, a ring of "long-lived" ones, the rest left to the GC (contrast with binary-trees: lots of small objects)             |
| `news.lua`       | HUD/news string workload: `string.format`, `..` cascades, `gsub` placeholders, `rep/sub/find`                                                                         |
| `sort-queue.lua` | task_manager's priority queue: `table.sort` with a comparator on records, priority changes, insert/remove                                                             |
| `veclib.lua`     | vector math on `{x,y,z}`: physics step, distances, normalization (only IEEE-deterministic ops, no sin/cos)                                                            |
| `coro-mgr.lua`   | coroutine timer manager (deferred mod actions): create/resume/yield, wake-up scheduling                                                                               |

### Non-execution: parsing and startup

- **`parse.lua.bench`**: lex+parse of a large file (conformance
  + kernels concatenated, ~1 MB) **without execution** (`loadstring` in a loop, the result
  is discarded). Metric: MB/s. The parser doesn't depend on the VM, so we measure it
  now and at every phase (lexer/parser regressions show up separately).
- **Cold start**: time of `bin/lua5 -e "return"` vs `luajit -e "return"`.
  For the launcher/plugins (PLAN, phase 5) this is a separate, important metric.

### Memory

- Peak RSS: read `/proc/self/status` → `VmHWM` at the end of the harness wrapper
  (or `/usr/bin/time -v` as the cross-VM option).
- For the Crystal VM, additionally the Boehm heap size (`GC` heap stats), to
  catch registry/closure leaks between runs within a single process.
- Memory is measured on the kernels (binary-trees is the main one); micro benchmarks aren't needed.

---

## Harness

```
bench/
  *.lua              # benchmark scripts (shared by all VMs)
  run.cr             # harness: launching, timing, checksum, JSON
  results/           # <date>_<vm>.json + env record
  base.json          # pinned baseline for regression comparison
```

Commands (via `make` / shard task):

- `make bench` — current VM, all benchmarks, N=5, writes `results/`.
- `make bench-all` — the same + `luajit`, `luajit -j off`, `lua5.1`.
- `make bench-cmp` — diff against `base.json`; threshold: a slowdown > 5%
  on a stable benchmark = FAIL (faster is not a FAIL).
- `make bench-base` — overwrite the baseline with the current results (explicitly, by hand).

JSON per benchmark: `{name, vm, min, median, cov, checksum, rss, env}`,
one env per run file.

The harness measures nothing inside Lua — only around the process.
All the statistics and comparison logic is in Crystal, so it isn't duplicated
across three VMs.

## Rules against garbage results

- Pure 5.1 scripts; no `pcall` around the hot loop (except for error
  benchmarks — there are none in the suite).
- Don't compare across machines / after a governor change — only against base.json
  from the same machine.
- One benchmark = one metric. A "kitchen-sink" benchmark (sorting + patterns + strings
  in one file) localizes nothing.
- Micro benchmarks are not summed into an "overall score" — only reported individually;
  the summary chart is kernels normalized to `luajit -j off`.
- A result without a recorded env is not accepted.

## Stages (tied to the PLAN.md phases)

1. **Now (phase 1)**: harness + micro + kernels + parse benchmark; the first
   `bench-all` run records the AST-interpreter checkpoint. Expectation:
   several times slower than `luajit -j off` — that is normal, not a bug; what matters is WHAT
   exactly is slower (micro will show: dispatcher, allocations, patterns).
2. **Phase 3 (VM)**: the same suite, unchanged. Metric: the ratio
   `vm / interp` for each benchmark. Phase 3 speed DoD: kernels
   sped up by at least 2-3x; where they didn't, investigate what in the
   AST walker was holding it back (usual fix: change the Value representation and Env allocation).
3. **Phase 5 (JIT)**: the ratio `jit / vm`, separately on kernels (should grow)
   and on macro (callbacks/metatables — usually grows less; this is expected).
4. Macro benchmarks (`oop`, `events`, `sim`, `tasks`) — added in phase 1/2
   as the stdlib grows, before the VM: by phase 3 the suite must be complete.
