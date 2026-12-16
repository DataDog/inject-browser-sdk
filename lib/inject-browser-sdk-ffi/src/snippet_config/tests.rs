// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2024-Present Datadog, Inc.

use super::*;
use crate::snippet::{snippet_cleanup, snippet_create_from_json, RUM_ENABLED_FALSE};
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
    assert!(snippet_config_set_auto_stable_config(config, false));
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

        let stable = stable_config_read_with_paths(c"browser-sdk".as_ptr(), false, invalid, null());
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
        let absent = build_with_reader(None, null(), || return Ok(CoreStableConfig::empty()));
        assert_eq!((*absent).error_code, 10);
        snippet_cleanup(absent);

        let config = snippet_config_create();
        assert!(snippet_config_set_auto_stable_config(config, false));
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
    let path = std::env::temp_dir().join(format!("snippet-config-{}.yaml", rand::random::<u64>()));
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

#[cfg(feature = "stable_config")]
#[test]
fn automatic_reads_are_lazy_and_local_to_each_handle() {
    // Model a broken default file without relying on the machine's installed configuration.
    let broken = || return Err(Error::StableConfig("malformed file".into()));
    unsafe {
        let cfg = snippet_config_create();
        let other = snippet_config_create();
        assert!(!snippet_config_set_auto_stable_config(null_mut(), false));
        let build_code = |config: *const SnippetConfig| {
            let result = build_with_reader(config.as_ref(), null(), broken);
            let code = (*result).error_code;
            snippet_cleanup(result);
            return code;
        };
        assert_eq!(build_code(cfg), 6);
        assert!(snippet_config_set_auto_stable_config(cfg, false));
        assert_eq!(build_code(cfg), 5); // Only the missing credentials are reported.
        assert_eq!(build_code(other), 6);
        assert!(snippet_config_set_auto_stable_config(cfg, true));
        assert_eq!(build_code(cfg), 6);
        snippet_config_cleanup(cfg);
        snippet_config_cleanup(other);
    }
}

#[cfg(not(feature = "stable_config"))]
#[test]
fn no_parser_build_keeps_the_api_and_ignores_files() {
    let stable = read_defaults(
        "apm_configuration_default:\n  DD_RUM_ENABLED: false\n",
        None,
    );
    unsafe {
        assert_eq!((*stable).error_code, 0);
        assert!((*stable).is_empty);
        assert!(stable_config_get(stable, c"DD_RUM_ENABLED".as_ptr()).is_null());
        let cfg = credentials();
        assert!(!snippet_config_set_auto_stable_config(cfg, true));
        let result = snippet_config_build(cfg, stable);
        assert_eq!((*result).error_code, 0);
        assert!((*result).length > 0);
        snippet_cleanup(result);
        snippet_config_cleanup(cfg);
        stable_config_cleanup(stable);
    }
}

#[cfg(feature = "stable_config")]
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

#[cfg(feature = "stable_config")]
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
        assert!(snippet_config_set_auto_stable_config(config, false));
        let snippet = build_with_reader(config.as_ref(), stable, || panic!("unexpected read"));
        snippet_config_cleanup(config);
        assert_eq!(CStr::from_ptr(strategy), c"head_open_tag");
        stable_config_cleanup(stable);
        let text = String::from_utf8(snippet_bytes(snippet)).unwrap();
        assert!(text.contains(r#""applicationId":"stable-app""#));
        assert!(text.contains(r#""service":" custom ""#), "{text}");
        assert!(text.contains(r#""sessionSampleRate":0.0"#), "{text}");
    }
}
