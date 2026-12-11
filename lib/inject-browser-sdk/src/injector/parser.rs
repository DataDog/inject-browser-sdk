// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! Unified streaming HTML head parser for both [`super::InjectionStrategy::HeadCloseTag`] and
//! [`super::InjectionStrategy::HeadOpenTag`].
//!
//! A single `memchr`-accelerated streaming [`tokenizer::Tokenizer`] drives both:
//! - [`HeadScanner`]: streams across arbitrary chunks with O(1) state to locate `<head>`,
//!   `</head>`, or where the browser closes the head implicitly, delegating every injection
//!   decision to the pure FSM gates in [`super::fsm`].
//! - [`find_injection_point`]: drives the exact same [`tokenizer::Tokenizer`] over the buffered
//!   head window to place the snippet after protected `<meta>` tags (`charset`, `X-UA-Compatible`,
//!   `Content-Security-Policy`) without duplicating HTML tokenization logic.

mod head_scanner;
mod head_walk;
mod tokenizer;

#[cfg(test)]
mod head_scanner_tests;
#[cfg(test)]
mod head_walk_tests;

pub(super) use head_scanner::{HeadPoint, HeadScanner};
pub(super) use head_walk::{find_injection_point, Placement};
