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
import Init.Data.Int.Lemmas
import Spec
public import Expected
import Anneal.MirWp
import Anneal.MirSymExec.SymTree

namespace Proof

open Trusted.MirAst Trusted.MirSemantics Anneal.MirWp
open Anneal.MirTotal Anneal.MirSymExec Anneal.MirSymExecCall Anneal.MirSymExec.SymTree

/-! ## 1. Fast Static Admission & Reflective `SymPathTree` Engine -/

private noncomputable def fastMirTyEq (a b : MirTy) : Bool :=
  match mirTyEqExact 1 a b with
  | some r => r
  | none => MirTy.beq a b

private theorem fastMirTyEq_eq (a b : MirTy) : fastMirTyEq a b = MirTy.beq a b := by
  unfold fastMirTyEq
  cases h : mirTyEqExact 1 a b with
  | none => rfl
  | some r => exact mirTyEqExact_eq 1 a b r h

private theorem admit_body (b : Body)
    (h : bodyStaticAdmittedBy fastMirTyEq Captured.program b = true) :
    BodyStaticAdmitted Captured.program b = true := by
  rw [← bodyStaticAdmittedBy_eq fastMirTyEq fastMirTyEq_eq]
  exact h

private def enumOf : MirTy → EnumTy
  | .enum e => e
  | _ => {
      id := 0, discrWidth := .i8, discrSigned := false,
      tagRepr := .scalar .i8 false, discriminants := []
    }

private noncomputable def envNat (env : SymEnv) (id : Nat) (w : IntWidth) : Nat :=
  match env id with
  | .scalar sv => (truncateBits w sv.bits).toNat
  | _ => 0

private def envBool (env : SymEnv) (id : Nat) : Bool :=
  match env id with
  | .bool b => b
  | _ => false

private inductive Fact where
  | boolEq (id : Nat) (val : Bool)
  | natEq (id : Nat) (w : IntWidth) (c : Nat)
  | natNe (id : Nat) (w : IntWidth) (c : Nat)
  | natLtConst (id : Nat) (w : IntWidth) (c : Nat)
  | natGeConst (id : Nat) (w : IntWidth) (c : Nat)
  | natGtConst (id : Nat) (w : IntWidth) (c : Nat)
  | natLeConst (id : Nat) (w : IntWidth) (c : Nat)
  | natLtVar (id1 id2 : Nat) (w : IntWidth)
  | natGeVar (id1 id2 : Nat) (w : IntWidth)

private noncomputable def Fact.holds (env : SymEnv) : Fact → Prop
  | .boolEq id val => envBool env id = val
  | .natEq id w c => envNat env id w = c
  | .natNe id w c => envNat env id w ≠ c
  | .natLtConst id w c => envNat env id w < c
  | .natGeConst id w c => envNat env id w ≥ c
  | .natGtConst id w c => envNat env id w > c
  | .natLeConst id w c => envNat env id w ≤ c
  | .natLtVar id1 id2 w => envNat env id1 w < envNat env id2 w
  | .natGeVar id1 id2 w => envNat env id1 w ≥ envNat env id2 w

private def Fact.beq (a b : Fact) : Bool :=
  match a, b with
  | .boolEq i1 v1, .boolEq i2 v2 => Nat.beq i1 i2 && boolBeqComp v1 v2
  | .natEq i1 w1 c1, .natEq i2 w2 c2 => Nat.beq i1 i2 && intWidthBeqComp w1 w2 && Nat.beq c1 c2
  | .natNe i1 w1 c1, .natNe i2 w2 c2 => Nat.beq i1 i2 && intWidthBeqComp w1 w2 && Nat.beq c1 c2
  | .natLtConst i1 w1 c1, .natLtConst i2 w2 c2 =>
      Nat.beq i1 i2 && intWidthBeqComp w1 w2 && Nat.beq c1 c2
  | .natGeConst i1 w1 c1, .natGeConst i2 w2 c2 =>
      Nat.beq i1 i2 && intWidthBeqComp w1 w2 && Nat.beq c1 c2
  | .natGtConst i1 w1 c1, .natGtConst i2 w2 c2 =>
      Nat.beq i1 i2 && intWidthBeqComp w1 w2 && Nat.beq c1 c2
  | .natLeConst i1 w1 c1, .natLeConst i2 w2 c2 =>
      Nat.beq i1 i2 && intWidthBeqComp w1 w2 && Nat.beq c1 c2
  | .natLtVar a1 b1 w1, .natLtVar a2 b2 w2 =>
      Nat.beq a1 a2 && Nat.beq b1 b2 && intWidthBeqComp w1 w2
  | .natGeVar a1 b1 w1, .natGeVar a2 b2 w2 =>
      Nat.beq a1 a2 && Nat.beq b1 b2 && intWidthBeqComp w1 w2
  | _, _ => false

private theorem intWidth_eq_of_beq {w1 w2 : IntWidth}
    (h : intWidthBeqComp w1 w2 = true) : w1 = w2 := by
  cases w1 <;> cases w2 <;> first | rfl | cases h

private theorem bool_eq_of_beq {b1 b2 : Bool}
    (h : boolBeqComp b1 b2 = true) : b1 = b2 := by
  cases b1 <;> cases b2 <;> first | rfl | cases h

private theorem fact_eq_of_beq {a b : Fact} (h : Fact.beq a b = true) : a = b := by
  cases a <;> cases b <;> dsimp only [Fact.beq] at h <;> try cases h
  all_goals
    simp only [Bool.and_eq_true] at h
  · rcases h with ⟨h1, h2⟩
    rw [Nat.eq_of_beq_eq_true h1, bool_eq_of_beq h2]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, intWidth_eq_of_beq h2, Nat.eq_of_beq_eq_true h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, intWidth_eq_of_beq h2, Nat.eq_of_beq_eq_true h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, intWidth_eq_of_beq h2, Nat.eq_of_beq_eq_true h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, intWidth_eq_of_beq h2, Nat.eq_of_beq_eq_true h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, intWidth_eq_of_beq h2, Nat.eq_of_beq_eq_true h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, intWidth_eq_of_beq h2, Nat.eq_of_beq_eq_true h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, Nat.eq_of_beq_eq_true h2, intWidth_eq_of_beq h3]
  · rcases h with ⟨⟨h1, h2⟩, h3⟩
    rw [Nat.eq_of_beq_eq_true h1, Nat.eq_of_beq_eq_true h2, intWidth_eq_of_beq h3]

private noncomputable def hasFact (target : Fact) (fs : List Fact) : Bool :=
  @List.rec Fact (fun _ => Bool) false (fun f _ acc => Fact.beq f target || acc) fs

private theorem holds_of_hasFact {env : SymEnv} {target : Fact}
    {fs : List Fact} (hFs : ∀ f, f ∈ fs → f.holds env)
    (h : hasFact target fs = true) : target.holds env := by
  induction fs with
  | nil => cases h
  | cons f fs ih =>
    dsimp only [hasFact] at h
    cases hb : Fact.beq f target with
    | true =>
      have hEq := fact_eq_of_beq hb
      rw [← hEq]
      exact hFs f (.head _)
    | false =>
      rw [hb, Bool.false_or] at h
      exact ih (fun x hx => hFs x (.tail _ hx)) h

private theorem truncateBits_idem_toNat (w : IntWidth) (bv : BitVec 128) :
    (truncateBits w (truncateBits w bv)).toNat = (truncateBits w bv).toNat := by
  rw [toNat_truncateBits, toNat_truncateBits]
  exact Nat.mod_mod _ _

private theorem truncateBits_zero_toNat (w : IntWidth) :
    (truncateBits w (BitVec.ofNat 128 0)).toNat = 0 := by
  rw [toNat_truncateBits]
  exact Nat.zero_mod _

private theorem evalBinOp_cmp_unsigned (op : BinOp) (l r : ScalarVal)
    (hw : l.width = r.width) (hl : l.signed = false) (hr : r.signed = false)
    (hOp : (match op with | .eq | .ne | .lt | .le | .gt | .ge => true | _ => false) = true) :
    evalBinOpComp op (.scalar l) (.scalar r) =
      .ok (.bool (match op with
        | .eq => decide ((truncateBits l.width l.bits).toNat = (truncateBits r.width r.bits).toNat)
        | .ne => decide ((truncateBits l.width l.bits).toNat ≠ (truncateBits r.width r.bits).toNat)
        | .lt => decide ((truncateBits l.width l.bits).toNat < (truncateBits r.width r.bits).toNat)
        | .le => decide ((truncateBits l.width l.bits).toNat ≤ (truncateBits r.width r.bits).toNat)
        | .gt => decide ((truncateBits l.width l.bits).toNat > (truncateBits r.width r.bits).toNat)
        | .ge => decide ((truncateBits l.width l.bits).toNat ≥ (truncateBits r.width r.bits).toNat)
        | _ => false)) := by
  rw [evalBinOpComp_eq]
  cases l with | mk lw ls lb =>
  cases r with | mk rw_ rs rb =>
  dsimp only at hw hl hr
  subst hw; subst hl; subst hr
  have hWb : IntWidth.beq lw lw = true := IntWidth.beq_iff.mpr rfl
  cases op with
  | eq =>
    simp only [evalBinOp, BinOp.isShift, decodeScalar, hWb, beq_self_eq_true,
      Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    congr 2; apply Bool.eq_iff_iff.mpr; simp [Int.ofNat_inj]
  | ne =>
    simp only [evalBinOp, BinOp.isShift, decodeScalar, hWb, beq_self_eq_true,
      Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    congr 2; apply Bool.eq_iff_iff.mpr; simp [Int.ofNat_inj]
  | lt =>
    simp only [evalBinOp, BinOp.isShift, decodeScalar, hWb, beq_self_eq_true,
      Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    congr 2; apply Bool.eq_iff_iff.mpr; simp
  | le =>
    simp only [evalBinOp, BinOp.isShift, decodeScalar, hWb, beq_self_eq_true,
      Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    congr 2; apply Bool.eq_iff_iff.mpr; simp
  | gt =>
    simp only [evalBinOp, BinOp.isShift, decodeScalar, hWb, beq_self_eq_true,
      Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    congr 2; apply Bool.eq_iff_iff.mpr; simp
  | ge =>
    simp only [evalBinOp, BinOp.isShift, decodeScalar, hWb, beq_self_eq_true,
      Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    congr 2; apply Bool.eq_iff_iff.mpr; simp
  | _ => cases hOp

private noncomputable def extractFact (cond : SymBool) (expected : Bool) : Option Fact :=
  match cond with
  | .var id => some (.boolEq id expected)
  | .not (.var id) => some (.boolEq id (!expected))
  | .cmp op (.var id w false) (.lit ⟨w', false, c⟩) =>
      if intWidthBeqComp w w' then
        let n := (truncateBitsComp w c).toNat
        match op, expected with
        | .eq, true  | .ne, false => some (.natEq id w n)
        | .eq, false | .ne, true  => some (.natNe id w n)
        | .lt, true  | .ge, false => some (.natLtConst id w n)
        | .lt, false | .ge, true  => some (.natGeConst id w n)
        | .gt, true  | .le, false => some (.natGtConst id w n)
        | .gt, false | .le, true  => some (.natLeConst id w n)
        | _, _ => none
      else none
  | .cmp op (.var id1 w false) (.var id2 w' false) =>
      if intWidthBeqComp w w' then
        match op, expected with
        | .lt, true  | .ge, false => some (.natLtVar id1 id2 w)
        | .lt, false | .ge, true  => some (.natGeVar id1 id2 w)
        | _, _ => none
      else none
  | _ => none

private theorem symScalar_var_toNat (env : SymEnv) (id : Nat) (w : IntWidth) :
    (truncateBits w ((SymScalar.var id w false).eval env).bits).toNat = envNat env id w := by
  dsimp only [SymScalar.eval, envNat]
  cases env id with
  | scalar sv => dsimp only; rw [truncateBitsComp_eq, truncateBits_idem_toNat]
  | _ => dsimp only; exact truncateBits_zero_toNat w

private theorem symScalar_lit_toNat (env : SymEnv) (w : IntWidth) (c : BitVec 128) :
    (truncateBits w ((SymScalar.lit ⟨w, false, c⟩).eval env).bits).toNat =
      (truncateBits w c).toNat := by
  dsimp only [SymScalar.eval]
  rw [truncateBitsComp_eq, truncateBits_idem_toNat]

private theorem extractFact_sound {env : SymEnv} {cond : SymBool} {expected : Bool} {f : Fact}
    (hExt : extractFact cond expected = some f)
    (hEv : cond.eval env = expected) : f.holds env := by
  cases cond with
  | lit _ => cases hExt
  | var id =>
    cases hExt
    exact hEv
  | not a =>
    cases a with
    | var id =>
      cases hExt
      dsimp only [SymBool.eval] at hEv
      dsimp only [Fact.holds, envBool]
      cases hE : env id with
      | bool b => rw [hE] at hEv; cases b <;> cases expected <;> first | rfl | cases hEv
      | _ => rw [hE] at hEv; cases expected <;> first | rfl | cases hEv
    | _ => cases hExt
  | bin _ _ _ => cases hExt
  | cmp op l r =>
    cases l with
    | var id w s =>
      cases s with
      | true => cases hExt
      | false =>
        cases r with
        | lit sv =>
          cases sv with | mk w' s' c =>
          cases s' with
          | true => cases hExt
          | false =>
            dsimp only [extractFact] at hExt
            cases hW : intWidthBeqComp w w' with
            | false => rw [hW] at hExt; cases hExt
            | true =>
              rw [hW] at hExt
              have hwEq := intWidth_eq_of_beq hW; subst hwEq
              dsimp only [SymBool.eval] at hEv
              have hLw : ((SymScalar.var id w false).eval env).width = w := by
                dsimp only [SymScalar.eval]; cases env id <;> rfl
              have hLs : ((SymScalar.var id w false).eval env).signed = false := by
                dsimp only [SymScalar.eval]; cases env id <;> rfl
              have hRw : ((SymScalar.lit ⟨w, false, c⟩).eval env).width = w := rfl
              have hRs : ((SymScalar.lit ⟨w, false, c⟩).eval env).signed = false := rfl
              have hLn := symScalar_var_toNat env id w
              have hRn := symScalar_lit_toNat env w c
              cases op <;> cases expected <;> dsimp only at hExt <;> try cases hExt
              all_goals
                rw [evalBinOp_cmp_unsigned _ _ _ (hLw.trans hRw.symm) hLs hRs rfl] at hEv
                dsimp only at hEv
                rw [hLw, hRw, hLn, hRn] at hEv
                simp only [decide_eq_true_eq, decide_eq_false_iff_not] at hEv
                dsimp only [Fact.holds]
                rw [truncateBitsComp_eq]
                omega
        | var id2 w' s' =>
          cases s' with
          | true => cases hExt
          | false =>
            dsimp only [extractFact] at hExt
            cases hW : intWidthBeqComp w w' with
            | false => rw [hW] at hExt; cases hExt
            | true =>
              rw [hW] at hExt
              have hwEq := intWidth_eq_of_beq hW; subst hwEq
              dsimp only [SymBool.eval] at hEv
              have hLw : ((SymScalar.var id w false).eval env).width = w := by
                dsimp only [SymScalar.eval]; cases env id <;> rfl
              have hLs : ((SymScalar.var id w false).eval env).signed = false := by
                dsimp only [SymScalar.eval]; cases env id <;> rfl
              have hRw : ((SymScalar.var id2 w false).eval env).width = w := by
                dsimp only [SymScalar.eval]; cases env id2 <;> rfl
              have hRs : ((SymScalar.var id2 w false).eval env).signed = false := by
                dsimp only [SymScalar.eval]; cases env id2 <;> rfl
              have hLn := symScalar_var_toNat env id w
              have hRn := symScalar_var_toNat env id2 w
              cases op <;> cases expected <;> dsimp only at hExt <;> try cases hExt
              all_goals
                rw [evalBinOp_cmp_unsigned _ _ _ (hLw.trans hRw.symm) hLs hRs rfl] at hEv
                dsimp only at hEv
                rw [hLw, hRw, hLn, hRn] at hEv
                simp only [decide_eq_true_eq, decide_eq_false_iff_not] at hEv
                dsimp only [Fact.holds]
                omega
        | _ => cases hExt
    | _ => cases hExt

private noncomputable def checkTree (leafOk : List Fact → SymVal → Bool)
    (fs : List Fact) (t : SymPathTree) : Bool :=
  @SymPathTree.rec (fun _ => List Fact → Bool)
    (fun val conds fs' =>
      match conds with
      | [] => leafOk fs' val
      | _ :: _ => false)
    (fun cond _ _ ihF ihT fs' =>
      let fsF := match extractFact cond false with | some f => f :: fs' | none => fs'
      let fsT := match extractFact cond true  with | some f => f :: fs' | none => fs'
      ihF fsF && ihT fsT)
    (fun discr caseBits _ _ ihM ihMiss fs' =>
      let fsM := match discr with
        | .var id w false => Fact.natEq id w caseBits.toNat :: fs'
        | _ => fs'
      let fsMiss := match discr with
        | .var id w false => Fact.natNe id w caseBits.toNat :: fs'
        | _ => fs'
      ihM fsM && ihMiss fsMiss)
    (fun _ _ _ _ _ => false)
    (fun _ _ _ _ _ _ => false)
    t fs

private theorem checkTree_sound {p : Program} {env : SymEnv} {post : Val → Prop}
    {leafOk : List Fact → SymVal → Bool}
    (hLeaf : ∀ fs val, (∀ f, f ∈ fs → f.holds env) →
      leafOk fs val = true → post (val.eval env))
    {fs : List Fact} {t : SymPathTree}
    (hFs : ∀ f, f ∈ fs → f.holds env)
    (hChk : checkTree leafOk fs t = true) :
    SymTreeHolds p env post t := by
  induction t generalizing fs with
  | ret val conds =>
    cases conds with
    | cons _ _ => cases hChk
    | nil =>
      exact ⟨rfl, hLeaf fs val hFs hChk⟩
  | splitBool cond onF onT ihF ihT =>
    dsimp only [checkTree] at hChk
    simp only [Bool.and_eq_true] at hChk
    rcases hChk with ⟨hF, hT⟩
    refine ⟨fun hEvF => ?_, fun hEvT => ?_⟩
    · apply ihF _ hF
      intro f hf
      cases hExt : extractFact cond false with
      | none => rw [hExt] at hf; exact hFs f hf
      | some f0 =>
        rw [hExt] at hf
        cases hf with
        | head _ => exact extractFact_sound hExt hEvF
        | tail _ hTail => exact hFs f hTail
    · apply ihT _ hT
      intro f hf
      cases hExt : extractFact cond true with
      | none => rw [hExt] at hf; exact hFs f hf
      | some f0 =>
        rw [hExt] at hf
        cases hf with
        | head _ => exact extractFact_sound hExt hEvT
        | tail _ hTail => exact hFs f hTail
  | splitScalar discr caseBits onM onMiss ihM ihMiss =>
    dsimp only [checkTree] at hChk
    simp only [Bool.and_eq_true] at hChk
    rcases hChk with ⟨hM, hMiss⟩
    refine ⟨fun hHitT => ?_, fun hHitF => ?_⟩
    · apply ihM _ hM
      intro f hf
      cases discr with
      | var id w s =>
        cases s with
        | true => exact hFs f hf
        | false =>
          cases hf with
          | head _ =>
            dsimp only [Fact.holds]
            have hW : ((SymScalar.var id w false).eval env).width = w := by
              dsimp only [SymScalar.eval]; cases env id <;> rfl
            rw [hW] at hHitT
            have hEq : truncateBits w ((SymScalar.var id w false).eval env).bits = caseBits :=
              beq_iff_eq.mp hHitT
            have hN := symScalar_var_toNat env id w
            rw [← hN, hEq]
          | tail _ hTail => exact hFs f hTail
      | _ => exact hFs f hf
    · apply ihMiss _ hMiss
      intro f hf
      cases discr with
      | var id w s =>
        cases s with
        | true => exact hFs f hf
        | false =>
          cases hf with
          | head _ =>
            dsimp only [Fact.holds]
            intro hContra
            have hW : ((SymScalar.var id w false).eval env).width = w := by
              dsimp only [SymScalar.eval]; cases env id <;> rfl
            rw [hW] at hHitF
            have hN := symScalar_var_toNat env id w
            have hEqNat : (truncateBits w ((SymScalar.var id w false).eval env).bits).toNat =
                caseBits.toNat := hN.trans hContra
            have hEqBv : truncateBits w ((SymScalar.var id w false).eval env).bits = caseBits :=
              bitVec_eq_of_toNat_eq hEqNat
            rw [hEqBv, beq_self_eq_true] at hHitF
            cases hHitF
          | tail _ hTail => exact hFs f hTail
      | _ => exact hFs f hf
  | assertGuard _ _ _ _ => cases hChk
  | callCut _ _ _ _ _ => cases hChk

/-- Single-body symbolic tree check over `bodyProg body` (never touches the
other 15 bodies during kernel reduction!). -/
private noncomputable def checkBodyTree (fuel : Nat) (body : Body)
    (args : List SymVal) (leafOk : List Fact → SymVal → Bool) : Bool :=
  match symExecTree body fuel (symEntry body args) with
  | none => false
  | some t => checkTree leafOk [] t

private theorem symTree_verified_of_check {defId fuel : Nat} {body : Body}
    {args : List SymVal} {post : Val → Prop}
    {leafOk : List Fact → SymVal → Bool}
    (hBody : Trusted.MirSemantics.getElem? Captured.program.bodies defId = some body)
    (hAdm : BodyStaticAdmitted Captured.program body = true)
    (hNoCall : bodyHasAnyCall body = false)
    (hChk : checkBodyTree fuel body args leafOk = true)
    (env : SymEnv)
    (hArgs : ValidEntryArgs body (args.map (SymVal.eval env)))
    (hLeaf : ∀ fs val, (∀ f, f ∈ fs → f.holds env) →
      leafOk fs val = true → post (val.eval env)) :
    let ep := entryProgForBody Captured.program defId
    let q : Query := { args := args.map (SymVal.eval env) }
    WellFormed ep q ∧ ¬ Diverges ep q ∧
      SatisfiesPost ep q (fun o => ∃ v : Val, o = .returned ⟨v, ⟨[]⟩⟩ ∧ post v) ∧
      ∃ v : Val, Behavior ep q (.returned ⟨v, ⟨[]⟩⟩) ∧ post v := by
  unfold checkBodyTree symExecTree at hChk
  cases hT : symProgExecTree (bodyProg body) [] fuel
      { frames := [{ core := symEntry body args, hdr := ⟨0, none, none, none⟩ }], conds := [] } with
  | none => rw [hT] at hChk; cases hChk
  | some t =>
    rw [hT] at hChk
    have hHolds : SymTreeHolds (bodyProg body) env post t :=
      checkTree_sound hLeaf (fun _ h => by cases h) hChk
    obtain ⟨k, hExecBody⟩ := symProgExecTree_sound hT env hHolds
    have hStEq :
        ({ frames := [{ core := symEntry body args, hdr := ⟨0, none, none, none⟩ }], conds := [] }
          : SymProg).toState env =
        mkState 0 0 (initLocalsLoop body (args.map (SymVal.eval env)) 0 body.locals) := by
      have hCore := symEntry_toState body args env
      dsimp only [SymState.toState, mkState] at hCore
      have hLoc : (symEntry body args).slots.map (SymSlot.eval env) =
          initLocalsLoop body (args.map (SymVal.eval env)) 0 body.locals := by
        injection hCore with hF
        injection hF with hHd
        injection hHd
      change mkState 0 0 ((symEntry body args).slots.map (SymSlot.eval env)) = _
      rw [hLoc]
    rw [hStEq] at hExecBody
    have hF0 : IsSingleFrame0 (mkState 0 0 (initLocalsLoop body (args.map (SymVal.eval env)) 0 body.locals)) :=
      ⟨_, rfl, rfl⟩
    have hExecEntry := execOutcomeState_entryProg_of_noFault hBody hF0 hExecBody hNoCall
    have hInit := initState_entryProgForBody hBody hAdm hArgs
    have hExecProg :
        execProg (entryProgForBody Captured.program defId) k
          { args := args.map (SymVal.eval env) }
          (fun o => ∃ v : Val, o = .returned ⟨v, ⟨[]⟩⟩ ∧ post v) := by
      unfold execProg
      rw [hInit]
      exact hExecEntry
    obtain ⟨hSat, hNDiv, out, hBeh, v, hOutEq, hPostV⟩ :=
      wellFormed_and_spec_of_wp_base (entryProgForBody Captured.program defId)
        { args := args.map (SymVal.eval env) } k _ (wpProg_of_execProg hExecProg)
    subst hOutEq
    exact ⟨hSat.1, hNDiv, hSat, v, hBeh, hPostV⟩

/-! ## 2. `SymVal` & Argument Unpacking Helpers -/

private def symValBool? : SymVal → Option Bool
  | .conc (.bool b) => some b
  | .bool (.lit b) => some b
  | .bool (.not (.lit b)) => some (!b)
  | _ => none

private theorem symValBool?_sound {env : SymEnv} {val : SymVal} {b : Bool}
    (h : symValBool? val = some b) : val.eval env = .bool b := by
  cases val with
  | conc c =>
    cases c with
    | bool b' => cases h; rfl
    | _ => cases h
  | bool sb =>
    cases sb with
    | lit b' => cases h; rfl
    | not a =>
      cases a with
      | lit b' => cases h; rfl
      | _ => cases h
    | _ => cases h
  | _ => cases h

private def symValBoolVar? : SymVal → Option Nat
  | .bool (.var id) => some id
  | _ => none

private theorem symValBoolVar?_sound {env : SymEnv} {val : SymVal} {id : Nat}
    (h : symValBoolVar? val = some id) :
    val.eval env = .bool (envBool env id) := by
  cases val with
  | bool sb =>
    cases sb with
    | var i => cases h; rfl
    | _ => cases h
  | _ => cases h

private def symValEnum? : SymVal → Option Nat
  | .conc (.enumVal _ idx) => some idx
  | _ => none

private theorem symValEnum?_sound {env : SymEnv} {val : SymVal} {idx : Nat}
    (h : symValEnum? val = some idx) :
    ∃ ety, val.eval env = .enumVal ety idx := by
  cases val with
  | conc c => cases c with | enumVal ety i => cases h; exact ⟨ety, rfl⟩ | _ => cases h
  | _ => cases h

private noncomputable def symValUintConst? (w : IntWidth) : SymVal → Option Nat
  | .conc (.scalar ⟨w', false, bv⟩) =>
      if intWidthBeqComp w w' then some bv.toNat else none
  | .scalar (.lit ⟨w', false, bv⟩) =>
      if intWidthBeqComp w w' then some (truncateBitsComp w bv).toNat else none
  | _ => none

private theorem symValUintConst?_sound {env : SymEnv} {w : IntWidth} {val : SymVal} {n : Nat}
    (h : symValUintConst? w val = some n) :
    Spec.retUintNat? w (.returned ⟨val.eval env, ⟨[]⟩⟩) = some n := by
  cases val with
  | conc c =>
    cases c with
    | scalar sv =>
      cases sv with | mk w' s bv =>
      cases s with
      | true => cases h
      | false =>
        dsimp only [symValUintConst?] at h
        cases hW : intWidthBeqComp w w' with
        | false => rw [hW] at h; cases h
        | true =>
          rw [hW] at h; cases h
          have hwEq := intWidth_eq_of_beq hW; subst hwEq
          have hWb : IntWidth.beq w w = true := IntWidth.beq_iff.mpr rfl
          simp only [SymVal.eval, Spec.retUintNat?, hWb, ↓reduceIte]
    | _ => cases h
  | scalar sc =>
    cases sc with
    | lit sv =>
      cases sv with | mk w' s bv =>
      cases s with
      | true => cases h
      | false =>
        dsimp only [symValUintConst?] at h
        cases hW : intWidthBeqComp w w' with
        | false => rw [hW] at h; cases h
        | true =>
          rw [hW] at h; cases h
          have hwEq := intWidth_eq_of_beq hW; subst hwEq
          have hWb : IntWidth.beq w w = true := IntWidth.beq_iff.mpr rfl
          simp only [SymVal.eval, SymScalar.eval, Spec.retUintNat?, hWb, ↓reduceIte]
    | _ => cases h
  | _ => cases h

private noncomputable def symValAdd1U32? (id : Nat) : SymVal → Bool
  | .scalar (.binOp .add (.var id' .i32 false) (.lit ⟨.i32, false, c⟩)) =>
      Nat.beq id id' && Nat.beq (truncateBitsComp .i32 c).toNat 1
  | _ => false

private noncomputable def symValSub1U32? (id : Nat) : SymVal → Bool
  | .scalar (.binOp .sub (.var id' .i32 false) (.lit ⟨.i32, false, c⟩)) =>
      Nat.beq id id' && Nat.beq (truncateBitsComp .i32 c).toNat 1
  | _ => false

private theorem natMod_eq_of_lt {a b : Nat} (h : a < b) : Nat.mod a b = a :=
  Nat.mod_eq_of_lt h

private theorem symValAdd1U32?_sound {env : SymEnv} {id : Nat} {val : SymVal} {bv : BitVec 128}
    (h : symValAdd1U32? id val = true)
    (hEnv : env id = .scalar ⟨.i32, false, bv⟩)
    (hTrunc : truncateBits .i32 bv = bv)
    (hLt : bv.toNat < 4294967295) :
    Spec.retUintNat? .i32 (.returned ⟨val.eval env, ⟨[]⟩⟩) = some (bv.toNat + 1) := by
  cases val with
  | scalar sc =>
    cases sc with
    | binOp op l r =>
      cases op <;> try cases h
      cases l with
      | var id' w s =>
        cases w <;> try cases h
        cases s <;> try cases h
        cases r with
        | lit sv =>
          cases sv with | mk w' s' c =>
          cases w' <;> try cases h
          cases s' <;> try cases h
          dsimp only [symValAdd1U32?] at h
          simp only [Bool.and_eq_true] at h
          have hId := Nat.eq_of_beq_eq_true h.1; subst hId
          have hC1 := Nat.eq_of_beq_eq_true h.2
          have hMod : intWidthModulus .i32 = 4294967296 := rfl
          have hB1Lt : bv.toNat < intWidthModulus .i32 := by omega
          have hC2Lt : (truncateBitsComp .i32 c).toNat < intWidthModulus .i32 := by omega
          dsimp only [SymVal.eval, SymScalar.eval]
          rw [hEnv]
          dsimp only
          rw [truncateBitsComp_eq, hTrunc, evalBinOpComp_eq]
          rw [evalBinOp_add_unsigned_eq .i32 hB1Lt hC2Lt]
          simp only [Spec.retUintNat?, IntWidth.beq, ↓reduceIte]
          rw [hC1, hMod, natMod_eq_of_lt (by omega)]
          have hPow : Nat.pow 2 128 = 340282366920938463463374607431768211456 := rfl
          have h128 : bv.toNat + 1 < Nat.pow 2 128 := by omega
          congr 1
          change Nat.mod (bv.toNat + 1) (Nat.pow 2 128) = bv.toNat + 1
          exact natMod_eq_of_lt h128
        | _ => cases h
      | _ => cases h
    | _ => cases h
  | _ => cases h

private theorem symValSub1U32?_sound {env : SymEnv} {id : Nat} {val : SymVal} {bv : BitVec 128}
    (h : symValSub1U32? id val = true)
    (hEnv : env id = .scalar ⟨.i32, false, bv⟩)
    (hTrunc : truncateBits .i32 bv = bv)
    (hLt : bv.toNat < intWidthModulus .i32)
    (hGt : bv.toNat > 0) :
    Spec.retUintNat? .i32 (.returned ⟨val.eval env, ⟨[]⟩⟩) = some (bv.toNat - 1) := by
  cases val with
  | scalar sc =>
    cases sc with
    | binOp op l r =>
      cases op <;> try cases h
      cases l with
      | var id' w s =>
        cases w <;> try cases h
        cases s <;> try cases h
        cases r with
        | lit sv =>
          cases sv with | mk w' s' c =>
          cases w' <;> try cases h
          cases s' <;> try cases h
          dsimp only [symValSub1U32?] at h
          simp only [Bool.and_eq_true] at h
          have hId := Nat.eq_of_beq_eq_true h.1; subst hId
          have hC1 := Nat.eq_of_beq_eq_true h.2
          have hMod : intWidthModulus .i32 = 4294967296 := rfl
          have hC2Lt : (truncateBitsComp .i32 c).toNat < intWidthModulus .i32 := by omega
          dsimp only [SymVal.eval, SymScalar.eval]
          rw [hEnv]
          dsimp only
          rw [truncateBitsComp_eq, hTrunc, evalBinOpComp_eq]
          rw [evalBinOp_sub_eq .i32 false,
              decodeScalar_unsigned_of_lt hLt,
              decodeScalar_unsigned_of_lt hC2Lt, hC1]
          simp only [Spec.retUintNat?, IntWidth.beq, ↓reduceIte]
          have hSub : Int.ofNat bv.toNat - Int.ofNat 1 = Int.ofNat (bv.toNat - 1) :=
            (Int.ofNat_sub (Nat.succ_le_of_lt hGt)).symm
          rw [hSub, truncateBits_bvOfInt_ofNat_toNat]
          rw [natMod_eq_of_lt (by omega)]
        | _ => cases h
      | _ => cases h
    | _ => cases h
  | _ => cases h

private theorem unpack_uint {v : Val} {w : IntWidth}
    (h : checkVal v (.int w false) = true) :
    ∃ bv : BitVec 128, v = .scalar ⟨w, false, bv⟩ ∧
      truncateBits w bv = bv ∧ bv.toNat < intWidthModulus w := by
  have ⟨bv, hEq, hWf⟩ := checkVal_int_iff.mp h
  refine ⟨bv, hEq, hWf, ?_⟩
  have hMod := toNat_truncateBits w bv
  rw [hWf] at hMod
  rw [hMod]
  exact Nat.mod_lt _ (intWidth_modulus_pos w)

private theorem unpack_bool {v : Val} (h : checkVal v .bool = true) :
    ∃ b : Bool, v = .bool b :=
  checkVal_bool_iff.mp h

private theorem unpack_enum {v : Val} {ety : EnumTy} (h : checkVal v (.enum ety) = true) :
    ∃ idx : Fin ety.discriminants.length, v = .enumVal ety idx.val :=
  (checkVal_enum_iff.mp h).2

private def env2 (v0 v1 : Val) : SymEnv
  | 0 => v0
  | _ => v1
private theorem env2_0 (v0 v1 : Val) : env2 v0 v1 0 = v0 := rfl
private theorem env2_1 (v0 v1 : Val) : env2 v0 v1 1 = v1 := rfl

private def env3 (v0 v1 v2 : Val) : SymEnv
  | 0 => v0
  | 1 => v1
  | _ => v2
private theorem env3_0 (v0 v1 v2 : Val) : env3 v0 v1 v2 0 = v0 := rfl
private theorem env3_1 (v0 v1 v2 : Val) : env3 v0 v1 v2 1 = v1 := rfl
private theorem env3_2 (v0 v1 v2 : Val) : env3 v0 v1 v2 2 = v2 := rfl

private def env4 (v0 v1 v2 v3 : Val) : SymEnv
  | 0 => v0
  | 1 => v1
  | 2 => v2
  | _ => v3
private theorem env4_0 (v0 v1 v2 v3 : Val) : env4 v0 v1 v2 v3 0 = v0 := rfl
private theorem env4_1 (v0 v1 v2 v3 : Val) : env4 v0 v1 v2 v3 1 = v1 := rfl
private theorem env4_2 (v0 v1 v2 v3 : Val) : env4 v0 v1 v2 v3 2 = v2 := rfl
private theorem env4_3 (v0 v1 v2 v3 : Val) : env4 v0 v1 v2 v3 3 = v3 := rfl

private def env5 (v0 v1 v2 v3 v4 : Val) : SymEnv
  | 0 => v0
  | 1 => v1
  | 2 => v2
  | 3 => v3
  | _ => v4
private theorem env5_0 (v0 v1 v2 v3 v4 : Val) : env5 v0 v1 v2 v3 v4 0 = v0 := rfl
private theorem env5_1 (v0 v1 v2 v3 v4 : Val) : env5 v0 v1 v2 v3 v4 1 = v1 := rfl
private theorem env5_2 (v0 v1 v2 v3 v4 : Val) : env5 v0 v1 v2 v3 v4 2 = v2 := rfl
private theorem env5_3 (v0 v1 v2 v3 v4 : Val) : env5 v0 v1 v2 v3 v4 3 = v3 := rfl
private theorem env5_4 (v0 v1 v2 v3 v4 : Val) : env5 v0 v1 v2 v3 v4 4 = v4 := rfl

private def env6 (v0 v1 v2 v3 v4 v5 : Val) : SymEnv
  | 0 => v0
  | 1 => v1
  | 2 => v2
  | 3 => v3
  | 4 => v4
  | _ => v5

private theorem truncateBitsComp_eq_self {w : IntWidth} {bv : BitVec 128}
    (h : truncateBits w bv = bv) :
    truncateBitsComp w bv = bv := by
  rw [truncateBitsComp_eq]; exact h

private theorem my_drop_1 {α : Type} (a : α) (l : List α) : List.drop 1 (a :: l) = l := rfl
private theorem my_take_1 {α : Type} (a : α) (l : List α) : List.take 1 (a :: l) = [a] := rfl
private theorem my_take_2 {α : Type} (a b : α) (l : List α) : List.take 2 (a :: b :: l) = [a, b] := rfl
private theorem my_take_3 {α : Type} (a b c : α) (l : List α) : List.take 3 (a :: b :: c :: l) = [a, b, c] := rfl
private theorem my_take_4 {α : Type} (a b c d : α) (l : List α) : List.take 4 (a :: b :: c :: d :: l) = [a, b, c, d] := rfl
private theorem my_take_5 {α : Type} (a b c d e : α) (l : List α) : List.take 5 (a :: b :: c :: d :: e :: l) = [a, b, c, d, e] := rfl
private theorem my_take_6 {α : Type} (a b c d e f : α) (l : List α) : List.take 6 (a :: b :: c :: d :: e :: f :: l) = [a, b, c, d, e, f] := rfl
private theorem my_take_7 {α : Type} (a b c d e f g : α) (l : List α) : List.take 7 (a :: b :: c :: d :: e :: f :: g :: l) = [a, b, c, d, e, f, g] := rfl
private theorem my_take_8 {α : Type} (a b c d e f g h : α) (l : List α) : List.take 8 (a :: b :: c :: d :: e :: f :: g :: h :: l) = [a, b, c, d, e, f, g, h] := rfl
private theorem my_append_cons {α : Type} (a : α) (l1 l2 : List α) : List.append (a :: l1) l2 = a :: List.append l1 l2 := rfl
private theorem my_append_nil {α : Type} (l : List α) : List.append [] l = l := rfl
private theorem my_map_nil {α β : Type} (f : α → β) : List.map f [] = [] := rfl
private theorem my_map_cons {α β : Type} (f : α → β) (a : α) (l : List α) : List.map f (a :: l) = f a :: List.map f l := rfl

/-! ## 3. Test Body 0 (`tag_closes_on`) via Reflective `rfl` Check -/

private noncomputable def leafOk0 (pos : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValBool? val with
  | some false =>
      Nat.beq pos 6 || Nat.beq pos 7 || hasFact (.natNe 0 .i8 62) fs
  | some true =>
      (!Nat.beq pos 6) && (!Nat.beq pos 7) && hasFact (.natEq 0 .i8 62) fs
  | none => false

private theorem body0_checks :
    natAllFrom 0 9 (fun pos =>
      checkBodyTree 25 Captured.body_0
        [.conc (.enumVal (enumOf Captured.ty_0) pos), .scalar (.var 0 .i8 false)]
        (leafOk0 pos)) = true := rfl

private theorem body0_admitted : BodyStaticAdmitted Captured.program Captured.body_0 = true :=
  admit_body Captured.body_0 rfl

private theorem body0_spec (args : List Val) :
    ValidEntryArgs Captured.body_0 args →
    let ep := entryProgForBody Captured.program 0
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [posVal, byteVal] =>
          match Spec.enumIdx? posVal, Spec.argUintNat? .i8 byteVal, Spec.retBool? out with
          | some pos, some b, some res =>
              ((pos = 6 ∨ pos = 7) → res = false) ∧
              (b ≠ 62 → res = false) ∧
              (pos ≠ 6 → pos ≠ 7 → b = 62 → res = true)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_0, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨pos, rfl⟩ := unpack_enum hv0
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv1
  let env : SymEnv := fun _ => .scalar ⟨.i8, false, bv⟩
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_0) pos.val), .scalar (.var 0 .i8 false)] : List SymVal).map
      (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_0) pos.val, .scalar ⟨.i8, false, bv⟩] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, env]
    rw [truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_0
      (([.conc (.enumVal (enumOf Captured.ty_0) pos.val), .scalar (.var 0 .i8 false)] : List SymVal).map
        (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk := natAllFrom_sound body0_checks (Nat.zero_le pos.val) pos.isLt
  have hEnv0 : envNat env 0 .i8 = bv.toNat := by
    dsimp only [envNat, env]; rw [hTrunc]
  have hRun := symTree_verified_of_check (defId := 0) (fuel := 25) (body := Captured.body_0)
    (post := fun v =>
      match Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) with
      | some res =>
          ((pos.val = 6 ∨ pos.val = 7) → res = false) ∧
          (bv.toNat ≠ 62 → res = false) ∧
          (pos.val ≠ 6 → pos.val ≠ 7 → bv.toNat = 62 → res = true)
      | none => False)
    rfl body0_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk0 at hOk
      cases hB : symValBool? val with
      | none => rw [hB] at hOk; cases hOk
      | some res =>
        rw [hB] at hOk
        rw [symValBool?_sound hB]
        dsimp only [Spec.retBool?]
        cases res with
        | false =>
          refine ⟨fun _ => rfl, fun _ => rfl, fun h6 h7 h62 => ?_⟩
          simp only [Bool.or_eq_true] at hOk
          rcases hOk with (hP6 | hP7) | hNe
          · exact absurd (Nat.eq_of_beq_eq_true hP6) h6
          · exact absurd (Nat.eq_of_beq_eq_true hP7) h7
          · have hF := holds_of_hasFact hFs hNe
            dsimp only [Fact.holds] at hF
            rw [hEnv0] at hF
            exact absurd h62 hF
        | true =>
          simp only [Bool.and_eq_true, Bool.not_eq_true'] at hOk
          rcases hOk with ⟨⟨h6, h7⟩, hEq⟩
          have hF := holds_of_hasFact hFs hEq
          dsimp only [Fact.holds] at hF
          rw [hEnv0] at hF
          refine ⟨fun h => ?_, fun h => absurd hF h, fun _ _ _ => rfl⟩
          rcases h with h | h
          · rw [h] at h6; cases h6
          · rw [h] at h7; cases h7)
  dsimp only [enumOf, Captured.ty_0] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

/-! ## 4. Bodies 1–4 (`step_tag_position`, `comment_closes_on`, `step_comment`, `next_template_depth`) -/

private noncomputable def leafOk1 (pos : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some next =>
      if Nat.beq pos 6 then
        (Nat.beq next 6 && hasFact (.natNe 0 .i8 34) fs) ||
        (Nat.beq next 1 && hasFact (.natEq 0 .i8 34) fs)
      else if Nat.beq pos 7 then
        (Nat.beq next 7 && hasFact (.natNe 0 .i8 39) fs) ||
        (Nat.beq next 1 && hasFact (.natEq 0 .i8 39) fs)
      else true

private theorem body1_checks_01 :
    natAllFrom 0 2 (fun pos =>
      checkBodyTree 70 Captured.body_1
        [.conc (.enumVal (enumOf Captured.ty_0) pos), .scalar (.var 0 .i8 false)]
        (leafOk1 pos)) = true := rfl

private theorem body1_checks_23 :
    natAllFrom 2 2 (fun pos =>
      checkBodyTree 70 Captured.body_1
        [.conc (.enumVal (enumOf Captured.ty_0) pos), .scalar (.var 0 .i8 false)]
        (leafOk1 pos)) = true := rfl

private theorem body1_checks_4 :
    checkBodyTree 70 Captured.body_1
      [.conc (.enumVal (enumOf Captured.ty_0) 4), .scalar (.var 0 .i8 false)]
      (leafOk1 4) = true := rfl

private theorem body1_checks_hi :
    natAllFrom 5 4 (fun pos =>
      checkBodyTree 70 Captured.body_1
        [.conc (.enumVal (enumOf Captured.ty_0) pos), .scalar (.var 0 .i8 false)]
        (leafOk1 pos)) = true := rfl

private theorem body1_admitted : BodyStaticAdmitted Captured.program Captured.body_1 = true :=
  admit_body Captured.body_1 rfl

private theorem body1_spec (args : List Val) :
    ValidEntryArgs Captured.body_1 args →
    let ep := entryProgForBody Captured.program 1
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [posVal, byteVal] =>
          match Spec.enumIdx? posVal, Spec.argUintNat? .i8 byteVal, Spec.retEnumIdx? out with
          | some pos, some b, some next =>
              (pos = 6 → b ≠ 34 → next = 6) ∧
              (pos = 6 → b = 34 → next = 1) ∧
              (pos = 7 → b ≠ 39 → next = 7) ∧
              (pos = 7 → b = 39 → next = 1)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_1, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨pos, rfl⟩ := unpack_enum hv0
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv1
  let env : SymEnv := fun _ => .scalar ⟨.i8, false, bv⟩
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_0) pos.val), .scalar (.var 0 .i8 false)] : List SymVal).map
      (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_0) pos.val, .scalar ⟨.i8, false, bv⟩] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, env]
    rw [truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_1
      (([.conc (.enumVal (enumOf Captured.ty_0) pos.val), .scalar (.var 0 .i8 false)] : List SymVal).map
        (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk : checkBodyTree 70 Captured.body_1
      [.conc (.enumVal (enumOf Captured.ty_0) pos.val), .scalar (.var 0 .i8 false)]
      (leafOk1 pos.val) = true := by
    have hLt9 := pos.isLt
    match Nat.decLt pos.val 2 with
    | isTrue h2 => exact natAllFrom_sound body1_checks_01 (Nat.zero_le pos.val) h2
    | isFalse hGe2 =>
      match Nat.decLt pos.val 4 with
      | isTrue h4 => exact natAllFrom_sound body1_checks_23 (by omega) h4
      | isFalse hGe4 =>
        match Nat.decEq pos.val 4 with
        | isTrue h5 => rw [h5]; exact body1_checks_4
        | isFalse hNe4 => exact natAllFrom_sound body1_checks_hi (by omega) (by omega)
  have hEnv0 : envNat env 0 .i8 = bv.toNat := by
    dsimp only [envNat, env]; rw [hTrunc]
  have hRun := symTree_verified_of_check (defId := 1) (fuel := 70) (body := Captured.body_1)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some next =>
          (pos.val = 6 → bv.toNat ≠ 34 → next = 6) ∧
          (pos.val = 6 → bv.toNat = 34 → next = 1) ∧
          (pos.val = 7 → bv.toNat ≠ 39 → next = 7) ∧
          (pos.val = 7 → bv.toNat = 39 → next = 1)
      | none => False)
    rfl body1_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk1 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some next =>
        rw [hE] at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        refine ⟨fun h6 hNe => ?_, fun h6 hEq => ?_, fun h7 hNe => ?_, fun h7 hEq => ?_⟩
        · rw [h6, show Nat.beq 6 6 = true from rfl] at hOk
          simp only [↓reduceIte, Bool.or_eq_true, Bool.and_eq_true] at hOk
          rcases hOk with ⟨hN, _⟩ | ⟨_, hF⟩
          · exact Nat.eq_of_beq_eq_true hN
          · have h34 := holds_of_hasFact hFs hF; dsimp only [Fact.holds] at h34; rw [hEnv0] at h34
            exact absurd h34 hNe
        · rw [h6, show Nat.beq 6 6 = true from rfl] at hOk
          simp only [↓reduceIte, Bool.or_eq_true, Bool.and_eq_true] at hOk
          rcases hOk with ⟨_, hF⟩ | ⟨hN, _⟩
          · have h34 := holds_of_hasFact hFs hF; dsimp only [Fact.holds] at h34; rw [hEnv0] at h34
            exact absurd hEq h34
          · exact Nat.eq_of_beq_eq_true hN
        · rw [h7, show Nat.beq 7 6 = false from rfl, show Nat.beq 7 7 = true from rfl] at hOk
          simp only [Bool.false_eq_true, ↓reduceIte, Bool.or_eq_true, Bool.and_eq_true] at hOk
          rcases hOk with ⟨hN, _⟩ | ⟨_, hF⟩
          · exact Nat.eq_of_beq_eq_true hN
          · have h39 := holds_of_hasFact hFs hF; dsimp only [Fact.holds] at h39; rw [hEnv0] at h39
            exact absurd h39 hNe
        · rw [h7, show Nat.beq 7 6 = false from rfl, show Nat.beq 7 7 = true from rfl] at hOk
          simp only [Bool.false_eq_true, ↓reduceIte, Bool.or_eq_true, Bool.and_eq_true] at hOk
          rcases hOk with ⟨_, hF⟩ | ⟨hN, _⟩
          · have h39 := holds_of_hasFact hFs hF; dsimp only [Fact.holds] at h39; rw [hEnv0] at h39
            exact absurd hEq h39
          · exact Nat.eq_of_beq_eq_true hN)
  dsimp only [enumOf, Captured.ty_0] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk2 (st : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValBool? val with
  | some false => Nat.beq st 2 || Nat.beq st 3 || hasFact (.natNe 0 .i8 62) fs
  | some true => (!Nat.beq st 2) && (!Nat.beq st 3) && hasFact (.natEq 0 .i8 62) fs
  | none => false

private theorem body2_checks :
    natAllFrom 0 6 (fun st =>
      checkBodyTree 25 Captured.body_2
        [.conc (.enumVal (enumOf Captured.ty_1) st), .scalar (.var 0 .i8 false)]
        (leafOk2 st)) = true := rfl

private theorem body2_admitted : BodyStaticAdmitted Captured.program Captured.body_2 = true :=
  admit_body Captured.body_2 rfl

private theorem body2_spec (args : List Val) :
    ValidEntryArgs Captured.body_2 args →
    let ep := entryProgForBody Captured.program 2
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [stVal, byteVal] =>
          match Spec.enumIdx? stVal, Spec.argUintNat? .i8 byteVal, Spec.retBool? out with
          | some st, some b, some res =>
              (b ≠ 62 → res = false) ∧
              ((st = 2 ∨ st = 3) → res = false) ∧
              ((st = 0 ∨ st = 1 ∨ st = 4 ∨ st = 5) → b = 62 → res = true)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_2, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨st, rfl⟩ := unpack_enum hv0
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv1
  let env : SymEnv := fun _ => .scalar ⟨.i8, false, bv⟩
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_1) st.val), .scalar (.var 0 .i8 false)] : List SymVal).map
      (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_1) st.val, .scalar ⟨.i8, false, bv⟩] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, env]
    rw [truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_2
      (([.conc (.enumVal (enumOf Captured.ty_1) st.val), .scalar (.var 0 .i8 false)] : List SymVal).map
        (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk := natAllFrom_sound body2_checks (Nat.zero_le st.val) st.isLt
  have hEnv0 : envNat env 0 .i8 = bv.toNat := by
    dsimp only [envNat, env]; rw [hTrunc]
  have hRun := symTree_verified_of_check (defId := 2) (fuel := 25) (body := Captured.body_2)
    (post := fun v =>
      match Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) with
      | some res =>
          (bv.toNat ≠ 62 → res = false) ∧
          ((st.val = 2 ∨ st.val = 3) → res = false) ∧
          ((st.val = 0 ∨ st.val = 1 ∨ st.val = 4 ∨ st.val = 5) → bv.toNat = 62 → res = true)
      | none => False)
    rfl body2_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk2 at hOk
      cases hB : symValBool? val with
      | none => rw [hB] at hOk; cases hOk
      | some res =>
        rw [hB] at hOk; rw [symValBool?_sound hB]; dsimp only [Spec.retBool?]
        cases res with
        | false =>
          refine ⟨fun _ => rfl, fun _ => rfl, fun hSt h62 => ?_⟩
          simp only [Bool.or_eq_true] at hOk
          rcases hOk with (h2 | h3) | hNe
          · have := Nat.eq_of_beq_eq_true h2; omega
          · have := Nat.eq_of_beq_eq_true h3; omega
          · have hF := holds_of_hasFact hFs hNe; dsimp only [Fact.holds] at hF; rw [hEnv0] at hF
            exact absurd h62 hF
        | true =>
          simp only [Bool.and_eq_true, Bool.not_eq_true'] at hOk
          rcases hOk with ⟨⟨h2, h3⟩, hEq⟩
          have hF := holds_of_hasFact hFs hEq; dsimp only [Fact.holds] at hF; rw [hEnv0] at hF
          refine ⟨fun h => absurd hF h, fun h => ?_, fun _ _ => rfl⟩
          rcases h with h | h
          · rw [h] at h2; cases h2
          · rw [h] at h3; cases h3)
  dsimp only [enumOf, Captured.ty_1] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk3 (st : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some next =>
      if Nat.beq next 2 then
        (!Nat.beq st 4) || hasFact (.natNe 0 .i8 33) fs
      else if Nat.beq next 5 then
        Nat.beq st 4 && hasFact (.natEq 0 .i8 33) fs
      else
        hasFact (.natEq 0 .i8 45) fs

private theorem body3_checks :
    natAllFrom 0 6 (fun st =>
      checkBodyTree 35 Captured.body_3
        [.conc (.enumVal (enumOf Captured.ty_1) st), .scalar (.var 0 .i8 false)]
        (leafOk3 st)) = true := rfl

private theorem body3_admitted : BodyStaticAdmitted Captured.program Captured.body_3 = true :=
  admit_body Captured.body_3 rfl

private theorem body3_spec (args : List Val) :
    ValidEntryArgs Captured.body_3 args →
    let ep := entryProgForBody Captured.program 3
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [stVal, byteVal] =>
          match Spec.enumIdx? stVal, Spec.argUintNat? .i8 byteVal, Spec.retEnumIdx? out with
          | some st, some b, some next =>
              (b ≠ 45 → b ≠ 33 → b ≠ 62 → next = 2) ∧
              ((st = 0 ∨ st = 1) → b = 33 → next = 2) ∧
              (st = 4 → b = 33 → next = 5)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_3, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨st, rfl⟩ := unpack_enum hv0
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv1
  let env : SymEnv := fun _ => .scalar ⟨.i8, false, bv⟩
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_1) st.val), .scalar (.var 0 .i8 false)] : List SymVal).map
      (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_1) st.val, .scalar ⟨.i8, false, bv⟩] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, env]
    rw [truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_3
      (([.conc (.enumVal (enumOf Captured.ty_1) st.val), .scalar (.var 0 .i8 false)] : List SymVal).map
        (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk := natAllFrom_sound body3_checks (Nat.zero_le st.val) st.isLt
  have hEnv0 : envNat env 0 .i8 = bv.toNat := by
    dsimp only [envNat, env]; rw [hTrunc]
  have hRun := symTree_verified_of_check (defId := 3) (fuel := 35) (body := Captured.body_3)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some next =>
          (bv.toNat ≠ 45 → bv.toNat ≠ 33 → bv.toNat ≠ 62 → next = 2) ∧
          ((st.val = 0 ∨ st.val = 1) → bv.toNat = 33 → next = 2) ∧
          (st.val = 4 → bv.toNat = 33 → next = 5)
      | none => False)
    rfl body3_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk3 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some next =>
        rw [hE] at hOk
        dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        cases hN2 : Nat.beq next 2 with
        | true =>
          have hEq2 := Nat.eq_of_beq_eq_true hN2; subst hEq2
          rw [hN2] at hOk; simp only [↓reduceIte, Bool.or_eq_true, Bool.not_eq_true'] at hOk
          refine ⟨fun _ _ _ => rfl, fun _ _ => rfl, fun hSt4 hB33 => ?_⟩
          rcases hOk with hNe4 | hNe33
          · rw [hSt4] at hNe4; cases hNe4
          · have hF := holds_of_hasFact hFs hNe33; dsimp only [Fact.holds] at hF; rw [hEnv0] at hF
            exact absurd hB33 hF
        | false =>
          rw [hN2] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
          cases hN5 : Nat.beq next 5 with
          | true =>
            have hEq5 := Nat.eq_of_beq_eq_true hN5; subst hEq5
            rw [hN5] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
            have hSt4 := Nat.eq_of_beq_eq_true hOk.1
            have hF := holds_of_hasFact hFs hOk.2; dsimp only [Fact.holds] at hF; rw [hEnv0] at hF
            refine ⟨fun _ h33 _ => absurd hF h33, fun h01 _ => by omega, fun _ _ => rfl⟩
          | false =>
            rw [hN5] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
            have hF := holds_of_hasFact hFs hOk; dsimp only [Fact.holds] at hF; rw [hEnv0] at hF
            refine ⟨fun h45 _ _ => absurd hF h45, fun _ h33 => by omega, fun _ h33 => by omega⟩)
  dsimp only [enumOf, Captured.ty_1] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk4 (fs : List Fact) (val : SymVal) : Bool :=
  (hasFact (.boolEq 1 true) fs && hasFact (.natLtConst 0 .i32 4294967295) fs &&
    symValAdd1U32? 0 val) ||
  (hasFact (.boolEq 1 true) fs && hasFact (.natGeConst 0 .i32 4294967295) fs &&
    match symValUintConst? .i32 val with | some n => Nat.beq n 4294967295 | none => false) ||
  (hasFact (.boolEq 1 false) fs && hasFact (.natGtConst 0 .i32 0) fs &&
    symValSub1U32? 0 val) ||
  (hasFact (.boolEq 1 false) fs && hasFact (.natLeConst 0 .i32 0) fs &&
    match symValUintConst? .i32 val with | some n => Nat.beq n 0 | none => false)

private theorem body4_checks :
    checkBodyTree 35 Captured.body_4
      [.scalar (.var 0 .i32 false), .bool (.var 1)] leafOk4 = true := rfl

private theorem body4_admitted : BodyStaticAdmitted Captured.program Captured.body_4 = true :=
  admit_body Captured.body_4 rfl

private theorem body4_spec (args : List Val) :
    ValidEntryArgs Captured.body_4 args →
    let ep := entryProgForBody Captured.program 4
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [depthVal, openVal] =>
          match Spec.argUintNat? .i32 depthVal, Spec.argBool? openVal, Spec.retUintNat? .i32 out with
          | some d, some isOpen, some res =>
              (isOpen = true → d < 4294967295 → res = d + 1) ∧
              (isOpen = true → d = 4294967295 → res = 4294967295) ∧
              (isOpen = true → res > 0) ∧
              (isOpen = false → d > 0 → res = d - 1) ∧
              (isOpen = false → d = 0 → res = 0)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_4, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨bv, rfl, hTrunc, hLtMod⟩ := unpack_uint hv0
  obtain ⟨isOpen, rfl⟩ := unpack_bool hv1
  let env : SymEnv := env2 (.scalar ⟨.i32, false, bv⟩) (.bool isOpen)
  have hArgEq : ([.scalar (.var 0 .i32 false), .bool (.var 1)] : List SymVal).map (SymVal.eval env) =
      [.scalar ⟨.i32, false, bv⟩, .bool isOpen] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env2_0, env2_1,
      truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_4
      (([.scalar (.var 0 .i32 false), .bool (.var 1)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hEnv0 : envNat env 0 .i32 = bv.toNat := by
    simp only [envNat, env, env2_0, hTrunc]
  have hEnv1 : envBool env 1 = isOpen := rfl
  have hMod : intWidthModulus .i32 = 4294967296 := rfl
  have hRun := symTree_verified_of_check (defId := 4) (fuel := 35) (body := Captured.body_4)
    (post := fun v =>
      match Spec.retUintNat? .i32 (.returned ⟨v, ⟨[]⟩⟩) with
      | some res =>
          (isOpen = true → bv.toNat < 4294967295 → res = bv.toNat + 1) ∧
          (isOpen = true → bv.toNat = 4294967295 → res = 4294967295) ∧
          (isOpen = true → res > 0) ∧
          (isOpen = false → bv.toNat > 0 → res = bv.toNat - 1) ∧
          (isOpen = false → bv.toNat = 0 → res = 0)
      | none => False)
    rfl body4_admitted rfl body4_checks env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk4 at hOk
      simp only [Bool.or_eq_true, Bool.and_eq_true] at hOk
      rcases hOk with ((⟨⟨hO, hLt⟩, hAdd⟩ | ⟨⟨hO, hGe⟩, hMax⟩) | ⟨⟨hO, hGt⟩, hSub⟩) | ⟨⟨hO, hLe⟩, hZ⟩
      · have hO' := holds_of_hasFact hFs hO; dsimp only [Fact.holds] at hO'; rw [hEnv1] at hO'
        have hLt' := holds_of_hasFact hFs hLt; dsimp only [Fact.holds] at hLt'; rw [hEnv0] at hLt'
        rw [symValAdd1U32?_sound hAdd rfl hTrunc hLt']
        dsimp only
        refine ⟨fun _ _ => rfl, fun _ h => by omega, fun _ => by omega, fun h _ => ?_, fun h _ => ?_⟩
        · rw [hO'] at h; cases h
        · rw [hO'] at h; cases h
      · have hO' := holds_of_hasFact hFs hO; dsimp only [Fact.holds] at hO'; rw [hEnv1] at hO'
        have hGe' := holds_of_hasFact hFs hGe; dsimp only [Fact.holds] at hGe'; rw [hEnv0] at hGe'
        cases hU : symValUintConst? .i32 val with
        | none => rw [hU] at hMax; cases hMax
        | some n =>
          rw [hU] at hMax
          have hN := Nat.eq_of_beq_eq_true hMax
          subst hN
          rw [symValUintConst?_sound hU]
          dsimp only
          refine ⟨fun _ h => by omega, fun _ _ => rfl, fun _ => by omega, fun h _ => ?_, fun h _ => ?_⟩
          · rw [hO'] at h; cases h
          · rw [hO'] at h; cases h
      · have hO' := holds_of_hasFact hFs hO; dsimp only [Fact.holds] at hO'; rw [hEnv1] at hO'
        have hGt' := holds_of_hasFact hFs hGt; dsimp only [Fact.holds] at hGt'; rw [hEnv0] at hGt'
        rw [symValSub1U32?_sound hSub rfl hTrunc hLtMod hGt']
        dsimp only
        refine ⟨fun h _ => ?_, fun h _ => ?_, fun h => ?_, fun _ _ => rfl, fun _ h => by omega⟩
        · rw [hO'] at h; cases h
        · rw [hO'] at h; cases h
        · rw [hO'] at h; cases h
      · have hO' := holds_of_hasFact hFs hO; dsimp only [Fact.holds] at hO'; rw [hEnv1] at hO'
        have hLe' := holds_of_hasFact hFs hLe; dsimp only [Fact.holds] at hLe'; rw [hEnv0] at hLe'
        cases hU : symValUintConst? .i32 val with
        | none => rw [hU] at hZ; cases hZ
        | some n =>
          rw [hU] at hZ
          have hN := Nat.eq_of_beq_eq_true hZ
          subst hN
          rw [symValUintConst?_sound hU]
          dsimp only
          refine ⟨fun h _ => ?_, fun h _ => ?_, fun h => ?_, fun _ h => by omega, fun _ _ => rfl⟩
          · rw [hO'] at h; cases h
          · rw [hO'] at h; cases h
          · rw [hO'] at h; cases h)
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retUintNat? .i32 (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retUintNat? .i32 (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

/-! ## 5. Bodies 5–7 (`decide_start_tag_name`, `decide_start_tag_end`, `decide_end_tag`) -/

private noncomputable def leafOk5 (phase ctx tag : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some act =>
      (!Nat.beq act 3) &&
      (if Nat.beq act 2 then
        Nat.beq ctx 1 &&
        hasFact (.natLeConst 0 .i32 0) fs &&
        hasFact (.boolEq 1 false) fs &&
        (if Nat.beq phase 1 then
          Nat.beq tag 0 || Nat.beq tag 2
        else if Nat.beq phase 0 then
          (!Nat.beq tag 0) && (!Nat.beq tag 1) && (!Nat.beq tag 3) &&
          (!Nat.beq tag 4) && (!Nat.beq tag 7) &&
          (Nat.beq tag 2 || hasFact (.boolEq 2 true) fs)
        else false)
      else true) &&
      (if Nat.beq act 4 then true
       else
        (!Nat.beq ctx 1) || (!Nat.beq phase 1) ||
        (!(Nat.beq tag 5 || Nat.beq tag 6)) ||
        hasFact (.natGtConst 0 .i32 0) fs || hasFact (.boolEq 1 true) fs)

private def args5 (phase ctx tag : Nat) : List SymVal :=
  [.conc (.enumVal (enumOf Captured.ty_3) phase),
   .conc (.enumVal (enumOf Captured.ty_4) ctx),
   .scalar (.var 0 .i32 false), .bool (.var 1), .bool (.var 2),
   .conc (.enumVal (enumOf Captured.ty_5) tag)]

private theorem body5_ctx0 (p t : Nat) : checkBodyTree 45 Captured.body_5 (args5 p 0 t) (leafOk5 p 0 t) = true := rfl
private theorem body5_ctx2 (p t : Nat) : checkBodyTree 45 Captured.body_5 (args5 p 2 t) (leafOk5 p 2 t) = true := rfl
private theorem body5_ctx3 (p t : Nat) : checkBodyTree 45 Captured.body_5 (args5 p 3 t) (leafOk5 p 3 t) = true := rfl
private theorem body5_ctx4 (p t : Nat) : checkBodyTree 45 Captured.body_5 (args5 p 4 t) (leafOk5 p 4 t) = true := rfl
private theorem body5_ctx5 (p t : Nat) : checkBodyTree 45 Captured.body_5 (args5 p 5 t) (leafOk5 p 5 t) = true := rfl
private theorem body5_p2 (t : Nat) : checkBodyTree 45 Captured.body_5 (args5 2 1 t) (leafOk5 2 1 t) = true := rfl
private theorem body5_p3 (t : Nat) : checkBodyTree 45 Captured.body_5 (args5 3 1 t) (leafOk5 3 1 t) = true := rfl
private theorem body5_p0 : natAllFrom 0 11 (fun t => checkBodyTree 45 Captured.body_5 (args5 0 1 t) (leafOk5 0 1 t)) = true := rfl
private theorem body5_p1 : natAllFrom 0 11 (fun t => checkBodyTree 45 Captured.body_5 (args5 1 1 t) (leafOk5 1 1 t)) = true := rfl

private theorem body5_admitted : BodyStaticAdmitted Captured.program Captured.body_5 = true :=
  admit_body Captured.body_5 rfl

private theorem body5_spec (args : List Val) :
    ValidEntryArgs Captured.body_5 args →
    let ep := entryProgForBody Captured.program 5
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [phaseVal, ctxVal, depthVal, ampVal, evVal, tagVal] =>
          match Spec.enumIdx? phaseVal, Spec.enumIdx? ctxVal, Spec.argUintNat? .i32 depthVal,
                Spec.argBool? ampVal, Spec.argBool? evVal, Spec.enumIdx? tagVal, Spec.retEnumIdx? out with
          | some phase, some ctx, some depth, some amp, some ev, some tag, some act =>
              (ctx ≠ 1 → ¬ Spec.isInjectingAction act) ∧
              (Spec.isForbiddenContext ctx → ¬ Spec.isInjectingAction act) ∧
              (depth > 0 → ¬ Spec.isInjectingAction act) ∧
              (amp = true → ¬ Spec.isInjectingAction act) ∧
              (Spec.isTerminalPhase phase → ¬ Spec.isInjectingAction act) ∧
              (phase = 1 → Spec.isInjectingAction act → (tag = 0 ∨ tag = 2)) ∧
              (ctx = 1 → depth = 0 → amp = false → phase = 1 → (tag = 5 ∨ tag = 6) → act = 4) ∧
              (phase = 0 → (tag = 0 ∨ tag = 1 ∨ tag = 3 ∨ tag = 4 ∨ tag = 7) → ¬ Spec.isInjectingAction act) ∧
              (phase = 0 → ev = false → tag ≠ 2 → ¬ Spec.isInjectingAction act) ∧
              (act ≠ 3)
          | _, _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_5, my_append_cons, my_append_nil, my_drop_1, my_take_6] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v5, r6, rfl, hv5, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr6 := checkArgsMatch_nil_iff.mp hM; subst hr6
  obtain ⟨phase, rfl⟩ := unpack_enum hv0
  obtain ⟨ctx, rfl⟩ := unpack_enum hv1
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv2
  obtain ⟨amp, rfl⟩ := unpack_bool hv3
  obtain ⟨ev, rfl⟩ := unpack_bool hv4
  obtain ⟨tag, rfl⟩ := unpack_enum hv5
  let env : SymEnv := env3 (.scalar ⟨.i32, false, bv⟩) (.bool amp) (.bool ev)
  have hArgEq : (args5 phase.val ctx.val tag.val).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_3) phase.val, .enumVal (enumOf Captured.ty_4) ctx.val,
       .scalar ⟨.i32, false, bv⟩, .bool amp, .bool ev, .enumVal (enumOf Captured.ty_5) tag.val] := by
    simp only [args5, my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env3_0, env3_1, env3_2,
      truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_5 ((args5 phase.val ctx.val tag.val).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk : checkBodyTree 45 Captured.body_5 (args5 phase.val ctx.val tag.val)
      (leafOk5 phase.val ctx.val tag.val) = true := by
    have hCLt : ctx.val < 6 := ctx.isLt
    have hPLt : phase.val < 4 := phase.isLt
    have hTLt : tag.val < 11 := tag.isLt
    rcases ctx with ⟨c, _⟩; rcases phase with ⟨p, _⟩; dsimp only at hCLt hPLt
    match c with
    | 0 => exact body5_ctx0 p tag.val
    | 2 => exact body5_ctx2 p tag.val
    | 3 => exact body5_ctx3 p tag.val
    | 4 => exact body5_ctx4 p tag.val
    | 5 => exact body5_ctx5 p tag.val
    | 1 =>
      match p with
      | 0 => exact natAllFrom_sound body5_p0 (Nat.zero_le tag.val) hTLt
      | 1 => exact natAllFrom_sound body5_p1 (Nat.zero_le tag.val) hTLt
      | 2 => exact body5_p2 tag.val
      | 3 => exact body5_p3 tag.val
      | _ + 4 => omega
    | _ + 6 => omega
  have hEnv0 : envNat env 0 .i32 = bv.toNat := by simp only [envNat, env, env3_0, hTrunc]
  have hEnv1 : envBool env 1 = amp := rfl
  have hEnv2 : envBool env 2 = ev := rfl
  have hRun := symTree_verified_of_check (defId := 5) (fuel := 45) (body := Captured.body_5)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          (ctx.val ≠ 1 → ¬ Spec.isInjectingAction act) ∧
          (Spec.isForbiddenContext ctx.val → ¬ Spec.isInjectingAction act) ∧
          (bv.toNat > 0 → ¬ Spec.isInjectingAction act) ∧
          (amp = true → ¬ Spec.isInjectingAction act) ∧
          (Spec.isTerminalPhase phase.val → ¬ Spec.isInjectingAction act) ∧
          (phase.val = 1 → Spec.isInjectingAction act → (tag.val = 0 ∨ tag.val = 2)) ∧
          (ctx.val = 1 → bv.toNat = 0 → amp = false → phase.val = 1 → (tag.val = 5 ∨ tag.val = 6) → act = 4) ∧
          (phase.val = 0 → (tag.val = 0 ∨ tag.val = 1 ∨ tag.val = 3 ∨ tag.val = 4 ∨ tag.val = 7) → ¬ Spec.isInjectingAction act) ∧
          (phase.val = 0 → ev = false → tag.val ≠ 2 → ¬ Spec.isInjectingAction act) ∧
          (act ≠ 3)
      | none => False)
    rfl body5_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk5 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk; dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at hOk
        rcases hOk with ⟨⟨hNe3, hAct2⟩, hAct4⟩
        have hNot3 : act ≠ 3 := fun h => by rw [h] at hNe3; cases hNe3
        have hInj : Spec.isInjectingAction act →
            ctx.val = 1 ∧ bv.toNat ≤ 0 ∧ amp = false ∧
            ((phase.val = 1 ∧ (tag.val = 0 ∨ tag.val = 2)) ∨
             (phase.val = 0 ∧ tag.val ≠ 0 ∧ tag.val ≠ 1 ∧ tag.val ≠ 3 ∧ tag.val ≠ 4 ∧ tag.val ≠ 7 ∧
              (tag.val = 2 ∨ ev = true))) := by
          intro hI
          rcases hI with rfl | rfl
          · rw [show Nat.beq 2 2 = true from rfl] at hAct2
            simp only [↓reduceIte, Bool.and_eq_true] at hAct2
            rcases hAct2 with ⟨⟨⟨hC1, hD0⟩, hA0⟩, hPh⟩
            have hC1' := Nat.eq_of_beq_eq_true hC1
            have hD0' := holds_of_hasFact hFs hD0; dsimp only [Fact.holds] at hD0'; rw [hEnv0] at hD0'
            have hA0' := holds_of_hasFact hFs hA0; dsimp only [Fact.holds] at hA0'; rw [hEnv1] at hA0'
            refine ⟨hC1', hD0', hA0', ?_⟩
            cases hP1 : Nat.beq phase.val 1 with
            | true =>
              rw [hP1] at hPh; simp only [↓reduceIte, Bool.or_eq_true] at hPh
              left; refine ⟨Nat.eq_of_beq_eq_true hP1, ?_⟩
              rcases hPh with h0 | h2
              · left; exact Nat.eq_of_beq_eq_true h0
              · right; exact Nat.eq_of_beq_eq_true h2
            | false =>
              rw [hP1] at hPh; simp only [Bool.false_eq_true, ↓reduceIte] at hPh
              cases hP0 : Nat.beq phase.val 0 with
              | false => rw [hP0] at hPh; cases hPh
              | true =>
                rw [hP0] at hPh
                simp only [↓reduceIte, Bool.and_eq_true, Bool.not_eq_true', Bool.or_eq_true] at hPh
                rcases hPh with ⟨⟨⟨⟨⟨ht0, ht1⟩, ht3⟩, ht4⟩, ht7⟩, ht2ev⟩
                right
                refine ⟨Nat.eq_of_beq_eq_true hP0,
                  fun h => (by rw [h] at ht0; cases ht0),
                  fun h => (by rw [h] at ht1; cases ht1),
                  fun h => (by rw [h] at ht3; cases ht3),
                  fun h => (by rw [h] at ht4; cases ht4),
                  fun h => (by rw [h] at ht7; cases ht7), ?_⟩
                rcases ht2ev with h2 | hEvT
                · left; exact Nat.eq_of_beq_eq_true h2
                · right; have hf := holds_of_hasFact hFs hEvT; dsimp only [Fact.holds] at hf; rw [hEnv2] at hf; exact hf
          · exact absurd rfl hNot3
        refine ⟨fun h hI => h (hInj hI).1,
          fun h hI => (by have := (hInj hI).1; rcases h with h | h | h | h <;> omega),
          fun h hI => (by have := (hInj hI).2.1; omega),
          fun h hI => (by have := (hInj hI).2.2.1; rw [h] at this; cases this),
          fun h hI => (by rcases (hInj hI).2.2.2 with ⟨hp, _⟩ | ⟨hp, _⟩ <;> (rcases h with h | h <;> omega)),
          fun hp hI => (by rcases (hInj hI).2.2.2 with ⟨_, ht⟩ | ⟨hp0, _⟩; exact ht; omega),
          fun hC1 hD0 hA0 hP1 hT56 => ?_,
          fun hp ht hI => (by rcases (hInj hI).2.2.2 with ⟨hp1, _⟩ | ⟨_, h0, h1, h3, h4, h7, _⟩; omega; rcases ht with h | h | h | h | h <;> omega),
          fun hp hEvF hNe2 hI => (by rcases (hInj hI).2.2.2 with ⟨hp1, _⟩ | ⟨_, _, _, _, _, _, h2 | hEvT⟩; omega; exact hNe2 h2; rw [hEvF] at hEvT; cases hEvT),
          hNot3⟩
        cases hEq4 : Nat.beq act 4 with
        | true => exact Nat.eq_of_beq_eq_true hEq4
        | false =>
          rw [hEq4] at hAct4
          simp only [Bool.false_eq_true, ↓reduceIte, Bool.or_eq_true, Bool.not_eq_true'] at hAct4
          rcases hAct4 with (((hNC | hNP) | hNT) | hDGt) | hAmpT
          · rw [hC1] at hNC; cases hNC
          · rw [hP1] at hNP; cases hNP
          · rcases hT56 with h5 | h6
            · rw [h5] at hNT; cases hNT
            · rw [h6] at hNT; cases hNT
          · have hf := holds_of_hasFact hFs hDGt; dsimp only [Fact.holds] at hf; rw [hEnv0] at hf; omega
          · have hf := holds_of_hasFact hFs hAmpT; dsimp only [Fact.holds] at hf; rw [hEnv1] at hf; rw [hA0] at hf; cases hf)
  dsimp only [enumOf, Captured.ty_3, Captured.ty_4, Captured.ty_5] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk6 (strat phase ctx tag : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some act =>
      (!Nat.beq act 2) &&
      (if Nat.beq act 3 then
        Nat.beq strat 1 && Nat.beq phase 0 && Nat.beq ctx 1 &&
        hasFact (.natLeConst 0 .i32 0) fs && hasFact (.boolEq 1 false) fs && Nat.beq tag 1
      else true) &&
      (if Nat.beq act 4 then true
       else
        ((!Nat.beq ctx 1) || (!Nat.beq phase 0) || (!Nat.beq tag 0) ||
         hasFact (.boolEq 1 true) fs || hasFact (.natGtConst 0 .i32 0) fs || hasFact (.boolEq 2 false) fs) &&
        ((!Nat.beq ctx 1) || (!(Nat.beq phase 0 || Nat.beq phase 1)) || (!Nat.beq tag 5) ||
         hasFact (.boolEq 1 true) fs || hasFact (.natLeConst 0 .i32 0) fs || hasFact (.boolEq 3 true) fs))

private def args6 (strat phase ctx tag : Nat) : List SymVal :=
  [.conc (.enumVal (enumOf Captured.ty_6) strat),
   .conc (.enumVal (enumOf Captured.ty_3) phase),
   .conc (.enumVal (enumOf Captured.ty_4) ctx),
   .scalar (.var 0 .i32 false), .bool (.var 1), .bool (.var 2), .bool (.var 3),
   .conc (.enumVal (enumOf Captured.ty_5) tag)]

private theorem body6_ctx0 (s p t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s p 0 t) (leafOk6 s p 0 t) = true := rfl
private theorem body6_ctx2 (s p t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s p 2 t) (leafOk6 s p 2 t) = true := rfl
private theorem body6_ctx3 (s p t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s p 3 t) (leafOk6 s p 3 t) = true := rfl
private theorem body6_ctx4 (s p t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s p 4 t) (leafOk6 s p 4 t) = true := rfl
private theorem body6_ctx5 (s p t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s p 5 t) (leafOk6 s p 5 t) = true := rfl
private theorem body6_p2 (s t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s 2 1 t) (leafOk6 s 2 1 t) = true := rfl
private theorem body6_p3 (s t : Nat) : checkBodyTree 50 Captured.body_6 (args6 s 3 1 t) (leafOk6 s 3 1 t) = true := rfl
private theorem body6_p1_s0_lo : natAllFrom 0 6 (fun t => checkBodyTree 50 Captured.body_6 (args6 0 1 1 t) (leafOk6 0 1 1 t)) = true := rfl
private theorem body6_p1_s0_hi : natAllFrom 6 5 (fun t => checkBodyTree 50 Captured.body_6 (args6 0 1 1 t) (leafOk6 0 1 1 t)) = true := rfl
private theorem body6_p1_s1_lo : natAllFrom 0 6 (fun t => checkBodyTree 50 Captured.body_6 (args6 1 1 1 t) (leafOk6 1 1 1 t)) = true := rfl
private theorem body6_p1_s1_hi : natAllFrom 6 5 (fun t => checkBodyTree 50 Captured.body_6 (args6 1 1 1 t) (leafOk6 1 1 1 t)) = true := rfl
private theorem body6_p0_s0_lo : natAllFrom 0 6 (fun t => checkBodyTree 50 Captured.body_6 (args6 0 0 1 t) (leafOk6 0 0 1 t)) = true := rfl
private theorem body6_p0_s0_hi : natAllFrom 6 5 (fun t => checkBodyTree 50 Captured.body_6 (args6 0 0 1 t) (leafOk6 0 0 1 t)) = true := rfl
private theorem body6_p0_s1_lo : natAllFrom 0 6 (fun t => checkBodyTree 50 Captured.body_6 (args6 1 0 1 t) (leafOk6 1 0 1 t)) = true := rfl
private theorem body6_p0_s1_hi : natAllFrom 6 5 (fun t => checkBodyTree 50 Captured.body_6 (args6 1 0 1 t) (leafOk6 1 0 1 t)) = true := rfl

private theorem body6_admitted : BodyStaticAdmitted Captured.program Captured.body_6 = true :=
  admit_body Captured.body_6 rfl

private theorem body6_spec (args : List Val) :
    ValidEntryArgs Captured.body_6 args →
    let ep := entryProgForBody Captured.program 6
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [stratVal, phaseVal, ctxVal, depthVal, ampVal, htmlAmpVal, scVal, tagVal] =>
          match Spec.enumIdx? stratVal, Spec.enumIdx? phaseVal, Spec.enumIdx? ctxVal,
                Spec.argUintNat? .i32 depthVal, Spec.argBool? ampVal, Spec.argBool? htmlAmpVal,
                Spec.argBool? scVal, Spec.enumIdx? tagVal, Spec.retEnumIdx? out with
          | some strat, some phase, some ctx, some depth, some amp, some htmlAmp, some sc, some tag, some act =>
              (act ≠ 2) ∧
              (ctx ≠ 1 → ¬ Spec.isInjectingAction act) ∧
              (Spec.isForbiddenContext ctx → ¬ Spec.isInjectingAction act) ∧
              (depth > 0 → ¬ Spec.isInjectingAction act) ∧
              (amp = true → ¬ Spec.isInjectingAction act) ∧
              (Spec.isTerminalPhase phase → ¬ Spec.isInjectingAction act) ∧
              (act = 3 → strat = 1 ∧ phase = 0 ∧ ctx = 1 ∧ depth = 0 ∧ amp = false ∧ tag = 1) ∧
              (ctx = 1 → amp = false → phase = 0 → depth = 0 → tag = 0 → htmlAmp = true → act = 4) ∧
              (ctx = 1 → amp = false → (phase = 0 ∨ phase = 1) → depth > 0 → tag = 5 → sc = false → act = 4)
          | _, _, _, _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_6, my_append_cons, my_append_nil, my_drop_1, my_take_8] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v5, r6, rfl, hv5, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v6, r7, rfl, hv6, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v7, r8, rfl, hv7, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr8 := checkArgsMatch_nil_iff.mp hM; subst hr8
  obtain ⟨strat, rfl⟩ := unpack_enum hv0
  obtain ⟨phase, rfl⟩ := unpack_enum hv1
  obtain ⟨ctx, rfl⟩ := unpack_enum hv2
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv3
  obtain ⟨amp, rfl⟩ := unpack_bool hv4
  obtain ⟨htmlAmp, rfl⟩ := unpack_bool hv5
  obtain ⟨sc, rfl⟩ := unpack_bool hv6
  obtain ⟨tag, rfl⟩ := unpack_enum hv7
  let env : SymEnv := env4 (.scalar ⟨.i32, false, bv⟩) (.bool amp) (.bool htmlAmp) (.bool sc)
  have hArgEq : (args6 strat.val phase.val ctx.val tag.val).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_6) strat.val, .enumVal (enumOf Captured.ty_3) phase.val,
       .enumVal (enumOf Captured.ty_4) ctx.val, .scalar ⟨.i32, false, bv⟩,
       .bool amp, .bool htmlAmp, .bool sc, .enumVal (enumOf Captured.ty_5) tag.val] := by
    simp only [args6, my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env4_0, env4_1, env4_2, env4_3,
      truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_6 ((args6 strat.val phase.val ctx.val tag.val).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk : checkBodyTree 50 Captured.body_6 (args6 strat.val phase.val ctx.val tag.val)
      (leafOk6 strat.val phase.val ctx.val tag.val) = true := by
    have hCLt : ctx.val < 6 := ctx.isLt
    have hPLt : phase.val < 4 := phase.isLt
    have hSLt : strat.val < 2 := strat.isLt
    have hTLt : tag.val < 11 := tag.isLt
    rcases ctx with ⟨c, _⟩; rcases phase with ⟨p, _⟩; rcases strat with ⟨s, _⟩
    dsimp only at hCLt hPLt hSLt
    match c with
    | 0 => exact body6_ctx0 s p tag.val
    | 2 => exact body6_ctx2 s p tag.val
    | 3 => exact body6_ctx3 s p tag.val
    | 4 => exact body6_ctx4 s p tag.val
    | 5 => exact body6_ctx5 s p tag.val
    | 1 =>
      match p with
      | 2 => exact body6_p2 s tag.val
      | 3 => exact body6_p3 s tag.val
      | 1 =>
        match s with
        | 0 =>
          match Nat.decLt tag.val 6 with
          | isTrue h6 => exact natAllFrom_sound body6_p1_s0_lo (Nat.zero_le tag.val) h6
          | isFalse hGe6 => exact natAllFrom_sound body6_p1_s0_hi (by omega) hTLt
        | 1 =>
          match Nat.decLt tag.val 6 with
          | isTrue h6 => exact natAllFrom_sound body6_p1_s1_lo (Nat.zero_le tag.val) h6
          | isFalse hGe6 => exact natAllFrom_sound body6_p1_s1_hi (by omega) hTLt
        | _ + 2 => omega
      | 0 =>
        match s with
        | 0 =>
          match Nat.decLt tag.val 6 with
          | isTrue h6 => exact natAllFrom_sound body6_p0_s0_lo (Nat.zero_le tag.val) h6
          | isFalse hGe6 => exact natAllFrom_sound body6_p0_s0_hi (by omega) hTLt
        | 1 =>
          match Nat.decLt tag.val 6 with
          | isTrue h6 => exact natAllFrom_sound body6_p0_s1_lo (Nat.zero_le tag.val) h6
          | isFalse hGe6 => exact natAllFrom_sound body6_p0_s1_hi (by omega) hTLt
        | _ + 2 => omega
      | _ + 4 => omega
    | _ + 6 => omega
  have hEnv0 : envNat env 0 .i32 = bv.toNat := by simp only [envNat, env, env4_0, hTrunc]
  have hEnv1 : envBool env 1 = amp := rfl
  have hEnv2 : envBool env 2 = htmlAmp := rfl
  have hEnv3 : envBool env 3 = sc := rfl
  have hRun := symTree_verified_of_check (defId := 6) (fuel := 50) (body := Captured.body_6)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          (act ≠ 2) ∧
          (ctx.val ≠ 1 → ¬ Spec.isInjectingAction act) ∧
          (Spec.isForbiddenContext ctx.val → ¬ Spec.isInjectingAction act) ∧
          (bv.toNat > 0 → ¬ Spec.isInjectingAction act) ∧
          (amp = true → ¬ Spec.isInjectingAction act) ∧
          (Spec.isTerminalPhase phase.val → ¬ Spec.isInjectingAction act) ∧
          (act = 3 → strat.val = 1 ∧ phase.val = 0 ∧ ctx.val = 1 ∧ bv.toNat = 0 ∧ amp = false ∧ tag.val = 1) ∧
          (ctx.val = 1 → amp = false → phase.val = 0 → bv.toNat = 0 → tag.val = 0 → htmlAmp = true → act = 4) ∧
          (ctx.val = 1 → amp = false → (phase.val = 0 ∨ phase.val = 1) → bv.toNat > 0 → tag.val = 5 → sc = false → act = 4)
      | none => False)
    rfl body6_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk6 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk; dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at hOk
        rcases hOk with ⟨⟨hNe2, hAct3⟩, hAct4⟩
        have hNot2 : act ≠ 2 := fun h => by rw [h] at hNe2; cases hNe2
        have hEq3 : act = 3 → strat.val = 1 ∧ phase.val = 0 ∧ ctx.val = 1 ∧ bv.toNat = 0 ∧ amp = false ∧ tag.val = 1 := by
          intro h3; subst h3
          rw [show Nat.beq 3 3 = true from rfl] at hAct3
          simp only [↓reduceIte, Bool.and_eq_true] at hAct3
          rcases hAct3 with ⟨⟨⟨⟨⟨hS, hP⟩, hC⟩, hD⟩, hA⟩, hT⟩
          have hD' := holds_of_hasFact hFs hD; dsimp only [Fact.holds] at hD'; rw [hEnv0] at hD'
          have hA' := holds_of_hasFact hFs hA; dsimp only [Fact.holds] at hA'; rw [hEnv1] at hA'
          exact ⟨Nat.eq_of_beq_eq_true hS, Nat.eq_of_beq_eq_true hP, Nat.eq_of_beq_eq_true hC,
            by omega, hA', Nat.eq_of_beq_eq_true hT⟩
        have hInj : Spec.isInjectingAction act → act = 3 := by
          intro hI; rcases hI with h2 | h3; exact absurd h2 hNot2; exact h3
        refine ⟨hNot2,
          fun h hI => h (hEq3 (hInj hI)).2.2.1,
          fun h hI => (by have := (hEq3 (hInj hI)).2.2.1; rcases h with h | h | h | h <;> omega),
          fun h hI => (by have := (hEq3 (hInj hI)).2.2.2.1; omega),
          fun h hI => (by have := (hEq3 (hInj hI)).2.2.2.2.1; rw [h] at this; cases this),
          fun h hI => (by have := (hEq3 (hInj hI)).2.1; rcases h with h | h <;> omega),
          hEq3,
          fun hC1 hA0 hP0 hD0 hT0 hHA => ?_,
          fun hC1 hA0 hP01 hDGt hT5 hScF => ?_⟩
        · cases hEq4 : Nat.beq act 4 with
          | true => exact Nat.eq_of_beq_eq_true hEq4
          | false =>
            rw [hEq4] at hAct4
            simp only [Bool.false_eq_true, ↓reduceIte, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hAct4
            rcases hAct4.1 with ((((hNC | hNP) | hNT) | hAT) | hDG) | hHAF
            · rw [hC1] at hNC; cases hNC
            · rw [hP0] at hNP; cases hNP
            · rw [hT0] at hNT; cases hNT
            · have hf := holds_of_hasFact hFs hAT; dsimp only [Fact.holds] at hf; rw [hEnv1] at hf; rw [hA0] at hf; cases hf
            · have hf := holds_of_hasFact hFs hDG; dsimp only [Fact.holds] at hf; rw [hEnv0] at hf; omega
            · have hf := holds_of_hasFact hFs hHAF; dsimp only [Fact.holds] at hf; rw [hEnv2] at hf; rw [hHA] at hf; cases hf
        · cases hEq4 : Nat.beq act 4 with
          | true => exact Nat.eq_of_beq_eq_true hEq4
          | false =>
            rw [hEq4] at hAct4
            simp only [Bool.false_eq_true, ↓reduceIte, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hAct4
            rcases hAct4.2 with ((((hNC | hNP) | hNT) | hAT) | hDL) | hScT
            · rw [hC1] at hNC; cases hNC
            · rcases hP01 with h0 | h1
              · rw [h0] at hNP; cases hNP
              · rw [h1] at hNP; cases hNP
            · rw [hT5] at hNT; cases hNT
            · have hf := holds_of_hasFact hFs hAT; dsimp only [Fact.holds] at hf; rw [hEnv1] at hf; rw [hA0] at hf; cases hf
            · have hf := holds_of_hasFact hFs hDL; dsimp only [Fact.holds] at hf; rw [hEnv0] at hf; omega
            · have hf := holds_of_hasFact hFs hScT; dsimp only [Fact.holds] at hf; rw [hEnv3] at hf; rw [hScF] at hf; cases hf)
  dsimp only [enumOf, Captured.ty_6, Captured.ty_3, Captured.ty_4, Captured.ty_5] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk7 (strat phase ctx tag : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some act =>
      (!Nat.beq act 3) &&
      (if Nat.beq act 2 then
        Nat.beq ctx 1 && Nat.beq phase 0 &&
        hasFact (.natLeConst 0 .i32 0) fs && hasFact (.boolEq 1 false) fs &&
        (Nat.beq tag 0 || Nat.beq tag 1 || Nat.beq tag 2 || Nat.beq tag 9) &&
        ((Nat.beq strat 0 && Nat.beq tag 1) || hasFact (.boolEq 2 true) fs)
      else true)

private def args7 (strat phase ctx tag : Nat) : List SymVal :=
  [.conc (.enumVal (enumOf Captured.ty_6) strat),
   .conc (.enumVal (enumOf Captured.ty_3) phase),
   .conc (.enumVal (enumOf Captured.ty_4) ctx),
   .scalar (.var 0 .i32 false), .bool (.var 1), .bool (.var 2),
   .conc (.enumVal (enumOf Captured.ty_5) tag)]

private theorem body7_ctx0 (s p t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s p 0 t) (leafOk7 s p 0 t) = true := rfl
private theorem body7_ctx2 (s p t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s p 2 t) (leafOk7 s p 2 t) = true := rfl
private theorem body7_ctx3 (s p t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s p 3 t) (leafOk7 s p 3 t) = true := rfl
private theorem body7_ctx4 (s p t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s p 4 t) (leafOk7 s p 4 t) = true := rfl
private theorem body7_ctx5 (s p t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s p 5 t) (leafOk7 s p 5 t) = true := rfl
private theorem body7_p1 (s t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s 1 1 t) (leafOk7 s 1 1 t) = true := rfl
private theorem body7_p2 (s t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s 2 1 t) (leafOk7 s 2 1 t) = true := rfl
private theorem body7_p3 (s t : Nat) : checkBodyTree 45 Captured.body_7 (args7 s 3 1 t) (leafOk7 s 3 1 t) = true := rfl
private theorem body7_p0_s0 : natAllFrom 0 11 (fun t => checkBodyTree 45 Captured.body_7 (args7 0 0 1 t) (leafOk7 0 0 1 t)) = true := rfl
private theorem body7_p0_s1 : natAllFrom 0 11 (fun t => checkBodyTree 45 Captured.body_7 (args7 1 0 1 t) (leafOk7 1 0 1 t)) = true := rfl

private theorem body7_admitted : BodyStaticAdmitted Captured.program Captured.body_7 = true :=
  admit_body Captured.body_7 rfl

private theorem body7_spec (args : List Val) :
    ValidEntryArgs Captured.body_7 args →
    let ep := entryProgForBody Captured.program 7
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [stratVal, phaseVal, ctxVal, depthVal, ampVal, evVal, tagVal] =>
          match Spec.enumIdx? stratVal, Spec.enumIdx? phaseVal, Spec.enumIdx? ctxVal,
                Spec.argUintNat? .i32 depthVal, Spec.argBool? ampVal, Spec.argBool? evVal,
                Spec.enumIdx? tagVal, Spec.retEnumIdx? out with
          | some strat, some phase, some ctx, some depth, some amp, some ev, some tag, some act =>
              (act ≠ 3) ∧
              (ctx ≠ 1 → ¬ Spec.isInjectingAction act) ∧
              (Spec.isForbiddenContext ctx → ¬ Spec.isInjectingAction act) ∧
              (depth > 0 → ¬ Spec.isInjectingAction act) ∧
              (amp = true → ¬ Spec.isInjectingAction act) ∧
              (phase ≠ 0 → ¬ Spec.isInjectingAction act) ∧
              (Spec.isInjectingAction act → (tag = 0 ∨ tag = 1 ∨ tag = 2 ∨ tag = 9)) ∧
              (Spec.isInjectingAction act → ev = false → (strat = 0 ∧ tag = 1))
          | _, _, _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_7, my_append_cons, my_append_nil, my_drop_1, my_take_7] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v5, r6, rfl, hv5, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v6, r7, rfl, hv6, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr7 := checkArgsMatch_nil_iff.mp hM; subst hr7
  obtain ⟨strat, rfl⟩ := unpack_enum hv0
  obtain ⟨phase, rfl⟩ := unpack_enum hv1
  obtain ⟨ctx, rfl⟩ := unpack_enum hv2
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv3
  obtain ⟨amp, rfl⟩ := unpack_bool hv4
  obtain ⟨ev, rfl⟩ := unpack_bool hv5
  obtain ⟨tag, rfl⟩ := unpack_enum hv6
  let env : SymEnv := env3 (.scalar ⟨.i32, false, bv⟩) (.bool amp) (.bool ev)
  have hArgEq : (args7 strat.val phase.val ctx.val tag.val).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_6) strat.val, .enumVal (enumOf Captured.ty_3) phase.val,
       .enumVal (enumOf Captured.ty_4) ctx.val, .scalar ⟨.i32, false, bv⟩,
       .bool amp, .bool ev, .enumVal (enumOf Captured.ty_5) tag.val] := by
    simp only [args7, my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env3_0, env3_1, env3_2,
      truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_7 ((args7 strat.val phase.val ctx.val tag.val).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk : checkBodyTree 45 Captured.body_7 (args7 strat.val phase.val ctx.val tag.val)
      (leafOk7 strat.val phase.val ctx.val tag.val) = true := by
    have hCLt : ctx.val < 6 := ctx.isLt
    have hPLt : phase.val < 4 := phase.isLt
    have hSLt : strat.val < 2 := strat.isLt
    have hTLt : tag.val < 11 := tag.isLt
    rcases ctx with ⟨c, _⟩; rcases phase with ⟨p, _⟩; rcases strat with ⟨s, _⟩
    dsimp only at hCLt hPLt hSLt
    match c with
    | 0 => exact body7_ctx0 s p tag.val
    | 2 => exact body7_ctx2 s p tag.val
    | 3 => exact body7_ctx3 s p tag.val
    | 4 => exact body7_ctx4 s p tag.val
    | 5 => exact body7_ctx5 s p tag.val
    | 1 =>
      match p with
      | 1 => exact body7_p1 s tag.val
      | 2 => exact body7_p2 s tag.val
      | 3 => exact body7_p3 s tag.val
      | 0 =>
        match s with
        | 0 => exact natAllFrom_sound body7_p0_s0 (Nat.zero_le tag.val) hTLt
        | 1 => exact natAllFrom_sound body7_p0_s1 (Nat.zero_le tag.val) hTLt
        | _ + 2 => omega
      | _ + 4 => omega
    | _ + 6 => omega
  have hEnv0 : envNat env 0 .i32 = bv.toNat := by simp only [envNat, env, env3_0, hTrunc]
  have hEnv1 : envBool env 1 = amp := rfl
  have hEnv2 : envBool env 2 = ev := rfl
  have hRun := symTree_verified_of_check (defId := 7) (fuel := 45) (body := Captured.body_7)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          (act ≠ 3) ∧
          (ctx.val ≠ 1 → ¬ Spec.isInjectingAction act) ∧
          (Spec.isForbiddenContext ctx.val → ¬ Spec.isInjectingAction act) ∧
          (bv.toNat > 0 → ¬ Spec.isInjectingAction act) ∧
          (amp = true → ¬ Spec.isInjectingAction act) ∧
          (phase.val ≠ 0 → ¬ Spec.isInjectingAction act) ∧
          (Spec.isInjectingAction act → (tag.val = 0 ∨ tag.val = 1 ∨ tag.val = 2 ∨ tag.val = 9)) ∧
          (Spec.isInjectingAction act → ev = false → (strat.val = 0 ∧ tag.val = 1))
      | none => False)
    rfl body7_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk7 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk; dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at hOk
        rcases hOk with ⟨hNe3, hAct2⟩
        have hNot3 : act ≠ 3 := fun h => by rw [h] at hNe3; cases hNe3
        have hInj : Spec.isInjectingAction act →
            ctx.val = 1 ∧ phase.val = 0 ∧ bv.toNat ≤ 0 ∧ amp = false ∧
            (tag.val = 0 ∨ tag.val = 1 ∨ tag.val = 2 ∨ tag.val = 9) ∧
            ((strat.val = 0 ∧ tag.val = 1) ∨ ev = true) := by
          intro hI
          rcases hI with rfl | rfl
          · rw [show Nat.beq 2 2 = true from rfl] at hAct2
            simp only [↓reduceIte, Bool.and_eq_true, Bool.or_eq_true] at hAct2
            rcases hAct2 with ⟨⟨⟨⟨⟨hC, hP⟩, hD⟩, hA⟩, hTag⟩, hEvS⟩
            have hD' := holds_of_hasFact hFs hD; dsimp only [Fact.holds] at hD'; rw [hEnv0] at hD'
            have hA' := holds_of_hasFact hFs hA; dsimp only [Fact.holds] at hA'; rw [hEnv1] at hA'
            refine ⟨Nat.eq_of_beq_eq_true hC, Nat.eq_of_beq_eq_true hP, hD', hA', ?_, ?_⟩
            · rcases hTag with ((h0 | h1) | h2) | h9
              · left; exact Nat.eq_of_beq_eq_true h0
              · right; left; exact Nat.eq_of_beq_eq_true h1
              · right; right; left; exact Nat.eq_of_beq_eq_true h2
              · right; right; right; exact Nat.eq_of_beq_eq_true h9
            · rcases hEvS with ⟨hS0, hT1⟩ | hEvT
              · left; exact ⟨Nat.eq_of_beq_eq_true hS0, Nat.eq_of_beq_eq_true hT1⟩
              · right; have hf := holds_of_hasFact hFs hEvT; dsimp only [Fact.holds] at hf; rw [hEnv2] at hf; exact hf
          · exact absurd rfl hNot3
        refine ⟨hNot3,
          fun h hI => h (hInj hI).1,
          fun h hI => (by have := (hInj hI).1; rcases h with h | h | h | h <;> omega),
          fun h hI => (by have := (hInj hI).2.2.1; omega),
          fun h hI => (by have := (hInj hI).2.2.2.1; rw [h] at this; cases this),
          fun h hI => h (hInj hI).2.1,
          fun hI => (hInj hI).2.2.2.2.1,
          fun hI hEvF => (by rcases (hInj hI).2.2.2.2.2 with hST | hEvT; exact hST; rw [hEvF] at hEvT; cases hEvT)⟩)
  dsimp only [enumOf, Captured.ty_6, Captured.ty_3, Captured.ty_4, Captured.ty_5] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

/-! ## 6. Bodies 8–11 (`decide_non_whitespace_text`, `can_inject_at_eof`, `check_charset_safety`, `step_markup_decl_open`) -/

private noncomputable def leafOk8 (phase ctx : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some act =>
      (!Nat.beq act 3) &&
      (if Nat.beq act 2 then
        Nat.beq phase 0 && Nat.beq ctx 0 &&
        hasFact (.natLeConst 0 .i32 0) fs && hasFact (.boolEq 1 false) fs &&
        hasFact (.boolEq 2 true) fs
      else true)

private def args8 (phase ctx : Nat) : List SymVal :=
  [.conc (.enumVal (enumOf Captured.ty_3) phase),
   .conc (.enumVal (enumOf Captured.ty_4) ctx),
   .scalar (.var 0 .i32 false), .bool (.var 1), .bool (.var 2)]

private theorem body8_ctx1 (p : Nat) : checkBodyTree 40 Captured.body_8 (args8 p 1) (leafOk8 p 1) = true := rfl
private theorem body8_ctx2 (p : Nat) : checkBodyTree 40 Captured.body_8 (args8 p 2) (leafOk8 p 2) = true := rfl
private theorem body8_ctx3 (p : Nat) : checkBodyTree 40 Captured.body_8 (args8 p 3) (leafOk8 p 3) = true := rfl
private theorem body8_ctx4 (p : Nat) : checkBodyTree 40 Captured.body_8 (args8 p 4) (leafOk8 p 4) = true := rfl
private theorem body8_ctx5 (p : Nat) : checkBodyTree 40 Captured.body_8 (args8 p 5) (leafOk8 p 5) = true := rfl
private theorem body8_ctx0 : natAllFrom 0 4 (fun p => checkBodyTree 40 Captured.body_8 (args8 p 0) (leafOk8 p 0)) = true := rfl

private theorem body8_admitted : BodyStaticAdmitted Captured.program Captured.body_8 = true :=
  admit_body Captured.body_8 rfl

private theorem body8_spec (args : List Val) :
    ValidEntryArgs Captured.body_8 args →
    let ep := entryProgForBody Captured.program 8
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [phaseVal, ctxVal, depthVal, ampVal, evVal] =>
          match Spec.enumIdx? phaseVal, Spec.enumIdx? ctxVal, Spec.argUintNat? .i32 depthVal,
                Spec.argBool? ampVal, Spec.argBool? evVal, Spec.retEnumIdx? out with
          | some phase, some ctx, some depth, some amp, some ev, some act =>
              (act ≠ 3) ∧
              (Spec.isForbiddenContext ctx → ¬ Spec.isInjectingAction act) ∧
              (Spec.isInjectingAction act →
                phase = 0 ∧ ctx = 0 ∧ depth = 0 ∧ amp = false ∧ ev = true)
          | _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_8, my_append_cons, my_append_nil, my_drop_1, my_take_5] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr5 := checkArgsMatch_nil_iff.mp hM; subst hr5
  obtain ⟨phase, rfl⟩ := unpack_enum hv0
  obtain ⟨ctx, rfl⟩ := unpack_enum hv1
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv2
  obtain ⟨amp, rfl⟩ := unpack_bool hv3
  obtain ⟨ev, rfl⟩ := unpack_bool hv4
  let env : SymEnv := env3 (.scalar ⟨.i32, false, bv⟩) (.bool amp) (.bool ev)
  have hArgEq : (args8 phase.val ctx.val).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_3) phase.val, .enumVal (enumOf Captured.ty_4) ctx.val,
       .scalar ⟨.i32, false, bv⟩, .bool amp, .bool ev] := by
    simp only [args8, my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env3_0, env3_1, env3_2,
      truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_8 ((args8 phase.val ctx.val).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk : checkBodyTree 40 Captured.body_8 (args8 phase.val ctx.val) (leafOk8 phase.val ctx.val) = true := by
    have hCLt : ctx.val < 6 := ctx.isLt
    have hPLt : phase.val < 4 := phase.isLt
    rcases ctx with ⟨c, _⟩; dsimp only at hCLt
    match c with
    | 0 => exact natAllFrom_sound body8_ctx0 (Nat.zero_le phase.val) hPLt
    | 1 => exact body8_ctx1 phase.val
    | 2 => exact body8_ctx2 phase.val
    | 3 => exact body8_ctx3 phase.val
    | 4 => exact body8_ctx4 phase.val
    | 5 => exact body8_ctx5 phase.val
    | _ + 6 => omega
  have hEnv0 : envNat env 0 .i32 = bv.toNat := by simp only [envNat, env, env3_0, hTrunc]
  have hEnv1 : envBool env 1 = amp := rfl
  have hEnv2 : envBool env 2 = ev := rfl
  have hRun := symTree_verified_of_check (defId := 8) (fuel := 40) (body := Captured.body_8)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          (act ≠ 3) ∧
          (Spec.isForbiddenContext ctx.val → ¬ Spec.isInjectingAction act) ∧
          (Spec.isInjectingAction act →
            phase.val = 0 ∧ ctx.val = 0 ∧ bv.toNat = 0 ∧ amp = false ∧ ev = true)
      | none => False)
    rfl body8_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk8 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk; dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at hOk
        rcases hOk with ⟨hNe3, hAct2⟩
        have hNot3 : act ≠ 3 := fun h => by rw [h] at hNe3; cases hNe3
        have hInj : Spec.isInjectingAction act →
            phase.val = 0 ∧ ctx.val = 0 ∧ bv.toNat = 0 ∧ amp = false ∧ ev = true := by
          intro hI
          rcases hI with rfl | rfl
          · rw [show Nat.beq 2 2 = true from rfl] at hAct2
            simp only [↓reduceIte, Bool.and_eq_true] at hAct2
            rcases hAct2 with ⟨⟨⟨⟨hP, hC⟩, hD⟩, hA⟩, hEvT⟩
            have hD' := holds_of_hasFact hFs hD; dsimp only [Fact.holds] at hD'; rw [hEnv0] at hD'
            have hA' := holds_of_hasFact hFs hA; dsimp only [Fact.holds] at hA'; rw [hEnv1] at hA'
            have hEv' := holds_of_hasFact hFs hEvT; dsimp only [Fact.holds] at hEv'; rw [hEnv2] at hEv'
            exact ⟨Nat.eq_of_beq_eq_true hP, Nat.eq_of_beq_eq_true hC, by omega, hA', hEv'⟩
          · exact absurd rfl hNot3
        exact ⟨hNot3, fun h hI => (by have := (hInj hI).2.1; rcases h with h | h | h | h <;> omega), hInj⟩)
  dsimp only [enumOf, Captured.ty_3, Captured.ty_4] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk9 (phase ctx : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValBool? val with
  | some false =>
      (!Nat.beq phase 0) || (!Nat.beq ctx 0) ||
      hasFact (.natNe 0 .i32 0) fs || hasFact (.boolEq 1 true) fs || hasFact (.boolEq 2 false) fs
  | some true =>
      Nat.beq phase 0 && Nat.beq ctx 0 &&
      hasFact (.natEq 0 .i32 0) fs && hasFact (.boolEq 1 false) fs && hasFact (.boolEq 2 true) fs
  | none =>
      match symValBoolVar? val with
      | some id =>
          Nat.beq id 2 && Nat.beq phase 0 && Nat.beq ctx 0 &&
          hasFact (.natEq 0 .i32 0) fs && hasFact (.boolEq 1 false) fs
      | none => false

private theorem body9_p1 (c : Nat) : checkBodyTree 35 Captured.body_9 (args8 1 c) (leafOk9 1 c) = true := rfl
private theorem body9_p2 (c : Nat) : checkBodyTree 35 Captured.body_9 (args8 2 c) (leafOk9 2 c) = true := rfl
private theorem body9_p3 (c : Nat) : checkBodyTree 35 Captured.body_9 (args8 3 c) (leafOk9 3 c) = true := rfl
private theorem body9_p0 : natAllFrom 0 6 (fun c => checkBodyTree 35 Captured.body_9 (args8 0 c) (leafOk9 0 c)) = true := rfl

private theorem body9_admitted : BodyStaticAdmitted Captured.program Captured.body_9 = true :=
  admit_body Captured.body_9 rfl

private theorem body9_spec (args : List Val) :
    ValidEntryArgs Captured.body_9 args →
    let ep := entryProgForBody Captured.program 9
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [phaseVal, ctxVal, depthVal, ampVal, evVal] =>
          match Spec.enumIdx? phaseVal, Spec.enumIdx? ctxVal, Spec.argUintNat? .i32 depthVal,
                Spec.argBool? ampVal, Spec.argBool? evVal, Spec.retBool? out with
          | some phase, some ctx, some depth, some amp, some ev, some res =>
              (res = true ↔
                phase = 0 ∧ ctx = 0 ∧ depth = 0 ∧ amp = false ∧ ev = true)
          | _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_9, my_append_cons, my_append_nil, my_drop_1, my_take_5] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr5 := checkArgsMatch_nil_iff.mp hM; subst hr5
  obtain ⟨phase, rfl⟩ := unpack_enum hv0
  obtain ⟨ctx, rfl⟩ := unpack_enum hv1
  obtain ⟨bv, rfl, hTrunc, _⟩ := unpack_uint hv2
  obtain ⟨amp, rfl⟩ := unpack_bool hv3
  obtain ⟨ev, rfl⟩ := unpack_bool hv4
  let env : SymEnv := env3 (.scalar ⟨.i32, false, bv⟩) (.bool amp) (.bool ev)
  have hArgEq : (args8 phase.val ctx.val).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_3) phase.val, .enumVal (enumOf Captured.ty_4) ctx.val,
       .scalar ⟨.i32, false, bv⟩, .bool amp, .bool ev] := by
    simp only [args8, my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env3_0, env3_1, env3_2,
      truncateBitsComp_eq_self hTrunc]
  have hArgsV : ValidEntryArgs Captured.body_9 ((args8 phase.val ctx.val).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk : checkBodyTree 35 Captured.body_9 (args8 phase.val ctx.val) (leafOk9 phase.val ctx.val) = true := by
    have hPLt : phase.val < 4 := phase.isLt
    have hCLt : ctx.val < 6 := ctx.isLt
    rcases phase with ⟨p, _⟩; dsimp only at hPLt
    match p with
    | 0 => exact natAllFrom_sound body9_p0 (Nat.zero_le ctx.val) hCLt
    | 1 => exact body9_p1 ctx.val
    | 2 => exact body9_p2 ctx.val
    | 3 => exact body9_p3 ctx.val
    | _ + 4 => omega
  have hEnv0 : envNat env 0 .i32 = bv.toNat := by simp only [envNat, env, env3_0, hTrunc]
  have hEnv1 : envBool env 1 = amp := rfl
  have hEnv2 : envBool env 2 = ev := rfl
  have hRun := symTree_verified_of_check (defId := 9) (fuel := 35) (body := Captured.body_9)
    (post := fun v =>
      match Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) with
      | some res =>
          (res = true ↔
            phase.val = 0 ∧ ctx.val = 0 ∧ bv.toNat = 0 ∧ amp = false ∧ ev = true)
      | none => False)
    rfl body9_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk9 at hOk
      cases hB : symValBool? val with
      | some res =>
        rw [hB] at hOk; rw [symValBool?_sound hB]; dsimp only [Spec.retBool?]
        cases res with
        | false =>
          refine ⟨fun h => (by cases h), fun ⟨hP, hC, hD, hA, hE⟩ => ?_⟩
          simp only [Bool.or_eq_true, Bool.not_eq_true'] at hOk
          rcases hOk with (((hNP | hNC) | hDNe) | hAT) | hEvF
          · rw [hP] at hNP; cases hNP
          · rw [hC] at hNC; cases hNC
          · have hf := holds_of_hasFact hFs hDNe; dsimp only [Fact.holds] at hf; rw [hEnv0] at hf; exact absurd hD hf
          · have hf := holds_of_hasFact hFs hAT; dsimp only [Fact.holds] at hf; rw [hEnv1] at hf; rw [hA] at hf; cases hf
          · have hf := holds_of_hasFact hFs hEvF; dsimp only [Fact.holds] at hf; rw [hEnv2] at hf; rw [hE] at hf; cases hf
        | true =>
          simp only [Bool.and_eq_true] at hOk
          rcases hOk with ⟨⟨⟨⟨hP, hC⟩, hD⟩, hA⟩, hEvT⟩
          have hD' := holds_of_hasFact hFs hD; dsimp only [Fact.holds] at hD'; rw [hEnv0] at hD'
          have hA' := holds_of_hasFact hFs hA; dsimp only [Fact.holds] at hA'; rw [hEnv1] at hA'
          have hEv' := holds_of_hasFact hFs hEvT; dsimp only [Fact.holds] at hEv'; rw [hEnv2] at hEv'
          exact ⟨fun _ => ⟨Nat.eq_of_beq_eq_true hP, Nat.eq_of_beq_eq_true hC, hD', hA', hEv'⟩, fun _ => rfl⟩
      | none =>
        rw [hB] at hOk; dsimp only at hOk
        cases hV : symValBoolVar? val with
        | none => rw [hV] at hOk; cases hOk
        | some id =>
          rw [hV] at hOk; simp only [Bool.and_eq_true] at hOk
          rcases hOk with ⟨⟨⟨⟨hId, hP⟩, hC⟩, hD⟩, hA⟩
          have hId' := Nat.eq_of_beq_eq_true hId; subst hId'
          have hD' := holds_of_hasFact hFs hD; dsimp only [Fact.holds] at hD'; rw [hEnv0] at hD'
          have hA' := holds_of_hasFact hFs hA; dsimp only [Fact.holds] at hA'; rw [hEnv1] at hA'
          rw [symValBoolVar?_sound hV, hEnv2]; dsimp only [Spec.retBool?]
          exact ⟨fun hEv => ⟨Nat.eq_of_beq_eq_true hP, Nat.eq_of_beq_eq_true hC, hD', hA', hEv⟩,
                 fun ⟨_, _, _, _, hEv⟩ => hEv⟩)
  dsimp only [enumOf, Captured.ty_3, Captured.ty_4] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk10 (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | some 0 =>
      hasFact (.natGeVar 0 1 .i64) fs || hasFact (.boolEq 2 true) fs ||
      (hasFact (.boolEq 4 true) fs && hasFact (.boolEq 3 false) fs)
  | some 1 =>
      hasFact (.natLtVar 0 1 .i64) fs && hasFact (.boolEq 2 false) fs && hasFact (.boolEq 4 false) fs
  | some 2 =>
      hasFact (.natLtVar 0 1 .i64) fs && hasFact (.boolEq 2 false) fs &&
      hasFact (.boolEq 4 true) fs && hasFact (.boolEq 3 true) fs
  | _ => false

private theorem body10_checks :
    checkBodyTree 45 Captured.body_10
      [.scalar (.var 0 .i64 false), .scalar (.var 1 .i64 false),
       .bool (.var 2), .bool (.var 3), .bool (.var 4)] leafOk10 = true := rfl

private theorem body10_admitted : BodyStaticAdmitted Captured.program Captured.body_10 = true :=
  admit_body Captured.body_10 rfl

private theorem body10_spec (args : List Val) :
    ValidEntryArgs Captured.body_10 args →
    let ep := entryProgForBody Captured.program 10
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [pointVal, limitVal, beforeVal, afterVal, completeVal] =>
          match Spec.argUintNat? .i64 pointVal, Spec.argUintNat? .i64 limitVal,
                Spec.argBool? beforeVal, Spec.argBool? afterVal, Spec.argBool? completeVal,
                Spec.retEnumIdx? out with
          | some pt, some lim, some bef, some aft, some comp, some verdict =>
              (pt < lim → bef = false → comp = false → verdict = 1) ∧
              (pt < lim → bef = false → comp = true → aft = true → verdict = 2) ∧
              (pt < lim → bef = false → (comp = false ∨ aft = true) → verdict ≠ 0) ∧
              ((pt ≥ lim ∨ bef = true) → verdict = 0)
          | _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_10, my_append_cons, my_append_nil, my_drop_1, my_take_5] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr5 := checkArgsMatch_nil_iff.mp hM; subst hr5
  obtain ⟨bv0, rfl, hT0, _⟩ := unpack_uint hv0
  obtain ⟨bv1, rfl, hT1, _⟩ := unpack_uint hv1
  obtain ⟨bef, rfl⟩ := unpack_bool hv2
  obtain ⟨aft, rfl⟩ := unpack_bool hv3
  obtain ⟨comp, rfl⟩ := unpack_bool hv4
  let env : SymEnv := env5 (.scalar ⟨.i64, false, bv0⟩) (.scalar ⟨.i64, false, bv1⟩) (.bool bef) (.bool aft) (.bool comp)
  have hArgEq : ([.scalar (.var 0 .i64 false), .scalar (.var 1 .i64 false),
      .bool (.var 2), .bool (.var 3), .bool (.var 4)] : List SymVal).map (SymVal.eval env) =
      [.scalar ⟨.i64, false, bv0⟩, .scalar ⟨.i64, false, bv1⟩, .bool bef, .bool aft, .bool comp] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env5_0, env5_1, env5_2, env5_3, env5_4,
      truncateBitsComp_eq_self hT0, truncateBitsComp_eq_self hT1]
  have hArgsV : ValidEntryArgs Captured.body_10
      (([.scalar (.var 0 .i64 false), .scalar (.var 1 .i64 false),
        .bool (.var 2), .bool (.var 3), .bool (.var 4)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hEnv0 : envNat env 0 .i64 = bv0.toNat := by simp only [envNat, env, env5_0, hT0]
  have hEnv1 : envNat env 1 .i64 = bv1.toNat := by simp only [envNat, env, env5_1, hT1]
  have hEnv2 : envBool env 2 = bef := rfl
  have hEnv3 : envBool env 3 = aft := rfl
  have hEnv4 : envBool env 4 = comp := rfl
  have hRun := symTree_verified_of_check (defId := 10) (fuel := 45) (body := Captured.body_10)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some verdict =>
          (bv0.toNat < bv1.toNat → bef = false → comp = false → verdict = 1) ∧
          (bv0.toNat < bv1.toNat → bef = false → comp = true → aft = true → verdict = 2) ∧
          (bv0.toNat < bv1.toNat → bef = false → (comp = false ∨ aft = true) → verdict ≠ 0) ∧
          ((bv0.toNat ≥ bv1.toNat ∨ bef = true) → verdict = 0)
      | none => False)
    rfl body10_admitted rfl body10_checks env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk10 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some verd =>
        rw [hE] at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        match verd with
        | 0 =>
          simp only [Bool.or_eq_true, Bool.and_eq_true] at hOk
          have hContra : bv0.toNat < bv1.toNat → bef = false → (comp = false ∨ aft = true) → False := by
            intro hLt hBf hCA
            rcases hOk with (hGe | hBT) | ⟨hCT, hAF⟩
            · have hf := holds_of_hasFact hFs hGe; dsimp only [Fact.holds] at hf; rw [hEnv0, hEnv1] at hf; omega
            · have hf := holds_of_hasFact hFs hBT; dsimp only [Fact.holds] at hf; rw [hEnv2] at hf; rw [hBf] at hf; cases hf
            · have hf1 := holds_of_hasFact hFs hCT; dsimp only [Fact.holds] at hf1; rw [hEnv4] at hf1
              have hf2 := holds_of_hasFact hFs hAF; dsimp only [Fact.holds] at hf2; rw [hEnv3] at hf2
              rcases hCA with hc | ha
              · rw [hc] at hf1; cases hf1
              · rw [ha] at hf2; cases hf2
          exact ⟨fun h1 h2 h3 => False.elim (hContra h1 h2 (.inl h3)),
                 fun h1 h2 _ h4 => False.elim (hContra h1 h2 (.inr h4)),
                 fun h1 h2 h3 _ => hContra h1 h2 h3,
                 fun _ => rfl⟩
        | 1 =>
          simp only [Bool.and_eq_true] at hOk
          rcases hOk with ⟨⟨hLt, hBF⟩, hCF⟩
          have hf1 := holds_of_hasFact hFs hLt; dsimp only [Fact.holds] at hf1; rw [hEnv0, hEnv1] at hf1
          have hf2 := holds_of_hasFact hFs hBF; dsimp only [Fact.holds] at hf2; rw [hEnv2] at hf2
          have hf3 := holds_of_hasFact hFs hCF; dsimp only [Fact.holds] at hf3; rw [hEnv4] at hf3
          exact ⟨fun _ _ _ => rfl,
                 fun _ _ hc _ => (by rw [hc] at hf3; cases hf3),
                 fun _ _ _ h => (by cases h),
                 fun h => (by rcases h with h | h; omega; rw [h] at hf2; cases hf2)⟩
        | 2 =>
          simp only [Bool.and_eq_true] at hOk
          rcases hOk with ⟨⟨⟨hLt, hBF⟩, hCT⟩, hAT⟩
          have hf1 := holds_of_hasFact hFs hLt; dsimp only [Fact.holds] at hf1; rw [hEnv0, hEnv1] at hf1
          have hf2 := holds_of_hasFact hFs hBF; dsimp only [Fact.holds] at hf2; rw [hEnv2] at hf2
          have hf3 := holds_of_hasFact hFs hCT; dsimp only [Fact.holds] at hf3; rw [hEnv4] at hf3
          exact ⟨fun _ _ hc => (by rw [hc] at hf3; cases hf3),
                 fun _ _ _ _ => rfl,
                 fun _ _ _ h => (by cases h),
                 fun h => (by rcases h with h | h; omega; rw [h] at hf2; cases hf2)⟩
        | _ + 3 => cases hOk)
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk11 (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | some 0 => hasFact (.natEq 1 .i8 45) fs && hasFact (.natEq 0 .i8 0) fs
  | some 1 => hasFact (.natEq 1 .i8 45) fs && hasFact (.natNe 0 .i8 0) fs
  | some 2 => hasFact (.natEq 1 .i8 62) fs
  | some 3 => hasFact (.natNe 1 .i8 45) fs && hasFact (.natNe 1 .i8 62) fs && hasFact (.natEq 0 .i8 0) fs
  | some 4 => hasFact (.natNe 1 .i8 45) fs && hasFact (.natNe 1 .i8 62) fs && hasFact (.natNe 0 .i8 0) fs
  | _ => false

private theorem body11_checks :
    checkBodyTree 45 Captured.body_11
      [.scalar (.var 0 .i8 false), .scalar (.var 1 .i8 false)] leafOk11 = true := rfl

private theorem body11_admitted : BodyStaticAdmitted Captured.program Captured.body_11 = true :=
  admit_body Captured.body_11 rfl

private theorem body11_spec (args : List Val) :
    ValidEntryArgs Captured.body_11 args →
    let ep := entryProgForBody Captured.program 11
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [dashVal, byteVal] =>
          match Spec.argUintNat? .i8 dashVal, Spec.argUintNat? .i8 byteVal, Spec.retEnumIdx? out with
          | some d, some b, some act =>
              (act = 1 ↔ d ≠ 0 ∧ b = 45) ∧
              (b = 62 → act = 2) ∧
              (d = 0 → b ≠ 45 → b ≠ 62 → act = 3)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_11, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨bv0, rfl, hT0, _⟩ := unpack_uint hv0
  obtain ⟨bv1, rfl, hT1, _⟩ := unpack_uint hv1
  let env : SymEnv := env2 (.scalar ⟨.i8, false, bv0⟩) (.scalar ⟨.i8, false, bv1⟩)
  have hArgEq : ([.scalar (.var 0 .i8 false), .scalar (.var 1 .i8 false)] : List SymVal).map (SymVal.eval env) =
      [.scalar ⟨.i8, false, bv0⟩, .scalar ⟨.i8, false, bv1⟩] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, env, env2_0, env2_1,
      truncateBitsComp_eq_self hT0, truncateBitsComp_eq_self hT1]
  have hArgsV : ValidEntryArgs Captured.body_11
      (([.scalar (.var 0 .i8 false), .scalar (.var 1 .i8 false)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hEnv0 : envNat env 0 .i8 = bv0.toNat := by simp only [envNat, env, env2_0, hT0]
  have hEnv1 : envNat env 1 .i8 = bv1.toNat := by simp only [envNat, env, env2_1, hT1]
  have hRun := symTree_verified_of_check (defId := 11) (fuel := 45) (body := Captured.body_11)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          (act = 1 ↔ bv0.toNat ≠ 0 ∧ bv1.toNat = 45) ∧
          (bv1.toNat = 62 → act = 2) ∧
          (bv0.toNat = 0 → bv1.toNat ≠ 45 → bv1.toNat ≠ 62 → act = 3)
      | none => False)
    rfl body11_admitted rfl body11_checks env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk11 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        match act with
        | 0 =>
          simp only [Bool.and_eq_true] at hOk
          have hf1 := holds_of_hasFact hFs hOk.1; dsimp only [Fact.holds] at hf1; rw [hEnv1] at hf1
          have hf2 := holds_of_hasFact hFs hOk.2; dsimp only [Fact.holds] at hf2; rw [hEnv0] at hf2
          exact ⟨⟨fun h => (by cases h), fun ⟨hd, _⟩ => absurd hf2 hd⟩, fun h => (by omega), fun _ h _ => absurd hf1 h⟩
        | 1 =>
          simp only [Bool.and_eq_true] at hOk
          have hf1 := holds_of_hasFact hFs hOk.1; dsimp only [Fact.holds] at hf1; rw [hEnv1] at hf1
          have hf2 := holds_of_hasFact hFs hOk.2; dsimp only [Fact.holds] at hf2; rw [hEnv0] at hf2
          exact ⟨⟨fun _ => ⟨hf2, hf1⟩, fun _ => rfl⟩, fun h => (by omega), fun _ h _ => absurd hf1 h⟩
        | 2 =>
          have hf1 := holds_of_hasFact hFs hOk; dsimp only [Fact.holds] at hf1; rw [hEnv1] at hf1
          exact ⟨⟨fun h => (by cases h), fun ⟨_, hb⟩ => (by omega)⟩, fun _ => rfl, fun _ _ h => absurd hf1 h⟩
        | 3 =>
          simp only [Bool.and_eq_true] at hOk
          have hf1 := holds_of_hasFact hFs hOk.1.1; dsimp only [Fact.holds] at hf1; rw [hEnv1] at hf1
          have hf2 := holds_of_hasFact hFs hOk.1.2; dsimp only [Fact.holds] at hf2; rw [hEnv1] at hf2
          exact ⟨⟨fun h => (by cases h), fun ⟨_, hb⟩ => absurd hb hf1⟩, fun h => absurd h hf2, fun _ _ _ => rfl⟩
        | 4 =>
          simp only [Bool.and_eq_true] at hOk
          have hf1 := holds_of_hasFact hFs hOk.1.1; dsimp only [Fact.holds] at hf1; rw [hEnv1] at hf1
          have hf2 := holds_of_hasFact hFs hOk.1.2; dsimp only [Fact.holds] at hf2; rw [hEnv1] at hf2
          have hf3 := holds_of_hasFact hFs hOk.2; dsimp only [Fact.holds] at hf3; rw [hEnv0] at hf3
          exact ⟨⟨fun h => (by cases h), fun ⟨_, hb⟩ => absurd hb hf1⟩, fun h => absurd h hf2, fun h _ _ => absurd h hf3⟩
        | _ + 5 => cases hOk)
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

/-! ## 7. Bodies 12–15 (`step_cdata_prefix`, `step_raw_text_state`, `decide_head_walk_start_tag`, `decide_head_walk_end_tag`) -/

private noncomputable def leafOk12 (fs : List Fact) (val : SymVal) : Bool :=
  match symValUintConst? .i8 val with
  | none => false
  | some n =>
      if Nat.beq n 1 then hasFact (.natEq 0 .i8 0) fs && hasFact (.natEq 1 .i8 91) fs
      else if Nat.beq n 2 then hasFact (.natEq 0 .i8 1) fs && hasFact (.natEq 1 .i8 67) fs
      else if Nat.beq n 3 then hasFact (.natEq 0 .i8 2) fs && hasFact (.natEq 1 .i8 68) fs
      else if Nat.beq n 4 then hasFact (.natEq 0 .i8 3) fs && hasFact (.natEq 1 .i8 65) fs
      else if Nat.beq n 5 then hasFact (.natEq 0 .i8 4) fs && hasFact (.natEq 1 .i8 84) fs
      else if Nat.beq n 6 then hasFact (.natEq 0 .i8 5) fs && hasFact (.natEq 1 .i8 65) fs
      else if Nat.beq n 7 then
        (hasFact (.natEq 0 .i8 6) fs && hasFact (.natEq 1 .i8 91) fs) ||
        hasFact (.natEq 0 .i8 7) fs
      else if Nat.beq n 255 then
        (hasFact (.natEq 0 .i8 0) fs && hasFact (.natNe 1 .i8 91) fs) ||
        (hasFact (.natEq 0 .i8 1) fs && hasFact (.natNe 1 .i8 67) fs) ||
        (hasFact (.natEq 0 .i8 2) fs && hasFact (.natNe 1 .i8 68) fs) ||
        (hasFact (.natEq 0 .i8 3) fs && hasFact (.natNe 1 .i8 65) fs) ||
        (hasFact (.natEq 0 .i8 4) fs && hasFact (.natNe 1 .i8 84) fs) ||
        (hasFact (.natEq 0 .i8 5) fs && hasFact (.natNe 1 .i8 65) fs) ||
        (hasFact (.natEq 0 .i8 6) fs && hasFact (.natNe 1 .i8 91) fs) ||
        (hasFact (.natNe 0 .i8 0) fs && hasFact (.natNe 0 .i8 1) fs &&
         hasFact (.natNe 0 .i8 2) fs && hasFact (.natNe 0 .i8 3) fs &&
         hasFact (.natNe 0 .i8 4) fs && hasFact (.natNe 0 .i8 5) fs &&
         hasFact (.natNe 0 .i8 6) fs && hasFact (.natNe 0 .i8 7) fs)
      else false

private theorem body12_checks :
    checkBodyTree 60 Captured.body_12
      [.scalar (.var 0 .i8 false), .scalar (.var 1 .i8 false)] leafOk12 = true := rfl

private theorem body12_admitted : BodyStaticAdmitted Captured.program Captured.body_12 = true :=
  admit_body Captured.body_12 rfl

private theorem body12_spec (args : List Val) :
    ValidEntryArgs Captured.body_12 args →
    let ep := entryProgForBody Captured.program 12
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [mVal, byteVal] =>
          match Spec.argUintNat? .i8 mVal, Spec.argUintNat? .i8 byteVal, Spec.retUintNat? .i8 out with
          | some m, some b, some res =>
              (m = 0 → b = 91 → res = 1) ∧
              (m = 1 → b = 67 → res = 2) ∧
              (m = 1 → b = 99 → res = 255) ∧
              (m = 2 → b = 68 → res = 3) ∧
              (m = 3 → b = 65 → res = 4) ∧
              (m = 4 → b = 84 → res = 5) ∧
              (m = 5 → b = 65 → res = 6) ∧
              (m = 6 → b = 91 → res = 7) ∧
              (m = 7 → res = 7) ∧
              (m = 255 → res = 255)
          | _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_12, my_append_cons, my_append_nil, my_drop_1, my_take_2] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr2 := checkArgsMatch_nil_iff.mp hM; subst hr2
  obtain ⟨bv0, rfl, hT0, _⟩ := unpack_uint hv0
  obtain ⟨bv1, rfl, hT1, _⟩ := unpack_uint hv1
  let env : SymEnv := env2 (.scalar ⟨.i8, false, bv0⟩) (.scalar ⟨.i8, false, bv1⟩)
  have hArgEq : ([.scalar (.var 0 .i8 false), .scalar (.var 1 .i8 false)] : List SymVal).map (SymVal.eval env) =
      [.scalar ⟨.i8, false, bv0⟩, .scalar ⟨.i8, false, bv1⟩] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, env, env2_0, env2_1,
      truncateBitsComp_eq_self hT0, truncateBitsComp_eq_self hT1]
  have hArgsV : ValidEntryArgs Captured.body_12
      (([.scalar (.var 0 .i8 false), .scalar (.var 1 .i8 false)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hEnv0 : envNat env 0 .i8 = bv0.toNat := by simp only [envNat, env, env2_0, hT0]
  have hEnv1 : envNat env 1 .i8 = bv1.toNat := by simp only [envNat, env, env2_1, hT1]
  have hRun := symTree_verified_of_check (defId := 12) (fuel := 60) (body := Captured.body_12)
    (post := fun v =>
      match Spec.retUintNat? .i8 (.returned ⟨v, ⟨[]⟩⟩) with
      | some res =>
          (bv0.toNat = 0 → bv1.toNat = 91 → res = 1) ∧
          (bv0.toNat = 1 → bv1.toNat = 67 → res = 2) ∧
          (bv0.toNat = 1 → bv1.toNat = 99 → res = 255) ∧
          (bv0.toNat = 2 → bv1.toNat = 68 → res = 3) ∧
          (bv0.toNat = 3 → bv1.toNat = 65 → res = 4) ∧
          (bv0.toNat = 4 → bv1.toNat = 84 → res = 5) ∧
          (bv0.toNat = 5 → bv1.toNat = 65 → res = 6) ∧
          (bv0.toNat = 6 → bv1.toNat = 91 → res = 7) ∧
          (bv0.toNat = 7 → res = 7) ∧
          (bv0.toNat = 255 → res = 255)
      | none => False)
    rfl body12_admitted rfl body12_checks env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk12 at hOk
      cases hU : symValUintConst? .i8 val with
      | none => rw [hU] at hOk; cases hOk
      | some n =>
        rw [hU] at hOk; dsimp only at hOk
        rw [symValUintConst?_sound hU]; dsimp only
        have hEq : ∀ k, hasFact (.natEq 0 .i8 k) fs = true → bv0.toNat = k := fun k hf => by
          have := holds_of_hasFact hFs hf; dsimp only [Fact.holds] at this; rw [hEnv0] at this; exact this
        have hNe : ∀ k, hasFact (.natNe 0 .i8 k) fs = true → bv0.toNat ≠ k := fun k hf => by
          have := holds_of_hasFact hFs hf; dsimp only [Fact.holds] at this; rw [hEnv0] at this; exact this
        have hBEq : ∀ k, hasFact (.natEq 1 .i8 k) fs = true → bv1.toNat = k := fun k hf => by
          have := holds_of_hasFact hFs hf; dsimp only [Fact.holds] at this; rw [hEnv1] at this; exact this
        have hBNe : ∀ k, hasFact (.natNe 1 .i8 k) fs = true → bv1.toNat ≠ k := fun k hf => by
          have := holds_of_hasFact hFs hf; dsimp only [Fact.holds] at this; rw [hEnv1] at this; exact this
        cases h1 : Nat.beq n 1 with
        | true =>
          have hN := Nat.eq_of_beq_eq_true h1; subst hN
          rw [h1] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
          have := hEq 0 hOk.1; have := hBEq 91 hOk.2
          exact ⟨fun _ _ => rfl, fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
            fun _ => (by omega), fun _ => (by omega)⟩
        | false =>
          rw [h1] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
          cases h2 : Nat.beq n 2 with
          | true =>
            have hN := Nat.eq_of_beq_eq_true h2; subst hN
            rw [h2] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
            have := hEq 1 hOk.1; have := hBEq 67 hOk.2
            exact ⟨fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega), fun _ _ => (by omega),
              fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
              fun _ => (by omega), fun _ => (by omega)⟩
          | false =>
            rw [h2] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
            cases h3 : Nat.beq n 3 with
            | true =>
              have hN := Nat.eq_of_beq_eq_true h3; subst hN
              rw [h3] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
              have := hEq 2 hOk.1; have := hBEq 68 hOk.2
              exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl,
                fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                fun _ => (by omega), fun _ => (by omega)⟩
            | false =>
              rw [h3] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
              cases h4 : Nat.beq n 4 with
              | true =>
                have hN := Nat.eq_of_beq_eq_true h4; subst hN
                rw [h4] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
                have := hEq 3 hOk.1; have := hBEq 65 hOk.2
                exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                  fun _ _ => rfl, fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                  fun _ => (by omega), fun _ => (by omega)⟩
              | false =>
                rw [h4] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
                cases h5 : Nat.beq n 5 with
                | true =>
                  have hN := Nat.eq_of_beq_eq_true h5; subst hN
                  rw [h5] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
                  have := hEq 4 hOk.1; have := hBEq 84 hOk.2
                  exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                    fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega), fun _ _ => (by omega),
                    fun _ => (by omega), fun _ => (by omega)⟩
                | false =>
                  rw [h5] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
                  cases h6 : Nat.beq n 6 with
                  | true =>
                    have hN := Nat.eq_of_beq_eq_true h6; subst hN
                    rw [h6] at hOk; simp only [↓reduceIte, Bool.and_eq_true] at hOk
                    have := hEq 5 hOk.1; have := hBEq 65 hOk.2
                    exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                      fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                      fun _ => (by omega), fun _ => (by omega)⟩
                  | false =>
                    rw [h6] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
                    cases h7 : Nat.beq n 7 with
                    | true =>
                      have hN := Nat.eq_of_beq_eq_true h7; subst hN
                      rw [h7] at hOk; simp only [↓reduceIte, Bool.or_eq_true, Bool.and_eq_true] at hOk
                      rcases hOk with ⟨hm, _⟩ | hm
                      · have := hEq 6 hm
                        exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                          fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl,
                          fun _ => rfl, fun _ => (by omega)⟩
                      · have := hEq 7 hm
                        exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                          fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl,
                          fun _ => rfl, fun _ => (by omega)⟩
                    | false =>
                      rw [h7] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
                      cases h255 : Nat.beq n 255 with
                      | false => rw [h255] at hOk; cases hOk
                      | true =>
                        have hN := Nat.eq_of_beq_eq_true h255; subst hN
                        rw [h255] at hOk; simp only [↓reduceIte, Bool.or_eq_true, Bool.and_eq_true] at hOk
                        rcases hOk with ((((((⟨h0, h1'⟩ | ⟨h0, h1'⟩) | ⟨h0, h1'⟩) | ⟨h0, h1'⟩) | ⟨h0, h1'⟩) | ⟨h0, h1'⟩) | ⟨h0, h1'⟩) |
                          ⟨⟨⟨⟨⟨⟨⟨n0, n1⟩, n2⟩, n3⟩, n4⟩, n5⟩, n6⟩, n7⟩
                        · have := hEq 0 h0; have := hBNe 91 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hEq 1 h0; have := hBNe 67 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hEq 2 h0; have := hBNe 68 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hEq 3 h0; have := hBNe 65 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hEq 4 h0; have := hBNe 84 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hEq 5 h0; have := hBNe 65 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hEq 6 h0; have := hBNe 91 h1'
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩
                        · have := hNe 0 n0; have := hNe 1 n1; have := hNe 2 n2; have := hNe 3 n3
                          have := hNe 4 n4; have := hNe 5 n5; have := hNe 6 n6; have := hNe 7 n7
                          exact ⟨fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => rfl, fun _ _ => (by omega),
                            fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega), fun _ _ => (by omega),
                            fun _ => (by omega), fun _ => rfl⟩)
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retUintNat? .i8 (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retUintNat? .i8 (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk13 (sc : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some act =>
      if Nat.beq act 3 || Nat.beq act 4 then
        (!Nat.beq sc 2) && hasFact (.boolEq 4 true) fs
      else if Nat.beq act 1 then true
      else
        (!Nat.beq sc 2) || hasFact (.boolEq 4 false) fs ||
        (hasFact (.boolEq 0 true) fs && hasFact (.boolEq 2 true) fs)

private theorem body13_checks :
    natAllFrom 0 3 (fun sc =>
      checkBodyTree 55 Captured.body_13
        [.conc (.enumVal (enumOf Captured.ty_10) sc),
         .bool (.var 0), .bool (.var 1), .bool (.var 2),
         .bool (.var 3), .bool (.var 4), .bool (.var 5)]
        (leafOk13 sc)) = true := rfl

private theorem body13_admitted : BodyStaticAdmitted Captured.program Captured.body_13 = true :=
  admit_body Captured.body_13 rfl

private theorem body13_spec (args : List Val) :
    ValidEntryArgs Captured.body_13 args →
    let ep := entryProgForBody Captured.program 13
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [scriptVal, isScriptVal, cOpenVal, cCloseVal, sOpenVal, endTagVal, gtVal] =>
          match Spec.enumIdx? scriptVal, Spec.argBool? isScriptVal, Spec.argBool? cOpenVal,
                Spec.argBool? cCloseVal, Spec.argBool? sOpenVal, Spec.argBool? endTagVal,
                Spec.argBool? gtVal, Spec.retEnumIdx? out with
          | some sc, some isScr, some _cOpen, some cClose, some _sOpen, some endTag, some _gt, some act =>
              (sc = 2 → act ≠ 3 ∧ act ≠ 4) ∧
              (sc = 2 → endTag = true → (isScr = false ∨ cClose = false) → act = 1) ∧
              (endTag = false → act ≠ 3 ∧ act ≠ 4)
          | _, _, _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_13, my_append_cons, my_append_nil, my_drop_1, my_take_7] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v5, r6, rfl, hv5, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v6, r7, rfl, hv6, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr7 := checkArgsMatch_nil_iff.mp hM; subst hr7
  obtain ⟨sc, rfl⟩ := unpack_enum hv0
  obtain ⟨isScr, rfl⟩ := unpack_bool hv1
  obtain ⟨cOpen, rfl⟩ := unpack_bool hv2
  obtain ⟨cClose, rfl⟩ := unpack_bool hv3
  obtain ⟨sOpen, rfl⟩ := unpack_bool hv4
  obtain ⟨endTag, rfl⟩ := unpack_bool hv5
  obtain ⟨gt, rfl⟩ := unpack_bool hv6
  let env : SymEnv := env6 (.bool isScr) (.bool cOpen) (.bool cClose) (.bool sOpen) (.bool endTag) (.bool gt)
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_10) sc.val),
      .bool (.var 0), .bool (.var 1), .bool (.var 2),
      .bool (.var 3), .bool (.var 4), .bool (.var 5)] : List SymVal).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_10) sc.val,
       .bool isScr, .bool cOpen, .bool cClose, .bool sOpen, .bool endTag, .bool gt] := rfl
  have hArgsV : ValidEntryArgs Captured.body_13
      (([.conc (.enumVal (enumOf Captured.ty_10) sc.val),
        .bool (.var 0), .bool (.var 1), .bool (.var 2),
        .bool (.var 3), .bool (.var 4), .bool (.var 5)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk := natAllFrom_sound body13_checks (Nat.zero_le sc.val) sc.isLt
  have hEnv0 : envBool env 0 = isScr := rfl
  have hEnv2 : envBool env 2 = cClose := rfl
  have hEnv4 : envBool env 4 = endTag := rfl
  have hRun := symTree_verified_of_check (defId := 13) (fuel := 55) (body := Captured.body_13)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          (sc.val = 2 → act ≠ 3 ∧ act ≠ 4) ∧
          (sc.val = 2 → endTag = true → (isScr = false ∨ cClose = false) → act = 1) ∧
          (endTag = false → act ≠ 3 ∧ act ≠ 4)
      | none => False)
    rfl body13_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk13 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk; dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        cases h34 : (Nat.beq act 3 || Nat.beq act 4) with
        | true =>
          rw [h34] at hOk
          simp only [↓reduceIte, Bool.and_eq_true, Bool.not_eq_true'] at hOk
          have hEndT := holds_of_hasFact hFs hOk.2; dsimp only [Fact.holds] at hEndT; rw [hEnv4] at hEndT
          refine ⟨fun h2 => (by rw [h2] at hOk; cases hOk.1),
            fun h2 _ _ => (by rw [h2] at hOk; cases hOk.1),
            fun hEF => (by rw [hEF] at hEndT; cases hEndT)⟩
        | false =>
          rw [h34] at hOk; simp only [Bool.false_eq_true, ↓reduceIte] at hOk
          have hNot34 : act ≠ 3 ∧ act ≠ 4 := by
            simp only [Bool.or_eq_false_iff] at h34
            exact ⟨fun h => (by rw [h] at h34; cases h34.1), fun h => (by rw [h] at h34; cases h34.2)⟩
          cases h1 : Nat.beq act 1 with
          | true =>
            have hEq1 := Nat.eq_of_beq_eq_true h1; subst hEq1
            exact ⟨fun _ => hNot34, fun _ _ _ => rfl, fun _ => hNot34⟩
          | false =>
            rw [h1] at hOk
            simp only [Bool.false_eq_true, ↓reduceIte, Bool.or_eq_true, Bool.and_eq_true, Bool.not_eq_true'] at hOk
            refine ⟨fun _ => hNot34, fun h2 hET hIC => ?_, fun _ => hNot34⟩
            rcases hOk with (hN2 | hEF) | ⟨hScrT, hCcT⟩
            · rw [h2] at hN2; cases hN2
            · have hf := holds_of_hasFact hFs hEF; dsimp only [Fact.holds] at hf; rw [hEnv4] at hf; rw [hET] at hf; cases hf
            · have hf0 := holds_of_hasFact hFs hScrT; dsimp only [Fact.holds] at hf0; rw [hEnv0] at hf0
              have hf2 := holds_of_hasFact hFs hCcT; dsimp only [Fact.holds] at hf2; rw [hEnv2] at hf2
              rcases hIC with h | h
              · rw [h] at hf0; cases hf0
              · rw [h] at hf2; cases hf2)
  dsimp only [enumOf, Captured.ty_10] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argBool?]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argBool?]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk14 (tag : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValEnum? val with
  | none => false
  | some act =>
      if Nat.beq act 4 then true
      else
        (!Nat.beq tag 2) && (!Nat.beq tag 5) && (!Nat.beq tag 6) &&
        (!Nat.beq tag 8) && (!Nat.beq tag 9) && (!Nat.beq tag 10) &&
        (hasFact (.natLtVar 2 3 .i64) fs || hasFact (.boolEq 4 true) fs) &&
        ((!Nat.beq tag 4) || Nat.beq act 2) &&
        ((!Nat.beq tag 7) || Nat.beq act 2 || hasFact (.boolEq 1 false) fs)

private theorem body14_checks :
    natAllFrom 0 11 (fun tag =>
      checkBodyTree 55 Captured.body_14
        [.conc (.enumVal (enumOf Captured.ty_5) tag),
         .bool (.var 0), .bool (.var 1),
         .scalar (.var 2 .i64 false), .scalar (.var 3 .i64 false), .bool (.var 4)]
        (leafOk14 tag)) = true := rfl

private theorem body14_admitted : BodyStaticAdmitted Captured.program Captured.body_14 = true :=
  admit_body Captured.body_14 rfl

private theorem body14_spec (args : List Val) :
    ValidEntryArgs Captured.body_14 args →
    let ep := entryProgForBody Captured.program 14
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [tagVal, titleVal, rawVal, startVal, limVal, leadVal] =>
          match Spec.enumIdx? tagVal, Spec.argBool? titleVal, Spec.argBool? rawVal,
                Spec.argUintNat? .i64 startVal, Spec.argUintNat? .i64 limVal,
                Spec.argBool? leadVal, Spec.retEnumIdx? out with
          | some tag, some _isTitle, some isRaw, some st, some lim, some lead, some act =>
              ((tag = 2 ∨ tag = 5 ∨ tag = 6 ∨ tag = 8 ∨ tag = 9 ∨ tag = 10) → act = 4) ∧
              (st ≥ lim → lead = false → act = 4) ∧
              (tag = 4 → act = 2 ∨ act = 4) ∧
              (tag = 7 → isRaw = true → act = 2 ∨ act = 4)
          | _, _, _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_14, my_append_cons, my_append_nil, my_drop_1, my_take_6] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v4, r5, rfl, hv4, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v5, r6, rfl, hv5, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr6 := checkArgsMatch_nil_iff.mp hM; subst hr6
  obtain ⟨tag, rfl⟩ := unpack_enum hv0
  obtain ⟨isTitle, rfl⟩ := unpack_bool hv1
  obtain ⟨isRaw, rfl⟩ := unpack_bool hv2
  obtain ⟨bv2, rfl, hT2, _⟩ := unpack_uint hv3
  obtain ⟨bv3, rfl, hT3, _⟩ := unpack_uint hv4
  obtain ⟨lead, rfl⟩ := unpack_bool hv5
  let env : SymEnv := env5 (.bool isTitle) (.bool isRaw) (.scalar ⟨.i64, false, bv2⟩) (.scalar ⟨.i64, false, bv3⟩) (.bool lead)
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_5) tag.val),
      .bool (.var 0), .bool (.var 1),
      .scalar (.var 2 .i64 false), .scalar (.var 3 .i64 false), .bool (.var 4)] : List SymVal).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_5) tag.val, .bool isTitle, .bool isRaw,
       .scalar ⟨.i64, false, bv2⟩, .scalar ⟨.i64, false, bv3⟩, .bool lead] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env5_0, env5_1, env5_2, env5_3, env5_4,
      truncateBitsComp_eq_self hT2, truncateBitsComp_eq_self hT3]
  have hArgsV : ValidEntryArgs Captured.body_14
      (([.conc (.enumVal (enumOf Captured.ty_5) tag.val),
        .bool (.var 0), .bool (.var 1),
        .scalar (.var 2 .i64 false), .scalar (.var 3 .i64 false), .bool (.var 4)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk := natAllFrom_sound body14_checks (Nat.zero_le tag.val) tag.isLt
  have hEnv1 : envBool env 1 = isRaw := rfl
  have hEnv2 : envNat env 2 .i64 = bv2.toNat := by simp only [envNat, env, env5_2, hT2]
  have hEnv3 : envNat env 3 .i64 = bv3.toNat := by simp only [envNat, env, env5_3, hT3]
  have hEnv4 : envBool env 4 = lead := rfl
  have hRun := symTree_verified_of_check (defId := 14) (fuel := 55) (body := Captured.body_14)
    (post := fun v =>
      match Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) with
      | some act =>
          ((tag.val = 2 ∨ tag.val = 5 ∨ tag.val = 6 ∨ tag.val = 8 ∨ tag.val = 9 ∨ tag.val = 10) → act = 4) ∧
          (bv2.toNat ≥ bv3.toNat → lead = false → act = 4) ∧
          (tag.val = 4 → act = 2 ∨ act = 4) ∧
          (tag.val = 7 → isRaw = true → act = 2 ∨ act = 4)
      | none => False)
    rfl body14_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk14 at hOk
      cases hE : symValEnum? val with
      | none => rw [hE] at hOk; cases hOk
      | some act =>
        rw [hE] at hOk; dsimp only at hOk
        obtain ⟨ety, hEv⟩ := symValEnum?_sound hE
        rw [hEv]; dsimp only [Spec.retEnumIdx?]
        cases h4 : Nat.beq act 4 with
        | true =>
          have hEq4 := Nat.eq_of_beq_eq_true h4; subst hEq4
          exact ⟨fun _ => rfl, fun _ _ => rfl, fun _ => .inr rfl, fun _ _ => .inr rfl⟩
        | false =>
          rw [h4] at hOk
          simp only [Bool.false_eq_true, ↓reduceIte, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hOk
          rcases hOk with ⟨⟨⟨⟨⟨⟨⟨⟨h2, h5⟩, h6⟩, h8⟩, h9⟩, h10⟩, hLim⟩, hT4⟩, hT7⟩
          refine ⟨fun h => ?_, fun hGe hLF => ?_, fun h4t => ?_, fun h7t hRT => ?_⟩
          · rcases h with h | h | h | h | h | h
            · rw [h] at h2; cases h2
            · rw [h] at h5; cases h5
            · rw [h] at h6; cases h6
            · rw [h] at h8; cases h8
            · rw [h] at h9; cases h9
            · rw [h] at h10; cases h10
          · rcases hLim with hLt | hLT
            · have hf := holds_of_hasFact hFs hLt; dsimp only [Fact.holds] at hf; rw [hEnv2, hEnv3] at hf; omega
            · have hf := holds_of_hasFact hFs hLT; dsimp only [Fact.holds] at hf; rw [hEnv4] at hf; rw [hLF] at hf; cases hf
          · rcases hT4 with hN4 | hA2
            · rw [h4t] at hN4; cases hN4
            · exact .inl (Nat.eq_of_beq_eq_true hA2)
          · rcases hT7 with (hN7 | hA2) | hRF
            · rw [h7t] at hN7; cases hN7
            · exact .inl (Nat.eq_of_beq_eq_true hA2)
            · have hf := holds_of_hasFact hFs hRF; dsimp only [Fact.holds] at hf; rw [hEnv1] at hf; rw [hRT] at hf; cases hf)
  dsimp only [enumOf, Captured.ty_5] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argBool?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argBool?, Spec.argUintNat?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retEnumIdx? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

private noncomputable def leafOk15 (tag : Nat) (fs : List Fact) (val : SymVal) : Bool :=
  match symValBool? val with
  | some true => true
  | some false =>
      (!Nat.beq tag 0) && (!Nat.beq tag 1) && (!Nat.beq tag 2) && (!Nat.beq tag 9) &&
      (hasFact (.natLtVar 0 1 .i64) fs || hasFact (.boolEq 2 true) fs)
  | none => false

private theorem body15_checks :
    natAllFrom 0 11 (fun tag =>
      checkBodyTree 35 Captured.body_15
        [.conc (.enumVal (enumOf Captured.ty_5) tag),
         .scalar (.var 0 .i64 false), .scalar (.var 1 .i64 false), .bool (.var 2)]
        (leafOk15 tag)) = true := rfl

private theorem body15_admitted : BodyStaticAdmitted Captured.program Captured.body_15 = true :=
  admit_body Captured.body_15 rfl

private theorem body15_spec (args : List Val) :
    ValidEntryArgs Captured.body_15 args →
    let ep := entryProgForBody Captured.program 15
    let q : Query := { args := args }
    let post : TerminalOut → Prop := fun out =>
      match args with
      | [tagVal, startVal, limVal, leadVal] =>
          match Spec.enumIdx? tagVal, Spec.argUintNat? .i64 startVal,
                Spec.argUintNat? .i64 limVal, Spec.argBool? leadVal, Spec.retBool? out with
          | some tag, some st, some lim, some lead, some res =>
              ((tag = 0 ∨ tag = 1 ∨ tag = 2 ∨ tag = 9) → res = true) ∧
              (st ≥ lim → lead = false → res = true)
          | _, _, _, _, _ => False
      | _ => False
    WellFormed ep q ∧ SatisfiesPost ep q post ∧ (¬ Diverges ep q) ∧
      ∃ out, Behavior ep q out ∧ post out := by
  intro hValid
  have hM := hValid
  unfold ValidEntryArgs at hM
  simp only [Captured.body_15, my_append_cons, my_append_nil, my_drop_1, my_take_4] at hM
  obtain ⟨v0, r1, rfl, hv0, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v1, r2, rfl, hv1, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v2, r3, rfl, hv2, hM⟩ := checkArgsMatch_cons_iff.mp hM
  obtain ⟨v3, r4, rfl, hv3, hM⟩ := checkArgsMatch_cons_iff.mp hM
  have hr4 := checkArgsMatch_nil_iff.mp hM; subst hr4
  obtain ⟨tag, rfl⟩ := unpack_enum hv0
  obtain ⟨bv0, rfl, hT0, _⟩ := unpack_uint hv1
  obtain ⟨bv1, rfl, hT1, _⟩ := unpack_uint hv2
  obtain ⟨lead, rfl⟩ := unpack_bool hv3
  let env : SymEnv := env3 (.scalar ⟨.i64, false, bv0⟩) (.scalar ⟨.i64, false, bv1⟩) (.bool lead)
  have hArgEq : ([.conc (.enumVal (enumOf Captured.ty_5) tag.val),
      .scalar (.var 0 .i64 false), .scalar (.var 1 .i64 false), .bool (.var 2)] : List SymVal).map (SymVal.eval env) =
      [.enumVal (enumOf Captured.ty_5) tag.val,
       .scalar ⟨.i64, false, bv0⟩, .scalar ⟨.i64, false, bv1⟩, .bool lead] := by
    simp only [my_map_nil, my_map_cons, SymVal.eval, SymScalar.eval, SymBool.eval, env, env3_0, env3_1, env3_2,
      truncateBitsComp_eq_self hT0, truncateBitsComp_eq_self hT1]
  have hArgsV : ValidEntryArgs Captured.body_15
      (([.conc (.enumVal (enumOf Captured.ty_5) tag.val),
        .scalar (.var 0 .i64 false), .scalar (.var 1 .i64 false), .bool (.var 2)] : List SymVal).map (SymVal.eval env)) := by
    rw [hArgEq]; exact hValid
  have hChk := natAllFrom_sound body15_checks (Nat.zero_le tag.val) tag.isLt
  have hEnv0 : envNat env 0 .i64 = bv0.toNat := by simp only [envNat, env, env3_0, hT0]
  have hEnv1 : envNat env 1 .i64 = bv1.toNat := by simp only [envNat, env, env3_1, hT1]
  have hEnv2 : envBool env 2 = lead := rfl
  have hRun := symTree_verified_of_check (defId := 15) (fuel := 35) (body := Captured.body_15)
    (post := fun v =>
      match Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) with
      | some res =>
          ((tag.val = 0 ∨ tag.val = 1 ∨ tag.val = 2 ∨ tag.val = 9) → res = true) ∧
          (bv0.toNat ≥ bv1.toNat → lead = false → res = true)
      | none => False)
    rfl body15_admitted rfl hChk env hArgsV (by
      intro fs val hFs hOk
      unfold leafOk15 at hOk
      cases hB : symValBool? val with
      | none => rw [hB] at hOk; cases hOk
      | some res =>
        rw [hB] at hOk; rw [symValBool?_sound hB]; dsimp only [Spec.retBool?]
        cases res with
        | true => exact ⟨fun _ => rfl, fun _ _ => rfl⟩
        | false =>
          simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hOk
          rcases hOk with ⟨⟨⟨⟨h0, h1⟩, h2⟩, h9⟩, hLim⟩
          refine ⟨fun h => ?_, fun hGe hLF => ?_⟩
          · rcases h with h | h | h | h
            · rw [h] at h0; cases h0
            · rw [h] at h1; cases h1
            · rw [h] at h2; cases h2
            · rw [h] at h9; cases h9
          · rcases hLim with hLt | hLT
            · have hf := holds_of_hasFact hFs hLt; dsimp only [Fact.holds] at hf; rw [hEnv0, hEnv1] at hf; omega
            · have hf := holds_of_hasFact hFs hLT; dsimp only [Fact.holds] at hf; rw [hEnv2] at hf; rw [hLF] at hf; cases hf)
  dsimp only [enumOf, Captured.ty_5] at hArgEq hRun
  rw [hArgEq] at hRun
  obtain ⟨hWf, hNDiv, hSat, v, hBeh, hPostV⟩ := hRun
  refine ⟨hWf, ⟨hWf, fun o ho => ?_⟩, hNDiv, .returned ⟨v, ⟨[]⟩⟩, hBeh, ?_⟩
  · obtain ⟨v', rfl, hv'⟩ := hSat.2 o ho
    simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v', ⟨[]⟩⟩) <;> (rw [hR] at hv'; exact hv')
  · simp only [Spec.enumIdx?, Spec.argUintNat?, Spec.argBool?, IntWidth.beq, ↓reduceIte]
    cases hR : Spec.retBool? (.returned ⟨v, ⟨[]⟩⟩) <;> (rw [hR] at hPostV; exact hPostV)

/-! ## 8. Top-Level Unit Verification Theorem -/

private theorem bodies_unique_ids :
    bodiesHaveUniqueIdentities Captured.program.bodies = true := rfl

private theorem all_bodies_verified :
    BodiesVerified Captured.program Spec.specs 0 Captured.program.bodies :=
  ⟨⟨rfl, body0_admitted, fun args hV _ => (body0_spec args hV).1⟩,
   ⟨rfl, body1_admitted, fun args hV _ => (body1_spec args hV).1⟩,
   ⟨rfl, body2_admitted, fun args hV _ => (body2_spec args hV).1⟩,
   ⟨rfl, body3_admitted, fun args hV _ => (body3_spec args hV).1⟩,
   ⟨rfl, body4_admitted, fun args hV _ => (body4_spec args hV).1⟩,
   ⟨rfl, body5_admitted, fun args hV _ => (body5_spec args hV).1⟩,
   ⟨rfl, body6_admitted, fun args hV _ => (body6_spec args hV).1⟩,
   ⟨rfl, body7_admitted, fun args hV _ => (body7_spec args hV).1⟩,
   ⟨rfl, body8_admitted, fun args hV _ => (body8_spec args hV).1⟩,
   ⟨rfl, body9_admitted, fun args hV _ => (body9_spec args hV).1⟩,
   ⟨rfl, body10_admitted, fun args hV _ => (body10_spec args hV).1⟩,
   ⟨rfl, body11_admitted, fun args hV _ => (body11_spec args hV).1⟩,
   ⟨rfl, body12_admitted, fun args hV _ => (body12_spec args hV).1⟩,
   ⟨rfl, body13_admitted, fun args hV _ => (body13_spec args hV).1⟩,
   ⟨rfl, body14_admitted, fun args hV _ => (body14_spec args hV).1⟩,
   ⟨rfl, body15_admitted, fun args hV _ => (body15_spec args hV).1⟩,
   trivial⟩

public theorem verify : Expected.claim := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, bodies_unique_ids, ?_, ?_⟩
  · intro defId body hGet
    have hBv := bodiesVerified_getElem all_bodies_verified defId body hGet
    rw [Nat.zero_add] at hBv
    exact hBv
  · exact
      ⟨⟨rfl, fun args hV => let h := body0_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body1_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body2_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body3_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body4_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body5_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body6_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body7_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body8_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body9_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body10_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body11_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body12_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body13_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body14_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩,
       ⟨rfl, fun args hV => let h := body15_spec args hV; ⟨h.2.1, h.2.2.1, h.2.2.2⟩⟩⟩

end Proof
