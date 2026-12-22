// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Post-`<head>` meta walk deciding where within the buffered head window the snippet goes.

use super::super::encoding::{meta_kind, MetaKind};
use super::super::fsm::{
    decide_head_walk_end_tag, decide_head_walk_start_tag, HeadWalkAction, TagClass,
};
use super::super::{DOCUMENT_CHARSET_SCAN_LIMIT, WALK_LIMIT};
use super::tokenizer::{
    contains_encoding_declaration, is_whitespace_reference, ScanControl, Token, TokenEvent,
    Tokenizer, TokenizerMode, TokenizerState,
};

#[cfg(kani)]
mod proofs;

/// Where [`find_injection_point`] says the snippet goes within the buffered head window.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub(in super::super) enum Placement {
    /// At this index of the window.
    At(usize),
    /// The window ends before the walk can tell, and more data may still come: the same call on a
    /// longer window will. Never returned for a window of [`WALK_LIMIT`] bytes or more.
    NeedMore,
    /// Nowhere: any point would push a character encoding declaration further into the document.
    Decline,
}

struct HeadWalk<'a> {
    window: &'a [u8],
    charset_window: &'a [u8],
    point: usize,
    declared: bool,
    leading: bool,
    /// When skipping a raw-text element or `<template>` directly inside `<head>`:
    /// `(tag_start, content_start)`.
    open_element: Option<(usize, usize)>,
    stop: Option<usize>,
}

impl<'a> HeadWalk<'a> {
    fn new(window: &'a [u8], head_end: usize) -> Self {
        let charset_window = &window[..window.len().min(DOCUMENT_CHARSET_SCAN_LIMIT)];
        return Self {
            window,
            charset_window,
            point: head_end,
            declared: contains_encoding_declaration(&window[..head_end]),
            leading: true,
            open_element: None,
            stop: None,
        };
    }

    #[inline]
    fn declares_within(&self, start: usize, end: usize) -> bool {
        let end = end.min(self.charset_window.len());
        return contains_encoding_declaration(&self.charset_window[start.min(end)..end]);
    }

    #[inline]
    fn handle_event(&mut self, token: Token) -> ScanControl {
        if let Some(elem) = self.open_element {
            return self.handle_open_element(token, elem);
        }
        return match token.event {
            TokenEvent::Text { at } | TokenEvent::Cdata { start: at } => {
                self.stop = Some(at);
                ScanControl::Break
            }
            TokenEvent::EndTag { start, tag, .. } => {
                if decide_head_walk_end_tag(
                    tag,
                    start as u64,
                    DOCUMENT_CHARSET_SCAN_LIMIT as u64,
                    self.leading,
                ) {
                    self.stop = Some(start);
                    return ScanControl::Break;
                }
                ScanControl::Continue
            }
            TokenEvent::StartTagEnd {
                start,
                end,
                tag,
                is_title,
                is_raw_text,
                ..
            } => self.handle_start_tag_end(start, end, tag, is_title, is_raw_text),
            TokenEvent::FreeMarkupEnd { .. }
            | TokenEvent::StartTagName { .. }
            | TokenEvent::RawTextEnd { .. } => ScanControl::Continue,
        };
    }

    #[inline]
    fn handle_open_element(
        &mut self,
        token: Token,
        (elem_tag_start, elem_content_start): (usize, usize),
    ) -> ScanControl {
        match token.event {
            TokenEvent::RawTextEnd { end }
            | TokenEvent::EndTag {
                end,
                tag: TagClass::Template,
                ..
            } if token.depth == 0 => {
                if self.declares_within(elem_content_start, end) {
                    self.declared = true;
                    self.point = end;
                }
                self.open_element = None;
            }
            TokenEvent::Cdata { .. }
            | TokenEvent::StartTagEnd {
                tag: TagClass::Plaintext,
                ..
            }
            | TokenEvent::StartTagEnd {
                tag: TagClass::Foreign,
                self_closing: false,
                ..
            } => {
                self.stop = Some(elem_tag_start);
                return ScanControl::Break;
            }
            _ => {}
        }
        return ScanControl::Continue;
    }

    #[inline]
    fn handle_start_tag_end(
        &mut self,
        start: usize,
        end: usize,
        tag: TagClass,
        is_title: bool,
        is_raw_text: bool,
    ) -> ScanControl {
        match decide_head_walk_start_tag(
            tag,
            is_title,
            is_raw_text,
            start as u64,
            DOCUMENT_CHARSET_SCAN_LIMIT as u64,
            self.leading,
        ) {
            HeadWalkAction::Ignore => {}
            HeadWalkAction::CheckMeta => {
                let kind = meta_kind(&self.window[start..end]);
                self.declared |= kind == MetaKind::Encoding;
                if kind != MetaKind::Other {
                    self.point = end;
                }
            }
            HeadWalkAction::EnterOpenElement => {
                if !is_title {
                    self.leading = false;
                }
                self.open_element = Some((start, end));
            }
            HeadWalkAction::ContinueNonLeading => {
                self.leading = false;
            }
            HeadWalkAction::Stop => {
                self.stop = Some(start);
                return ScanControl::Break;
            }
        }
        return ScanControl::Continue;
    }

    /// Resolves the stop offset at the end of `window`, returning `None` when more bytes are needed.
    fn resolve_stop(&self, tok: &Tokenizer, more: bool) -> Option<usize> {
        if let Some(stop) = self.stop {
            return Some(stop);
        }
        if let Some((elem_tag_start, elem_content_start)) = self.open_element {
            if more && (self.leading || self.declares_within(elem_content_start, self.window.len()))
            {
                return None;
            }
            return Some(elem_tag_start);
        }
        return match tok.state {
            TokenizerState::Data => (!(more && self.leading)).then_some(self.window.len()),
            TokenizerState::CharacterReference { .. } if more => {
                (!self.leading).then_some(self.window.len())
            }
            TokenizerState::CharacterReference { name, length } => {
                Some(match is_whitespace_reference(&name[..length], false) {
                    true => self.window.len(),
                    false => tok.markup_start,
                })
            }
            TokenizerState::RawText { .. } | TokenizerState::Plaintext => Some(self.window.len()),
            TokenizerState::TagOpen
            | TokenizerState::EndTagOpen
            | TokenizerState::Tag { .. }
            | TokenizerState::MarkupDeclarationOpen { .. }
            | TokenizerState::Comment(_)
            | TokenizerState::BogusComment => {
                let start = tok.markup_start;
                let walked = self.leading || start < DOCUMENT_CHARSET_SCAN_LIMIT;
                if more && walked && (self.leading || tok.could_be_meta_start_tag()) {
                    return None;
                }
                Some(start)
            }
        };
    }
}

/// Returns where to inject the snippet within `window`, the first bytes of the document, given
/// `head_end`, the index just past the `<head>` start tag (or the implied head start). `complete`
/// tells whether `window` is the whole document; when it is not, it must hold at least
/// [`DOCUMENT_CHARSET_SCAN_LIMIT`] bytes.
///
/// Drives the exact same unified [`Tokenizer`] as [`super::HeadScanner`], placing the snippet after
/// the last `<meta>` declaring character encoding, `X-UA-Compatible`, or `Content-Security-Policy`
/// within the head walk, while never pushing an encoding declaration out of the prescan window.
pub(in super::super) fn find_injection_point(
    window: &[u8],
    head_end: usize,
    complete: bool,
) -> Placement {
    let window = &window[..window.len().min(WALK_LIMIT)];
    let more = !complete && window.len() < WALK_LIMIT;
    debug_assert!(complete || window.len() >= DOCUMENT_CHARSET_SCAN_LIMIT);

    let mut walk = HeadWalk::new(window, head_end);
    let mut tokenizer = Tokenizer::new(head_end, TokenizerMode::HeadWalk);
    let chunk = &window[head_end..];
    let mut index = 0;
    parser_loop!(
        index < chunk.len(),
        [
            index,
            tokenizer,
            walk.point,
            walk.declared,
            walk.leading,
            walk.open_element,
            walk.stop
        ],
        walk.walking(&tokenizer, head_end, index, chunk.len()),
        index,
        {
            let Some(token) = tokenizer.next_event(chunk, &mut index) else {
                break;
            };
            if walk.handle_event(token) == ScanControl::Break {
                break;
            }
        }
    );

    let Some(stop) = walk.resolve_stop(&tokenizer, more) else {
        return Placement::NeedMore;
    };
    if !walk.declared && walk.declares_within(stop, walk.charset_window.len()) {
        return Placement::Decline;
    }
    return Placement::At(walk.point);
}
