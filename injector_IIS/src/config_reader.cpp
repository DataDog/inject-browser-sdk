// Unless explicitly stated otherwise all files in this repository are licensed
// under the Apache 2.0 License. This product includes software developed at
// Datadog (https://www.datadoghq.com/).
//
// Copyright 2025-Present Datadog, Inc.

#include "config_reader.h"
#include "defer.h"
#include "injectbrowsersdk.h"
#include "module_context.h"
#include "telemetry.h"

#include <cassert>
#include <datadog/telemetry/telemetry.h>
#include <format>
#include <optional>
#include <rapidjson/document.h>
#include <rapidjson/stringbuffer.h>
#include <rapidjson/writer.h>
#include <sstream>
#include <string>

namespace datadog::rum {
namespace {

// The SDK reports this when neither web.config nor stable configuration configures RUM.
constexpr int no_rum_config_error = 10;

// Browser SDK major version when neither web.config nor stable configuration sets one.
constexpr int default_version = 6;

// `majorVersion` is left out when unset, so stable configuration can set it.
std::string make_json(const std::optional<int> version,
                      const std::unordered_map<std::string, std::string>& opts, Logger& logger) {
  rapidjson::Document doc;
  doc.SetObject();

  rapidjson::Document::AllocatorType& allocator = doc.GetAllocator();
  if (version) {
    doc.AddMember("majorVersion", *version, allocator);
  }

  rapidjson::Value rum(rapidjson::kObjectType);
  for (const auto& [key, value] : opts) {
    if (key == "majorVersion") {
      continue;
    }
    if (key == "sessionSampleRate" || key == "sessionReplaySampleRate") {
      try {
        rum.AddMember(rapidjson::Value(key.c_str(), allocator).Move(),
                      rapidjson::Value(std::stod(value)).Move(), allocator);
      } catch (const std::exception&) {
        logger.error(std::format("Invalid numeric value '{}' for config key '{}'", value, key));
        continue;
      }
    } else if (key == "trackResources" || key == "trackLongTasks" ||
               key == "trackUserInteractions") {
      const auto b = (value == "true");
      rum.AddMember(rapidjson::Value(key.c_str(), allocator).Move(), rapidjson::Value(b).Move(),
                    allocator);
    } else if (key == "allowedTracingUrls") {
      rapidjson::Value urlArray(rapidjson::kArrayType);
      std::stringstream ss(value);
      std::string url;

      while (std::getline(ss, url, ',')) {
        const auto start = url.find_first_not_of(" \t");
        if (start != std::string::npos) {
          const auto end = url.find_last_not_of(" \t");
          url = url.substr(start, end - start + 1);

          urlArray.PushBack(rapidjson::Value(url.c_str(), allocator).Move(), allocator);
        }
      }

      if (!urlArray.Empty()) {
        rum.AddMember(rapidjson::Value(key.c_str(), allocator).Move(), urlArray.Move(), allocator);
      }
    } else {
      rum.AddMember(rapidjson::Value(key.c_str(), allocator).Move(),
                    rapidjson::Value(value.c_str(), allocator).Move(), allocator);
    }
  }

  doc.AddMember("rum", rum, allocator);

  // Convert the document to a JSON string
  rapidjson::StringBuffer buffer;
  rapidjson::Writer<rapidjson::StringBuffer> writer(buffer);
  doc.Accept(writer);

  return buffer.GetString();
}

Snippet* make_web_config_snippet(const RumConfig& config, Logger& logger) {
  return snippet_create_from_json(
      make_json(config.version.value_or(default_version), config.sdk_options, logger).c_str());
}

bool has_web_config_values(const RumConfig& config) {
  return config.version || !config.sdk_options.empty();
}

// web.config values win over stable configuration. Without any, stable configuration is used
// alone, so the SDK can tell that nothing configures RUM.
Snippet* make_snippet(const RumConfig& config, const StableConfig* stable, Logger& logger) {
  if (stable == nullptr) {
    return make_web_config_snippet(config, logger);
  }
  if (!has_web_config_values(config)) {
    return stable_config_snippet_create(stable, nullptr);
  }
  return stable_config_snippet_create(
      stable, make_json(config.version, config.sdk_options, logger).c_str());
}

void clear_module_context(ModuleContext& ctx) {
  if (ctx.snippet != nullptr) {
    snippet_cleanup(ctx.snippet);
    ctx.snippet = nullptr;
  }
  ctx.application_id_tag.clear();
  ctx.remote_config_tag.clear();
  ctx.injection_strategy = InjectionStrategy::HeadCloseTag;
  ctx.inject_static_files = true;
}

IAppHostProperty* get_property(IAppHostElement& xmlElement, std::wstring_view name) {
  IAppHostProperty* property = nullptr;
  if (xmlElement.GetPropertyByName((BSTR)name.data(), &property) != S_OK) {
    return nullptr;
  }

  return property;
}

// Returns a VT_EMPTY variant if the COM call fails or the property has no
// value. Callers must check v.vt before accessing union members, and must
// call VariantClear on the returned VARIANT when done.
VARIANT get_property_value(IAppHostProperty& property) {
  VARIANT v;
  VariantInit(&v);
  HRESULT const hr = property.get_Value(&v);
  if (FAILED(hr)) {
    VariantClear(&v);
  }
  return v;
}

// Reads an `enum`-typed attribute, which IIS hands back as an integer. Returns `fallback` when the
// attribute is missing, of an unexpected type, or out of range: an unreadable knob must not take
// injection down, and the fallback is always the default behaviour.
template <typename Enum>
Enum read_enum_property(IAppHostElement& element, std::wstring_view name, Enum fallback,
                        int max_value, Logger& logger) {
  auto* property = get_property(element, name);
  if (property == nullptr) {
    return fallback;
  }
  const auto defer_property = defer([&] { property->Release(); });

  auto value = get_property_value(*property);
  const auto defer_value = defer([&] { VariantClear(&value); });
  if (value.vt != VT_I4 && value.vt != VT_I2) {
    if (value.vt != VT_EMPTY) {
      logger.info(std::format("Unexpected '{}' type (vt={}), using the default",
                              wstring_to_utf8(std::wstring(name)), value.vt));
    }
    return fallback;
  }

  int const raw = (value.vt == VT_I4) ? value.lVal : value.iVal;
  if (raw < 0 || raw > max_value) {
    logger.info(std::format("Out of range '{}' value ({}), using the default",
                            wstring_to_utf8(std::wstring(name)), raw));
    return fallback;
  }
  return static_cast<Enum>(raw);
}

// Reads a `bool`-typed attribute. Returns `fallback` when the attribute is missing or of an
// unexpected type, as read_enum_property does.
bool read_bool_property(IAppHostElement& element, std::wstring_view name, bool fallback,
                        Logger& logger) {
  auto* property = get_property(element, name);
  if (property == nullptr) {
    return fallback;
  }
  const auto defer_property = defer([&] { property->Release(); });

  auto value = get_property_value(*property);
  const auto defer_value = defer([&] { VariantClear(&value); });
  if (value.vt != VT_BOOL) {
    if (value.vt != VT_EMPTY) {
      logger.info(std::format("Unexpected '{}' type (vt={}), using the default",
                              wstring_to_utf8(std::wstring(name)), value.vt));
    }
    return fallback;
  }
  return value.boolVal != VARIANT_FALSE;
}

}  // namespace

std::string wstring_to_utf8(const std::wstring& wstr) {
  if (wstr.empty()) return {};
  const int size_needed =
      WideCharToMultiByte(CP_UTF8, 0, wstr.data(), (int)wstr.size(), nullptr, 0, nullptr, nullptr);
  if (size_needed <= 0) return {};
  std::string result(size_needed, 0);
  int const written = WideCharToMultiByte(CP_UTF8, 0, wstr.data(), (int)wstr.size(), result.data(),
                                          size_needed, nullptr, nullptr);
  if (written <= 0) return {};
  return result;
}

std::optional<ServerConfig> read_server_conf(const IHttpServer& server, Logger& logger) {
  ServerConfig default_config{LogLevel::Info};
  auto* admin_manager = server.GetAdminManager();

  if (admin_manager == nullptr) {
    logger.debug("Admin manager is null, using default server config");
    return default_config;
  }

  IAppHostElement* cfg_root_elem = nullptr;
  const auto res = admin_manager->GetAdminSection((BSTR)L"system.applicationHost/datadogRumServer",
                                                  (BSTR)L"MACHINE/WEBROOT/APPHOST", &cfg_root_elem);

  if (res != S_OK) {
    // Section may legitimately not exist if the user hasn't configured it.
    logger.debug("datadogRumServer section not found, using default config");
    return default_config;
  }

  const auto defer_root = defer([&] { cfg_root_elem->Release(); });

  LogLevel log_level = LogLevel::Info;
  auto* log_level_prop = get_property(*cfg_root_elem, L"logLevel");
  if (log_level_prop != nullptr) {
    const auto defer_log_level_prop = defer([&] { log_level_prop->Release(); });
    auto log_level_val = get_property_value(*log_level_prop);
    const auto defer_log_level_val = defer([&] { VariantClear(&log_level_val); });
    if (log_level_val.vt == VT_I4 || log_level_val.vt == VT_I2) {
      int const log_level_int =
          (log_level_val.vt == VT_I4) ? log_level_val.lVal : log_level_val.iVal;
      if (log_level_int <= static_cast<int>(LogLevel::Debug) &&
          log_level_int >= static_cast<int>(LogLevel::Error)) {
        log_level = static_cast<LogLevel>(log_level_int);
      }
    } else {
      logger.info(
          std::format("Unexpected logLevel type (vt={}), "
                      "using default Info level",
                      log_level_val.vt));
    }
  }

  return ServerConfig{log_level};
}

ReadConfResult read_conf(const IHttpServer& server, PCWSTR cfg_path, Logger& logger) {
  auto* admin_manager = server.GetAdminManager();
  if (admin_manager == nullptr) {
    logger.debug("Admin manager is null, cannot read RUM config");
    return ReadConfResult::error();
  }

  IAppHostElement* cfg_root_elem = nullptr;
  const auto res = admin_manager->GetAdminSection((BSTR)L"system.webServer/datadogRum",
                                                  const_cast<BSTR>(cfg_path), &cfg_root_elem);
  if (res != S_OK) {
    logger.debug(std::format("datadogRum config section not found: {}",
                             std::system_category().message(res)));
    return ReadConfResult::absent();
  }

  const auto defer_root = defer([&] { cfg_root_elem->Release(); });

  IAppHostProperty* enabled_prop = get_property(*cfg_root_elem, L"enabled");
  if (enabled_prop == nullptr) {
    // get_property conflates "attribute missing" with COM failure; treat as
    // Error so a transient failure can't silently wipe injection.
    logger.debug("Failed to read 'enabled' property");
    return ReadConfResult::error();
  }

  const auto defer_enabled_prop = defer([&] { enabled_prop->Release(); });

  auto enabled_val = get_property_value(*enabled_prop);
  const auto defer_enabled_val = defer([&] { VariantClear(&enabled_val); });
  if (enabled_val.vt != VT_BOOL) {
    logger.debug("Failed to read 'enabled' property value");
    return ReadConfResult::error();
  }
  if (!enabled_val.boolVal) {
    logger.info("RUM injection disabled for this path");
    return ReadConfResult::absent();
  }

  // The schema default, 0, means unset.
  std::optional<int> cfg_version;
  auto* version_prop = get_property(*cfg_root_elem, L"version");
  if (version_prop != nullptr) {
    const auto defer_version_prop = defer([&] { version_prop->Release(); });
    auto version_val = get_property_value(*version_prop);
    const auto defer_version_val = defer([&] { VariantClear(&version_val); });
    if (version_val.vt == VT_I4 || version_val.vt == VT_I2) {
      int const raw = (version_val.vt == VT_I4) ? version_val.lVal : version_val.iVal;
      if (raw != 0) {
        cfg_version = raw;
      }
    } else if (version_val.vt != VT_EMPTY) {
      logger.info(std::format("Unexpected version type (vt={}), leaving the version unset",
                              version_val.vt));
    }
  }

  auto const injection_strategy =
      read_enum_property(*cfg_root_elem, L"injectionStrategy", InjectionStrategy::HeadCloseTag,
                         static_cast<int>(InjectionStrategy::HeadOpenTag), logger);
  bool const inject_static_files =
      read_bool_property(*cfg_root_elem, L"injectStaticFiles", true, logger);

  // Iterate on the SDK configuration
  std::unordered_map<std::string, std::string> rum_sdk_opts;

  IAppHostElementCollection* col = nullptr;
  HRESULT const hr_col = cfg_root_elem->get_Collection(&col);
  if (FAILED(hr_col)) {
    logger.error(std::format("Failed to read SDK options collection: {}",
                             std::system_category().message(hr_col)));
    return ReadConfResult::error();
  }
  if (col != nullptr) {
    const auto defer_col = defer([&] { col->Release(); });

    DWORD n_elem = 0;
    HRESULT const hr_count = col->get_Count(&n_elem);
    if (FAILED(hr_count)) {
      logger.error(std::format("Failed to read SDK option count: {}",
                               std::system_category().message(hr_count)));
      return ReadConfResult::error();
    }

    VARIANT item_idx;
    item_idx.vt = VT_UI4;

    for (DWORD i = 0; i < n_elem; ++i) {
      item_idx.ulVal = i;

      IAppHostElement* option_element = nullptr;
      HRESULT const hr_item = col->get_Item(item_idx, &option_element);
      if (FAILED(hr_item) || option_element == nullptr) {
        logger.debug(
            std::format("Skipping config option at index {}: "
                        "failed to read element",
                        i));
        continue;
      }

      const auto option_element_guard = defer([&] { option_element->Release(); });

      auto* name_property = get_property(*option_element, L"name");
      if (name_property == nullptr) {
        logger.debug(
            std::format("Skipping config option at index {}: "
                        "missing 'name' attribute",
                        i));
        continue;
      }
      const auto defer_name_property = defer([&] { name_property->Release(); });
      auto name_val = get_property_value(*name_property);
      const auto defer_name_val = defer([&] { VariantClear(&name_val); });
      if (name_val.vt != VT_BSTR || name_val.bstrVal == nullptr) {
        logger.debug(
            std::format("Skipping config option at index {}: "
                        "'name' is not a string",
                        i));
        continue;
      }
      std::string opt_name = wstring_to_utf8(std::wstring(name_val.bstrVal));

      auto* value_property = get_property(*option_element, L"value");
      if (value_property == nullptr) {
        logger.debug(
            std::format("Skipping config option '{}': "
                        "missing 'value' attribute",
                        opt_name));
        continue;
      }
      const auto defer_value_property = defer([&] { value_property->Release(); });
      auto val_val = get_property_value(*value_property);
      const auto defer_val_val = defer([&] { VariantClear(&val_val); });
      if (val_val.vt != VT_BSTR || val_val.bstrVal == nullptr) {
        logger.debug(
            std::format("Skipping config option '{}': "
                        "'value' is not a string",
                        opt_name));
        continue;
      }
      std::string opt_value = wstring_to_utf8(std::wstring(val_val.bstrVal));

      rum_sdk_opts.emplace(std::move(opt_name), std::move(opt_value));
    }
  }

  return ReadConfResult::ok(
      RumConfig{cfg_version, std::move(rum_sdk_opts), injection_strategy, inject_static_files});
}

void update_module_context(ModuleContext& ctx, const IHttpServer& server, PCWSTR config_path,
                           Logger& logger) {
  auto result = read_conf(server, config_path, logger);
  if (result.status == ReadConfStatus::Error) {
    logger.info("Keeping existing config after transient read error");
    return;
  }
  if (result.status == ReadConfStatus::Absent) {
    clear_module_context(ctx);
    return;
  }

  if (!result.config) {
    // ReadConfResult::ok is the only way to get here, and it always carries a config.
    logger.error("Config read reported success without a config; keeping previous config");
    return;
  }
  auto& config = *result.config;

  const auto count_invalid = [&](std::string error_tag) {
    datadog::telemetry::counter::increment(
        telemetry::config_invalid,
        telemetry::build_tags(std::move(error_tag), ctx.application_id_tag, ctx.remote_config_tag));
  };

  Snippet* snippet = make_snippet(config, ctx.stable_config, logger);
  // Ignore invalid stable configuration: it must not take down a site web.config configures.
  if (ctx.stable_config != nullptr && snippet != nullptr && snippet->error_code != 0 &&
      snippet->error_code != no_rum_config_error) {
    const auto drop_stable_config_snippet = [&] {
      logger.error(
          std::format("Ignoring stable configuration for this path: {}", snippet->error_message));
      count_invalid(std::format("error_code:{}", snippet->error_code));
      snippet_cleanup(snippet);
    };
    if (!has_web_config_values(config)) {
      drop_stable_config_snippet();
      clear_module_context(ctx);
      return;
    }
    Snippet* web_config_snippet = make_web_config_snippet(config, logger);
    if (web_config_snippet != nullptr && web_config_snippet->error_code == 0) {
      drop_stable_config_snippet();
      snippet = web_config_snippet;
    } else {
      // web.config is invalid itself: the merged error is reported below.
      snippet_cleanup(web_config_snippet);
    }
  }

  // On failure, preserve the existing snippet/tags. Operators prefer continued injection with the
  // last-known-good config over going dark on a broken deploy; the next valid reload replaces it.
  const auto report_invalid = [&](std::string error_tag, const std::string& message) {
    logger.error(message + "; keeping previous config");
    count_invalid(std::move(error_tag));
  };

  if (snippet == nullptr) {
    report_invalid("error_code:alloc", "Failed to create RUM snippet");
    return;
  }
  if (snippet->error_code == no_rum_config_error) {
    logger.debug("No RUM configuration for this path");
    snippet_cleanup(snippet);
    clear_module_context(ctx);
    return;
  }
  if (snippet->error_code != 0) {
    report_invalid(std::format("error_code:{}", snippet->error_code),
                   std::format("Failed to create RUM snippet: {}", snippet->error_message));
    snippet_cleanup(snippet);
    return;
  }
  if (snippet->rum_enabled == RUM_ENABLED_FALSE) {
    logger.info("RUM injection disabled by stable configuration");
    snippet_cleanup(snippet);
    clear_module_context(ctx);
    return;
  }

  logger.info("Configuration validated");
  if (ctx.snippet != nullptr) {
    snippet_cleanup(ctx.snippet);
  }
  ctx.snippet = snippet;

  // Only updated alongside the snippet: on a failed read the previous setting stays in force, for
  // the same reason the previous snippet does.
  ctx.injection_strategy = config.injection_strategy;
  ctx.inject_static_files = config.inject_static_files;

  // A snippet built from web.config alone does not report the ids: read the options then.
  ctx.application_id_tag.clear();
  if (snippet->application_id != nullptr) {
    ctx.application_id_tag = std::format("application_id:{}", snippet->application_id);
  } else if (const auto appIdIt = config.sdk_options.find("applicationId");
             appIdIt != config.sdk_options.end()) {
    ctx.application_id_tag = std::format("application_id:{}", appIdIt->second);
  }

  auto rcUsed = snippet->remote_configuration_id != nullptr ||
                config.sdk_options.count("remoteConfigurationId") > 0;
  ctx.remote_config_tag = std::format("remote_config_used:{}", rcUsed);
}

}  // namespace datadog::rum
