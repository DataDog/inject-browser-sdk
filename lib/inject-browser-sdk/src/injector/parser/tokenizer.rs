// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Unified `memchr`-accelerated streaming HTML tokenizer shared by [`super::HeadScanner`] and
//! [`super::find_injection_point`].

use memchr::{memchr, memchr2, memchr3};

use super::super::encoding::{compare_case_insensitive, TAG_DELIMITERS};
use super::super::fsm::{
    comment_closes_on, next_template_depth, step_cdata_prefix, step_comment, step_markup_decl_open,
    step_raw_text_state, step_tag_position, tag_closes_on, CommentState, Context, MarkupDeclAction,
    RawTextAction, ScriptState, TagClass, TagPosition,
};

/// Control flow returned by a [`Tokenizer`] event callback.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ScanControl {
    Continue,
    /// Continue scanning while ignoring non-whitespace text in `Data` (body recovery mode).
    ContinueIgnoreText,
    Break,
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
pub(super) enum TokenizerState {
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
pub(super) enum TokenEvent {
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
/// delegating tag-attribute quoting and comment termination to [`super::super::fsm`] and accelerating
/// bulk runs with `memchr`.
pub(super) struct Tokenizer {
    pub(super) state: TokenizerState,
    /// Number of bytes scanned so far, across every chunk.
    pub(super) offset: usize,
    /// Number of free whitespace/BOM bytes skipped in `Data` before the head closed.
    pub(super) free_whitespace: usize,
    /// Offset of the `<` that started the markup being read, or of the `&` of a character
    /// reference.
    pub(super) markup_start: usize,
    /// Lower case name of the tag being read, or of the raw text element whose content is being
    /// read. Longer names are cut to [`MAX_TAG_NAME`] bytes, with `name_overflow` set.
    pub(super) name: [u8; MAX_TAG_NAME],
    pub(super) name_length: usize,
    pub(super) name_overflow: bool,
    pub(super) name_checked: bool,
    cached_tag_class: TagClass,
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
    pub(super) template_depth: u32,
    /// Attribute name of the current `<html>` tag being read, lower case.
    attribute: [u8; MAX_ATTRIBUTE],
    attribute_length: usize,
    attribute_overflow: bool,
    html_is_amp: bool,
}

impl Tokenizer {
    pub(super) fn new(start_offset: usize, track_bom: bool, stop_on_cdata: bool) -> Self {
        return Self {
            state: TokenizerState::Data,
            offset: start_offset,
            free_whitespace: 0,
            markup_start: start_offset,
            name: [0; MAX_TAG_NAME],
            name_length: 0,
            name_overflow: false,
            name_checked: false,
            cached_tag_class: TagClass::Other,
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

    /// Maps the current tokenizer state to [`Context`] for the FSM gates in [`super::super::fsm`].
    pub(super) fn context(&self) -> Context {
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

    #[inline]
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

    #[inline]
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

    #[inline]
    pub(super) fn name_is(&self, expected: &[u8]) -> bool {
        return !self.name_overflow && &self.name[..self.name_length] == expected;
    }

    /// Whether the unfinished markup currently being read could still turn out to be a `<meta>`
    /// start tag.
    pub(super) fn could_be_meta_start_tag(&self) -> bool {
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
    pub(super) fn feed<F>(&mut self, chunk: &[u8], mut on_event: F) -> Option<usize>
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
    #[inline]
    fn skip(&mut self, rest: &[u8], position: usize) -> SkipOutcome {
        return match self.state {
            TokenizerState::Plaintext => SkipOutcome::Advanced(rest.len()),
            TokenizerState::Data
                if rest.first() == Some(&b'<') && (!self.track_bom || position >= 3) =>
            {
                if let Some(&b1) = rest.get(1) {
                    if b1.is_ascii_alphabetic() {
                        self.open_markup(position);
                        self.push_name(b1);
                        let mut i = 2;
                        while i < rest.len() && self.name_length < MAX_TAG_NAME {
                            let b = rest[i];
                            if matches!(b, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>') {
                                break;
                            }
                            self.push_name(b);
                            i += 1;
                        }
                        self.state = TokenizerState::Tag {
                            closing: false,
                            position: TagPosition::TagName,
                        };
                        return SkipOutcome::Advanced(i);
                    }
                    if b1 == b'/' {
                        if let Some(&b2) = rest.get(2) {
                            if b2.is_ascii_alphabetic() {
                                self.open_markup(position);
                                self.push_name(b2);
                                let mut i = 3;
                                while i < rest.len() && self.name_length < MAX_TAG_NAME {
                                    let b = rest[i];
                                    if matches!(
                                        b,
                                        b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>'
                                    ) {
                                        break;
                                    }
                                    self.push_name(b);
                                    i += 1;
                                }
                                self.state = TokenizerState::Tag {
                                    closing: true,
                                    position: TagPosition::TagName,
                                };
                                return SkipOutcome::Advanced(i);
                            }
                        }
                    }
                }
                SkipOutcome::Advanced(0)
            }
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
                closing,
                position: TagPosition::TagName,
            } => {
                let mut i = 0;
                while i < rest.len() && self.name_length < MAX_TAG_NAME {
                    let b = rest[i];
                    if matches!(b, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>') {
                        break;
                    }
                    self.push_name(b);
                    i += 1;
                }
                if i == 0 && (closing || self.name_checked) {
                    while i < rest.len()
                        && !matches!(
                            rest[i],
                            b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>'
                        )
                    {
                        i += 1;
                    }
                }
                SkipOutcome::Advanced(i)
            }
            TokenizerState::Tag {
                closing,
                mut position,
            } if closing || !self.name_is(b"html") || self.template_depth > 0 => {
                let mut i = 0;
                while i < rest.len() {
                    match position {
                        TagPosition::QuotedDouble => {
                            i += memchr(b'"', &rest[i..]).unwrap_or(rest.len() - i);
                            if i >= rest.len() {
                                break;
                            }
                            position = TagPosition::BeforeAttributeName;
                            i += 1;
                            continue;
                        }
                        TagPosition::QuotedSingle => {
                            i += memchr(b'\'', &rest[i..]).unwrap_or(rest.len() - i);
                            if i >= rest.len() {
                                break;
                            }
                            position = TagPosition::BeforeAttributeName;
                            i += 1;
                            continue;
                        }
                        TagPosition::AttributeName | TagPosition::UnquotedAttributeValue => {
                            while i < rest.len() && !TAG_DELIMITERS[usize::from(rest[i])] {
                                i += 1;
                            }
                            if i >= rest.len() {
                                break;
                            }
                        }
                        _ => {}
                    }
                    let byte = rest[i];
                    if tag_closes_on(position, byte) {
                        break;
                    }
                    position = step_tag_position(position, byte);
                    i += 1;
                }
                self.state = TokenizerState::Tag { closing, position };
                SkipOutcome::Advanced(i)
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
            TokenizerState::RawText { mut script } if !self.recent_holds_sequence_start() => {
                let is_script = self.name_is(b"script");
                let safe_limit = rest.len().saturating_sub(MAX_RECENT);
                let mut i = match is_script {
                    true => memchr2(b'<', b'-', rest).unwrap_or(rest.len()),
                    false => memchr(b'<', rest).unwrap_or(rest.len()),
                };
                while i < safe_limit {
                    if is_script {
                        if script == ScriptState::Data && rest[i..].starts_with(b"<!--") {
                            script = ScriptState::Escaped;
                            i += 2;
                            continue;
                        }
                        if script != ScriptState::Data && rest[i..].starts_with(b"-->") {
                            script = ScriptState::Data;
                            i += 3;
                            continue;
                        }
                        if script == ScriptState::Escaped
                            && is_raw_tag_named(&rest[i + 1..], false, b"script")
                        {
                            script = ScriptState::DoubleEscaped;
                            i += 8;
                            continue;
                        }
                    }
                    if rest[i] == b'<'
                        && is_raw_tag_named(&rest[i + 1..], true, &self.name[..self.name_length])
                    {
                        if is_script && script == ScriptState::DoubleEscaped {
                            script = ScriptState::Escaped;
                            i += 2 + self.name_length + 1;
                            continue;
                        }
                        break;
                    }
                    i += 1;
                    i += match is_script {
                        true => memchr2(b'<', b'-', &rest[i..]).unwrap_or(rest.len() - i),
                        false => memchr(b'<', &rest[i..]).unwrap_or(rest.len() - i),
                    };
                }
                if i != 0 {
                    self.recent_length = 0;
                    self.state = TokenizerState::RawText { script };
                }
                SkipOutcome::Advanced(i)
            }
            _ => SkipOutcome::Advanced(0),
        };
    }

    /// Dispatches `event` to `on_event`, returning `true` if scanning should stop.
    #[inline]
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
    #[inline]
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
                    let tag = if !self.name_checked {
                        self.name_checked = true;
                        let tag = self.tag_class();
                        self.cached_tag_class = tag;
                        if self.dispatch(
                            TokenEvent::StartTagName {
                                start: self.markup_start,
                                tag,
                            },
                            on_event,
                        ) {
                            return true;
                        }
                        tag
                    } else {
                        self.cached_tag_class
                    };
                    let self_closing = position == TagPosition::SelfClosing;
                    let html_is_amp = self.html_is_amp;
                    let is_title = tag == TagClass::HeadAllowed && self.name_is(b"title");
                    let is_raw_text = matches!(tag, TagClass::HeadAllowed | TagClass::Other)
                        && self.is_raw_text_element();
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
                    self.cached_tag_class = tag;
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

        let sees_comment_open = is_script
            && script == ScriptState::Data
            && byte == b'-'
            && self.recent_ends_with(&[b"<!--"], false);
        let sees_comment_close = is_script
            && script != ScriptState::Data
            && byte == b'>'
            && self.recent_ends_with(&[b"-->"], false);
        let sees_script_open = is_script
            && delimiter
            && script == ScriptState::Escaped
            && self.recent_ends_with(&[b"<script"], true);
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

    #[inline]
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

    #[inline]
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

/// Whether `rest`, the bytes right after `<`, starts an open (`closing == false`) or close
/// (`closing == true`) tag named `name` followed by a tag-name delimiter.
fn is_raw_tag_named(rest: &[u8], closing: bool, name: &[u8]) -> bool {
    let start = if closing {
        if rest.first() != Some(&b'/') {
            return false;
        }
        1
    } else {
        0
    };
    return rest.len() > start + name.len()
        && compare_case_insensitive(&rest[start..start + name.len()], name)
        && matches!(
            rest[start + name.len()],
            b'>' | b'/' | b'\t' | b'\n' | b'\x0C' | b'\r' | b' '
        );
}

/// Whether the character reference whose name follows the `&`, ended by a `;` when `terminated`,
/// decodes to whitespace: a numeric one to a tab, a line feed, a form feed, a carriage return or a
/// space (its `;` optional, as the parser has it), or `&Tab;` or `&NewLine;`.
pub(super) fn is_whitespace_reference(name: &[u8], terminated: bool) -> bool {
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
