RUM SDK Injector for Windows IIS
================================
A Native-Code module for IIS 7.0 and above, designed to inject the RUM Browser SDK on the fly into HTML pages.

## How it works?
[IIS module](https://learn.microsoft.com/en-us/iis/get-started/introduction-to-iis/iis-modules-overview) that
intercepts responses and injects the Datadog RUM SDK in the response body for responses that meet all conditions:
* Response code is `2xx` (but `206 Partial Content`) `4xx` or `5xx`
* HTTP Content-Type header begins with `text/html`
* HTTP `x-datadog-rum-injected` header is not present
* Body looks like an HTML document (see below)

The snippet only ever goes within `<head>`. Where is set by the `injectionStrategy` attribute of
the `datadogRum` section:

* `headCloseTag` (the default): right before the first `</head>` end tag, wherever it is in the
  body, if the document looks like HTML: an `<html>`, `<meta>` or `<head>` tag or a
  `<!DOCTYPE html>` within its first 10 KiB, comments, doctypes and whitespace not counted, so a
  license banner or blank lines at the top don't keep it out. None written in a comment, a script,
  a style or an attribute value counts. Where the browser closes the head without one, on body
  content (`<body>`, `<div>`, an `<img>` pixel…), text such as a server warning, or the end of the
  document, the snippet goes right there, which the browser still parses within the head. AMP
  documents are left alone, and the snippet never pushes a `<meta charset>` out of the first 1 KiB.
  Little is held back: a tag split across writes, and, when the injection point lies within the
  first 1 KiB with no `<meta charset>` before it, the rest of that kilobyte.
* `headOpenTag`: as early as possible. If the `<head>` tag is within the first 1 KiB, right after
  it, unless the head holds `<meta>` tags declaring the character encoding, `X-UA-Compatible` or a
  `Content-Security-Policy`: then right after the last of them, so a meta-delivered policy governs
  the snippet. Other `<meta>` tags (SEO, viewport, the tracer's `dd-trace-id`…) do not hold it
  back. Otherwise, if the document looks like HTML (as above, `<head>` aside), right after the
  first `<head>` tag that follows, or, without one, where the head closes as for `headCloseTag`.
  A `<head>` tag after body content does not count: browsers ignore it. The first 1 KiB is held back, or up to 10 KiB while the head is
  still a run of `<meta>` and `<title>` tags past it.

```xml
<datadogRum enabled="true" injectionStrategy="headOpenTag">
```

Either way, a response that does not look like an HTML document is served untouched.

Static `.html` files are injected too. IIS serves one from the file rather than from memory, so the
module reads the start of the file, 16 KiB first, then as much again as it read so far, up to 1 MiB,
and only while the injection point may still be ahead. The rest of the file is still sent from it.
The `injectStaticFiles` attribute turns this off, static files then going out untouched:

```xml
<datadogRum enabled="true" injectStaticFiles="false">
```

IIS caches static files in http.sys, the kernel cache, which serves them without the module. An
injected page cached there keeps the snippet it had for as long as it stays cached: after a change to
the `datadogRum` section, RUM turned off included, until the entry is evicted. Where that matters,
turn the kernel cache off for the site or the `<location>`, which costs every static file the
kernel-mode fast path:

```xml
<system.webServer>
  <caching enableKernelCache="false" />
</system.webServer>
```

### Compressed responses are not injected

The module cannot read a compressed body. A response that already has a `Content-Encoding` header
when the module sees it goes out untouched. IIS dynamic compression runs after the module, so it
is fine: the page is injected, then compressed. IIS may still skip compression, depending on its
settings and CPU load (for example `dynamicCompressionDisableCpuUsage`). Two other cases are not
fine.

IIS static compression serves a compressed copy of a static file to clients that accept gzip. These
clients get the page without the snippet. Turn static compression off for the site and dynamic
compression on (role service `Web-Dyn-Compression`). The page is then injected, then compressed by
dynamic compression:

```xml
<system.webServer>
  <urlCompression doStaticCompression="false" doDynamicCompression="true" />
</system.webServer>
```

With URL Rewrite + ARR as a reverse proxy, IIS forwards the client's `Accept-Encoding` header. A
backend that compresses its responses then sends compressed HTML, which goes out untouched. Turn
compression off on the backend and dynamic compression on in the proxy site, as above: the proxy
injects the snippet, then compresses the page.

If the backend must keep compression, clear `Accept-Encoding` in the existing proxy rules for the
HTML routes: add this block inside each `<rule>`, and keep its match, conditions and action. The
backend then sends uncompressed HTML and the snippet is injected, but IIS does not compress the
response to the client, even with dynamic compression on. Putting the header back with an outbound rule, as in
[dealing with 500.52 status codes](https://learn.microsoft.com/en-us/archive/blogs/friis/iis-with-url-rewrite-as-a-reverse-proxy-part-2-dealing-with-500-52-status-codes),
does not change that.

```xml
<serverVariables>
  <set name="HTTP_ACCEPT_ENCODING" value="" />
</serverVariables>
```

URL Rewrite only sets a server variable it is allowed to. Allow this one once per site:

```powershell
& "$env:windir\system32\inetsrv\appcmd.exe" set config "My Site" `
  -section:system.webServer/rewrite/allowedServerVariables "/+[name='HTTP_ACCEPT_ENCODING']" `
  /commit:apphost
```

### Stable configuration

The module also reads RUM settings from the Datadog Agent stable configuration, so RUM can be
enabled with no `datadogRum` section. It reads two files:

- `C:\ProgramData\Datadog\application_monitoring.yaml` (local)
- `C:\ProgramData\Datadog\managed\datadog-agent\stable\application_monitoring.yaml` (managed by
  Fleet Automation, wins over the local file)

```yaml
apm_configuration_default:
  DD_RUM_APPLICATION_ID: "<DATADOG_APPLICATION_ID>"
  DD_RUM_CLIENT_TOKEN: "<DATADOG_CLIENT_TOKEN>"
  DD_RUM_SITE: "<DATADOG_SITE>"
```

The supported keys are the same as for the other servers: `DD_RUM_ENABLED`,
`DD_RUM_MAJOR_VERSION`, `DD_RUM_APPLICATION_ID`, `DD_RUM_CLIENT_TOKEN`, `DD_RUM_SITE`,
`DD_RUM_SERVICE`, `DD_RUM_ENVIRONMENT`, `DD_RUM_VERSION`, `DD_RUM_SESSION_SAMPLE_RATE`,
`DD_RUM_SESSION_REPLAY_SAMPLE_RATE`, `DD_RUM_TRACK_USER_INTERACTIONS`, `DD_RUM_TRACK_RESOURCES`,
`DD_RUM_TRACK_LONG_TASKS`, `DD_RUM_DEFAULT_PRIVACY_LEVEL` and `DD_RUM_REMOTE_CONFIGURATION_ID`.
Rules match the `iis` language.

How the two sources combine:

- `DD_RUM_ENABLED: false` in stable configuration always disables RUM, even with
  `enabled="true"` in the `datadogRum` section.
- `enabled="false"` in the `datadogRum` section disables RUM for that path.
- Otherwise each `option` of the `datadogRum` section, and its `version` attribute, win over the
  matching stable configuration key.
- If the stable configuration is invalid, a path with `option` values or a `version` uses only
  them, so they must then be complete on their own. A path with neither is not injected.

Each IIS worker process reads the files once, when it starts. Recycle the application pools to
apply a change.

Sites set up by older versions of `New-Datadog-RUMConfiguration` have `version="6"` in their
`datadogRum` section, which hides `DD_RUM_MAJOR_VERSION`. Run the command again, or remove the
attribute, to let stable configuration choose the version. The command keeps any other version.

## Build/installation steps
1. Configure the project
```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release .
```

To cross-compile from a Linux host for Windows:
```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_TOOLCHAIN_FILE=../cmake/toolchain-x86_64-pc-windows-msvc.cmake .
```
2. Compile

```sh
cmake --build build -j
```

## Installation
1. On your target host, copy `injector_IIS.dll` and `injectbrowsersdk.dll` into `%windir%\System32\inetsrv`
    - both files can be found in the output directory from your build in step 2
2. Set the required system environment variables: `DD_APPLICATION_ID` and `DD_CLIENT_TOKEN`
    - the available configuration environment variables are listed in `src/ruminjector.h`
3. Open `IIS manager` > `Modules` > `Configure Native Modules` and add `injector_ISS.dll` as a module (you can give it whatever name you like)
4. Start your IIS server and inspect the resulting webpage to validate that the Datadog RUM script was injected
    - If any problems occur, for Debug builds you can check the windows event logs for details

## Upgrade steps
1. Stop the IIS server
2. Update DLL
3. Start the IIS server

## Uninstall steps
1. Stop the IIS server
2. Remove the DLLs
3. Open `%windir%\system32\inetsrv\config\applicationhost.config` and remove the module from  module the `<globalModules>` & `<modules>` sections\
4. Start the IIS server

## Installer
Native Windows installer with [WiX Toolset v3.11](https://wixtoolset.org/releases/v3.11/stable).

Build locally with Visual Studio C++ tools, CMake, Rust and WiX 3.x installed:

```powershell
.\injector_IIS\scripts\build-msi.ps1
# Optional local BUILD override; PatchVer remains a compatibility alias.
.\injector_IIS\scripts\build-msi.ps1 -BuildVer 123
```

`VERSION` holds the release version (`1.3.0`), which release-please updates in
its release PR; don't edit it by hand. The MSI ProductVersion and DLL file
version are `MAJ.MIN.BUILD.0`, where BUILD is `CI_PIPELINE_IID`, or `0` when
unset or empty. Windows Installer has no room for PATCH next to BUILD, so PATCH
only appears in the display version. Major/minor must be decimal values from 0
to 255; PATCH and BUILD must be from 0 to 65535. Invalid values fail before
building. Each new GitLab pipeline gets a greater IID, allowing upgrades within
the same release; retrying a job in the same pipeline keeps the same
ProductVersion. The build warns once the IID passes 60000: plan a bounded BUILD
counter before it exceeds 65535.

The installer display name is `MAJ.MIN.PATCH-dev.BUILD` for development builds.
CI sets `IIS_RELEASE_BUILD=1` on the release-please branch and `iis-*` tags,
which drops the suffix (`MAJ.MIN.PATCH`) without changing the numeric version.
The build checks the actual MSI ProductVersion, ProductName and DLL metadata
before publishing artifacts, and exports `injector_IIS.version` (numeric) and
`injector_IIS.release` (display) for E2E and release checks.

## Releases

Releases are cut by [release-please](https://github.com/googleapis/release-please)
from Conventional Commit PR titles (see [CONTRIBUTING.md](../CONTRIBUTING.md)).
The jobs live in [`.gitlab/release.yml`](../.gitlab/release.yml):

1. Every main push updates the release PR on
   `release-please--branches--main--components--iis`, with the next version in
   `VERSION` and the changelog in `CHANGELOG.md`.
2. That branch's pipeline builds the MSI in release mode and runs all IIS
   unit, integration and E2E tests on that tree, unsigned. **A green release
   PR means the tree is ready to release.**
3. Merging the release PR authorizes the release: main tags `iis-X.Y.Z` and
   creates a draft GitHub release.
4. The tag pipeline first checks that the tag commit is the squash merge of
   the release PR with the same tree as the PR's head (GitHub API), and that
   GitLab has a successful release branch pipeline for that head. Otherwise it
   stops: a release PR merged before its pipeline passed on its final commit,
   or while out of date with main, is never built.
   It then builds that tree in release mode and signs the DLL,
   PowerShell modules and MSI with `windows-code-signer` (CI Identity
   credentials); the build fails unless every signature is valid. It runs the
   unit and integration tests, which install the signed MSI on a Windows CI
   runner, and E2E with signature checks, against those signed artifacts.
   Only then does it publish exactly those bytes. First
   `s3://rum-auto-instrumentation/iis/X.Y.Z/x64/` is written; it is
   created once and never replaced. Then `iis/latest/x64/` moves forward,
   never back to an older release. Both are read back over the public URL.
   Last, the MSI and `SHA256SUMS` go to the GitHub release, which is then
   published.

Only that tag pipeline signs. Every other build, including the release PR's,
is unsigned, so their E2E runs skip the signature check. If a publish job fails,
retry it in the same tag pipeline: it reuses the signed artifacts, and
republishing the same bytes is a no-op.

Pull requests that change the release path also build in release mode, run
`injector_IIS/test/release_tests/test_release_scripts.sh` (the release scripts
against stubbed `aws`, `curl` and `gh`), and dry-run release-please against
the PR branch.

# Powershell Module

The provided Powershell module creates or updates the Datadog RUM configuration in an IIS site's web.config or applicationHost.config
through `New-Datadog-RUMConfiguration`. It enables automatic injection of the Datadog RUM SDK into HTML pages served by the specified IIS site or application.

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| **IISSite** | String | Yes | Specifies the Windows IIS site name for which Datadog RUM should be configured. |
| **ApplicationId** | String | Yes | RUM Application ID. Defined in the Datadog UI. |
| **ClientToken** | String | Yes | Datadog Client Token. Defined in the Datadog UI. |
| **DatadogSite** | String | No | Datadog site identifier for your organization (e.g., datadoghq.com or datadoghq.eu). |
| **SessionSampleRate** | Int32 | No | Percentage of sessions to track (between 0-100). |
| **SessionReplaySampleRate** | Int32 | No | Percentage of tracked sessions to capture (between 0-100). |
| **RemoteConfigurationId** | String | No | Remote configuration ID. Defined in the Datadog UI. |
| **Service** | String | No | Service name. |
