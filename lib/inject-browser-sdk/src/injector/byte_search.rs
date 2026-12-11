// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Byte search primitives: SIMD-accelerated `memchr` in production, and pure scalar equivalents
//! under `#[cfg(anneal)]` so Google Anneal can formally verify slice scanning under MIR Profile v2
//! without modeling external SIMD intrinsics.

#![cfg_attr(anneal, no_std)]

#[cfg(not(anneal))]
pub use memchr::{memchr, memchr2, memchr3};

#[cfg(anneal)]
pub use self::{memchr2_scalar as memchr2, memchr3_scalar as memchr3, memchr_scalar as memchr};

/// Pure scalar equivalent of `memchr::memchr`: returns the smallest index `i` with
/// `haystack[i] == needle`, or `None` if absent.
#[cfg(any(anneal, test))]
pub fn memchr_scalar(needle: u8, haystack: &[u8]) -> Option<usize> {
    let mut i = 0;
    while i < haystack.len() {
        if haystack[i] == needle {
            return Some(i);
        }
        i += 1;
    }
    return None;
}

/// Pure scalar equivalent of `memchr::memchr2`: returns the smallest index `i` with
/// `haystack[i] == needle1 || haystack[i] == needle2`, or `None` if absent.
#[cfg(any(anneal, test))]
pub fn memchr2_scalar(needle1: u8, needle2: u8, haystack: &[u8]) -> Option<usize> {
    let mut i = 0;
    while i < haystack.len() {
        let b = haystack[i];
        if b == needle1 || b == needle2 {
            return Some(i);
        }
        i += 1;
    }
    return None;
}

/// Pure scalar equivalent of `memchr::memchr3`: returns the smallest index `i` with
/// `haystack[i]` equal to any of the three needles, or `None` if absent.
#[cfg(any(anneal, test))]
pub fn memchr3_scalar(needle1: u8, needle2: u8, needle3: u8, haystack: &[u8]) -> Option<usize> {
    let mut i = 0;
    while i < haystack.len() {
        let b = haystack[i];
        if b == needle1 || b == needle2 || b == needle3 {
            return Some(i);
        }
        i += 1;
    }
    return None;
}

/// Returns the number of leading bytes in `haystack` before the first `needle` (or `haystack.len()`
/// if absent).
#[inline]
pub fn skip_to(needle: u8, haystack: &[u8]) -> usize {
    return match memchr(needle, haystack) {
        Some(i) => i,
        None => haystack.len(),
    };
}

/// Returns the number of leading bytes in `haystack` before the first `needle1` or `needle2` (or
/// `haystack.len()` if neither is present).
#[inline]
pub fn skip_to2(needle1: u8, needle2: u8, haystack: &[u8]) -> usize {
    return match memchr2(needle1, needle2, haystack) {
        Some(i) => i,
        None => haystack.len(),
    };
}

/// Returns the number of leading bytes in `haystack` before the first `needle1`, `needle2`, or
/// `needle3` (or `haystack.len()` if none is present).
#[inline]
pub fn skip_to3(needle1: u8, needle2: u8, needle3: u8, haystack: &[u8]) -> usize {
    return match memchr3(needle1, needle2, needle3, haystack) {
        Some(i) => i,
        None => haystack.len(),
    };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scalar_memchr_matches_simd() {
        let cases: &[&[u8]] = &[
            b"",
            b"<",
            b"a",
            b"hello <head> world",
            b"<!-- comment --!> end",
            &[b'x'; 128],
            b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef<!->tail",
        ];
        for &haystack in cases {
            for &needle in b"<>&-!\"'z" {
                let expected = memchr::memchr(needle, haystack);
                assert_eq!(memchr_scalar(needle, haystack), expected);
                assert_eq!(
                    skip_to(needle, haystack),
                    expected.unwrap_or(haystack.len())
                );
            }
            for &(n1, n2) in &[(b'<', b'&'), (b'<', b'-'), (b'a', b'A'), (b'x', b'y')] {
                let expected = memchr::memchr2(n1, n2, haystack);
                assert_eq!(memchr2_scalar(n1, n2, haystack), expected);
                assert_eq!(
                    skip_to2(n1, n2, haystack),
                    expected.unwrap_or(haystack.len())
                );
            }
            for &(n1, n2, n3) in &[(b'-', b'!', b'>'), (b'<', b'&', b'>'), (b'0', b'9', b'z')] {
                let expected = memchr::memchr3(n1, n2, n3, haystack);
                assert_eq!(memchr3_scalar(n1, n2, n3, haystack), expected);
                assert_eq!(
                    skip_to3(n1, n2, n3, haystack),
                    expected.unwrap_or(haystack.len())
                );
            }
        }
    }
}
