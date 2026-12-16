use super::super::super::runs::proofs::any_input;
use super::{
    Run, TagClass, TagPosition, Token, TokenEvent, Tokenizer, TokenizerMode, TokenizerState,
    MAX_ATTRIBUTE, MAX_DECLARATION, MAX_RECENT, MAX_REFERENCE, MAX_TAG_NAME,
};

impl Tokenizer {
    pub(in super::super) fn in_chunk(
        &self,
        mode: TokenizerMode,
        offset: usize,
        index: usize,
        len: usize,
    ) -> bool {
        return self.mode == mode
            && self.offset == offset
            && index <= len
            && len <= usize::MAX - offset
            && self.valid_at(offset + index);
    }

    pub(in super::super) fn event_floor(&self, position: usize) -> usize {
        return match self.state {
            TokenizerState::Data | TokenizerState::RawText { .. } | TokenizerState::Plaintext => {
                position
            }
            TokenizerState::Tag { closing: true, .. } if self.closing_raw_text => position,
            _ => self.markup_start,
        };
    }

    pub(in super::super) fn valid_at(&self, position: usize) -> bool {
        return self.offset <= position
            && self.markup_start <= position
            && self.free_whitespace <= self.event_floor(position)
            && self.mark_length <= 3
            && self.mark_length <= position
            && self.name.len <= MAX_TAG_NAME
            && self.attribute.len <= MAX_ATTRIBUTE
            && self.declaration.len <= MAX_DECLARATION
            && self.recent_length <= MAX_RECENT
            && !matches!(self.state, TokenizerState::CharacterReference { length, .. } if length > MAX_REFERENCE);
    }

    pub(super) fn cursor(&self, index: usize) -> Cursor {
        return Cursor {
            index,
            offset: self.offset,
            mode: self.mode,
            floor: self.event_floor(self.offset + index) - self.free_whitespace,
            whitespace: self.free_whitespace,
            depth: self.template_depth,
            checked: self.name_checked,
        };
    }
}

pub(super) struct Cursor {
    index: usize,
    offset: usize,
    mode: TokenizerMode,
    floor: usize,
    whitespace: usize,
    depth: u32,
    checked: bool,
}

impl Cursor {
    fn tracks(&self, next: &Tokenizer, index: usize, len: usize) -> bool {
        return self.index <= index
            && index <= len
            && next.offset == self.offset
            && next.mode == self.mode
            && next.valid_at(self.offset + index)
            && self.whitespace <= next.free_whitespace
            && self.floor <= next.event_floor(self.offset + index) - next.free_whitespace;
    }

    pub(super) fn silent(&self, next: &Tokenizer, index: usize, len: usize) -> bool {
        return self.tracks(next, index, len)
            && next.template_depth == self.depth
            && (index > self.index || next.name_checked == self.checked);
    }

    fn returns(&self, next: &Tokenizer, index: usize, len: usize, token: Option<Token>) -> bool {
        let Some(token) = token else {
            return index == len && self.silent(next, index, len);
        };
        return self.tracks(next, index, len)
            && (index > self.index
                || (!self.checked
                    && next.name_checked
                    && self.mode == TokenizerMode::HeadScan
                    && matches!(token.event, TokenEvent::StartTagName { .. })))
            && token.chunk_end <= len
            && self.index <= token.chunk_end
            && token.depth == self.depth.min(next.template_depth)
            && token.event.fits(
                self.mode,
                self.floor + next.free_whitespace,
                next.event_floor(self.offset + index),
            );
    }
}

#[expect(dead_code)]
fn prefix_bound(_: Run, bytes: &[u8]) -> usize {
    let count = kani::any();
    kani::assume(count <= bytes.len());
    return count;
}

#[expect(dead_code)]
fn step_contract(tokenizer: &mut Tokenizer, _: u8, index: &mut usize) -> Option<Token> {
    assert!(
        *index < usize::MAX - tokenizer.offset && tokenizer.valid_at(tokenizer.offset + *index)
    );
    return transition(tokenizer, *index + 1, index);
}

#[expect(dead_code)]
pub(in super::super) fn next_contract(
    tokenizer: &mut Tokenizer,
    chunk: &[u8],
    index: &mut usize,
) -> Option<Token> {
    assert!(tokenizer.in_chunk(tokenizer.mode, tokenizer.offset, *index, chunk.len()));
    return transition(tokenizer, chunk.len(), index);
}

fn transition(tokenizer: &mut Tokenizer, len: usize, index: &mut usize) -> Option<Token> {
    let entry = tokenizer.cursor(*index);
    *tokenizer = kani::any();
    *index = kani::any();
    let token = kani::any();
    kani::assume(entry.returns(tokenizer, *index, len, token));
    return token;
}

#[kani::proof]
#[kani::unwind(11)]
#[kani::stub(Run::prefix, prefix_bound)]
#[kani::stub(super::super::proofs::inductive, super::super::proofs::check_induction)]
fn unbounded_fast_paths() {
    let chunk = any_input();
    let mut tokenizer: Tokenizer = kani::any();
    let mut index = kani::any();
    kani::assume(tokenizer.in_chunk(tokenizer.mode, tokenizer.offset, index, chunk.len()));
    let entry = tokenizer.cursor(index);
    tokenizer.skip_silent(chunk, &mut index);
    assert!(entry.silent(&tokenizer, index, chunk.len()));
    kani::cover!(index > entry.index + 47);
}

#[expect(dead_code)]
fn skip_contract(tokenizer: &mut Tokenizer, chunk: &[u8], index: &mut usize) {
    assert!(tokenizer.in_chunk(tokenizer.mode, tokenizer.offset, *index, chunk.len()));
    let entry = tokenizer.cursor(*index);
    *tokenizer = kani::any();
    *index = kani::any();
    kani::assume(entry.silent(tokenizer, *index, chunk.len()));
}

#[kani::proof]
#[kani::unwind(3)]
#[kani::stub(Tokenizer::skip_silent, skip_contract)]
#[kani::stub(Tokenizer::step_token, step_contract)]
#[kani::stub(super::super::proofs::inductive, super::super::proofs::check_induction)]
fn unbounded_next_event() {
    let chunk = any_input();
    let mut tokenizer: Tokenizer = kani::any();
    let mut index = kani::any();
    kani::assume(tokenizer.in_chunk(tokenizer.mode, tokenizer.offset, index, chunk.len()));
    let entry = tokenizer.cursor(index);
    let token = tokenizer.next_event(chunk, &mut index);
    assert!(entry.returns(&tokenizer, index, chunk.len(), token));
    kani::cover!(index > entry.index && token.is_some());
    kani::cover!(index == entry.index && token.is_some());
    kani::cover!(token.is_none() && chunk.len() > 47);
}

#[kani::proof]
#[kani::unwind(11)]
#[kani::stub(Tokenizer::next_event, next_contract)]
#[kani::stub(super::holds_meta_tag, any_predicate)]
#[kani::stub(super::has_encoding_attributes, any_predicate)]
#[kani::stub(super::super::proofs::inductive, super::super::proofs::check_induction)]
fn unbounded_prescan() {
    let content = any_input();
    let declared = super::contains_encoding_declaration(content);
    kani::cover!(declared && content.len() > 47);
}

#[expect(dead_code)]
fn any_predicate(_: &[u8]) -> bool {
    return kani::any();
}

#[kani::proof]
fn token_initial_state() {
    let position = kani::any();
    let tokenizer = Tokenizer::new(position, kani::any());
    assert!(tokenizer.valid_at(position));
    assert_eq!(tokenizer.event_floor(position), position);
    assert_eq!(tokenizer.free_whitespace, 0);
    assert_eq!(tokenizer.template_depth, 0);
}

#[kani::proof]
#[kani::unwind(18)]
fn token_step_preserves_invariants() {
    let mut tokenizer: Tokenizer = kani::any();
    let position: usize = kani::any();
    kani::assume(position < usize::MAX && tokenizer.valid_at(position));
    let floor = tokenizer.event_floor(position);
    let depth = tokenizer.template_depth;
    let whitespace = tokenizer.free_whitespace;
    let mode = tokenizer.mode;
    let byte = kani::any();
    let checked = tokenizer.name_checked;
    let data = tokenizer.state == TokenizerState::Data;
    let offset = tokenizer.offset;
    let mut index = position - offset;
    let entry = tokenizer.cursor(index);
    let token = tokenizer.step_token(byte, &mut index);
    assert!(entry.returns(&tokenizer, index, entry.index + 1, token));
    let next = offset + index;
    assert_eq!(tokenizer.offset, offset);
    assert!(tokenizer.valid_at(next));
    assert_eq!(tokenizer.mode, mode);
    assert!(whitespace <= tokenizer.free_whitespace);
    assert!(floor - whitespace <= tokenizer.event_floor(next) - tokenizer.free_whitespace);
    if next == position {
        assert_eq!(byte, b'>');
        assert!(!checked && tokenizer.name_checked);
        assert!(matches!(
            token.unwrap().event,
            TokenEvent::StartTagName { .. }
        ));
    } else {
        assert_eq!(next, position + 1);
    }
    if let Some(token) = token {
        assert_eq!(tokenizer.free_whitespace, whitespace);
        let text = data && matches!(token.event, TokenEvent::Text { .. });
        assert_eq!(offset + token.chunk_end, position + usize::from(!text));
        assert_eq!(token.depth, depth.min(tokenizer.template_depth));
        let event = token.event;
        assert!(event.fits(mode, floor, tokenizer.event_floor(next)));
        let (_, end) = event.span();
        match event {
            TokenEvent::StartTagName { .. } => {
                assert_eq!(mode, TokenizerMode::HeadScan);
                assert!(tokenizer.name_checked);
                assert!(matches!(
                    tokenizer.state,
                    TokenizerState::Tag { closing: false, .. }
                ));
            }
            TokenEvent::Cdata { .. } => assert_eq!(mode, TokenizerMode::HeadWalk),
            TokenEvent::Text { .. } => assert!(end <= position),
            _ => {
                assert_eq!(byte, b'>');
                assert_eq!(end, position + 1);
            }
        }
    }
    let expected_depth = match token.map(|token| return token.event) {
        Some(TokenEvent::StartTagEnd {
            tag: TagClass::Template,
            ..
        }) if mode != TokenizerMode::Prescan => depth.saturating_add(1),
        Some(TokenEvent::EndTag {
            tag: TagClass::Template,
            ..
        }) => depth.saturating_sub(1),
        _ => depth,
    };
    assert_eq!(tokenizer.template_depth, expected_depth);
}

#[kani::proof]
#[kani::unwind(18)]
fn token_skip_preserves_invariants() {
    let mut tokenizer: Tokenizer = kani::any();
    let position: usize = kani::any();
    let count: usize = kani::any();
    kani::assume(tokenizer.valid_at(position) && count <= usize::MAX - position);
    let Some(run) = tokenizer.run(position) else {
        return;
    };
    let before = tokenizer.clone();
    let mut index = position - tokenizer.offset;
    tokenizer.advance(run, count, &mut index);
    let next = position + count;
    assert_eq!(tokenizer.offset, before.offset);
    assert_eq!(tokenizer.offset + index, next);
    assert!(tokenizer.valid_at(next));
    assert_eq!(tokenizer.mode, before.mode);
    assert_eq!(tokenizer.template_depth, before.template_depth);
    assert!(before.free_whitespace <= tokenizer.free_whitespace);
    assert!(
        before.event_floor(position) - before.free_whitespace
            <= tokenizer.event_floor(next) - tokenizer.free_whitespace
    );
    if count == 0 {
        assert_eq!(tokenizer, before);
    }
}

#[kani::proof]
#[kani::unwind(18)]
#[kani::stub(super::super::proofs::inductive, super::super::proofs::check_induction)]
fn unbounded_skip_matches_steps() {
    let initial: Tokenizer = kani::any();
    let position: usize = kani::any();
    let bytes = any_input();
    kani::assume(initial.valid_at(position) && bytes.len() <= usize::MAX - position);
    let Some(run) = initial.run(position) else {
        return;
    };
    let count: usize = kani::any();
    kani::assume(count <= bytes.len());
    let start = position - initial.offset;
    let matches_bulk = |consumed: usize, scalar: &Tokenizer, index: usize| {
        if consumed > count {
            return false;
        }
        let mut bulk = initial.clone();
        let mut bulk_index = start;
        bulk.advance(run, consumed, &mut bulk_index);
        return index == bulk_index && *scalar == bulk;
    };
    let mut consumed = 0;
    let mut scalar = initial.clone();
    let mut index = start;
    parser_loop!(
        consumed < count,
        [consumed, scalar, index],
        matches_bulk(consumed, &scalar, index),
        consumed,
        {
            kani::assume(run.first_match(bytes, count, consumed));
            assert!(scalar.step_token(bytes[consumed], &mut index).is_none());
            consumed += 1;
            kani::cover!(consumed > 47);
        }
    );
    assert!(matches_bulk(count, &scalar, index));
}

#[kani::proof]
#[kani::unwind(18)]
fn token_skip_name_matches_step() {
    let mut scalar: Tokenizer = kani::any();
    scalar.state = TokenizerState::Tag {
        closing: kani::any(),
        position: TagPosition::TagName,
    };
    let offset: usize = kani::any();
    kani::assume(offset < usize::MAX && scalar.valid_at(offset));
    let mut bulk = scalar.clone();
    let byte = kani::any();
    if bulk.push_name_byte(byte) {
        let mut index = offset - scalar.offset;
        assert!(scalar.step_token(byte, &mut index).is_none());
        assert_eq!(scalar.offset + index, offset + 1);
    }
    assert_eq!(bulk, scalar);
}

#[kani::proof]
#[kani::unwind(18)]
fn token_skip_attributes_match_step() {
    let mut scalar: Tokenizer = kani::any();
    let offset: usize = kani::any();
    kani::assume(offset < usize::MAX && scalar.valid_at(offset));
    let Some((closing, mut position)) = scalar.untracked_attributes() else {
        return;
    };
    let mut bulk = scalar.clone();
    let byte = kani::any();
    if Run::attribute(position).is_some_and(|run| return !run.stops(byte)) {
        assert!(!super::tag_closes_on(position, byte));
        assert_eq!(super::step_tag_position(position, byte), position);
    }
    let count = super::scan_attribute_run(&[byte], &mut position);
    bulk.state = TokenizerState::Tag { closing, position };
    assert_eq!(bulk.untracked_attributes(), Some((closing, position)));
    if count == 0 {
        assert_eq!(byte, b'>');
        assert_eq!(bulk, scalar);
        return;
    }
    let mut index = offset - scalar.offset;
    assert!(scalar.step_token(byte, &mut index).is_none());
    assert_eq!(scalar.offset + index, offset + count);
    assert_eq!(scalar, bulk);
}

fn pending_name(closing: bool) -> Tokenizer {
    let offset: usize = kani::any();
    kani::assume(offset < usize::MAX);
    let mut tokenizer = Tokenizer::new(offset, TokenizerMode::HeadScan);
    tokenizer.state = TokenizerState::Tag {
        closing,
        position: TagPosition::TagName,
    };
    tokenizer.name.buf = kani::any();
    tokenizer.name.len = kani::any();
    kani::assume(tokenizer.name.len > 0 && tokenizer.name.len <= MAX_TAG_NAME);
    tokenizer.markup_start = kani::any();
    kani::assume(tokenizer.markup_start < offset);
    tokenizer.template_depth = kani::any();
    return tokenizer;
}

#[kani::proof]
#[kani::unwind(10)]
fn token_name_step_on_any_byte() {
    let closing = kani::any();
    let mut tokenizer = pending_name(closing);
    let byte = kani::any();
    let delimiter = matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ' | b'/' | b'>');
    let length = tokenizer.name.len;
    let event = tokenizer.step(byte, tokenizer.offset);
    assert!(tokenizer.name.len <= MAX_TAG_NAME);
    if !closing && (delimiter || length == MAX_TAG_NAME) {
        assert!(matches!(event, Some(TokenEvent::StartTagName { .. })));
        assert!(tokenizer.name_checked);
        assert_eq!(tokenizer.name.overflow, !delimiter);
    } else if closing && byte == b'>' {
        assert!(matches!(event, Some(TokenEvent::EndTag { .. })));
    } else {
        assert!(event.is_none());
        assert!(!tokenizer.name_checked);
        assert_eq!(
            tokenizer.name.len,
            (length + usize::from(!delimiter)).min(MAX_TAG_NAME)
        );
    }
}

#[kani::proof]
#[kani::unwind(10)]
fn token_name_then_end_on_same_byte() {
    let mut tokenizer = pending_name(false);
    let start = tokenizer.markup_start;
    let depth = tokenizer.template_depth;
    let mut index = 0;

    let name = tokenizer.next_event(b">", &mut index).unwrap();
    let TokenEvent::StartTagName { start: at, tag } = name.event else {
        panic!("missing tag name");
    };
    assert_eq!(at, start);
    assert_eq!(name.depth, depth);
    assert_eq!(name.chunk_end, 1);
    assert_eq!(index, 0);
    assert!(tokenizer.name_checked);

    let close = tokenizer.next_event(b">", &mut index).unwrap();
    let TokenEvent::StartTagEnd {
        start: at,
        tag: class,
        end,
        ..
    } = close.event
    else {
        panic!("missing tag end");
    };
    assert_eq!(at, start);
    assert_eq!(class, tag);
    assert_eq!(end, tokenizer.offset + 1);
    assert_eq!(close.depth, depth);
    assert_eq!(close.chunk_end, 1);
    assert_eq!(index, 1);
    assert_eq!(
        tokenizer.template_depth,
        depth.saturating_add(u32::from(tag == TagClass::Template))
    );
}

#[kani::proof]
#[kani::unwind(10)]
fn token_closing_tag_reports_enclosing_depth() {
    let mut tokenizer = pending_name(true);
    let depth = tokenizer.template_depth;
    let mut index = 0;
    let close = tokenizer.next_event(b">", &mut index).unwrap();
    let TokenEvent::EndTag { start, tag, end } = close.event else {
        panic!("missing end tag");
    };
    assert_eq!(index, 1);
    assert_eq!(start, tokenizer.markup_start);
    assert_eq!(end, tokenizer.offset + 1);
    assert_eq!(
        close.depth,
        depth.saturating_sub(u32::from(tag == TagClass::Template))
    );
    assert_eq!(tokenizer.template_depth, close.depth);
    assert_eq!(tokenizer.state, TokenizerState::Data);
}
