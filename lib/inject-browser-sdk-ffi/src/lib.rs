// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

//! A library to inject the Datadog Browser SDK inside an HTML document. This library is used by
//! Web servers modules and APM tracer libraries to allow customers to enable Real User Monitoring
//! easily, without modifying their Web application.
//!
//! ## Build
//!
//! Build the library by using `cargo build --release`. The resulting artifact should be located
//! in:
//!
//! | Platform | Path                                       |
//! |----------|--------------------------------------------|
//! | Windows  | `target/release/injectbrowsersdk.dll`      |
//! | Linux    | `target/release/libinjectbrowsersdk.so`    |
//! | MacOS    | `target/release/libinjectbrowsersdk.dylib` |
//!
//! ## Usage overview
//!
//! This library has two mains concepts:
//!
//! * [`Snippet`] holds the SDK initialization script for one configuration.
//!   Create it from JSON or build it from native [`SnippetConfig`] options
//!   and optional [`StableConfig`] defaults. Reuse it across requests.
//!
//! * [`Injector`], created by [`injector_create`] by providing a `Snippet` instance. One
//!   [Injector] instance is usually created for each HTTP response where we want to inject the
//!   snippet.
//!
//! A typical usage of this library consists in the following steps:
//!
//! 1. Gather the SDK configuration values provided by the customer (ex: passed as environment
//!    variables, configuration file…)
//!
//! 2. Call [`snippet_create_from_json`] or [`snippet_config_build`]
//!    to create a [`Snippet`]. Skip injection when `rum_enabled` is [`RUM_ENABLED_FALSE`].
//!
//! 3. Ensure the snippet creation succeeded by checking the [`Snippet::error_code`]. If it is
//!    different than `0`, skip the injection altogether. A user-friendly error message is provided
//!    in [`Snippet::error_message`].
//!
//! 4. On each request, do:
//!
//!     1. If the library consumer forwards the request to an upstream service, set the **request**
//!        header `x-datadog-rum-injection-pending: 1` to indicate that the injection is pending,
//!        and the upstream service should avoid performing the injection.
//!
//!     2. Detect if the snippet has already been injected in the HTML document by checking
//!        whether the **response** header `x-datadog-rum-injected: 1` is present. If it is, skip
//!        the injection.
//!
//!     3. Detect if the response body is actually HTML by checking whether the response header
//!        `content-type` is `text/html`. If it is not HTML, skip the injection.
//!
//!     4. Update the response `content-length` header by incrementing it by [`Snippet::length`].
//!
//!     5. Call [`injector_create`] to create an [`Injector`] instance based on the `Snippet`.
//!
//!     6. For each binary chunk composing the HTTP response:
//!
//!         1. Call [`injector_write`], and write the returned slices to the outgoing stream.
//!
//!         2. If [`InjectorResult::injected`] is `true`, you can immediately write the rest of the
//!            HTTP response chunk to the outgoing stream.
//!
//!     7. If [`InjectorResult::injected`] was never `true`, call [`injector_end`] and write the
//!        returned slices to the outgoing stream. If the `content-length` header was removed
//!        instead of updated, call [`injector_end_without_padding`]: it returns the same slices
//!        without the padding.
//!
//!     8. Call [`injector_cleanup`] to free the `Injector` instance.
//!
//!
//! 5. Call [`snippet_cleanup`] to free the `Snippet` instance.
//!
//!

#![allow(deprecated)] // allow internal usage of deprecated things
#![cfg_attr(not(feature = "std"), no_std)]

extern crate alloc;

#[cfg(not(feature = "std"))]
mod no_std_support {
    #[cfg(target_os = "linux")]
    #[global_allocator]
    static ALLOC: rustix_dlmalloc::GlobalDlmalloc = rustix_dlmalloc::GlobalDlmalloc;

    #[cfg(not(target_os = "linux"))]
    #[global_allocator]
    static ALLOC: dlmalloc::GlobalDlmalloc = dlmalloc::GlobalDlmalloc;

    #[cfg(not(any(target_arch = "wasm32", windows)))]
    #[panic_handler]
    fn panic(info: &core::panic::PanicInfo) -> ! {
        unsafe {
            let _ = rustix::io::write(
                rustix::stdio::stderr(),
                alloc::format!("Panic: {}\n", info).as_bytes(),
            );
        }
        loop {}
    }

    /// Fail fast with FAST_FAIL_FATAL_APP_EXIT, as `std::process::abort` does
    /// on Windows: an IIS worker must not keep running after a panic.
    #[cfg(all(windows, any(target_arch = "x86", target_arch = "x86_64")))]
    #[panic_handler]
    fn panic(_info: &core::panic::PanicInfo) -> ! {
        unsafe { core::arch::asm!("int 0x29", in("ecx") 7, options(noreturn, nostack)) }
    }

    #[cfg(all(windows, target_arch = "aarch64"))]
    #[panic_handler]
    fn panic(_info: &core::panic::PanicInfo) -> ! {
        unsafe { core::arch::asm!("brk 0xf003", in("x0") 7, options(noreturn, nostack)) }
    }

    #[cfg(target_arch = "wasm32")]
    #[panic_handler]
    fn panic(_info: &core::panic::PanicInfo) -> ! {
        loop {}
    }

    #[cfg(not(test))]
    #[no_mangle]
    pub extern "C" fn rust_eh_personality() {}
}

mod injector;
mod snippet;
mod snippet_config;
mod stable_config;

pub use injector::*;
pub use snippet::*;
pub use snippet_config::*;
pub use stable_config::*;

#[cfg(test)]
pub(crate) mod test_utils {
    pub fn cstr_ptr(bytes: &[u8]) -> *const i8 {
        return bytes.as_ptr() as *const i8;
    }
}
