// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Unified streaming HTML head parser for both [`InjectionStrategy::HeadCloseTag`] and
//! [`InjectionStrategy::HeadOpenTag`].
//!
//! A single `memchr`-accelerated streaming [`Tokenizer`] drives both:
//! - [`HeadScanner`]: streams across arbitrary chunks with O(1) state to locate `<head>`,
//!   `</head>`, or where the browser closes the head implicitly, delegating every injection
//!   decision to the pure FSM gates in [`super::fsm`].
//! - [`find_injection_point`]: drives the exact same [`Tokenizer`] over the buffered head window
//!   to place the snippet after protected `<meta>` tags (`charset`, `X-UA-Compatible`,
//!   `Content-Security-Policy`) without duplicating HTML tokenization logic.

use memchr::{memchr, memchr2, memchr3};

use super::encoding::{contains_encoding_declaration, meta_kind, MetaKind};
use super::fsm::{
    can_inject_at_eof, comment_closes_on, decide_end_tag, decide_head_walk_end_tag,
    decide_head_walk_start_tag, decide_non_whitespace_text, decide_start_tag_end,
    decide_start_tag_name, next_template_depth, step_cdata_prefix, step_comment,
    step_markup_decl_open, step_raw_text_state, step_tag_position, tag_closes_on, CommentState,
    Context, HeadWalkAction, InjectionAction, MarkupDeclAction, Phase, RawTextAction, ScriptState,
    Strategy, TagClass, TagPosition,
};
use super::{DOCUMENT_CHARSET_SCAN_LIMIT, WALK_LIMIT};

/// Control flow returned by a [`Tokenizer`] event callback.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScanControl {
    Continue,
    /// Continue scanning while ignoring non-whitespace text in `Data` (body recovery mode).
    ContinueIgnoreText,
    Break,
}

/// Where the snippet goes, as found by [`HeadScanner::scan`].
///
/// Either strategy also stops where the browser closes the head without the tag looked for: at body
/// content (`<body>`, `<div>`, `<img>`…), at text other than whitespace, or at a `</body>`,
/// `</html>` or `</br>` end tag (and a `</head>` one, looking for `<head>`). The snippet goes right
/// before that point, which the browser still parses within the head, provided the document is one
/// (`strong_evidence`): `breaks` is set then.
///
/// When the head closes before any such evidence, and does so on a tag, the document may be one
/// whose head an earlier error closed, a server warning printed ahead of it for instance: the
/// scanner then reads on as the browser does, within the body, and stops right before the first
/// `<html>` or `<body>` start tag, `breaks` set, or gives up at foreign content (`<svg>`,
/// `<math>`), which it does not follow, or at a `<frameset>`, where the snippet would be dropped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct HeadPoint {
    /// Offset of its `<` from the start of the document, across every chunk scanned: where the
    /// snippet goes when it goes before it. For a break on text, the offset of that text.
    pub(super) start: usize,

    /// Index just past its `>`, within the chunk the match was completed in. Only meaningful for a
    /// `<head>` start tag, which the snippet goes after.
    pub(super) end: usize,

    /// Whether the browser closes the head at `start`, rather than the tag being the one looked for:
    /// the snippet goes right before `start` then.
    pub(super) breaks: bool,
}

/// Where [`find_injection_point`] says the snippet goes within the buffered head window.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub(super) enum Placement {
    /// At this index of the window.
    At(usize),
    /// The window ends before the walk can tell, and more data may still come: the same call on a
    /// longer window will. Never returned for a window of [`WALK_LIMIT`] bytes or more.
    NeedMore,
    /// Nowhere: any point would push a character encoding declaration further into the document.
    Decline,
}

/// Longest tag name the tokenizer has to tell apart, `plaintext`.
const MAX_TAG_NAME: usize = 9;

/// Longest sequence raw text content is matched against: `</noscript` and its delimiter.
const MAX_RECENT: usize = 11;

/// Longest character reference read after its `&`, to tell a whitespace one: `#x0000000020` and the
/// like are text then, rather than held without bound.
const MAX_REFERENCE: usize = 12;

/// How many bytes of a `<!` declaration are kept, to tell a `<!DOCTYPE html>` one.
const MAX_DECLARATION: usize = 16;

/// Longest attribute name of the `<html>` tag kept, to tell an AMP document: `amp4email`.
const MAX_ATTRIBUTE: usize = 9;

/// End tags that close the head in `before head` / `in head` insertion modes.
const CLOSES_HEAD: &[&[u8]] = &[b"head", b"body", b"html", b"br"];

/// The attributes that make an `<html>` tag the root of an AMP document, whose rules forbid any
/// script but its own: the snippet is kept out of one.
const AMP_ATTRIBUTES: &[&[u8]] = &[
    b"amp",
    "\u{26A1}".as_bytes(),
    b"amp4email",
    "\u{26A1}4email".as_bytes(),
    b"amp4ads",
    "\u{26A1}4ads".as_bytes(),
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TokenizerState {
    Data,
    /// Just past a `<`.
    TagOpen,
    /// Just past a `</`.
    EndTagOpen,
    Tag {
        closing: bool,
        position: TagPosition,
    },
    /// Just past a `<!`, holding how many of the dashes opening a comment were read.
    MarkupDeclarationOpen {
        dashes: u8,
    },
    /// Within an HTML comment (`<!-- ... -->` or `--!>`).
    Comment(CommentState),
    /// A doctype, a `<?…>`, or any `<!…>` that opens no comment: all end at the very next `>`.
    BogusComment,
    /// Within the content of the raw text element named [`Tokenizer::name`].
    RawText {
        script: ScriptState,
    },
    /// Past a `<plaintext>` tag, which nothing ends.
    Plaintext,
    /// A character reference in text, past its `&` (at `markup_start`): one that decodes to
    /// whitespace keeps the head open, any other is text.
    CharacterReference {
        name: [u8; MAX_REFERENCE],
        length: usize,
    },
}

/// Token events emitted by the unified streaming [`Tokenizer`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TokenEvent {
    /// Non-whitespace text (or non-whitespace character reference, or stray `<`) starting at `at`.
    Text { at: usize },
    /// A comment, bogus comment, or doctype closed at `end` (`>` was at `end - 1`).
    FreeMarkupEnd {
        start: usize,
        end: usize,
        is_doctype: bool,
        is_html_doctype: bool,
    },
    /// A `<![CDATA[` sequence starting at `start` (emitted only when `stop_on_cdata` is set).
    Cdata { start: usize },
    /// A start tag's name was completed (or overflowed [`MAX_TAG_NAME`]).
    StartTagName { start: usize, tag: TagClass },
    /// A start tag closed at `end` (`>` was at `end - 1`).
    StartTagEnd {
        start: usize,
        end: usize,
        tag: TagClass,
        self_closing: bool,
        html_is_amp: bool,
        is_title: bool,
        is_raw_text: bool,
    },
    /// An end tag closed at `end` (`>` was at `end - 1`).
    EndTag {
        start: usize,
        end: usize,
        tag: TagClass,
    },
    /// A raw-text element's closing tag finished at `end` (`>` was at `end - 1`).
    RawTextEnd { end: usize },
}

/// Single streaming HTML tokenizer shared by [`HeadScanner`] and [`find_injection_point`].
///
/// Tracks HTML tokenizer states across arbitrary chunk boundaries with O(1) fixed storage,
/// delegating tag-attribute quoting and comment termination to [`super::fsm`] and accelerating
/// bulk runs with `memchr`.
struct Tokenizer {
    state: TokenizerState,
    /// Number of bytes scanned so far, across every chunk.
    offset: usize,
    /// Number of free whitespace/BOM bytes skipped in `Data` before the head closed.
    free_whitespace: usize,
    /// Offset of the `<` that started the markup being read, or of the `&` of a character
    /// reference.
    markup_start: usize,
    /// Lower case name of the tag being read, or of the raw text element whose content is being
    /// read. Longer names are cut to [`MAX_TAG_NAME`] bytes, with `name_overflow` set.
    name: [u8; MAX_TAG_NAME],
    name_length: usize,
    name_overflow: bool,
    name_checked: bool,
    /// The last bytes of raw text content, lower case, to match its closing tag across chunks.
    recent: [u8; MAX_RECENT],
    recent_length: usize,
    /// Whether the end tag currently being read is finishing a raw text element (e.g. `</script >`).
    closing_raw_text: bool,
    /// The first bytes of the `<!` declaration being read, lower case, and whether the markup is one.
    declaration: [u8; MAX_DECLARATION],
    declaration_length: usize,
    declaration_open: bool,
    /// Case-sensitive match progress against `b"[CDATA["` after `<!` (`0xFF` once mismatched).
    cdata_matched: u8,
    stop_on_cdata: bool,
    /// Whether to recognize a leading UTF-8 BOM at offset 0.
    track_bom: bool,
    mark_length: usize,
    /// Whether non-whitespace text in `Data` is currently ignored (body recovery mode).
    ignore_text: bool,
    /// How many `<template>` elements are open.
    template_depth: u32,
    /// Attribute name of the current `<html>` tag being read, lower case.
    attribute: [u8; MAX_ATTRIBUTE],
    attribute_length: usize,
    attribute_overflow: bool,
    html_is_amp: bool,
}

impl Tokenizer {
    fn new(start_offset: usize, track_bom: bool, stop_on_cdata: bool) -> Self {
        return Self {
            state: TokenizerState::Data,
            offset: start_offset,
            free_whitespace: 0,
            markup_start: start_offset,
            name: [0; MAX_TAG_NAME],
            name_length: 0,
            name_overflow: false,
            name_checked: false,
            recent: [0; MAX_RECENT],
            recent_length: 0,
            closing_raw_text: false,
            declaration: [0; MAX_DECLARATION],
            declaration_length: 0,
            declaration_open: false,
            cdata_matched: 0xFF,
            stop_on_cdata,
            track_bom,
            mark_length: 0,
            ignore_text: false,
            template_depth: 0,
            attribute: [0; MAX_ATTRIBUTE],
            attribute_length: 0,
            attribute_overflow: false,
            html_is_amp: false,
        };
    }

    /// Maps the current tokenizer state to [`Context`] for the FSM gates in [`super::fsm`].
    fn context(&self) -> Context {
        return match self.state {
            TokenizerState::Data
            | TokenizerState::TagOpen
            | TokenizerState::EndTagOpen
            | TokenizerState::CharacterReference { .. } => Context::Data,
            TokenizerState::Tag { .. } => Context::Tag,
            TokenizerState::Comment(_) => Context::Comment,
            TokenizerState::MarkupDeclarationOpen { .. } | TokenizerState::BogusComment => {
                Context::BogusComment
            }
            TokenizerState::RawText { .. } => Context::RawText,
            TokenizerState::Plaintext => Context::Plaintext,
        };
    }

    fn tag_class(&self) -> TagClass {
        if self.name_overflow {
            return TagClass::Other;
        }
        return match &self.name[..self.name_length] {
            b"html" => TagClass::Html,
            b"head" => TagClass::Head,
            b"body" => TagClass::Body,
            b"meta" => TagClass::Meta,
            b"template" => TagClass::Template,
            b"svg" | b"math" => TagClass::Foreign,
            b"frameset" => TagClass::Frameset,
            b"base" | b"basefont" | b"bgsound" | b"link" | b"noframes" | b"noscript"
            | b"script" | b"style" | b"title" => TagClass::HeadAllowed,
            b"plaintext" => TagClass::Plaintext,
            b"br" => TagClass::Br,
            _ => TagClass::Other,
        };
    }

    fn is_raw_text_element(&self) -> bool {
        if self.name_overflow {
            return false;
        }
        return matches!(
            &self.name[..self.name_length],
            b"script"
                | b"style"
                | b"title"
                | b"textarea"
                | b"xmp"
                | b"iframe"
                | b"noembed"
                | b"noframes"
                | b"noscript"
        );
    }

    fn name_is(&self, expected: &[u8]) -> bool {
        return !self.name_overflow && &self.name[..self.name_length] == expected;
    }

    /// Whether the unfinished markup currently being read could still turn out to be a `<meta>`
    /// start tag.
    fn could_be_meta_start_tag(&self) -> bool {
        return match self.state {
            TokenizerState::TagOpen => true,
            TokenizerState::Tag {
                closing: false,
                position: TagPosition::TagName,
            } => {
                !self.name_overflow
                    && self.name_length <= b"meta".len()
                    && b"meta".starts_with(&self.name[..self.name_length])
            }
            TokenizerState::Tag { closing: false, .. } => self.name_is(b"meta"),
            _ => false,
        };
    }

    /// Feeds `chunk` through the tokenizer, invoking `on_event` for each token event.
    ///
    /// Returns `Some(end_index)` if `on_event` returned [`ScanControl::Break`], where `end_index`
    /// is the index within `chunk` just past the byte that triggered the break (or at the text byte
    /// when broken during a `Data` skip).
    fn feed<F>(&mut self, chunk: &[u8], mut on_event: F) -> Option<usize>
    where
        F: FnMut(&Self, TokenEvent) -> ScanControl,
    {
        let mut index = 0;
        loop {
            let skip_result = self.skip(&chunk[index..], self.offset + index);
            match skip_result {
                SkipOutcome::Advanced(skipped) => index += skipped,
                SkipOutcome::TextAt { at, advance } => {
                    index += advance;
                    match on_event(self, TokenEvent::Text { at }) {
                        ScanControl::Break => {
                            self.offset += chunk.len();
                            return Some(index);
                        }
                        ScanControl::ContinueIgnoreText => self.ignore_text = true,
                        ScanControl::Continue => {}
                    }
                    if index < chunk.len() {
                        index += 1;
                    }
                    continue;
                }
            }
            let Some(&byte) = chunk.get(index) else {
                break;
            };
            if self.step(byte, self.offset + index, &mut on_event) {
                self.offset += chunk.len();
                return Some(index + 1);
            }
            index += 1;
        }
        self.offset += chunk.len();
        return None;
    }

    /// Skips runs of bytes that leave the tokenizer state unchanged using `memchr`.
    fn skip(&mut self, rest: &[u8], position: usize) -> SkipOutcome {
        return match self.state {
            TokenizerState::Plaintext => SkipOutcome::Advanced(rest.len()),
            TokenizerState::Data if self.template_depth > 0 || self.ignore_text => {
                SkipOutcome::Advanced(memchr(b'<', rest).unwrap_or(rest.len()))
            }
            TokenizerState::Data => {
                let skipped = memchr2(b'<', b'&', rest).unwrap_or(rest.len());
                let markup_follows = skipped < rest.len();
                if let Some(text) = self.text_start(&rest[..skipped], position, markup_follows) {
                    return SkipOutcome::TextAt {
                        at: text,
                        advance: text.saturating_sub(position),
                    };
                }
                self.free_whitespace += skipped;
                SkipOutcome::Advanced(skipped)
            }
            TokenizerState::BogusComment if !self.stop_on_cdata || self.cdata_matched >= 7 => {
                let skipped = memchr(b'>', rest).unwrap_or(rest.len());
                self.push_declaration(&rest[..skipped]);
                SkipOutcome::Advanced(skipped)
            }
            TokenizerState::Tag {
                position: TagPosition::QuotedDouble,
                ..
            } => SkipOutcome::Advanced(memchr(b'"', rest).unwrap_or(rest.len())),
            TokenizerState::Tag {
                position: TagPosition::QuotedSingle,
                ..
            } => SkipOutcome::Advanced(memchr(b'\'', rest).unwrap_or(rest.len())),
            TokenizerState::Comment(_) => {
                let skipped = memchr3(b'-', b'!', b'>', rest).unwrap_or(rest.len());
                if skipped != 0 {
                    self.state = TokenizerState::Comment(CommentState::Text);
                }
                SkipOutcome::Advanced(skipped)
            }
            TokenizerState::RawText { .. } if !self.recent_holds_sequence_start() => {
                let skipped = match self.name_is(b"script") {
                    true => memchr2(b'<', b'-', rest).unwrap_or(rest.len()),
                    false => memchr(b'<', rest).unwrap_or(rest.len()),
                };
                if skipped != 0 {
                    self.recent_length = 0;
                }
                SkipOutcome::Advanced(skipped)
            }
            _ => SkipOutcome::Advanced(0),
        };
    }

    /// Dispatches `event` to `on_event`, returning `true` if scanning should stop.
    fn dispatch<F>(&mut self, event: TokenEvent, on_event: &mut F) -> bool
    where
        F: FnMut(&Self, TokenEvent) -> ScanControl,
    {
        return match on_event(self, event) {
            ScanControl::Continue => false,
            ScanControl::ContinueIgnoreText => {
                self.ignore_text = true;
                false
            }
            ScanControl::Break => true,
        };
    }

    /// Consumes a single byte at document `offset`, returning `true` if scanning should stop.
    fn step<F>(&mut self, byte: u8, offset: usize, on_event: &mut F) -> bool
    where
        F: FnMut(&Self, TokenEvent) -> ScanControl,
    {
        match self.state {
            TokenizerState::Plaintext => {}

            TokenizerState::Data => match byte {
                b'<' => self.open_markup(offset),
                b'&' if self.template_depth == 0 && !self.ignore_text => {
                    self.markup_start = offset;
                    self.state = TokenizerState::CharacterReference {
                        name: [0; MAX_REFERENCE],
                        length: 0,
                    };
                }
                _ => {}
            },

            TokenizerState::CharacterReference { mut name, length } => {
                let continues = byte.is_ascii_alphanumeric() || (length == 0 && byte == b'#');
                if continues && length < MAX_REFERENCE {
                    name[length] = byte;
                    self.state = TokenizerState::CharacterReference {
                        name,
                        length: length + 1,
                    };
                    return false;
                }
                if !is_whitespace_reference(&name[..length], byte == b';') {
                    self.state = TokenizerState::Data;
                    return self.dispatch(
                        TokenEvent::Text {
                            at: self.markup_start,
                        },
                        on_event,
                    );
                } else if byte == b';' {
                    self.state = TokenizerState::Data;
                } else if !matches!(byte, b'<' | b'&' | b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') {
                    self.state = TokenizerState::Data;
                    return self.dispatch(TokenEvent::Text { at: offset }, on_event);
                } else {
                    // The whitespace reference ends before this byte, which is read as Data.
                    self.state = TokenizerState::Data;
                    return self.step(byte, offset, on_event);
                }
            }

            TokenizerState::TagOpen => {
                if !matches!(byte, b'!' | b'/' | b'?') && !byte.is_ascii_alphabetic() {
                    if self.template_depth == 0 && !self.ignore_text {
                        self.state = TokenizerState::Data;
                        return self.dispatch(
                            TokenEvent::Text {
                                at: self.markup_start,
                            },
                            on_event,
                        );
                    }
                    if byte == b'<' {
                        self.open_markup(offset);
                    } else {
                        self.state = TokenizerState::Data;
                    }
                    return false;
                }
                match byte {
                    b'!' => self.state = TokenizerState::MarkupDeclarationOpen { dashes: 0 },
                    b'/' => self.state = TokenizerState::EndTagOpen,
                    b'?' => self.state = TokenizerState::BogusComment,
                    _ => {
                        self.push_name(byte);
                        self.state = TokenizerState::Tag {
                            closing: false,
                            position: TagPosition::TagName,
                        };
                    }
                }
            }

            TokenizerState::EndTagOpen => match byte {
                // `</>` is dropped altogether.
                b'>' => self.state = TokenizerState::Data,
                _ if byte.is_ascii_alphabetic() => {
                    self.push_name(byte);
                    self.state = TokenizerState::Tag {
                        closing: true,
                        position: TagPosition::TagName,
                    };
                }
                // `</` followed by anything but a letter is a bogus comment.
                _ => self.state = TokenizerState::BogusComment,
            },

            TokenizerState::Tag { closing, position } => {
                if tag_closes_on(position, byte) {
                    if closing {
                        if self.closing_raw_text {
                            self.closing_raw_text = false;
                            self.state = TokenizerState::Data;
                            return self
                                .dispatch(TokenEvent::RawTextEnd { end: offset + 1 }, on_event);
                        }
                        let tag = self.tag_class();
                        if tag == TagClass::Template {
                            self.template_depth = next_template_depth(self.template_depth, false);
                        }
                        let stop = self.dispatch(
                            TokenEvent::EndTag {
                                start: self.markup_start,
                                end: offset + 1,
                                tag,
                            },
                            on_event,
                        );
                        self.state = TokenizerState::Data;
                        return stop;
                    }

                    if position == TagPosition::AttributeName && self.name_is(b"html") {
                        self.end_html_attribute();
                    }
                    if !self.name_checked {
                        self.name_checked = true;
                        let tag = self.tag_class();
                        if self.dispatch(
                            TokenEvent::StartTagName {
                                start: self.markup_start,
                                tag,
                            },
                            on_event,
                        ) {
                            return true;
                        }
                    }
                    let tag = self.tag_class();
                    let self_closing = position == TagPosition::SelfClosing;
                    let html_is_amp = self.html_is_amp;
                    let is_title = self.name_is(b"title");
                    let is_raw_text = self.is_raw_text_element();
                    if self.dispatch(
                        TokenEvent::StartTagEnd {
                            start: self.markup_start,
                            end: offset + 1,
                            tag,
                            self_closing,
                            html_is_amp,
                            is_title,
                            is_raw_text,
                        },
                        on_event,
                    ) {
                        return true;
                    }
                    if tag == TagClass::Template {
                        self.template_depth = next_template_depth(self.template_depth, true);
                        self.state = TokenizerState::Data;
                    } else if tag == TagClass::Plaintext {
                        self.state = TokenizerState::Plaintext;
                    } else if is_raw_text {
                        self.recent_length = 0;
                        self.state = TokenizerState::RawText {
                            script: ScriptState::Data,
                        };
                    } else {
                        self.state = TokenizerState::Data;
                    }
                    return false;
                }

                let next = step_tag_position(position, byte);
                if position == TagPosition::TagName && next == TagPosition::TagName {
                    self.push_name(byte);
                }
                if !closing
                    && position == TagPosition::TagName
                    && !self.name_checked
                    && (next != position || self.name_overflow)
                {
                    self.name_checked = true;
                    let tag = self.tag_class();
                    if self.dispatch(
                        TokenEvent::StartTagName {
                            start: self.markup_start,
                            tag,
                        },
                        on_event,
                    ) {
                        return true;
                    }
                }
                if !closing && self.name_is(b"html") && self.template_depth == 0 {
                    self.read_html_attribute(position, next, byte);
                }
                self.state = TokenizerState::Tag {
                    closing,
                    position: next,
                };
            }

            TokenizerState::MarkupDeclarationOpen { dashes } => {
                match step_markup_decl_open(dashes, byte) {
                    MarkupDeclAction::SawOneDash => {
                        self.state = TokenizerState::MarkupDeclarationOpen { dashes: 1 };
                    }
                    MarkupDeclAction::EnterComment => {
                        self.state = TokenizerState::Comment(CommentState::OpenDash2);
                    }
                    MarkupDeclAction::CloseEmpty => {
                        self.state = TokenizerState::Data;
                        return self.dispatch(
                            TokenEvent::FreeMarkupEnd {
                                start: self.markup_start,
                                end: offset + 1,
                                is_doctype: false,
                                is_html_doctype: false,
                            },
                            on_event,
                        );
                    }
                    MarkupDeclAction::EnterDeclaration => {
                        self.declaration_open = true;
                        self.push_declaration(&[byte]);
                        self.cdata_matched = match self.stop_on_cdata {
                            true => step_cdata_prefix(0, byte),
                            false => 0xFF,
                        };
                        self.state = TokenizerState::BogusComment;
                    }
                    MarkupDeclAction::EnterBogusComment => {
                        self.cdata_matched = 0xFF;
                        self.state = TokenizerState::BogusComment;
                    }
                }
            }

            TokenizerState::Comment(comment_state) => {
                if comment_closes_on(comment_state, byte) {
                    self.state = TokenizerState::Data;
                    return self.dispatch(
                        TokenEvent::FreeMarkupEnd {
                            start: self.markup_start,
                            end: offset + 1,
                            is_doctype: false,
                            is_html_doctype: false,
                        },
                        on_event,
                    );
                }
                self.state = TokenizerState::Comment(step_comment(comment_state, byte));
            }

            TokenizerState::BogusComment => {
                if byte == b'>' {
                    let is_doctype = self.is_doctype();
                    let is_html_doctype = self.is_html_doctype();
                    self.state = TokenizerState::Data;
                    return self.dispatch(
                        TokenEvent::FreeMarkupEnd {
                            start: self.markup_start,
                            end: offset + 1,
                            is_doctype,
                            is_html_doctype,
                        },
                        on_event,
                    );
                }
                self.push_declaration(&[byte]);
                if self.stop_on_cdata && self.cdata_matched < 7 {
                    self.cdata_matched = step_cdata_prefix(self.cdata_matched, byte);
                    if self.cdata_matched == 7 {
                        return self.dispatch(
                            TokenEvent::Cdata {
                                start: self.markup_start,
                            },
                            on_event,
                        );
                    }
                }
            }

            TokenizerState::RawText { script } => {
                return self.step_raw_text(script, byte, offset, on_event);
            }
        }
        return false;
    }

    fn step_raw_text<F>(
        &mut self,
        script: ScriptState,
        byte: u8,
        offset: usize,
        on_event: &mut F,
    ) -> bool
    where
        F: FnMut(&Self, TokenEvent) -> ScanControl,
    {
        self.push_recent(byte.to_ascii_lowercase());
        let is_script = self.name_is(b"script");
        let delimiter = matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>');

        let sees_comment_open = is_script && self.recent_ends_with(&[b"<!--"], false);
        let sees_comment_close = is_script && self.recent_ends_with(&[b"-->"], false);
        let sees_script_open = is_script && delimiter && self.recent_ends_with(&[b"<script"], true);
        let sees_end_tag =
            delimiter && self.recent_ends_with(&[b"</", &self.name[..self.name_length]], true);

        match step_raw_text_state(
            script,
            is_script,
            sees_comment_open,
            sees_comment_close,
            sees_script_open,
            sees_end_tag,
            byte == b'>',
        ) {
            RawTextAction::StayData => {
                self.state = TokenizerState::RawText {
                    script: ScriptState::Data,
                };
            }
            RawTextAction::StayEscaped => {
                self.state = TokenizerState::RawText {
                    script: ScriptState::Escaped,
                };
            }
            RawTextAction::StayDoubleEscaped => {
                self.state = TokenizerState::RawText {
                    script: ScriptState::DoubleEscaped,
                };
            }
            RawTextAction::CloseImmediate => {
                self.state = TokenizerState::Data;
                return self.dispatch(TokenEvent::RawTextEnd { end: offset + 1 }, on_event);
            }
            RawTextAction::EnterClosingTag => {
                let position = match byte {
                    b'/' => TagPosition::SelfClosing,
                    _ => TagPosition::BeforeAttributeName,
                };
                self.closing_raw_text = true;
                self.state = TokenizerState::Tag {
                    closing: true,
                    position,
                };
            }
        }
        return false;
    }

    fn open_markup(&mut self, offset: usize) {
        self.markup_start = offset;
        self.name_length = 0;
        self.name_overflow = false;
        self.name_checked = false;
        self.closing_raw_text = false;
        self.declaration_length = 0;
        self.declaration_open = false;
        self.cdata_matched = 0xFF;
        self.attribute_length = 0;
        self.attribute_overflow = false;
        self.html_is_amp = false;
        self.state = TokenizerState::TagOpen;
    }

    fn push_name(&mut self, byte: u8) {
        if self.name_length < MAX_TAG_NAME {
            self.name[self.name_length] = byte.to_ascii_lowercase();
            self.name_length += 1;
        } else {
            self.name_overflow = true;
        }
    }

    fn read_html_attribute(&mut self, position: TagPosition, next: TagPosition, byte: u8) {
        match (position, next) {
            (TagPosition::AttributeName, TagPosition::AttributeName) => self.push_attribute(byte),
            (_, TagPosition::AttributeName) => {
                self.attribute_length = 0;
                self.attribute_overflow = false;
                self.push_attribute(byte);
            }
            (TagPosition::AttributeName, _) => self.end_html_attribute(),
            _ => {}
        }
    }

    fn push_attribute(&mut self, byte: u8) {
        if self.attribute_length < MAX_ATTRIBUTE {
            self.attribute[self.attribute_length] = byte.to_ascii_lowercase();
            self.attribute_length += 1;
        } else {
            self.attribute_overflow = true;
        }
    }

    fn end_html_attribute(&mut self) {
        let attribute = &self.attribute[..self.attribute_length];
        if !self.attribute_overflow && AMP_ATTRIBUTES.contains(&attribute) {
            self.html_is_amp = true;
        }
        self.attribute_length = 0;
        self.attribute_overflow = false;
    }

    fn push_declaration(&mut self, bytes: &[u8]) {
        let taken = bytes.len().min(MAX_DECLARATION - self.declaration_length);
        for (slot, byte) in self.declaration[self.declaration_length..]
            .iter_mut()
            .zip(&bytes[..taken])
        {
            *slot = byte.to_ascii_lowercase();
        }
        self.declaration_length += taken;
    }

    fn is_doctype(&self) -> bool {
        return self.declaration_open
            && self.declaration[..self.declaration_length].starts_with(b"doctype");
    }

    fn is_html_doctype(&self) -> bool {
        if !self.declaration_open {
            return false;
        }
        let Some(rest) = self.declaration[..self.declaration_length].strip_prefix(b"doctype")
        else {
            return false;
        };
        let rest = rest.trim_ascii_start();
        let Some(after) = rest.strip_prefix(b"html") else {
            return false;
        };
        return after
            .first()
            .is_none_or(|byte| return byte.is_ascii_whitespace());
    }

    fn recent_holds_sequence_start(&self) -> bool {
        return self.recent[..self.recent_length]
            .iter()
            .any(|&byte| return byte == b'<' || byte == b'-');
    }

    fn push_recent(&mut self, byte: u8) {
        if self.recent_length == MAX_RECENT {
            self.recent.copy_within(1.., 0);
            self.recent_length -= 1;
        }
        self.recent[self.recent_length] = byte;
        self.recent_length += 1;
    }

    fn recent_ends_with(&self, parts: &[&[u8]], delimited: bool) -> bool {
        let recent = &self.recent[..self.recent_length - usize::from(delimited)];
        let total: usize = parts.iter().map(|part| return part.len()).sum();
        if recent.len() < total {
            return false;
        }
        let mut index = recent.len() - total;
        for part in parts {
            if &recent[index..index + part.len()] != *part {
                return false;
            }
            index += part.len();
        }
        return true;
    }

    /// The offset from the start of the document of the first byte of `text`, read in `Data` from
    /// `position` on, that is neither whitespace nor part of a leading UTF-8 BOM.
    fn text_start(&mut self, text: &[u8], position: usize, markup_follows: bool) -> Option<usize> {
        const BOM: &[u8] = b"\xEF\xBB\xBF";
        let mut skipped = 0;
        if self.track_bom && position == self.mark_length && position < BOM.len() {
            let mark = &BOM[position..];
            let common = text.len().min(mark.len());
            let broken =
                text[..common] != mark[..common] || (common < mark.len() && markup_follows);
            match broken {
                true if position > 0 => return Some(0),
                true => {}
                false => {
                    self.mark_length += common;
                    skipped = common;
                }
            }
        }
        return text[skipped..]
            .iter()
            .position(|&byte| return !matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' '))
            .map(|index| return position + skipped + index);
    }
}

enum SkipOutcome {
    Advanced(usize),
    TextAt { at: usize, advance: usize },
}

/// Streaming head scanner built on [`Tokenizer`] and the FSM gates in [`super::fsm`].
///
/// Used by both [`super::InjectionStrategy::HeadCloseTag`] and
/// [`super::InjectionStrategy::HeadOpenTag`].
pub(super) struct HeadScanner {
    tokenizer: Tokenizer,
    strategy: Strategy,
    phase: Phase,
    entered_body: bool,
    amp: bool,
    strong_evidence: bool,
    html_evidence: Option<usize>,
    significant_html_evidence: Option<usize>,
    significant_head_start: Option<usize>,
    head_start: Option<usize>,
    free_markup: usize,
    prologue_end: usize,
    prologue_open: bool,
    found_start: usize,
    found_significant: usize,
    found_breaks: bool,
}

impl HeadScanner {
    #[cfg(test)]
    pub(super) fn new() -> Self {
        return Self::with_strategy(Strategy::HeadOpenTag);
    }

    pub(super) fn with_strategy(strategy: Strategy) -> Self {
        return Self {
            tokenizer: Tokenizer::new(0, true, false),
            strategy,
            phase: Phase::SearchingHead,
            entered_body: false,
            amp: false,
            strong_evidence: false,
            html_evidence: None,
            significant_html_evidence: None,
            significant_head_start: None,
            head_start: None,
            free_markup: 0,
            prologue_end: 0,
            prologue_open: true,
            found_start: 0,
            found_significant: 0,
            found_breaks: false,
        };
    }

    #[cfg(test)]
    pub(super) fn html_evidence(&self) -> Option<usize> {
        return self.html_evidence;
    }

    pub(super) fn offset(&self) -> usize {
        return self.tokenizer.offset;
    }

    pub(super) fn prologue_end(&self) -> usize {
        return self.prologue_end;
    }

    pub(super) fn significant_html_evidence(&self) -> Option<usize> {
        return self.significant_html_evidence;
    }

    pub(super) fn significant_evidence(&self) -> Option<usize> {
        return match (self.significant_html_evidence, self.significant_head_start) {
            (Some(html), Some(head)) => Some(html.min(head)),
            (html, head) => html.or(head),
        };
    }

    fn total_free(&self) -> usize {
        return self.tokenizer.free_whitespace + self.free_markup;
    }

    pub(super) fn significant_scanned(&self) -> usize {
        let free = self.total_free();
        return match self.tokenizer.state {
            TokenizerState::TagOpen
            | TokenizerState::EndTagOpen
            | TokenizerState::MarkupDeclarationOpen { .. }
            | TokenizerState::Comment(_)
            | TokenizerState::BogusComment => self.tokenizer.markup_start - free,
            _ => self.tokenizer.offset - free,
        };
    }

    pub(super) fn significant_pending_tag_start(&self) -> Option<usize> {
        let free = self.total_free();
        return self.pending_tag_start().map(|start| return start - free);
    }

    pub(super) fn pending_point_start(&self) -> Option<usize> {
        if self.tokenizer.template_depth > 0 || !self.is_searching() {
            return None;
        }
        let body_mode = self.phase == Phase::BodyRecovery;
        let may_close_head = |complete: bool| {
            return !body_mode
                && !self.tokenizer.name_overflow
                && CLOSES_HEAD.iter().any(|name| {
                    let read = &self.tokenizer.name[..self.tokenizer.name_length];
                    return match complete {
                        true => *name == read,
                        false => name.starts_with(read),
                    };
                });
        };
        return match self.tokenizer.state {
            TokenizerState::TagOpen | TokenizerState::CharacterReference { .. } => {
                Some(self.tokenizer.markup_start)
            }
            TokenizerState::EndTagOpen if !body_mode => Some(self.tokenizer.markup_start),
            TokenizerState::Tag {
                closing: false,
                position: TagPosition::TagName,
            } if !self.tokenizer.name_checked => Some(self.tokenizer.markup_start),
            TokenizerState::Tag {
                closing: true,
                position: TagPosition::TagName,
            } if may_close_head(false) => Some(self.tokenizer.markup_start),
            TokenizerState::Tag { closing: true, .. } if may_close_head(true) => {
                Some(self.tokenizer.markup_start)
            }
            _ => None,
        };
    }

    pub(super) fn pending_tag_start(&self) -> Option<usize> {
        return match self.tokenizer.state {
            TokenizerState::TagOpen
            | TokenizerState::Tag {
                closing: false,
                position: TagPosition::TagName,
            } => Some(self.tokenizer.markup_start),
            TokenizerState::Tag { closing: false, .. } if self.tokenizer.name_is(b"head") => {
                Some(self.tokenizer.markup_start)
            }
            _ => None,
        };
    }

    pub(super) fn may_inject_at_end(&self) -> bool {
        return self.tokenizer.state == TokenizerState::Data
            && can_inject_at_eof(
                self.phase,
                self.tokenizer.context(),
                self.tokenizer.template_depth,
                self.amp,
                self.strong_evidence,
            );
    }

    pub(super) fn in_body(&self) -> bool {
        return self.entered_body;
    }

    pub(super) fn found_significant(&self) -> usize {
        return self.found_significant;
    }

    pub(super) fn is_searching(&self) -> bool {
        return matches!(self.phase, Phase::SearchingHead | Phase::BodyRecovery)
            && self.tokenizer.state != TokenizerState::Plaintext;
    }

    /// Scans the next chunk of the document, returning where the snippet goes if decided within it.
    pub(super) fn scan(&mut self, chunk: &[u8]) -> Option<HeadPoint> {
        if !self.is_searching() {
            self.tokenizer.offset += chunk.len();
            return None;
        }

        let strategy = self.strategy;
        let mut phase = self.phase;
        let mut entered_body = self.entered_body;
        let mut amp = self.amp;
        let mut strong_evidence = self.strong_evidence;
        let mut html_evidence = self.html_evidence;
        let mut significant_html_evidence = self.significant_html_evidence;
        let mut significant_head_start = self.significant_head_start;
        let mut head_start = self.head_start;
        let mut free_markup = self.free_markup;
        let mut prologue_end = self.prologue_end;
        let mut prologue_open = self.prologue_open;
        let mut found_start = self.found_start;
        let mut found_breaks = self.found_breaks;

        let break_end = self.tokenizer.feed(chunk, |tok, event| {
            let free = tok.free_whitespace + free_markup;
            let ctx = tok.context();
            let depth = tok.template_depth;
            match event {
                TokenEvent::FreeMarkupEnd {
                    start,
                    end,
                    is_doctype,
                    is_html_doctype,
                } => {
                    if is_doctype && depth == 0 && prologue_open {
                        prologue_end = end;
                    }
                    if is_html_doctype {
                        if significant_html_evidence.is_none() {
                            significant_html_evidence = Some(start - free);
                        }
                        if depth == 0 {
                            strong_evidence = true;
                            if prologue_open {
                                prologue_end = end;
                            }
                        }
                    }
                    free_markup += end - start;
                    return ScanControl::Continue;
                }

                TokenEvent::Text { at } => {
                    let action =
                        decide_non_whitespace_text(phase, ctx, depth, amp, strong_evidence);
                    match action {
                        InjectionAction::InjectBefore => {
                            prologue_open = false;
                            found_start = at;
                            found_breaks = true;
                            phase = Phase::Found;
                            return ScanControl::Break;
                        }
                        InjectionAction::Stop => {
                            prologue_open = false;
                            phase = Phase::Stopped;
                            return ScanControl::Break;
                        }
                        _ => return ScanControl::Continue,
                    }
                }

                TokenEvent::StartTagName { start, tag } => {
                    if html_evidence.is_none() && matches!(tag, TagClass::Html | TagClass::Meta) {
                        html_evidence = Some(start);
                    }
                    if significant_html_evidence.is_none()
                        && matches!(tag, TagClass::Html | TagClass::Meta)
                    {
                        significant_html_evidence = Some(start - free);
                    }
                    if strategy == Strategy::HeadCloseTag
                        && head_start.is_none()
                        && tag == TagClass::Head
                    {
                        head_start = Some(start);
                        significant_head_start = Some(start - free);
                    }
                    if depth == 0 && phase == Phase::SearchingHead {
                        if matches!(tag, TagClass::Html | TagClass::Head) {
                            strong_evidence = true;
                        }
                        if tag == TagClass::Body {
                            strong_evidence = true;
                            if significant_html_evidence.is_none() {
                                significant_html_evidence = Some(start - free);
                            }
                        }
                        if tag != TagClass::Html {
                            prologue_open = false;
                        }
                    }
                    let action =
                        decide_start_tag_name(phase, ctx, depth, amp, strong_evidence, tag);
                    match action {
                        InjectionAction::InjectBefore => {
                            found_start = start;
                            found_breaks = true;
                            phase = Phase::Found;
                            return ScanControl::Break;
                        }
                        InjectionAction::EnterBodyRecovery => {
                            prologue_open = false;
                            phase = Phase::BodyRecovery;
                            entered_body = true;
                            return ScanControl::ContinueIgnoreText;
                        }
                        InjectionAction::Stop => {
                            phase = Phase::Stopped;
                            return ScanControl::Break;
                        }
                        _ => return ScanControl::Continue,
                    }
                }

                TokenEvent::StartTagEnd {
                    start,
                    end,
                    tag,
                    self_closing,
                    html_is_amp,
                    ..
                } => {
                    let action = decide_start_tag_end(
                        strategy,
                        phase,
                        ctx,
                        depth,
                        amp,
                        html_is_amp,
                        self_closing,
                        tag,
                    );
                    match action {
                        InjectionAction::InjectAfter => {
                            found_start = start;
                            found_breaks = false;
                            phase = Phase::Found;
                            return ScanControl::Break;
                        }
                        InjectionAction::Stop => {
                            if tag == TagClass::Html && html_is_amp && depth == 0 {
                                amp = true;
                            }
                            phase = Phase::Stopped;
                            return ScanControl::Break;
                        }
                        _ => {
                            if tag == TagClass::Html
                                && depth == 0
                                && phase == Phase::SearchingHead
                                && prologue_open
                            {
                                prologue_end = end;
                            }
                            return ScanControl::Continue;
                        }
                    }
                }

                TokenEvent::EndTag { start, tag, .. } => {
                    let action =
                        decide_end_tag(strategy, phase, ctx, depth, amp, strong_evidence, tag);
                    match action {
                        InjectionAction::InjectBefore => {
                            if strategy == Strategy::HeadCloseTag && tag == TagClass::Head {
                                if significant_head_start.is_none() {
                                    significant_head_start = Some(start - free);
                                }
                                found_start = start;
                                found_breaks = false;
                            } else {
                                prologue_open = false;
                                found_start = start;
                                found_breaks = true;
                            }
                            phase = Phase::Found;
                            return ScanControl::Break;
                        }
                        InjectionAction::EnterBodyRecovery => {
                            prologue_open = false;
                            phase = Phase::BodyRecovery;
                            entered_body = true;
                            return ScanControl::ContinueIgnoreText;
                        }
                        InjectionAction::Stop => {
                            phase = Phase::Stopped;
                            return ScanControl::Break;
                        }
                        _ => return ScanControl::Continue,
                    }
                }

                TokenEvent::RawTextEnd { .. } | TokenEvent::Cdata { .. } => {
                    return ScanControl::Continue;
                }
            }
        });

        self.phase = phase;
        self.entered_body = entered_body;
        self.amp = amp;
        self.strong_evidence = strong_evidence;
        self.html_evidence = html_evidence;
        self.significant_html_evidence = significant_html_evidence;
        self.significant_head_start = significant_head_start;
        self.head_start = head_start;
        self.free_markup = free_markup;
        self.prologue_end = prologue_end;
        self.prologue_open = prologue_open;
        self.found_start = found_start;
        self.found_breaks = found_breaks;

        if self.phase == Phase::Found {
            let end = break_end.unwrap_or(0);
            let free = self.total_free();
            self.found_significant = self.found_start - free.min(self.found_start);
            return Some(HeadPoint {
                start: self.found_start,
                end,
                breaks: self.found_breaks,
            });
        }
        return None;
    }
}

/// Returns where to inject the snippet within `window`, the first bytes of the document, given
/// `head_end`, the index just past the `<head>` start tag (or the implied head start). `complete`
/// tells whether `window` is the whole document; when it is not, it must hold at least
/// [`DOCUMENT_CHARSET_SCAN_LIMIT`] bytes.
///
/// Drives the exact same unified [`Tokenizer`] as [`HeadScanner`], placing the snippet after the
/// last `<meta>` declaring character encoding, `X-UA-Compatible`, or `Content-Security-Policy`
/// within the head walk, while never pushing an encoding declaration out of the prescan window.
pub(super) fn find_injection_point(window: &[u8], head_end: usize, complete: bool) -> Placement {
    let window = &window[..window.len().min(WALK_LIMIT)];
    let more = !complete && window.len() < WALK_LIMIT;
    debug_assert!(complete || window.len() >= DOCUMENT_CHARSET_SCAN_LIMIT);
    let charset_window = &window[..window.len().min(DOCUMENT_CHARSET_SCAN_LIMIT)];
    let declares_within = |start: usize, end: usize| {
        let end = end.min(charset_window.len());
        return contains_encoding_declaration(&charset_window[start.min(end)..end]);
    };

    let mut point = head_end;
    let mut declared = contains_encoding_declaration(&window[..head_end]);
    let mut leading = true;
    // When skipping a raw-text element (`<script>`, `<title>`, `<style>`, `<noframes>`,
    // `<noscript>`) or `<template>` directly inside `<head>`: `(tag_start, content_start)`.
    let mut open_element: Option<(usize, usize)> = None;
    let mut stop: Option<usize> = None;

    let mut tokenizer = Tokenizer::new(head_end, false, true);
    tokenizer.feed(&window[head_end..], |tok, event| {
        // While inside a top-level raw-text or template element, wait for it to close.
        if let Some((elem_tag_start, elem_content_start)) = open_element {
            match event {
                TokenEvent::RawTextEnd { end } if tok.template_depth == 0 => {
                    if declares_within(elem_content_start, end) {
                        declared = true;
                        point = end;
                    }
                    open_element = None;
                }
                TokenEvent::EndTag {
                    end,
                    tag: TagClass::Template,
                    ..
                } if tok.template_depth == 0 => {
                    if declares_within(elem_content_start, end) {
                        declared = true;
                        point = end;
                    }
                    open_element = None;
                }
                TokenEvent::Cdata { .. } => {
                    stop = Some(elem_tag_start);
                    return ScanControl::Break;
                }
                TokenEvent::StartTagEnd {
                    tag: TagClass::Plaintext,
                    ..
                } => {
                    stop = Some(elem_tag_start);
                    return ScanControl::Break;
                }
                TokenEvent::StartTagEnd {
                    tag: TagClass::Foreign,
                    self_closing: false,
                    ..
                } => {
                    stop = Some(elem_tag_start);
                    return ScanControl::Break;
                }
                _ => {}
            }
            return ScanControl::Continue;
        }

        match event {
            TokenEvent::Text { at } => {
                stop = Some(at);
                return ScanControl::Break;
            }
            TokenEvent::Cdata { start } => {
                stop = Some(start);
                return ScanControl::Break;
            }
            TokenEvent::EndTag { start, tag, .. } => {
                if decide_head_walk_end_tag(
                    tag,
                    start as u64,
                    DOCUMENT_CHARSET_SCAN_LIMIT as u64,
                    leading,
                ) {
                    stop = Some(start);
                    return ScanControl::Break;
                }
            }
            TokenEvent::StartTagEnd {
                start,
                end,
                tag,
                is_title,
                is_raw_text,
                ..
            } => match decide_head_walk_start_tag(
                tag,
                is_title,
                is_raw_text,
                start as u64,
                DOCUMENT_CHARSET_SCAN_LIMIT as u64,
                leading,
            ) {
                HeadWalkAction::Ignore => return ScanControl::Continue,
                HeadWalkAction::CheckMeta => {
                    let kind = meta_kind(&window[start..end]);
                    declared |= kind == MetaKind::Encoding;
                    if kind != MetaKind::Other {
                        point = end;
                    }
                }
                HeadWalkAction::EnterOpenElement => {
                    if !is_title {
                        leading = false;
                    }
                    open_element = Some((start, end));
                }
                HeadWalkAction::ContinueNonLeading => {
                    leading = false;
                }
                HeadWalkAction::Stop => {
                    stop = Some(start);
                    return ScanControl::Break;
                }
            },
            TokenEvent::FreeMarkupEnd { .. }
            | TokenEvent::StartTagName { .. }
            | TokenEvent::RawTextEnd { .. } => {}
        }
        return ScanControl::Continue;
    });

    let stop = match stop {
        Some(stop) => stop,
        None => {
            if let Some((elem_tag_start, elem_content_start)) = open_element {
                if more && (leading || declares_within(elem_content_start, window.len())) {
                    return Placement::NeedMore;
                }
                elem_tag_start
            } else {
                match tokenizer.state {
                    TokenizerState::Data => {
                        if more && leading {
                            return Placement::NeedMore;
                        }
                        window.len()
                    }
                    TokenizerState::CharacterReference { name, length } => {
                        if more {
                            if leading {
                                return Placement::NeedMore;
                            }
                            window.len()
                        } else if !is_whitespace_reference(&name[..length], false) {
                            tokenizer.markup_start
                        } else {
                            window.len()
                        }
                    }
                    TokenizerState::TagOpen
                    | TokenizerState::EndTagOpen
                    | TokenizerState::Tag { .. }
                    | TokenizerState::MarkupDeclarationOpen { .. }
                    | TokenizerState::Comment(_)
                    | TokenizerState::BogusComment => {
                        let start = tokenizer.markup_start;
                        let walked = leading || start < DOCUMENT_CHARSET_SCAN_LIMIT;
                        if more && walked && (leading || tokenizer.could_be_meta_start_tag()) {
                            return Placement::NeedMore;
                        }
                        start
                    }
                    TokenizerState::RawText { .. } | TokenizerState::Plaintext => window.len(),
                }
            }
        }
    };

    if !declared && declares_within(stop, charset_window.len()) {
        return Placement::Decline;
    }
    return Placement::At(point);
}

/// Whether the character reference whose name follows the `&`, ended by a `;` when `terminated`,
/// decodes to whitespace: a numeric one to a tab, a line feed, a form feed, a carriage return or a
/// space (its `;` optional, as the parser has it), or `&Tab;` or `&NewLine;`.
fn is_whitespace_reference(name: &[u8], terminated: bool) -> bool {
    let number = match name {
        [b'#', b'x' | b'X', digits @ ..] if !digits.is_empty() => {
            digits.iter().try_fold(0u32, |n, &b| {
                return n.checked_mul(16)?.checked_add((b as char).to_digit(16)?);
            })
        }
        [b'#', digits @ ..] if !digits.is_empty() => digits.iter().try_fold(0u32, |n, &b| {
            return n.checked_mul(10)?.checked_add((b as char).to_digit(10)?);
        }),
        b"Tab" | b"NewLine" => return terminated,
        _ => return false,
    };
    return matches!(number, Some(0x09 | 0x0A | 0x0C | 0x0D | 0x20));
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::string::String;
    use alloc::vec::Vec;

    #[test]
    fn meta_with_charset() {
        test_injector(
            "<html><head><meta charset='utf-8'></head></html>",
            "<html><head><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn meta_with_http_equiv_content_type() {
        test_injector(
            "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8'></head></html>",
            "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn spaces_around_attribute_equal_sign() {
        test_injector(
            "<html><head><meta charset = 'utf-8'></head></html>",
            "<html><head><meta charset = 'utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn unquoted_attribute_value() {
        test_injector(
            "<html><head><meta charset=utf-8></head></html>",
            "<html><head><meta charset=utf-8>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn meta_without_encoding_declaration_does_not_hide_a_later_one() {
        // Attributes that merely contain 'charset', and `http-equiv` values other than
        // 'content-type', are not encoding declarations: the snippet must still land after the
        // actual one.
        test_injector(
            "<html><head><meta data-charset='x'><meta charset='utf-8'></head></html>",
            "<html><head><meta data-charset='x'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><meta http-equiv='refresh' content='0'><meta charset='utf-8'></head></html>",
            "<html><head><meta http-equiv='refresh' content='0'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn meta_declaring_no_encoding_does_not_hide_a_later_one() {
        // An empty `charset`, and a `http-equiv='content-type'` whose `content` carries no charset
        // parameter, give the browser no encoding: it keeps looking, and so must the snippet.
        test_injector(
            "<html><head><meta charset=''><meta charset='utf-8'></head></html>",
            "<html><head><meta charset=''><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><meta http-equiv='content-type' content='text/html'><meta charset='utf-8'></head></html>",
            "<html><head><meta http-equiv='content-type' content='text/html'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><meta http-equiv='content-type'><meta charset='utf-8'></head></html>",
            "<html><head><meta http-equiv='content-type'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn meta_with_unknown_charset_does_not_hide_a_later_one() {
        // A label the browser cannot resolve to an encoding leaves its prescan looking for the real
        // declaration, so injecting after it would push that declaration out of the window.
        test_injector(
            "<html><head><meta charset='bogus'><meta charset='utf-8'></head></html>",
            "<html><head><meta charset='bogus'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><meta http-equiv='content-type' content='text/html; charset=bogus'><meta charset='utf-8'></head></html>",
            "<html><head><meta http-equiv='content-type' content='text/html; charset=bogus'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn unusual_but_valid_encoding_labels_are_declarations() {
        // The label set is the WHATWG one, not just 'utf-8': matching is case insensitive and
        // surrounding whitespace is trimmed.
        for label in [
            "iso-8859-1",
            "latin1",
            "csisolatin1",
            "x-user-defined",
            "UTF-8",
            "  uTf-8\n",
            "windows-1252",
            "Shift_JIS",
        ] {
            test_injector(
                &alloc::format!("<html><head><meta charset='{label}'></head></html>"),
                &alloc::format!(
                    "<html><head><meta charset='{label}'>{{{{SNIPPET}}}}</head></html>"
                ),
            );
        }
    }

    #[test]
    fn content_type_charset_parameter() {
        // The `content` attribute may be written before `http-equiv`, and the charset parameter may
        // be quoted.
        test_injector(
            "<html><head><meta content='text/html; charset=utf-8' http-equiv='Content-Type'></head></html>",
            "<html><head><meta content='text/html; charset=utf-8' http-equiv='Content-Type'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><meta http-equiv='content-type' content=\"text/html; charset='utf-8'\"></head></html>",
            "<html><head><meta http-equiv='content-type' content=\"text/html; charset='utf-8'\">{{SNIPPET}}</head></html>",
        );
        // A `content` mentioning 'charset' without a value declares nothing: the snippet need not
        // stay behind it.
        test_injector(
            "<html><head><meta http-equiv='content-type' content='text/html; charset='></head></html>",
            "<html><head>{{SNIPPET}}<meta http-equiv='content-type' content='text/html; charset='></head></html>",
        );
    }

    #[test]
    fn attribute_order_decides_which_one_declares_the_encoding() {
        // The prescan reads the attributes in source order, and a `charset` naming no known encoding
        // discards the encoding the `content` value provided rather than falling back to it. The
        // browser goes on looking, so the snippet stays behind the declaration that follows.
        test_injector(
            "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8' charset='bogus'><meta charset='utf-8'></head></html>",
            "<html><head><meta http-equiv='content-type' content='text/html; charset=utf-8' charset='bogus'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // Written first, a bogus `charset` keeps the `content` value from providing one at all.
        test_injector(
            "<html><head><meta charset='bogus' http-equiv='content-type' content='text/html; charset=utf-8'><meta charset='utf-8'></head></html>",
            "<html><head><meta charset='bogus' http-equiv='content-type' content='text/html; charset=utf-8'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // A duplicate attribute is dropped, so the first `charset` is the one that counts, whether it
        // is the valid one or the bogus one.
        test_injector(
            "<html><head><meta charset='utf-8' charset='bogus'></head></html>",
            "<html><head><meta charset='utf-8' charset='bogus'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><meta charset='bogus' charset='utf-8'><meta charset='utf-8'></head></html>",
            "<html><head><meta charset='bogus' charset='utf-8'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // A `content` written before the `http-equiv` naming the pragma still declares the encoding.
        test_injector(
            "<html><head><meta content='text/html; charset=utf-8' http-equiv='content-type'></head></html>",
            "<html><head><meta content='text/html; charset=utf-8' http-equiv='content-type'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn inert_elements_are_not_injection_points() {
        // A script injected inside a `noscript` or a `template` would never run, but the encoding
        // prescan does honour a declaration written there, so the snippet goes after the element.
        test_injector(
            "<html><head><noscript><meta charset='utf-8'></noscript></head></html>",
            "<html><head><noscript><meta charset='utf-8'></noscript>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><template><meta charset='utf-8'></template></head></html>",
            "<html><head><template><meta charset='utf-8'></template>{{SNIPPET}}</head></html>",
        );
        // Without an encoding declaration inside, the earlier injection point still stands.
        test_injector(
            "<html><head><noscript><link rel='stylesheet' href='x.css'></noscript></head></html>",
            "<html><head>{{SNIPPET}}<noscript><link rel='stylesheet' href='x.css'></noscript></head></html>",
        );
        // Templates nest, so the outer closing tag is the one that ends the element.
        test_injector(
            "<html><head><template><template><meta charset='utf-8'></template></template></head></html>",
            "<html><head><template><template><meta charset='utf-8'></template></template>{{SNIPPET}}</head></html>",
        );
        // A declaration that follows the inert element is still the one to stay behind.
        test_injector(
            "<html><head><noscript><p>x</p></noscript><meta charset='utf-8'></head></html>",
            "<html><head><noscript><p>x</p></noscript><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn noframes_is_an_inert_element() {
        // `noframes` holds raw text, so the snippet cannot go inside it, but the encoding prescan
        // still honours a declaration written there.
        test_injector(
            "<html><head><noframes><meta charset='utf-8'></noframes></head></html>",
            "<html><head><noframes><meta charset='utf-8'></noframes>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><noframes>no frames here</noframes></head></html>",
            "<html><head>{{SNIPPET}}<noframes>no frames here</noframes></head></html>",
        );
    }

    #[test]
    fn noembed_is_an_inert_element() {
        // `noembed` holds raw text, and its content is only shown by a browser that cannot embed, so
        // the snippet cannot go inside it; the encoding prescan still honours a declaration there.
        // The head cannot hold one, so the declaration within is out of the head.
        test_injector(
            "<html><head><noembed><meta charset='utf-8'></noembed></head></html>",
            "<html><head><noembed><meta charset='utf-8'></noembed></head></html>",
        );
        test_injector(
            "<html><head></head><body><noembed><meta charset=utf-8></noembed>",
            "<html><head></head><body><noembed><meta charset=utf-8></noembed>",
        );
        test_injector(
            "<html><head><noembed>no embed here</noembed></head></html>",
            "<html><head>{{SNIPPET}}<noembed>no embed here</noembed></head></html>",
        );
    }

    #[test]
    fn literal_template_closing_tag_does_not_end_the_element() {
        // A `</template>` written within an attribute value or a raw text element is not markup, so
        // the outer one is the one that ends the element. Injecting at the literal occurrence would
        // land the snippet inside the attribute value or the script.
        test_injector(
            "<html><head><template><meta charset='utf-8'><div data-x=\"</template>\"></div></template></head></html>",
            "<html><head><template><meta charset='utf-8'><div data-x=\"</template>\"></div></template>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><template><meta charset='utf-8'><script>var x = \"</template>\";</script></template></head></html>",
            "<html><head><template><meta charset='utf-8'><script>var x = \"</template>\";</script></template>{{SNIPPET}}</head></html>",
        );
        // `noscript`, `noframes` and `noembed` hold raw text within a template as well, so a
        // `</template>` written in one of them is text too.
        test_injector(
            "<html><head><template><meta charset='utf-8'><noscript></template></noscript></template></head></html>",
            "<html><head><template><meta charset='utf-8'><noscript></template></noscript></template>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><template><meta charset='utf-8'><noembed></template></noembed></template></head></html>",
            "<html><head><template><meta charset='utf-8'><noembed></template></noembed></template>{{SNIPPET}}</head></html>",
        );
        // A nested template does pair up: its closing tag is markup, not text.
        test_injector(
            "<html><head><template><meta charset='utf-8'><template></template></template></head></html>",
            "<html><head><template><meta charset='utf-8'><template></template></template>{{SNIPPET}}</head></html>",
        );
        // A stray `<` within the template is text, and must not swallow the real closing tag.
        test_injector(
            "<html><head><template><meta charset='utf-8'>a < b</template></head></html>",
            "<html><head><template><meta charset='utf-8'>a < b</template>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn unterminated_inert_element() {
        // The closing tag being absent does not tell an unclosed element apart from one closing past
        // the end of the buffer: with an encoding declaration in the part we can see, there is no
        // point we can prove valid, so we decline rather than inject before that declaration.
        test_injector(
            "<html><head><template><meta charset='utf-8'>",
            "<html><head><template><meta charset='utf-8'>",
        );
        // Without a declaration inside, everything following is inert either way, so the point found
        // before the element still stands.
        test_injector(
            "<html><head><template><p>x</p>",
            "<html><head>{{SNIPPET}}<template><p>x</p>",
        );
        test_injector("<html><noscript><head>", "<html><noscript><head>");
    }

    #[test]
    fn several_tags_before_the_encoding_declaration() {
        test_injector(
            "<html><head><meta name='x'><meta name='y'><meta charset='utf-8'></head></html>",
            "<html><head><meta name='x'><meta name='y'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn greater_than_in_quoted_attribute_value() {
        // The '>' inside the attribute value does not close the tag, so the snippet must not be
        // inserted within the value.
        test_injector(
            "<html><head data-x='>'><meta charset='utf-8' data-y='>'></head></html>",
            "<html><head data-x='>'><meta charset='utf-8' data-y='>'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head data-x='>'><meta http-equiv=X-UA-Compatible content='>'></head></html>",
            "<html><head data-x='>'><meta http-equiv=X-UA-Compatible content='>'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn a_quote_outside_an_attribute_value_does_not_quote_anything() {
        // The tokenizer opens a quoted value only right after an attribute's `=`. Elsewhere a quote
        // is a parse error it keeps as an ordinary character, so these tags end at their first `>`
        // and the `<plaintext>` that follows is a real tag: reading to the matching quote instead
        // would hand out a point past it, where the snippet is displayed rather than run.
        test_injector(
            "<html><head '><plaintext>'></head></html>",
            "<html><head '>{{SNIPPET}}<plaintext>'></head></html>",
        );
        // Same for a quote written within an unquoted value, and for one in a tag name.
        test_injector(
            "<html><head data-x=a'><plaintext>'></head></html>",
            "<html><head data-x=a'>{{SNIPPET}}<plaintext>'></head></html>",
        );
        // A quote in an attribute name is an ordinary character too, so the tag ends at the first
        // `>` and the meta tag written after it is markup the snippet goes after.
        test_injector(
            "<html><head><link data'><meta charset=utf-8>'></head></html>",
            "<html><head><link data'><meta charset=utf-8>{{SNIPPET}}'></head></html>",
        );
        // A quote in a tag name as well: the tag is one the head cannot hold, and the declaration
        // that follows it is out of the head, so injection is declined.
        test_injector(
            "<html><head><p'><meta charset=utf-8>'></head></html>",
            "<html><head><p'><meta charset=utf-8>'></head></html>",
        );
        // A value quoted the usual way still hides the `>` it holds, whitespace around the `=`
        // included.
        test_injector(
            "<html><head data-x = '>'><meta charset='utf-8'></head></html>",
            "<html><head data-x = '>'><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn a_slash_between_attributes_starts_a_new_one() {
        test_injector(
            "<html><head><meta /=\"x><meta charset=utf-8>\"></head>",
            "<html><head><meta /=\"x><meta charset=utf-8>{{SNIPPET}}\"></head>",
        );
    }

    #[test]
    fn an_equals_sign_starting_an_attribute_name_is_part_of_it() {
        // The `"` after it is part of the name too: the attributes that follow are attributes.
        test_injector(
            "<html><head><meta charset=utf-8><meta /=\"  x http-equiv=X-UA-Compatible content=IE=edge>\"></head>",
            "<html><head><meta charset=utf-8><meta /=\"  x http-equiv=X-UA-Compatible content=IE=edge>{{SNIPPET}}\"></head>",
        );
        test_injector(
            "<html><head><meta /=\"  charset=utf-8>\"></head>",
            "<html><head><meta /=\"  charset=utf-8>{{SNIPPET}}\"></head>",
        );
    }

    #[test]
    fn a_quote_in_an_end_tag_name_does_not_quote_anything() {
        test_injector(
            "<html><head><template></a=\"b><meta charset=utf-8></template><meta charset=utf-8>\"</head>",
            "<html><head><template></a=\"b><meta charset=utf-8></template><meta charset=utf-8>{{SNIPPET}}\"</head>",
        );
    }

    #[test]
    fn head_with_no_meta_tag() {
        test_injector(
            "<html><head></head></html>",
            "<html><head>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn head_with_non_encoding_meta() {
        test_injector(
            "<html><head><meta foo='something'></head></html>",
            "<html><head>{{SNIPPET}}<meta foo='something'></head></html>",
        )
    }

    #[test]
    fn before_metas_it_need_not_stay_behind() {
        // SEO, Open Graph, viewport, the tracer's metas, a report-only policy (ignored in a meta),
        // and `http-equiv` values other than the three that matter: none of them hold the snippet
        // back.
        for meta in [
            "<meta name=description content=x>",
            "<meta property='og:title' content=x>",
            "<meta name=viewport content='width=device-width'>",
            "<meta http-equiv=Content-Security-Policy-Report-Only content=\"script-src 'self'\">",
            "<meta name=content-security-policy content=x>",
            "<meta name=dd-trace-id content=123><meta name=dd-trace-time content=456>",
            "<meta http-equiv=refresh content=0>",
            "<meta data-charset=utf-8>",
            "<meta name=x-ua-compatible content=IE=edge>",
        ] {
            test_injector(
                &alloc::format!("<html><head>{meta}<title>t</title></head>"),
                &alloc::format!("<html><head>{{{{SNIPPET}}}}{meta}<title>t</title></head>"),
            );
            test_injector(
                &alloc::format!("<html><head><meta charset=utf-8>{meta}</head>"),
                &alloc::format!("<html><head><meta charset=utf-8>{{{{SNIPPET}}}}{meta}</head>"),
            );
        }
    }

    #[test]
    fn stops_at_text() {
        // Text closes the head: a meta past it is in the body, and holds nothing back.
        test_injector(
            "<html><head><title>t</title>stray<meta http-equiv=X-UA-Compatible content=IE=edge></head>",
            "<html><head>{{SNIPPET}}<title>t</title>stray<meta http-equiv=X-UA-Compatible content=IE=edge></head>",
        );
        test_injector(
            "<html><head>><meta http-equiv=Content-Security-Policy content=x></head>",
            "<html><head>{{SNIPPET}}><meta http-equiv=Content-Security-Policy content=x></head>",
        );
        // Whitespace does not, nor a character reference to it.
        test_injector(
            "<html><head>\n &#32;&Tab;<meta http-equiv=X-UA-Compatible content=IE=edge></head>",
            "<html><head>\n &#32;&Tab;<meta http-equiv=X-UA-Compatible content=IE=edge>{{SNIPPET}}</head>",
        );
        // An encoding declaration past it, which the prescan still honours: declined, as past a tag
        // the head cannot hold.
        test_injector(
            "<html><head>&nbsp;<meta charset=utf-8></head>",
            "<html><head>&nbsp;<meta charset=utf-8></head>",
        );
    }

    #[test]
    fn past_head_and_html_start_tags_within_the_head() {
        // The browser ignores the one, merges the other into the root: the head goes on.
        test_injector(
            "<html><head><head><meta charset=utf-8></head>",
            "<html><head><head><meta charset=utf-8>{{SNIPPET}}</head>",
        );
        test_injector(
            "<html><head><html lang=en><meta charset=utf-8><title>t</title></head>",
            "<html><head><html lang=en><meta charset=utf-8>{{SNIPPET}}<title>t</title></head>",
        );
    }

    #[test]
    fn after_a_content_security_policy_meta() {
        // The policy only governs what follows it: the snippet goes under it, not ahead of it.
        test_injector(
            "<html><head><meta http-equiv=Content-Security-Policy content=\"script-src 'self'\"><title>t</title></head>",
            "<html><head><meta http-equiv=Content-Security-Policy content=\"script-src 'self'\">{{SNIPPET}}<title>t</title></head>",
        );
        // After the last of the metas to stay behind, whichever comes first.
        test_injector(
            "<html><head><meta charset=utf-8><meta http-equiv=content-security-policy content=x><meta name=a></head>",
            "<html><head><meta charset=utf-8><meta http-equiv=content-security-policy content=x>{{SNIPPET}}<meta name=a></head>",
        );
        test_injector(
            "<html><head><meta http-equiv=content-security-policy content=x><meta charset=utf-8><meta name=a></head>",
            "<html><head><meta http-equiv=content-security-policy content=x><meta charset=utf-8>{{SNIPPET}}<meta name=a></head>",
        );
        // Anywhere the walk reaches within the head, past other head elements.
        test_injector(
            "<html><head><title>t</title><link rel=icon><script>1</script><meta http-equiv=' CONTENT-security-POLICY ' content=x><style></style></head>",
            "<html><head><title>t</title><link rel=icon><script>1</script><meta http-equiv=' CONTENT-security-POLICY ' content=x>{{SNIPPET}}<style></style></head>",
        );
        // Spelled with character references, which the parser decodes in attribute values.
        test_injector(
            "<html><head><meta http-equiv=\"Content-Security-Polic&#121;\" content=x><title>t</title></head>",
            "<html><head><meta http-equiv=\"Content-Security-Polic&#121;\" content=x>{{SNIPPET}}<title>t</title></head>",
        );
        test_injector(
            "<html><head><meta http-equiv='&#x43;ontent-Security-Policy&Tab;' content=x></head>",
            "<html><head><meta http-equiv='&#x43;ontent-Security-Policy&Tab;' content=x>{{SNIPPET}}</head>",
        );
        test_injector(
            "<html><head><meta http-equiv='Content-Security-Polic&#200;' content=x></head>",
            "<html><head>{{SNIPPET}}<meta http-equiv='Content-Security-Polic&#200;' content=x></head>",
        );
        // After a `/`, which the tokenizer skips between attributes.
        test_injector(
            "<html><head><meta /http-equiv=\"Content-Security-Policy\" content=x><title>t</title></head>",
            "<html><head><meta /http-equiv=\"Content-Security-Policy\" content=x>{{SNIPPET}}<title>t</title></head>",
        );
        // Written in a comment or a raw text element, it is no tag.
        test_injector(
            "<html><head><!-- <meta http-equiv=content-security-policy> --><script>'<meta http-equiv=content-security-policy>'</script></head>",
            "<html><head>{{SNIPPET}}<!-- <meta http-equiv=content-security-policy> --><script>'<meta http-equiv=content-security-policy>'</script></head>",
        );
        // Opportunistic: one past where the walk stops is not seen, nothing is held back for it.
        test_injector(
            "<html><head><meta charset=utf-8></head><meta http-equiv=content-security-policy content=x>",
            "<html><head><meta charset=utf-8>{{SNIPPET}}</head><meta http-equiv=content-security-policy content=x>",
        );
        let padding = " ".repeat(DOCUMENT_CHARSET_SCAN_LIMIT);
        test_injector(
            &alloc::format!("<html><head><link rel=icon>{padding}<meta http-equiv=content-security-policy content=x></head>"),
            &alloc::format!("<html><head>{{{{SNIPPET}}}}<link rel=icon>{padding}<meta http-equiv=content-security-policy content=x></head>"),
        );
    }

    #[test]
    fn attributes_after_a_slash() {
        // The tokenizer and the encoding prescan skip a `/` between attributes, and end a tag name
        // or an attribute name at one.
        test_injector(
            "<html><head><meta/charset=utf-8><title>t</title></head>",
            "<html><head><meta/charset=utf-8>{{SNIPPET}}<title>t</title></head>",
        );
        test_injector(
            "<html><head><meta name=a /charset=utf-8><title>t</title></head>",
            "<html><head><meta name=a /charset=utf-8>{{SNIPPET}}<title>t</title></head>",
        );
        test_injector(
            "<html><head><meta / / http-equiv=x-ua-compatible content=IE=edge><title>t</title></head>",
            "<html><head><meta / / http-equiv=x-ua-compatible content=IE=edge>{{SNIPPET}}<title>t</title></head>",
        );
    }

    #[test]
    fn after_an_x_ua_compatible_meta() {
        test_injector(
            "<html><head><meta http-equiv='X-UA-Compatible' content='IE=edge'><meta name=a></head>",
            "<html><head><meta http-equiv='X-UA-Compatible' content='IE=edge'>{{SNIPPET}}<meta name=a></head>",
        );
        // Matched case insensitively, surrounding whitespace trimmed, the first `http-equiv` being
        // the one that counts.
        test_injector(
            "<html><head><META HTTP-EQUIV=' x-ua-COMPATIBLE\n' CONTENT=IE=edge></head>",
            "<html><head><META HTTP-EQUIV=' x-ua-COMPATIBLE\n' CONTENT=IE=edge>{{SNIPPET}}</head>",
        );
        test_injector(
            "<html><head><meta http-equiv=refresh http-equiv=x-ua-compatible></head>",
            "<html><head>{{SNIPPET}}<meta http-equiv=refresh http-equiv=x-ua-compatible></head>",
        );
        test_injector(
            "<html><head><meta http-equiv=x-ua-compatible http-equiv=refresh></head>",
            "<html><head><meta http-equiv=x-ua-compatible http-equiv=refresh>{{SNIPPET}}</head>",
        );
        // Written in a comment, a raw text element or an attribute value, it is no tag.
        test_injector(
            "<html><head><!-- <meta http-equiv=x-ua-compatible> --><script>'<meta http-equiv=x-ua-compatible>'</script><link href='<meta http-equiv=x-ua-compatible>'></head>",
            "<html><head>{{SNIPPET}}<!-- <meta http-equiv=x-ua-compatible> --><script>'<meta http-equiv=x-ua-compatible>'</script><link href='<meta http-equiv=x-ua-compatible>'></head>",
        );
    }

    #[test]
    fn after_the_last_relevant_meta_tag() {
        test_injector(
            "<html><head><meta charset='utf-8'><meta http-equiv='...'></head></html>",
            "<html><head><meta charset='utf-8'>{{SNIPPET}}<meta http-equiv='...'></head></html>",
        );
        test_injector(
            "<html><head><title>t</title><meta charset=utf-8><link rel=icon><script>1</script><meta http-equiv=x-ua-compatible content=IE=edge><meta name=b><style></style></head></html>",
            "<html><head><title>t</title><meta charset=utf-8><link rel=icon><script>1</script><meta http-equiv=x-ua-compatible content=IE=edge>{{SNIPPET}}<meta name=b><style></style></head></html>",
        );
        // The head only holds what the `in head` insertion mode keeps in it.
        test_injector(
            "<html><head><base href=/><basefont><bgsound><noframes></noframes><template></template><meta charset=utf-8></head></html>",
            "<html><head><base href=/><basefont><bgsound><noframes></noframes><template></template><meta charset=utf-8>{{SNIPPET}}</head></html>",
        );
        // End tags close nothing the walk cares about, but the head's own and the few the `in head`
        // insertion mode closes the head on.
        test_injector(
            "<html><head></p></meta><meta charset=utf-8></HEAD ><meta charset=utf-8>",
            "<html><head></p></meta><meta charset=utf-8>{{SNIPPET}}</HEAD ><meta charset=utf-8>",
        );
        for end_tag in ["</body>", "</html>", "</BR>"] {
            test_injector(
                &alloc::format!("<html><head><meta charset=utf-8>{end_tag}<meta charset=utf-8>"),
                &alloc::format!(
                    "<html><head><meta charset=utf-8>{{{{SNIPPET}}}}{end_tag}<meta charset=utf-8>"
                ),
            );
        }
    }

    #[test]
    fn stops_at_a_tag_the_head_cannot_hold() {
        for tag in [
            "<div>",
            "<body>",
            "<p>",
            "<svg>",
            "<textarea>",
            "<noembed>",
            "<iframe>",
            "<xmp>",
        ] {
            test_injector(
                &alloc::format!("<head><meta charset=utf-8>{tag}<meta charset=utf-8>"),
                &alloc::format!(
                    "<head><meta charset=utf-8>{{{{SNIPPET}}}}{tag}<meta charset=utf-8>"
                ),
            );
        }
    }

    #[test]
    fn declines_before_an_encoding_declaration_out_of_the_head() {
        test_injector(
            "<html><head></head><script></script><meta charset='utf-8'></html>",
            "<html><head></head><script></script><meta charset='utf-8'></html>",
        );
        test_injector(
            "<html><head><div><meta charset='utf-8'></html>",
            "<html><head><div><meta charset='utf-8'></html>",
        );
        // Not when the declaration was already read, whether it lies behind the point or not.
        test_injector(
            "<html><meta charset='utf-8'><head></head><meta charset='utf-8'></html>",
            "<html><meta charset='utf-8'><head>{{SNIPPET}}</head><meta charset='utf-8'></html>",
        );
        // Nor when what follows declares nothing.
        test_injector(
            "<html><head></head><meta charset='bogus'><meta name=a></html>",
            "<html><head>{{SNIPPET}}</head><meta charset='bogus'><meta name=a></html>",
        );
    }

    #[test]
    fn unfinished_tags() {
        // A meta tag the document ends within is not one the snippet goes after.
        test_injector(
            "<html><head><meta charset=utf-8><meta http-equiv=x-ua-compatible",
            "<html><head><meta charset=utf-8>{{SNIPPET}}<meta http-equiv=x-ua-compatible",
        );
        // But injection is declined if what can be seen of it is a declaration: more data could
        // complete it.
        test_injector(
            "<html><head><meta name=a><meta charset=utf-8",
            "<html><head><meta name=a><meta charset=utf-8",
        );
    }

    #[test]
    fn tags_within_raw_text_elements_are_not_markup() {
        // A tag written in a script or a stylesheet source is text: it opens no element, so the
        // `<head>` written after the script below is the one the snippet goes after.
        test_injector(
            "<html><script>const x = '<head>';</script><head></head></html>",
            "<html><script>const x = '<head>';</script><head>{{SNIPPET}}</head></html>",
        );
        // Without a declaration inside, the earlier injection point still stands, and the snippet
        // never lands within the text itself.
        test_injector(
            "<html><head><script>const x = 1;</script></head></html>",
            "<html><head>{{SNIPPET}}<script>const x = 1;</script></head></html>",
        );
        test_injector(
            "<html><head><title>A <b>title</b></title></head></html>",
            "<html><head>{{SNIPPET}}<title>A <b>title</b></title></head></html>",
        );
    }

    #[test]
    fn declarations_within_raw_text_elements_are_honoured_by_the_prescan() {
        // A meta tag written in raw text declares no encoding for the tokenizer, but the prescan
        // reads the raw bytes and knows no raw text state, so it honours the declaration all the
        // same. The snippet cannot go within the text, so it goes after the element as a whole:
        // injecting before it could push the declaration out of the prescan window.
        test_injector(
            "<html><head><script>const x = '<meta charset=utf-8>';</script></head></html>",
            "<html><head><script>const x = '<meta charset=utf-8>';</script>{{SNIPPET}}</head></html>",
        );
        // The snippet goes after the last declaration all the same.
        test_injector(
            "<html><head><style>/* <meta charset=utf-8> */</style><meta charset='utf-8'></head></html>",
            "<html><head><style>/* <meta charset=utf-8> */</style><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // The closing tag is matched case insensitively and may carry trailing spaces.
        test_injector(
            "<html><head><SCRIPT><meta charset=utf-8></SCRIPT ><meta charset='utf-8'></head></html>",
            "<html><head><SCRIPT><meta charset=utf-8></SCRIPT ><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // The content of a title is text as well: a meta tag written there is displayed, not parsed,
        // and the prescan honours it nonetheless.
        test_injector(
            "<html><head><title>Using <meta charset=utf-8></title></head></html>",
            "<html><head><title>Using <meta charset=utf-8></title>{{SNIPPET}}</head></html>",
        );
        // An `xmp` holds raw text as well, but the head cannot hold one, so the declaration within is
        // out of the head and injection is declined.
        test_injector(
            "<html><head><xmp><meta charset=utf-8></xmp></head></html>",
            "<html><head><xmp><meta charset=utf-8></xmp></head></html>",
        );
        // A `</scriptfoo>` tag does not close the script element, so the declaration is still part of
        // its source.
        test_injector(
            "<html><head><script></scriptfoo><meta charset=utf-8></script></head></html>",
            "<html><head><script></scriptfoo><meta charset=utf-8></script>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn unterminated_raw_text_element() {
        // Everything following an unclosed script tag is script source, so the only valid injection
        // point left is the one found before it.
        test_injector(
            "<html><head><script>const x = 1;",
            "<html><head>{{SNIPPET}}<script>const x = 1;",
        );
        test_injector("<html><script><head>", "<html><script><head>");
        // Unless the source we can see holds a declaration the prescan would honour: there is no
        // point past the element to inject at, and the `<head>` point would push that declaration
        // further into the document, so early injection is declined.
        test_injector(
            "<html><head><script><meta charset=utf-8>",
            "<html><head><script><meta charset=utf-8>",
        );
    }

    #[test]
    fn tags_within_comments_are_not_markup() {
        // A tag written in a comment is text: the snippet would never run there, and the encoding
        // prescan skips comments too, so a meta tag written in one is not a declaration.
        test_injector("<!--<html><head></head>-->", "<!--<html><head></head>-->");
        test_injector(
            "<html><head><!-- <meta charset=utf-8> --></head></html>",
            "<html><head>{{SNIPPET}}<!-- <meta charset=utf-8> --></head></html>",
        );
        // A '>' within the comment does not end it, so the meta tag that follows it is text as
        // well: the snippet stays behind the real declaration written after the comment.
        test_injector(
            "<html><head><!-- > <meta charset=utf-8> --><meta charset='utf-8'></head></html>",
            "<html><head><!-- > <meta charset=utf-8> --><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><!-- > <meta charset=utf-8> --></head></html>",
            "<html><head>{{SNIPPET}}<!-- > <meta charset=utf-8> --></head></html>",
        );
        // An unclosed comment swallows everything that follows, so only the point found before it
        // stands.
        test_injector(
            "<html><head><!-- <meta charset=utf-8>",
            "<html><head>{{SNIPPET}}<!-- <meta charset=utf-8>",
        );
        test_injector("<!-- <head> -->", "<!-- <head> -->");
    }

    #[test]
    fn comment_closed_by_a_bang_terminator() {
        // The tokenizer ends a comment on `--!>` too, so what follows one is markup: a meta tag the
        // snippet goes after.
        test_injector(
            "<html><head><!-- --!><meta charset=utf-8></head></html>",
            "<html><head><!-- --!><meta charset=utf-8>{{SNIPPET}}</head></html>",
        );
        // `--!` not followed by `>` does not end the comment.
        test_injector(
            "<html><head><!-- --!- <meta charset=utf-8> --><meta charset='utf-8'></head></html>",
            "<html><head><!-- --!- <meta charset=utf-8> --><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // The dashes of a `--!>` cannot be the ones of the opening `<!--`, so these are unterminated
        // comments and everything that follows them is comment text.
        test_injector(
            "<html><head><!--!><meta charset=utf-8>",
            "<html><head>{{SNIPPET}}<!--!><meta charset=utf-8>",
        );
        test_injector(
            "<html><head><!---!><meta charset=utf-8>",
            "<html><head>{{SNIPPET}}<!---!><meta charset=utf-8>",
        );
    }

    #[test]
    fn bogus_comments_end_at_the_first_greater_than() {
        // A processing instruction is a bogus comment: it holds no attribute value, so the quoted `>`
        // ends it and the meta tag that follows is a real encoding declaration.
        test_injector(
            "<html><head><?x '><meta charset=windows-1252>'></head></html>",
            "<html><head><?x '><meta charset=windows-1252>{{SNIPPET}}'></head></html>",
        );
        // Same for a `<!` that opens neither a comment nor a doctype, and for a `</` that is not
        // followed by a tag name.
        test_injector(
            "<html><head><!x '><meta charset=utf-8>'></head></html>",
            "<html><head><!x '><meta charset=utf-8>{{SNIPPET}}'></head></html>",
        );
        test_injector(
            "<html><head></3 '><meta charset=utf-8>'></head></html>",
            "<html><head></3 '><meta charset=utf-8>{{SNIPPET}}'></head></html>",
        );
        // A doctype ends at its first `>` as well, quoted or not, so the `<head>` after one is found.
        // What follows it, `">`, is text then, which starts the body: no `<head>` counts past it.
        test_injector(
            "<!DOCTYPE html SYSTEM \"x>\"><html><head></head></html>",
            "<!DOCTYPE html SYSTEM \"x>\"><html><head></head></html>",
        );
        // A `>` written within a quoted identifier ends the doctype where it stands: the tokenizer
        // emits the token there, so what follows is markup rather than the rest of the identifier.
        test_injector(
            "<!DOCTYPE html SYSTEM \"x><head>\"></head>",
            "<!DOCTYPE html SYSTEM \"x><head>{{SNIPPET}}\"></head>",
        );
    }

    #[test]
    fn cdata_sections_are_not_scanned() {
        // `<![CDATA[` runs to `]]>` in foreign content and ends at the first `>` anywhere else. Which
        // one it is cannot be told without tracking foreign content, so the scan stops and the point
        // found before it stands rather than risking a snippet inside CDATA text.
        test_injector(
            "<html><head><svg><![CDATA[x]]></svg></head></html>",
            "<html><head>{{SNIPPET}}<svg><![CDATA[x]]></svg></head></html>",
        );
        // The prescan ends its `<!` skip at the first `>` and reads what follows as markup, so it
        // honours a declaration written past that `>` whichever way the section ends. There is no
        // point past the section to inject at, and the `<head>` point would push that declaration
        // further into the document, so early injection is declined.
        test_injector(
            "<html><head><svg><![CDATA[x > <meta charset=utf-8>]]></svg></head></html>",
            "<html><head><svg><![CDATA[x > <meta charset=utf-8>]]></svg></head></html>",
        );
        // A declaration written before the section is still the one to stay behind.
        test_injector(
            "<html><head><meta charset='utf-8'><svg><![CDATA[x]]></svg></head></html>",
            "<html><head><meta charset='utf-8'>{{SNIPPET}}<svg><![CDATA[x]]></svg></head></html>",
        );
        test_injector(
            "<html><svg><![CDATA[<head>]]>",
            "<html><svg><![CDATA[<head>]]>",
        );
    }

    #[test]
    fn double_escaped_script_content() {
        // A `</script>` read while the script is double escaped only leaves that state: the element
        // stays open, so the meta tag that follows is script source rather than a declaration. The
        // prescan skips it too, as the `<!--` it opens is never closed, so the declaration written
        // after the element is the one the snippet stays behind.
        test_injector(
            "<html><head><script><!--<script></script><meta charset=utf-8></script><meta charset='utf-8'></head></html>",
            "<html><head><script><!--<script></script><meta charset=utf-8></script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // A `-->` returns to plain script data, where the next `</script>` does close the element.
        test_injector(
            "<html><head><script><!--<script>--></script><meta charset='utf-8'></head></html>",
            "<html><head><script><!--<script>--></script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // Without a `<!--` opening the escaped state, a `<script>` written in the source changes
        // nothing: the first closing tag is the one that ends the element.
        test_injector(
            "<html><head><script>var s = \"<script>\";</script><meta charset='utf-8'></head></html>",
            "<html><head><script>var s = \"<script>\";</script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
        // The double escaped state is left for good: the second closing tag ends the element.
        test_injector(
            "<html><head><script><!--<script></script></script><meta charset='utf-8'></head></html>",
            "<html><head><script><!--<script></script></script><meta charset='utf-8'>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn abruptly_closed_empty_comment() {
        // `<!-->` and `<!--->` are complete, empty comments: the `-->` may reuse the dashes of the
        // opening `<!--`, for the prescan as much as for the tokenizer, so what follows is markup.
        test_injector(
            "<html><head><!--><meta charset=utf-8></head></html>",
            "<html><head><!--><meta charset=utf-8>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><!---><meta charset=utf-8></head></html>",
            "<html><head><!---><meta charset=utf-8>{{SNIPPET}}</head></html>",
        );
        // One dash more is a comment that closes on its own dashes rather than an empty one.
        test_injector(
            "<html><head><!----><meta charset=utf-8></head></html>",
            "<html><head><!----><meta charset=utf-8>{{SNIPPET}}</head></html>",
        );
        test_injector(
            "<html><head><!--> <meta charset=utf-8> --></head></html>",
            "<html><head><!--> <meta charset=utf-8>{{SNIPPET}} --></head></html>",
        );
    }

    #[test]
    fn a_plaintext_tag_ends_the_markup() {
        // `plaintext` switches the tokenizer to a state it never leaves: everything that follows is
        // text, so the only valid injection point left is the one found before it.
        test_injector(
            "<html><head><plaintext>hello",
            "<html><head>{{SNIPPET}}<plaintext>hello",
        );
        // Unless the text holds a declaration the prescan would honour, as it knows no more about
        // the plaintext state than about the raw text ones: injecting before it could push it out of
        // the prescan window, and there is no point past it to inject at instead.
        test_injector(
            "<html><head><plaintext><meta charset=utf-8>",
            "<html><head><plaintext><meta charset=utf-8>",
        );
        // Not even a closing tag brings the markup back.
        test_injector(
            "<html><head><plaintext></plaintext><meta charset=utf-8></head></html>",
            "<html><head><plaintext></plaintext><meta charset=utf-8></head></html>",
        );
        test_injector("<html><plaintext><head>", "<html><plaintext><head>");
        // A declaration written before the tag is still the one to stay behind.
        test_injector(
            "<html><head><meta charset='utf-8'><plaintext>",
            "<html><head><meta charset='utf-8'>{{SNIPPET}}<plaintext>",
        );
    }

    #[test]
    fn a_frameset_ends_the_executable_markup() {
        // A script start tag is ignored in the `in frameset` insertion mode as well as in the
        // `after frameset` one, so nothing from the tag onwards can run: the point found before it is
        // the only one left, and a script placed there still runs.
        test_injector(
            "<html><head></head><frameset><frame src='a.html'></frameset></html>",
            "<html><head>{{SNIPPET}}</head><frameset><frame src='a.html'></frameset></html>",
        );
        // The prescan honours a declaration written within the frameset all the same, and the point
        // found before it would push it further into the document, so injection is declined.
        test_injector(
            "<html><head></head><frameset><meta charset=utf-8><frame src='a.html'></frameset>",
            "<html><head></head><frameset><meta charset=utf-8><frame src='a.html'></frameset>",
        );
        // A declaration written before the tag is still the one to stay behind.
        test_injector(
            "<html><head><meta charset='utf-8'></head><frameset>",
            "<html><head><meta charset='utf-8'>{{SNIPPET}}</head><frameset>",
        );
        // With no point found before it, there is nowhere left to inject.
        test_injector(
            "<html><frameset><frame></frameset>",
            "<html><frameset><frame></frameset>",
        );
    }

    #[test]
    fn comments_within_inert_elements() {
        // A `</template>` written in a comment closes nothing, so the snippet must not be placed
        // after it: it would sit in both the comment and the template.
        test_injector(
            "<html><head><template><meta charset=utf-8><!-- > </template> --></template><meta charset='utf-8'></head>",
            "<html><head><template><meta charset=utf-8><!-- > </template> --></template><meta charset='utf-8'>{{SNIPPET}}</head>",
        );
        // A comment left unclosed within a template is one the template never closes either.
        test_injector(
            "<html><head><template><p>x</p><!-- </template>",
            "<html><head>{{SNIPPET}}<template><p>x</p><!-- </template>",
        );
    }

    #[test]
    fn self_closing_start_tag() {
        // Browsers ignore the self-closing flag on a non-void element: `<script/>` stays in script
        // data state, so what follows is source the snippet cannot go within, up to the closing tag.
        test_injector(
            "<html><head><script/>const x = '<meta charset=utf-8>';</script></head></html>",
            "<html><head><script/>const x = '<meta charset=utf-8>';</script>{{SNIPPET}}</head></html>",
        );
        test_injector("<html><head/></html>", "<html><head/>{{SNIPPET}}</html>");
        test_injector(
            "<html><head><meta charset='utf-8'/></head></html>",
            "<html><head><meta charset='utf-8'/>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn tags_within_an_iframe_are_not_markup() {
        // An iframe holds raw text, and a snippet written there would never run. The prescan still
        // honours the declaration below, which is out of the head, so injection is declined.
        test_injector(
            "<html><head></head><body><iframe><meta charset=utf-8></iframe>",
            "<html><head></head><body><iframe><meta charset=utf-8></iframe>",
        );
        // Past the `<body>`, a `<head>` tag is ignored by the browser, and not looked for.
        test_injector(
            "<html><body><iframe>a <b>frame</b></iframe><head>",
            "<html><body><iframe>a <b>frame</b></iframe><head>",
        );
    }

    #[test]
    fn head_in_tag_attribute() {
        test_injector(
            "<html><link foo='<head></head>' /><head></head></html>",
            "<html><link foo='<head></head>' /><head>{{SNIPPET}}</head></html>",
        );
    }

    #[test]
    fn no_head_or_meta() {
        test_injector("<html></html>", "<html></html>");
    }

    #[test]
    fn casing() {
        test_injector("<HeAd></head>", "<HeAd>{{SNIPPET}}</head>");
        test_injector(
            "<HEAD><Meta charset='UtF-8'> ",
            "<HEAD><Meta charset='UtF-8'>{{SNIPPET}} ",
        );
    }

    #[test]
    fn spaces() {
        test_injector(" \n<head>def", " \n<head>{{SNIPPET}}def");
        test_injector("<head >def", "<head >{{SNIPPET}}def");
        test_injector("\t<head\n>def", "\t<head\n>{{SNIPPET}}def");
        test_injector("<head> def", "<head>{{SNIPPET}} def");
        // Text before it closes the head the browser opens for it: the tag is ignored then.
        test_injector("abc <head>def", "abc <head>def");
    }

    mod no_supported_cases {
        use super::*;

        #[test]
        fn malformed_html() {
            // In case of malformed HTML we won't inject
            test_injector(
                "<html><foo <head ></head></html>",
                "<html><foo <head ></head></html>",
            );
        }
    }

    fn test_injector(input: &str, expected: &str) {
        let mut input_bytes: Vec<u8> = input.as_bytes().to_vec();
        // Only a `<head>` tag is walked from: where the head closes without one is the injector's.
        let head = HeadScanner::new()
            .scan(&input_bytes)
            .filter(|head| return !head.breaks);
        if let Some(Placement::At(index)) =
            head.map(|head| return find_injection_point(input.as_bytes(), head.end, true))
        {
            input_bytes.splice(index..index, b"{{SNIPPET}}".iter().copied());
        }
        let result = String::from_utf8(input_bytes).expect("Valid UTF-8");
        assert_eq!(result, expected);
    }
}

#[cfg(test)]
mod scanner_tests {
    use super::*;
    use alloc::format;
    use alloc::vec::Vec;
    use pretty_assertions::assert_eq;

    /// Scans `chunks` and returns the offset of the `<head>` tag, from its `<` to past its `>`.
    fn locate(chunks: &[&[u8]]) -> Option<(usize, usize)> {
        let mut locator = HeadScanner::new();
        let mut offset = 0;
        for chunk in chunks {
            if let Some(head) = locator.scan(chunk) {
                // Where the head closes without a `<head>` tag is checked by `locate_break`.
                return (!head.breaks).then_some((head.start, offset + head.end));
            }
            offset += chunk.len();
        }
        return None;
    }

    /// Same as [`locate`] for a single chunk, and checks every split into two chunks gives the same.
    fn find(input: &str) -> Option<(usize, usize)> {
        let input = input.as_bytes();
        let expected = locate(&[input]);
        for split in 0..=input.len() {
            let (first, second) = input.split_at(split);
            assert_eq!(locate(&[first, second]), expected, "split at {}", split);
        }
        let bytes: Vec<&[u8]> = input.chunks(1).collect();
        assert_eq!(locate(&bytes), expected, "one byte at a time");
        return expected;
    }

    #[test]
    fn basic() {
        assert_eq!(find("<head>"), Some((0, 6)));
        assert_eq!(find(" \n<head>def"), Some((2, 8)));
        assert_eq!(find("<html><HeAd lang=en>"), Some((6, 20)));
        assert_eq!(find("<head/>"), Some((0, 7)));
        assert_eq!(find("<head\n>"), Some((0, 7)));
    }

    #[test]
    fn other_tags() {
        assert_eq!(find("<header><heads><hea><h ead>"), None);
        // The `before head` insertion mode opens the head on a `</head>` tag, which then closes
        // it: no `<head>` tag counts past it.
        assert_eq!(find("</head><head>"), None);
        // A stray `<` is text, which starts the body.
        assert_eq!(find("< head><head>"), None);
        assert_eq!(find("<<head>"), None);
    }

    #[test]
    fn attribute_values() {
        assert_eq!(find("<html a='<head>'><head>"), Some((17, 23)));
        assert_eq!(find("<head a='>'>"), Some((0, 12)));
        assert_eq!(find("<head a = \">\">"), Some((0, 14)));
        // A quote opens a value only right after an `=`.
        assert_eq!(find("<head '>"), Some((0, 8)));
        assert_eq!(find("<head a=b'>"), Some((0, 11)));
        // A `/` is part of an unquoted value, so the quote that follows it is too.
        assert_eq!(find("<head a=b/c='>"), Some((0, 14)));
        // End tags have attributes too.
        assert_eq!(find("</p a='<head>'><head>"), Some((15, 21)));
    }

    #[test]
    fn comments() {
        assert_eq!(find("<!-- <head> --><head>"), Some((15, 21)));
        assert_eq!(find("<!-- > <head> --><head>"), Some((17, 23)));
        assert_eq!(find("<!--><head>"), Some((5, 11)));
        assert_eq!(find("<!---><head>"), Some((6, 12)));
        assert_eq!(find("<!-- --!><head>"), Some((9, 15)));
        assert_eq!(find("<!----!><head>"), Some((8, 14)));
        assert_eq!(find("<!--!><head>"), None);
        assert_eq!(find("<!---!><head>"), None);
        assert_eq!(find("<!-- --!-><head>"), None);
        assert_eq!(find("<!-- <head>"), None);
    }

    #[test]
    fn bogus_comments_and_doctype() {
        assert_eq!(find("<!DOCTYPE html><head>"), Some((15, 21)));
        assert_eq!(find("<!DOCTYPE html SYSTEM \"><head>"), Some((24, 30)));
        assert_eq!(find("<?xml '><head>"), Some((8, 14)));
        assert_eq!(find("<!x <head>"), None);
        assert_eq!(find("</3 <head>"), None);
        assert_eq!(find("</><head>"), Some((3, 9)));
        // Out of foreign content, a CDATA section is a bogus comment, which the first `>` ends:
        // what follows it is text here, which starts the body.
        assert_eq!(find("<![CDATA[<head>]]>"), None);
        assert_eq!(find("<![CDATA[x]]><head>"), Some((13, 19)));
        assert_eq!(
            find("<svg><text><![CDATA[><head>x]]></text></svg><head>"),
            None
        );
        // Anything else is a bogus comment.
        assert_eq!(find("<![CDATAx><head>"), Some((10, 16)));
        assert_eq!(find("<![cdata[><head>"), Some((10, 16)));
        assert_eq!(find("<![><head>"), Some((4, 10)));
    }

    #[test]
    fn raw_text_elements() {
        assert_eq!(find("<script>'<head>'</script><head>"), Some((25, 31)));
        assert_eq!(find("<SCRIPT>'<head>'</Script ><head>"), Some((26, 32)));
        assert_eq!(
            find("<script></scriptx><head></script><head>"),
            Some((33, 39))
        );
        assert_eq!(find("<script a='>'></script><head>"), Some((23, 29)));
        assert_eq!(find("<script>x</script a='>'><head>"), Some((24, 30)));
        assert_eq!(find("<script/><head></script><head>"), Some((24, 30)));
        assert_eq!(find("<title><head></title><head>"), Some((21, 27)));
        assert_eq!(find("<style><head></style><head>"), Some((21, 27)));
        assert_eq!(find("<noscript><head></noscript><head>"), Some((27, 33)));
        // Its content is text, but a `<textarea>` is body content: no `<head>` counts past it.
        assert_eq!(find("<textarea><head></textarea><head>"), None);
        assert_eq!(find("<script><head>"), None);
        assert_eq!(find("<plaintext></plaintext><head>"), None);
        // Template content is inert: a `<head>` tag in one is not the head, nor does text or body
        // content in one end the search.
        assert_eq!(find("<template><head>"), None);
        assert_eq!(
            find("<template><head><div>x</div></template><head>"),
            Some((39, 45))
        );
        assert_eq!(
            find("<template><template></template><head></template><head>"),
            Some((48, 54))
        );
    }

    #[test]
    fn escaped_script_content() {
        assert_eq!(
            find("<script><!--<script></script><head></script><head>"),
            Some((44, 50))
        );
        assert_eq!(
            find("<script><!--<script>--></script><head>"),
            Some((32, 38))
        );
        assert_eq!(find("<script><!--</script><head>"), Some((21, 27)));
        assert_eq!(find("<script><!--></script><head>"), Some((22, 28)));
    }

    #[test]
    fn html_evidence() {
        let mut locator = HeadScanner::new();
        locator.scan(b"<!-- <html> --><link><meta");
        assert_eq!(locator.html_evidence(), None);
        assert_eq!(locator.pending_tag_start(), Some(21));
        locator.scan(b" charset=utf-8><html>");
        assert_eq!(locator.html_evidence(), Some(21));
        assert_eq!(locator.pending_tag_start(), None);

        let mut locator = HeadScanner::new();
        locator.scan(b"<script><html></script><HTML");
        assert_eq!(locator.html_evidence(), None);
        locator.scan(b">");
        assert_eq!(locator.html_evidence(), Some(23));

        let mut locator = HeadScanner::new();
        locator.scan(b"<metadata><htmlx></html>");
        assert_eq!(locator.html_evidence(), None);
    }

    #[test]
    fn pending_head_tag() {
        let mut locator = HeadScanner::new();
        locator.scan(b"\n\n<head");
        assert_eq!(locator.pending_tag_start(), Some(2));
        locator.scan(b" a='>");
        assert_eq!(locator.pending_tag_start(), Some(2));
        assert_eq!(
            locator.scan(b"'>x"),
            Some(HeadPoint {
                start: 2,
                end: 2,
                breaks: false
            })
        );
        // Only the first one is ever returned.
        assert_eq!(locator.scan(b"<head>"), None);

        let mut locator = HeadScanner::new();
        locator.scan(b"<div");
        assert_eq!(locator.pending_tag_start(), Some(0));
        locator.scan(b" ");
        assert_eq!(locator.pending_tag_start(), None);
    }

    /// Scans `input` whole, one byte at a time and split in two everywhere, looking for `target`,
    /// and returns where the head closes without it, if that is what is found.
    fn locate_break(target: Strategy, input: &str) -> Option<usize> {
        let scan = |chunks: &[&[u8]]| {
            let mut locator = HeadScanner::with_strategy(target);
            for chunk in chunks {
                if let Some(head) = locator.scan(chunk) {
                    return head.breaks.then_some(head.start);
                }
            }
            return None;
        };
        let input = input.as_bytes();
        let expected = scan(&[input]);
        for split in 0..=input.len() {
            let (first, second) = input.split_at(split);
            assert_eq!(scan(&[first, second]), expected, "split at {}", split);
        }
        let bytes: Vec<&[u8]> = input.chunks(1).collect();
        assert_eq!(scan(&bytes), expected, "one byte at a time");
        return expected;
    }

    #[test]
    fn where_the_head_closes() {
        for target in [Strategy::HeadOpenTag, Strategy::HeadCloseTag] {
            // Body content, text and these end tags, once the document looks like one.
            assert_eq!(locate_break(target, "<html><img src=a>"), Some(6));
            assert_eq!(locate_break(target, "<!DOCTYPE html>\n x"), Some(17));
            assert_eq!(locate_break(target, "<html>&nbsp;"), Some(6));
            assert_eq!(locate_break(target, "<html></body>"), Some(6));
            assert_eq!(
                locate_break(target, "<html><averyveryverylongname>"),
                Some(6)
            );
            // Not in a fragment, nor before a lone `<meta>`.
            assert_eq!(locate_break(target, "<div>x</div>"), None);
            assert_eq!(locate_break(target, "<meta name=a><div>"), None);
            // Within the body, before an `<html>` or `<body>` tag, and not past foreign content.
            assert_eq!(locate_break(target, "<br>Notice<br><html>"), Some(14));
            assert_eq!(locate_break(target, "<br><head><body>"), Some(10));
            assert_eq!(locate_break(target, "<br><svg><html>"), None);
            assert_eq!(
                locate_break(target, "<br><textarea><html></textarea>"),
                None
            );
            // Never in an AMP document.
            assert_eq!(locate_break(target, "<html amp><img>"), None);
            assert_eq!(locate_break(target, "<html \u{26a1}4email><img>"), None);
            assert_eq!(locate_break(target, "<html ampx><img>"), Some(11));
        }
        // A `</head>` tag closes the head the `before head` mode opens.
        assert_eq!(
            locate_break(Strategy::HeadOpenTag, "<html></head><head>"),
            Some(6)
        );
        assert_eq!(locate_break(Strategy::HeadCloseTag, "<html></head>"), None);
    }

    #[test]
    fn foreign_content_within_a_template() {
        for target in [Strategy::HeadOpenTag, Strategy::HeadCloseTag] {
            // Where it ends the template takes namespaces: the search gives up, rather than inject
            // within the template.
            for content in [
                "<svg><template></template></svg><div>x</div>",
                "<svg><foreignObject><style>/* </template> */</style></foreignObject></svg>",
                "<svg><![CDATA[</template>]]></svg>",
                "<math><mi>",
            ] {
                assert_eq!(
                    locate_break(
                        target,
                        &format!("<html><template>{content}</template><img>")
                    ),
                    None
                );
            }
            // Not on an element that holds nothing.
            assert_eq!(
                locate_break(target, "<html><template><svg/></template><img>"),
                Some(33)
            );
        }
    }
}
