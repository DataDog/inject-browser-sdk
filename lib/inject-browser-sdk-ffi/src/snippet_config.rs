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
mod tests {
    use super::*;
    use crate::snippet::{
        snippet_cleanup, snippet_create_from_json, SnippetInternal, RUM_ENABLED_FALSE,
    };
    use crate::{stable_config_cleanup, stable_config_get, stable_config_read_with_paths};
    use core::ptr::{null, null_mut};

    unsafe fn snippet_bytes(snippet: *mut Snippet) -> Vec<u8> {
        let internal = SnippetInternal::borrow_public_ptr(snippet);
        let bytes = internal.inner.as_ref().unwrap().clone();
        snippet_cleanup(snippet);
        return bytes;
    }

    unsafe fn credentials() -> *mut SnippetConfig {
        let config = snippet_config_create();
        for (key, value) in [(c"applicationId", c"app"), (c"clientToken", c"tok")] {
            assert!(snippet_config_set_string(
                config,
                key.as_ptr(),
                value.as_ptr()
            ));
        }
        return config;
    }

    #[test]
    fn native_and_json_options_generate_identical_snippets() {
        unsafe {
            let config = credentials();
            assert!(snippet_config_set_number(
                config,
                c"majorVersion".as_ptr(),
                5.0
            ));
            assert!(snippet_config_set_number(
                config,
                c"sessionSampleRate".as_ptr(),
                12.5
            ));
            assert!(snippet_config_set_bool(
                config,
                c"trackResources".as_ptr(),
                true
            ));
            let urls = c"allowedTracingUrls".as_ptr();
            for url in [c"https://a", c"https://b"] {
                assert!(snippet_config_append_string(config, urls, url.as_ptr()));
            }
            for (name, value) in [
                (c"trackLongTasks", c"TRUE"),
                (c"service", c"42"),
                (c"futureOption", c"false"),
                (c"sessionReplaySampleRate", c"50"),
            ] {
                assert!(snippet_config_set_text(
                    config,
                    name.as_ptr(),
                    value.as_ptr()
                ));
            }

            let first = snippet_config_build(config, null());
            assert!(snippet_config_set_text(
                config,
                urls,
                c" https://c , , https://d ".as_ptr()
            ));
            let second = snippet_config_build(config, null());
            snippet_config_cleanup(config);

            let json = cr#"{"majorVersion":5,"rum":{"applicationId":"app","clientToken":"tok",
                "sessionSampleRate":12.5,"trackResources":true,"trackLongTasks":true,
                "allowedTracingUrls":["https://a","https://b"],"sessionReplaySampleRate":50,
                "service":"42","futureOption":"false"}}"#;
            assert_eq!(
                snippet_bytes(first),
                snippet_bytes(snippet_create_from_json(json.as_ptr()))
            );
            let text = String::from_utf8(snippet_bytes(second)).unwrap();
            assert!(text.contains(r#""allowedTracingUrls":["https://c","https://d"]"#));
        }
    }

    #[test]
    fn rejected_updates_leave_existing_values_unchanged() {
        unsafe {
            let config = credentials();
            let rate = c"sessionSampleRate".as_ptr();
            let urls = c"allowedTracingUrls".as_ptr();
            let version = c"majorVersion".as_ptr();
            assert!(snippet_config_set_number(config, rate, 20.0));
            assert!(snippet_config_set_text(config, version, c"5".as_ptr()));
            assert!(snippet_config_append_string(
                config,
                urls,
                c"https://a".as_ptr()
            ));
            let before = snippet_config_build(config, null());

            for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
                assert!(!snippet_config_set_number(config, rate, value));
                assert!(!snippet_config_set_number(
                    config,
                    c"future".as_ptr(),
                    value
                ));
            }
            for value in [-1.0, 5.5, f64::from(u32::MAX) + 1.0] {
                assert!(!snippet_config_set_number(config, version, value));
            }
            assert!(!snippet_config_set_text(config, rate, c"abc".as_ptr()));
            assert!(!snippet_config_set_bool(config, rate, true));
            assert!(!snippet_config_set_text(config, urls, c" , ".as_ptr()));
            assert!(!snippet_config_set_string(config, urls, c"x".as_ptr()));
            assert!(!snippet_config_append_string(
                config,
                c"site".as_ptr(),
                c"x".as_ptr()
            ));
            let after = snippet_config_build(config, null());
            snippet_config_cleanup(config);
            assert_eq!(snippet_bytes(before), snippet_bytes(after));
        }
    }

    #[test]
    fn null_and_invalid_utf8_arguments_are_rejected() {
        unsafe {
            let config = snippet_config_create();
            let service = c"service".as_ptr();
            let invalid = c"\xff".as_ptr();
            assert!(!snippet_config_set_string(
                null_mut(),
                service,
                c"x".as_ptr()
            ));
            for bad in [null(), invalid] {
                assert!(!snippet_config_set_string(config, service, bad));
                assert!(!snippet_config_set_text(config, bad, c"x".as_ptr()));
                assert!(!snippet_config_append_string(config, service, bad));
            }
            snippet_config_cleanup(config);
            snippet_config_cleanup(null_mut());

            let stable =
                stable_config_read_with_paths(c"browser-sdk".as_ptr(), false, invalid, null());
            assert_eq!((*stable).error_code, 8);
            assert!(stable_config_get(stable, service).is_null());
            let snippet = snippet_config_build(null(), stable);
            assert_eq!((*snippet).error_code, 8);
            snippet_cleanup(snippet);
            stable_config_cleanup(stable);
        }
    }

    #[test]
    fn absent_empty_and_disabled_settings_are_distinct() {
        unsafe {
            let absent = snippet_config_build(null(), null());
            assert_eq!((*absent).error_code, 10);
            snippet_cleanup(absent);

            let config = snippet_config_create();
            let empty = snippet_config_build(config, null());
            assert_eq!((*empty).error_code, 5);
            snippet_cleanup(empty);

            assert!(snippet_config_set_text(
                config,
                c"enabled".as_ptr(),
                c"false".as_ptr()
            ));
            let disabled = snippet_config_build(config, null());
            snippet_config_cleanup(config);
            assert_eq!((*disabled).error_code, 0);
            assert_eq!((*disabled).rum_enabled, RUM_ENABLED_FALSE);
            assert_eq!((*disabled).length, 0);
            snippet_cleanup(disabled);
        }
    }

    fn read_defaults(local: &str, fleet: Option<&str>) -> *mut StableConfig {
        use std::ffi::CString;
        let path =
            std::env::temp_dir().join(format!("snippet-config-{}.yaml", rand::random::<u64>()));
        let managed = path.with_extension("fleet.yaml");
        std::fs::write(&path, local).unwrap();
        if let Some(yaml) = fleet {
            std::fs::write(&managed, yaml).unwrap();
        }
        let local_path = CString::new(path.to_str().unwrap()).unwrap();
        let fleet_path = CString::new(managed.to_str().unwrap()).unwrap();
        let stable = unsafe {
            stable_config_read_with_paths(
                c"browser-sdk".as_ptr(),
                false,
                local_path.as_ptr(),
                fleet_path.as_ptr(),
            )
        };
        std::fs::remove_file(path).unwrap();
        if fleet.is_some() {
            std::fs::remove_file(managed).unwrap();
        }
        return stable;
    }

    #[test]
    fn fleet_host_option_wins_without_enabling_rum() {
        let stable = read_defaults(
            "apm_configuration_default:\n  DD_RUM_INJECTION_STRATEGY: head_close_tag\n",
            Some("apm_configuration_default:\n  DD_RUM_INJECTION_STRATEGY: head_open_tag\n"),
        );
        unsafe {
            assert_eq!((*stable).error_code, 0);
            assert!((*stable).is_empty);
            let strategy = stable_config_get(stable, c"DD_RUM_INJECTION_STRATEGY".as_ptr());
            assert!(!strategy.is_null());
            assert_eq!(CStr::from_ptr(strategy), c"head_open_tag");
            let snippet = snippet_config_build(null(), stable);
            assert_eq!((*snippet).error_code, 10);
            snippet_cleanup(snippet);
            stable_config_cleanup(stable);
        }
    }

    #[test]
    fn settings_overlay_stable_config_and_host_keys_are_readable() {
        let stable = read_defaults(
            "apm_configuration_default:\n  DD_RUM_APPLICATION_ID: stable-app\n  \
             DD_RUM_CLIENT_TOKEN: stable-tok\n  DD_RUM_SERVICE: stable-svc\n  \
             DD_RUM_SESSION_SAMPLE_RATE: 60\n  DD_RUM_INJECTION_STRATEGY: head_open_tag\n",
            None,
        );
        unsafe {
            assert_eq!((*stable).error_code, 0);
            let strategy = stable_config_get(stable, c"DD_RUM_INJECTION_STRATEGY".as_ptr());
            assert!(!strategy.is_null());
            assert!(stable_config_get(stable, c"DD_RUM_SITE".as_ptr()).is_null());

            let config = snippet_config_create();
            assert!(snippet_config_set_text(
                config,
                c"service".as_ptr(),
                c" custom ".as_ptr()
            ));
            let rate = c"sessionSampleRate".as_ptr();
            assert!(snippet_config_set_text(config, rate, c" 0 ".as_ptr()));
            assert!(!snippet_config_set_text(
                config,
                rate,
                c"30invalid".as_ptr()
            ));
            let snippet = snippet_config_build(config, stable);
            snippet_config_cleanup(config);
            assert_eq!(CStr::from_ptr(strategy), c"head_open_tag");
            stable_config_cleanup(stable);
            let text = String::from_utf8(snippet_bytes(snippet)).unwrap();
            assert!(text.contains(r#""applicationId":"stable-app""#));
            assert!(text.contains(r#""service":" custom ""#), "{text}");
            assert!(text.contains(r#""sessionSampleRate":0.0"#), "{text}");
        }
    }
}
