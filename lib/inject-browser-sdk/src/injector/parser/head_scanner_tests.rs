// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

use alloc::format;
use alloc::vec::Vec;
use pretty_assertions::assert_eq;

use super::super::fsm::Strategy;
use super::head_scanner::{HeadPoint, HeadScanner};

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
    for content in ["-script>", "x-script>", "<script></script>xscript>"] {
        let input = format!("<script><!--{content}abcdefghijkl</script><head>");
        assert_eq!(find(&input), Some((input.len() - 6, input.len())));
    }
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

#[test]
fn stop_on_name_consumes_the_chunk_but_not_later_events() {
    let mut scanner = HeadScanner::new();
    assert_eq!(scanner.scan(b"<body"), None);
    assert_eq!(
        scanner.scan(b"><html><head>"),
        Some(HeadPoint {
            start: 0,
            end: 1,
            breaks: true,
        })
    );
    assert_eq!(scanner.html_evidence(), None);
    assert_eq!(scanner.offset(), b"<body><html><head>".len());
    assert_eq!(scanner.scan(b"<head>"), None);
    assert_eq!(scanner.offset(), b"<body><html><head><head>".len());
}

#[test]
fn text_stop_is_at_the_byte_not_past_it() {
    let mut scanner = HeadScanner::new();
    assert_eq!(scanner.scan(b"<html>"), None);
    assert_eq!(
        scanner.scan(b"  x<head>"),
        Some(HeadPoint {
            start: 8,
            end: 2,
            breaks: true,
        })
    );
    assert_eq!(scanner.offset(), b"<html>  x<head>".len());
    assert_eq!(scanner.found_significant(), b"<html>".len());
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
