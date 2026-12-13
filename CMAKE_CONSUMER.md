# CMake Consumer Guide

Consume `inject-browser-sdk-ffi` from your CMake project via `FetchContent`.
The FFI crate is built in **no_std** mode by default.

**Requires:** CMake 3.22+, Rust toolchain, `cbindgen`

## Usage

Copy-paste into your `CMakeLists.txt`:

```cmake
include(FetchContent)

FetchContent_Declare(
  InjectBrowserSDK
  GIT_REPOSITORY https://github.com/DataDog/inject-browser-sdk.git
  GIT_TAG        main
)
FetchContent_MakeAvailable(InjectBrowserSDK)

target_link_libraries(my_target PRIVATE inject_browser_sdk_ffi)
```

You get `inject_browser_sdk_ffi` (static lib), `InjectBrowserSDK::ffi` (alias), and `injectbrowsersdk.h` (auto-generated header).

If your project already loads Corrosion, just make sure it's loaded **before** the `FetchContent_MakeAvailable(InjectBrowserSDK)` call — the wrapper will reuse it.

## Options

Set before `FetchContent_MakeAvailable`:

| Variable | Default | Description |
|---|---|---|
| `INJECT_BROWSER_SDK_CORROSION_VERSION` | `v0.5` | Corrosion git tag (skipped if consumer provides Corrosion) |
| `INJECT_BROWSER_SDK_CRATE_TYPES` | `staticlib` | Crate type(s) for `corrosion_import_crate` |
| `INJECT_BROWSER_SDK_CBINDGEN` | `ON` | Generate `injectbrowsersdk.h` |
| `INJECT_BROWSER_SDK_NO_DEFAULT_FEATURES` | `ON` | no_std mode. Set `OFF` for std. |
| `INJECT_BROWSER_SDK_STABLE_CONFIG` | `ON` | Include the local and Fleet stable configuration reader. |

## Stable configuration

By default, `snippet_config_build(settings, NULL)` reads the local and Fleet
`application_monitoring.yaml` files for the `browser-sdk` language. Settings
supplied by the host take precedence. To read once per worker, pass a handle
from `stable_config_read` or `stable_config_read_with_paths` as the second
argument. A supplied handle always takes precedence over automatic reads.

To use only the host settings, turn off automatic reads on that handle before
building. This also skips any opt-out in the files.

```c
SnippetConfig *settings = snippet_config_create();
snippet_config_set_auto_stable_config(settings, false);
if (snippet_config_set_string(settings, "applicationId", app_id) &&
    snippet_config_set_string(settings, "clientToken", token)) {
    Snippet *snippet = snippet_config_build(settings, NULL);
    if (!snippet->error_code && snippet->rum_enabled != RUM_ENABLED_FALSE) {
        // Use the snippet here.
    }
    snippet_cleanup(snippet);
}
snippet_config_cleanup(settings);
```

To remove the file reader and YAML parser from a build, configure CMake with
`-DINJECT_BROWSER_SDK_STABLE_CONFIG=OFF`. For Cargo, omit the default
`stable_config` feature, for example with
`cargo build -p inject-browser-sdk-ffi --no-default-features --features std,support_gov_domain`.
The C API stays available. Reads return empty defaults and enabling automatic
reads at runtime returns `false`. The JSON-only `snippet_create_from_json`
entry point always uses only its argument.
