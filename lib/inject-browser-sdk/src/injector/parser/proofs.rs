use super::super::fsm::Strategy;
use super::tokenizer::{TokenEvent, TokenizerMode};
use super::{contains_encoding_declaration, find_injection_point, HeadScanner, Placement};

pub(super) fn inductive() -> bool {
    return false;
}

#[expect(dead_code)]
pub(super) fn check_induction() -> bool {
    return true;
}

impl TokenEvent {
    pub(super) fn fits(self, mode: TokenizerMode, floor: usize, next_floor: usize) -> bool {
        let (start, end) = self.span();
        let split_bom =
            mode == TokenizerMode::HeadScan && floor < 3 && matches!(self, Self::Text { at: 0 });
        return floor <= next_floor
            && (floor <= start || split_bom)
            && start <= end
            && end <= next_floor;
    }

    pub(super) fn span(self) -> (usize, usize) {
        return match self {
            Self::FreeMarkupEnd { start, end, .. }
            | Self::StartTagEnd { start, end, .. }
            | Self::EndTag { start, end, .. } => (start, end),
            Self::Text { at } | Self::RawTextEnd { end: at } => (at, at),
            Self::Cdata { start } | Self::StartTagName { start, .. } => (start, start),
        };
    }
}

#[kani::proof]
#[kani::unwind(5)]
fn head_broken_split_bom_stops_at_text() {
    let mark = b"\xEF\xBB\xBF";
    let split = if kani::any() { 1 } else { 2 };
    let byte = kani::any();
    kani::assume(byte != mark[split]);
    let mut scanner = HeadScanner::with_strategy(kani::any());
    assert!(scanner.scan(&mark[..split]).is_none());
    assert!(scanner.is_searching());
    assert!(scanner.scan(&[byte]).is_none());
    assert!(!scanner.is_searching());
    assert_eq!(scanner.offset(), split + 1);
}

#[kani::proof]
#[kani::unwind(16)]
fn head_open_skips_quoted_bytes() {
    let mut bytes = *b"<head a='>'>";
    bytes[9] = kani::any();
    kani::assume(bytes[9] != b'\'');
    let mut scanner = HeadScanner::with_strategy(Strategy::HeadOpenTag);
    let split = if kani::any() { 9 } else { 0 };
    assert!(scanner.scan(&bytes[..split]).is_none());
    let point = scanner.scan(&bytes[split..]).unwrap();
    assert!(!point.breaks);
    assert_eq!(point.start, 0);
    assert_eq!(split + point.end, bytes.len());
    assert!(!scanner.is_searching());
}

fn check_head_split(strategy: Strategy, bytes: &[u8; 7], end: usize) {
    let mut split = 0;
    for step in [1, 2, 4] {
        if kani::any() {
            split += step;
        }
    }
    let mut scanner = HeadScanner::with_strategy(strategy);
    let first = scanner.scan(&bytes[..split]);
    assert_eq!(first.is_some(), split >= end);
    let second = scanner.scan(&bytes[split..]);
    assert_eq!(second.is_some(), split < end);
    let point = first.or(second).unwrap();
    assert_eq!(point.start, 0);
    assert_eq!(point.end, if first.is_some() { end } else { end - split });
    assert_eq!(scanner.offset(), bytes.len());
    assert!(!point.breaks);
    assert!(!scanner.is_searching());
}

#[kani::proof]
#[kani::unwind(10)]
fn head_close_at_every_split() {
    check_head_split(Strategy::HeadCloseTag, b"</head>", 7);
}

#[kani::proof]
#[kani::unwind(10)]
fn head_open_at_every_split() {
    check_head_split(Strategy::HeadOpenTag, b"<head>x", 6);
}

#[kani::proof]
#[kani::unwind(10)]
fn head_walk_preserves_point_before_any_single_byte() {
    let mut window = *b"<head>?";
    window[6] = kani::any();
    assert_eq!(find_injection_point(&window, 6, true), Placement::At(6));
}

#[kani::proof]
#[kani::unwind(16)]
fn head_open_ignores_tag_inside_comment() {
    let mut bytes = *b"<!--<head?";
    bytes[9] = kani::any();
    let mut scanner = HeadScanner::with_strategy(Strategy::HeadOpenTag);
    assert!(scanner.scan(&bytes).is_none());
    assert!(scanner.is_searching());
}

fn unfinished_meta() -> &'static [u8] {
    return if kani::any() {
        b"<meta charset=utf-8"
    } else {
        b"<meta Charset=utf-8"
    };
}

#[kani::proof]
#[kani::unwind(24)]
fn prescan_detects_unfinished_charset() {
    assert!(contains_encoding_declaration(unfinished_meta()));
}

#[kani::proof]
#[kani::unwind(24)]
fn head_walk_declines_before_unfinished_charset() {
    assert_eq!(
        find_injection_point(unfinished_meta(), 0, true),
        Placement::Decline
    );
}
