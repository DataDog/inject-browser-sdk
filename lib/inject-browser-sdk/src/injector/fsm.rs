// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Pure, zero-dependency scalar state machines and injection safety gates for the unified HTML
//! head parser.
//!
//! Every injection decision made by the streaming parser passes through the gates defined here,
//! ensuring the parser never injects inside comments, attribute values, raw text, templates,
//! plaintext, foreign content, framesets, AMP documents, without HTML evidence, more than once, or
//! before an unguarded character encoding declaration in the prescan window.

/// Injection strategy selector.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Strategy {
    /// Inject right before `</head>` (or where the browser closes the head implicitly).
    HeadCloseTag,
    /// Inject as early as possible within `<head>`.
    HeadOpenTag,
}

/// Tokenizer position within an HTML start or end tag, following the WHATWG HTML tokenizer states
/// (<https://html.spec.whatwg.org/multipage/parsing.html#tag-name-state>).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TagPosition {
    TagName,
    BeforeAttributeName,
    AttributeName,
    AfterAttributeName,
    BeforeAttributeValue,
    UnquotedAttributeValue,
    QuotedDouble,
    QuotedSingle,
    /// Just past a `/` outside an attribute value, where `>` ends the tag as self-closing and any
    /// other non-whitespace byte starts an attribute.
    SelfClosing,
}

/// Whether `byte` closes a tag currently at `position`.
///
/// A `>` inside a quoted attribute value (`"..."` or `'...'`) never closes the tag.
#[inline(always)]
pub fn tag_closes_on(position: TagPosition, byte: u8) -> bool {
    return byte == b'>'
        && !matches!(
            position,
            TagPosition::QuotedDouble | TagPosition::QuotedSingle
        );
}

/// Advances a tag's tokenizer position on a non-closing `byte` (caller checks [`tag_closes_on`]
/// first).
#[inline(always)]
pub fn step_tag_position(position: TagPosition, byte: u8) -> TagPosition {
    use TagPosition::*;
    return match (position, byte) {
        (QuotedDouble, b'"') | (QuotedSingle, b'\'') => BeforeAttributeName,
        (QuotedDouble | QuotedSingle, _) => position,
        (UnquotedAttributeValue, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') => BeforeAttributeName,
        (UnquotedAttributeValue, _) => UnquotedAttributeValue,
        (TagName, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') => BeforeAttributeName,
        (TagName, b'/') => SelfClosing,
        (TagName, _) => TagName,
        (BeforeAttributeName | SelfClosing, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') => {
            BeforeAttributeName
        }
        (BeforeAttributeName | SelfClosing, b'/') => SelfClosing,
        (BeforeAttributeName | SelfClosing, _) => AttributeName,
        (AttributeName | AfterAttributeName, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') => {
            AfterAttributeName
        }
        (AttributeName | AfterAttributeName, b'/') => SelfClosing,
        (AttributeName | AfterAttributeName, b'=') => BeforeAttributeValue,
        (AttributeName | AfterAttributeName, _) => AttributeName,
        (BeforeAttributeValue, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') => BeforeAttributeValue,
        (BeforeAttributeValue, b'"') => QuotedDouble,
        (BeforeAttributeValue, b'\'') => QuotedSingle,
        (BeforeAttributeValue, _) => UnquotedAttributeValue,
    };
}

/// State inside an HTML comment (`<!-- ... -->` or `--!>`).
///
/// Tracks the exact dash/bang runs needed so `<!-->` and `<!--->` close (reusing opening dashes)
/// while `<!--!>` and `<!---!>` do not (a `--!>` terminator requires two content dashes).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommentState {
    /// Immediately after `<!--` (2 opener dashes, 0 content dashes).
    OpenDash2,
    /// Immediately after `<!---` (2 dashes, 1 content dash).
    OpenDash3,
    /// Comment body with no trailing dash.
    Text,
    /// Comment body ending in one content dash (`-`).
    Dash1,
    /// Comment body ending in two or more content dashes (`--`).
    Dash2,
    /// Comment body ending in two content dashes followed by `!` (`--!`).
    Dash2Bang,
}

/// Whether `byte` closes a comment currently in `state`.
#[inline(always)]
pub fn comment_closes_on(state: CommentState, byte: u8) -> bool {
    return byte == b'>'
        && matches!(
            state,
            CommentState::OpenDash2
                | CommentState::OpenDash3
                | CommentState::Dash2
                | CommentState::Dash2Bang
        );
}

/// Advances a comment's state on a non-closing `byte` (caller checks [`comment_closes_on`] first).
#[inline(always)]
pub fn step_comment(state: CommentState, byte: u8) -> CommentState {
    use CommentState::*;
    return match (state, byte) {
        (OpenDash2, b'-') => OpenDash3,
        (OpenDash3 | Dash1 | Dash2, b'-') => Dash2,
        (Text | Dash2Bang, b'-') => Dash1,
        (Dash2, b'!') => Dash2Bang,
        _ => Text,
    };
}

/// High-level lexical context of the HTML tokenizer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Context {
    /// Normal markup data state (top-level text / between tags).
    Data,
    /// Currently reading a start or end tag.
    Tag,
    /// Inside an HTML comment (`<!-- ... -->`).
    Comment,
    /// Inside a bogus comment or doctype (`<!...>`, `<?...>`, `</?...>`).
    BogusComment,
    /// Inside a raw-text or RCDATA element (`<script>`, `<style>`, `<title>`, `<textarea>`,
    /// `<xmp>`, `<iframe>`, `<noembed>`, `<noframes>`, `<noscript>`).
    RawText,
    /// Past a `<plaintext>` tag (terminal: nothing ends it).
    Plaintext,
}

/// High-level document phase of the head scanner.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    /// Before or inside `<head>`, actively searching for an injection point.
    SearchingHead,
    /// The head closed on a tag ahead of any HTML evidence (e.g. a server warning printed first):
    /// scanning within the body for the first `<html>` or `<body>` start tag.
    BodyRecovery,
    /// Injection point already found (terminal).
    Found,
    /// Search permanently ended with no injection point (AMP, foreign content, frameset, fragment,
    /// or plaintext) (terminal).
    Stopped,
}

/// Classification of an HTML tag name for head-placement decisions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TagClass {
    Html,
    Head,
    Body,
    Meta,
    Template,
    /// Foreign content root (`svg` or `math`).
    Foreign,
    /// `frameset` (browser drops scripts injected here).
    Frameset,
    /// Head-allowed element other than `meta` and `template` (`base`, `basefont`, `bgsound`,
    /// `link`, `noframes`, `noscript`, `script`, `style`, `title`).
    HeadAllowed,
    /// `plaintext` (switches tokenizer to unrecoverable plaintext state).
    Plaintext,
    /// `br` (an end tag `</br>` closes the head alongside `</head>`, `</body>`, `</html>`).
    Br,
    /// Any other tag name (body content when opened; ignored when closed).
    Other,
}

/// Decision emitted by the policy gates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InjectionAction {
    /// Keep scanning in the current phase.
    Continue,
    /// Transition from `SearchingHead` to `BodyRecovery` (head closed on a tag before evidence).
    EnterBodyRecovery,
    /// Inject right before the current markup or text (and enter `Found`).
    InjectBefore,
    /// Inject right after the current start tag's `>` (and enter `Found`).
    InjectAfter,
    /// Permanently stop searching with no injection (enter `Stopped`).
    Stop,
}

/// Saturating update of `<template>` nesting depth, guaranteed never to overflow or underflow.
#[inline]
pub fn next_template_depth(depth: u32, is_opening: bool) -> u32 {
    return match is_opening {
        true => depth.saturating_add(1),
        false => depth.saturating_sub(1),
    };
}

/// Policy gate when a start tag's name is recognized (still inside `Context::Tag`).
pub fn decide_start_tag_name(
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
    tag: TagClass,
) -> InjectionAction {
    use InjectionAction::*;
    if context != Context::Tag {
        return Continue;
    }
    if amp {
        return Stop;
    }
    if template_depth > 0 {
        return Continue;
    }
    return match (phase, tag) {
        (Phase::Found | Phase::Stopped, _) => Stop,
        (Phase::BodyRecovery, TagClass::Html | TagClass::Body) => InjectBefore,
        (Phase::BodyRecovery, TagClass::Foreign | TagClass::Frameset) => Stop,
        (Phase::BodyRecovery, _) => Continue,
        (
            Phase::SearchingHead,
            TagClass::Html
            | TagClass::Head
            | TagClass::Meta
            | TagClass::Template
            | TagClass::HeadAllowed,
        ) => Continue,
        (Phase::SearchingHead, TagClass::Body) => InjectBefore,
        (Phase::SearchingHead, _) if strong_evidence => InjectBefore,
        (Phase::SearchingHead, TagClass::Foreign | TagClass::Frameset) => Stop,
        (Phase::SearchingHead, _) => EnterBodyRecovery,
    };
}

/// Policy gate when a start tag's closing `>` is reached (transitioning out of `Context::Tag`).
#[allow(clippy::too_many_arguments)]
pub fn decide_start_tag_end(
    strategy: Strategy,
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    html_is_amp: bool,
    self_closing: bool,
    tag: TagClass,
) -> InjectionAction {
    use InjectionAction::*;
    if context != Context::Tag {
        return Continue;
    }
    if amp || matches!(phase, Phase::Found | Phase::Stopped) {
        return Stop;
    }
    if template_depth > 0 {
        return match (tag, self_closing) {
            (TagClass::Foreign, false) => Stop,
            _ => Continue,
        };
    }
    return match (phase, tag) {
        (Phase::SearchingHead, TagClass::Html) if html_is_amp => Stop,
        (Phase::SearchingHead, TagClass::Head) if strategy == Strategy::HeadOpenTag => InjectAfter,
        _ => Continue,
    };
}

/// Policy gate when an end tag's closing `>` is reached (transitioning out of `Context::Tag`).
pub fn decide_end_tag(
    strategy: Strategy,
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
    tag: TagClass,
) -> InjectionAction {
    use InjectionAction::*;
    if context != Context::Tag {
        return Continue;
    }
    if amp {
        return Stop;
    }
    if template_depth > 0 {
        return Continue;
    }
    return match (phase, tag) {
        (Phase::Found | Phase::Stopped, _) => Stop,
        (Phase::SearchingHead, TagClass::Head) if strategy == Strategy::HeadCloseTag => {
            InjectBefore
        }
        (Phase::SearchingHead, TagClass::Head | TagClass::Body | TagClass::Html | TagClass::Br)
            if strong_evidence =>
        {
            InjectBefore
        }
        (Phase::SearchingHead, TagClass::Head | TagClass::Body | TagClass::Html | TagClass::Br) => {
            EnterBodyRecovery
        }
        _ => Continue,
    };
}

/// Policy gate on encountering non-whitespace text in `Context::Data`.
pub fn decide_non_whitespace_text(
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
) -> InjectionAction {
    use InjectionAction::*;
    if context != Context::Data {
        return Continue;
    }
    if amp {
        return Stop;
    }
    if template_depth > 0 {
        return Continue;
    }
    return match phase {
        Phase::SearchingHead if strong_evidence => InjectBefore,
        Phase::BodyRecovery => Continue,
        _ => Stop,
    };
}

/// Authoritative EOF injection gate: whether the snippet may be appended at the end of the
/// document.
pub fn can_inject_at_eof(
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
) -> bool {
    return phase == Phase::SearchingHead
        && context == Context::Data
        && template_depth == 0
        && !amp
        && strong_evidence;
}

/// Outcome of the encoding prescan safety check for a candidate injection point.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CharsetVerdict {
    /// Injecting at `point` cannot push any character encoding declaration out of the prescan
    /// window.
    Safe,
    /// More bytes of the prescan window are needed before safety can be determined.
    NeedMore,
    /// An unguarded encoding declaration follows `point` within the prescan window: decline
    /// injection.
    Decline,
}

/// Authoritative charset prescan safety gate for a candidate injection offset `point`.
pub fn check_charset_safety(
    point: u64,
    limit: u64,
    declared_before: bool,
    declared_after: bool,
    window_complete: bool,
) -> CharsetVerdict {
    if point >= limit || declared_before {
        return CharsetVerdict::Safe;
    }
    if !window_complete {
        return CharsetVerdict::NeedMore;
    }
    if declared_after {
        return CharsetVerdict::Decline;
    }
    return CharsetVerdict::Safe;
}

/// Action when stepping out of `<!` (`MarkupDeclarationOpen`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarkupDeclAction {
    /// Saw the first `-` after `<!`: wait for a second `-`.
    SawOneDash,
    /// Saw `<!--`: enter `Comment(CommentState::OpenDash2)`.
    EnterComment,
    /// Saw `>` (`<!>` or `<!->`): immediately close empty bogus comment and return to `Data`.
    CloseEmpty,
    /// Saw first non-dash, non-`>` byte after `<!`: enter `BogusComment` with declaration tracking.
    EnterDeclaration,
    /// Saw non-dash, non-`>` byte after `<!-`: enter `BogusComment` without declaration tracking.
    EnterBogusComment,
}

/// Steps the `<!` markup declaration opener on `byte` after `dashes` consecutive `-` bytes.
pub fn step_markup_decl_open(dashes: u8, byte: u8) -> MarkupDeclAction {
    return match (dashes, byte) {
        (0, b'-') => MarkupDeclAction::SawOneDash,
        (_, b'-') => MarkupDeclAction::EnterComment,
        (_, b'>') => MarkupDeclAction::CloseEmpty,
        (0, _) => MarkupDeclAction::EnterDeclaration,
        _ => MarkupDeclAction::EnterBogusComment,
    };
}

/// Case-sensitive prefix matcher for `[CDATA[` immediately following `<!`.
///
/// Returns `1..=6` while matching, `7` once all 7 bytes of `[CDATA[` have matched, and `0xFF` once
/// mismatched.
pub fn step_cdata_prefix(matched: u8, byte: u8) -> u8 {
    const CDATA: &[u8; 7] = b"[CDATA[";
    return match matched {
        7 => 7,
        0..=6 if byte == CDATA[usize::from(matched)] => matched + 1,
        _ => 0xFF,
    };
}

/// Escaping depth inside a `<script>` raw-text element (or `Data` for any other raw-text element).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScriptState {
    Data,
    Escaped,
    DoubleEscaped,
}

/// Transition outcome for a byte read inside a raw-text element (`<script>`, `<style>`, etc.).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RawTextAction {
    StayData,
    StayEscaped,
    StayDoubleEscaped,
    /// Closing tag ended immediately with `>`: return to `Data` and emit `RawTextEnd`.
    CloseImmediate,
    /// Closing tag name ended with whitespace or `/`: read closing tag attributes before exiting.
    EnterClosingTag,
}

/// Advances the raw-text / `<script>` escaping state machine.
pub fn step_raw_text_state(
    script: ScriptState,
    is_script: bool,
    sees_comment_open: bool,
    sees_comment_close: bool,
    sees_script_open: bool,
    sees_end_tag: bool,
    byte_is_gt: bool,
) -> RawTextAction {
    use RawTextAction::*;
    if is_script {
        match (
            script,
            sees_comment_open,
            sees_comment_close,
            sees_script_open,
        ) {
            (ScriptState::Data, true, _, _) => return StayEscaped,
            (ScriptState::Escaped | ScriptState::DoubleEscaped, _, true, _) => return StayData,
            (ScriptState::Escaped, _, _, true) => return StayDoubleEscaped,
            _ => {}
        }
    }
    if sees_end_tag {
        return match (script, byte_is_gt) {
            (ScriptState::DoubleEscaped, _) => StayEscaped,
            (_, true) => CloseImmediate,
            (_, false) => EnterClosingTag,
        };
    }
    return match script {
        ScriptState::Data => StayData,
        ScriptState::Escaped => StayEscaped,
        ScriptState::DoubleEscaped => StayDoubleEscaped,
    };
}

/// Decision for a start tag encountered during the post-`<head>` meta walk
/// (`find_injection_point`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeadWalkAction {
    /// Ignore `<head>` and `<html>` inside `in head` insertion mode.
    Ignore,
    /// Inspect `<meta>` for charset / `X-UA-Compatible` / CSP (preserves `leading`).
    CheckMeta,
    /// Enter a `<template>` or head raw-text element (`<title>`, `<script>`, `<style>`,
    /// `<noframes>`, `<noscript>`).
    EnterOpenElement,
    /// Allowed void head element (`<base>`, `<link>`, etc.); clears `leading`.
    ContinueNonLeading,
    /// Body content or walk limit reached: stop the head walk before this tag.
    Stop,
}

/// Policy gate for a start tag during the `HeadOpenTag` head walk (`find_injection_point`).
#[inline(always)]
pub fn decide_head_walk_start_tag(
    tag: TagClass,
    is_title: bool,
    is_raw_text: bool,
    start: u64,
    limit: u64,
    leading: bool,
) -> HeadWalkAction {
    use HeadWalkAction::*;
    if start >= limit && !leading {
        return Stop;
    }
    return match tag {
        TagClass::Head | TagClass::Html => Ignore,
        TagClass::Meta => CheckMeta,
        _ if !is_title && start >= limit => Stop,
        TagClass::Template => EnterOpenElement,
        TagClass::HeadAllowed if is_raw_text => EnterOpenElement,
        TagClass::HeadAllowed => ContinueNonLeading,
        _ => Stop,
    };
}

/// Returns `true` if an end tag stops the `HeadOpenTag` head walk (`find_injection_point`).
#[inline(always)]
pub fn decide_head_walk_end_tag(tag: TagClass, start: u64, limit: u64, leading: bool) -> bool {
    return (start >= limit && !leading)
        || matches!(
            tag,
            TagClass::Head | TagClass::Body | TagClass::Html | TagClass::Br
        );
}
