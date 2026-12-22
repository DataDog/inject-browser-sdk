use super::super::super::runs::proofs::any_input;
use super::{
    HeadScanner, Phase, ScanControl, ScannerState, Strategy, TagClass, Token, TokenEvent,
    TokenizerMode,
};

impl HeadScanner {
    pub(super) fn scanning(&self, offset: usize, index: usize, len: usize) -> bool {
        return active(&self.state)
            && self
                .tokenizer
                .in_chunk(TokenizerMode::HeadScan, offset, index, len)
            && self.state.free_markup
                <= self.tokenizer.event_floor(offset + index) - self.tokenizer.free_whitespace;
    }
}

#[kani::proof]
#[kani::unwind(11)]
#[kani::stub(
    super::Tokenizer::next_event,
    super::super::tokenizer::proofs::next_contract
)]
#[kani::stub(super::super::proofs::inductive, super::super::proofs::check_induction)]
fn unbounded_scanner() {
    let chunk = any_input();
    let mut scanner = HeadScanner {
        tokenizer: kani::any(),
        state: kani::any(),
    };
    let offset = scanner.offset();
    kani::assume(scanner.scanning(offset, 0, chunk.len()));
    let point = scanner.scan(chunk);
    let end = offset + chunk.len();
    assert_eq!(scanner.offset(), end);
    if let Some(point) = point {
        assert!(point.start <= end && point.end <= chunk.len());
        assert_eq!(scanner.state.phase, Phase::Found);
        assert!(!scanner.state.amp);
    } else if scanner.is_searching() {
        assert!(scanner.scanning(end, 0, 0));
        assert!(scanner.significant_scanned() <= end);
        assert!(scanner
            .significant_pending_tag_start()
            .is_none_or(|start| start <= end));
    }
    kani::cover!(point.is_some() && chunk.len() > 47);
    kani::cover!(scanner.is_searching() && chunk.len() > 47);
}

fn active(state: &ScannerState) -> bool {
    return !state.amp
        && match state.phase {
            Phase::SearchingHead => !state.entered_body,
            Phase::BodyRecovery => state.entered_body && !state.prologue_open,
            Phase::Found | Phase::Stopped => false,
        };
}

#[kani::proof]
fn event_scanner_initial_state() {
    assert!(HeadScanner::with_strategy(kani::any()).scanning(0, 0, 0));
    let state = ScannerState::new(kani::any());
    assert!(active(&state));
    assert_eq!(state.phase, Phase::SearchingHead);
    assert_eq!(state.free_markup, 0);
    assert!(!state.strong_evidence);
}

#[kani::proof]
fn event_scanner_preserves_invariants() {
    let mut state: ScannerState = kani::any();
    kani::assume(active(&state));
    let token: Token = kani::any();
    let (start, _) = token.event.span();
    let floor = kani::any();
    let next_floor = kani::any();
    kani::assume(token.event.fits(TokenizerMode::HeadScan, floor, next_floor));
    let whitespace: usize = kani::any();
    kani::assume(whitespace <= floor && state.free_markup <= floor - whitespace);
    let recovering = state.entered_body;
    let evidence = state.strong_evidence;
    let prologue = state.prologue_open;

    let control = state.handle_event(token, whitespace);
    assert!(state.free_markup <= next_floor - whitespace);
    assert!(!evidence || state.strong_evidence);
    assert!(prologue || !state.prologue_open);
    assert!(!recovering || state.entered_body);
    match control {
        ScanControl::Continue => {
            assert!(active(&state));
            assert_eq!(state.entered_body, recovering);
        }
        ScanControl::ContinueIgnoreText => {
            assert!(active(&state));
            assert!(!recovering && state.entered_body);
            assert_eq!(token.depth, 0);
        }
        ScanControl::Break => assert!(matches!(state.phase, Phase::Stopped | Phase::Found)),
    }
    if state.phase == Phase::Found {
        assert_eq!(token.depth, 0);
        assert!(!state.amp);
        assert_eq!(state.found_start, start);
        if recovering {
            assert!(matches!(
                token.event,
                TokenEvent::StartTagName {
                    tag: TagClass::Html | TagClass::Body,
                    ..
                }
            ));
        }
        if state.found_breaks {
            assert!(recovering || state.strong_evidence);
        } else {
            assert!(matches!(
                (state.strategy, token.event),
                (
                    Strategy::HeadOpenTag,
                    TokenEvent::StartTagEnd {
                        tag: TagClass::Head,
                        ..
                    }
                ) | (
                    Strategy::HeadCloseTag,
                    TokenEvent::EndTag {
                        tag: TagClass::Head,
                        ..
                    }
                )
            ));
        }
    }
    if !recovering
        && token.depth == 0
        && matches!(
            token.event,
            TokenEvent::StartTagEnd {
                tag: TagClass::Html,
                html_is_amp: true,
                ..
            }
        )
    {
        assert!(state.amp);
        assert_eq!(state.phase, Phase::Stopped);
    }
}
