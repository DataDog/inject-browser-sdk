-- Unless explicitly stated otherwise all files in this repository are licensed
-- under the Apache 2.0 License. This product includes software developed at
-- Datadog (https://www.datadoghq.com/).
--
-- Copyright 2025-Present Datadog, Inc.

module
prelude
public import Trusted.MirSemantics

@[expose] public section

namespace Spec

open Trusted.MirAst Trusted.MirSemantics

/-! # Formal Specification of the Byte Search & Skip Harness (`byte_search.rs`)

Specifies MIR Profile v2 total safety (`SpecsV2.safety := fun _ _ => True` — zero UB,
zero out-of-bounds panics, zero integer overflow, guaranteed termination, and exact
preservation of caller memory across all valid `&[u8]` slices of arbitrary length) plus
exact first-occurrence and skip-bound semantics for all 6 functions:

- `memchr_scalar(needle, haystack) -> Option<usize>`
- `memchr2_scalar(needle1, needle2, haystack) -> Option<usize>`
- `memchr3_scalar(needle1, needle2, needle3, haystack) -> Option<usize>`
- `skip_to(needle, haystack) -> usize`
- `skip_to2(needle1, needle2, haystack) -> usize`
- `skip_to3(needle1, needle2, needle3, haystack) -> usize`
-/

/-- Read the `i`-th initialized byte of a `&[u8]` slice `(p, len)` from `cm`, as a `Nat`
in `0..255`. Returns `none` if out of bounds, missing allocation, or uninitialized. -/
noncomputable def sliceByteNat? (cm : CallerMemory) (p : PtrVal) (i : Nat) : Option Nat :=
  match p.allocId with
  | none => none
  | some aid =>
    match findAllocation aid cm.allocations with
    | none => none
    | some a =>
      match Trusted.MirSemantics.getElem? a.bytes (p.offsetBytes.toNat + i) with
      | some (.init b _) => some b.toNat
      | _ => none

/-- Extract an unsigned integer argument as a `Nat`. -/
noncomputable def argUintNat? (w : IntWidth) : Val → Option Nat
  | .scalar sv => if IntWidth.beq sv.width w && !sv.signed then some sv.bits.toNat else none
  | _ => none

/-- Extract a `&[u8]` slice wide pointer `(p, len)` from a MIR value. -/
def argSlice? : Val → Option (PtrVal × Nat)
  | .slicePtr p len => some (p, len.toNat)
  | _ => none

/-- Exact first-occurrence predicate for `Option<usize>` matching byte predicate `pred`. -/
noncomputable def isFirstMatchOpt (cm : CallerMemory) (p : PtrVal) (len : Nat)
    (pred : Nat → Prop) (ret : Val) : Prop :=
  match ret with
  | .optionVal none =>
    ∀ j : Nat, j < len → ∃ b : Nat, sliceByteNat? cm p j = some b ∧ ¬ pred b
  | .optionVal (some (.scalar sv)) =>
    IntWidth.beq sv.width .isize = true ∧
    sv.signed = false ∧
    sv.bits.toNat < len ∧
    (∃ b : Nat, sliceByteNat? cm p sv.bits.toNat = some b ∧ pred b) ∧
    (∀ j : Nat, j < sv.bits.toNat → ∃ b : Nat, sliceByteNat? cm p j = some b ∧ ¬ pred b)
  | _ => False

/-- Exact skip-length predicate for `usize` matching byte predicate `pred`:
returns `k ≤ len` such that every byte before `k` fails `pred` (safe to skip) and
if `k < len` then byte `k` satisfies `pred` (never stops early). -/
noncomputable def isFirstSkipLen (cm : CallerMemory) (p : PtrVal) (len : Nat)
    (pred : Nat → Prop) (ret : Val) : Prop :=
  match ret with
  | .scalar sv =>
    IntWidth.beq sv.width .isize = true ∧
    sv.signed = false ∧
    sv.bits.toNat ≤ len ∧
    (∀ j : Nat, j < sv.bits.toNat → ∃ b : Nat, sliceByteNat? cm p j = some b ∧ ¬ pred b) ∧
    (sv.bits.toNat < len → ∃ b : Nat, sliceByteNat? cm p sv.bits.toNat = some b ∧ pred b)
  | _ => False

noncomputable def firstMatchProbe (cm : CallerMemory) (ptr : PtrVal) (len : Nat)
    (delimiter : Nat → Prop) (count probe : Nat) : Prop :=
  count ≤ len ∧
  (count < len → ∃ byte, sliceByteNat? cm ptr count = some byte ∧ delimiter byte) ∧
  (probe < count → ∃ byte, sliceByteNat? cm ptr probe = some byte ∧ ¬ delimiter byte)

noncomputable def stepPrefix {State : Type} (cm : CallerMemory) (ptr : PtrVal)
    (step : State → Nat → Option State) (initial : State) : Nat → Option State
  | 0 => some initial
  | index + 1 =>
    match stepPrefix cm ptr step initial index, sliceByteNat? cm ptr index with
    | some state, some byte => step state byte
    | _, _ => none

noncomputable def silentSkip (cm : CallerMemory) (ptr : PtrVal) (len : Nat)
    (delimiter : Nat → Prop) (ret : Val) : Prop :=
  isFirstSkipLen cm ptr len delimiter ret ∧
  match ret with
  | .scalar result =>
    (∀ probe, firstMatchProbe cm ptr len delimiter result.bits.toNat probe) ∧
    (∀ count, firstMatchProbe cm ptr len delimiter count result.bits.toNat →
      count = result.bits.toNat) ∧
    ∀ (State : Type) (step : State → Nat → Option State) (bulk : Nat → State),
      (∀ index, index < result.bits.toNat → ∀ byte, sliceByteNat? cm ptr index = some byte →
        ¬ delimiter byte → step (bulk index) byte = some (bulk (index + 1))) →
      stepPrefix cm ptr step (bulk 0) result.bits.toNat = some (bulk result.bits.toNat)
  | _ => False

/-- Helper: body `defId` terminates normally on every valid Profile v2 query, preserves
caller memory identically, and satisfies `post q ret`. -/
noncomputable def bodyTotalPostV2 (p : Program) (defId : DefId)
    (post : Query → Val → Prop) : Prop :=
  match Trusted.MirSemantics.getElem? p.bodies defId with
  | none => False
  | some body =>
    ∀ q : Query,
      ValidEntryArgsV2 body q →
      let ep := entryProgForBody p defId
      let termPost : TerminalOut → Prop := fun out =>
        match out with
        | .returned retOut => retOut.callerMem = q.callerMem ∧ post q retOut.ret
        | _ => False
      WellFormedV2 ep q ∧
      SatisfiesPostV2 ep q termPost ∧
      (¬ DivergesV2 ep q) ∧
      ∃ out : TerminalOut, BehaviorV2 ep q out ∧ termPost out

/-- 0: `memchr_scalar(needle, haystack) -> Option<usize>` -/
noncomputable def specMemchr1 (p : Program) (defId : DefId) : Prop :=
  bodyTotalPostV2 p defId fun q ret =>
    match q.args with
    | [nVal, sVal] =>
      match argUintNat? .i8 nVal, argSlice? sVal with
      | some n, some (ptr, len) =>
        isFirstMatchOpt q.callerMem ptr len (fun b => b = n) ret
      | _, _ => False
    | _ => False

/-- 1: `memchr2_scalar(needle1, needle2, haystack) -> Option<usize>` -/
noncomputable def specMemchr2 (p : Program) (defId : DefId) : Prop :=
  bodyTotalPostV2 p defId fun q ret =>
    match q.args with
    | [n1Val, n2Val, sVal] =>
      match argUintNat? .i8 n1Val, argUintNat? .i8 n2Val, argSlice? sVal with
      | some n1, some n2, some (ptr, len) =>
        isFirstMatchOpt q.callerMem ptr len (fun b => b = n1 ∨ b = n2) ret
      | _, _, _ => False
    | _ => False

/-- 2: `memchr3_scalar(needle1, needle2, needle3, haystack) -> Option<usize>` -/
noncomputable def specMemchr3 (p : Program) (defId : DefId) : Prop :=
  bodyTotalPostV2 p defId fun q ret =>
    match q.args with
    | [n1Val, n2Val, n3Val, sVal] =>
      match argUintNat? .i8 n1Val, argUintNat? .i8 n2Val, argUintNat? .i8 n3Val, argSlice? sVal with
      | some n1, some n2, some n3, some (ptr, len) =>
        isFirstMatchOpt q.callerMem ptr len (fun b => b = n1 ∨ b = n2 ∨ b = n3) ret
      | _, _, _, _ => False
    | _ => False

/-- 3: `skip_to(needle, haystack) -> usize` -/
noncomputable def specSkipTo1 (p : Program) (defId : DefId) : Prop :=
  bodyTotalPostV2 p defId fun q ret =>
    match q.args with
    | [nVal, sVal] =>
      match argUintNat? .i8 nVal, argSlice? sVal with
      | some n, some (ptr, len) =>
        silentSkip q.callerMem ptr len (fun b => b = n) ret
      | _, _ => False
    | _ => False

/-- 4: `skip_to2(needle1, needle2, haystack) -> usize` -/
noncomputable def specSkipTo2 (p : Program) (defId : DefId) : Prop :=
  bodyTotalPostV2 p defId fun q ret =>
    match q.args with
    | [n1Val, n2Val, sVal] =>
      match argUintNat? .i8 n1Val, argUintNat? .i8 n2Val, argSlice? sVal with
      | some n1, some n2, some (ptr, len) =>
        silentSkip q.callerMem ptr len (fun b => b = n1 ∨ b = n2) ret
      | _, _, _ => False
    | _ => False

/-- 5: `skip_to3(needle1, needle2, needle3, haystack) -> usize` -/
noncomputable def specSkipTo3 (p : Program) (defId : DefId) : Prop :=
  bodyTotalPostV2 p defId fun q ret =>
    match q.args with
    | [n1Val, n2Val, n3Val, sVal] =>
      match argUintNat? .i8 n1Val, argUintNat? .i8 n2Val, argUintNat? .i8 n3Val, argSlice? sVal with
      | some n1, some n2, some n3, some (ptr, len) =>
        silentSkip q.callerMem ptr len (fun b => b = n1 ∨ b = n2 ∨ b = n3) ret
      | _, _, _, _ => False
    | _ => False

/-- Lookup a body index by its compiler identity string so the specification is
independent of capture body ordering. -/
noncomputable def findBodyIdLoop (target : String) : List Body → Nat → Option DefId
  | [], _ => none
  | b :: rest, idx =>
    if b.identity == target then some idx else findBodyIdLoop target rest (idx + 1)

noncomputable def specByIdentity (p : Program) (ident : String)
    (specFn : Program → DefId → Prop) : Prop :=
  match findBodyIdLoop ident p.bodies 0 with
  | none => False
  | some id => specFn p id

noncomputable def property (p : Program) : Prop :=
  specByIdentity p "rust-path-v1::memchr_scalar" specMemchr1 ∧
  specByIdentity p "rust-path-v1::memchr2_scalar" specMemchr2 ∧
  specByIdentity p "rust-path-v1::memchr3_scalar" specMemchr3 ∧
  specByIdentity p "rust-path-v1::skip_to" specSkipTo1 ∧
  specByIdentity p "rust-path-v1::skip_to2" specSkipTo2 ∧
  specByIdentity p "rust-path-v1::skip_to3" specSkipTo3

/-- Combined Profile v2 specification:
- `safety`: unconditional (`True`) — all 6 functions are UB/panic/overflow-free on every valid slice.
- `property`: exact first-occurrence and skip-bound contracts for all 6 functions. -/
noncomputable def specs : SpecsV2 :=
  ⟨fun _ _ => True, property⟩

end Spec

end
