// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Unified streaming HTML head parser for both [`super::InjectionStrategy::HeadCloseTag`] and
//! [`super::InjectionStrategy::HeadOpenTag`].
//!
//! A single `memchr`-accelerated streaming [`tokenizer::Tokenizer`] drives all three passes:
//! - [`HeadScanner`]: streams across arbitrary chunks with O(1) state to locate `<head>`,
//!   `</head>`, or where the browser closes the head implicitly, delegating every injection
//!   decision to the pure FSM gates in [`super::fsm`].
//! - [`find_injection_point`]: drives the exact same [`tokenizer::Tokenizer`] over the buffered
//!   head window to place the snippet after protected `<meta>` tags (`charset`, `X-UA-Compatible`,
//!   `Content-Security-Policy`) without duplicating HTML tokenization logic.
//! - [`contains_encoding_declaration`]: runs [`tokenizer::Tokenizer`] in WHATWG encoding-prescan
//!   mode to detect character encoding declarations within the 1024-byte prescan window.

macro_rules! parser_loop {
    ($guard:expr, [$($modified:expr),+], $invariant:expr, $progress:expr, $body:block) => {{
        #[cfg(kani)]
        let mut previous = None;
        while {
            #[cfg(kani)]
            if $crate::injector::parser::proofs::inductive() {
                assert!($invariant);
                if let Some(before) = previous {
                    assert!(before < $progress);
                    kani::assume(false);
                }
                $($modified = kani::any();)+
                kani::assume($invariant);
                previous = Some($progress);
            }
            $guard
        } $body
    }};
}

mod head_scanner;
mod head_walk;
mod tokenizer;

#[cfg(test)]
mod head_scanner_tests;
#[cfg(test)]
mod head_walk_tests;
#[cfg(kani)]
mod proofs;

pub(super) use head_scanner::{HeadPoint, HeadScanner};
pub(super) use head_walk::{find_injection_point, Placement};
pub(super) use tokenizer::contains_encoding_declaration;
