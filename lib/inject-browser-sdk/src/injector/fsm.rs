// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Pure, zero-dependency scalar state machines and injection safety gates for the unified HTML
//! head parser.
//!
//! This module is both compiled directly into `inject-browser-sdk` and formally verified in Lean 4
//! via Google Anneal (`lib/inject-browser-sdk/proof/`). The proofs cover the transitions and
//! decisions for the inputs supplied by the tokenizer, not the construction of those inputs.

/// Injection strategy selector.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub enum Strategy {
    /// Inject right before `</head>` (or where the browser closes the head implicitly).
    HeadCloseTag = 0,
    /// Inject as early as possible within `<head>`.
    HeadOpenTag = 1,
}

/// Tokenizer position within an HTML start or end tag, following the WHATWG HTML tokenizer states
/// (<https://html.spec.whatwg.org/multipage/parsing.html#tag-name-state>).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub enum TagPosition {
    TagName = 0,
    BeforeAttributeName = 1,
    AttributeName = 2,
    AfterAttributeName = 3,
    BeforeAttributeValue = 4,
    UnquotedAttributeValue = 5,
    QuotedDouble = 6,
    QuotedSingle = 7,
    /// Just past a `/` outside an attribute value, where `>` ends the tag as self-closing and any
    /// other non-whitespace byte starts an attribute.
    SelfClosing = 8,
}

impl TagPosition {
    const TAG_NAME: Self = Self::TagName;
    const BEFORE_ATTR_NAME: Self = Self::BeforeAttributeName;
    const ATTR_NAME: Self = Self::AttributeName;
    const AFTER_ATTR_NAME: Self = Self::AfterAttributeName;
    const BEFORE_ATTR_VALUE: Self = Self::BeforeAttributeValue;
    const UNQUOTED_ATTR_VALUE: Self = Self::UnquotedAttributeValue;
    const QUOTED_DOUBLE: Self = Self::QuotedDouble;
    const QUOTED_SINGLE: Self = Self::QuotedSingle;
    const SELF_CLOSING: Self = Self::SelfClosing;
}

/// Whether `byte` closes a tag currently at `position`.
///
/// A `>` inside a quoted attribute value (`"..."` or `'...'`) never closes the tag.
#[inline(always)]
pub fn tag_closes_on(position: TagPosition, byte: u8) -> bool {
    if byte != b'>' {
        return false;
    }
    return !matches!(
        position,
        TagPosition::QuotedDouble | TagPosition::QuotedSingle
    );
}

/// Advances a tag's tokenizer position on a non-closing `byte` (caller checks [`tag_closes_on`]
/// first).
#[inline(always)]
pub fn step_tag_position(position: TagPosition, byte: u8) -> TagPosition {
    let whitespace =
        byte == b'\t' || byte == b'\n' || byte == b'\x0C' || byte == b'\r' || byte == b' ';

    return match position {
        TagPosition::QuotedDouble => {
            if byte == b'"' {
                TagPosition::BEFORE_ATTR_NAME
            } else {
                TagPosition::QUOTED_DOUBLE
            }
        }
        TagPosition::QuotedSingle => {
            if byte == b'\'' {
                TagPosition::BEFORE_ATTR_NAME
            } else {
                TagPosition::QUOTED_SINGLE
            }
        }
        TagPosition::TagName => {
            if whitespace {
                TagPosition::BEFORE_ATTR_NAME
            } else if byte == b'/' {
                TagPosition::SELF_CLOSING
            } else {
                TagPosition::TAG_NAME
            }
        }
        TagPosition::BeforeAttributeName => {
            if whitespace {
                TagPosition::BEFORE_ATTR_NAME
            } else if byte == b'/' {
                TagPosition::SELF_CLOSING
            } else {
                TagPosition::ATTR_NAME
            }
        }
        TagPosition::AttributeName => {
            if whitespace {
                TagPosition::AFTER_ATTR_NAME
            } else if byte == b'/' {
                TagPosition::SELF_CLOSING
            } else if byte == b'=' {
                TagPosition::BEFORE_ATTR_VALUE
            } else {
                TagPosition::ATTR_NAME
            }
        }
        TagPosition::AfterAttributeName => {
            if whitespace {
                TagPosition::AFTER_ATTR_NAME
            } else if byte == b'/' {
                TagPosition::SELF_CLOSING
            } else if byte == b'=' {
                TagPosition::BEFORE_ATTR_VALUE
            } else {
                TagPosition::ATTR_NAME
            }
        }
        TagPosition::BeforeAttributeValue => {
            if whitespace {
                TagPosition::BEFORE_ATTR_VALUE
            } else if byte == b'"' {
                TagPosition::QUOTED_DOUBLE
            } else if byte == b'\'' {
                TagPosition::QUOTED_SINGLE
            } else {
                TagPosition::UNQUOTED_ATTR_VALUE
            }
        }
        TagPosition::UnquotedAttributeValue => {
            if whitespace {
                TagPosition::BEFORE_ATTR_NAME
            } else {
                TagPosition::UNQUOTED_ATTR_VALUE
            }
        }
        TagPosition::SelfClosing => {
            if whitespace {
                TagPosition::BEFORE_ATTR_NAME
            } else if byte == b'/' {
                TagPosition::SELF_CLOSING
            } else {
                TagPosition::ATTR_NAME
            }
        }
    };
}

/// State inside an HTML comment (`<!-- ... -->` or `--!>`).
///
/// Tracks the exact dash/bang runs needed so `<!-->` and `<!--->` close (reusing opening dashes)
/// while `<!--!>` and `<!---!>` do not (a `--!>` terminator requires two content dashes).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub enum CommentState {
    /// Immediately after `<!--` (2 opener dashes, 0 content dashes).
    OpenDash2 = 0,
    /// Immediately after `<!---` (2 dashes, 1 content dash).
    OpenDash3 = 1,
    /// Comment body with no trailing dash.
    Text = 2,
    /// Comment body ending in one content dash (`-`).
    Dash1 = 3,
    /// Comment body ending in two or more content dashes (`--`).
    Dash2 = 4,
    /// Comment body ending in two content dashes followed by `!` (`--!`).
    Dash2Bang = 5,
}

impl CommentState {
    const OPEN_DASH3: Self = Self::OpenDash3;
    const TEXT: Self = Self::Text;
    const DASH1: Self = Self::Dash1;
    const DASH2: Self = Self::Dash2;
    const DASH2_BANG: Self = Self::Dash2Bang;
}

/// Whether `byte` closes a comment currently in `state`.
#[inline(always)]
pub fn comment_closes_on(state: CommentState, byte: u8) -> bool {
    if byte != b'>' {
        return false;
    }
    return match state {
        CommentState::OpenDash2
        | CommentState::OpenDash3
        | CommentState::Dash2
        | CommentState::Dash2Bang => true,
        CommentState::Text | CommentState::Dash1 => false,
    };
}

/// Advances a comment's state on a non-closing `byte` (caller checks [`comment_closes_on`] first).
#[inline(always)]
pub fn step_comment(state: CommentState, byte: u8) -> CommentState {
    return match state {
        CommentState::OpenDash2 => {
            if byte == b'-' {
                CommentState::OPEN_DASH3
            } else {
                CommentState::TEXT
            }
        }
        CommentState::OpenDash3 => {
            if byte == b'-' {
                CommentState::DASH2
            } else {
                CommentState::TEXT
            }
        }
        CommentState::Text => {
            if byte == b'-' {
                CommentState::DASH1
            } else {
                CommentState::TEXT
            }
        }
        CommentState::Dash1 => {
            if byte == b'-' {
                CommentState::DASH2
            } else {
                CommentState::TEXT
            }
        }
        CommentState::Dash2 => {
            if byte == b'-' {
                CommentState::DASH2
            } else if byte == b'!' {
                CommentState::DASH2_BANG
            } else {
                CommentState::TEXT
            }
        }
        CommentState::Dash2Bang => {
            if byte == b'-' {
                CommentState::DASH1
            } else {
                CommentState::TEXT
            }
        }
    };
}

/// High-level lexical context of the HTML tokenizer.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Context {
    /// Normal markup data state (top-level text / between tags).
    Data = 0,
    /// Currently reading a start or end tag.
    Tag = 1,
    /// Inside an HTML comment (`<!-- ... -->`).
    Comment = 2,
    /// Inside a bogus comment or doctype (`<!...>`, `<?...>`, `</?...>`).
    BogusComment = 3,
    /// Inside a raw-text or RCDATA element (`<script>`, `<style>`, `<title>`, `<textarea>`,
    /// `<xmp>`, `<iframe>`, `<noembed>`, `<noframes>`, `<noscript>`).
    RawText = 4,
    /// Past a `<plaintext>` tag (terminal: nothing ends it).
    Plaintext = 5,
}

/// High-level document phase of the head scanner.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub enum Phase {
    /// Before or inside `<head>`, actively searching for an injection point.
    SearchingHead = 0,
    /// The head closed on a tag ahead of any HTML evidence (e.g. a server warning printed first):
    /// scanning within the body for the first `<html>` or `<body>` start tag.
    BodyRecovery = 1,
    /// Injection point already found (terminal).
    Found = 2,
    /// Search permanently ended with no injection point (AMP, foreign content, frameset, fragment,
    /// or plaintext) (terminal).
    Stopped = 3,
}

/// Classification of an HTML tag name for head-placement decisions.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub enum TagClass {
    Html = 0,
    Head = 1,
    Body = 2,
    Meta = 3,
    Template = 4,
    /// Foreign content root (`svg` or `math`).
    Foreign = 5,
    /// `frameset` (browser drops scripts injected here).
    Frameset = 6,
    /// Head-allowed element other than `meta` and `template` (`base`, `basefont`, `bgsound`,
    /// `link`, `noframes`, `noscript`, `script`, `style`, `title`).
    HeadAllowed = 7,
    /// `plaintext` (switches tokenizer to unrecoverable plaintext state).
    Plaintext = 8,
    /// `br` (an end tag `</br>` closes the head alongside `</head>`, `</body>`, `</html>`).
    Br = 9,
    /// Any other tag name (body content when opened; ignored when closed).
    Other = 10,
}

/// Decision emitted by the policy gates.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InjectionAction {
    /// Keep scanning in the current phase.
    Continue = 0,
    /// Transition from `SearchingHead` to `BodyRecovery` (head closed on a tag before evidence).
    EnterBodyRecovery = 1,
    /// Inject right before the current markup or text (and enter `Found`).
    InjectBefore = 2,
    /// Inject right after the current start tag's `>` (and enter `Found`).
    InjectAfter = 3,
    /// Permanently stop searching with no injection (enter `Stopped`).
    Stop = 4,
}

impl InjectionAction {
    const CONTINUE: Self = Self::Continue;
    const ENTER_BODY_RECOVERY: Self = Self::EnterBodyRecovery;
    const INJECT_BEFORE: Self = Self::InjectBefore;
    const INJECT_AFTER: Self = Self::InjectAfter;
    const STOP: Self = Self::Stop;
}

/// Saturating update of `<template>` nesting depth, guaranteed never to overflow or underflow.
#[inline]
pub fn next_template_depth(depth: u32, is_opening: bool) -> u32 {
    if is_opening {
        if depth < u32::MAX {
            return depth + 1;
        }
        return u32::MAX;
    }
    if depth > 0 {
        return depth - 1;
    }
    return 0;
}

/// Policy gate when a start tag's name is recognized (still inside `Context::Tag`).
///
/// Guarantees:
/// - Never injects if `context != Context::Tag`, `template_depth > 0`, `amp`, or `phase` is
///   terminal (`Found` / `Stopped`).
/// - In `BodyRecovery`, only injects before `<html>` or `<body>`, and stops at `<svg>`, `<math>`,
///   or `<frameset>`.
/// - In `SearchingHead`, never injects on head-allowed tags or `<html>`/`<head>`, and never
///   injects on body content without `strong_evidence` (with `<body>` establishing strong evidence
///   of its own).
pub fn decide_start_tag_name(
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
    tag: TagClass,
) -> InjectionAction {
    match context {
        Context::Tag => {}
        _ => return InjectionAction::CONTINUE,
    }
    if amp {
        return InjectionAction::STOP;
    }
    if template_depth > 0 {
        return InjectionAction::CONTINUE;
    }
    return match phase {
        Phase::Found | Phase::Stopped => InjectionAction::STOP,
        Phase::BodyRecovery => match tag {
            TagClass::Html | TagClass::Body => InjectionAction::INJECT_BEFORE,
            TagClass::Foreign | TagClass::Frameset => InjectionAction::STOP,
            _ => InjectionAction::CONTINUE,
        },
        Phase::SearchingHead => match tag {
            TagClass::Html
            | TagClass::Head
            | TagClass::Meta
            | TagClass::Template
            | TagClass::HeadAllowed => InjectionAction::CONTINUE,
            TagClass::Body => InjectionAction::INJECT_BEFORE,
            TagClass::Foreign | TagClass::Frameset => {
                if strong_evidence {
                    InjectionAction::INJECT_BEFORE
                } else {
                    InjectionAction::STOP
                }
            }
            TagClass::Plaintext | TagClass::Br | TagClass::Other => {
                if strong_evidence {
                    InjectionAction::INJECT_BEFORE
                } else {
                    InjectionAction::ENTER_BODY_RECOVERY
                }
            }
        },
    };
}

/// Policy gate when a start tag's closing `>` is reached (transitioning out of `Context::Tag`).
///
/// Guarantees:
/// - Never injects if `context != Context::Tag`, `template_depth > 0`, `amp`, or `phase !=
///   Phase::SearchingHead`.
/// - Only returns [`InjectionAction::InjectAfter`] for `Strategy::HeadOpenTag` on `<head>`.
/// - Returns [`InjectionAction::Stop`] on an AMP `<html>` tag (`html_is_amp`), or on a
///   non-self-closing `<svg>`/`<math>` inside a `<template>`.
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
    match context {
        Context::Tag => {}
        _ => return InjectionAction::CONTINUE,
    }
    if amp {
        return InjectionAction::STOP;
    }
    match phase {
        Phase::Found | Phase::Stopped => return InjectionAction::STOP,
        _ => {}
    }
    if template_depth > 0 {
        match tag {
            TagClass::Foreign => {
                if !self_closing {
                    return InjectionAction::STOP;
                }
                return InjectionAction::CONTINUE;
            }
            _ => return InjectionAction::CONTINUE,
        }
    }
    return match phase {
        Phase::SearchingHead => match tag {
            TagClass::Html => {
                if html_is_amp {
                    InjectionAction::STOP
                } else {
                    InjectionAction::CONTINUE
                }
            }
            TagClass::Head => match strategy {
                Strategy::HeadOpenTag => InjectionAction::INJECT_AFTER,
                Strategy::HeadCloseTag => InjectionAction::CONTINUE,
            },
            _ => InjectionAction::CONTINUE,
        },
        Phase::BodyRecovery => InjectionAction::CONTINUE,
        Phase::Found | Phase::Stopped => InjectionAction::STOP,
    };
}

/// Policy gate when an end tag's closing `>` is reached (transitioning out of `Context::Tag`).
///
/// Guarantees:
/// - Never injects if `context != Context::Tag`, `template_depth > 0`, `amp`, or `phase !=
///   Phase::SearchingHead`.
/// - Under `Strategy::HeadCloseTag`, `</head>` injects right before it (the end tag is HTML
///   evidence of its own).
/// - Under `Strategy::HeadOpenTag` (for `</head>`) and for `</body>`/`</html>`/`</br>` under
///   either strategy, injects before the end tag only if `strong_evidence` holds; otherwise enters
///   `BodyRecovery`.
pub fn decide_end_tag(
    strategy: Strategy,
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
    tag: TagClass,
) -> InjectionAction {
    match context {
        Context::Tag => {}
        _ => return InjectionAction::CONTINUE,
    }
    if amp {
        return InjectionAction::STOP;
    }
    if template_depth > 0 {
        return InjectionAction::CONTINUE;
    }
    return match phase {
        Phase::SearchingHead => match tag {
            TagClass::Head => match strategy {
                Strategy::HeadCloseTag => InjectionAction::INJECT_BEFORE,
                Strategy::HeadOpenTag => {
                    if strong_evidence {
                        InjectionAction::INJECT_BEFORE
                    } else {
                        InjectionAction::ENTER_BODY_RECOVERY
                    }
                }
            },
            TagClass::Body | TagClass::Html | TagClass::Br => {
                if strong_evidence {
                    InjectionAction::INJECT_BEFORE
                } else {
                    InjectionAction::ENTER_BODY_RECOVERY
                }
            }
            _ => InjectionAction::CONTINUE,
        },
        Phase::BodyRecovery => InjectionAction::CONTINUE,
        Phase::Found | Phase::Stopped => InjectionAction::STOP,
    };
}

/// Policy gate on encountering non-whitespace text in `Context::Data`.
///
/// Guarantees:
/// - Never injects outside `Context::Data`, inside a `<template>`, in an AMP document, in
///   `BodyRecovery`/terminal phases, or without `strong_evidence`.
pub fn decide_non_whitespace_text(
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
) -> InjectionAction {
    match context {
        Context::Data => {}
        _ => return InjectionAction::CONTINUE,
    }
    if amp {
        return InjectionAction::STOP;
    }
    if template_depth > 0 {
        return InjectionAction::CONTINUE;
    }
    return match phase {
        Phase::SearchingHead => {
            if strong_evidence {
                InjectionAction::INJECT_BEFORE
            } else {
                InjectionAction::STOP
            }
        }
        Phase::BodyRecovery => InjectionAction::CONTINUE,
        Phase::Found | Phase::Stopped => InjectionAction::STOP,
    };
}

/// Authoritative EOF injection gate: whether the snippet may be appended at the end of the
/// document.
///
/// Only permitted in `Context::Data`, in `Phase::SearchingHead`, outside any `<template>`, not in
/// an AMP document, and with `strong_evidence`.
pub fn can_inject_at_eof(
    phase: Phase,
    context: Context,
    template_depth: u32,
    amp: bool,
    strong_evidence: bool,
) -> bool {
    match phase {
        Phase::SearchingHead => {}
        _ => return false,
    }
    match context {
        Context::Data => {}
        _ => return false,
    }
    return template_depth == 0 && !amp && strong_evidence;
}

/// Outcome of the encoding prescan safety check for a candidate injection point.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CharsetVerdict {
    /// Injecting at `point` cannot push any character encoding declaration out of the prescan
    /// window.
    Safe = 0,
    /// More bytes of the prescan window are needed before safety can be determined.
    NeedMore = 1,
    /// An unguarded encoding declaration follows `point` within the prescan window: decline
    /// injection.
    Decline = 2,
}

impl CharsetVerdict {
    const SAFE: Self = Self::Safe;
    const NEED_MORE: Self = Self::NeedMore;
    const DECLINE: Self = Self::Decline;
}

/// Authoritative charset prescan safety gate for a candidate injection offset `point`.
///
/// Guarantees that `CharsetVerdict::Safe` is never returned when `point < limit`, no encoding
/// declaration precedes `point`, and either the prescan window is incomplete or an encoding
/// declaration follows `point` within it.
pub fn check_charset_safety(
    point: u64,
    limit: u64,
    declared_before: bool,
    declared_after: bool,
    window_complete: bool,
) -> CharsetVerdict {
    if point >= limit {
        return CharsetVerdict::SAFE;
    }
    if declared_before {
        return CharsetVerdict::SAFE;
    }
    if !window_complete {
        return CharsetVerdict::NEED_MORE;
    }
    if declared_after {
        return CharsetVerdict::DECLINE;
    }
    return CharsetVerdict::SAFE;
}

/// Action when stepping out of `<!` (`MarkupDeclarationOpen`).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarkupDeclAction {
    /// Saw the first `-` after `<!`: wait for a second `-`.
    SawOneDash = 0,
    /// Saw `<!--`: enter `Comment(CommentState::OpenDash2)`.
    EnterComment = 1,
    /// Saw `>` (`<!>` or `<!->`): immediately close empty bogus comment and return to `Data`.
    CloseEmpty = 2,
    /// Saw first non-dash, non-`>` byte after `<!`: enter `BogusComment` with declaration tracking.
    EnterDeclaration = 3,
    /// Saw non-dash, non-`>` byte after `<!-`: enter `BogusComment` without declaration tracking.
    EnterBogusComment = 4,
}

impl MarkupDeclAction {
    const SAW_ONE_DASH: Self = Self::SawOneDash;
    const ENTER_COMMENT: Self = Self::EnterComment;
    const CLOSE_EMPTY: Self = Self::CloseEmpty;
    const ENTER_DECLARATION: Self = Self::EnterDeclaration;
    const ENTER_BOGUS_COMMENT: Self = Self::EnterBogusComment;
}

/// Steps the `<!` markup declaration opener on `byte` after `dashes` consecutive `-` bytes.
pub fn step_markup_decl_open(dashes: u8, byte: u8) -> MarkupDeclAction {
    if byte == b'-' {
        if dashes == 0 {
            return MarkupDeclAction::SAW_ONE_DASH;
        }
        return MarkupDeclAction::ENTER_COMMENT;
    }
    if byte == b'>' {
        return MarkupDeclAction::CLOSE_EMPTY;
    }
    if dashes == 0 {
        return MarkupDeclAction::ENTER_DECLARATION;
    }
    return MarkupDeclAction::ENTER_BOGUS_COMMENT;
}

/// Case-sensitive prefix matcher for `[CDATA[` immediately following `<!`.
///
/// Returns `1..=6` while matching, `7` once all 7 bytes of `[CDATA[` have matched, and `0xFF` once
/// mismatched.
pub fn step_cdata_prefix(matched: u8, byte: u8) -> u8 {
    return match matched {
        0 => {
            if byte == b'[' {
                1
            } else {
                0xFF
            }
        }
        1 => {
            if byte == b'C' {
                2
            } else {
                0xFF
            }
        }
        2 => {
            if byte == b'D' {
                3
            } else {
                0xFF
            }
        }
        3 => {
            if byte == b'A' {
                4
            } else {
                0xFF
            }
        }
        4 => {
            if byte == b'T' {
                5
            } else {
                0xFF
            }
        }
        5 => {
            if byte == b'A' {
                6
            } else {
                0xFF
            }
        }
        6 => {
            if byte == b'[' {
                7
            } else {
                0xFF
            }
        }
        7 => 7,
        _ => 0xFF,
    };
}

/// Escaping depth inside a `<script>` raw-text element (or `Data` for any other raw-text element).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub enum ScriptState {
    Data = 0,
    Escaped = 1,
    DoubleEscaped = 2,
}

/// Transition outcome for a byte read inside a raw-text element (`<script>`, `<style>`, etc.).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RawTextAction {
    StayData = 0,
    StayEscaped = 1,
    StayDoubleEscaped = 2,
    /// Closing tag ended immediately with `>`: return to `Data` and emit `RawTextEnd`.
    CloseImmediate = 3,
    /// Closing tag name ended with whitespace or `/`: read closing tag attributes before exiting.
    EnterClosingTag = 4,
}

impl RawTextAction {
    const STAY_DATA: Self = Self::StayData;
    const STAY_ESCAPED: Self = Self::StayEscaped;
    const STAY_DOUBLE_ESCAPED: Self = Self::StayDoubleEscaped;
    const CLOSE_IMMEDIATE: Self = Self::CloseImmediate;
    const ENTER_CLOSING_TAG: Self = Self::EnterClosingTag;
}

/// Advances the raw-text / `<script>` escaping state machine.
///
/// Guarantees that in `ScriptState::DoubleEscaped`, a matching `</script>` only drops back to
/// `ScriptState::Escaped` and never closes the raw-text element prematurely.
pub fn step_raw_text_state(
    script: ScriptState,
    is_script: bool,
    sees_comment_open: bool,
    sees_comment_close: bool,
    sees_script_open: bool,
    sees_end_tag: bool,
    byte_is_gt: bool,
) -> RawTextAction {
    if is_script {
        match script {
            ScriptState::Data => {
                if sees_comment_open {
                    return RawTextAction::STAY_ESCAPED;
                }
            }
            ScriptState::Escaped => {
                if sees_comment_close {
                    return RawTextAction::STAY_DATA;
                }
                if sees_script_open {
                    return RawTextAction::STAY_DOUBLE_ESCAPED;
                }
            }
            ScriptState::DoubleEscaped => {
                if sees_comment_close {
                    return RawTextAction::STAY_DATA;
                }
            }
        }
    }
    if sees_end_tag {
        return match script {
            ScriptState::DoubleEscaped => RawTextAction::STAY_ESCAPED,
            ScriptState::Data | ScriptState::Escaped => {
                if byte_is_gt {
                    RawTextAction::CLOSE_IMMEDIATE
                } else {
                    RawTextAction::ENTER_CLOSING_TAG
                }
            }
        };
    }
    return match script {
        ScriptState::Data => RawTextAction::STAY_DATA,
        ScriptState::Escaped => RawTextAction::STAY_ESCAPED,
        ScriptState::DoubleEscaped => RawTextAction::STAY_DOUBLE_ESCAPED,
    };
}

/// Decision for a start tag encountered during the post-`<head>` meta walk
/// (`find_injection_point`).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeadWalkAction {
    /// Ignore `<head>` and `<html>` inside `in head` insertion mode.
    Ignore = 0,
    /// Inspect `<meta>` for charset / `X-UA-Compatible` / CSP (preserves `leading`).
    CheckMeta = 1,
    /// Enter a `<template>` or head raw-text element (`<title>`, `<script>`, `<style>`,
    /// `<noframes>`, `<noscript>`).
    EnterOpenElement = 2,
    /// Allowed void head element (`<base>`, `<link>`, etc.); clears `leading`.
    ContinueNonLeading = 3,
    /// Body content or walk limit reached: stop the head walk before this tag.
    Stop = 4,
}

impl HeadWalkAction {
    const IGNORE: Self = Self::Ignore;
    const CHECK_META: Self = Self::CheckMeta;
    const ENTER_OPEN_ELEMENT: Self = Self::EnterOpenElement;
    const CONTINUE_NON_LEADING: Self = Self::ContinueNonLeading;
    const STOP: Self = Self::Stop;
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
    if start >= limit && !leading {
        return HeadWalkAction::STOP;
    }
    match tag {
        TagClass::Head | TagClass::Html => return HeadWalkAction::IGNORE,
        TagClass::Meta => return HeadWalkAction::CHECK_META,
        _ => {}
    }
    if !is_title && start >= limit {
        return HeadWalkAction::STOP;
    }
    return match tag {
        TagClass::Template => HeadWalkAction::ENTER_OPEN_ELEMENT,
        TagClass::HeadAllowed => {
            if is_raw_text {
                HeadWalkAction::ENTER_OPEN_ELEMENT
            } else {
                HeadWalkAction::CONTINUE_NON_LEADING
            }
        }
        _ => HeadWalkAction::STOP,
    };
}

/// Returns `true` if an end tag stops the `HeadOpenTag` head walk (`find_injection_point`).
#[inline(always)]
pub fn decide_head_walk_end_tag(tag: TagClass, start: u64, limit: u64, leading: bool) -> bool {
    if start >= limit && !leading {
        return true;
    }
    return matches!(
        tag,
        TagClass::Head | TagClass::Body | TagClass::Html | TagClass::Br
    );
}
