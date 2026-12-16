// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Unified `memchr`-accelerated streaming HTML tokenizer shared by [`super::HeadScanner`] and
//! [`super::find_injection_point`].

use memchr::{memchr, memchr2, memchr3};

use super::super::encoding::{compare_case_insensitive, has_encoding_attributes};
use super::super::fsm::{
    comment_closes_on, next_template_depth, step_cdata_prefix, step_comment, step_markup_decl_open,
    step_raw_text_state, step_tag_position, tag_closes_on, CommentState, Context, MarkupDeclAction,
    RawTextAction, ScriptState, TagClass, TagPosition,
};

/// Scanning profile controlling which HTML constructs [`Tokenizer`] tracks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum TokenizerMode {
    /// Streaming head search ([`super::HeadScanner`]): tracks BOM, `<!DOCTYPE html>`, AMP `<html>`
    /// attributes, and emits `StartTagName` as soon as a start tag's name ends.
    HeadScan,
    /// Post-`<head>` meta walk ([`super::find_injection_point`]): stops on `<![CDATA[` and skips
    /// BOM, doctype, AMP, and `StartTagName` tracking.
    HeadWalk,
    /// WHATWG raw-byte encoding prescan ([`contains_encoding_declaration`]): ignores raw-text,
    /// `<template>`, `<plaintext>`, and `<![CDATA[` nesting.
    Prescan,
}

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

/// Fixed-capacity ASCII-lowercased byte buffer with overflow tracking.
struct LowerBuf<const N: usize> {
    buf: [u8; N],
    len: usize,
    overflow: bool,
}

impl<const N: usize> LowerBuf<N> {
    #[inline]
    const fn new() -> Self {
        return Self {
            buf: [0; N],
            len: 0,
            overflow: false,
        };
    }

    #[inline]
    fn clear(&mut self) {
        self.len = 0;
        self.overflow = false;
    }

    #[inline]
    fn push(&mut self, byte: u8) {
        if self.len < N {
            self.buf[self.len] = byte.to_ascii_lowercase();
            self.len += 1;
        } else {
            self.overflow = true;
        }
    }

    #[inline]
    fn extend_truncated(&mut self, bytes: &[u8]) {
        let taken = bytes.len().min(N - self.len);
        for (slot, byte) in self.buf[self.len..].iter_mut().zip(&bytes[..taken]) {
            *slot = byte.to_ascii_lowercase();
        }
        self.len += taken;
    }

    #[inline]
    fn as_slice(&self) -> &[u8] {
        return &self.buf[..self.len];
    }

    #[inline]
    fn exact(&self) -> Option<&[u8]> {
        return (!self.overflow).then_some(self.as_slice());
    }
}

/// Single streaming HTML tokenizer shared by [`super::HeadScanner`] and
/// [`super::find_injection_point`].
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
    /// Lower case name of the tag or raw-text element currently being read.
    name: LowerBuf<MAX_TAG_NAME>,
    pub(super) name_checked: bool,
    cached_tag_class: TagClass,
    /// The last bytes of raw text content, lower case, to match its closing tag across chunks.
    recent: [u8; MAX_RECENT],
    recent_length: usize,
    /// Whether the end tag currently being read is finishing a raw text element (e.g. `</script >`).
    closing_raw_text: bool,
    /// The first bytes of the `<!` declaration being read, lower case, and whether the markup is one.
    declaration: LowerBuf<MAX_DECLARATION>,
    declaration_open: bool,
    /// Case-sensitive match progress against `b"[CDATA["` after `<!` (`0xFF` once mismatched).
    cdata_matched: u8,
    mode: TokenizerMode,
    mark_length: usize,
    /// Whether non-whitespace text in `Data` is currently ignored (body recovery or prescan mode).
    ignore_text: bool,
    /// How many `<template>` elements are open.
    pub(super) template_depth: u32,
    /// Attribute name of the current `<html>` tag being read, lower case.
    attribute: LowerBuf<MAX_ATTRIBUTE>,
    html_is_amp: bool,
}

impl Tokenizer {
    pub(super) fn new(start_offset: usize, mode: TokenizerMode) -> Self {
        return Self {
            state: TokenizerState::Data,
            offset: start_offset,
            free_whitespace: 0,
            markup_start: start_offset,
            name: LowerBuf::new(),
            name_checked: false,
            cached_tag_class: TagClass::Other,
            recent: [0; MAX_RECENT],
            recent_length: 0,
            closing_raw_text: false,
            declaration: LowerBuf::new(),
            declaration_open: false,
            cdata_matched: 0xFF,
            mode,
            mark_length: 0,
            ignore_text: mode == TokenizerMode::Prescan,
            template_depth: 0,
            attribute: LowerBuf::new(),
            html_is_amp: false,
        };
    }

    #[inline]
    pub(super) fn exact_name(&self) -> Option<&[u8]> {
        return self.name.exact();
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
        return match self.name.exact() {
            Some(b"html") => TagClass::Html,
            Some(b"head") => TagClass::Head,
            Some(b"body") => TagClass::Body,
            Some(b"meta") => TagClass::Meta,
            Some(b"template") => TagClass::Template,
            Some(b"svg" | b"math") => TagClass::Foreign,
            Some(b"frameset") => TagClass::Frameset,
            Some(
                b"base" | b"basefont" | b"bgsound" | b"link" | b"noframes" | b"noscript"
                | b"script" | b"style" | b"title",
            ) => TagClass::HeadAllowed,
            Some(b"plaintext") => TagClass::Plaintext,
            Some(b"br") => TagClass::Br,
            _ => TagClass::Other,
        };
    }

    #[inline]
    fn is_raw_text_element(&self) -> bool {
        return matches!(
            self.name.exact(),
            Some(
                b"script"
                    | b"style"
                    | b"title"
                    | b"textarea"
                    | b"xmp"
                    | b"iframe"
                    | b"noembed"
                    | b"noframes"
                    | b"noscript"
            )
        );
    }

    #[inline]
    pub(super) fn name_is(&self, expected: &[u8]) -> bool {
        return self.name.exact() == Some(expected);
    }

    /// Whether the unfinished markup currently being read could still turn out to be a `<meta>`
    /// start tag.
    pub(super) fn could_be_meta_start_tag(&self) -> bool {
        return match self.state {
            TokenizerState::TagOpen => true,
            TokenizerState::Tag {
                closing: false,
                position: TagPosition::TagName,
            } => self
                .name
                .exact()
                .is_some_and(|n| return b"meta".starts_with(n)),
            TokenizerState::Tag { closing: false, .. } => self.name_is(b"meta"),
            _ => false,
        };
    }

    /// Feeds `chunk` through the tokenizer, invoking `on_event` for each token event.
    ///
    /// Returns `Some(end_index)` if `on_event` returned [`ScanControl::Break`], where `end_index`
    /// is the index within `chunk` just past the byte that triggered the break (or at the text byte
    /// when broken during a `Data` skip).
    pub(super) fn feed(
        &mut self,
        chunk: &[u8],
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> Option<usize> {
        let mut index = 0;
        loop {
            match self.skip(&chunk[index..], self.offset + index) {
                SkipOutcome::Advanced(skipped) => index += skipped,
                SkipOutcome::TextAt { at, advance } => {
                    index += advance;
                    if self.dispatch(TokenEvent::Text { at }, on_event) {
                        self.offset += chunk.len();
                        return Some(index);
                    }
                    index = (index + 1).min(chunk.len());
                    continue;
                }
            }
            let Some(&byte) = chunk.get(index) else {
                break;
            };
            if self.step(byte, self.offset + index, on_event) {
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
                if rest.first() == Some(&b'<')
                    && (self.mode != TokenizerMode::HeadScan || position >= 3) =>
            {
                SkipOutcome::Advanced(self.skip_data_tag(rest, position))
            }
            TokenizerState::Data if self.template_depth > 0 || self.ignore_text => {
                SkipOutcome::Advanced(memchr(b'<', rest).unwrap_or(rest.len()))
            }
            TokenizerState::Data => self.skip_data_whitespace(rest, position),
            TokenizerState::BogusComment
                if self.mode == TokenizerMode::HeadScan || self.cdata_matched >= 7 =>
            {
                let skipped = memchr(b'>', rest).unwrap_or(rest.len());
                if self.mode == TokenizerMode::HeadScan {
                    self.declaration.extend_truncated(&rest[..skipped]);
                }
                SkipOutcome::Advanced(skipped)
            }
            TokenizerState::Tag {
                closing,
                position: TagPosition::TagName,
            } => SkipOutcome::Advanced(self.skip_tag_name(rest, closing)),
            TokenizerState::Tag {
                closing,
                mut position,
            } if self.mode != TokenizerMode::HeadScan
                || closing
                || !self.name_is(b"html")
                || self.template_depth > 0 =>
            {
                let skipped = scan_tag_to_close(rest, &mut position);
                self.state = TokenizerState::Tag { closing, position };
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
            TokenizerState::RawText { script } if !self.recent_holds_sequence_start() => {
                SkipOutcome::Advanced(self.skip_raw_text(rest, script))
            }
            _ => SkipOutcome::Advanced(0),
        };
    }

    #[inline]
    fn skip_data_tag(&mut self, rest: &[u8], position: usize) -> usize {
        let (closing, first, start) = match rest {
            [b'<', b1, ..] if b1.is_ascii_alphabetic() => (false, *b1, 2),
            [b'<', b'/', b2, ..] if b2.is_ascii_alphabetic() => (true, *b2, 3),
            _ => return 0,
        };
        self.open_markup(position);
        self.name.push(first);
        let mut consumed = start + self.scan_tag_name(&rest[start..]);
        let mut tag_pos = TagPosition::TagName;
        if closing || self.mode != TokenizerMode::HeadScan {
            if consumed < rest.len() && !is_tag_name_delimiter(rest[consumed]) {
                self.name.overflow = true;
            }
            consumed += scan_tag_to_close(&rest[consumed..], &mut tag_pos);
        }
        self.state = TokenizerState::Tag {
            closing,
            position: tag_pos,
        };
        return consumed;
    }

    #[inline]
    fn skip_data_whitespace(&mut self, rest: &[u8], position: usize) -> SkipOutcome {
        let skipped = memchr2(b'<', b'&', rest).unwrap_or(rest.len());
        let markup_follows = skipped < rest.len();
        if let Some(text) = self.text_start(&rest[..skipped], position, markup_follows) {
            return SkipOutcome::TextAt {
                at: text,
                advance: text.saturating_sub(position),
            };
        }
        self.free_whitespace += skipped;
        return SkipOutcome::Advanced(skipped);
    }

    #[inline]
    fn scan_tag_name(&mut self, rest: &[u8]) -> usize {
        let mut i = 0;
        while i < rest.len() && self.name.len < MAX_TAG_NAME && !is_tag_name_delimiter(rest[i]) {
            self.name.push(rest[i]);
            i += 1;
        }
        return i;
    }

    #[inline]
    fn skip_tag_name(&mut self, rest: &[u8], closing: bool) -> usize {
        let i = self.scan_tag_name(rest);
        if i != 0 || (!closing && self.mode == TokenizerMode::HeadScan && !self.name_checked) {
            return i;
        }
        let skipped = rest
            .iter()
            .position(|&b| return is_tag_name_delimiter(b))
            .unwrap_or(rest.len());
        if skipped != 0 {
            self.name.overflow = true;
        }
        return skipped;
    }

    #[inline]
    fn skip_raw_text(&mut self, rest: &[u8], mut script: ScriptState) -> usize {
        let is_script = self.name_is(b"script");
        let safe_limit = rest.len().saturating_sub(MAX_RECENT);
        let next_candidate = |slice: &[u8]| {
            return match is_script {
                true => memchr2(b'<', b'-', slice).unwrap_or(slice.len()),
                false => memchr(b'<', slice).unwrap_or(slice.len()),
            };
        };

        let mut i = next_candidate(rest);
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
            if rest[i] == b'<' && is_raw_tag_named(&rest[i + 1..], true, self.name.as_slice()) {
                if is_script && script == ScriptState::DoubleEscaped {
                    script = ScriptState::Escaped;
                    i += 3 + self.name.len;
                    continue;
                }
                break;
            }
            i += 1;
            i += next_candidate(&rest[i..]);
        }
        if i != 0 {
            self.recent_length = 0;
            self.state = TokenizerState::RawText { script };
        }
        return i;
    }

    /// Dispatches `event` to `on_event`, returning `true` if scanning should stop.
    #[inline]
    fn dispatch(
        &mut self,
        event: TokenEvent,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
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
    fn step(
        &mut self,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        return match self.state {
            TokenizerState::Plaintext => false,
            TokenizerState::Data => {
                self.step_data(byte, offset);
                false
            }
            TokenizerState::CharacterReference { name, length } => {
                self.step_character_reference(name, length, byte, offset, on_event)
            }
            TokenizerState::TagOpen => self.step_tag_open(byte, offset, on_event),
            TokenizerState::EndTagOpen => {
                self.step_end_tag_open(byte);
                false
            }
            TokenizerState::Tag { closing, position } => {
                self.step_tag(closing, position, byte, offset, on_event)
            }
            TokenizerState::MarkupDeclarationOpen { dashes } => {
                self.step_markup_decl_open(dashes, byte, offset, on_event)
            }
            TokenizerState::Comment(comment_state) => {
                self.step_comment_state(comment_state, byte, offset, on_event)
            }
            TokenizerState::BogusComment => self.step_bogus_comment(byte, offset, on_event),
            TokenizerState::RawText { script } => {
                self.step_raw_text(script, byte, offset, on_event)
            }
        };
    }

    #[inline]
    fn step_data(&mut self, byte: u8, offset: usize) {
        match byte {
            b'<' => self.open_markup(offset),
            b'&' if self.template_depth == 0 && !self.ignore_text => {
                self.markup_start = offset;
                self.state = TokenizerState::CharacterReference {
                    name: [0; MAX_REFERENCE],
                    length: 0,
                };
            }
            _ => {}
        }
    }

    #[inline]
    fn step_character_reference(
        &mut self,
        mut name: [u8; MAX_REFERENCE],
        length: usize,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        let continues = byte.is_ascii_alphanumeric() || (length == 0 && byte == b'#');
        if continues && length < MAX_REFERENCE {
            name[length] = byte;
            self.state = TokenizerState::CharacterReference {
                name,
                length: length + 1,
            };
            return false;
        }
        self.state = TokenizerState::Data;
        if !is_whitespace_reference(&name[..length], byte == b';') {
            return self.dispatch(
                TokenEvent::Text {
                    at: self.markup_start,
                },
                on_event,
            );
        }
        if byte == b';' {
            return false;
        }
        if !matches!(byte, b'<' | b'&' | b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') {
            return self.dispatch(TokenEvent::Text { at: offset }, on_event);
        }
        // The whitespace reference ends before this byte, which is read as Data.
        return self.step(byte, offset, on_event);
    }

    #[inline]
    fn step_tag_open(
        &mut self,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        match byte {
            b'!' => self.state = TokenizerState::MarkupDeclarationOpen { dashes: 0 },
            b'/' => self.state = TokenizerState::EndTagOpen,
            b'?' => self.state = TokenizerState::BogusComment,
            _ if byte.is_ascii_alphabetic() => {
                self.name.push(byte);
                self.state = TokenizerState::Tag {
                    closing: false,
                    position: TagPosition::TagName,
                };
            }
            _ if self.template_depth == 0 && !self.ignore_text => {
                self.state = TokenizerState::Data;
                return self.dispatch(
                    TokenEvent::Text {
                        at: self.markup_start,
                    },
                    on_event,
                );
            }
            b'<' => self.open_markup(offset),
            _ => self.state = TokenizerState::Data,
        }
        return false;
    }

    #[inline]
    fn step_end_tag_open(&mut self, byte: u8) {
        match byte {
            // `</>` is dropped altogether.
            b'>' => self.state = TokenizerState::Data,
            _ if byte.is_ascii_alphabetic() => {
                self.name.push(byte);
                self.state = TokenizerState::Tag {
                    closing: true,
                    position: TagPosition::TagName,
                };
            }
            // `</` followed by anything but a letter is a bogus comment.
            _ => self.state = TokenizerState::BogusComment,
        }
    }

    #[inline]
    fn step_tag(
        &mut self,
        closing: bool,
        position: TagPosition,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        if tag_closes_on(position, byte) {
            return match closing {
                true => self.finish_closing_tag(offset, on_event),
                false => self.finish_start_tag(position, offset, on_event),
            };
        }

        let next = step_tag_position(position, byte);
        if position == TagPosition::TagName && next == TagPosition::TagName {
            self.name.push(byte);
        }
        if self.mode == TokenizerMode::HeadScan && !closing {
            if position == TagPosition::TagName
                && !self.name_checked
                && (next != position || self.name.overflow)
                && self.emit_start_tag_name(on_event).is_none()
            {
                return true;
            }
            if self.name_is(b"html") && self.template_depth == 0 {
                self.read_html_attribute(position, next, byte);
            }
        }
        self.state = TokenizerState::Tag {
            closing,
            position: next,
        };
        return false;
    }

    #[inline]
    fn emit_start_tag_name(
        &mut self,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> Option<TagClass> {
        self.name_checked = true;
        let tag = self.tag_class();
        self.cached_tag_class = tag;
        let stop = self.dispatch(
            TokenEvent::StartTagName {
                start: self.markup_start,
                tag,
            },
            on_event,
        );
        return (!stop).then_some(tag);
    }

    #[inline]
    fn finish_closing_tag(
        &mut self,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        if self.closing_raw_text {
            self.closing_raw_text = false;
            self.state = TokenizerState::Data;
            return self.dispatch(TokenEvent::RawTextEnd { end: offset + 1 }, on_event);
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

    #[inline]
    fn finish_start_tag(
        &mut self,
        position: TagPosition,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        if self.mode == TokenizerMode::HeadScan
            && position == TagPosition::AttributeName
            && self.name_is(b"html")
        {
            self.end_html_attribute();
        }
        let tag = match self.name_checked {
            true => self.cached_tag_class,
            false if self.mode == TokenizerMode::HeadScan => {
                match self.emit_start_tag_name(on_event) {
                    Some(tag) => tag,
                    None => return true,
                }
            }
            false => self.tag_class(),
        };
        let is_raw_text =
            matches!(tag, TagClass::HeadAllowed | TagClass::Other) && self.is_raw_text_element();
        let event = TokenEvent::StartTagEnd {
            start: self.markup_start,
            end: offset + 1,
            tag,
            self_closing: position == TagPosition::SelfClosing,
            html_is_amp: self.html_is_amp,
            is_title: tag == TagClass::HeadAllowed && self.name_is(b"title"),
            is_raw_text,
        };
        if self.dispatch(event, on_event) {
            return true;
        }
        if self.mode == TokenizerMode::Prescan {
            self.state = TokenizerState::Data;
            return false;
        }
        self.state = match tag {
            TagClass::Template => {
                self.template_depth = next_template_depth(self.template_depth, true);
                TokenizerState::Data
            }
            TagClass::Plaintext => TokenizerState::Plaintext,
            _ if is_raw_text => {
                self.recent_length = 0;
                TokenizerState::RawText {
                    script: ScriptState::Data,
                }
            }
            _ => TokenizerState::Data,
        };
        return false;
    }

    #[inline]
    fn step_markup_decl_open(
        &mut self,
        dashes: u8,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        match step_markup_decl_open(dashes, byte) {
            MarkupDeclAction::SawOneDash => {
                self.state = TokenizerState::MarkupDeclarationOpen { dashes: 1 };
            }
            MarkupDeclAction::EnterComment => {
                self.state = TokenizerState::Comment(CommentState::OpenDash2);
            }
            MarkupDeclAction::CloseEmpty => {
                return self.emit_free_markup_end(offset, false, false, on_event);
            }
            MarkupDeclAction::EnterDeclaration => {
                self.declaration_open = true;
                if self.mode == TokenizerMode::HeadScan {
                    self.declaration.extend_truncated(&[byte]);
                }
                self.cdata_matched = match self.mode != TokenizerMode::HeadScan {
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
        return false;
    }

    #[inline]
    fn step_comment_state(
        &mut self,
        comment_state: CommentState,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        if comment_closes_on(comment_state, byte) {
            return self.emit_free_markup_end(offset, false, false, on_event);
        }
        self.state = TokenizerState::Comment(step_comment(comment_state, byte));
        return false;
    }

    #[inline]
    fn step_bogus_comment(
        &mut self,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        if byte == b'>' {
            let (is_doctype, is_html_doctype) = match self.mode == TokenizerMode::HeadScan {
                true => (self.is_doctype(), self.is_html_doctype()),
                false => (false, false),
            };
            return self.emit_free_markup_end(offset, is_doctype, is_html_doctype, on_event);
        }
        if self.mode == TokenizerMode::HeadScan {
            self.declaration.extend_truncated(&[byte]);
            return false;
        }
        if self.cdata_matched < 7 {
            self.cdata_matched = step_cdata_prefix(self.cdata_matched, byte);
            if self.cdata_matched == 7 {
                if self.mode == TokenizerMode::Prescan {
                    self.state = TokenizerState::Data;
                    return false;
                }
                return self.dispatch(
                    TokenEvent::Cdata {
                        start: self.markup_start,
                    },
                    on_event,
                );
            }
        }
        return false;
    }

    #[inline]
    fn emit_free_markup_end(
        &mut self,
        offset: usize,
        is_doctype: bool,
        is_html_doctype: bool,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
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

    fn step_raw_text(
        &mut self,
        script: ScriptState,
        byte: u8,
        offset: usize,
        on_event: &mut dyn FnMut(&Self, TokenEvent) -> ScanControl,
    ) -> bool {
        self.push_recent(byte.to_ascii_lowercase());
        let is_script = self.name_is(b"script");
        let delimiter = is_tag_name_delimiter(byte);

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
        let sees_end_tag = delimiter && self.recent_ends_with(&[b"</", self.name.as_slice()], true);

        let next_script = match step_raw_text_state(
            script,
            is_script,
            sees_comment_open,
            sees_comment_close,
            sees_script_open,
            sees_end_tag,
            byte == b'>',
        ) {
            RawTextAction::StayData => ScriptState::Data,
            RawTextAction::StayEscaped => ScriptState::Escaped,
            RawTextAction::StayDoubleEscaped => ScriptState::DoubleEscaped,
            RawTextAction::CloseImmediate => {
                self.state = TokenizerState::Data;
                return self.dispatch(TokenEvent::RawTextEnd { end: offset + 1 }, on_event);
            }
            RawTextAction::EnterClosingTag => {
                self.closing_raw_text = true;
                self.state = TokenizerState::Tag {
                    closing: true,
                    position: match byte {
                        b'/' => TagPosition::SelfClosing,
                        _ => TagPosition::BeforeAttributeName,
                    },
                };
                return false;
            }
        };
        self.state = TokenizerState::RawText {
            script: next_script,
        };
        return false;
    }

    #[inline]
    fn open_markup(&mut self, offset: usize) {
        self.markup_start = offset;
        self.name.clear();
        self.name_checked = false;
        self.closing_raw_text = false;
        self.declaration.clear();
        self.declaration_open = false;
        self.cdata_matched = 0xFF;
        self.attribute.clear();
        self.html_is_amp = false;
        self.state = TokenizerState::TagOpen;
    }

    fn read_html_attribute(&mut self, position: TagPosition, next: TagPosition, byte: u8) {
        match (position, next) {
            (TagPosition::AttributeName, TagPosition::AttributeName) => self.attribute.push(byte),
            (_, TagPosition::AttributeName) => {
                self.attribute.clear();
                self.attribute.push(byte);
            }
            (TagPosition::AttributeName, _) => self.end_html_attribute(),
            _ => {}
        }
    }

    fn end_html_attribute(&mut self) {
        if self
            .attribute
            .exact()
            .is_some_and(|attr| return AMP_ATTRIBUTES.contains(&attr))
        {
            self.html_is_amp = true;
        }
        self.attribute.clear();
    }

    fn is_doctype(&self) -> bool {
        return self.declaration_open && self.declaration.as_slice().starts_with(b"doctype");
    }

    fn is_html_doctype(&self) -> bool {
        if !self.declaration_open {
            return false;
        }
        let Some(rest) = self.declaration.as_slice().strip_prefix(b"doctype") else {
            return false;
        };
        let Some(after) = rest.trim_ascii_start().strip_prefix(b"html") else {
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
        if self.mode == TokenizerMode::HeadScan
            && position == self.mark_length
            && position < BOM.len()
        {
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

#[inline]
fn is_tag_name_delimiter(byte: u8) -> bool {
    return matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>');
}

/// Whether `rest`, the bytes right after `<`, starts an open (`closing == false`) or close
/// (`closing == true`) tag named `name` followed by a tag-name delimiter.
#[inline]
fn is_raw_tag_named(rest: &[u8], closing: bool, name: &[u8]) -> bool {
    let start = match closing {
        true if rest.first() == Some(&b'/') => 1,
        true => return false,
        false => 0,
    };
    return rest.len() > start + name.len()
        && compare_case_insensitive(&rest[start..start + name.len()], name)
        && is_tag_name_delimiter(rest[start + name.len()]);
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

/// Bytes that may change [`TagPosition`] inside a tag name, attribute name, or unquoted attribute
/// value: whitespace, `/`, `=`, quotes, and `>`.
const TAG_DELIMITERS: [bool; 256] = {
    let mut table = [false; 256];
    let delimiters = *b"\t\n\x0C\r /='\">";
    let mut i = 0;
    while i < delimiters.len() {
        table[delimiters[i] as usize] = true;
        i += 1;
    }
    table
};

/// Advances through tag bytes in `rest`, updating `position` until either a closing `>` is
/// reached (returning its index) or `rest` ends (returning `rest.len()`).
#[inline]
fn scan_tag_to_close(rest: &[u8], position: &mut TagPosition) -> usize {
    let mut i = 0;
    while i < rest.len() {
        match *position {
            TagPosition::QuotedDouble => {
                let Some(rel) = memchr(b'"', &rest[i..]) else {
                    return rest.len();
                };
                *position = TagPosition::BeforeAttributeName;
                i += rel + 1;
                continue;
            }
            TagPosition::QuotedSingle => {
                let Some(rel) = memchr(b'\'', &rest[i..]) else {
                    return rest.len();
                };
                *position = TagPosition::BeforeAttributeName;
                i += rel + 1;
                continue;
            }
            TagPosition::TagName
            | TagPosition::AttributeName
            | TagPosition::UnquotedAttributeValue => {
                while i < rest.len() && !TAG_DELIMITERS[usize::from(rest[i])] {
                    i += 1;
                }
                if i >= rest.len() {
                    return rest.len();
                }
            }
            _ => {}
        }
        let byte = rest[i];
        if tag_closes_on(*position, byte) {
            return i;
        }
        *position = step_tag_position(*position, byte);
        i += 1;
    }
    return rest.len();
}

/// Returns whether `content` holds a character encoding declaration according to the browser's
/// raw-byte encoding prescan, driven by [`Tokenizer`] in [`TokenizerMode::Prescan`].
pub(in super::super) fn contains_encoding_declaration(content: &[u8]) -> bool {
    if !holds_meta_tag(content) {
        return false;
    }
    let mut found = false;
    let mut tokenizer = Tokenizer::new(0, TokenizerMode::Prescan);
    tokenizer.feed(content, &mut |_tok, event| {
        if let TokenEvent::StartTagEnd {
            start,
            end,
            tag: TagClass::Meta,
            ..
        } = event
        {
            if has_encoding_attributes(&content[start..end]) {
                found = true;
                return ScanControl::Break;
            }
        }
        return ScanControl::Continue;
    });
    if found {
        return true;
    }
    return matches!(
        tokenizer.state,
        TokenizerState::Tag {
            closing: false,
            position,
        } if position != TagPosition::TagName
    ) && tokenizer.name_is(b"meta")
        && has_encoding_attributes(&content[tokenizer.markup_start..]);
}

/// Whether `content` holds `<meta`, in any case, anywhere: cheap branchless necessary condition for
/// [`contains_encoding_declaration`].
fn holds_meta_tag(content: &[u8]) -> bool {
    let Some(positions) = content.len().checked_sub(b"<meta".len() - 1) else {
        return false;
    };
    let view = |shift: usize| return &content[shift..shift + positions];
    return view(0)
        .iter()
        .zip(view(1))
        .zip(view(2))
        .zip(view(3))
        .zip(view(4))
        .fold(false, |found, ((((&lt, &m), &e), &t), &a)| {
            return found
                | ((lt == b'<')
                    & (m | 0x20 == b'm')
                    & (e | 0x20 == b'e')
                    & (t | 0x20 == b't')
                    & (a | 0x20 == b'a'));
        });
}
