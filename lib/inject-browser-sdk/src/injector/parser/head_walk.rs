// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Post-`<head>` meta walk deciding where within the buffered head window the snippet goes.

use super::super::encoding::{contains_encoding_declaration, meta_kind, MetaKind};
use super::super::fsm::{
    decide_head_walk_end_tag, decide_head_walk_start_tag, HeadWalkAction, TagClass,
};
use super::super::{DOCUMENT_CHARSET_SCAN_LIMIT, WALK_LIMIT};
use super::tokenizer::{
    is_whitespace_reference, ScanControl, TokenEvent, Tokenizer, TokenizerState,
};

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

/// Returns where to inject the snippet within `window`, the first bytes of the document, given
/// `head_end`, the index just past the `<head>` start tag (or the implied head start). `complete`
/// tells whether `window` is the whole document; when it is not, it must hold at least
/// [`DOCUMENT_CHARSET_SCAN_LIMIT`] bytes.
///
/// Drives the exact same unified [`Tokenizer`] as [`HeadScanner`], placing the snippet after the
/// last `<meta>` declaring character encoding, `X-UA-Compatible`, or `Content-Security-Policy`
/// within the head walk, while never pushing an encoding declaration out of the prescan window.
pub(in super::super) fn find_injection_point(
    window: &[u8],
    head_end: usize,
    complete: bool,
) -> Placement {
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
