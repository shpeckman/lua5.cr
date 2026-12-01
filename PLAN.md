# lua5.cr — plan

A complete Lua 5.1 interpreter (+ LuaJIT extensions) **in Crystal**, with no native
Lua and no C layer at all. The goal is not "yet another Lua" but a **luabind for Crystal objects**:
scripts call Crystal classes directly, through macros and compile-time reflection,
with a shared GC and a shared exception model. The C API (`lua_State`, the stack, `lua_push*`)
is deliberately not implemented — it is precisely the source of the class of bugs we are
moving away from (compare: SIGSEGV in `strcmp` on `alife():object(nil)` — a typical
C-boundary bug, impossible here by construction).

The strategy is to **port MoonSharp (C#) module by module**, not to invent our own
solutions: MoonSharp has already walked this path (AST interpreter → bytecode VM →
interop layer) and its structure maps almost one-to-one onto Crystal.

---

## MoonSharp ↔ lua5.cr module mapping

| MoonSharp (C#)                    | lua5.cr (Crystal)                          | Phase               |
|-----------------------------------|--------------------------------------------|---------------------|
| Errors/                           | errors (in token.cr, value.cr)             | 1 ✅                 |
| Lexer/                            | lexer.cr, token.cr                         | 1 ✅                 |
| Parsing/                          | parser.cr, ast.cr                          | 1 ✅                 |
| Tree/ (AST interpreter)           | interp.cr                                  | 1 ✅                 |
| Runtime/ (metatables, dispatch)   | interp.cr (metatable section)              | 1 ✅                 |
| DataTypes/ (DynValue, Table…)     | value.cr                                   | 1 ✅                 |
| StdLib: base/math/table/string    | stdlib/{base,math,table_lib,string_lib}.cr | 1                   |
| StdLib: string patterns (lstrlib) | pattern.cr                                 | 1                   |
| Interop/ (our luabind)            | interop.cr                                 | 1 (slice), 4 (full) |
| StdLib: coroutine                 | stdlib/coroutine.cr                        | 3                   |
| Execution/ VM (bytecode)          | vm.cr + value.cr (struct Value)            | 3                   |
| StdLib: os/io/debug, Loaders      | stdlib/os.cr etc.                          | 2                   |
| — (not in MoonSharp)              | JIT                                        | 5 (optional)        |

The MVP (phase 1) repeats the evolution of MoonSharp itself: a tree interpreter first —
it is simpler for porting semantics and for debugging; the VM comes later.

---

## Phases

### Phase 0 — scaffolding ✅
shard project, CLI `bin/lua5`, spec runner for the conformance files.

### Phase 1 — MVP (semantic compatibility) ✅
- 5.1 lexer (+ `\x`/`\z` from LuaJIT), parser for the full 5.1 grammar.
- AST interpreter: closures/upvalues (via an Env chain with Cell), varargs,
  multiple returns/assignments, tail calls (a trampoline driven by the
  TailCall signal — deep `return f()` recursion does not overflow the stack).
- Metatables: `__index`/`__newindex` (chains, table|function), arithmetic,
  `__concat`, `__eq`, `__lt`/`__le` (+ `not (b < a)` fallback), `__len`,
  `__call`, `__tostring`, `__unm`, protected metatables.
- stdlib: base (pcall/xpcall/error with levels, select/unpack, next/pairs/
  ipairs, setmetatable, loadstring, assert, tonumber with a base), math (incl.
  fmod/modf/random), table (insert/remove/concat/sort), string: the basics +
  **a full port of the lstrlib pattern engine** (classes, quantifiers, `%b`, `%f`,
  backrefs, position and empty captures, find/match/gmatch/gsub, plain),
  string.format (d/i/x/o/e/f/g/s/q/c, flags, `*`), a minimal os.
- Interop slice: the `expose` macro + the `@[LuaMethod]` annotation, wrapping a
  Crystal object in userdata with methods; argument conversion driven by
  type restrictions. The full layer is phase 4.
- Conformance suite of `.lua` files in spec/conformance/.

Phase 1 DoD: all conformance files are green; `return f()` recursion of 1e6 iterations
without stack overflow; a typical SoC script with OOP (`setmetatable(t, {__index=...})`)
runs.

### Phase 2 — completing 5.1/LuaJIT ✅ (2026-11, except for the known list below)
- os.date/time complete, io (minimal), debug library complete: getinfo/
  getlocal/setlocal/getupvalue/setupvalue/traceback (db_errorfb format with
  the LEVELS1/2 ellipsis), **hooks** — `debug.sethook/gethook` per state
  (swapped along with the coroutine): line/call/return/count/"tail return" events;
  line events follow the traceexec rule (function entry, backward jumps,
  line change), call/return around C calls via virtual C frames.
- **Level walk with C frames**: native calls are registered on the
  native stack ({fn, fsize, args}) and interleaved with Lua frames by
  frame counter — `pcall(getfenv, 3)` in db.lua sees pcall's C frame.
  Tail calls: the frame is reused (Frame#tail_calls), the level walk yields
  virtual levels with what="tail" ("=(tail call)", func=nil, getfenv —
  a loud error). Coroutine frames are preserved after death by error
  (debug.traceback(co) works; the innermost level is the failed call).
- Codegen verified against luac 5.1.5: `local a` without an initializer does not emit
  LOADNIL at function start (the register window is nil-filled on frame
  entry — push_call/run_vm/fast-path, like luaD_precall), but in a loop body it
  does; FORPREP jumps to FORLOOP with the step pre-subtracted; FORLOOP
  is attributed to the `for` line (luaK_fixline); the implicit RETURN of the main
  chunk gets the line of the last token.
- goto/labels (5.2/LuaJIT), `//` — not included (real GSC LuaJIT code does
  not use them; add if needed).
- Known red lua5.1-tests (6 of 23, the rest are green):
  calls.lua:250 (lazy reader), gc.lua:107 (step counting),
  main.lua + all.lua (port of the lua.c CLI: os.execute), big.lua (also fails on
  the reference 5.1.5 x64 at line 11; the top-level yield at line 361 is rejected
  correctly — verified against the reference).

### Phase 3 — bytecode VM (port of MoonSharp Execution/Vm)
- Compilation of the AST → our own bytecode, switch-loop dispatch. ✅
  Execution uses a packed 64-bit format (op:8 | a:16s | b:20s | c:20s),
  `Proto#packed` — a fixed encoding that the JIT (phase 5) will read as well.
- **Value representation — investigation closed (2026-11)**: a Crystal union
  alias ALREADY IS a tagged layout of a fixed 16 bytes
  (type_id + payload); a hand-written `struct Value` with tag+fields comes out at
  24–32 bytes — worse. NaN-boxing (8 bytes) for interpreter containers is
  blocked by Boehm GC: a pointer hidden in a NaN pattern is invisible
  to the conservative scanner → premature collection. Conclusion: for
  interpreter speed, changing the representation gains nothing; boxing
  is addressed at the JIT stage — there values live unboxed in registers
  and stack spills follow the JIT frame discipline (see "JIT", item 2).
- Coroutines: a value stack per coroutine (not Crystal fibers) — a port of the
  `resume`/`yield`/wrap semantics, including yield across metamethods (forbidden in 5.1 —
  a clean error). ✅ (2026-11): `LuaCoroutine` with its own stack/frames/
  open-upvalue registry (swapped into Interp as a whole — a shared registry would
  cause capture collisions by index), `YieldSignal` unwind + `@yield_call`
  context in the coroutine; yield is legal only at depth 1 with no Crystal frame
  in the chain (`@entry_stack`/`@call_depth`), otherwise a clean error
  "across a Crystal call boundary" (pcall catches it — as in PUC 5.1).
- The interpreter is not removed: it stays as the fallback forever.

### Phase 4 — Interop: full luabind (port of MoonSharp Interop/) ✅ (2026-11)
- Annotations: `@[LuaMethod]` (methods), `@[LuaProperty]` (getters/setters as
  Lua fields via function-valued `__index`/`__newindex`), `@[LuaConstructor]`
  (on `initialize`; inherited by subclasses without redeclaration).
- Inheritance: an ancestor's methods/properties/constructors are visible from Lua via
  `__index` chains of method tables and via getters/setters walking the class
  chain; `Klass.new(...)` from Lua — `interp.expose_class`.
- Overloads: a runtime dispatcher on the types of the arguments on the stack (port of
  luabind `match_signature`: kind signatures are generated at compile time,
  exact/weak matches are scored; a single overload is called
  directly for the sake of precise error messages).
- Converters in both directions: Int32/64, Float64, String, Bool, nilable
  (`T?` → `arg_t_opt`), `Array(String|Float64|LuaValue)` ↔ table
  (with a loud error on holes), any `Exposable` classes as userdata;
  extensible with your own `arg_t`/`ret` overloads.
- Error model: a Lua error maps to a Crystal exception and back without loss;
  `error(table)` reaches pcall as the same table; foreign Crystal
  exceptions raised in methods are wrapped in a Lua error (`call_native`) and
  caught by `pcall`.
- A known Crystal quirk: a method that always raises
  is inferred as NoReturn, and the compiler replaces the proc body
  ("can't execute") — the generated procs are wrapped in a
  rescue-and-reraise.

### Phase 5 — JIT (in progress)
The detailed working plan is in **JIT.md** (architecture, milestones M0–M6, criteria,
risks). **Status: M0 ✅, M1 ✅ (LLVM ORC end-to-end, fib 2.1×), M2 ✅
(full opcode coverage via helpers), M2.1 ✅ (2026-11-07: hot fixes for
miscompiles + back-edge hotness with OSR entry), M3.1 ✅ (data
specialization), M3.2 ✅ (2026-11-07: -O2 IR pipeline, inlined back-edge gates,
direct JIT→JIT calls, a flat string-key table with an inline probe for
GETTABLE/SETTABLE/SELF), M3.3 ✅ (2026-11-07: loop-carried SSA/phi for
numeric for loops), M3.4 ✅ (2026-11-07: type feedback — per-pc
sampling of operand shapes, polymorphic arithmetic/comparisons without deopt churn,
recompilation when the mask widens; fixed tier-up of callees from JIT calls),
M3.5 ✅ (2026-11-07: fixed the window of the inline string-key probe — `+smask`
in the index shifted the window to home−1 and dropped every probe into the helper ever since
M3.2; murmur mixer `Lua.slot_hash` instead of a Fibonacci hash; fast1 path
for numeric builtins; nbody 2.64→1.55s, 1.34× faster than lua5.1),
M3.6 ✅ (2026-11-07: speculative GETTABLE/SETTABLE/SELF — miss guards
go to deopt instead of a helper merge when the feedback is pure FB_TMISS, provenance survives
on the fast path; the sampler is jit_deopt itself; drift recompilation ahead of the
OSR continuation, clearing osr_blocked — cures the crawl of once-called frames
after a single speculative miss), M3.7 ✅ (2026-11-08: cross-block
SSA/phi merge of numeric provenance — a static dataflow fixpoint over the
CFG, f64 phis on merge and jump-entry blocks, OSR guard chains; along the way,
three bug fixes: kill_all in the emitter's terminating deopt paths (had been wiping
provenance mid-codegen since M1), cap fb_gen=3 when >3 pcs widen
(perpetual deopt churn), load factor 0.7→0.5 for the flat string table; fft −17%,
benchmarks became build-independent),
M5 ✅ partially (2026-11-08: **hot-call inlining** — per-pc call-site
feedback (interpreter + jit_dispatch_call), inlining of pure arithmetic
callees of ≤64 opcodes behind a closure-identity guard in the frame's shadow window,
a guard deopt restarts the CALL, drift via snapshots of the callee's feedback; **inlined
GETUPVAL** — the upvalue cell is read directly with three loads, with no
helper; **inlined fast1 calls** — a math.* builtin behind a tag+identity guard
through the C wrapper jit_fast1 (nbody: dispatch 20M→3, −37%); along the way, a NEQ
NaN bug fix (UNE); spectral-norm −54% in total (3.8× vs lua5.1), nbody
−37% (3.4×); what remains of M5 is escape analysis of simple tables).
M5.2 ✅ (2026-11-08: **weak tick on the back-edge** — while weak tables are alive,
a JIT loop runs the same weak-GC tick as the interpreter and stays in
machine code (previously — a permanent deopt of every loop after the first
weak table in the process); protos with closures deopt — a `__gc` finalizer
can write captured slots behind the phi's back; along the way: the cross-block
phi merge of @tabs/@skeys was measured and reverted as a zero delta — LLVM LICM/GVN
already hoists these guards, and the table guards are not part of the arithmetic floor).
M7.1/M7.2 ✅ (2026-11-08, on explicit request: **fasta −41% (3.90→2.31),
array3d −32% (6.20→4.20)**): unboxed f64 arrays in tables
(GC.malloc_atomic — outside Boehm's conservative scan, array3d GC share
45%→0); TFORCALL is emitted in the JIT + back-edge hotness in the VM (for-in main
chunks did not tier up); removed the bail-out on the VARARG opcode (vararg/loadstring
chunks — the bulk of fasta); an interpreter FB_TMISS sampler for
SETTABLE (the fast form from raw_set — the very first compilation is already polymorphic,
fasta churn 25 compilations/21 deopts → 4/0). What remains of array3d/fasta is
the call path (81M builtin calls in array3d) = M4.
M4.1 ✅ (2026-11-08: **a slice of M4 — the call path of native builtins**:
per-pc native feedback from the interpreter and jit_dispatch_call (gate
`!@current_co` + early return — without the gate, coro-mgr paid +11% for a write
that is useless there), `emit_call_native` — a tag+identity+hooks-off
guard and a single C-ABI hop `jit_call_native`→`jit_native_call` instead of the chain
dispatch→call_value→call_native→store_results; **inline GETGLOBAL probe**
— a constant string key, env/mt guards, the same flat SSlot probe, a miss
→ helper without deopt; array3d **4.20→3.50 (−17%)**, full suite with no
regressions). Remaining in M4: TAILCALL, constant folding.
M4.2 ✅ (2026-11-08: **warmup churn** — a GETTABLE FB_TMISS sampler in the
interpreter (mirror of the M7.2 SETTABLE one, `fast_num_key?`), lap batching
of widening recompilations (deopt → 50 interpreted back-edges → one
recompilation for the whole lap; chains of 11→7 gens); a futility block for
short-lived generations — a negative result, disabled by
default (the winner, veclib, converges on the last gen — ex-ante
indistinguishable from the perpetual churner xr-update); xr-update 1.69→1.50 (−12%),
the rest at par).
M4.3 ✅ (2026-11-08: **pairs path** — allocation-free `next()`
(Interp#ret2 scratch: 2.4M arrays per benchmark — Boehm churn), TFORCALL behind
a native identity guard (`emit_tforcall_native` + feedback from the
interpreter's TFORCALL), LLVM SLP vectorization turned off (it burned time
on GEP chains of slots; loop vectorization kept — fft is +15% without it);
xr-update overall **1.69→1.40 (−17%)**, the rest at par. Remaining in M4:
TAILCALL, constant folding, polymorphic table helpers.
Next up — M4 and phi for non-innermost loops. In brief:
tier-up from interpreter to JIT by hotness, at function
granularity; values in the JIT are unboxed doubles in registers under the
invariant "live values are always reachable from scanned memory";
runtime calls only via `fun`; errors as return codes; the emitter is
LLVM ORC (v1), our own AArch64 DynAsm-style one (v2).

---

## JIT: what to lay down NOW so it can be bolted on later

Code generation in a "Crystal only, zero C" world:

1. **Substrate** — the bytecode VM from phase 3. The JIT compiles hot bytecode functions.
   A JIT cannot be bolted onto the AST walker, so phase 3 is mandatory.

2. **Value representation** — a fixed-size `struct Value` (phase 3).
   Generated code reads the tag and payload directly; if a value is scattered
   across Crystal objects, there is no cheap type check and the JIT becomes pointless.

3. **Call boundary** — through Crystal `fun` (extern, C calling convention). This is NOT
   a "C layer": not a single line of C code, all the logic is in Crystal, and `fun` is only a
   signature declaration through which machine code calls runtime helpers
   (table allocation, metamethod calls, tonumber, etc.). Never call ordinary `def`s
   from the JIT: the ABI of ordinary Crystal methods is not stable.

4. **Exceptions/errors** — Crystal exceptions are NOT unwound through
   JIT frames (landing pads/personality routines are not our business). An error travels
   as a return code through JIT frames (as in the VM) and is converted to a Crystal exception
   at the outer call boundary. Starting with phase 3, errors in the VM loop
   also move to return codes — a single mechanism.

5. **GC** — allocations only through runtime helpers (fun wrappers over the Crystal
   allocator). Boehm scans the stack/registers conservatively: it sees values in
   JIT frames without any help from us, no extra tuning needed.

6. **Call frames** — interpreted and JIT frames coexist, calling each other in both
   directions; the frame layout is fixed in phase 3 (the value stack in a frame is
   just an array of Value). Coroutines: JIT plus coroutine switching means stitching
   problems, as in LuaJIT; coroutines keep running in the interpreter
   (no JIT inside coroutines is an acceptable v1 limitation).

7. **Emitter implementation** — chosen in phase 5:
   - **LLVM ORC** via the llvm shard: we generate IR, and LLVM takes care of
     calling conventions/unwinding; a runtime dependency on the LLVM libraries (Crystal itself
     is built on LLVM, so it is not foreign).
   - **Our own emitter** (DynAsm style): opcode bytes + mmap/mprotect;
     zero dependencies, but x86-64 and AArch64 have to be written by hand.

Expectations: an interpreter in Crystal is native code, not an "interpreter
of an interpreter"; the JIT gives a speedup relative to OUR interpreter/VM.
Racing LuaJIT is not the goal — the goal is full semantics + a native luabind.

---

## Testing

- `crystal spec`: unit tests for the lexer/parser/interpreter + conformance
  `.lua` files (spec/conformance/*.lua — assert-based, run through bin/lua5).
- Differential testing against the system luajit (where installed): one file →
  two runs → diff stdout. Catches discrepancies in number formatting,
  patterns and errors.
- Every phase ends with a run of lua5.1-tests (github.com/lua/lua,
  branch 5.1, test/) with a recorded list of known discrepancies.

## Risks / principles

- Strings are bytes, not UTF-8 (all string operations are byte-wise).
- Numbers are doubles only (5.1 semantics), printed with `%.14g`.
- `error()` with a table/number reaches pcall as is (no tostring).
- `pairs` order is the insertion order of the Crystal hash (Lua does not specify it;
  a fixed order is better than a random one for diff tests).
- The AGENTS rule carries over here: no silent degradation — an unfamiliar
  construct = a loud error, not an empty result.
