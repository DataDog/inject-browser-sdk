// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2024-Present Datadog, Inc.

//! A native alternative to the JSON overlay: settings are set one by one by
//! name, then layered over stable configuration when the snippet is built.

use alloc::boxed::Box;
use core::ffi::{c_char, CStr};

use inject_browser_sdk::ConfigurationOverlay;

use crate::snippet::Snippet;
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
pub struct SnippetConfig(ConfigurationOverlay);

/// Create an empty [`SnippetConfig`]. Free it with [`snippet_config_cleanup`].
#[no_mangle]
pub extern "C" fn snippet_config_create() -> *mut SnippetConfig {
    return Box::into_raw(Box::new(SnippetConfig(ConfigurationOverlay::default())));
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
    return set(&mut config.0, name, value);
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
/// Pass NULL for `defaults` to use only the settings. Pass NULL for `settings`
/// to use only the defaults. An empty settings handle requests validation
/// even if no defaults exist.
/// With both arguments NULL the result has error code 10 (no configuration).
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
    let overlay = settings.as_ref().map(|settings| return settings.0.clone());
    return build_snippet(defaults, overlay);
}

#[cfg(test)]
mod tests;
