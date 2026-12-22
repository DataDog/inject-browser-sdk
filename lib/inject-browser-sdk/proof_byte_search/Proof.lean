-- Unless explicitly stated otherwise all files in this repository are licensed
-- under the Apache 2.0 License. This product includes software developed at
-- Datadog (https://www.datadoghq.com/).
--
-- Copyright 2025-Present Datadog, Inc.

module
prelude
import Init.Omega
import Init.RCases
import Init.Data.Bool
import Init.Data.Nat.Lemmas
import Anneal.MirWp.Scalars
import Anneal.MirWp.V2StepShield
import Anneal.MirWp.V2ReturnMem
import Spec
public import Expected

namespace ByteSearchProof

open Trusted.MirAst Trusted.MirSemantics Anneal.MirWp

/-! # Formal Verification of `byte_search.rs` (Anneal MIR Profile v2)

Proves `Expected.claim` (`UnitTheoremV2`) for all 6 functions in `byte_search.rs`:
- `body_0`: `memchr_scalar`
- `body_1`: `memchr2_scalar`
- `body_2`: `memchr3_scalar`
- `body_3`: `skip_to`
- `body_4`: `skip_to2`
- `body_5`: `skip_to3`
-/

/-! ## Section 1: Arithmetic, List, and Slice Memory Helpers -/

private theorem nat_pow_2_8 : Nat.pow 2 8 = 256 := rfl
private theorem nat_pow_2_63 : Nat.pow 2 63 = 9223372036854775808 := rfl
private theorem nat_pow_2_64 : Nat.pow 2 64 = 18446744073709551616 := rfl
private theorem nat_pow_2_128 :
    Nat.pow 2 128 = 340282366920938463463374607431768211456 := rfl

private theorem isizeMaxBytes_eq : isizeMaxBytes = 9223372036854775808 := rfl

private theorem bv128_toNat_lt {n : Nat} (h : n < Nat.pow 2 128) :
    (BitVec.ofNat 128 n).toNat = n :=
  toNat_bvOfNat_128 h

private theorem truncateBits_i8_of_lt {n : Nat} (h : n < 256) :
    truncateBits .i8 (BitVec.ofNat 128 n) = BitVec.ofNat 128 n :=
  truncateBits_ofNat_of_lt .i8 h

private theorem truncateBits_isize_of_lt {n : Nat} (h : n < Nat.pow 2 64) :
    truncateBits .isize (BitVec.ofNat 128 n) = BitVec.ofNat 128 n :=
  truncateBits_ofNat_of_lt .isize h

private theorem u8_lt_2_128 {n : Nat} (h : n < 256) : n < Nat.pow 2 128 := by
  have h128 := nat_pow_2_128; omega

private theorem u64_lt_2_128 {n : Nat} (h : n < Nat.pow 2 64) : n < Nat.pow 2 128 := by
  have h64 := nat_pow_2_64; have h128 := nat_pow_2_128; omega

private theorem isize_lt_2_64 {n : Nat} (h : n < isizeMaxBytes) : n < Nat.pow 2 64 := by
  have h64 := nat_pow_2_64; have his := isizeMaxBytes_eq; omega

private theorem isize_succ_lt_2_64 {i len : Nat} (hi : i < len) (hlen : len < isizeMaxBytes) :
    i + 1 < Nat.pow 2 64 := by
  have h64 := nat_pow_2_64; have his := isizeMaxBytes_eq; omega

private theorem uint8_toNat_lt (b : UInt8) : b.toNat < 256 := b.toBitVec.isLt

private theorem uint64_toNat_lt (u : UInt64) : u.toNat < Nat.pow 2 64 := u.toBitVec.isLt

private theorem isAligned_zero (a : Allocation) (off : Nat) :
    isAligned a off 0 = true := by
  unfold isAligned
  have h0 : Nat.ble 0 a.alignLog2 = true := by
    cases a.alignLog2 <;> rfl
  have h1 : Nat.mod off (Nat.pow 2 0) = 0 := Nat.mod_one off
  rw [h0, h1]
  rfl

/-- Extract the initialized byte at index `off + i` when
`isSliceAllInit ((bs.drop off).take len) = true` and `i < len` and `off + len ≤ bs.length`. -/
private theorem drop_take_one_init_of_allInit :
    ∀ (bs : List AllocByte) (off len i : Nat),
      off + len ≤ bs.length →
      i < len →
      isSliceAllInit ((bs.drop off).take len) = true →
      ∃ (b : UInt8) (prov : Option AllocId),
        Trusted.MirSemantics.getElem? bs (off + i) = some (.init b prov) ∧
        (bs.drop (off + i)).take 1 = [.init b prov]
  | [], off, len, i, hBnd, hi, _ => by
    have : off + len ≤ 0 := hBnd
    omega
  | x :: xs, 0, len, 0, _, hi, hInit => by
    cases len with
    | zero => omega
    | succ len' =>
      change isSliceAllInit (x :: xs.take len') = true at hInit
      cases x with
      | uninit => cases hInit
      | init b prov => exact ⟨b, prov, rfl, rfl⟩
  | x :: xs, 0, len, i + 1, hBnd, hi, hInit => by
    cases len with
    | zero => omega
    | succ len' =>
      change isSliceAllInit (x :: xs.take len') = true at hInit
      have hInitTail : isSliceAllInit ((xs.drop 0).take len') = true := by
        cases x with
        | uninit => cases hInit
        | init _ _ => exact hInit
      have hBnd' : 0 + len' ≤ xs.length := by
        change 0 + (len' + 1) ≤ xs.length + 1 at hBnd
        omega
      have hi' : i < len' := by omega
      exact drop_take_one_init_of_allInit xs 0 len' i hBnd' hi' hInitTail
  | _ :: xs, off + 1, len, i, hBnd, hi, hInit => by
    have hBnd' : off + len ≤ xs.length := by
      change (off + 1) + len ≤ xs.length + 1 at hBnd
      omega
    have hInit' : isSliceAllInit ((xs.drop off).take len) = true := hInit
    have hRec := drop_take_one_init_of_allInit xs off len i hBnd' hi hInit'
    rcases hRec with ⟨b, prov, hGet, hDrop⟩
    have hIdx : (off + 1) + i = (off + i) + 1 := by omega
    rw [hIdx]
    exact ⟨b, prov, hGet, hDrop⟩

/-- Unpack a valid `&[u8]` slice `(ptr, len)` in `entryMemoryWithCaller cm`:
for every `i < len.toNat`, there is a live allocation `a` and initialized byte `b : UInt8`
matching `Spec.sliceByteNat? cm ptr i = some b.toNat`, and `loadIndirectV2` returns `b`. -/
private theorem slice_valid_elem_load {cm : CallerMemory} {ptr : PtrVal} {len : UInt64}
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    {i : Nat} (hi : i < len.toNat) :
    len.toNat < isizeMaxBytes ∧
    ∃ (aid : AllocId) (a : Allocation) (b : UInt8) (prov : Option AllocId),
      ptr.allocId = some aid ∧
      findAllocation aid cm.allocations = some a ∧
      a.live = true ∧
      ptr.offsetBytes.toNat + len.toNat ≤ a.bytes.length ∧
      Trusted.MirSemantics.getElem? a.bytes (ptr.offsetBytes.toNat + i) = some (.init b prov) ∧
      Spec.sliceByteNat? cm ptr i = some b.toNat ∧
      loadIndirectV2 (entryMemoryWithCaller cm) (.int .i8 false)
        ⟨aid, ptr.offsetBytes.toNat + i⟩ =
        .ok (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)) := by
  have hCheck := sliceCheck_of_refValidInMem hRef
  have ⟨_, hLenLt, hNone, hSome⟩ := sliceFromRawPartsCheck_u8_inv hCheck
  refine ⟨hLenLt, ?_⟩
  cases hPid : ptr.allocId with
  | none =>
    have ⟨_, hLen0⟩ := hNone hPid
    omega
  | some aid =>
    have ⟨a, hFind0, hLive, hBnd, _, hAllInit⟩ := hSome aid hPid
    have hFind : findAllocation aid cm.allocations = some a := hFind0
    have hByte := drop_take_one_init_of_allInit a.bytes ptr.offsetBytes.toNat len.toNat i
      hBnd hi hAllInit
    rcases hByte with ⟨b, prov, hGet, hTake1⟩
    have hSpec : Spec.sliceByteNat? cm ptr i = some b.toNat := by
      unfold Spec.sliceByteNat?
      rw [hPid]
      dsimp only
      rw [hFind]
      dsimp only
      rw [hGet]
    have hInB : isInBounds a (ptr.offsetBytes.toNat + i) 1 = true := by
      unfold isInBounds
      exact Nat.ble_eq_true_of_le (by omega)
    have hAl : isAligned a (ptr.offsetBytes.toNat + i) 0 = true :=
      isAligned_zero a (ptr.offsetBytes.toNat + i)
    have hRead : readBytes (entryMemoryWithCaller cm)
        ⟨aid, ptr.offsetBytes.toNat + i⟩ 1 0 = .ok [.init b prov] := by
      unfold readBytes
      change (match findAllocation aid cm.allocations with
        | none => Except.error FaultKind.undefined
        | some a' =>
          if Nat.beq 1 0 then
            if !isAligned a' (ptr.offsetBytes.toNat + i) 0 then
              Except.error FaultKind.undefined
            else Except.ok []
          else if !a'.live || !isInBounds a' (ptr.offsetBytes.toNat + i) 1 ||
              !isAligned a' (ptr.offsetBytes.toNat + i) 0 then
            Except.error FaultKind.undefined
          else
            Except.ok ((a'.bytes.drop (ptr.offsetBytes.toNat + i)).take 1)) =
        Except.ok [.init b prov]
      rw [hFind]
      dsimp only
      rw [hLive, hInB, hAl]
      change Except.ok ((a.bytes.drop (ptr.offsetBytes.toNat + i)).take 1) = _
      rw [hTake1]
    have hDec : decodeValV2 profileV2TargetEndian (.int .i8 false) [.init b prov] =
        .ok (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)) := by
      unfold decodeValV2 profileV2TargetEndian decodeVal
      dsimp only [layoutOfTy, intLayout, initBytes?, decodeUInt, evalConstLit]
      have hNat : natOfLeBytes [b] = b.toNat := by
        change b.toNat + 256 * 0 = b.toNat
        omega
      generalize hK : natOfLeBytes [b] = k
      rw [hNat] at hK
      subst hK
      rw [truncateBits_i8_of_lt (uint8_toNat_lt b)]
      have hNe : (BitVec.ofNat 128 b.toNat != BitVec.ofNat 128 b.toNat) = false := by
        change (!(BitVec.ofNat 128 b.toNat == BitVec.ofNat 128 b.toNat)) = false
        rw [beq_self_eq_true]
        rfl
      rw [ite_bool_false hNe]
      rfl
    have hLoad : loadIndirectV2 (entryMemoryWithCaller cm) (.int .i8 false)
        ⟨aid, ptr.offsetBytes.toNat + i⟩ =
        .ok (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)) := by
      unfold loadIndirectV2
      rw [show layoutOfTyV2 (.int .i8 false) = some ⟨1, 0⟩ from rfl]
      dsimp only
      rw [hRead]
      dsimp only
      exact hDec
    exact ⟨aid, a, b, prov, rfl, hFind, hLive, hBnd, hGet, hSpec, hLoad⟩

/-- Evaluate `Rvalue.use (.copy ⟨sliceLid, [.deref, .index idxLid]⟩)` on a valid `&[u8]` slice. -/
private theorem evalRvalueV2_slice_index_u8_ok
    {bodyLocals : List MirTy} {locals : List LocalSlot} {cm : CallerMemory}
    {sliceLid idxLid : LocalId} {ptr : PtrVal} {len : UInt64} {i : Nat}
    {vtables : List VTableDesc}
    (hSliceTy : Trusted.MirSemantics.getElem? bodyLocals sliceLid =
      some (.ref .shared (.slice (.int .i8 false))))
    (hSliceSlot : Trusted.MirSemantics.getElem? locals sliceLid =
      some (.immediate (some (.slicePtr ptr len))))
    (hIdxTy : Trusted.MirSemantics.getElem? bodyLocals idxLid =
      some (.int .isize false))
    (hIdxSlot : Trusted.MirSemantics.getElem? locals idxLid =
      some (.immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩))))
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (hi : i < len.toNat) :
    ∃ b : UInt8,
      Spec.sliceByteNat? cm ptr i = some b.toNat ∧
      evalRvalueV2 bodyLocals locals (entryMemoryWithCaller cm) (.int .i8 false)
        (.use (.copy ⟨sliceLid, [.deref, .index idxLid]⟩)) vtables =
        .ok (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩, locals,
          entryMemoryWithCaller cm) := by
  have ⟨hLenLt, aid, a, b, prov, hPid, hFind, hLive, hBnd, _, hSpec, hLoad⟩ :=
    slice_valid_elem_load hRef hi
  have hi128 : i < Nat.pow 2 128 := u64_lt_2_128 (isize_lt_2_64 (Nat.lt_trans hi hLenLt))
  have hiToNat : (BitVec.ofNat 128 i).toNat = i := bv128_toNat_lt hi128
  have hReadIdx : readIndexLocalV2 bodyLocals locals (entryMemoryWithCaller cm) idxLid = .ok i := by
    unfold readIndexLocalV2
    rw [hIdxTy, hIdxSlot]
    dsimp only
    rw [hiToNat]
    rfl
  have hResProj : resolveIndexProjsV2 bodyLocals locals (entryMemoryWithCaller cm)
      [.index idxLid] = .ok [.constantIndex i (i + 1) false] := by
    unfold resolveIndexProjsV2
    rw [hReadIdx]
    rfl
  have hConstOff : constantIndexOffset len.toNat i (i + 1) false = .ok i := by
    unfold constantIndexOffset
    have hLe : Nat.ble (i + 1) len.toNat = true := Nat.ble_eq_true_of_le hi
    have hLt : Nat.blt i len.toNat = true := blt_true_of_lt hi
    rw [hLe, hLt]
    rfl
  have hInB : isInBounds a (ptr.offsetBytes.toNat + i * 1) 1 = true := by
    rw [Nat.mul_one]
    unfold isInBounds
    exact Nat.ble_eq_true_of_le (by omega)
  have hAl : isAligned a (ptr.offsetBytes.toNat + i * 1) 0 = true :=
    isAligned_zero a _
  have hAddr : sliceElemAddrV2 (entryMemoryWithCaller cm) (.int .i8 false) ptr len.toNat
      [.constantIndex i (i + 1) false] =
      .ok (.int .i8 false, aid, ptr.offsetBytes.toNat + i) := by
    unfold sliceElemAddrV2
    rw [show layoutOfTyV2 (.int .i8 false) = some ⟨1, 0⟩ from rfl]
    dsimp only
    rw [hConstOff]
    dsimp only
    rw [show projectMemoryLayoutV2 (.int .i8 false) [] = .ok (.int .i8 false, 0) from rfl]
    dsimp only
    rw [hPid]
    dsimp only
    change (match findAllocation aid cm.allocations with
      | none => Except.error FaultKind.undefined
      | some a' =>
        if !a'.live || !isInBounds a' (ptr.offsetBytes.toNat + i * 1) 1 ||
            !isAligned a' (ptr.offsetBytes.toNat + i * 1) 0 then
          Except.error FaultKind.undefined
        else
          Except.ok (MirTy.int .i8 false, aid, ptr.offsetBytes.toNat + i * 1 + 0)) = _
    rw [hFind]
    dsimp only
    rw [hLive, hInB, hAl]
    change Except.ok (MirTy.int .i8 false, aid, ptr.offsetBytes.toNat + i * 1 + 0) = _
    rw [Nat.mul_one, Nat.add_zero]
  refine ⟨b, hSpec, ?_⟩
  dsimp only [evalRvalueV2, evalOperandToSlotV2, readPlaceV2]
  rw [hSliceTy, hSliceSlot]
  dsimp only
  rw [hResProj]
  dsimp only
  dsimp only [readDerefProjectedV2, readDerefSliceV2]
  rw [hAddr]
  dsimp only
  rw [hLoad]
  rfl

/-- Evaluate `CoreCallOp.sliceLen` on a valid `&[u8]` slice. -/
private theorem execCoreCall_sliceLen_ok {m : MemoryState} {ptr : PtrVal} {len : UInt64}
    (hRef : refValidInMem m .shared (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    execCoreCallOpWithMemOutcome m .sliceLen
      [(.ref .shared (.slice (.int .i8 false)), .slicePtr ptr len)]
      (.int .isize false) =
      .ok (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) m := by
  unfold execCoreCallOpWithMemOutcome execCoreCallWithMemOutcome execCoreCallOp
  dsimp only [execAllocCoreCallOutcome]
  rw [hRef]
  dsimp only
  rw [truncateBits_isize_of_lt (uint64_toNat_lt len)]
  rfl

/-- Evaluate `Rvalue.unaryOp .ptrMetadata (.copy ⟨sliceLid, []⟩)`. -/
private theorem evalRvalueV2_ptrMetadata_ok
    {bodyLocals : List MirTy} {locals : List LocalSlot} {m : MemoryState}
    {sliceLid : LocalId} {ptr : PtrVal} {len : UInt64} {vtables : List VTableDesc}
    (hSliceTy : Trusted.MirSemantics.getElem? bodyLocals sliceLid =
      some (.ref .shared (.slice (.int .i8 false))))
    (hSliceSlot : Trusted.MirSemantics.getElem? locals sliceLid =
      some (.immediate (some (.slicePtr ptr len))))
    (hRef : refValidInMem m .shared (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    evalRvalueV2 bodyLocals locals m (.int .isize false)
      (.unaryOp .ptrMetadata (.copy ⟨sliceLid, []⟩)) vtables =
      .ok (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩, locals, m) := by
  dsimp only [evalRvalueV2, evalOperandToSlotV2, readPlaceV2]
  rw [hSliceTy, hSliceSlot]
  change (match refValidInMem m .shared (.slice (.int .i8 false)) (.slicePtr ptr len) with
    | .error k => Except.error k
    | .ok () => Except.ok (Val.scalar ⟨.isize, false,
        truncateBits .isize (BitVec.ofNat 128 len.toNat)⟩, locals, m)) = _
  rw [hRef]
  dsimp only
  rw [truncateBits_isize_of_lt (uint64_toNat_lt len)]

/-- Evaluate `BinOp.lt` on unsigned `usize` scalars `(i, len)`. -/
private theorem evalBinOp_lt_usize {i len : Nat}
    (hi : i < Nat.pow 2 64) (hlen : len < Nat.pow 2 64) :
    evalBinOp .lt
      (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
      (.scalar ⟨.isize, false, BitVec.ofNat 128 len⟩) =
      .ok (.bool (Nat.blt i len)) := by
  have hCmp := (evalBinOp_cmp_eq .isize false (BitVec.ofNat 128 i) (BitVec.ofNat 128 len)).2.2.1
  have hi' : (BitVec.ofNat 128 i).toNat < intWidthModulus .isize := by
    rw [bv128_toNat_lt (u64_lt_2_128 hi)]; exact hi
  have hl' : (BitVec.ofNat 128 len).toNat < intWidthModulus .isize := by
    rw [bv128_toNat_lt (u64_lt_2_128 hlen)]; exact hlen
  rw [hCmp, decodeScalar_unsigned_of_lt hi', decodeScalar_unsigned_of_lt hl',
    bv128_toNat_lt (u64_lt_2_128 hi), bv128_toNat_lt (u64_lt_2_128 hlen)]
  cases Nat.lt_or_ge i len with
  | inl hLt =>
    have hDec : decide (Int.ofNat i < Int.ofNat len) = true :=
      decide_eq_true (Int.ofNat_lt.mpr hLt)
    rw [hDec, blt_true_of_lt hLt]
  | inr hGe =>
    have hDec : decide (Int.ofNat i < Int.ofNat len) = false :=
      decide_eq_false (fun h => Nat.not_lt_of_ge hGe (Int.ofNat_lt.mp h))
    have hBlt : Nat.blt i len = false := by
      cases hB : Nat.blt i len with
      | false => rfl
      | true => exact False.elim (Nat.not_lt_of_ge hGe (lt_of_blt_true hB))
    rw [hDec, hBlt]

/-- Evaluate `BinOp.add` on unsigned `usize` scalars `(i, 1)` when `i + 1 < 2^64`. -/
private theorem evalBinOp_add1_usize {i : Nat} (hi1 : i + 1 < Nat.pow 2 64) :
    evalBinOp .add
      (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
      (.scalar ⟨.isize, false, BitVec.ofNat 128 1⟩) =
      .ok (.scalar ⟨.isize, false, BitVec.ofNat 128 (i + 1)⟩) := by
  have hi64 : i < Nat.pow 2 64 := by omega
  have h1_64 : 1 < Nat.pow 2 64 := by have := nat_pow_2_64; omega
  have hi' : (BitVec.ofNat 128 i).toNat < intWidthModulus .isize := by
    rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hi64
  have h1' : (BitVec.ofNat 128 1).toNat < intWidthModulus .isize := by
    rw [bv128_toNat_lt (u64_lt_2_128 h1_64)]; exact h1_64
  rw [evalBinOp_add_unsigned_eq .isize hi' h1',
    bv128_toNat_lt (u64_lt_2_128 hi64), bv128_toNat_lt (u64_lt_2_128 h1_64)]
  change Except.ok (Val.scalar ⟨.isize, false, BitVec.ofNat 128 ((i + 1) % Nat.pow 2 64)⟩) = _
  rw [Nat.mod_eq_of_lt hi1]

/-- Evaluate `BinOp.eq` on unsigned `u8` scalars `(a, b)`. -/
private theorem evalBinOp_eq_u8 {a b : Nat} (ha : a < 256) (hb : b < 256) :
    evalBinOp .eq
      (.scalar ⟨.i8, false, BitVec.ofNat 128 a⟩)
      (.scalar ⟨.i8, false, BitVec.ofNat 128 b⟩) =
      .ok (.bool (Nat.beq a b)) := by
  have hCmp := (evalBinOp_cmp_eq .i8 false (BitVec.ofNat 128 a) (BitVec.ofNat 128 b)).1
  have ha' : (BitVec.ofNat 128 a).toNat < intWidthModulus .i8 := by
    rw [bv128_toNat_lt (u8_lt_2_128 ha)]; exact ha
  have hb' : (BitVec.ofNat 128 b).toNat < intWidthModulus .i8 := by
    rw [bv128_toNat_lt (u8_lt_2_128 hb)]; exact hb
  rw [hCmp, decodeScalar_unsigned_of_lt ha', decodeScalar_unsigned_of_lt hb',
    bv128_toNat_lt (u8_lt_2_128 ha), bv128_toNat_lt (u8_lt_2_128 hb)]
  cases hEq : Nat.beq a b with
  | true =>
    have hAB := Nat.eq_of_beq_eq_true hEq
    subst hAB
    rw [beq_self_eq_true]
  | false =>
    have hNe : Int.ofNat a ≠ Int.ofNat b := by
      intro h
      have hAB := Int.ofNat.inj h
      subst hAB
      rw [Nat.beq_refl] at hEq
      cases hEq
    have hB : (Int.ofNat a == Int.ofNat b) = false := beq_false_of_ne hNe
    rw [hB]

/-! ## Section 2: Multi-Frame Stepping Helpers -/

private theorem evalStepV2_storageLive_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {lid : LocalId} {ty : MirTy}
    {old : LocalSlot}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = some (.storageLive lid))
    (hTy : Trusted.MirSemantics.getElem? body.locals lid = some ty)
    (hOld : Trusted.MirSemantics.getElem? f.locals lid = some old)
    (hSet : setElem? f.locals lid (.immediate none) = some l1)
    (hFree : deallocateLocal m old = .ok m1)
    (hInit : liveUninitSlot ty = .immediate none := by rfl) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with stmtIdx := f.stmtIdx + 1, locals := l1 } :: callers) cm m1) := by
  apply evalStepV2_stmt_callers hBody hBB hStmt
  unfold evalStatementV2
  dsimp only
  rw [hTy, hOld]
  dsimp only
  rw [hInit, hSet]
  dsimp only
  rw [hFree]

private theorem evalStepV2_storageLive_unit_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {lid : LocalId} {old : LocalSlot}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = some (.storageLive lid))
    (hTy : Trusted.MirSemantics.getElem? body.locals lid = some .unit)
    (hOld : Trusted.MirSemantics.getElem? f.locals lid = some old)
    (hSet : setElem? f.locals lid (.immediate (some .unit)) = some l1)
    (hFree : deallocateLocal m old = .ok m1) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with stmtIdx := f.stmtIdx + 1, locals := l1 } :: callers) cm m1) := by
  apply evalStepV2_stmt_callers hBody hBB hStmt
  unfold evalStatementV2
  dsimp only
  rw [hTy, hOld]
  dsimp only [liveUninitSlot]
  rw [hSet]
  dsimp only
  rw [hFree]

private theorem evalStepV2_storageDead_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {lid : LocalId} {old : LocalSlot}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = some (.storageDead lid))
    (hNotRet : Nat.beq lid 0 = false)
    (hOld : Trusted.MirSemantics.getElem? f.locals lid = some old)
    (hSet : setElem? f.locals lid .dead = some l1)
    (hFree : deallocateLocal m old = .ok m1) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with stmtIdx := f.stmtIdx + 1, locals := l1 } :: callers) cm m1) := by
  apply evalStepV2_stmt_callers hBody hBB hStmt
  unfold evalStatementV2
  dsimp only
  rw [ite_bool_false hNotRet, hOld]
  dsimp only
  rw [hSet]
  dsimp only
  rw [hFree]

private theorem evalStepV2_goto_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {cm : CallerMemory} {m : MemoryState}
    {target : BasicBlockId}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = none)
    (hLen : Nat.beq f.stmtIdx bb.statements.length = true)
    (hTerm : bb.terminator = .goto target) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with blockIdx := target, stmtIdx := 0 } :: callers) cm m) := by
  apply evalStepV2_term_callers hBody hBB hStmt hLen (.inl ⟨target, hTerm⟩)
  unfold evalTerminatorV2
  rw [hTerm]
  rfl

private theorem evalStepV2_assert_true_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {cond : Operand} {kind : AssertKind}
    {target : BasicBlockId} {uw : UnwindAction}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = none)
    (hLen : Nat.beq f.stmtIdx bb.statements.length = true)
    (hTerm : bb.terminator = .assert cond true kind target uw)
    (hCond : evalPrimitiveOperandV2 body.locals f.locals m cond = .ok (.bool true, l1, m1)) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with blockIdx := target, stmtIdx := 0, locals := l1 } :: callers) cm m1) := by
  unfold evalStepV2
  dsimp only
  rw [hBody]; dsimp only; rw [hBB]; dsimp only; rw [hStmt]; dsimp only
  rw [ite_bool_true hLen, hTerm]
  dsimp only [evalTerminatorV2]
  rw [hTerm]
  dsimp only
  rw [hCond]
  cases callers with
  | nil => rfl
  | cons _ _ => rfl

private theorem evalStepV2_switchInt_bool_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {opnd : Operand} {bVal : Bool}
    {tFalse tTrue : BasicBlockId}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = none)
    (hLen : Nat.beq f.stmtIdx bb.statements.length = true)
    (hTerm : bb.terminator = .switchInt opnd ⟨[(BitVec.ofNat 128 0, tFalse)], tTrue⟩)
    (hOp : evalPrimitiveOperandV2 body.locals f.locals m opnd = .ok (.bool bVal, l1, m1)) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with
        blockIdx := if bVal then tTrue else tFalse
        stmtIdx := 0
        locals := l1 } :: callers) cm m1) := by
  apply evalStepV2_term_callers hBody hBB hStmt hLen (.inr ⟨opnd, _, hTerm⟩)
  unfold evalTerminatorV2
  rw [hTerm]
  dsimp only
  rw [hOp]
  cases bVal <;> rfl

/-- Package a `RunsV2` proof into all four clauses of `Spec.bodyTotalPostV2`. -/
private theorem total_clauses_of_runsV2 {ep : Program} {q : Query} {s₀ : State}
    {retVal : Val} {termPost : TerminalOut → Prop}
    (hInit : initStateV2 ep q = .ok s₀)
    (hRuns : RunsV2 ep (fun out => out = .returned ⟨retVal, q.callerMem⟩) s₀)
    (hPost : termPost (.returned ⟨retVal, q.callerMem⟩)) :
    WellFormedV2 ep q ∧
    SatisfiesPostV2 ep q termPost ∧
    (¬ DivergesV2 ep q) ∧
    ∃ out : TerminalOut, BehaviorV2 ep q out ∧ termPost out := by
  let ⟨_, hExec⟩ := execProgV2_of_runsV2 hInit hRuns
  let ⟨hWf, hBeh, hNdiv, hSat⟩ := spec_and_behaviorV2_of_exec_eq hExec
  exact ⟨hWf, hSat _ hPost, hNdiv, .returned ⟨retVal, q.callerMem⟩, hBeh, hPost⟩

/-! ## Section 3: Entry-Argument Unpacking -/

private theorem checkValV2_u8_inv {v : Val}
    (h : checkValV2 v (.int .i8 false) = true) :
    ∃ n : Nat, n < 256 ∧ v = .scalar ⟨.i8, false, BitVec.ofNat 128 n⟩ := by
  cases v with
  | scalar sv =>
    cases sv with
    | mk w s bits =>
      unfold checkValV2 checkVal at h
      dsimp only [Val.ty?] at h
      cases hWf : ScalarVal.wf ⟨w, s, bits⟩ with
      | false => rw [hWf] at h; cases h
      | true =>
        rw [hWf] at h
        cases w with
        | i8 =>
          cases s with
          | false =>
            unfold ScalarVal.wf at hWf
            dsimp only at hWf
            have hTrunc : truncateBits .i8 bits = bits := beq_iff_eq.mp hWf
            have hLt : bits.toNat < 256 := by
              rw [← hTrunc, toNat_truncateBits]
              exact Nat.mod_lt bits.toNat (by decide)
            refine ⟨bits.toNat, hLt, ?_⟩
            have hEq : BitVec.ofNat 128 bits.toNat = bits :=
              bitVec_eq_of_toNat_eq (bv128_toNat_lt (u8_lt_2_128 hLt))
            rw [hEq]
          | true => cases h
        | i16 => cases h
        | i32 => cases h
        | i64 => cases h
        | i128 => cases h
        | isize => cases h
  | boxPtr _ o => cases o <;> cases h
  | optionVal o => cases o <;> cases h
  | _ => cases h

private theorem checkValV2_slice_u8_inv {v : Val}
    (h : checkValV2 v (.ref .shared (.slice (.int .i8 false))) = true) :
    ∃ (ptr : PtrVal) (len : UInt64),
      ptr.width = .isize ∧ v = .slicePtr ptr len := by
  cases v with
  | slicePtr ptr len =>
    unfold checkValV2 at h
    cases hW : ptr.width with
    | isize => exact ⟨ptr, len, hW, rfl⟩
    | i8 => rw [hW] at h; cases h
    | i16 => rw [hW] at h; cases h
    | i32 => rw [hW] at h; cases h
    | i64 => rw [hW] at h; cases h
    | i128 => rw [hW] at h; cases h
  | boxPtr _ o => cases o <;> cases h
  | optionVal o => cases o <;> cases h
  | _ => cases h

private theorem bool_and_right' {a b : Bool} (h : (a && b) = true) : b = true := by
  cases a with
  | false => cases h
  | true => exact h

private theorem refValid_slice_of_singleton {m : MemoryState} {sVal : Val}
    (h : refsValidInMemList m [.ref .shared (.slice (.int .i8 false))] [sVal] = true) :
    refValidInMem m .shared (.slice (.int .i8 false)) sVal = .ok () := by
  change (refsValidInMem m (.ref .shared (.slice (.int .i8 false))) sVal && true) = true at h
  unfold refsValidInMem at h
  cases hR : refValidInMem m .shared (.slice (.int .i8 false)) sVal with
  | ok u => cases u; rfl
  | error k => rw [hR] at h; cases h

private theorem refValid_slice_of_list_u8_1 {m : MemoryState} {nVal sVal : Val}
    (h : refsValidInMemList m
      [.int .i8 false, .ref .shared (.slice (.int .i8 false))] [nVal, sVal] = true) :
    refValidInMem m .shared (.slice (.int .i8 false)) sVal = .ok () :=
  refValid_slice_of_singleton (bool_and_right' h)

private theorem refValid_slice_of_list_u8_2 {m : MemoryState} {n1 n2 sVal : Val}
    (h : refsValidInMemList m
      [.int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [n1, n2, sVal] = true) :
    refValidInMem m .shared (.slice (.int .i8 false)) sVal = .ok () :=
  refValid_slice_of_list_u8_1 (bool_and_right' h)

private theorem refValid_slice_of_list_u8_3 {m : MemoryState} {n1 n2 n3 sVal : Val}
    (h : refsValidInMemList m
      [.int .i8 false, .int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [n1, n2, n3, sVal] = true) :
    refValidInMem m .shared (.slice (.int .i8 false)) sVal = .ok () :=
  refValid_slice_of_list_u8_2 (bool_and_right' h)

/-- Evaluate `Rvalue.binaryOp op lhs rhs` for non-`.offset` ops when both operands and `evalBinOp` succeed. -/
private theorem evalRvalueV2_binOp_ok
    {bodyLocals : List MirTy} {l l1 l2 : List LocalSlot} {m m1 m2 : MemoryState}
    {ty : MirTy} {op : BinOp} {lhs rhs : Operand} {v1 v2 vRes : Val}
    {vtables : List VTableDesc}
    (h1 : evalPrimitiveOperandV2 bodyLocals l m lhs = .ok (v1, l1, m1))
    (h2 : evalPrimitiveOperandV2 bodyLocals l1 m1 rhs = .ok (v2, l2, m2))
    (hBin : evalBinOp op v1 v2 = .ok vRes)
    (hNotOff : op ≠ .offset := by intro h; cases h) :
    evalRvalueV2 bodyLocals l m ty (.binaryOp op lhs rhs) vtables =
      .ok (vRes, l2, m2) := by
  cases op with
  | offset => exact False.elim (hNotOff rfl)
  | _ =>
    dsimp only [evalRvalueV2]
    rw [h1]
    dsimp only
    rw [h2]
    dsimp only
    rw [hBin]

private theorem evalRvalueV2_aggregateOption_some_ok
    {bodyLocals : List MirTy} {l l1 : List LocalSlot} {m m1 : MemoryState}
    {innerTy : MirTy} {pOp : Operand} {pVal : Val} {vtables : List VTableDesc}
    (hOp : evalOperandToSlotV2 bodyLocals l m pOp = .ok (innerTy, some pVal, l1, m1))
    (hChk : checkValV2 pVal innerTy = true)
    (hTyEq : MirTy.beq (.option innerTy) (.option innerTy) = true := by rfl)
    (hInEq : MirTy.beq innerTy innerTy = true := by rfl) :
    evalRvalueV2 bodyLocals l m (.option innerTy) (.aggregateOption 1 innerTy (some pOp)) vtables =
      .ok (.optionVal (some pVal), l1, m1) := by
  dsimp only [evalRvalueV2]
  rw [hTyEq]
  change (match evalOperandToSlotV2 bodyLocals l m pOp with
    | Except.error k => Except.error k
    | Except.ok (pTy, some pVal, locals1, mem1) =>
      if (!MirTy.beq pTy innerTy || !checkValV2 pVal innerTy) = true then
        Except.error FaultKind.unsupported
      else
        Except.ok (Val.optionVal (some pVal), locals1, mem1)
    | Except.ok (_, none, _, _) => Except.error FaultKind.undefined) = _
  rw [hOp]
  dsimp only
  rw [hInEq, hChk]
  rfl

/-! ## Section 4: `body_0` (`memchr_scalar`) Proof -/

private abbrev b0Locals (n : Nat) (ptr : PtrVal) (len : UInt64) (i : Nat)
    (v15 v16 : Option Val) : List LocalSlot :=
  [ .immediate none,                                                 -- 0: ret
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),    -- 1: needle
    .immediate (some (.slicePtr ptr len)),                           -- 2: haystack
    .immediate none,                                                 -- 3: never
    .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)), -- 4: i
    .immediate (some .unit),                                         -- 5: unit
    .immediate (some .unit),                                         -- 6: unit
    .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead,          -- 7..14
    .immediate v15, .immediate v16,                                  -- 15..16
    .dead, .immediate none, .dead, .immediate none, .dead, .immediate none ] -- 17..22

private abbrev b0RetLocals (retVal : Val) (n : Nat) (ptr : PtrVal) (len : UInt64)
    (v15 v16 : Option Val) : List LocalSlot :=
  [ .immediate (some retVal),
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
    .immediate (some (.slicePtr ptr len)),
    .immediate none,
    .dead,
    .dead,
    .immediate (some .unit),
    .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead,
    .immediate v15, .immediate v16,
    .dead, .immediate none, .dead, .immediate none, .dead, .immediate none ]

private theorem checkValV2_u8 {n : Nat} (h : n < 256) :
    checkValV2 (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩) (.int .i8 false) = true := by
  unfold checkValV2 checkVal Val.ty? ScalarVal.wf
  dsimp only
  rw [truncateBits_i8_of_lt h, beq_self_eq_true]
  rfl

private theorem checkValV2_usize {i : Nat} (h : i < Nat.pow 2 64) :
    checkValV2 (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩) (.int .isize false) = true := by
  unfold checkValV2 checkVal Val.ty? ScalarVal.wf
  dsimp only
  rw [truncateBits_isize_of_lt h, beq_self_eq_true]
  rfl

private theorem checkValV2_opt_usize_some {i : Nat} (h : i < Nat.pow 2 64) :
    checkValV2 (.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)))
      (.option (.int .isize false)) = true :=
  checkValV2_usize h

private theorem checkValV2_slice_u8 {ptr : PtrVal} {len : UInt64} (hW : ptr.width = .isize) :
    checkValV2 (.slicePtr ptr len) (.ref .shared (.slice (.int .i8 false))) = true := by
  unfold checkValV2
  rw [hW]
  rfl

private theorem writePlaceDestV2_local_imm {l l1 : List LocalSlot} {m : MemoryState}
    {lid : LocalId} {ty : MirTy} {v : Val} {old : Option Val}
    (hChk : checkValV2 v ty = true)
    (hOld : Trusted.MirSemantics.getElem? l lid = some (.immediate old))
    (hSet : setElem? l lid (.immediate (some v)) = some l1) :
    writePlaceDestV2 l m (.local lid) ty v = .ok (l1, m) := by
  unfold writePlaceDestV2
  rw [hChk]
  dsimp only
  rw [hOld]
  dsimp only
  rw [hSet]
  rfl

private theorem writePlaceV2_local_imm {bodyLocals : List MirTy} {l l1 : List LocalSlot}
    {m : MemoryState} {lid : LocalId} {ty : MirTy} {v : Val} {old : Option Val}
    (hChk : checkValV2 v ty = true)
    (hOld : Trusted.MirSemantics.getElem? l lid = some (.immediate old))
    (hSet : setElem? l lid (.immediate (some v)) = some l1) :
    writePlaceV2 bodyLocals l m ⟨lid, []⟩ ty v = .ok (l1, m) := by
  unfold writePlaceV2
  dsimp only [resolvePlaceDestV2]
  exact writePlaceDestV2_local_imm hChk hOld hSet

private theorem b0_loop (p : Program) (hB0 : Trusted.MirSemantics.getElem? p.bodies 0 = some Captured.body_0)
    (cm : CallerMemory) (n : Nat) (hn : n < 256) (ptr : PtrVal) (len : UInt64)
    (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    ∀ (rem i : Nat) (v15 v16 : Option Val),
      i + rem = len.toNat →
      (∀ j : Nat, j < i → ∃ b : Nat, Spec.sliceByteNat? cm ptr j = some b ∧ ¬ (b = n)) →
      ∃ (retVal : Val) (v15' v16' : Option Val),
        Spec.isFirstMatchOpt cm ptr len.toNat (fun b => b = n) retVal ∧
        RunsToV2 p
          (stackStateV2
            (callFrameV2 0 1 0 (b0Locals n ptr len i v15 v16) retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm))
          (stackStateV2
            (callFrameV2 0 8 1 (b0RetLocals retVal n ptr len v15' v16') retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm)) := by
  have hLenLt : len.toNat < isizeMaxBytes :=
    (sliceFromRawPartsCheck_u8_inv (sliceCheck_of_refValidInMem hRef)).2.1
  have hLen64 : len.toNat < Nat.pow 2 64 := isize_lt_2_64 hLenLt
  have hBody : ∀ b s l, activeFrameBody p (callFrameV2 0 b s l retDst? retTarget?) = some Captured.body_0 :=
    fun _ _ _ => hB0
  intro rem
  induction rem with
  | zero =>
    intro i v15 v16 hSum hPrev
    have hiEq : i = len.toNat := by omega
    have hi64 : i < Nat.pow 2 64 := by omega
    refine ⟨.optionVal none, v15, v16, ?_, ?_⟩
    · intro j hj
      exact hPrev j (by omega)
    · -- bb1
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
        (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_coreCall_ok (hBody _ _ _) rfl rfl rfl rfl rfl rfl rfl
        (execCoreCall_sliceLen_ok hRef)
        (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
      -- bb2
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      have hLtFalse : Nat.blt i len.toNat = false := by
        rw [hiEq]
        cases hB : Nat.blt len.toNat len.toNat with
        | false => rfl
        | true => exact False.elim (Nat.lt_irrefl _ (lt_of_blt_true hB))
      have hBinLt : evalBinOp .lt
          (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
          (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) = .ok (.bool false) := by
        rw [evalBinOp_lt_usize hi64 hLen64, hLtFalse]
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      dsimp only
      -- bb7
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
      -- bb8 stmt 0
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      exact .refl _
  | succ rem' ih =>
    intro i v15 v16 hSum hPrev
    have hiLt : i < len.toNat := by omega
    have hi64 : i < Nat.pow 2 64 := isize_lt_2_64 (Nat.lt_trans hiLt hLenLt)
    have hi1_64 : i + 1 < Nat.pow 2 64 := isize_succ_lt_2_64 hiLt hLenLt
    have hLtTrue : Nat.blt i len.toNat = true := blt_true_of_lt hiLt
    have hBinLt : evalBinOp .lt
        (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
        (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) = .ok (.bool true) := by
      rw [evalBinOp_lt_usize hi64 hLen64, hLtTrue]
    -- Peek byte at i
    have hElem := evalRvalueV2_slice_index_u8_ok (vtables := Captured.body_0.vtables)
      (bodyLocals := Captured.body_0.locals) (sliceLid := 2) (idxLid := 14)
      (locals := [
        .immediate none,
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
        .immediate (some (.slicePtr ptr len)),
        .immediate none,
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        .immediate (some .unit),
        .immediate (some .unit),
        .immediate none,
        .dead, .dead, .dead,
        .immediate (some .unit), .immediate none, .immediate none,
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
        .immediate none,
        .dead, .immediate none, .dead, .immediate none, .dead, .immediate none ])
      rfl rfl rfl rfl hRef hiLt
    rcases hElem with ⟨b, hSpecB, hReadB⟩
    have hbLt : b.toNat < 256 := uint8_toNat_lt b
    -- Helper: run bb1 -> bb2 -> bb3 -> bb4 up to switchInt
    have hPrefix :
        RunsToV2 p
          (stackStateV2
            (callFrameV2 0 1 0 (b0Locals n ptr len i v15 v16) retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm))
          (stackStateV2
            (callFrameV2 0 (if Nat.beq b.toNat n then 5 else 6) 0
              [ .immediate none,
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
                .immediate (some (.slicePtr ptr len)),
                .immediate none,
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                .immediate (some .unit),
                .immediate (some .unit),
                .immediate none,
                .dead, .dead, .dead,
                .immediate (some .unit), .immediate none, .immediate none,
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
                .immediate none,
                .immediate none, .immediate none, .dead, .immediate none, .dead, .immediate none ]
              retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm)) := by
      -- bb1
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
        (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_coreCall_ok (hBody _ _ _) rfl rfl rfl rfl rfl rfl rfl
        (execCoreCall_sliceLen_ok hRef)
        (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
      -- bb2
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      dsimp only
      -- bb3
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ptrMetadata_ok rfl rfl hRef)
        (writePlaceDestV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_assert_true_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      -- bb4
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl hReadB
        (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_u8 hn) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_eq_u8 hbLt hn)) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      exact .refl _
    cases hEq : Nat.beq b.toNat n with
    | true =>
      rw [hEq] at hPrefix
      have hbEq : b.toNat = n := Nat.eq_of_beq_eq_true hEq
      refine ⟨.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩), none, ?_, ?_⟩
      · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hiLt
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact ⟨b.toNat, hSpecB, hbEq⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hPrev
      · refine runsToV2_trans hPrefix ?_
        -- bb5
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
          (evalRvalueV2_aggregateOption_some_ok rfl (checkValV2_usize hi64))
          (writePlaceDestV2_local_imm (checkValV2_opt_usize_some hi64) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
        -- bb8 stmt 0
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
    | false =>
      rw [hEq] at hPrefix
      have hbNe : ¬ (b.toNat = n) := by
        intro h
        subst h
        rw [Nat.beq_refl] at hEq
        cases hEq
      have hPrev' : ∀ j : Nat, j < i + 1 →
          ∃ b' : Nat, Spec.sliceByteNat? cm ptr j = some b' ∧ ¬ (b' = n) := by
        intro j hj
        cases Nat.lt_or_eq_of_le (Nat.le_of_lt_succ hj) with
        | inl hLt => exact hPrev j hLt
        | inr hJ => subst hJ; exact ⟨b.toNat, hSpecB, hbNe⟩
      have hRec := ih (i + 1)
        (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)) none
        (by omega) hPrev'
      rcases hRec with ⟨retVal, v15', v16', hPost, hRest⟩
      refine ⟨retVal, v15', v16', hPost, runsToV2_trans hPrefix ?_⟩
      -- bb6
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_add1_usize hi1_64))
        (writePlaceDestV2_local_imm (checkValV2_usize hi1_64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
      exact hRest

private theorem b0_runs_to_ret (p : Program)
    (hB0 : Trusted.MirSemantics.getElem? p.bodies 0 = some Captured.body_0)
    (cm : CallerMemory) (n : Nat) (hn : n < 256) (ptr : PtrVal) (len : UInt64)
    (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    ∃ (retVal : Val) (v15' v16' : Option Val),
      Spec.isFirstMatchOpt cm ptr len.toNat (fun b => b = n) retVal ∧
      RunsToV2 p
        (stackStateV2
          (callFrameV2 0 0 0
            (initLocalsLoop Captured.body_0
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]
              0 Captured.body_0.locals)
            retDst? retTarget? :: callers)
          cm (entryMemoryWithCaller cm))
        (stackStateV2
          (callFrameV2 0 8 1 (b0RetLocals retVal n ptr len v15' v16') retDst? retTarget? :: callers)
          cm (entryMemoryWithCaller cm)) := by
  have hBody : ∀ b s l, activeFrameBody p (callFrameV2 0 b s l retDst? retTarget?) = some Captured.body_0 :=
    fun _ _ _ => hB0
  have hLoop := b0_loop p hB0 cm n hn ptr len hW hRef callers retDst? retTarget?
    len.toNat 0 none none (by omega) (fun j hj => by omega)
  rcases hLoop with ⟨retVal, v15', v16', hPost, hRuns⟩
  refine ⟨retVal, v15', v16', hPost, ?_⟩
  have hInitLoc : initLocalsLoop Captured.body_0
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]
      0 Captured.body_0.locals =
      [ .immediate none,
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
        .immediate (some (.slicePtr ptr len)),
        .immediate none, .dead, .dead, .immediate (some .unit),
        .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .immediate none,
        .dead, .immediate none, .dead, .immediate none, .dead, .immediate none ] := rfl
  rw [hInitLoc]
  -- bb0
  apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
  exact hRuns

/-! ## Section 5: `body_1` (`memchr2_scalar`) Proof -/

private abbrev b1Locals (n1 n2 : Nat) (ptr : PtrVal) (len : UInt64) (i : Nat)
    (v14 v15 : Option Val) : List LocalSlot :=
  [ .immediate none,                                                 -- 0: ret
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),   -- 1: n1
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),   -- 2: n2
    .immediate (some (.slicePtr ptr len)),                           -- 3: haystack
    .immediate none,                                                 -- 4: never
    .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)), -- 5: i
    .immediate (some .unit),                                         -- 6: unit
    .immediate (some .unit),                                         -- 7: unit
    .dead, .dead, .dead, .dead, .dead, .dead,                        -- 8..13
    .immediate v14, .immediate v15,                                  -- 14..15
    .dead, .dead, .dead, .dead, .dead, .dead, .dead,                 -- 16..22
    .immediate none, .dead, .immediate none, .dead, .immediate none ] -- 23..27

private abbrev b1RetLocals (retVal : Val) (n1 n2 : Nat) (ptr : PtrVal) (len : UInt64)
    (v14 v15 : Option Val) : List LocalSlot :=
  [ .immediate (some retVal),
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
    .immediate (some (.slicePtr ptr len)),
    .immediate none,
    .dead,
    .dead,
    .immediate (some .unit),
    .dead, .dead, .dead, .dead, .dead, .dead,
    .immediate v14, .immediate v15,
    .dead, .dead, .dead, .dead, .dead, .dead, .dead,
    .immediate none, .dead, .immediate none, .dead, .immediate none ]

private theorem b1_bb8_to_ret (p : Program)
    (hB1 : Trusted.MirSemantics.getElem? p.bodies 1 = some Captured.body_1)
    (cm : CallerMemory) (n1 n2 : Nat) (ptr : PtrVal) (len : UInt64) (i : Nat)
    (hi64 : i < Nat.pow 2 64) (b : UInt8) (s20 : LocalSlot)
    (hFree20 : deallocateLocal (entryMemoryWithCaller cm) s20 = .ok (entryMemoryWithCaller cm))
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    RunsToV2 p
      (stackStateV2
        (callFrameV2 1 8 0
          [ .immediate none,
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
            .immediate (some (.slicePtr ptr len)),
            .immediate none,
            .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
            .immediate (some .unit),
            .immediate (some .unit),
            .immediate none,
            .dead, .dead, .dead,
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
            .dead,
            .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
            .immediate none,
            .immediate (some .unit),
            .immediate none, .dead, .dead, s20, .dead, .dead,
            .immediate none, .dead, .immediate none, .dead, .immediate none ]
          retDst? retTarget? :: callers)
        cm (entryMemoryWithCaller cm))
      (stackStateV2
        (callFrameV2 1 11 1
          (b1RetLocals (.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)))
            n1 n2 ptr len
            (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)) none)
          retDst? retTarget? :: callers)
        cm (entryMemoryWithCaller cm)) := by
  have hBody : ∀ bk st l, activeFrameBody p (callFrameV2 1 bk st l retDst? retTarget?) = some Captured.body_1 :=
    fun _ _ _ => hB1
  -- bb8
  apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
    (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
    (evalRvalueV2_aggregateOption_some_ok rfl (checkValV2_usize hi64))
    (writePlaceDestV2_local_imm (checkValV2_opt_usize_some hi64) rfl rfl) rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl hFree20)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
  -- bb11 stmt 0
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  exact .refl _

private theorem b1_loop (p : Program)
    (hB1 : Trusted.MirSemantics.getElem? p.bodies 1 = some Captured.body_1)
    (cm : CallerMemory) (n1 n2 : Nat) (hn1 : n1 < 256) (hn2 : n2 < 256)
    (ptr : PtrVal) (len : UInt64) (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    ∀ (rem i : Nat) (v14 v15 : Option Val),
      i + rem = len.toNat →
      (∀ j : Nat, j < i →
        ∃ b : Nat, Spec.sliceByteNat? cm ptr j = some b ∧ ¬ (b = n1 ∨ b = n2)) →
      ∃ (retVal : Val) (v14' v15' : Option Val),
        Spec.isFirstMatchOpt cm ptr len.toNat (fun b => b = n1 ∨ b = n2) retVal ∧
        RunsToV2 p
          (stackStateV2
            (callFrameV2 1 1 0 (b1Locals n1 n2 ptr len i v14 v15) retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm))
          (stackStateV2
            (callFrameV2 1 11 1 (b1RetLocals retVal n1 n2 ptr len v14' v15') retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm)) := by
  have hLenLt : len.toNat < isizeMaxBytes :=
    (sliceFromRawPartsCheck_u8_inv (sliceCheck_of_refValidInMem hRef)).2.1
  have hLen64 : len.toNat < Nat.pow 2 64 := isize_lt_2_64 hLenLt
  have hBody : ∀ bk st l, activeFrameBody p (callFrameV2 1 bk st l retDst? retTarget?) = some Captured.body_1 :=
    fun _ _ _ => hB1
  intro rem
  induction rem with
  | zero =>
    intro i v14 v15 hSum hPrev
    have hiEq : i = len.toNat := by omega
    have hi64 : i < Nat.pow 2 64 := by omega
    refine ⟨.optionVal none, v14, v15, ?_, ?_⟩
    · intro j hj; exact hPrev j (by omega)
    · -- bb1
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
        (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_coreCall_ok (hBody _ _ _) rfl rfl rfl rfl rfl rfl rfl
        (execCoreCall_sliceLen_ok hRef)
        (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
      -- bb2
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      have hLtFalse : Nat.blt i len.toNat = false := by
        rw [hiEq]
        cases hB : Nat.blt len.toNat len.toNat with
        | false => rfl
        | true => exact False.elim (Nat.lt_irrefl _ (lt_of_blt_true hB))
      have hBinLt : evalBinOp .lt
          (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
          (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) = .ok (.bool false) := by
        rw [evalBinOp_lt_usize hi64 hLen64, hLtFalse]
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      dsimp only
      -- bb10
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
      -- bb11 stmt 0
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      exact .refl _
  | succ rem' ih =>
    intro i v14 v15 hSum hPrev
    have hiLt : i < len.toNat := by omega
    have hi64 : i < Nat.pow 2 64 := isize_lt_2_64 (Nat.lt_trans hiLt hLenLt)
    have hi1_64 : i + 1 < Nat.pow 2 64 := isize_succ_lt_2_64 hiLt hLenLt
    have hBinLt : evalBinOp .lt
        (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
        (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) = .ok (.bool true) := by
      rw [evalBinOp_lt_usize hi64 hLen64, blt_true_of_lt hiLt]
    have hElem := evalRvalueV2_slice_index_u8_ok (vtables := Captured.body_1.vtables)
      (bodyLocals := Captured.body_1.locals) (sliceLid := 3) (idxLid := 13)
      (locals := [
        .immediate none,
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
        .immediate (some (.slicePtr ptr len)),
        .immediate none,
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        .immediate (some .unit),
        .immediate (some .unit),
        .immediate none,
        .dead, .dead, .dead,
        .immediate none,
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
        .immediate none,
        .dead, .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .dead, .immediate none, .dead, .immediate none ])
      rfl rfl rfl rfl hRef hiLt
    rcases hElem with ⟨b, hSpecB, hReadB⟩
    have hbLt : b.toNat < 256 := uint8_toNat_lt b
    -- bb1 -> bb2 -> bb3 -> bb4 (switchInt on b == n1)
    have hPrefix1 :
        RunsToV2 p
          (stackStateV2
            (callFrameV2 1 1 0 (b1Locals n1 n2 ptr len i v14 v15) retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm))
          (stackStateV2
            (callFrameV2 1 (if Nat.beq b.toNat n1 then 5 else 6) 0
              [ .immediate none,
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
                .immediate (some (.slicePtr ptr len)),
                .immediate none,
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                .immediate (some .unit),
                .immediate (some .unit),
                .immediate none,
                .dead, .dead, .dead,
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
                .dead,
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
                .immediate none,
                .immediate (some .unit),
                .immediate none, .immediate none, .immediate none,
                .dead, .dead, .dead,
                .immediate none, .dead, .immediate none, .dead, .immediate none ]
              retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm)) := by
      -- bb1
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
        (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_coreCall_ok (hBody _ _ _) rfl rfl rfl rfl rfl rfl rfl
        (execCoreCall_sliceLen_ok hRef)
        (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
      -- bb2
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      dsimp only
      -- bb3
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ptrMetadata_ok rfl rfl hRef)
        (writePlaceDestV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_assert_true_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      -- bb4
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl hReadB
        (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_u8 hn1) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_eq_u8 hbLt hn1)) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      exact .refl _
    cases hEq1 : Nat.beq b.toNat n1 with
    | true =>
      rw [hEq1] at hPrefix1
      have hbEq1 : b.toNat = n1 := Nat.eq_of_beq_eq_true hEq1
      refine ⟨.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩), none, ?_, ?_⟩
      · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hiLt
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact ⟨b.toNat, hSpecB, Or.inl hbEq1⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hPrev
      · refine runsToV2_trans hPrefix1 ?_
        -- bb5
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
        exact b1_bb8_to_ret p hB1 cm n1 n2 ptr len i hi64 b .dead rfl callers retDst? retTarget?
    | false =>
      rw [hEq1] at hPrefix1
      have hbNe1 : b.toNat ≠ n1 := by
        intro h; subst h; rw [Nat.beq_refl] at hEq1; cases hEq1
      -- bb6 (switchInt on b == n2)
      have hPrefix2 :
          RunsToV2 p
            (stackStateV2
              (callFrameV2 1 1 0 (b1Locals n1 n2 ptr len i v14 v15) retDst? retTarget? :: callers)
              cm (entryMemoryWithCaller cm))
            (stackStateV2
              (callFrameV2 1 (if Nat.beq b.toNat n2 then 7 else 9) 0
                [ .immediate none,
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
                  .immediate (some (.slicePtr ptr len)),
                  .immediate none,
                  .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                  .immediate (some .unit),
                  .immediate (some .unit),
                  .immediate none,
                  .dead, .dead, .dead,
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
                  .dead,
                  .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
                  .immediate none,
                  .immediate (some .unit),
                  .immediate none, .dead, .dead,
                  .immediate none, .immediate none, .immediate none,
                  .immediate none, .dead, .immediate none, .dead, .immediate none ]
                retDst? retTarget? :: callers)
              cm (entryMemoryWithCaller cm)) := by
        refine runsToV2_trans hPrefix1 ?_
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm (checkValV2_u8 hn2) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
          (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_eq_u8 hbLt hn2)) rfl rfl)
        apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
        exact .refl _
      cases hEq2 : Nat.beq b.toNat n2 with
      | true =>
        rw [hEq2] at hPrefix2
        have hbEq2 : b.toNat = n2 := Nat.eq_of_beq_eq_true hEq2
        refine ⟨.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
          some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩), none, ?_, ?_⟩
        · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
          · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hiLt
          · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact ⟨b.toNat, hSpecB, Or.inr hbEq2⟩
          · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hPrev
        · refine runsToV2_trans hPrefix2 ?_
          -- bb7
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
          exact b1_bb8_to_ret p hB1 cm n1 n2 ptr len i hi64 b (.immediate none) rfl callers retDst? retTarget?
      | false =>
        rw [hEq2] at hPrefix2
        have hbNe2 : b.toNat ≠ n2 := by
          intro h; subst h; rw [Nat.beq_refl] at hEq2; cases hEq2
        have hPrev' : ∀ j : Nat, j < i + 1 →
            ∃ b' : Nat, Spec.sliceByteNat? cm ptr j = some b' ∧ ¬ (b' = n1 ∨ b' = n2) := by
          intro j hj
          cases Nat.lt_or_eq_of_le (Nat.le_of_lt_succ hj) with
          | inl hLt => exact hPrev j hLt
          | inr hJ =>
            subst hJ
            refine ⟨b.toNat, hSpecB, ?_⟩
            intro hOr; cases hOr with
            | inl h1 => exact hbNe1 h1
            | inr h2 => exact hbNe2 h2
        have hRec := ih (i + 1)
          (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)) none
          (by omega) hPrev'
        rcases hRec with ⟨retVal, v14', v15', hPost, hRest⟩
        refine ⟨retVal, v14', v15', hPost, runsToV2_trans hPrefix2 ?_⟩
        -- bb9
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
          (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_add1_usize hi1_64))
          (writePlaceDestV2_local_imm (checkValV2_usize hi1_64) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
        exact hRest

private theorem b1_runs_to_ret (p : Program)
    (hB1 : Trusted.MirSemantics.getElem? p.bodies 1 = some Captured.body_1)
    (cm : CallerMemory) (n1 n2 : Nat) (hn1 : n1 < 256) (hn2 : n2 < 256)
    (ptr : PtrVal) (len : UInt64) (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    ∃ (retVal : Val) (v14' v15' : Option Val),
      Spec.isFirstMatchOpt cm ptr len.toNat (fun b => b = n1 ∨ b = n2) retVal ∧
      RunsToV2 p
        (stackStateV2
          (callFrameV2 1 0 0
            (initLocalsLoop Captured.body_1
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
               .slicePtr ptr len]
              0 Captured.body_1.locals)
            retDst? retTarget? :: callers)
          cm (entryMemoryWithCaller cm))
        (stackStateV2
          (callFrameV2 1 11 1 (b1RetLocals retVal n1 n2 ptr len v14' v15') retDst? retTarget? :: callers)
          cm (entryMemoryWithCaller cm)) := by
  have hBody : ∀ bk st l, activeFrameBody p (callFrameV2 1 bk st l retDst? retTarget?) = some Captured.body_1 :=
    fun _ _ _ => hB1
  have hLoop := b1_loop p hB1 cm n1 n2 hn1 hn2 ptr len hW hRef callers retDst? retTarget?
    len.toNat 0 none none (by omega) (fun j hj => by omega)
  rcases hLoop with ⟨retVal, v14', v15', hPost, hRuns⟩
  refine ⟨retVal, v14', v15', hPost, ?_⟩
  have hInitLoc : initLocalsLoop Captured.body_1
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .slicePtr ptr len]
      0 Captured.body_1.locals =
      [ .immediate none,
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
        .immediate (some (.slicePtr ptr len)),
        .immediate none, .dead, .dead, .immediate (some .unit),
        .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .immediate none,
        .dead, .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .dead, .immediate none, .dead, .immediate none ] := rfl
  rw [hInitLoc]
  apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
  exact hRuns

/-! ## Section 6: `body_2` (`memchr3_scalar`) Proof -/

private abbrev b2Locals (n1 n2 n3 : Nat) (ptr : PtrVal) (len : UInt64) (i : Nat)
    (v15 v16 : Option Val) : List LocalSlot :=
  [ .immediate none,                                                 -- 0: ret
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),   -- 1: n1
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),   -- 2: n2
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),   -- 3: n3
    .immediate (some (.slicePtr ptr len)),                           -- 4: haystack
    .immediate none,                                                 -- 5: never
    .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)), -- 6: i
    .immediate (some .unit),                                         -- 7: unit
    .immediate (some .unit),                                         -- 8: unit
    .dead, .dead, .dead, .dead, .dead, .dead,                        -- 9..14
    .immediate v15, .immediate v16,                                  -- 15..16
    .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, -- 17..26
    .immediate none, .dead, .immediate none, .dead, .immediate none ] -- 27..31

private abbrev b2RetLocals (retVal : Val) (n1 n2 n3 : Nat) (ptr : PtrVal) (len : UInt64)
    (v15 v16 : Option Val) : List LocalSlot :=
  [ .immediate (some retVal),
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
    .immediate (some (.slicePtr ptr len)),
    .immediate none,
    .dead,
    .dead,
    .immediate (some .unit),
    .dead, .dead, .dead, .dead, .dead, .dead,
    .immediate v15, .immediate v16,
    .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead,
    .immediate none, .dead, .immediate none, .dead, .immediate none ]

private theorem b2_bb10_to_ret (p : Program)
    (hB2 : Trusted.MirSemantics.getElem? p.bodies 2 = some Captured.body_2)
    (cm : CallerMemory) (n1 n2 n3 : Nat) (ptr : PtrVal) (len : UInt64) (i : Nat)
    (hi64 : i < Nat.pow 2 64) (b : UInt8) (s21 s24 : LocalSlot)
    (hFree21 : deallocateLocal (entryMemoryWithCaller cm) s21 = .ok (entryMemoryWithCaller cm))
    (hFree24 : deallocateLocal (entryMemoryWithCaller cm) s24 = .ok (entryMemoryWithCaller cm))
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    RunsToV2 p
      (stackStateV2
        (callFrameV2 2 10 0
          [ .immediate none,
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
            .immediate (some (.slicePtr ptr len)),
            .immediate none,
            .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
            .immediate (some .unit),
            .immediate (some .unit),
            .immediate none,
            .dead, .dead, .dead,
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
            .dead,
            .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
            .immediate none,
            .immediate (some .unit),
            .immediate none, .dead, .dead, s21, .dead, .dead, s24, .dead, .dead,
            .immediate none, .dead, .immediate none, .dead, .immediate none ]
          retDst? retTarget? :: callers)
        cm (entryMemoryWithCaller cm))
      (stackStateV2
        (callFrameV2 2 13 1
          (b2RetLocals (.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)))
            n1 n2 n3 ptr len
            (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)) none)
          retDst? retTarget? :: callers)
        cm (entryMemoryWithCaller cm)) := by
  have hBody : ∀ bk st l, activeFrameBody p (callFrameV2 2 bk st l retDst? retTarget?) = some Captured.body_2 :=
    fun _ _ _ => hB2
  -- bb10
  apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
    (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
    (evalRvalueV2_aggregateOption_some_ok rfl (checkValV2_usize hi64))
    (writePlaceDestV2_local_imm (checkValV2_opt_usize_some hi64) rfl rfl) rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl hFree24)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl hFree21)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
  -- bb13 stmt 0
  apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  exact .refl _

private theorem b2_loop (p : Program)
    (hB2 : Trusted.MirSemantics.getElem? p.bodies 2 = some Captured.body_2)
    (cm : CallerMemory) (n1 n2 n3 : Nat) (hn1 : n1 < 256) (hn2 : n2 < 256) (hn3 : n3 < 256)
    (ptr : PtrVal) (len : UInt64) (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    ∀ (rem i : Nat) (v15 v16 : Option Val),
      i + rem = len.toNat →
      (∀ j : Nat, j < i →
        ∃ b : Nat, Spec.sliceByteNat? cm ptr j = some b ∧ ¬ (b = n1 ∨ b = n2 ∨ b = n3)) →
      ∃ (retVal : Val) (v15' v16' : Option Val),
        Spec.isFirstMatchOpt cm ptr len.toNat (fun b => b = n1 ∨ b = n2 ∨ b = n3) retVal ∧
        RunsToV2 p
          (stackStateV2
            (callFrameV2 2 1 0 (b2Locals n1 n2 n3 ptr len i v15 v16) retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm))
          (stackStateV2
            (callFrameV2 2 13 1 (b2RetLocals retVal n1 n2 n3 ptr len v15' v16') retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm)) := by
  have hLenLt : len.toNat < isizeMaxBytes :=
    (sliceFromRawPartsCheck_u8_inv (sliceCheck_of_refValidInMem hRef)).2.1
  have hLen64 : len.toNat < Nat.pow 2 64 := isize_lt_2_64 hLenLt
  have hBody : ∀ bk st l, activeFrameBody p (callFrameV2 2 bk st l retDst? retTarget?) = some Captured.body_2 :=
    fun _ _ _ => hB2
  intro rem
  induction rem with
  | zero =>
    intro i v15 v16 hSum hPrev
    have hiEq : i = len.toNat := by omega
    have hi64 : i < Nat.pow 2 64 := by omega
    refine ⟨.optionVal none, v15, v16, ?_, ?_⟩
    · intro j hj; exact hPrev j (by omega)
    · -- bb1
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
        (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_coreCall_ok (hBody _ _ _) rfl rfl rfl rfl rfl rfl rfl
        (execCoreCall_sliceLen_ok hRef)
        (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
      -- bb2
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      have hLtFalse : Nat.blt i len.toNat = false := by
        rw [hiEq]
        cases hB : Nat.blt len.toNat len.toNat with
        | false => rfl
        | true => exact False.elim (Nat.lt_irrefl _ (lt_of_blt_true hB))
      have hBinLt : evalBinOp .lt
          (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
          (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) = .ok (.bool false) := by
        rw [evalBinOp_lt_usize hi64 hLen64, hLtFalse]
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      dsimp only
      -- bb12
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
      -- bb13 stmt 0
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      exact .refl _
  | succ rem' ih =>
    intro i v15 v16 hSum hPrev
    have hiLt : i < len.toNat := by omega
    have hi64 : i < Nat.pow 2 64 := isize_lt_2_64 (Nat.lt_trans hiLt hLenLt)
    have hi1_64 : i + 1 < Nat.pow 2 64 := isize_succ_lt_2_64 hiLt hLenLt
    have hBinLt : evalBinOp .lt
        (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)
        (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩) = .ok (.bool true) := by
      rw [evalBinOp_lt_usize hi64 hLen64, blt_true_of_lt hiLt]
    have hElem := evalRvalueV2_slice_index_u8_ok (vtables := Captured.body_2.vtables)
      (bodyLocals := Captured.body_2.locals) (sliceLid := 4) (idxLid := 14)
      (locals := [
        .immediate none,
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
        .immediate (some (.slicePtr ptr len)),
        .immediate none,
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        .immediate (some .unit),
        .immediate (some .unit),
        .immediate none,
        .dead, .dead, .dead,
        .immediate none,
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
        .immediate none,
        .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .dead, .immediate none, .dead, .immediate none ])
      rfl rfl rfl rfl hRef hiLt
    rcases hElem with ⟨b, hSpecB, hReadB⟩
    have hbLt : b.toNat < 256 := uint8_toNat_lt b
    -- bb1 -> bb2 -> bb3 -> bb4 (switchInt on b == n1)
    have hPrefix1 :
        RunsToV2 p
          (stackStateV2
            (callFrameV2 2 1 0 (b2Locals n1 n2 n3 ptr len i v15 v16) retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm))
          (stackStateV2
            (callFrameV2 2 (if Nat.beq b.toNat n1 then 5 else 6) 0
              [ .immediate none,
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
                .immediate (some (.slicePtr ptr len)),
                .immediate none,
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                .immediate (some .unit),
                .immediate (some .unit),
                .immediate none,
                .dead, .dead, .dead,
                .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
                .dead,
                .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
                .immediate none,
                .immediate (some .unit),
                .immediate none, .immediate none, .immediate none,
                .dead, .dead, .dead, .dead, .dead, .dead,
                .immediate none, .dead, .immediate none, .dead, .immediate none ]
              retDst? retTarget? :: callers)
            cm (entryMemoryWithCaller cm)) := by
      -- bb1
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
        (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_coreCall_ok (hBody _ _ _) rfl rfl rfl rfl rfl rfl rfl
        (execCoreCall_sliceLen_ok hRef)
        (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
      -- bb2
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      dsimp only
      -- bb3
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_usize hi64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_ptrMetadata_ok rfl rfl hRef)
        (writePlaceDestV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl hBinLt) rfl rfl)
      apply RunsToV2.step (evalStepV2_assert_true_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      -- bb4
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl hReadB
        (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
        (writePlaceDestV2_local_imm (checkValV2_u8 hn1) rfl rfl) rfl)
      apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
        (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_eq_u8 hbLt hn1)) rfl rfl)
      apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
      exact .refl _
    cases hEq1 : Nat.beq b.toNat n1 with
    | true =>
      rw [hEq1] at hPrefix1
      have hbEq1 : b.toNat = n1 := Nat.eq_of_beq_eq_true hEq1
      refine ⟨.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
        some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩), none, ?_, ?_⟩
      · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hiLt
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact ⟨b.toNat, hSpecB, Or.inl hbEq1⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hPrev
      · refine runsToV2_trans hPrefix1 ?_
        -- bb5
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
        exact b2_bb10_to_ret p hB2 cm n1 n2 n3 ptr len i hi64 b .dead .dead rfl rfl callers retDst? retTarget?
    | false =>
      rw [hEq1] at hPrefix1
      have hbNe1 : b.toNat ≠ n1 := by
        intro h; subst h; rw [Nat.beq_refl] at hEq1; cases hEq1
      -- bb6 (switchInt on b == n2)
      have hPrefix2 :
          RunsToV2 p
            (stackStateV2
              (callFrameV2 2 1 0 (b2Locals n1 n2 n3 ptr len i v15 v16) retDst? retTarget? :: callers)
              cm (entryMemoryWithCaller cm))
            (stackStateV2
              (callFrameV2 2 (if Nat.beq b.toNat n2 then 7 else 8) 0
                [ .immediate none,
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
                  .immediate (some (.slicePtr ptr len)),
                  .immediate none,
                  .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                  .immediate (some .unit),
                  .immediate (some .unit),
                  .immediate none,
                  .dead, .dead, .dead,
                  .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
                  .dead,
                  .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
                  .immediate none,
                  .immediate (some .unit),
                  .immediate none, .dead, .dead,
                  .immediate none, .immediate none, .immediate none,
                  .dead, .dead, .dead,
                  .immediate none, .dead, .immediate none, .dead, .immediate none ]
                retDst? retTarget? :: callers)
              cm (entryMemoryWithCaller cm)) := by
        refine runsToV2_trans hPrefix1 ?_
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm (checkValV2_u8 hn2) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
          (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_eq_u8 hbLt hn2)) rfl rfl)
        apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
        exact .refl _
      cases hEq2 : Nat.beq b.toNat n2 with
      | true =>
        rw [hEq2] at hPrefix2
        have hbEq2 : b.toNat = n2 := Nat.eq_of_beq_eq_true hEq2
        refine ⟨.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
          some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩), none, ?_, ?_⟩
        · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
          · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hiLt
          · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact ⟨b.toNat, hSpecB, Or.inr (Or.inl hbEq2)⟩
          · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hPrev
        · refine runsToV2_trans hPrefix2 ?_
          -- bb7
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
          exact b2_bb10_to_ret p hB2 cm n1 n2 n3 ptr len i hi64 b (.immediate none) .dead rfl rfl callers retDst? retTarget?
      | false =>
        rw [hEq2] at hPrefix2
        have hbNe2 : b.toNat ≠ n2 := by
          intro h; subst h; rw [Nat.beq_refl] at hEq2; cases hEq2
        -- bb8 (switchInt on b == n3)
        have hPrefix3 :
            RunsToV2 p
              (stackStateV2
                (callFrameV2 2 1 0 (b2Locals n1 n2 n3 ptr len i v15 v16) retDst? retTarget? :: callers)
                cm (entryMemoryWithCaller cm))
              (stackStateV2
                (callFrameV2 2 (if Nat.beq b.toNat n3 then 9 else 11) 0
                  [ .immediate none,
                    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
                    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
                    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
                    .immediate (some (.slicePtr ptr len)),
                    .immediate none,
                    .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
                    .immediate (some .unit),
                    .immediate (some .unit),
                    .immediate none,
                    .dead, .dead, .dead,
                    .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 b.toNat⟩)),
                    .dead,
                    .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
                    .immediate none,
                    .immediate (some .unit),
                    .immediate none, .dead, .dead,
                    .immediate none, .dead, .dead,
                    .immediate none, .immediate none, .immediate none,
                    .immediate none, .dead, .immediate none, .dead, .immediate none ]
                  retDst? retTarget? :: callers)
                cm (entryMemoryWithCaller cm)) := by
          refine runsToV2_trans hPrefix2 ?_
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
            (writePlaceDestV2_local_imm (checkValV2_u8 hbLt) rfl rfl) rfl)
          apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl
            (writePlaceDestV2_local_imm (checkValV2_u8 hn3) rfl rfl) rfl)
          apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
            (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_eq_u8 hbLt hn3)) rfl rfl)
          apply RunsToV2.step (evalStepV2_switchInt_bool_callers (hBody _ _ _) rfl rfl rfl rfl rfl)
          exact .refl _
        cases hEq3 : Nat.beq b.toNat n3 with
        | true =>
          rw [hEq3] at hPrefix3
          have hbEq3 : b.toNat = n3 := Nat.eq_of_beq_eq_true hEq3
          refine ⟨.optionVal (some (.scalar ⟨.isize, false, BitVec.ofNat 128 i⟩)),
            some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩), none, ?_, ?_⟩
          · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
            · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hiLt
            · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact ⟨b.toNat, hSpecB, Or.inr (Or.inr hbEq3)⟩
            · rw [bv128_toNat_lt (u64_lt_2_128 hi64)]; exact hPrev
          · refine runsToV2_trans hPrefix3 ?_
            -- bb9
            apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
            apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
            apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
            exact b2_bb10_to_ret p hB2 cm n1 n2 n3 ptr len i hi64 b (.immediate none) (.immediate none) rfl rfl callers retDst? retTarget?
        | false =>
          rw [hEq3] at hPrefix3
          have hbNe3 : b.toNat ≠ n3 := by
            intro h; subst h; rw [Nat.beq_refl] at hEq3; cases hEq3
          have hPrev' : ∀ j : Nat, j < i + 1 →
              ∃ b' : Nat, Spec.sliceByteNat? cm ptr j = some b' ∧ ¬ (b' = n1 ∨ b' = n2 ∨ b' = n3) := by
            intro j hj
            cases Nat.lt_or_eq_of_le (Nat.le_of_lt_succ hj) with
            | inl hLt => exact hPrev j hLt
            | inr hJ =>
              subst hJ
              refine ⟨b.toNat, hSpecB, ?_⟩
              intro hOr
              cases hOr with
              | inl h1 => exact hbNe1 h1
              | inr h23 =>
                cases h23 with
                | inl h2 => exact hbNe2 h2
                | inr h3 => exact hbNe3 h3
          have hRec := ih (i + 1)
            (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)) none
            (by omega) hPrev'
          rcases hRec with ⟨retVal, v15', v16', hPost, hRest⟩
          refine ⟨retVal, v15', v16', hPost, runsToV2_trans hPrefix3 ?_⟩
          -- bb11
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl
            (evalRvalueV2_binOp_ok rfl rfl (evalBinOp_add1_usize hi1_64))
            (writePlaceDestV2_local_imm (checkValV2_usize hi1_64) rfl rfl) rfl)
          apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_storageDead_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
          apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
          exact hRest

private theorem b2_runs_to_ret (p : Program)
    (hB2 : Trusted.MirSemantics.getElem? p.bodies 2 = some Captured.body_2)
    (cm : CallerMemory) (n1 n2 n3 : Nat) (hn1 : n1 < 256) (hn2 : n2 < 256) (hn3 : n3 < 256)
    (ptr : PtrVal) (len : UInt64) (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ())
    (callers : List FrameState) (retDst? : Option Place) (retTarget? : Option BasicBlockId) :
    ∃ (retVal : Val) (v15' v16' : Option Val),
      Spec.isFirstMatchOpt cm ptr len.toNat (fun b => b = n1 ∨ b = n2 ∨ b = n3) retVal ∧
      RunsToV2 p
        (stackStateV2
          (callFrameV2 2 0 0
            (initLocalsLoop Captured.body_2
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
               .slicePtr ptr len]
              0 Captured.body_2.locals)
            retDst? retTarget? :: callers)
          cm (entryMemoryWithCaller cm))
        (stackStateV2
          (callFrameV2 2 13 1 (b2RetLocals retVal n1 n2 n3 ptr len v15' v16') retDst? retTarget? :: callers)
          cm (entryMemoryWithCaller cm)) := by
  have hBody : ∀ bk st l, activeFrameBody p (callFrameV2 2 bk st l retDst? retTarget?) = some Captured.body_2 :=
    fun _ _ _ => hB2
  have hLoop := b2_loop p hB2 cm n1 n2 n3 hn1 hn2 hn3 ptr len hW hRef callers retDst? retTarget?
    len.toNat 0 none none (by omega) (fun j hj => by omega)
  rcases hLoop with ⟨retVal, v15', v16', hPost, hRuns⟩
  refine ⟨retVal, v15', v16', hPost, ?_⟩
  have hInitLoc : initLocalsLoop Captured.body_2
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
       .slicePtr ptr len]
      0 Captured.body_2.locals =
      [ .immediate none,
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
        .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
        .immediate (some (.slicePtr ptr len)),
        .immediate none, .dead, .dead, .immediate (some .unit),
        .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .immediate none,
        .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead, .dead,
        .immediate none, .dead, .immediate none, .dead, .immediate none ] := rfl
  rw [hInitLoc]
  apply RunsToV2.step (evalStepV2_storageLive_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_assign_local_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_storageLive_unit_callers (hBody _ _ _) rfl rfl rfl rfl rfl rfl)
  apply RunsToV2.step (evalStepV2_goto_callers (hBody _ _ _) rfl rfl rfl rfl)
  exact hRuns

/-! ## Section 7: `body_3` (`skip_to`), `body_4` (`skip_to2`), `body_5` (`skip_to3`) Proofs -/

private theorem evalStepV2_nop_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {cm : CallerMemory} {m : MemoryState}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = some .nop) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with stmtIdx := f.stmtIdx + 1 } :: callers) cm m) := by
  apply evalStepV2_stmt_callers hBody hBB hStmt
  rfl

private theorem evalStepV2_switchInt_optDiscr_none_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {opnd : Operand}
    {tNone tSome tUnreach : BasicBlockId}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = none)
    (hLen : Nat.beq f.stmtIdx bb.statements.length = true)
    (hTerm : bb.terminator = .switchInt opnd
      ⟨[(BitVec.ofNat 128 0, tNone), (BitVec.ofNat 128 1, tSome)], tUnreach⟩)
    (hOp : evalPrimitiveOperandV2 body.locals f.locals m opnd =
      .ok (.scalar ⟨.isize, true, BitVec.ofNat 128 0⟩, l1, m1)) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with blockIdx := tNone, stmtIdx := 0, locals := l1 } :: callers) cm m1) := by
  apply evalStepV2_term_callers hBody hBB hStmt hLen (.inr ⟨opnd, _, hTerm⟩)
  unfold evalTerminatorV2
  rw [hTerm]
  dsimp only
  rw [hOp]
  rfl

private theorem evalStepV2_switchInt_optDiscr_some_callers {p : Program} {body : Body} {bb : BasicBlock}
    {f : FrameState} {callers : List FrameState} {l1 : List LocalSlot}
    {cm : CallerMemory} {m m1 : MemoryState} {opnd : Operand}
    {tNone tSome tUnreach : BasicBlockId}
    (hBody : activeFrameBody p f = some body)
    (hBB : Trusted.MirSemantics.getElem? body.basicBlocks f.blockIdx = some bb)
    (hStmt : Trusted.MirSemantics.getElem? bb.statements f.stmtIdx = none)
    (hLen : Nat.beq f.stmtIdx bb.statements.length = true)
    (hTerm : bb.terminator = .switchInt opnd
      ⟨[(BitVec.ofNat 128 0, tNone), (BitVec.ofNat 128 1, tSome)], tUnreach⟩)
    (hOp : evalPrimitiveOperandV2 body.locals f.locals m opnd =
      .ok (.scalar ⟨.isize, true, BitVec.ofNat 128 1⟩, l1, m1)) :
    evalStepV2 p (stackStateV2 (f :: callers) cm m) =
      .step (stackStateV2 ({ f with blockIdx := tSome, stmtIdx := 0, locals := l1 } :: callers) cm m1) := by
  apply evalStepV2_term_callers hBody hBB hStmt hLen (.inr ⟨opnd, _, hTerm⟩)
  unfold evalTerminatorV2
  rw [hTerm]
  dsimp only
  rw [hOp]
  rfl

private theorem checkValV2_isize_signed_of_lt {i : Nat} (h : i < Nat.pow 2 64) :
    checkValV2 (.scalar ⟨.isize, true, BitVec.ofNat 128 i⟩) (.int .isize true) = true := by
  unfold checkValV2 checkVal Val.ty? ScalarVal.wf
  dsimp only
  rw [truncateBits_isize_of_lt h, beq_self_eq_true]
  rfl

private theorem checkValV2_isize_signed_1 :
    checkValV2 (.scalar ⟨.isize, true, BitVec.ofNat 128 1⟩) (.int .isize true) = true :=
  checkValV2_isize_signed_of_lt (by decide)

private theorem checkValV2_usize_sv {sv : ScalarVal}
    (hW : IntWidth.beq sv.width .isize = true) (hS : sv.signed = false)
    (hLt : sv.bits.toNat < Nat.pow 2 64) :
    checkValV2 (.scalar sv) (.int .isize false) = true := by
  cases sv with
  | mk w s bits =>
    dsimp only at hW hS hLt
    cases w with
    | isize =>
      subst hS
      unfold checkValV2 checkVal Val.ty? ScalarVal.wf
      dsimp only
      have hEq : truncateBits .isize bits = bits := by
        apply bitVec_eq_of_toNat_eq
        rw [toNat_truncateBits]
        exact Nat.mod_eq_of_lt hLt
      rw [hEq, beq_self_eq_true]
      rfl
    | _ => cases hW

private theorem checkValV2_opt_usize_of_post {cm : CallerMemory} {ptr : PtrVal} {len : Nat}
    {pred : Nat → Prop} {retVal : Val}
    (hLen64 : len < Nat.pow 2 64)
    (hPost : Spec.isFirstMatchOpt cm ptr len pred retVal) :
    checkValV2 retVal (.option (.int .isize false)) = true := by
  cases retVal with
  | optionVal ov =>
    cases ov with
    | none => rfl
    | some v =>
      cases v with
      | scalar sv =>
        rcases hPost with ⟨hW, hS, hLt, _, _⟩
        exact checkValV2_usize_sv hW hS (Nat.lt_trans hLt hLen64)
      | _ => exact False.elim hPost
  | _ => exact False.elim hPost

private theorem opt_usize_refs_ok (cm : CallerMemory) (m : MemoryState) (retVal : Val)
    {ptr : PtrVal} {len : Nat} {pred : Nat → Prop}
    (hPost : Spec.isFirstMatchOpt cm ptr len pred retVal) :
    refsStayInCallerMem cm (.option (.int .isize false)) retVal = true ∧
    refsValidInMem m (.option (.int .isize false)) retVal = true ∧
    spansPairwiseDisjoint (valueAccessSpans m (.option (.int .isize false)) retVal) = true := by
  cases retVal with
  | optionVal ov =>
    cases ov with
    | none => exact ⟨rfl, rfl, rfl⟩
    | some v =>
      cases v with
      | scalar sv => exact ⟨rfl, rfl, rfl⟩
      | _ => exact False.elim hPost
  | _ => exact False.elim hPost

private theorem usize_refs_ok (cm : CallerMemory) (m : MemoryState) (sv : ScalarVal) :
    refsStayInCallerMem cm (.int .isize false) (.scalar sv) = true ∧
    refsValidInMem m (.int .isize false) (.scalar sv) = true ∧
    spansPairwiseDisjoint (valueAccessSpans m (.int .isize false) (.scalar sv)) = true :=
  ⟨rfl, rfl, rfl⟩

private theorem spansPairwiseDisjoint_list_1 (m : MemoryState) (n : Nat) (ptr : PtrVal) (len : UInt64) :
    spansPairwiseDisjoint (valueAccessSpansList m
      [.int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]) = true := by
  cases ptr with
  | mk aid off w => cases aid <;> rfl

private theorem spansPairwiseDisjoint_list_2 (m : MemoryState) (n1 n2 : Nat) (ptr : PtrVal) (len : UInt64) :
    spansPairwiseDisjoint (valueAccessSpansList m
      [.int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .slicePtr ptr len]) = true := by
  cases ptr with
  | mk aid off w => cases aid <;> rfl

private theorem spansPairwiseDisjoint_list_3 (m : MemoryState) (n1 n2 n3 : Nat) (ptr : PtrVal) (len : UInt64) :
    spansPairwiseDisjoint (valueAccessSpansList m
      [.int .i8 false, .int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
       .slicePtr ptr len]) = true := by
  cases ptr with
  | mk aid off w => cases aid <;> rfl

private theorem checkArgsMatchV2_1 {n : Nat} {ptr : PtrVal} {len : UInt64}
    (hn : n < 256) (hW : ptr.width = .isize) :
    checkArgsMatchV2
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]
      [.int .i8 false, .ref .shared (.slice (.int .i8 false))] = true := by
  dsimp only [checkArgsMatchV2]
  rw [checkValV2_u8 hn, checkValV2_slice_u8 hW]
  rfl

private theorem checkArgsMatchV2_2 {n1 n2 : Nat} {ptr : PtrVal} {len : UInt64}
    (hn1 : n1 < 256) (hn2 : n2 < 256) (hW : ptr.width = .isize) :
    checkArgsMatchV2
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .slicePtr ptr len]
      [.int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))] = true := by
  dsimp only [checkArgsMatchV2]
  rw [checkValV2_u8 hn1, checkValV2_u8 hn2, checkValV2_slice_u8 hW]
  rfl

private theorem checkArgsMatchV2_3 {n1 n2 n3 : Nat} {ptr : PtrVal} {len : UInt64}
    (hn1 : n1 < 256) (hn2 : n2 < 256) (hn3 : n3 < 256) (hW : ptr.width = .isize) :
    checkArgsMatchV2
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
       .slicePtr ptr len]
      [.int .i8 false, .int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))] = true := by
  dsimp only [checkArgsMatchV2]
  rw [checkValV2_u8 hn1, checkValV2_u8 hn2, checkValV2_u8 hn3, checkValV2_slice_u8 hW]
  rfl

private theorem refsValidInMemList_1 {m : MemoryState} {n : Nat} {ptr : PtrVal} {len : UInt64}
    (hRef : refValidInMem m .shared (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    refsValidInMemList m
      [.int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len] = true := by
  dsimp only [refsValidInMemList, refsValidInMem]
  rw [hRef]
  rfl

private theorem refsValidInMemList_2 {m : MemoryState} {n1 n2 : Nat} {ptr : PtrVal} {len : UInt64}
    (hRef : refValidInMem m .shared (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    refsValidInMemList m
      [.int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .slicePtr ptr len] = true := by
  dsimp only [refsValidInMemList, refsValidInMem]
  rw [hRef]
  rfl

private theorem refsValidInMemList_3 {m : MemoryState} {n1 n2 n3 : Nat} {ptr : PtrVal} {len : UInt64}
    (hRef : refValidInMem m .shared (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    refsValidInMemList m
      [.int .i8 false, .int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))]
      [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
       .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
       .slicePtr ptr len] = true := by
  dsimp only [refsValidInMemList, refsValidInMem]
  rw [hRef]
  rfl

private theorem b3_runs_to_ret (p : Program)
    (hB0 : Trusted.MirSemantics.getElem? p.bodies 0 = some Captured.body_0)
    (hB3 : Trusted.MirSemantics.getElem? p.bodies 3 = some Captured.body_3)
    (hVt : p.vtables = [])
    (cm : CallerMemory) (n : Nat) (hn : n < 256) (ptr : PtrVal) (len : UInt64)
    (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    ∃ (sv : ScalarVal) (lRet : List LocalSlot),
      Trusted.MirSemantics.getElem? lRet 0 = some (.immediate (some (.scalar sv))) ∧
      Spec.isFirstSkipLen cm ptr len.toNat (fun b => b = n) (.scalar sv) ∧
      RunsToV2 p
        (stateV2
          (frameV2 3 0 0
            (initLocalsLoop Captured.body_3
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]
              0 Captured.body_3.locals))
          cm (entryMemoryWithCaller cm))
        (stateV2 (frameV2 3 6 1 lRet) cm (entryMemoryWithCaller cm)) := by
  have hLenLt : len.toNat < isizeMaxBytes :=
    (sliceFromRawPartsCheck_u8_inv (sliceCheck_of_refValidInMem hRef)).2.1
  have hLen64 : len.toNat < Nat.pow 2 64 := isize_lt_2_64 hLenLt
  have hBody3 : ∀ bk st l, activeFrameBody p (frameV2 3 bk st l) = some Captured.body_3 :=
    fun _ _ _ => hB3
  have hVtOk : ((p.vtables.isEmpty && Captured.body_0.vtables.isEmpty) ||
      vtableDescListBeq Captured.body_0.vtables p.vtables) = true := by
    rw [hVt]; rfl
  let callerAtCall : FrameState := frameV2 3 0 5
    [ .immediate none,
      .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
      .immediate (some (.slicePtr ptr len)),
      .immediate none,
      .immediate none, .immediate none, .immediate none,
      .immediate none, .dead, .dead ]
  have hCall := b0_runs_to_ret p hB0 cm n hn ptr len hW hRef [callerAtCall] (some ⟨4, []⟩) (some 1)
  rcases hCall with ⟨retVal, v15', v16', hPost, hCalleeRuns⟩
  have hChkOpt := checkValV2_opt_usize_of_post hLen64 hPost
  have hRefsOpt := opt_usize_refs_ok cm (entryMemoryWithCaller cm) retVal hPost
  have hToBb1 :
      RunsToV2 p
        (stateV2
          (frameV2 3 0 0
            (initLocalsLoop Captured.body_3
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]
              0 Captured.body_3.locals))
          cm (entryMemoryWithCaller cm))
        (stateV2
          (frameV2 3 1 0
            [ .immediate none,
              .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
              .immediate (some (.slicePtr ptr len)),
              .immediate none,
              .immediate (some retVal), .immediate none, .immediate none,
              .immediate none, .dead, .dead ])
          cm (entryMemoryWithCaller cm)) := by
    have hInitLoc : initLocalsLoop Captured.body_3
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len]
        0 Captured.body_3.locals =
        [ .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead, .dead,
          .immediate none, .dead, .dead ] := rfl
    rw [hInitLoc]
    -- bb0
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl rfl
      (writePlaceDestV2_local_imm (checkValV2_u8 hn) rfl rfl) rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl
      (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
      (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
    have hEvalCall : evalArgOperandsV2 Captured.body_3.locals
        [ .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none,
          .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead ]
        (entryMemoryWithCaller cm)
        [ .move ⟨5, []⟩, .move ⟨6, []⟩ ] =
        .ok (
          [ (.int .i8 false, .scalar ⟨.i8, false, BitVec.ofNat 128 n⟩),
            (.ref .shared (.slice (.int .i8 false)), .slicePtr ptr len) ],
          callerAtCall.locals,
          entryMemoryWithCaller cm) := rfl
    apply RunsToV2.step (evalStepV2_call_ok_imm (hBody3 _ _ _) rfl rfl rfl rfl rfl hB0
      rfl rfl rfl hEvalCall rfl rfl
      (checkArgsMatchV2_1 hn hW) (refsValidInMemList_1 hRef)
      (spansPairwiseDisjoint_list_1 (entryMemoryWithCaller cm) n ptr len)
      rfl rfl rfl rfl rfl rfl rfl hVtOk)
    refine runsToV2_trans hCalleeRuns ?_
    have hAct0 : activeFrameBody p
        (callFrameV2 0 8 1 (b0RetLocals retVal n ptr len v15' v16') (some ⟨4, []⟩) (some 1)) =
        some Captured.body_0 := hB0
    apply RunsToV2.step (evalStepV2_return_call_ok hAct0 rfl rfl rfl rfl rfl rfl rfl
      rfl hRefsOpt.2.1 hRefsOpt.2.2 rfl rfl (hBody3 _ _ _) rfl rfl rfl rfl rfl
      (writePlaceV2_local_imm hChkOpt rfl rfl))
    exact .refl _
  cases retVal with
  | optionVal ov =>
    cases ov with
    | none =>
      refine ⟨⟨.isize, false, BitVec.ofNat 128 len.toNat⟩,
        [ .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead, .dead,
          .immediate none, .dead, .dead ],
        rfl, ?_, ?_⟩
      · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; exact Nat.le_refl _
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; exact hPost
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; intro hLt; exact False.elim (Nat.lt_irrefl _ hLt)
      · refine runsToV2_trans hToBb1 ?_
        -- bb1
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_nop_callers (hBody3 _ _ _) rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_switchInt_optDiscr_none_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl)
        -- bb3
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl
          (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
          (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_coreCall_ok (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl rfl
          (execCoreCall_sliceLen_ok hRef)
          (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
        -- bb5
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody3 _ _ _) rfl rfl rfl rfl)
        -- bb6
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
    | some v =>
      cases v with
      | scalar sv =>
        rcases hPost with ⟨hSW, hSS, hSLt, hMatch, hPrev⟩
        have hChkSv := checkValV2_usize_sv hSW hSS (Nat.lt_trans hSLt hLen64)
        refine ⟨sv,
          [ .immediate (some (.scalar sv)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩)),
            .immediate (some (.slicePtr ptr len)),
            .immediate none, .dead, .dead, .dead,
            .immediate none, .dead, .dead ],
          rfl, ⟨hSW, hSS, Nat.le_of_lt hSLt, hPrev, fun _ => hMatch⟩, ?_⟩
        refine runsToV2_trans hToBb1 ?_
        -- bb1
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_nop_callers (hBody3 _ _ _) rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm checkValV2_isize_signed_1 rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_switchInt_optDiscr_some_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl)
        -- bb4
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm hChkSv rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody3 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm hChkSv rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody3 _ _ _) rfl rfl rfl rfl)
        -- bb6
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody3 _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
      | _ => exact False.elim hPost
  | _ => exact False.elim hPost

private theorem b4_runs_to_ret (p : Program)
    (hB1 : Trusted.MirSemantics.getElem? p.bodies 1 = some Captured.body_1)
    (hB4 : Trusted.MirSemantics.getElem? p.bodies 4 = some Captured.body_4)
    (hVt : p.vtables = [])
    (cm : CallerMemory) (n1 n2 : Nat) (hn1 : n1 < 256) (hn2 : n2 < 256)
    (ptr : PtrVal) (len : UInt64) (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    ∃ (sv : ScalarVal) (lRet : List LocalSlot),
      Trusted.MirSemantics.getElem? lRet 0 = some (.immediate (some (.scalar sv))) ∧
      Spec.isFirstSkipLen cm ptr len.toNat (fun b => b = n1 ∨ b = n2) (.scalar sv) ∧
      RunsToV2 p
        (stateV2
          (frameV2 4 0 0
            (initLocalsLoop Captured.body_4
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
               .slicePtr ptr len]
              0 Captured.body_4.locals))
          cm (entryMemoryWithCaller cm))
        (stateV2 (frameV2 4 6 1 lRet) cm (entryMemoryWithCaller cm)) := by
  have hLenLt : len.toNat < isizeMaxBytes :=
    (sliceFromRawPartsCheck_u8_inv (sliceCheck_of_refValidInMem hRef)).2.1
  have hLen64 : len.toNat < Nat.pow 2 64 := isize_lt_2_64 hLenLt
  have hBody4 : ∀ bk st l, activeFrameBody p (frameV2 4 bk st l) = some Captured.body_4 :=
    fun _ _ _ => hB4
  have hVtOk : ((p.vtables.isEmpty && Captured.body_1.vtables.isEmpty) ||
      vtableDescListBeq Captured.body_1.vtables p.vtables) = true := by
    rw [hVt]; rfl
  let callerAtCall : FrameState := frameV2 4 0 7
    [ .immediate none,
      .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
      .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
      .immediate (some (.slicePtr ptr len)),
      .immediate none,
      .immediate none, .immediate none, .immediate none, .immediate none,
      .immediate none, .dead, .dead ]
  have hCall := b1_runs_to_ret p hB1 cm n1 n2 hn1 hn2 ptr len hW hRef [callerAtCall] (some ⟨5, []⟩) (some 1)
  rcases hCall with ⟨retVal, v14', v15', hPost, hCalleeRuns⟩
  have hChkOpt := checkValV2_opt_usize_of_post hLen64 hPost
  have hRefsOpt := opt_usize_refs_ok cm (entryMemoryWithCaller cm) retVal hPost
  have hToBb1 :
      RunsToV2 p
        (stateV2
          (frameV2 4 0 0
            (initLocalsLoop Captured.body_4
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
               .slicePtr ptr len]
              0 Captured.body_4.locals))
          cm (entryMemoryWithCaller cm))
        (stateV2
          (frameV2 4 1 0
            [ .immediate none,
              .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
              .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
              .immediate (some (.slicePtr ptr len)),
              .immediate none,
              .immediate (some retVal), .immediate none, .immediate none, .immediate none,
              .immediate none, .dead, .dead ])
          cm (entryMemoryWithCaller cm)) := by
    have hInitLoc : initLocalsLoop Captured.body_4
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
         .slicePtr ptr len]
        0 Captured.body_4.locals =
        [ .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead, .dead, .dead,
          .immediate none, .dead, .dead ] := rfl
    rw [hInitLoc]
    -- bb0
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl rfl
      (writePlaceDestV2_local_imm (checkValV2_u8 hn1) rfl rfl) rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl rfl
      (writePlaceDestV2_local_imm (checkValV2_u8 hn2) rfl rfl) rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl
      (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
      (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
    have hEvalCall : evalArgOperandsV2 Captured.body_4.locals
        [ .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none,
          .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead ]
        (entryMemoryWithCaller cm)
        [ .move ⟨6, []⟩, .move ⟨7, []⟩, .move ⟨8, []⟩ ] =
        .ok (
          [ (.int .i8 false, .scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩),
            (.int .i8 false, .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩),
            (.ref .shared (.slice (.int .i8 false)), .slicePtr ptr len) ],
          callerAtCall.locals,
          entryMemoryWithCaller cm) := rfl
    apply RunsToV2.step (evalStepV2_call_ok_imm (hBody4 _ _ _) rfl rfl rfl rfl rfl hB1
      rfl rfl rfl hEvalCall rfl rfl
      (checkArgsMatchV2_2 hn1 hn2 hW) (refsValidInMemList_2 hRef)
      (spansPairwiseDisjoint_list_2 (entryMemoryWithCaller cm) n1 n2 ptr len)
      rfl rfl rfl rfl rfl rfl rfl hVtOk)
    refine runsToV2_trans hCalleeRuns ?_
    have hAct1 : activeFrameBody p
        (callFrameV2 1 11 1 (b1RetLocals retVal n1 n2 ptr len v14' v15') (some ⟨5, []⟩) (some 1)) =
        some Captured.body_1 := hB1
    apply RunsToV2.step (evalStepV2_return_call_ok hAct1 rfl rfl rfl rfl rfl rfl rfl
      rfl hRefsOpt.2.1 hRefsOpt.2.2 rfl rfl (hBody4 _ _ _) rfl rfl rfl rfl rfl
      (writePlaceV2_local_imm hChkOpt rfl rfl))
    exact .refl _
  cases retVal with
  | optionVal ov =>
    cases ov with
    | none =>
      refine ⟨⟨.isize, false, BitVec.ofNat 128 len.toNat⟩,
        [ .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead, .dead, .dead,
          .immediate none, .dead, .dead ],
        rfl, ?_, ?_⟩
      · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; exact Nat.le_refl _
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; exact hPost
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; intro hLt; exact False.elim (Nat.lt_irrefl _ hLt)
      · refine runsToV2_trans hToBb1 ?_
        -- bb1
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_nop_callers (hBody4 _ _ _) rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_switchInt_optDiscr_none_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl)
        -- bb3
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl
          (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
          (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_coreCall_ok (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl rfl
          (execCoreCall_sliceLen_ok hRef)
          (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
        -- bb5
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody4 _ _ _) rfl rfl rfl rfl)
        -- bb6
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
    | some v =>
      cases v with
      | scalar sv =>
        rcases hPost with ⟨hSW, hSS, hSLt, hMatch, hPrev⟩
        have hChkSv := checkValV2_usize_sv hSW hSS (Nat.lt_trans hSLt hLen64)
        refine ⟨sv,
          [ .immediate (some (.scalar sv)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
            .immediate (some (.slicePtr ptr len)),
            .immediate none, .dead, .dead, .dead, .dead,
            .immediate none, .dead, .dead ],
          rfl, ⟨hSW, hSS, Nat.le_of_lt hSLt, hPrev, fun _ => hMatch⟩, ?_⟩
        refine runsToV2_trans hToBb1 ?_
        -- bb1
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_nop_callers (hBody4 _ _ _) rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm checkValV2_isize_signed_1 rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_switchInt_optDiscr_some_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl)
        -- bb4
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm hChkSv rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody4 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm hChkSv rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody4 _ _ _) rfl rfl rfl rfl)
        -- bb6
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody4 _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
      | _ => exact False.elim hPost
  | _ => exact False.elim hPost

private theorem b5_runs_to_ret (p : Program)
    (hB2 : Trusted.MirSemantics.getElem? p.bodies 2 = some Captured.body_2)
    (hB5 : Trusted.MirSemantics.getElem? p.bodies 5 = some Captured.body_5)
    (hVt : p.vtables = [])
    (cm : CallerMemory) (n1 n2 n3 : Nat) (hn1 : n1 < 256) (hn2 : n2 < 256) (hn3 : n3 < 256)
    (ptr : PtrVal) (len : UInt64) (hW : ptr.width = .isize)
    (hRef : refValidInMem (entryMemoryWithCaller cm) .shared
      (.slice (.int .i8 false)) (.slicePtr ptr len) = .ok ()) :
    ∃ (sv : ScalarVal) (lRet : List LocalSlot),
      Trusted.MirSemantics.getElem? lRet 0 = some (.immediate (some (.scalar sv))) ∧
      Spec.isFirstSkipLen cm ptr len.toNat (fun b => b = n1 ∨ b = n2 ∨ b = n3) (.scalar sv) ∧
      RunsToV2 p
        (stateV2
          (frameV2 5 0 0
            (initLocalsLoop Captured.body_5
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
               .slicePtr ptr len]
              0 Captured.body_5.locals))
          cm (entryMemoryWithCaller cm))
        (stateV2 (frameV2 5 6 1 lRet) cm (entryMemoryWithCaller cm)) := by
  have hLenLt : len.toNat < isizeMaxBytes :=
    (sliceFromRawPartsCheck_u8_inv (sliceCheck_of_refValidInMem hRef)).2.1
  have hLen64 : len.toNat < Nat.pow 2 64 := isize_lt_2_64 hLenLt
  have hBody5 : ∀ bk st l, activeFrameBody p (frameV2 5 bk st l) = some Captured.body_5 :=
    fun _ _ _ => hB5
  have hVtOk : ((p.vtables.isEmpty && Captured.body_2.vtables.isEmpty) ||
      vtableDescListBeq Captured.body_2.vtables p.vtables) = true := by
    rw [hVt]; rfl
  let callerAtCall : FrameState := frameV2 5 0 9
    [ .immediate none,
      .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
      .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
      .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
      .immediate (some (.slicePtr ptr len)),
      .immediate none,
      .immediate none, .immediate none, .immediate none, .immediate none, .immediate none,
      .immediate none, .dead, .dead ]
  have hCall := b2_runs_to_ret p hB2 cm n1 n2 n3 hn1 hn2 hn3 ptr len hW hRef [callerAtCall] (some ⟨6, []⟩) (some 1)
  rcases hCall with ⟨retVal, v15', v16', hPost, hCalleeRuns⟩
  have hChkOpt := checkValV2_opt_usize_of_post hLen64 hPost
  have hRefsOpt := opt_usize_refs_ok cm (entryMemoryWithCaller cm) retVal hPost
  have hToBb1 :
      RunsToV2 p
        (stateV2
          (frameV2 5 0 0
            (initLocalsLoop Captured.body_5
              [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
               .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
               .slicePtr ptr len]
              0 Captured.body_5.locals))
          cm (entryMemoryWithCaller cm))
        (stateV2
          (frameV2 5 1 0
            [ .immediate none,
              .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
              .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
              .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
              .immediate (some (.slicePtr ptr len)),
              .immediate none,
              .immediate (some retVal), .immediate none, .immediate none, .immediate none, .immediate none,
              .immediate none, .dead, .dead ])
          cm (entryMemoryWithCaller cm)) := by
    have hInitLoc : initLocalsLoop Captured.body_5
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
         .slicePtr ptr len]
        0 Captured.body_5.locals =
        [ .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead, .dead, .dead, .dead,
          .immediate none, .dead, .dead ] := rfl
    rw [hInitLoc]
    -- bb0
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl
      (writePlaceDestV2_local_imm (checkValV2_u8 hn1) rfl rfl) rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl
      (writePlaceDestV2_local_imm (checkValV2_u8 hn2) rfl rfl) rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl
      (writePlaceDestV2_local_imm (checkValV2_u8 hn3) rfl rfl) rfl)
    apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
    apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl
      (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
      (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
    have hEvalCall : evalArgOperandsV2 Captured.body_5.locals
        [ .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none,
          .immediate none,
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead ]
        (entryMemoryWithCaller cm)
        [ .move ⟨7, []⟩, .move ⟨8, []⟩, .move ⟨9, []⟩, .move ⟨10, []⟩ ] =
        .ok (
          [ (.int .i8 false, .scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩),
            (.int .i8 false, .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩),
            (.int .i8 false, .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩),
            (.ref .shared (.slice (.int .i8 false)), .slicePtr ptr len) ],
          callerAtCall.locals,
          entryMemoryWithCaller cm) := rfl
    apply RunsToV2.step (evalStepV2_call_ok_imm (hBody5 _ _ _) rfl rfl rfl rfl rfl hB2
      rfl rfl rfl hEvalCall rfl rfl
      (checkArgsMatchV2_3 hn1 hn2 hn3 hW) (refsValidInMemList_3 hRef)
      (spansPairwiseDisjoint_list_3 (entryMemoryWithCaller cm) n1 n2 n3 ptr len)
      rfl rfl rfl rfl rfl rfl rfl hVtOk)
    refine runsToV2_trans hCalleeRuns ?_
    have hAct2 : activeFrameBody p
        (callFrameV2 2 13 1 (b2RetLocals retVal n1 n2 n3 ptr len v15' v16') (some ⟨6, []⟩) (some 1)) =
        some Captured.body_2 := hB2
    apply RunsToV2.step (evalStepV2_return_call_ok hAct2 rfl rfl rfl rfl rfl rfl rfl
      rfl hRefsOpt.2.1 hRefsOpt.2.2 rfl rfl (hBody5 _ _ _) rfl rfl rfl rfl rfl
      (writePlaceV2_local_imm hChkOpt rfl rfl))
    exact .refl _
  cases retVal with
  | optionVal ov =>
    cases ov with
    | none =>
      refine ⟨⟨.isize, false, BitVec.ofNat 128 len.toNat⟩,
        [ .immediate (some (.scalar ⟨.isize, false, BitVec.ofNat 128 len.toNat⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
          .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
          .immediate (some (.slicePtr ptr len)),
          .immediate none, .dead, .dead, .dead, .dead, .dead,
          .immediate none, .dead, .dead ],
        rfl, ?_, ?_⟩
      · refine ⟨rfl, rfl, ?_, ?_, ?_⟩
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; exact Nat.le_refl _
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; exact hPost
        · rw [bv128_toNat_lt (u64_lt_2_128 hLen64)]; intro hLt; exact False.elim (Nat.lt_irrefl _ hLt)
      · refine runsToV2_trans hToBb1 ?_
        -- bb1
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_nop_callers (hBody5 _ _ _) rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_switchInt_optDiscr_none_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl)
        -- bb3
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl
          (evalRvalueV2_ref_deref_ok rfl rfl rfl hRef rfl)
          (writePlaceDestV2_local_imm (checkValV2_slice_u8 hW) rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_coreCall_ok (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl rfl
          (execCoreCall_sliceLen_ok hRef)
          (writePlaceV2_local_imm (checkValV2_usize hLen64) rfl rfl) rfl rfl)
        -- bb5
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody5 _ _ _) rfl rfl rfl rfl)
        -- bb6
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
    | some v =>
      cases v with
      | scalar sv =>
        rcases hPost with ⟨hSW, hSS, hSLt, hMatch, hPrev⟩
        have hChkSv := checkValV2_usize_sv hSW hSS (Nat.lt_trans hSLt hLen64)
        refine ⟨sv,
          [ .immediate (some (.scalar sv)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩)),
            .immediate (some (.scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩)),
            .immediate (some (.slicePtr ptr len)),
            .immediate none, .dead, .dead, .dead, .dead, .dead,
            .immediate none, .dead, .dead ],
          rfl, ⟨hSW, hSS, Nat.le_of_lt hSLt, hPrev, fun _ => hMatch⟩, ?_⟩
        refine runsToV2_trans hToBb1 ?_
        -- bb1
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_nop_callers (hBody5 _ _ _) rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm checkValV2_isize_signed_1 rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_switchInt_optDiscr_some_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl)
        -- bb4
        apply RunsToV2.step (evalStepV2_storageLive_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm hChkSv rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_assign_local_callers (hBody5 _ _ _) rfl rfl rfl rfl
          (writePlaceDestV2_local_imm hChkSv rfl rfl) rfl)
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        apply RunsToV2.step (evalStepV2_goto_callers (hBody5 _ _ _) rfl rfl rfl rfl)
        -- bb6
        apply RunsToV2.step (evalStepV2_storageDead_callers (hBody5 _ _ _) rfl rfl rfl rfl rfl rfl)
        exact .refl _
      | _ => exact False.elim hPost
  | _ => exact False.elim hPost

/-! ## Section 8: Entry-Point Total Correctness & Top-Level `verify` -/

private theorem checkArgsMatchV2_inv_1 {args : List Val}
    (h : checkArgsMatchV2 args [.int .i8 false, .ref .shared (.slice (.int .i8 false))] = true) :
    ∃ (n : Nat) (_ : n < 256) (ptr : PtrVal) (len : UInt64) (_ : ptr.width = .isize),
      args = [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len] := by
  cases args with
  | nil => cases h
  | cons a1 r1 =>
    dsimp only [checkArgsMatchV2] at h
    cases h1 : checkValV2 a1 (.int .i8 false) with
    | false => rw [h1] at h; cases h
    | true =>
      rw [h1] at h
      cases r1 with
      | nil => cases h
      | cons a2 r2 =>
        dsimp only [checkArgsMatchV2] at h
        cases h2 : checkValV2 a2 (.ref .shared (.slice (.int .i8 false))) with
        | false => rw [h2] at h; cases h
        | true =>
          rw [h2] at h
          cases r2 with
          | cons _ _ => cases h
          | nil =>
            rcases checkValV2_u8_inv h1 with ⟨n, hn, rfl⟩
            rcases checkValV2_slice_u8_inv h2 with ⟨ptr, len, hW, rfl⟩
            exact ⟨n, hn, ptr, len, hW, rfl⟩

private theorem checkArgsMatchV2_inv_2 {args : List Val}
    (h : checkArgsMatchV2 args
      [.int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))] = true) :
    ∃ (n1 n2 : Nat) (_ : n1 < 256) (_ : n2 < 256) (ptr : PtrVal) (len : UInt64) (_ : ptr.width = .isize),
      args = [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
              .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
              .slicePtr ptr len] := by
  cases args with
  | nil => cases h
  | cons a1 r1 =>
    dsimp only [checkArgsMatchV2] at h
    cases h1 : checkValV2 a1 (.int .i8 false) with
    | false => rw [h1] at h; cases h
    | true =>
      rw [h1] at h
      cases r1 with
      | nil => cases h
      | cons a2 r2 =>
        dsimp only [checkArgsMatchV2] at h
        cases h2 : checkValV2 a2 (.int .i8 false) with
        | false => rw [h2] at h; cases h
        | true =>
          rw [h2] at h
          cases r2 with
          | nil => cases h
          | cons a3 r3 =>
            dsimp only [checkArgsMatchV2] at h
            cases h3 : checkValV2 a3 (.ref .shared (.slice (.int .i8 false))) with
            | false => rw [h3] at h; cases h
            | true =>
              rw [h3] at h
              cases r3 with
              | cons _ _ => cases h
              | nil =>
                rcases checkValV2_u8_inv h1 with ⟨n1, hn1, rfl⟩
                rcases checkValV2_u8_inv h2 with ⟨n2, hn2, rfl⟩
                rcases checkValV2_slice_u8_inv h3 with ⟨ptr, len, hW, rfl⟩
                exact ⟨n1, n2, hn1, hn2, ptr, len, hW, rfl⟩

private theorem checkArgsMatchV2_inv_3 {args : List Val}
    (h : checkArgsMatchV2 args
      [.int .i8 false, .int .i8 false, .int .i8 false, .ref .shared (.slice (.int .i8 false))] = true) :
    ∃ (n1 n2 n3 : Nat) (_ : n1 < 256) (_ : n2 < 256) (_ : n3 < 256)
      (ptr : PtrVal) (len : UInt64) (_ : ptr.width = .isize),
      args = [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
              .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
              .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
              .slicePtr ptr len] := by
  cases args with
  | nil => cases h
  | cons a1 r1 =>
    dsimp only [checkArgsMatchV2] at h
    cases h1 : checkValV2 a1 (.int .i8 false) with
    | false => rw [h1] at h; cases h
    | true =>
      rw [h1] at h
      cases r1 with
      | nil => cases h
      | cons a2 r2 =>
        dsimp only [checkArgsMatchV2] at h
        cases h2 : checkValV2 a2 (.int .i8 false) with
        | false => rw [h2] at h; cases h
        | true =>
          rw [h2] at h
          cases r2 with
          | nil => cases h
          | cons a3 r3 =>
            dsimp only [checkArgsMatchV2] at h
            cases h3 : checkValV2 a3 (.int .i8 false) with
            | false => rw [h3] at h; cases h
            | true =>
              rw [h3] at h
              cases r3 with
              | nil => cases h
              | cons a4 r4 =>
                dsimp only [checkArgsMatchV2] at h
                cases h4 : checkValV2 a4 (.ref .shared (.slice (.int .i8 false))) with
                | false => rw [h4] at h; cases h
                | true =>
                  rw [h4] at h
                  cases r4 with
                  | cons _ _ => cases h
                  | nil =>
                    rcases checkValV2_u8_inv h1 with ⟨n1, hn1, rfl⟩
                    rcases checkValV2_u8_inv h2 with ⟨n2, hn2, rfl⟩
                    rcases checkValV2_u8_inv h3 with ⟨n3, hn3, rfl⟩
                    rcases checkValV2_slice_u8_inv h4 with ⟨ptr, len, hW, rfl⟩
                    exact ⟨n1, n2, n3, hn1, hn2, hn3, ptr, len, hW, rfl⟩

private theorem body0_total : Spec.specMemchr1 Captured.program 0 := by
  intro q hValid
  let ctx : BodyCtx := ⟨Captured.program, 0, Captured.body_0⟩
  have hInit := ctx.initStateV2_ok_frameV2 rfl rfl hValid
  rcases hValid with ⟨hCM, hArgsMatch, hRefsList, _, _⟩
  rcases q with ⟨args, cm⟩
  rcases checkArgsMatchV2_inv_1 hArgsMatch with ⟨n, hn, ptr, len, hW, rfl⟩
  have hRef := refValid_slice_of_list_u8_1 hRefsList
  have hRun := b0_runs_to_ret ctx.entryProg rfl cm n hn ptr len hW hRef [] none none
  rcases hRun with ⟨retVal, v15', v16', hPost, hSteps⟩
  have hRefsRet := opt_usize_refs_ok cm (entryMemoryWithCaller cm) retVal hPost
  have hDone : RunsV2 ctx.entryProg (fun out => out = .returned ⟨retVal, cm⟩)
      (stateV2 (frameV2 0 0 0 (initLocalsLoop Captured.body_0
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len] 0 Captured.body_0.locals))
        cm (entryMemoryWithCaller cm)) :=
    runsToV2_runsV2 hSteps (runsV2_done (evalStepV2_return_entry_ok hCM rfl rfl rfl rfl rfl rfl rfl rfl
      hRefsRet.1 hRefsRet.2.1 hRefsRet.2.2) rfl)
  dsimp only
  refine total_clauses_of_runsV2 hInit hDone ?_
  refine ⟨rfl, ?_⟩
  dsimp only [Spec.argUintNat?, Spec.argSlice?]
  rw [bv128_toNat_lt (u8_lt_2_128 hn)]
  exact hPost

private theorem body1_total : Spec.specMemchr2 Captured.program 1 := by
  intro q hValid
  let ctx : BodyCtx := ⟨Captured.program, 1, Captured.body_1⟩
  have hInit := ctx.initStateV2_ok_frameV2 rfl rfl hValid
  rcases hValid with ⟨hCM, hArgsMatch, hRefsList, _, _⟩
  rcases q with ⟨args, cm⟩
  rcases checkArgsMatchV2_inv_2 hArgsMatch with ⟨n1, n2, hn1, hn2, ptr, len, hW, rfl⟩
  have hRef := refValid_slice_of_list_u8_2 hRefsList
  have hRun := b1_runs_to_ret ctx.entryProg rfl cm n1 n2 hn1 hn2 ptr len hW hRef [] none none
  rcases hRun with ⟨retVal, v14', v15', hPost, hSteps⟩
  have hRefsRet := opt_usize_refs_ok cm (entryMemoryWithCaller cm) retVal hPost
  have hDone : RunsV2 ctx.entryProg (fun out => out = .returned ⟨retVal, cm⟩)
      (stateV2 (frameV2 1 0 0 (initLocalsLoop Captured.body_1
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
         .slicePtr ptr len] 0 Captured.body_1.locals))
        cm (entryMemoryWithCaller cm)) :=
    runsToV2_runsV2 hSteps (runsV2_done (evalStepV2_return_entry_ok hCM rfl rfl rfl rfl rfl rfl rfl rfl
      hRefsRet.1 hRefsRet.2.1 hRefsRet.2.2) rfl)
  dsimp only
  refine total_clauses_of_runsV2 hInit hDone ?_
  refine ⟨rfl, ?_⟩
  dsimp only [Spec.argUintNat?, Spec.argSlice?]
  rw [bv128_toNat_lt (u8_lt_2_128 hn1), bv128_toNat_lt (u8_lt_2_128 hn2)]
  exact hPost

private theorem body2_total : Spec.specMemchr3 Captured.program 2 := by
  intro q hValid
  let ctx : BodyCtx := ⟨Captured.program, 2, Captured.body_2⟩
  have hInit := ctx.initStateV2_ok_frameV2 rfl rfl hValid
  rcases hValid with ⟨hCM, hArgsMatch, hRefsList, _, _⟩
  rcases q with ⟨args, cm⟩
  rcases checkArgsMatchV2_inv_3 hArgsMatch with ⟨n1, n2, n3, hn1, hn2, hn3, ptr, len, hW, rfl⟩
  have hRef := refValid_slice_of_list_u8_3 hRefsList
  have hRun := b2_runs_to_ret ctx.entryProg rfl cm n1 n2 n3 hn1 hn2 hn3 ptr len hW hRef [] none none
  rcases hRun with ⟨retVal, v15', v16', hPost, hSteps⟩
  have hRefsRet := opt_usize_refs_ok cm (entryMemoryWithCaller cm) retVal hPost
  have hDone : RunsV2 ctx.entryProg (fun out => out = .returned ⟨retVal, cm⟩)
      (stateV2 (frameV2 2 0 0 (initLocalsLoop Captured.body_2
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
         .slicePtr ptr len] 0 Captured.body_2.locals))
        cm (entryMemoryWithCaller cm)) :=
    runsToV2_runsV2 hSteps (runsV2_done (evalStepV2_return_entry_ok hCM rfl rfl rfl rfl rfl rfl rfl rfl
      hRefsRet.1 hRefsRet.2.1 hRefsRet.2.2) rfl)
  dsimp only
  refine total_clauses_of_runsV2 hInit hDone ?_
  refine ⟨rfl, ?_⟩
  dsimp only [Spec.argUintNat?, Spec.argSlice?]
  rw [bv128_toNat_lt (u8_lt_2_128 hn1), bv128_toNat_lt (u8_lt_2_128 hn2),
    bv128_toNat_lt (u8_lt_2_128 hn3)]
  exact hPost

private theorem probe_unique {cm : CallerMemory} {ptr : PtrVal} {len : Nat}
    {delimiter : Nat → Prop} {count expected : Nat}
    (candidate : Spec.firstMatchProbe cm ptr len delimiter count expected)
    (reference : Spec.firstMatchProbe cm ptr len delimiter expected count) : count = expected := by
  have notEarlier : ∀ {left right},
      Spec.firstMatchProbe cm ptr len delimiter left right →
      Spec.firstMatchProbe cm ptr len delimiter right left → right ≤ left := by
    intro left right earlier later
    cases Nat.lt_or_ge left right with
    | inr bound => exact bound
    | inl before =>
      rcases earlier.2.1 (Nat.lt_of_lt_of_le before later.1) with ⟨byte, read, hit⟩
      rcases later.2.2 before with ⟨other, same, miss⟩
      rw [read] at same
      cases same
      exact False.elim (miss hit)
  exact Nat.le_antisymm (notEarlier reference candidate) (notEarlier candidate reference)

private theorem silentSkip_of_first {cm : CallerMemory} {ptr : PtrVal} {len : Nat}
    {delimiter : Nat → Prop} {result : ScalarVal}
    (first : Spec.isFirstSkipLen cm ptr len delimiter (.scalar result)) :
    Spec.silentSkip cm ptr len delimiter (.scalar result) := by
  have probes : ∀ probe, Spec.firstMatchProbe cm ptr len delimiter result.bits.toNat probe :=
    fun probe => ⟨first.2.2.1, first.2.2.2.2, first.2.2.2.1 probe⟩
  refine ⟨first, probes, fun count candidate => probe_unique candidate (probes count), ?_⟩
  intro State step bulk advance
  have sameState : ∀ count, count ≤ result.bits.toNat →
      Spec.stepPrefix cm ptr step (bulk 0) count = some (bulk count) := by
    intro count
    induction count with
    | zero => intro _; rfl
    | succ index previous =>
      intro bound
      have before : index < result.bits.toNat := bound
      rcases first.2.2.2.1 index before with ⟨byte, read, inert⟩
      rw [Spec.stepPrefix, previous (Nat.le_of_lt before), read]
      exact advance index before byte read inert
  exact sameState result.bits.toNat (Nat.le_refl _)

private theorem body3_total : Spec.specSkipTo1 Captured.program 3 := by
  intro q hValid
  let ctx : BodyCtx := ⟨Captured.program, 3, Captured.body_3⟩
  have hInit := ctx.initStateV2_ok_frameV2 rfl rfl hValid
  rcases hValid with ⟨hCM, hArgsMatch, hRefsList, _, _⟩
  rcases q with ⟨args, cm⟩
  rcases checkArgsMatchV2_inv_1 hArgsMatch with ⟨n, hn, ptr, len, hW, rfl⟩
  have hRef := refValid_slice_of_list_u8_1 hRefsList
  have hRun := b3_runs_to_ret ctx.entryProg rfl rfl rfl cm n hn ptr len hW hRef
  rcases hRun with ⟨sv, lRet, hRetSlot, hPost, hSteps⟩
  have hRefsRet := usize_refs_ok cm (entryMemoryWithCaller cm) sv
  have hDone : RunsV2 ctx.entryProg (fun out => out = .returned ⟨.scalar sv, cm⟩)
      (stateV2 (frameV2 3 0 0 (initLocalsLoop Captured.body_3
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n⟩, .slicePtr ptr len] 0 Captured.body_3.locals))
        cm (entryMemoryWithCaller cm)) :=
    runsToV2_runsV2 hSteps (runsV2_done (evalStepV2_return_entry_ok hCM rfl rfl rfl rfl rfl rfl rfl hRetSlot
      hRefsRet.1 hRefsRet.2.1 hRefsRet.2.2) rfl)
  dsimp only
  refine total_clauses_of_runsV2 hInit hDone ?_
  refine ⟨rfl, ?_⟩
  dsimp only [Spec.argUintNat?, Spec.argSlice?]
  rw [bv128_toNat_lt (u8_lt_2_128 hn)]
  exact silentSkip_of_first hPost

private theorem body4_total : Spec.specSkipTo2 Captured.program 4 := by
  intro q hValid
  let ctx : BodyCtx := ⟨Captured.program, 4, Captured.body_4⟩
  have hInit := ctx.initStateV2_ok_frameV2 rfl rfl hValid
  rcases hValid with ⟨hCM, hArgsMatch, hRefsList, _, _⟩
  rcases q with ⟨args, cm⟩
  rcases checkArgsMatchV2_inv_2 hArgsMatch with ⟨n1, n2, hn1, hn2, ptr, len, hW, rfl⟩
  have hRef := refValid_slice_of_list_u8_2 hRefsList
  have hRun := b4_runs_to_ret ctx.entryProg rfl rfl rfl cm n1 n2 hn1 hn2 ptr len hW hRef
  rcases hRun with ⟨sv, lRet, hRetSlot, hPost, hSteps⟩
  have hRefsRet := usize_refs_ok cm (entryMemoryWithCaller cm) sv
  have hDone : RunsV2 ctx.entryProg (fun out => out = .returned ⟨.scalar sv, cm⟩)
      (stateV2 (frameV2 4 0 0 (initLocalsLoop Captured.body_4
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
         .slicePtr ptr len] 0 Captured.body_4.locals))
        cm (entryMemoryWithCaller cm)) :=
    runsToV2_runsV2 hSteps (runsV2_done (evalStepV2_return_entry_ok hCM rfl rfl rfl rfl rfl rfl rfl hRetSlot
      hRefsRet.1 hRefsRet.2.1 hRefsRet.2.2) rfl)
  dsimp only
  refine total_clauses_of_runsV2 hInit hDone ?_
  refine ⟨rfl, ?_⟩
  dsimp only [Spec.argUintNat?, Spec.argSlice?]
  rw [bv128_toNat_lt (u8_lt_2_128 hn1), bv128_toNat_lt (u8_lt_2_128 hn2)]
  exact silentSkip_of_first hPost

private theorem body5_total : Spec.specSkipTo3 Captured.program 5 := by
  intro q hValid
  let ctx : BodyCtx := ⟨Captured.program, 5, Captured.body_5⟩
  have hInit := ctx.initStateV2_ok_frameV2 rfl rfl hValid
  rcases hValid with ⟨hCM, hArgsMatch, hRefsList, _, _⟩
  rcases q with ⟨args, cm⟩
  rcases checkArgsMatchV2_inv_3 hArgsMatch with ⟨n1, n2, n3, hn1, hn2, hn3, ptr, len, hW, rfl⟩
  have hRef := refValid_slice_of_list_u8_3 hRefsList
  have hRun := b5_runs_to_ret ctx.entryProg rfl rfl rfl cm n1 n2 n3 hn1 hn2 hn3 ptr len hW hRef
  rcases hRun with ⟨sv, lRet, hRetSlot, hPost, hSteps⟩
  have hRefsRet := usize_refs_ok cm (entryMemoryWithCaller cm) sv
  have hDone : RunsV2 ctx.entryProg (fun out => out = .returned ⟨.scalar sv, cm⟩)
      (stateV2 (frameV2 5 0 0 (initLocalsLoop Captured.body_5
        [.scalar ⟨.i8, false, BitVec.ofNat 128 n1⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n2⟩,
         .scalar ⟨.i8, false, BitVec.ofNat 128 n3⟩,
         .slicePtr ptr len] 0 Captured.body_5.locals))
        cm (entryMemoryWithCaller cm)) :=
    runsToV2_runsV2 hSteps (runsV2_done (evalStepV2_return_entry_ok hCM rfl rfl rfl rfl rfl rfl rfl hRetSlot
      hRefsRet.1 hRefsRet.2.1 hRefsRet.2.2) rfl)
  dsimp only
  refine total_clauses_of_runsV2 hInit hDone ?_
  refine ⟨rfl, ?_⟩
  dsimp only [Spec.argUintNat?, Spec.argSlice?]
  rw [bv128_toNat_lt (u8_lt_2_128 hn1), bv128_toNat_lt (u8_lt_2_128 hn2),
    bv128_toNat_lt (u8_lt_2_128 hn3)]
  exact silentSkip_of_first hPost

private theorem verify_impl : Expected.claim := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
  · intro defId body hGet
    match defId with
    | 0 =>
      cases hGet
      exact ⟨rfl, rfl, fun q hV _ => (body0_total q hV).1⟩
    | 1 =>
      cases hGet
      exact ⟨rfl, rfl, fun q hV _ => (body1_total q hV).1⟩
    | 2 =>
      cases hGet
      exact ⟨rfl, rfl, fun q hV _ => (body2_total q hV).1⟩
    | 3 =>
      cases hGet
      exact ⟨rfl, rfl, fun q hV _ => (body3_total q hV).1⟩
    | 4 =>
      cases hGet
      exact ⟨rfl, rfl, fun q hV _ => (body4_total q hV).1⟩
    | 5 =>
      cases hGet
      exact ⟨rfl, rfl, fun q hV _ => (body5_total q hV).1⟩
    | n + 6 => cases hGet
  · exact ⟨body0_total, body1_total, body2_total, body3_total, body4_total, body5_total⟩

end ByteSearchProof

namespace Proof

public theorem verify : Expected.claim := ByteSearchProof.verify_impl

end Proof
