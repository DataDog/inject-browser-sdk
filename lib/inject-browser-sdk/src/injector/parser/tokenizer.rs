// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Unified `memchr`-accelerated streaming HTML tokenizer shared by [`super::HeadScanner`] and
//! [`super::find_injection_point`].

use super::super::encoding::has_encoding_attributes;
use super::super::fsm::{
    comment_closes_on, next_template_depth, step_cdata_prefix, step_comment, step_markup_decl_open,
    step_raw_text_state, step_tag_position, tag_closes_on, CommentState, Context, MarkupDeclAction,
    RawTextAction, ScriptState, TagClass, TagPosition,
};
use super::super::runs::{is_tag_name_delimiter, is_whitespace, Run};

#[cfg(kani)]
pub(super) mod proofs;
#[cfg(test)]
mod tests;

/// Scanning profile controlling which HTML constructs [`Tokenizer`] tracks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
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

/// Control flow returned by a token event handler.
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

const BOM: &[u8] = b"\xEF\xBB\xBF";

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
#[cfg_attr(kani, derive(kani::Arbitrary))]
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
#[cfg_attr(kani, derive(kani::Arbitrary))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub(super) struct Token {
    pub(super) event: TokenEvent,
    pub(super) depth: u32,
    pub(super) chunk_end: usize,
}

/// Fixed-capacity ASCII-lowercased byte buffer with overflow tracking.
#[cfg_attr(kani, derive(kani::Arbitrary))]
#[cfg_attr(any(kani, test), derive(Debug, Clone, PartialEq, Eq))]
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
    fn push_truncated(&mut self, byte: u8) {
        if self.len < N {
            self.push(byte);
        }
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
#[cfg_attr(kani, derive(kani::Arbitrary))]
#[cfg_attr(any(kani, test), derive(Debug, Clone, PartialEq, Eq))]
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

    /// Returns the next event with the enclosing template depth and chunk-relative stop position.
    /// A `>` ending a name stays at `index` until the next call emits the tag end.
    pub(super) fn next_event(&mut self, chunk: &[u8], index: &mut usize) -> Option<Token> {
        #[cfg(kani)]
        let entry = self.cursor(*index);
        parser_loop!(
            *index < chunk.len(),
            [*self, *index],
            entry.silent(self, *index, chunk.len()),
            *index,
            {
                if *index + 1 < chunk.len() {
                    self.skip_silent(chunk, index);
                    if *index == chunk.len() {
                        break;
                    }
                }
                if let Some(token) = self.step_token(chunk[*index], index) {
                    return Some(token);
                }
            }
        );
        return None;
    }

    #[inline]
    fn skip_silent(&mut self, chunk: &[u8], index: &mut usize) {
        if matches!(
            self.state,
            TokenizerState::Tag {
                position: TagPosition::TagName,
                ..
            }
        ) && self.name.len < MAX_TAG_NAME
        {
            self.scan_name(chunk, index);
        } else if let Some((closing, mut position)) = self.untracked_attributes() {
            *index += scan_attributes(&chunk[*index..], &mut position);
            self.state = TokenizerState::Tag { closing, position };
        } else if let Some(run) = self.run(self.offset + *index) {
            let count = run.prefix(&chunk[*index..]);
            self.advance(run, count, index);
        }
    }

    #[inline(always)]
    fn step_token(&mut self, byte: u8, index: &mut usize) -> Option<Token> {
        let depth = self.template_depth;
        let position = self.offset + *index;
        if matches!(self.state, TokenizerState::Data) && depth == 0 && !self.ignore_text {
            if let Some(at) = self.step_text(byte, position) {
                let chunk_end = *index;
                *index += 1;
                return Some(Token {
                    event: TokenEvent::Text { at },
                    depth,
                    chunk_end,
                });
            }
        }
        let chunk_end = *index + 1;
        let Some(event) = self.step(byte, position) else {
            *index = chunk_end;
            return None;
        };
        if byte != b'>' || !matches!(event, TokenEvent::StartTagName { .. }) {
            *index = chunk_end;
        }
        return Some(Token {
            event,
            depth: depth.min(self.template_depth),
            chunk_end,
        });
    }

    #[inline]
    fn step_text(&mut self, byte: u8, position: usize) -> Option<usize> {
        if self.reading_bom(position) {
            if byte == BOM[position] {
                self.mark_length += 1;
                self.free_whitespace += 1;
                return None;
            }
            if position != 0 {
                return Some(0);
            }
        }
        if is_whitespace(byte) {
            self.free_whitespace += 1;
            return None;
        }
        return (!matches!(byte, b'<' | b'&')).then_some(position);
    }

    #[inline]
    fn reading_bom(&self, position: usize) -> bool {
        return self.mode == TokenizerMode::HeadScan
            && position == self.mark_length
            && position < BOM.len();
    }

    #[inline]
    fn scan_name(&mut self, chunk: &[u8], index: &mut usize) {
        #[cfg(kani)]
        let start = *index;
        parser_loop!(
            *index < chunk.len(),
            [*index, self.name],
            start <= *index && *index <= chunk.len() && self.name.len <= MAX_TAG_NAME,
            *index,
            {
                if !self.push_name_byte(chunk[*index]) {
                    break;
                }
                *index += 1;
            }
        );
    }

    #[inline]
    fn push_name_byte(&mut self, byte: u8) -> bool {
        if self.name.len == MAX_TAG_NAME || self.name.overflow || is_tag_name_delimiter(byte) {
            return false;
        }
        self.name.push(byte);
        return true;
    }

    #[inline(always)]
    fn untracked_attributes(&self) -> Option<(bool, TagPosition)> {
        let TokenizerState::Tag { closing, position } = self.state else {
            return None;
        };
        if position == TagPosition::TagName {
            return None;
        }
        let tracking_amp = !closing
            && self.mode == TokenizerMode::HeadScan
            && self.template_depth == 0
            && self.name_is(b"html");
        return (!tracking_amp).then_some((closing, position));
    }

    #[inline(always)]
    fn run(&self, position: usize) -> Option<Run> {
        return match self.state {
            TokenizerState::Plaintext => Some(Run::All),
            TokenizerState::Data if self.template_depth > 0 || self.ignore_text => {
                Some(Run::Until(b'<'))
            }
            TokenizerState::Data if !self.reading_bom(position) => Some(Run::Whitespace),
            TokenizerState::BogusComment => {
                let inert = match self.mode {
                    TokenizerMode::HeadScan => self.declaration.len == MAX_DECLARATION,
                    _ => self.cdata_matched >= 7,
                };
                inert.then_some(Run::Until(b'>'))
            }
            TokenizerState::Comment(_) => Some(Run::Comment),
            TokenizerState::RawText { script } if self.recent_length == 0 => {
                if script != ScriptState::Data && self.name_is(b"script") {
                    Some(Run::Either(b'<', b'-'))
                } else {
                    Some(Run::Until(b'<'))
                }
            }
            TokenizerState::Tag { closing, position } => match position {
                TagPosition::QuotedDouble => Some(Run::Until(b'"')),
                TagPosition::QuotedSingle => Some(Run::Until(b'\'')),
                TagPosition::TagName
                    if self.name.len == MAX_TAG_NAME
                        && (closing
                            || self.mode != TokenizerMode::HeadScan
                            || self.name_checked) =>
                {
                    Some(Run::LongName)
                }
                _ => None,
            },
            _ => None,
        };
    }

    #[inline]
    fn advance(&mut self, run: Run, count: usize, index: &mut usize) {
        if count == 0 {
            return;
        }
        match run {
            Run::Whitespace => self.free_whitespace += count,
            Run::LongName => self.name.overflow = true,
            Run::Comment => self.state = TokenizerState::Comment(CommentState::Text),
            Run::All | Run::Until(_) | Run::Either(..) | Run::Attribute => {}
        }
        *index += count;
    }

    #[inline]
    pub(super) fn ignore_text(&mut self) {
        self.ignore_text = true;
    }

    #[inline(always)]
    fn step(&mut self, byte: u8, offset: usize) -> Option<TokenEvent> {
        return match self.state {
            TokenizerState::Plaintext => None,
            TokenizerState::Data => {
                self.step_data(byte, offset);
                None
            }
            TokenizerState::CharacterReference { name, length } => {
                self.step_character_reference(name, length, byte, offset)
            }
            TokenizerState::TagOpen => self.step_tag_open(byte, offset),
            TokenizerState::EndTagOpen => {
                self.step_end_tag_open(byte);
                None
            }
            TokenizerState::Tag { closing, position } => {
                self.step_tag(closing, position, byte, offset)
            }
            TokenizerState::MarkupDeclarationOpen { dashes } => {
                self.step_markup_decl_open(dashes, byte, offset)
            }
            TokenizerState::Comment(comment_state) => {
                self.step_comment_state(comment_state, byte, offset)
            }
            TokenizerState::BogusComment => self.step_bogus_comment(byte, offset),
            TokenizerState::RawText { script } => self.step_raw_text(script, byte, offset),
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
    ) -> Option<TokenEvent> {
        let continues = byte.is_ascii_alphanumeric() || (length == 0 && byte == b'#');
        if continues && length < MAX_REFERENCE {
            name[length] = byte;
            self.state = TokenizerState::CharacterReference {
                name,
                length: length + 1,
            };
            return None;
        }
        self.state = TokenizerState::Data;
        if !is_whitespace_reference(&name[..length], byte == b';') {
            return Some(TokenEvent::Text {
                at: self.markup_start,
            });
        }
        if byte == b';' {
            return None;
        }
        if !matches!(byte, b'<' | b'&' | b'\t' | b'\n' | b'\x0C' | b'\r' | b' ') {
            return Some(TokenEvent::Text { at: offset });
        }
        // The whitespace reference ends before this byte, which is read as Data.
        self.step_data(byte, offset);
        return None;
    }

    #[inline]
    fn step_tag_open(&mut self, byte: u8, offset: usize) -> Option<TokenEvent> {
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
                return Some(TokenEvent::Text {
                    at: self.markup_start,
                });
            }
            b'<' => self.open_markup(offset),
            _ => self.state = TokenizerState::Data,
        }
        return None;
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

    #[inline(always)]
    fn step_tag(
        &mut self,
        closing: bool,
        position: TagPosition,
        byte: u8,
        offset: usize,
    ) -> Option<TokenEvent> {
        if tag_closes_on(position, byte) {
            if closing {
                return Some(self.finish_closing_tag(offset));
            }
            if self.mode == TokenizerMode::HeadScan && !self.name_checked {
                return Some(self.emit_start_tag_name());
            }
            return Some(self.finish_start_tag(position, offset));
        }

        let next = step_tag_position(position, byte);
        if position == TagPosition::TagName && next == TagPosition::TagName {
            self.name.push(byte);
        }
        self.state = TokenizerState::Tag {
            closing,
            position: next,
        };
        if self.mode == TokenizerMode::HeadScan && !closing {
            if self.name_is(b"html") && self.template_depth == 0 {
                self.read_html_attribute(position, next, byte);
            }
            if position == TagPosition::TagName
                && !self.name_checked
                && (next != position || self.name.overflow)
            {
                return Some(self.emit_start_tag_name());
            }
        }
        return None;
    }

    #[inline]
    fn emit_start_tag_name(&mut self) -> TokenEvent {
        self.name_checked = true;
        let tag = self.tag_class();
        self.cached_tag_class = tag;
        return TokenEvent::StartTagName {
            start: self.markup_start,
            tag,
        };
    }

    #[inline]
    fn finish_closing_tag(&mut self, offset: usize) -> TokenEvent {
        self.state = TokenizerState::Data;
        if self.closing_raw_text {
            self.closing_raw_text = false;
            return TokenEvent::RawTextEnd { end: offset + 1 };
        }
        let tag = self.tag_class();
        if tag == TagClass::Template {
            self.template_depth = next_template_depth(self.template_depth, false);
        }
        return TokenEvent::EndTag {
            start: self.markup_start,
            end: offset + 1,
            tag,
        };
    }

    #[inline]
    fn finish_start_tag(&mut self, position: TagPosition, offset: usize) -> TokenEvent {
        if self.mode == TokenizerMode::HeadScan
            && position == TagPosition::AttributeName
            && self.name_is(b"html")
        {
            self.end_html_attribute();
        }
        let tag = match self.name_checked {
            true => self.cached_tag_class,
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
        if self.mode == TokenizerMode::Prescan {
            self.state = TokenizerState::Data;
            return event;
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
        return event;
    }

    #[inline]
    fn step_markup_decl_open(&mut self, dashes: u8, byte: u8, offset: usize) -> Option<TokenEvent> {
        match step_markup_decl_open(dashes, byte) {
            MarkupDeclAction::SawOneDash => {
                self.state = TokenizerState::MarkupDeclarationOpen { dashes: 1 };
            }
            MarkupDeclAction::EnterComment => {
                self.state = TokenizerState::Comment(CommentState::OpenDash2);
            }
            MarkupDeclAction::CloseEmpty => {
                return Some(self.emit_free_markup_end(offset, false, false));
            }
            MarkupDeclAction::EnterDeclaration => {
                self.declaration_open = true;
                if self.mode == TokenizerMode::HeadScan {
                    self.declaration.push_truncated(byte);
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
        return None;
    }

    #[inline]
    fn step_comment_state(
        &mut self,
        comment_state: CommentState,
        byte: u8,
        offset: usize,
    ) -> Option<TokenEvent> {
        if comment_closes_on(comment_state, byte) {
            return Some(self.emit_free_markup_end(offset, false, false));
        }
        self.state = TokenizerState::Comment(step_comment(comment_state, byte));
        return None;
    }

    #[inline]
    fn step_bogus_comment(&mut self, byte: u8, offset: usize) -> Option<TokenEvent> {
        if byte == b'>' {
            let (is_doctype, is_html_doctype) = match self.mode == TokenizerMode::HeadScan {
                true => (self.is_doctype(), self.is_html_doctype()),
                false => (false, false),
            };
            return Some(self.emit_free_markup_end(offset, is_doctype, is_html_doctype));
        }
        if self.mode == TokenizerMode::HeadScan {
            self.declaration.push_truncated(byte);
            return None;
        }
        if self.cdata_matched < 7 {
            self.cdata_matched = step_cdata_prefix(self.cdata_matched, byte);
            if self.cdata_matched == 7 {
                if self.mode == TokenizerMode::Prescan {
                    self.state = TokenizerState::Data;
                    return None;
                }
                return Some(TokenEvent::Cdata {
                    start: self.markup_start,
                });
            }
        }
        return None;
    }

    #[inline]
    fn emit_free_markup_end(
        &mut self,
        offset: usize,
        is_doctype: bool,
        is_html_doctype: bool,
    ) -> TokenEvent {
        self.state = TokenizerState::Data;
        return TokenEvent::FreeMarkupEnd {
            start: self.markup_start,
            end: offset + 1,
            is_doctype,
            is_html_doctype,
        };
    }

    fn step_raw_text(
        &mut self,
        script: ScriptState,
        byte: u8,
        offset: usize,
    ) -> Option<TokenEvent> {
        let is_script = self.name_is(b"script");
        if self.recent_length == 0 {
            if byte == b'<' || (byte == b'-' && is_script && script != ScriptState::Data) {
                self.push_recent(byte);
            }
            return None;
        }
        if self.recent_length == 1 && !matches!(byte, b'<' | b'/' | b'!' | b'-' | b'S' | b's') {
            self.recent_length = 0;
            return None;
        }
        self.push_recent(byte.to_ascii_lowercase());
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
                return Some(TokenEvent::RawTextEnd { end: offset + 1 });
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
                return None;
            }
        };
        let watch_dash = is_script && next_script != ScriptState::Data;
        if !self.recent[..self.recent_length]
            .iter()
            .any(|&past| return past == b'<' || (watch_dash && past == b'-'))
        {
            self.recent_length = 0;
        }
        self.state = TokenizerState::RawText {
            script: next_script,
        };
        return None;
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
}

impl Run {
    #[inline]
    fn attribute(position: TagPosition) -> Option<Self> {
        return match position {
            TagPosition::QuotedDouble => Some(Self::Until(b'"')),
            TagPosition::QuotedSingle => Some(Self::Until(b'\'')),
            TagPosition::AttributeName | TagPosition::UnquotedAttributeValue => {
                Some(Self::Attribute)
            }
            _ => None,
        };
    }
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

#[inline]
fn scan_attribute_run(bytes: &[u8], position: &mut TagPosition) -> usize {
    let count = Run::attribute(*position).map_or(0, |run| return run.prefix(bytes));
    let Some(&byte) = bytes.get(count) else {
        return count;
    };
    if tag_closes_on(*position, byte) {
        return count;
    }
    *position = step_tag_position(*position, byte);
    return count + 1;
}

#[inline]
fn scan_attributes(bytes: &[u8], position: &mut TagPosition) -> usize {
    let mut index = 0;
    parser_loop!(
        index < bytes.len(),
        [index, *position],
        index <= bytes.len() && *position != TagPosition::TagName,
        index,
        {
            let count = scan_attribute_run(&bytes[index..], position);
            if count == 0 {
                break;
            }
            #[cfg(kani)]
            assert!(count <= bytes.len() - index);
            index += count;
        }
    );
    return index;
}

/// Returns whether `content` holds a character encoding declaration according to the browser's
/// raw-byte encoding prescan, driven by [`Tokenizer`] in [`TokenizerMode::Prescan`].
pub(in super::super) fn contains_encoding_declaration(content: &[u8]) -> bool {
    if !holds_meta_tag(content) {
        return false;
    }
    let mut tokenizer = Tokenizer::new(0, TokenizerMode::Prescan);
    let mut index = 0;
    parser_loop!(
        index < content.len(),
        [index, tokenizer],
        tokenizer.in_chunk(TokenizerMode::Prescan, 0, index, content.len()),
        index,
        {
            let Some(token) = tokenizer.next_event(content, &mut index) else {
                break;
            };
            if let TokenEvent::StartTagEnd {
                start,
                end,
                tag: TagClass::Meta,
                ..
            } = token.event
            {
                if has_encoding_attributes(&content[start..end]) {
                    return true;
                }
            }
        }
    );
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
