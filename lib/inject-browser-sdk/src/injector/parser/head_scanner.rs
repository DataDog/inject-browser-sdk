// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Streaming head locator for both [`super::super::InjectionStrategy::HeadCloseTag`] and
//! [`super::super::InjectionStrategy::HeadOpenTag`].

use super::super::fsm::{
    can_inject_at_eof, decide_end_tag, decide_non_whitespace_text, decide_start_tag_end,
    decide_start_tag_name, Context, InjectionAction, Phase, Strategy, TagClass, TagPosition,
};
use super::tokenizer::{ScanControl, Token, TokenEvent, Tokenizer, TokenizerMode, TokenizerState};

#[cfg(kani)]
mod proofs;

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
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub(in super::super) struct HeadPoint {
    /// Offset of its `<` from the start of the document, across every chunk scanned: where the
    /// snippet goes when it goes before it. For a break on text, the offset of that text.
    pub(in super::super) start: usize,

    /// Index just past its `>`, within the chunk the match was completed in. Only meaningful for a
    /// `<head>` start tag, which the snippet goes after.
    pub(in super::super) end: usize,

    /// Whether the browser closes the head at `start`, rather than the tag being the one looked for:
    /// the snippet goes right before `start` then.
    pub(in super::super) breaks: bool,
}

/// End tags that close the head in `before head` / `in head` insertion modes.
const CLOSES_HEAD: &[&[u8]] = &[b"head", b"body", b"html", b"br"];

#[inline]
fn record_first(slot: &mut Option<usize>, offset: usize) {
    if slot.is_none() {
        *slot = Some(offset);
    }
}

/// Non-tokenizer head-tracking state updated on each [`TokenEvent`] during [`HeadScanner::scan`].
#[cfg_attr(kani, derive(kani::Arbitrary))]
struct ScannerState {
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

impl ScannerState {
    fn new(strategy: Strategy) -> Self {
        return Self {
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

    #[inline]
    fn handle_event(&mut self, token: Token, free_whitespace: usize) -> ScanControl {
        let free = free_whitespace + self.free_markup;
        let depth = token.depth;
        return match token.event {
            TokenEvent::FreeMarkupEnd {
                start,
                end,
                is_doctype,
                is_html_doctype,
            } => self.on_free_markup_end(start, end, is_doctype, is_html_doctype, depth, free),
            TokenEvent::Text { at } => self.on_text(at, depth),
            TokenEvent::StartTagName { start, tag } => {
                self.on_start_tag_name(start, tag, depth, free)
            }
            TokenEvent::StartTagEnd {
                start,
                end,
                tag,
                self_closing,
                html_is_amp,
                ..
            } => self.on_start_tag_end(start, end, tag, self_closing, html_is_amp, depth),
            TokenEvent::EndTag { start, tag, .. } => self.on_end_tag(start, tag, depth, free),
            TokenEvent::RawTextEnd { .. } | TokenEvent::Cdata { .. } => ScanControl::Continue,
        };
    }

    #[inline]
    fn on_free_markup_end(
        &mut self,
        start: usize,
        end: usize,
        is_doctype: bool,
        is_html_doctype: bool,
        depth: u32,
        free: usize,
    ) -> ScanControl {
        if is_doctype && depth == 0 && self.prologue_open {
            self.prologue_end = end;
        }
        if is_html_doctype {
            record_first(&mut self.significant_html_evidence, start - free);
            if depth == 0 {
                self.strong_evidence = true;
                if self.prologue_open {
                    self.prologue_end = end;
                }
            }
        }
        self.free_markup += end - start;
        return ScanControl::Continue;
    }

    #[inline]
    fn on_text(&mut self, at: usize, depth: u32) -> ScanControl {
        let action = decide_non_whitespace_text(
            self.phase,
            Context::Data,
            depth,
            self.amp,
            self.strong_evidence,
        );
        if matches!(
            action,
            InjectionAction::InjectBefore | InjectionAction::Stop
        ) {
            self.prologue_open = false;
        }
        return self.apply_action(action, at, true);
    }

    #[inline]
    fn on_start_tag_name(
        &mut self,
        start: usize,
        tag: TagClass,
        depth: u32,
        free: usize,
    ) -> ScanControl {
        if matches!(tag, TagClass::Html | TagClass::Meta) {
            record_first(&mut self.html_evidence, start);
            record_first(&mut self.significant_html_evidence, start - free);
        }
        if self.strategy == Strategy::HeadCloseTag && tag == TagClass::Head {
            record_first(&mut self.head_start, start);
            record_first(&mut self.significant_head_start, start - free);
        }
        if depth == 0 && self.phase == Phase::SearchingHead {
            if matches!(tag, TagClass::Html | TagClass::Head | TagClass::Body) {
                self.strong_evidence = true;
            }
            if tag == TagClass::Body {
                record_first(&mut self.significant_html_evidence, start - free);
            }
            if tag != TagClass::Html {
                self.prologue_open = false;
            }
        }
        let action = decide_start_tag_name(
            self.phase,
            Context::Tag,
            depth,
            self.amp,
            self.strong_evidence,
            tag,
        );
        return self.apply_action(action, start, true);
    }

    #[inline]
    fn on_start_tag_end(
        &mut self,
        start: usize,
        end: usize,
        tag: TagClass,
        self_closing: bool,
        html_is_amp: bool,
        depth: u32,
    ) -> ScanControl {
        let action = decide_start_tag_end(
            self.strategy,
            self.phase,
            Context::Tag,
            depth,
            self.amp,
            html_is_amp,
            self_closing,
            tag,
        );
        match action {
            InjectionAction::Stop if tag == TagClass::Html && html_is_amp && depth == 0 => {
                self.amp = true;
            }
            InjectionAction::Continue
                if tag == TagClass::Html
                    && depth == 0
                    && self.phase == Phase::SearchingHead
                    && self.prologue_open =>
            {
                self.prologue_end = end;
            }
            _ => {}
        }
        return self.apply_action(action, start, false);
    }

    #[inline]
    fn on_end_tag(&mut self, start: usize, tag: TagClass, depth: u32, free: usize) -> ScanControl {
        let action = decide_end_tag(
            self.strategy,
            self.phase,
            Context::Tag,
            depth,
            self.amp,
            self.strong_evidence,
            tag,
        );
        let closes_head_tag = self.strategy == Strategy::HeadCloseTag && tag == TagClass::Head;
        if action == InjectionAction::InjectBefore {
            if closes_head_tag {
                record_first(&mut self.significant_head_start, start - free);
            } else {
                self.prologue_open = false;
            }
        }
        return self.apply_action(action, start, !closes_head_tag);
    }

    #[inline]
    fn apply_action(&mut self, action: InjectionAction, start: usize, breaks: bool) -> ScanControl {
        return match action {
            InjectionAction::InjectBefore | InjectionAction::InjectAfter => {
                self.found_start = start;
                self.found_breaks = breaks;
                self.phase = Phase::Found;
                ScanControl::Break
            }
            InjectionAction::EnterBodyRecovery => {
                self.prologue_open = false;
                self.phase = Phase::BodyRecovery;
                self.entered_body = true;
                ScanControl::ContinueIgnoreText
            }
            InjectionAction::Stop => {
                self.phase = Phase::Stopped;
                ScanControl::Break
            }
            InjectionAction::Continue => ScanControl::Continue,
        };
    }
}

/// Streaming head scanner built on [`Tokenizer`] and the FSM gates in [`super::super::fsm`].
///
/// Used by both [`super::super::InjectionStrategy::HeadCloseTag`] and
/// [`super::super::InjectionStrategy::HeadOpenTag`].
pub(in super::super) struct HeadScanner {
    tokenizer: Tokenizer,
    state: ScannerState,
}

impl HeadScanner {
    #[cfg(test)]
    pub(in super::super) fn new() -> Self {
        return Self::with_strategy(Strategy::HeadOpenTag);
    }

    pub(in super::super) fn with_strategy(strategy: Strategy) -> Self {
        return Self {
            tokenizer: Tokenizer::new(0, TokenizerMode::HeadScan),
            state: ScannerState::new(strategy),
        };
    }

    #[cfg(test)]
    pub(in super::super) fn html_evidence(&self) -> Option<usize> {
        return self.state.html_evidence;
    }

    pub(in super::super) fn offset(&self) -> usize {
        return self.tokenizer.offset;
    }

    pub(in super::super) fn prologue_end(&self) -> usize {
        return self.state.prologue_end;
    }

    pub(in super::super) fn significant_html_evidence(&self) -> Option<usize> {
        return self.state.significant_html_evidence;
    }

    pub(in super::super) fn significant_evidence(&self) -> Option<usize> {
        return match (
            self.state.significant_html_evidence,
            self.state.significant_head_start,
        ) {
            (Some(html), Some(head)) => Some(html.min(head)),
            (html, head) => html.or(head),
        };
    }

    fn total_free(&self) -> usize {
        return self.tokenizer.free_whitespace + self.state.free_markup;
    }

    pub(in super::super) fn significant_scanned(&self) -> usize {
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

    pub(in super::super) fn significant_pending_tag_start(&self) -> Option<usize> {
        let free = self.total_free();
        return self.pending_tag_start().map(|start| return start - free);
    }

    fn name_may_close_head(&self, complete: bool) -> bool {
        if self.state.phase == Phase::BodyRecovery {
            return false;
        }
        let Some(read) = self.tokenizer.exact_name() else {
            return false;
        };
        return CLOSES_HEAD.iter().any(|name| {
            return match complete {
                true => *name == read,
                false => name.starts_with(read),
            };
        });
    }

    pub(in super::super) fn pending_point_start(&self) -> Option<usize> {
        if self.tokenizer.template_depth > 0 || !self.is_searching() {
            return None;
        }
        let body_mode = self.state.phase == Phase::BodyRecovery;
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
            } if self.name_may_close_head(false) => Some(self.tokenizer.markup_start),
            TokenizerState::Tag { closing: true, .. } if self.name_may_close_head(true) => {
                Some(self.tokenizer.markup_start)
            }
            _ => None,
        };
    }

    pub(in super::super) fn pending_tag_start(&self) -> Option<usize> {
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

    pub(in super::super) fn may_inject_at_end(&self) -> bool {
        return self.tokenizer.state == TokenizerState::Data
            && can_inject_at_eof(
                self.state.phase,
                self.tokenizer.context(),
                self.tokenizer.template_depth,
                self.state.amp,
                self.state.strong_evidence,
            );
    }

    pub(in super::super) fn in_body(&self) -> bool {
        return self.state.entered_body;
    }

    pub(in super::super) fn found_significant(&self) -> usize {
        return self.state.found_significant;
    }

    pub(in super::super) fn is_searching(&self) -> bool {
        return matches!(self.state.phase, Phase::SearchingHead | Phase::BodyRecovery)
            && self.tokenizer.state != TokenizerState::Plaintext;
    }

    /// Scans the next chunk of the document, returning where the snippet goes if decided within it.
    pub(in super::super) fn scan(&mut self, chunk: &[u8]) -> Option<HeadPoint> {
        if !self.is_searching() {
            self.tokenizer.offset += chunk.len();
            return None;
        }
        let mut index = 0;
        let mut point = None;
        #[cfg(kani)]
        let offset = self.tokenizer.offset;
        parser_loop!(
            index < chunk.len(),
            [index, self.tokenizer, self.state, point],
            point.is_none() && self.scanning(offset, index, chunk.len()),
            2 * index + usize::from(self.tokenizer.name_checked),
            {
                let Some(token) = self.tokenizer.next_event(chunk, &mut index) else {
                    break;
                };
                let whitespace = self.tokenizer.free_whitespace;
                match self.state.handle_event(token, whitespace) {
                    ScanControl::Continue => {}
                    ScanControl::ContinueIgnoreText => self.tokenizer.ignore_text(),
                    ScanControl::Break => {
                        if self.state.phase == Phase::Found {
                            let start = self.state.found_start;
                            self.state.found_significant = start.saturating_sub(self.total_free());
                            point = Some(HeadPoint {
                                start,
                                end: token.chunk_end,
                                breaks: self.state.found_breaks,
                            });
                        }
                        break;
                    }
                }
            }
        );
        self.tokenizer.offset += chunk.len();
        return point;
    }
}
