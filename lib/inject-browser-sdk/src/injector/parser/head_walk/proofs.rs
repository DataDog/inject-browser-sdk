use super::super::super::runs::proofs::any_input;
use super::{
    find_injection_point, HeadWalk, MetaKind, Placement, ScanControl, TagClass, Token, TokenEvent,
    Tokenizer, TokenizerMode, DOCUMENT_CHARSET_SCAN_LIMIT, WALK_LIMIT,
};

impl HeadWalk<'_> {
    pub(super) fn walking(
        &self,
        tokenizer: &Tokenizer,
        head_end: usize,
        index: usize,
        len: usize,
    ) -> bool {
        if !tokenizer.in_chunk(TokenizerMode::HeadWalk, head_end, index, len) {
            return false;
        }
        let floor = tokenizer.event_floor(head_end + index);
        return self.stop.is_none()
            && head_end <= self.point
            && self.point <= floor
            && self.open_element.is_none_or(|(tag, content)| {
                self.point <= tag && tag <= content && content <= floor
            });
    }
}

#[kani::proof]
#[kani::unwind(14)]
#[kani::stub(Tokenizer::next_event, super::super::tokenizer::proofs::next_contract)]
#[kani::stub(super::meta_kind, any_kind)]
#[kani::stub(super::contains_encoding_declaration, any_declaration)]
#[kani::stub(super::super::proofs::inductive, super::super::proofs::check_induction)]
fn unbounded_walk() {
    let window = any_input();
    let head_end: usize = kani::any();
    let complete: bool = kani::any();
    let limit = window.len().min(WALK_LIMIT);
    kani::assume(head_end <= limit && (complete || limit >= DOCUMENT_CHARSET_SCAN_LIMIT));
    match find_injection_point(window, head_end, complete) {
        Placement::At(point) => assert!(head_end <= point && point <= limit),
        Placement::NeedMore => assert!(!complete && limit < WALK_LIMIT),
        Placement::Decline => {}
    }
}

#[expect(dead_code)]
fn any_kind(_: &[u8]) -> MetaKind {
    return kani::any();
}

#[expect(dead_code)]
fn any_declaration(_: &[u8]) -> bool {
    return kani::any();
}

#[kani::proof]
#[kani::stub(super::meta_kind, any_kind)]
#[kani::stub(super::contains_encoding_declaration, any_declaration)]
fn event_walk_preserves_placement() {
    let len: usize = kani::any();
    kani::assume(len <= WALK_LIMIT);
    let window = &[0; WALK_LIMIT][..len];
    let token: Token = kani::any();
    let (start, end) = token.event.span();
    let floor = kani::any();
    let next_floor = kani::any();
    kani::assume(token.event.fits(TokenizerMode::HeadWalk, floor, next_floor));
    let point: usize = kani::any();
    kani::assume(point <= floor && next_floor <= len);
    let open_element = kani::any();
    if let Some((tag, content)) = open_element {
        kani::assume(point <= tag && tag <= content && content <= floor);
    }
    let mut walk = HeadWalk::new(window, point);
    assert_eq!(walk.point, point);
    assert!(walk.leading && walk.open_element.is_none() && walk.stop.is_none());
    let declared = walk.declared;
    let leading = kani::any();
    walk.leading = leading;
    walk.open_element = open_element;
    let control = walk.handle_event(token);
    assert!(point <= walk.point && walk.point <= end);
    if walk.point != point {
        assert_eq!(walk.point, end);
        if open_element.is_some() {
            assert!(walk.declared && walk.open_element.is_none());
            assert_eq!(token.depth, 0);
        } else {
            assert!(matches!(
                token.event,
                TokenEvent::StartTagEnd {
                    tag: TagClass::Meta,
                    ..
                }
            ));
        }
    }
    assert!(!declared || walk.declared);
    assert!(leading || !walk.leading);
    if let Some(stop) = walk.stop {
        assert_eq!(control, ScanControl::Break);
        assert!(walk.point <= stop && stop <= start);
    } else {
        assert_eq!(control, ScanControl::Continue);
    }
    if let Some((tag, content)) = walk.open_element {
        assert!(walk.point <= tag && tag <= content && content <= end);
    }
}
