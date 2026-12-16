use super::{Run, WIDTH};

pub(super) fn probe() -> usize {
    return usize::MAX;
}

#[expect(dead_code)]
fn arbitrary_probe() -> usize {
    return kani::any();
}

impl Run {
    fn block_result(self, bytes: &[u8], result: Option<usize>, probe: usize) -> bool {
        return result.is_none_or(|index| index < WIDTH)
            && self.first_match(bytes, result.unwrap_or(WIDTH), probe);
    }

    pub(in super::super) fn first_match(self, bytes: &[u8], count: usize, probe: usize) -> bool {
        return count <= bytes.len()
            && (count == bytes.len() || self.stops(bytes[count]))
            && (probe >= count || !self.stops(bytes[probe]));
    }
}

fn check_block(run: Run) {
    let storage: [u8; 2 * WIDTH - 1] = kani::any();
    let offset = kani::any::<usize>() % WIDTH;
    let bytes = &storage[offset..offset + WIDTH];
    let probe = kani::any();
    let result = run.block(bytes, probe);
    assert!(run.block_result(bytes, result, probe));
}

fn block_contract(run: Run, bytes: &[u8], probe: usize) -> Option<usize> {
    assert!(run.vectorized() && bytes.len() == WIDTH);
    let result = kani::any();
    kani::assume(run.block_result(bytes, result, probe));
    return result;
}

#[kani::proof]
#[kani::unwind(17)]
fn search_block_contract_matches_anneal() {
    let bytes = &kani::any::<[u8; WIDTH]>();
    let run: Run = kani::any();
    kani::assume(run.vectorized());
    let expected = run.scalar(bytes);
    assert!(run.first_match(bytes, expected, kani::any()));
    let actual = block_contract(run, bytes, expected);
    assert_eq!(actual, (expected < WIDTH).then_some(expected));
}

#[kani::proof]
#[kani::unwind(3)]
fn search_block_one() {
    check_block(Run::Until(kani::any()));
}

#[kani::proof]
#[kani::unwind(3)]
fn search_block_two() {
    check_block(Run::Either(kani::any(), kani::any()));
}

#[kani::proof]
#[kani::unwind(3)]
fn search_block_comment() {
    check_block(Run::Comment);
}

pub(in super::super) fn any_input() -> &'static [u8] {
    let bytes = kani::arbitrary::any_slice_ref_unbounded::<u8>();
    let base = bytes.as_ptr();
    kani::assume(
        base.wrapping_add(bytes.len())
            .addr()
            .checked_sub(base.addr())
            == Some(bytes.len()),
    );
    return bytes;
}

#[kani::proof]
#[kani::unwind(3)]
#[kani::stub(probe, arbitrary_probe)]
#[kani::stub(Run::block, block_contract)]
fn unbounded_prefix() {
    let bytes = any_input();
    let run: Run = kani::any();
    let count = run.prefix(bytes);
    assert!(count <= bytes.len());
    kani::cover!(count > 47 && count < bytes.len() && run.vectorized());
}
