// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Streaming head locator for both [`super::super::InjectionStrategy::HeadCloseTag`] and
//! [`super::super::InjectionStrategy::HeadOpenTag`].

use super::super::fsm::{
    can_inject_at_eof, decide_end_tag, decide_non_whitespace_text, decide_start_tag_end,
    decide_start_tag_name, InjectionAction, Phase, Strategy, TagClass, TagPosition,
};
use super::tokenizer::{ScanControl, TokenEvent, Tokenizer, TokenizerState};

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

/// Streaming head scanner built on [`Tokenizer`] and the FSM gates in [`super::super::fsm`].
///
/// Used by both [`super::super::InjectionStrategy::HeadCloseTag`] and
/// [`super::super::InjectionStrategy::HeadOpenTag`].
pub(in super::super) struct HeadScanner {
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
    pub(in super::super) fn new() -> Self {
        return Self::with_strategy(Strategy::HeadOpenTag);
    }

    pub(in super::super) fn with_strategy(strategy: Strategy) -> Self {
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
    pub(in super::super) fn html_evidence(&self) -> Option<usize> {
        return self.html_evidence;
    }

    pub(in super::super) fn offset(&self) -> usize {
        return self.tokenizer.offset;
    }

    pub(in super::super) fn prologue_end(&self) -> usize {
        return self.prologue_end;
    }

    pub(in super::super) fn significant_html_evidence(&self) -> Option<usize> {
        return self.significant_html_evidence;
    }

    pub(in super::super) fn significant_evidence(&self) -> Option<usize> {
        return match (self.significant_html_evidence, self.significant_head_start) {
            (Some(html), Some(head)) => Some(html.min(head)),
            (html, head) => html.or(head),
        };
    }

    fn total_free(&self) -> usize {
        return self.tokenizer.free_whitespace + self.free_markup;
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

    pub(in super::super) fn pending_point_start(&self) -> Option<usize> {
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
                self.phase,
                self.tokenizer.context(),
                self.tokenizer.template_depth,
                self.amp,
                self.strong_evidence,
            );
    }

    pub(in super::super) fn in_body(&self) -> bool {
        return self.entered_body;
    }

    pub(in super::super) fn found_significant(&self) -> usize {
        return self.found_significant;
    }

    pub(in super::super) fn is_searching(&self) -> bool {
        return matches!(self.phase, Phase::SearchingHead | Phase::BodyRecovery)
            && self.tokenizer.state != TokenizerState::Plaintext;
    }

    /// Scans the next chunk of the document, returning where the snippet goes if decided within it.
    pub(in super::super) fn scan(&mut self, chunk: &[u8]) -> Option<HeadPoint> {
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

#[cfg(test)]
mod tests {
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
