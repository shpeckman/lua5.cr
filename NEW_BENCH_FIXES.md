# NEW_BENCH_FIXES — sort-queue: diagnosis and fix plan

Date: 2026-11-08, rev `a2b5e9a`. Report `rake benchmark:report`, min-of-3:
sort-queue — lua5.1 `2.004`, luajit `1.103`, clua `4.491` (4.1x LuaJIT).

## 1. Diagnosis

Profile (perf, `/tmp/sq.perf`) + experiments:

| Measurement                                                | Time              |
|------------------------------------------------------------|-------------------|
| Full benchmark (`bin/lua5 bench/xray/sort-queue.lua 2000`) | ~4.8 s            |
| Without `table.sort` (both calls commented out)            | ~1.4 s            |
| **Difference — sorting**                                   | **~3.4 s (~70%)** |

`merge_sort(2000)` × 1000 rounds ≈ **22M Lua comparator calls**.
Probe `tmp/sortprobe.cr`: `Interp#call(less, [x, y])` from Crystal ≈
**160 ns/call** → 22M × 160 ns ≈ 3.5 s. That is practically the entire gap.

### Causal chain

1. **The comparator is always interpreted.** `table.sort`
   (`src/stdlib/table_lib.cr:73`) calls `i2.call(comp, [a,b])` →
   `run_vm` (`src/vm.cr:1214`) — a full interpreter entry:
   an argument Array + a result Array + a `Frame` + a bytecode run.
   `less` has no loop → OSR never fires.

2. **Tier-up never reaches it.** The hotness counter (`JIT.on_call`,
   `src/jit/hotness.cr:25`) is incremented only from the CALL opcode in the
   dispatcher; calls through `run_vm` from native code don't touch it.
   Verified with the probe: after 20M `Interp#call` — `hot=0`, `compiled? false`.
   In LuaJIT the same comparator is compiled code called from C.

3. **GC storm from merge_sort.** For every internal node —
   `vals[0,mid]`, `vals[mid..]`, `out`, two `concat` slices (~10M
   arrays per run), plus 2 arrays for every comparator call
   (44M). In perf the `GC_*` symbols (mark_from, header_cache_miss, mutex) take
   about half of the CPU; the Boehm markers (16 threads) churn nonstop.
   `GC_MARKERS=1` doesn't help (9.6 s) — the problem is the volume of garbage.

## 2. Mechanisms (ranked: effect × risk)

### NBF1 — native→Lua call with tier-up and a compiled path

The main fix; it recovers ~3/4 of the loss. The mechanism already exists in
`jit_call_dispatch` (`src/jit/runtime.cr:261`) — reuse it:

1. In `Interp#call` (or on `run_vm` entry), for a `LuaClosure` call
   `JIT.on_call(self, cl0)` — native calls start counting hotness, and
   the comparator tiers up after `THRESHOLD` (500) calls.
2. If `cl.compiled` is present and the same guards hold as in
   `jit_call_dispatch` (`!@current_co && @hook_on == 0 &&
   num_params == argn && !vararg? && @jit_depth < 512`), call
   `JIT.raw_invoke(cp, self, cl, base, argn, want)` with the arguments
   written to the VM stack, instead of entering `run_vm`.
3. Any unmet condition or compilation error takes the old
   `run_vm` path, and semantics don't change (this is critical: hooks, coroutines,
   varargs and arity mismatches must take the slow path
   exactly as they do now).

Estimate: 22M × ~160 ns → ~30–50 ns (compiled call + guards),
saving ~2.5–3 s.

### NBF2 — allocation-free comparator call

Even with NBF1, `Interp#call` pays for Array(args) + Array(results) on
every call. For fixed-arity callbacks, add a
specialized `Interp`-level entry point:

```crystal
# one result, arguments are written straight to the VM stack — no Array at all
def call2(f : LuaValue, a : LuaValue, b : LuaValue) : LuaValue
```

and use it in the `lt` closure inside `table.sort`
(`src/stdlib/table_lib.cr:72–75`). Read the Bool result from the stack and
apply `Lua.truthy` in place. It also suits `table.foreach`/`foreachi` and
`string.gsub` callbacks (a second, separate step).

### NBF3 — merge sort without slices

The sort is currently recursive, with copies at every level. Replace it with a
**bottom-up (iterative) merge sort with a single scratch buffer**:
stability is preserved (this matters: per the comment at `table_lib.cr:143`,
stability keeps the diff tests friendly; Lua's sort doesn't have to be
stable, but our diff tests rely on determinism), and allocations drop to
one buffer of size n per `table.sort` call instead of ~10M arrays per run.
This removes the GC half of the profile.

## 3. Work order and verification — ✅ applied (2026-11-08, rev b493a23+)

All three fixes are in:

- **NBF1** (`src/interp.cr`): `Interp#call` for a LuaClosure calls
  `JIT.on_call` and, given `cl.compiled` + the guards (not a coroutine, hooks off,
  arity matches, not vararg, `jit_depth < 512`), goes into
  `JIT.raw_invoke` with the arguments on the VM stack (`jit_call_compiled`),
  otherwise into the old `run_vm`. Probe: hot is counted, `compiled? true`,
  call 160→45–82 ns.
- **NBF2** (`src/interp.cr`): `Interp#call2(f, a, b)` — an allocation-free
  entry point (want=1, result read from the stack); the `table.sort` comparator now
  goes through it (`src/stdlib/table_lib.cr`).
- **NBF3** (`src/stdlib/table_lib.cr`): `merge_sort` — bottom-up
  (iterative), one scratch buffer of size n, stability preserved
  (right run taken only on strict less). Diff test old vs new binary:
  identical output; vs lua5.1 — differences only in the order of equal
  elements (unspecified; our stability is intentional, as it was before the
  fix).

Checks: `crystal spec` 88/88 green (the tier-up threshold test was recalibrated
for the new counter: the chunk's entry call via `Interp#run` now also
bumps hotness); full clua suite — `sort-queue` **4.491 → 1.695 s**
(1.9x LuaJIT instead of 4.1x, the ≤2 s target is met), output_sha
`b598e9c5…` matches lua5.1/luajit; no regressions on the other benchmarks
(coro-mgr 19.4→14.4, veclib/series/spawn improved too).

### Original work order

1. NBF1 → `crystal spec` (all of it, especially jit_spec) + probe
   `tmp/sortprobe.cr` (expected: `hot > 500`, `compiled? true`, time/call
   drops) → `rake benchmark:clua sort-queue`.
2. NBF2 on top of NBF1 → the same checks.
3. NBF3 (independent of 1–2) → conformance + diff test on sorting
   (order of equal elements!) + benchmark.

Acceptance check: the benchmark output is unchanged
(`sort-queue 2000 143075067`, output_sha matches lua5.1/luajit),
time — target ≤ 2 s (currently 4.491): after NBF1+NBF2+NBF3 expected
~1.5–2 s, i.e. 1.4–1.8x LuaJIT instead of 4.1x.

## 4. Out of scope

`xr-update` (481x) and `coro-mgr` (87x) have a different profile (coroutines/
virtual calls) and were not diagnosed here; NBF1/NBF2 may
affect them incidentally, but they have to be measured separately.
