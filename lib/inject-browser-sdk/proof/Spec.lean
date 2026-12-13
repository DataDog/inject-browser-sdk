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

/-! # Formal Specification of the Unified HTML Head Parser FSM (`fsm.rs`)

Specifies total safety (`Specs.safety := fun _ _ => True` — zero UB, zero panics,
zero overflow, zero divergence across all valid inputs to all 16 functions) plus
concrete HTML tokenizer safety, injection-placement safety, charset-prescan
safety, and the one-byte transition laws needed to skip runs in quotes and comments.
-/

/-- Extract a fieldless enum variant index from a MIR value. -/
def enumIdx? : Val → Option Nat
  | .enumVal _ idx => some idx
  | _ => none

/-- Extract a `Bool` from a MIR terminal return outcome. -/
def retBool? : TerminalOut → Option Bool
  | .returned ⟨.bool b, _⟩ => some b
  | _ => none

/-- Extract a fieldless enum variant index from a MIR terminal return outcome. -/
def retEnumIdx? : TerminalOut → Option Nat
  | .returned ⟨.enumVal _ idx, _⟩ => some idx
  | _ => none

/-- Extract an unsigned integer's natural value from a MIR terminal return outcome. -/
noncomputable def retUintNat? (w : IntWidth) : TerminalOut → Option Nat
  | .returned ⟨.scalar ⟨w', false, bv⟩, _⟩ =>
      if IntWidth.beq w w' then some bv.toNat else none
  | _ => none

/-- Extract an unsigned integer's natural value from a MIR argument value. -/
noncomputable def argUintNat? (w : IntWidth) : Val → Option Nat
  | .scalar ⟨w', false, bv⟩ =>
      if IntWidth.beq w w' then some bv.toNat else none
  | _ => none

/-- Extract a `Bool` from a MIR argument value. -/
def argBool? : Val → Option Bool
  | .bool b => some b
  | _ => none

/-- Whether a `Context` discriminant is forbidden for any injection
(`Comment = 2`, `BogusComment = 3`, `RawText = 4`, `Plaintext = 5`). -/
def isForbiddenContext (ctx : Nat) : Prop :=
  ctx = 2 ∨ ctx = 3 ∨ ctx = 4 ∨ ctx = 5

/-- Whether a `Phase` discriminant is terminal (`Found = 2`, `Stopped = 3`). -/
def isTerminalPhase (phase : Nat) : Prop :=
  phase = 2 ∨ phase = 3

/-- Whether an `InjectionAction` discriminant injects the snippet
(`InjectBefore = 2`, `InjectAfter = 3`). -/
def isInjectingAction (act : Nat) : Prop :=
  act = 2 ∨ act = 3

/-- Helper asserting body `idx` exists with `expectedIdent`, terminates cleanly
on all valid inputs, and satisfies `post args out`. -/
noncomputable def bodySatisfies (p : Program) (idx : Nat) (expectedIdent : String)
    (post : List Val → TerminalOut → Prop) : Prop :=
  match Trusted.MirSemantics.getElem? p.bodies idx with
  | none => False
  | some body =>
      body.identity = expectedIdent ∧
      ∀ (args : List Val),
        ValidEntryArgs body args →
        let entry := entryProgForBody p idx
        let q : Query := { args := args }
        SatisfiesPost entry q (post args) ∧
        (¬ Diverges entry q) ∧
        ∃ out, Behavior entry q out ∧ post args out

/-! ## 1. Tag Closing & Quoted-Attribute `memchr` Skip-Equivalence -/

/-- `tag_closes_on`:
- `QuotedDouble (6)` and `QuotedSingle (7)` NEVER close on any byte (including `>`).
- No byte other than `>` (`62`) ever closes a tag.
- Every non-quoted position closes on `>` (`62`). -/
noncomputable def specTagClosesOn (p : Program) : Prop :=
  bodySatisfies p 0 "rust-path-v1::tag_closes_on" fun args out =>
    match args with
    | [posVal, byteVal] =>
        match enumIdx? posVal, argUintNat? .i8 byteVal, retBool? out with
        | some pos, some b, some res =>
            ((pos = 6 ∨ pos = 7) → res = false) ∧
            (b ≠ 62 → res = false) ∧
            (pos ≠ 6 → pos ≠ 7 → b = 62 → res = true)
        | _, _, _ => False
    | _ => False

/-- `step_tag_position` (`memchr` skip-equivalence for quoted attribute values):
- `QuotedDouble (6)` stays `QuotedDouble (6)` on every byte `≠ '"'` (`34`),
  and transitions to `BeforeAttributeName (1)` on `'"'`.
- `QuotedSingle (7)` stays `QuotedSingle (7)` on every byte `≠ '\''` (`39`),
  and transitions to `BeforeAttributeName (1)` on `'\''`. -/
noncomputable def specStepTagPosition (p : Program) : Prop :=
  bodySatisfies p 1 "rust-path-v1::step_tag_position" fun args out =>
    match args with
    | [posVal, byteVal] =>
        match enumIdx? posVal, argUintNat? .i8 byteVal, retEnumIdx? out with
        | some pos, some b, some next =>
            (pos = 6 → b ≠ 34 → next = 6) ∧
            (pos = 6 → b = 34 → next = 1) ∧
            (pos = 7 → b ≠ 39 → next = 7) ∧
            (pos = 7 → b = 39 → next = 1)
        | _, _, _ => False
    | _ => False

/-! ## 2. HTML Comment Termination & `memchr3` Skip-Equivalence -/

/-- `comment_closes_on`:
- No byte other than `>` (`62`) ever closes a comment.
- `Text (2)` and `Dash1 (3)` NEVER close on any byte.
- `OpenDash2 (0)`, `OpenDash3 (1)`, `Dash2 (4)`, `Dash2Bang (5)` close on `>` (`62`). -/
noncomputable def specCommentClosesOn (p : Program) : Prop :=
  bodySatisfies p 2 "rust-path-v1::comment_closes_on" fun args out =>
    match args with
    | [stVal, byteVal] =>
        match enumIdx? stVal, argUintNat? .i8 byteVal, retBool? out with
        | some st, some b, some res =>
            (b ≠ 62 → res = false) ∧
            ((st = 2 ∨ st = 3) → res = false) ∧
            ((st = 0 ∨ st = 1 ∨ st = 4 ∨ st = 5) → b = 62 → res = true)
        | _, _, _ => False
    | _ => False

/-- `step_comment`:
- `memchr3(b'-', b'!', b'>')` skip-equivalence: for every `CommentState` and every
  byte `b ∉ {'-' (45), '!' (33), '>' (62)}`, transitions directly to `Text (2)`.
- `<!--!>` and `<!---!>` immunity: `OpenDash2 (0)` and `OpenDash3 (1)` on `'!'` (`33`)
  transition to `Text (2)` (not `Dash2Bang`), so a following `>` cannot close. -/
noncomputable def specStepComment (p : Program) : Prop :=
  bodySatisfies p 3 "rust-path-v1::step_comment" fun args out =>
    match args with
    | [stVal, byteVal] =>
        match enumIdx? stVal, argUintNat? .i8 byteVal, retEnumIdx? out with
        | some st, some b, some next =>
            (b ≠ 45 → b ≠ 33 → b ≠ 62 → next = 2) ∧
            ((st = 0 ∨ st = 1) → b = 33 → next = 2) ∧
            (st = 4 → b = 33 → next = 5)
        | _, _, _ => False
    | _ => False

/-! ## 3. Saturating `<template>` Nesting Depth -/

/-- `next_template_depth`:
- Opening (`true`): saturating increment (`min (d + 1) (2^32 - 1)`), never wraps to `0`.
- Closing (`false`): saturating decrement (`d - 1` if `d > 0`, else `0`), never underflows. -/
noncomputable def specNextTemplateDepth (p : Program) : Prop :=
  bodySatisfies p 4 "rust-path-v1::next_template_depth" fun args out =>
    match args with
    | [depthVal, openVal] =>
        match argUintNat? .i32 depthVal, argBool? openVal, retUintNat? .i32 out with
        | some d, some isOpen, some res =>
            (isOpen = true → d < 4294967295 → res = d + 1) ∧
            (isOpen = true → d = 4294967295 → res = 4294967295) ∧
            (isOpen = true → res > 0) ∧
            (isOpen = false → d > 0 → res = d - 1) ∧
            (isOpen = false → d = 0 → res = 0)
        | _, _, _ => False
    | _ => False

/-! ## 4. Injection Policy Gates ("Never Inject in the Wrong Place") -/

/-- `decide_start_tag_name`:
- Never injects outside `Context::Tag (1)` (in particular never in Comment/BogusComment/RawText/Plaintext).
- Never injects when `template_depth > 0`, `amp = true`, or `phase ∈ {Found, Stopped}`.
- In `BodyRecovery (1)`, only injects before `Html (0)` or `Body (2)`, and stops on `Foreign (5)` / `Frameset (6)`.
- In `SearchingHead (0)`, never injects on `Html (0)`, `Head (1)`, `Meta (3)`, `Template (4)`, `HeadAllowed (7)`,
  and never injects on non-`Body` tags when `strong_evidence = false`. -/
noncomputable def specDecideStartTagName (p : Program) : Prop :=
  bodySatisfies p 5 "rust-path-v1::decide_start_tag_name" fun args out =>
    match args with
    | [phaseVal, ctxVal, depthVal, ampVal, evVal, tagVal] =>
        match enumIdx? phaseVal, enumIdx? ctxVal, argUintNat? .i32 depthVal,
              argBool? ampVal, argBool? evVal, enumIdx? tagVal, retEnumIdx? out with
        | some phase, some ctx, some depth, some amp, some ev, some tag, some act =>
            (ctx ≠ 1 → ¬ isInjectingAction act) ∧
            (isForbiddenContext ctx → ¬ isInjectingAction act) ∧
            (depth > 0 → ¬ isInjectingAction act) ∧
            (amp = true → ¬ isInjectingAction act) ∧
            (isTerminalPhase phase → ¬ isInjectingAction act) ∧
            (phase = 1 → isInjectingAction act → (tag = 0 ∨ tag = 2)) ∧
            (ctx = 1 → depth = 0 → amp = false → phase = 1 → (tag = 5 ∨ tag = 6) → act = 4) ∧
            (phase = 0 → (tag = 0 ∨ tag = 1 ∨ tag = 3 ∨ tag = 4 ∨ tag = 7) → ¬ isInjectingAction act) ∧
            (phase = 0 → ev = false → tag ≠ 2 → ¬ isInjectingAction act) ∧
            (act ≠ 3)
        | _, _, _, _, _, _, _ => False
    | _ => False

/-- `decide_start_tag_end`:
- Never injects outside `Context::Tag (1)`, when `template_depth > 0`, `amp = true`, or `phase ≠ SearchingHead (0)`.
- Only returns `InjectAfter (3)` when `strategy = HeadOpenTag (1) ∧ phase = SearchingHead (0) ∧ ctx = Tag (1) ∧ depth = 0 ∧ amp = false ∧ tag = Head (1)`.
- Never returns `InjectBefore (2)`.
- Stops on AMP `<html>` (`html_is_amp = true`) and on non-self-closing foreign root (`<svg>`/`<math>`) inside `<template>`. -/
noncomputable def specDecideStartTagEnd (p : Program) : Prop :=
  bodySatisfies p 6 "rust-path-v1::decide_start_tag_end" fun args out =>
    match args with
    | [stratVal, phaseVal, ctxVal, depthVal, ampVal, htmlAmpVal, scVal, tagVal] =>
        match enumIdx? stratVal, enumIdx? phaseVal, enumIdx? ctxVal,
              argUintNat? .i32 depthVal, argBool? ampVal, argBool? htmlAmpVal,
              argBool? scVal, enumIdx? tagVal, retEnumIdx? out with
        | some strat, some phase, some ctx, some depth, some amp, some htmlAmp, some sc, some tag, some act =>
            (act ≠ 2) ∧
            (ctx ≠ 1 → ¬ isInjectingAction act) ∧
            (isForbiddenContext ctx → ¬ isInjectingAction act) ∧
            (depth > 0 → ¬ isInjectingAction act) ∧
            (amp = true → ¬ isInjectingAction act) ∧
            (isTerminalPhase phase → ¬ isInjectingAction act) ∧
            (act = 3 → strat = 1 ∧ phase = 0 ∧ ctx = 1 ∧ depth = 0 ∧ amp = false ∧ tag = 1) ∧
            (ctx = 1 → amp = false → phase = 0 → depth = 0 → tag = 0 → htmlAmp = true → act = 4) ∧
            (ctx = 1 → amp = false → (phase = 0 ∨ phase = 1) → depth > 0 → tag = 5 → sc = false → act = 4)
        | _, _, _, _, _, _, _, _, _ => False
    | _ => False

/-- `decide_end_tag`:
- Never injects outside `Context::Tag (1)`, when `template_depth > 0`, `amp = true`, or `phase ≠ SearchingHead (0)`.
- Never returns `InjectAfter (3)`.
- Only injects on head-closing end tags (`Head = 1`, `Body = 2`, `Html = 0`, `Br = 9`).
- For `Body`/`Html`/`Br` (and `Head` under `HeadOpenTag`), never injects without `strong_evidence = true`. -/
noncomputable def specDecideEndTag (p : Program) : Prop :=
  bodySatisfies p 7 "rust-path-v1::decide_end_tag" fun args out =>
    match args with
    | [stratVal, phaseVal, ctxVal, depthVal, ampVal, evVal, tagVal] =>
        match enumIdx? stratVal, enumIdx? phaseVal, enumIdx? ctxVal,
              argUintNat? .i32 depthVal, argBool? ampVal, argBool? evVal,
              enumIdx? tagVal, retEnumIdx? out with
        | some strat, some phase, some ctx, some depth, some amp, some ev, some tag, some act =>
            (act ≠ 3) ∧
            (ctx ≠ 1 → ¬ isInjectingAction act) ∧
            (isForbiddenContext ctx → ¬ isInjectingAction act) ∧
            (depth > 0 → ¬ isInjectingAction act) ∧
            (amp = true → ¬ isInjectingAction act) ∧
            (phase ≠ 0 → ¬ isInjectingAction act) ∧
            (isInjectingAction act → (tag = 0 ∨ tag = 1 ∨ tag = 2 ∨ tag = 9)) ∧
            (isInjectingAction act → ev = false → (strat = 0 ∧ tag = 1))
        | _, _, _, _, _, _, _, _ => False
    | _ => False

/-- `decide_non_whitespace_text`:
- Only injects in `Context::Data (0)`, `Phase::SearchingHead (0)`, `template_depth = 0`, `amp = false`, `strong_evidence = true`.
- Never injects in any forbidden context, template, AMP, terminal/body-recovery phase, or without strong evidence. -/
noncomputable def specDecideNonWhitespaceText (p : Program) : Prop :=
  bodySatisfies p 8 "rust-path-v1::decide_non_whitespace_text" fun args out =>
    match args with
    | [phaseVal, ctxVal, depthVal, ampVal, evVal] =>
        match enumIdx? phaseVal, enumIdx? ctxVal, argUintNat? .i32 depthVal,
              argBool? ampVal, argBool? evVal, retEnumIdx? out with
        | some phase, some ctx, some depth, some amp, some ev, some act =>
            (act ≠ 3) ∧
            (isForbiddenContext ctx → ¬ isInjectingAction act) ∧
            (isInjectingAction act →
              phase = 0 ∧ ctx = 0 ∧ depth = 0 ∧ amp = false ∧ ev = true)
        | _, _, _, _, _, _ => False
    | _ => False

/-- `can_inject_at_eof`:
- Returns `true` if and only if `phase = SearchingHead (0) ∧ context = Data (0) ∧ template_depth = 0 ∧ amp = false ∧ strong_evidence = true`. -/
noncomputable def specCanInjectAtEof (p : Program) : Prop :=
  bodySatisfies p 9 "rust-path-v1::can_inject_at_eof" fun args out =>
    match args with
    | [phaseVal, ctxVal, depthVal, ampVal, evVal] =>
        match enumIdx? phaseVal, enumIdx? ctxVal, argUintNat? .i32 depthVal,
              argBool? ampVal, argBool? evVal, retBool? out with
        | some phase, some ctx, some depth, some amp, some ev, some res =>
            (res = true ↔
              phase = 0 ∧ ctx = 0 ∧ depth = 0 ∧ amp = false ∧ ev = true)
        | _, _, _, _, _, _ => False
    | _ => False

/-! ## 5. Charset Prescan Window Safety Gate -/

/-- `check_charset_safety`:
- Never returns `Safe (0)` when `point < limit ∧ declared_before = false ∧ (window_complete = false ∨ declared_after = true)`.
- Specifically returns `NeedMore (1)` when window is incomplete, `Decline (2)` when an unguarded encoding declaration follows, and `Safe (0)` otherwise. -/
noncomputable def specCheckCharsetSafety (p : Program) : Prop :=
  bodySatisfies p 10 "rust-path-v1::check_charset_safety" fun args out =>
    match args with
    | [pointVal, limitVal, beforeVal, afterVal, completeVal] =>
        match argUintNat? .i64 pointVal, argUintNat? .i64 limitVal,
              argBool? beforeVal, argBool? afterVal, argBool? completeVal, retEnumIdx? out with
        | some pt, some lim, some bef, some aft, some comp, some verdict =>
            (pt < lim → bef = false → comp = false → verdict = 1) ∧
            (pt < lim → bef = false → comp = true → aft = true → verdict = 2) ∧
            (pt < lim → bef = false → (comp = false ∨ aft = true) → verdict ≠ 0) ∧
            ((pt ≥ lim ∨ bef = true) → verdict = 0)
        | _, _, _, _, _, _ => False
    | _ => False

/-! ## 6. Markup Declaration Opener, CDATA Prefix, Raw-Text Script Escaping & Head Walk -/

/-- `step_markup_decl_open`:
- Enters `EnterComment (1)` iff `dashes ≠ 0 ∧ byte = '-' (45)`.
- Closes immediately (`CloseEmpty = 2`) on `'>' (62)`.
- Enters `EnterDeclaration (3)` on `dashes = 0 ∧ byte ≠ '-' ∧ byte ≠ '>'`. -/
noncomputable def specStepMarkupDeclOpen (p : Program) : Prop :=
  bodySatisfies p 11 "rust-path-v1::step_markup_decl_open" fun args out =>
    match args with
    | [dashVal, byteVal] =>
        match argUintNat? .i8 dashVal, argUintNat? .i8 byteVal, retEnumIdx? out with
        | some d, some b, some act =>
            (act = 1 ↔ d ≠ 0 ∧ b = 45) ∧
            (b = 62 → act = 2) ∧
            (d = 0 → b ≠ 45 → b ≠ 62 → act = 3)
        | _, _, _ => False
    | _ => False

/-- `step_cdata_prefix`:
- Exact case-sensitive progression along `[CDATA[` (`91, 67, 68, 65, 84, 65, 91`).
- `7` (matched) and `255` (mismatched) are absorbing; lowercase `'c'` (`99`) at index 1 fails (`255`). -/
noncomputable def specStepCdataPrefix (p : Program) : Prop :=
  bodySatisfies p 12 "rust-path-v1::step_cdata_prefix" fun args out =>
    match args with
    | [mVal, byteVal] =>
        match argUintNat? .i8 mVal, argUintNat? .i8 byteVal, retUintNat? .i8 out with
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

/-- `step_raw_text_state`:
- Double-escaped `<script>` (`script = 2`) NEVER exits raw-text (`CloseImmediate = 3` or `EnterClosingTag = 4`) on any combination of flags.
- Inside double-escaped `<script>`, a matching `</script>` without `-->` drops back to `StayEscaped (1)`. -/
noncomputable def specStepRawTextState (p : Program) : Prop :=
  bodySatisfies p 13 "rust-path-v1::step_raw_text_state" fun args out =>
    match args with
    | [scriptVal, isScriptVal, cOpenVal, cCloseVal, sOpenVal, endTagVal, gtVal] =>
        match enumIdx? scriptVal, argBool? isScriptVal, argBool? cOpenVal,
              argBool? cCloseVal, argBool? sOpenVal, argBool? endTagVal,
              argBool? gtVal, retEnumIdx? out with
        | some sc, some isScr, some _cOpen, some cClose, some _sOpen, some endTag, some _gt, some act =>
            (sc = 2 → act ≠ 3 ∧ act ≠ 4) ∧
            (sc = 2 → endTag = true → (isScr = false ∨ cClose = false) → act = 1) ∧
            (endTag = false → act ≠ 3 ∧ act ≠ 4)
        | _, _, _, _, _, _, _, _ => False
    | _ => False

/-- `decide_head_walk_start_tag`:
- Body/foreign/frameset/plaintext/br/other tags (`2, 5, 6, 8, 9, 10`) ALWAYS stop the head walk (`Stop = 4`).
- Past the limit once `!leading` (`start ≥ limit ∧ leading = false`), ALWAYS stops (`Stop = 4`).
- `<template>` (`4`) and raw-text head elements (`7` with `is_raw_text = true`) NEVER continue as void tags (`ContinueNonLeading = 3`). -/
noncomputable def specDecideHeadWalkStartTag (p : Program) : Prop :=
  bodySatisfies p 14 "rust-path-v1::decide_head_walk_start_tag" fun args out =>
    match args with
    | [tagVal, titleVal, rawVal, startVal, limVal, leadVal] =>
        match enumIdx? tagVal, argBool? titleVal, argBool? rawVal,
              argUintNat? .i64 startVal, argUintNat? .i64 limVal,
              argBool? leadVal, retEnumIdx? out with
        | some tag, some _isTitle, some isRaw, some st, some lim, some lead, some act =>
            ((tag = 2 ∨ tag = 5 ∨ tag = 6 ∨ tag = 8 ∨ tag = 9 ∨ tag = 10) → act = 4) ∧
            (st ≥ lim → lead = false → act = 4) ∧
            (tag = 4 → act = 2 ∨ act = 4) ∧
            (tag = 7 → isRaw = true → act = 2 ∨ act = 4)
        | _, _, _, _, _, _, _ => False
    | _ => False

/-- `decide_head_walk_end_tag`:
- `</head> (1)`, `</body> (2)`, `</html> (0)`, `</br> (9)` ALWAYS stop the head walk (`true`).
- Past the limit once `!leading` (`start ≥ limit ∧ leading = false`), ALWAYS stops (`true`). -/
noncomputable def specDecideHeadWalkEndTag (p : Program) : Prop :=
  bodySatisfies p 15 "rust-path-v1::decide_head_walk_end_tag" fun args out =>
    match args with
    | [tagVal, startVal, limVal, leadVal] =>
        match enumIdx? tagVal, argUintNat? .i64 startVal, argUintNat? .i64 limVal,
              argBool? leadVal, retBool? out with
        | some tag, some st, some lim, some lead, some res =>
            ((tag = 0 ∨ tag = 1 ∨ tag = 2 ∨ tag = 9) → res = true) ∧
            (st ≥ lim → lead = false → res = true)
        | _, _, _, _, _ => False
    | _ => False

/-- Complete functional & safety specification of `html_head_fsm`. -/
noncomputable def property (p : Program) : Prop :=
  specTagClosesOn p ∧
  specStepTagPosition p ∧
  specCommentClosesOn p ∧
  specStepComment p ∧
  specNextTemplateDepth p ∧
  specDecideStartTagName p ∧
  specDecideStartTagEnd p ∧
  specDecideEndTag p ∧
  specDecideNonWhitespaceText p ∧
  specCanInjectAtEof p ∧
  specCheckCharsetSafety p ∧
  specStepMarkupDeclOpen p ∧
  specStepCdataPrefix p ∧
  specStepRawTextState p ∧
  specDecideHeadWalkStartTag p ∧
  specDecideHeadWalkEndTag p

/-- Top-level Anneal specification bundle:
- `safety`: unconditional (`True`) — all 16 functions must be UB/panic/overflow-free on every valid typed input.
- `property`: all 16 behavioral safety & `memchr` skip-equivalence invariants above. -/
noncomputable def specs : Specs := ⟨fun _ _ => True, property⟩

end Spec

end
