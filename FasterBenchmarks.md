# FasterBenchmarks — where and how to catch up with LuaJIT

Date: 2026-11-08. Report from `rake benchmark:report`, min-of-3:
lua5.1 `81cc6da`, luajit `f39267a`, clua `b095ec0`.

## 1. Baseline

| bench           | lua5.1 | luajit | clua | clua/jit | what's in the hot loop                                |
|-----------------|--------|--------|------|----------|-------------------------------------------------------|
| nbody           | 4.206  | 0.405  | 1.893| 4.7x     | ~12 string-keyed table accesses (`bj.x`, `bj.vx=…`) + native `sqrt`; no Lua calls |
| fannkuch        | 2.504  | 0.403  | 0.892| 2.2x     | integer arithmetic + array accesses                   |
| spectral-norm   | 12.011 | 0.304  | 5.896| 19.4x    | `A(i,j)` — Lua closure, 125M calls; upvalue accesses  |
| binary-trees    | 1.205  | 0.303  | 1.192| 3.9x     | table/closure allocation (allocation-bound)           |
| nsieve          | 1.703  | 0.402  | 1.093| 2.7x     | "sieve" table, numeric keys                           |
| mandelbrot      | 6.208  | 0.504  | 1.393| 2.8x     | pure float arithmetic; no calls, no tables            |
| series          | 0.704  | 0.303  | 0.592| 2.0x     | `f(omegan*x)` — **native** `math.sin`/`cos`, `^`      |
| partialsums     | 1.504  | 0.403  | 0.793| 2.0x     | `Alt(i)`, `Denom(i)` — 1–2 Lua calls per iteration    |
| recursive-fib   | 2.907  | 1.814  | 1.793| 1.0x     | recursion; LuaJIT is weak at deep recursion (traces abort) — parity, not a win |
| array3d         | 5.306  | 0.204  | 5.998| 29.4x    | generic-for (`TFORCALL`!) + the `arr:set` method + `image[pos]=p` |
| fasta           | 2.305  | 0.803  | 4.294| 5.3x     | strings, random, tables                               |
| scimark-fft     | 24.624 | 0.903  | 7.898| 8.7x     | number tables + float arithmetic, loops               |

LuaJIT runs array3d as a single fused trace "without a
single call" (call forwarding: the iterator and `array_set` bodies are
inlined into the trace, ~7.5 ns/iter ≈ a couple dozen instructions); we take
~220 ns/iter — an interpreted generic-for + two real calls with guards.

## 2. Diagnosis from profiles (perf, 2026-11-08)

- **array3d**: ~45% of wall-clock time is `GC_mark_from` across all
  Boehm GC threads (27M boxed `image` elements = 432 MB
  of memory to scan). The main generic-for loop **does not compile**:
  `TFORCALL` → `CompileBail` (`src/jit/compiler.cr:756`) — the whole loop
  is interpreted; the single OSR attempt fails. Only
  `array_set` and the iterator get compiled.
- **spectral-norm**: ~70% of time in JIT code + **7.2% `jit_getupval`**
  — every upvalue access goes through a helper. The bulk is 125M calls to
  `A(i,j)` with no inlining: each one costs ~12 guard loads in
  `emit_call_fast` (`src/jit/compiler.cr:1202`) + bookkeeping.
- **partialsums**: the post-optimization IR (`LUA5_JIT_DUMP`) shows
  1–2 JIT→JIT calls to `Alt`/`Denom` per iteration, each with the full
  guard chain (compiled-tag, arity, vararg, coroutine, hooks, depth,
  stack-cap) + nil-fill of the results + memcpy of the arguments.
- **scimark-fft**: ~100% of time in JIT code; every table access
  carries a guard chain (table tag, metatable, integer-key check
  ×2, bounds, hole-check) + boxing into 16-byte `{i32,i64}`
  (`emit_gettable`/`emit_settable`).
- **mandelbrot**: after the back-edge, the numeric provenance of registers is lost
  (except FORLOOP ctrl/limit/step) → tag-checks (`numok/numbad` chains)
  are redone every iteration.
- ORC compilation itself is cheap (~0.2 s per fft run),
  the OSR threshold of 500 fires wherever there are loops; the partial
  rewrite profiles were a measurement artifact.

## 3. Mechanisms (ranked by impact × chance to overtake × coverage)

### FB1 — Loop-carried numeric SSA / guard hoisting (extension of M3.7)

The widest cluster: **mandelbrot, scimark-fft, nbody, nsieve,
fannkuch** (5 benchmarks). Technically the cheapest — not a new mechanism,
but an extension of the existing loop-SSA (currently only for
ctrl/limit/step in `emit_forloop`, `src/jit/compiler.cr:1101`) to all
registers: the fact "R[x] is a number", valid on loop entry, is carried
through the phi at the loop header unless the body kills it. Removes
per-iteration tag-checks and repeated table guards.

Chance to overtake: **mandelbrot and fannkuch (2.0–2.8x) — realistic**.

### FB2 — Inlining hot Lua calls (M5 from JIT.md)

The most dramatic: **spectral-norm (19.4x → potentially 2–3x),
partialsums, part of series, part of array3d**. Small leaf prototypes
(A is 3 instructions of pure arithmetic) are inlined into the callsite with
an identity guard on the closure + an arity/type guard; deopt on
guard failure. This is the counterpart of LuaJIT's call forwarding.

Alongside FB2, at a minimum:
- **Inline GETUPVAL** — trivial given how `UpValue` is laid out
  (`src/value.cr:971`: open = `stack`+`idx`, closed = `value`):
  a couple of loads instead of a call. An immediate −7% on spectral-norm, and it helps
  every closure in a loop.

Chance to overtake: **partialsums, series — realistic** (needs ~2x on
a numeric loop).

### FB3 — TFORCALL (generic-for) in the JIT + unboxed Float64 arrays

- `TFORCALL` currently aborts compilation of the whole prototype
  (`src/jit/compiler.cr:756`) → the main loop of array3d (and any code with
  `for … in pairs/t:iter()`) is interpreted.
- A speculative unboxed array part in `LuaTable`: an array holding
  only numbers is stored in a separate `Float64[]` buffer; a non-number
  appearing → repack/deopt. Three wins: half the memory, Boehm
  does not scan the buffer for pointers (array3d: 45% GC!), LLVM gets
  clean `double[]` loads/stores and can vectorize fft.

A full win on array3d is unlikely (it would take ~29x against LuaJIT's single
fused trace); 3–5x is realistic.

### FB4 — Direct calls to native functions from the JIT

**series** (`f` = `math.sin`/`cos` — native, so M5 does not apply), nbody
(`sqrt`). The groundwork is there: `fast1 : (Float64 -> Float64)?` in
`src/value.cr:1141`. Needed: an inline cache of the native function pointer
at the callsite (identity guard) + a direct call, bypassing `jit_dispatch_call`
and the native frame, where semantics allow.

## 4. What we WON'T win (don't spend effort)

- **binary-trees** — allocation-bound: LuaJIT does bump allocation in its own
  GC, we do Boehm malloc through a helper. Overtaking = inline allocation,
  a big effort for a single benchmark.
- **fasta** — string concatenation + random; LuaJIT's advantage is systemic.
- **recursive-fib** — already at parity (1.793 vs 1.814, ~1.2% is min-of-3 noise);
  the lead can only be widened with a cheaper call path; inlining recursion
  is impossible.

## 5. Order of work

1. **FB1** loop-SSA — cheapest, 5 benchmarks, the starting point for everything else
   (after it, the contribution of FB2–FB4 can be measured more cleanly).
2. **GETUPVAL inlining** (hours of work, an isolated piece).
3. **FB2** M5 inlining — spectral-norm/partialsums.
4. **FB4** native calls — series.
5. **FB3** TFORCALL → then unboxed arrays (the biggest piece,
   touches `LuaTable` and GC invariants).

After each step — `rake benchmark:report` + a perf profile of the worst ones
(method below). Success criterion for FB1: the `numok/numbad` chains disappear
from the loop body in `*-post.ll` (dumped via `LUA5_JIT_DUMP=dir`).

## 6. Verification method

```sh
# profile the worst benchmark
perf record -g -- bin/lua5 bench/vendor/LuaJIT-test-cleanup/bench/<b>.lua <param>
perf report --stdio --no-children --percent-limit 1

# IR dump (pre/post optimization)
LUA5_JIT_DUMP=/tmp/jd bin/lua5 … ; ls /tmp/jd/*-post.ll

# tier-up trace (what compiled / what bailed)
LUA5_JIT=trace bin/lua5 … 2>&1 | grep -E 'compiled|bail'

# interpreter only (isolates the JIT's contribution)
LUA5_JIT_THRESHOLD=999999999 bin/lua5 …
```

Kill switches for bisection: `LUA5_JIT_FASTCALL`, `LUA5_JIT_EDGE`,
`LUA5_JIT_PHIMERGE`, `LUA5_JIT_PIPELINE` (`src/jit/compiler.cr:146`).
