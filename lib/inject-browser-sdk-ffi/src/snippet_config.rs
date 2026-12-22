// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2024-Present Datadog, Inc.

//! A native alternative to the JSON overlay: settings are set one by one by
//! name, then layered over stable configuration when the snippet is built.

use alloc::boxed::Box;
use core::ffi::{c_char, CStr};

use inject_browser_sdk::{
    error::Error, read_stable_config, ConfigurationOverlay, StableConfig as CoreStableConfig,
};

use crate::snippet::{Snippet, SnippetInternal};
use crate::stable_config::{build_snippet, StableConfig};

/// Settings for one snippet, built with the `snippet_config_*` functions.
///
/// Set `enabled` and `majorVersion` directly. Use Browser SDK init option names
/// such as `applicationId` or `sessionSampleRate` without a `rum` wrapper.
/// Unknown options pass through to `DD_RUM.init`. Values are copied and replace
/// earlier values of the same name, including stable configuration defaults.
///
/// Each setter returns `false`, leaving the configuration unchanged, when a
/// pointer is NULL, a string is not UTF-8, or the value does not fit the
/// type of a known name. The snippet builder validates required fields,
/// supported versions, sites and sampling ranges.
pub struct SnippetConfig {
    overlay: ConfigurationOverlay,
    auto_stable_config: bool,
}

/// Create an empty [`SnippetConfig`]. Free it with [`snippet_config_cleanup`].
#[no_mangle]
pub extern "C" fn snippet_config_create() -> *mut SnippetConfig {
    return Box::into_raw(Box::new(SnippetConfig {
        overlay: ConfigurationOverlay::default(),
        auto_stable_config: cfg!(feature = "stable_config"),
    }));
}

/// Control automatic stable configuration reads for this handle (on by default).
/// Set this to false before building with NULL defaults to avoid file I/O.
/// Explicitly supplied defaults still apply. Returns false for a NULL handle
/// or an attempt to enable reads in a build without the `stable_config` feature.
///
/// # Safety
///
/// `config` must be NULL or a live [`SnippetConfig`] with exclusive access.
#[no_mangle]
pub unsafe extern "C" fn snippet_config_set_auto_stable_config(
    config: *mut SnippetConfig,
    enabled: bool,
) -> bool {
    let Some(config) = config.as_mut() else {
        return false;
    };
    if enabled && !cfg!(feature = "stable_config") {
        return false;
    }
    config.auto_stable_config = enabled;
    return true;
}

/// Free a [`SnippetConfig`]. Snippets built from it remain valid.
///
/// # Safety
///
/// `config` must be NULL or a pointer from [`snippet_config_create`] not yet freed.
#[no_mangle]
pub unsafe extern "C" fn snippet_config_cleanup(config: *mut SnippetConfig) {
    if !config.is_null() {
        drop(Box::from_raw(config));
    }
}

// Keep borrowed C strings scoped to the setter call.
unsafe fn apply<T>(
    config: *mut SnippetConfig,
    name: *const c_char,
    value: T,
    set: impl FnOnce(&mut ConfigurationOverlay, &str, T) -> bool,
) -> bool {
    let Some(config) = config.as_mut() else {
        return false;
    };
    if name.is_null() {
        return false;
    }
    let Ok(name) = CStr::from_ptr(name).to_str() else {
        return false;
    };
    return set(&mut config.overlay, name, value);
}

unsafe fn apply_string(
    config: *mut SnippetConfig,
    name: *const c_char,
    value: *const c_char,
    set: fn(&mut ConfigurationOverlay, &str, &str) -> bool,
) -> bool {
    if value.is_null() {
        return false;
    }
    let Ok(value) = CStr::from_ptr(value).to_str() else {
        return false;
    };
    return apply(config, name, value, set);
}

/// Set a string option without interpreting its contents.
///
/// # Safety
///
/// `config` must be NULL or a live [`SnippetConfig`] with exclusive access.
/// String arguments must be NULL or valid NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn snippet_config_set_string(
    config: *mut SnippetConfig,
    name: *const c_char,
    value: *const c_char,
) -> bool {
    return apply_string(config, name, value, ConfigurationOverlay::set_string);
}

/// Set a boolean option.
///
/// # Safety
///
/// As [`snippet_config_set_string`].
#[no_mangle]
pub unsafe extern "C" fn snippet_config_set_bool(
    config: *mut SnippetConfig,
    name: *const c_char,
    value: bool,
) -> bool {
    return apply(config, name, value, ConfigurationOverlay::set_bool);
}

/// Set a finite number. `majorVersion` requires a whole number in the u32 range.
///
/// # Safety
///
/// As [`snippet_config_set_string`].
#[no_mangle]
pub unsafe extern "C" fn snippet_config_set_number(
    config: *mut SnippetConfig,
    name: *const c_char,
    value: f64,
) -> bool {
    return apply(config, name, value, ConfigurationOverlay::set_number);
}

/// Append a string to a list setting such as `allowedTracingUrls`, creating
/// the list when it is not set yet.
///
/// # Safety
///
/// As [`snippet_config_set_string`].
#[no_mangle]
pub unsafe extern "C" fn snippet_config_append_string(
    config: *mut SnippetConfig,
    name: *const c_char,
    value: *const c_char,
) -> bool {
    return apply_string(config, name, value, ConfigurationOverlay::append_string);
}

/// Parse text according to the option name. Numbers and booleans ignore
/// surrounding whitespace. Booleans accept true and false ignoring case.
/// `allowedTracingUrls` splits on commas, trims whitespace and discards empty
/// items. Strings and unknown options keep the original text.
///
/// # Safety
///
/// As [`snippet_config_set_string`].
#[no_mangle]
pub unsafe extern "C" fn snippet_config_set_text(
    config: *mut SnippetConfig,
    name: *const c_char,
    text: *const c_char,
) -> bool {
    return apply_string(config, name, text, ConfigurationOverlay::set_text);
}

/// Build a snippet from `settings` and optional stable configuration `defaults`.
/// With NULL `defaults`, each build reads the local and Fleet files for
/// `browser-sdk` unless [`snippet_config_set_auto_stable_config`] disabled it
/// or the library was built without the `stable_config` feature.
/// Pass a cached handle to reuse a previous read with no additional I/O.
/// NULL `settings` uses only defaults (error 10 if absent). An empty settings
/// handle requests validation even if no defaults exist.
///
/// Neither argument is consumed. The returned [`Snippet`] is independent of
/// both handles. Check `error_code` and `rum_enabled` before injecting, and
/// always free the result with [`crate::snippet_cleanup`].
///
/// ```c
/// SnippetConfig *options = snippet_config_create();
/// if (snippet_config_set_string(options, "applicationId", "app") &&
///     snippet_config_set_string(options, "clientToken", "token")) {
///     Snippet *snippet = snippet_config_build(options, NULL);
///     // Check and use the snippet here.
///     snippet_cleanup(snippet);
/// }
/// snippet_config_cleanup(options);
/// ```
///
/// # Safety
///
/// `settings` must be NULL or a live [`SnippetConfig`].
/// `defaults` must be NULL or a live handle from [`crate::stable_config_read`]
/// or [`crate::stable_config_read_with_paths`].
#[no_mangle]
pub unsafe extern "C" fn snippet_config_build(
    settings: *const SnippetConfig,
    defaults: *const StableConfig,
) -> *mut Snippet {
    return build_with_reader(settings.as_ref(), defaults, || {
        return read_stable_config("browser-sdk", false);
    });
}

unsafe fn build_with_reader(
    settings: Option<&SnippetConfig>,
    defaults: *const StableConfig,
    read: impl FnOnce() -> Result<CoreStableConfig, Error>,
) -> *mut Snippet {
    let overlay = settings.map(|settings| return settings.overlay.clone());
    let auto_read = settings.map_or(cfg!(feature = "stable_config"), |s| {
        return s.auto_stable_config;
    });
    if defaults.is_null() && auto_read {
        let result = read().and_then(|config| return config.build_snippet(overlay));
        return SnippetInternal::new_from_stable_config(result).into_public_ptr();
    }
    return build_snippet(defaults, overlay);
}

#[cfg(test)]
mod tests;
