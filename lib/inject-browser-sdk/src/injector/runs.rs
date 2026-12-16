#[cfg(any(anneal, kani, test))]
use super::byte_search::{skip_to, skip_to2, skip_to3};

#[cfg(kani)]
pub(super) mod proofs;

#[cfg(any(
    all(not(anneal), target_arch = "x86_64", target_feature = "sse2"),
    test,
    kani
))]
const WIDTH: usize = 16;

#[derive(Clone, Copy)]
#[cfg_attr(kani, derive(kani::Arbitrary))]
pub(super) enum Run {
    All,
    Until(u8),
    Either(u8, u8),
    Comment,
    Whitespace,
    LongName,
    Attribute,
}

impl Run {
    #[inline]
    pub(super) fn stops(self, byte: u8) -> bool {
        return match self {
            Self::All => false,
            Self::Until(needle) => byte == needle,
            Self::Either(first, second) => byte == first || byte == second,
            Self::Comment => matches!(byte, b'-' | b'!' | b'>'),
            Self::Whitespace => !is_whitespace(byte),
            Self::LongName => is_tag_name_delimiter(byte),
            Self::Attribute => TAG_DELIMITERS[usize::from(byte)],
        };
    }

    #[inline]
    fn vectorized(self) -> bool {
        return matches!(self, Self::Until(_) | Self::Either(..) | Self::Comment);
    }

    #[cfg(any(anneal, kani, test))]
    fn scalar(self, bytes: &[u8]) -> usize {
        return match self {
            Self::Until(needle) => skip_to(needle, bytes),
            Self::Either(first, second) => skip_to2(first, second, bytes),
            Self::Comment => skip_to3(b'-', b'!', b'>', bytes),
            _ => unreachable!(),
        };
    }

    #[cfg(all(not(anneal), target_arch = "x86_64", target_feature = "sse2"))]
    #[inline(always)]
    fn block(self, bytes: &[u8], #[cfg(kani)] _probe: usize) -> Option<usize> {
        use memchr::arch::x86_64::sse2::memchr::{One, Three, Two};

        return match self {
            Self::Until(needle) => One::new(needle).unwrap().find(bytes),
            Self::Either(first, second) => Two::new(first, second).unwrap().find(bytes),
            Self::Comment => Three::new(b'-', b'!', b'>').unwrap().find(bytes),
            _ => unreachable!(),
        };
    }

    #[inline]
    pub(super) fn prefix(self, bytes: &[u8]) -> usize {
        #[cfg(kani)]
        let probe = proofs::probe();
        if matches!(self, Self::All) {
            #[cfg(kani)]
            assert!(self.first_match(bytes, bytes.len(), probe));
            return bytes.len();
        }
        let mut index = 0;
        if self.vectorized() {
            #[cfg(anneal)]
            return self.scalar(bytes);
            #[cfg(all(not(anneal), not(all(target_arch = "x86_64", target_feature = "sse2"))))]
            return match self {
                Self::Until(needle) => memchr::memchr(needle, bytes),
                Self::Either(first, second) => memchr::memchr2(first, second, bytes),
                Self::Comment => memchr::memchr3(b'-', b'!', b'>', bytes),
                _ => unreachable!(),
            }
            .unwrap_or(bytes.len());
            #[cfg(all(not(anneal), target_arch = "x86_64", target_feature = "sse2"))]
            #[cfg_attr(kani, kani::loop_invariant(index <= bytes.len() && (probe >= index || !self.stops(bytes[probe]))))]
            while bytes.len() - index >= WIDTH {
                if let Some(count) = self.block(
                    &bytes[index..index + WIDTH],
                    #[cfg(kani)]
                    probe.wrapping_sub(index),
                ) {
                    #[cfg(kani)]
                    assert!(self.first_match(bytes, index + count, probe));
                    return index + count;
                }
                index += WIDTH;
            }
        }
        #[cfg_attr(kani, kani::loop_invariant(index <= bytes.len() && (probe >= index || !self.stops(bytes[probe]))))]
        while index < bytes.len() {
            if self.stops(bytes[index]) {
                break;
            }
            index += 1;
        }
        #[cfg(kani)]
        assert!(self.first_match(bytes, index, probe));
        return index;
    }
}

#[inline]
pub(super) fn is_whitespace(byte: u8) -> bool {
    return matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ');
}

#[inline]
pub(super) fn is_tag_name_delimiter(byte: u8) -> bool {
    return is_whitespace(byte) || matches!(byte, b'/' | b'>');
}

const TAG_DELIMITERS: [bool; 256] = {
    let mut table = [false; 256];
    let delimiters = *b"\t\n\x0C\r /='\">";
    let mut index = 0;
    while index < delimiters.len() {
        table[delimiters[index] as usize] = true;
        index += 1;
    }
    table
};

#[cfg(test)]
mod tests {
    use super::{Run, WIDTH};

    #[test]
    fn vector_prefix_matches_scalar_across_blocks() {
        for (run, needle) in [
            (Run::Until(b'<'), b'<'),
            (Run::Either(b'm', b'M'), b'M'),
            (Run::Either(b'-', b'-'), b'-'),
            (Run::Comment, b'!'),
            (Run::Comment, b'>'),
        ] {
            for offset in 0..WIDTH {
                for first in [0, 1, 15, 16, 17, 31, 32, 47, 48, 49, 63, 64, 255, 4096] {
                    let mut storage = [b'x'; 4096 + 3 * WIDTH];
                    let bytes = &mut storage[offset..];
                    bytes[first] = needle;
                    bytes[first + 1] = needle;
                    for len in [first, first + 1, first + WIDTH, bytes.len()] {
                        assert_eq!(run.prefix(&bytes[..len]), run.scalar(&bytes[..len]));
                    }
                }
            }
        }
    }
}
