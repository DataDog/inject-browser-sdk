IIS injector OCI package
========================

`datadog-apm-library-iis-rum` delivers the IIS RUM injector through fleet
automation, so it can be installed and updated by remote configuration instead of
by hand-releasing an MSI. It is additive: the MSI keeps working unchanged.

## Building and publishing

The package is built by libdatadog-build one-pipeline, in a child pipeline
(`.gitlab/oci-package.yml`) that `injector_IIS_oci` starts after
`injector_IIS_build` and the IIS tests.

- `.gitlab/prepare-oci-package.sh` stages the files that `injector_IIS_build`
  produced. It never builds or signs anything: the Linux packaging job cannot sign.
- Only `iis-X.Y.Z` tag pipelines sign. There, `iis.package` signs the DLL, the
  MSI and the PowerShell scripts, and fails the build unless every signature is
  valid (`scripts/Assert-IISSignature.ps1`).
- Package version: `X.Y.Z` only on signed `iis-X.Y.Z` tags. Every other
  build, including the unsigned release-please branch, gets
  `X.Y.Z-dev.<pipeline IID>`.
- Every pipeline that builds the IIS injector pushes the package to the internal
  registry (`oci-internal-publish`).
- Promotion to staging and production goes through `agent-release-management`
  (`promote-oci-to-*`). Those jobs only exist on `iis-X.Y.Z` tag pipelines, so
  an unsigned package is never promoted. `promote-oci-to-prod` runs
  automatically once the IIS tests passed; staging and prod-beta are manual.
- The libdatadog-build update campaign keeps `.gitlab/one-pipeline.locked.yml`
  up to date.

The public name is `oci://install.datadoghq.com/apm-library-iis-rum-package:<version>`.
It only resolves after a promotion succeeds.

Release references:

- [OCI Package lifecycle](https://datadoghq.atlassian.net/wiki/spaces/FAU/pages/3838182370)
- [Packaging workflow](https://datadoghq.atlassian.net/wiki/spaces/INJ/pages/6759383988)
- [Promote Agent packages](https://datadoghq.atlassian.net/wiki/pages/viewpage.action?pageId=6948160699)

## Layer layout

```
datadog-apm-library-iis-rum/<version>/
  library/injector_IIS.dll                      the native IIS module
  installer/RUMTools.ps1                        Fleet hooks, MSI custom actions
  modules/Datadog.RUM/Datadog.RUM.psm1          folder name must equal the module
  modules/Datadog.RUM/Datadog.RUM.psd1            name for Import-Module to work
  schema/RUM_schema.xml                         -> %SystemRoot%\System32\inetsrv\config\schema
```

`library/` + `installer/` mirrors `datadog-apm-library-dotnet`'s on-disk layout.
`RUM_schema.xml` is the one unsigned file: it is neither a PE nor a PowerShell
script, so there is nothing to attach a signature block to.

## Installing it today

```
DD_REMOTE_UPDATES=true
DD_APM_INSTRUMENTATION_ENABLED=iis
DD_APM_INSTRUMENTATION_LIBRARIES=iis-rum:<version>
```

The package is pre-registered in `pkg/fleet/installer/default_packages.go`
(`released: false`, `releasedWithRemoteUpdates: true`, condition
`apmLanguageExplicitlyEnabled`), and is in `ExplicitOnlyApmLibraries`, so `all`
will not pull it.

## Agent-side hooks

`installer/RUMTools.ps1` provides the two functions the datadog-agent Fleet hooks
call. `<dir>` is the concrete version directory, symlink resolved:

```
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$ErrorActionPreference = 'Stop'; . '<dir>\installer\RUMTools.ps1'; Install-Datadog-RUMModule -PackagePath '<dir>'"
```

and the same with `Uninstall-Datadog-RUMModule`. An error exits non-zero,
which fails the hook and the operation.

`Install-Datadog-RUMModule` is idempotent and does what the MSI does
(`injector_IIS_installer/Product.wxs`):

1. Copies `schema/RUM_schema.xml` to `%SystemRoot%\System32\inetsrv\config\schema`.
2. Creates the `Datadog-RUM-Instrumentation` event source, pointing at
   `%SystemRoot%\System32\eventcreate.exe`. Processes that read the event log
   keep the message file open, so it cannot be a file of the package.
3. In one commit to `applicationHost.config`: declares `system.webServer/datadogRum`
   (`overrideModeDefault="Allow"`) and `system.applicationHost/datadogRumServer`
   (`AppHostOnly`, `Deny`), and registers `DDRumModule` with
   `preCondition="bitness64"`, the same entries as `appcmd install module`.
   If `DDRumModule` already points into this package, only its image changes.

Running it with another version directory switches IIS to that version. IIS
recycles the worker processes when `globalModules` changes, so no step needs
`iisreset`. The hooks are `postInstall`, `preRemove` (does nothing on upgrade),
`postStartExperiment` (install with the experiment directory) and
`preStopExperiment` (install with the stable directory). `postPromoteExperiment`
has nothing to do: the module already points at the experiment directory.

On an idle pool, a request sent in the first seconds after the first install
may get a 500.0 "Module DDRumModule could not be found" from the old worker.
Later requests are served.

On upgrade, the installer removes old version directories before it runs the
new version's `postInstall`. The old DLL is still loaded then, and
`applicationHost.config` still points at it. So an agent `AsyncPreRemoveHook`
keeps a version directory while `applicationHost.config` references its DLL,
and a later cleanup deletes it.

`Uninstall-Datadog-RUMModule` unregisters `DDRumModule`, removes the
`datadogRumServer` element and the event source. The installer deletes the
package directory right after, so it then waits, up to 120 seconds, until no
worker process loads the DLL. On timeout it warns and succeeds: the delete
then fails, and running the remove again finishes it. It keeps:

- the schema and both section declarations. Without them, IIS returns 500.19
  for every site that still has a `datadogRum` section.
- the `datadogRum` section of each site. Unlike the MSI, which strips it, this
  keeps the customer configuration for a later reinstall. It does nothing once
  the module is gone.

Both functions do nothing when IIS is not installed (no `appcmd.exe`).
`Install-Datadog-RUMModule` then warns: reinstall the package after installing
IIS. If IIS is there but `Microsoft.Web.Administration` does not load, both
fail.

The MSI and the package cannot both own `DDRumModule`. When it is registered
from outside the package root (`datadog-apm-library-iis-rum\`), install fails
and asks to uninstall the MSI first, which also removes the RUM configuration of
every site. Uninstall then changes nothing.

`test/fleet_tests/Test-FleetPackage.ps1` tests the PowerShell side in the GitHub
`iis` workflow. The agent hooks are tested in datadog-agent.

### Other agent-side gaps

- **No `apmPackageDefaultVersions` pin** for `iis-rum`, so an opted-in customer
  without an explicit version gets `latest`.
- The hooks need an `iis` release that contains these functions.

### File permissions on application_monitoring.yaml

The IIS worker process runs as the application pool identity, not as
`ddagentuser`, so it must be able to read
`C:\ProgramData\Datadog\application_monitoring.yaml`. Since Agent 7.82
([datadog-agent#52580](https://github.com/DataDog/datadog-agent/pull/52580)),
the agent grants Everyone read on this file whenever it writes it. A file
created by hand needs the same grant, or the module logs `Access is denied` and
ignores stable configuration.
