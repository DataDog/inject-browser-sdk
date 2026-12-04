# Unless explicitly stated otherwise all files in this repository are licensed
# under the Apache 2.0 License. This product includes software developed at
# Datadog (https://www.datadoghq.com/).
#
# Copyright 2026-Present Datadog, Inc.

# Checks the `enabled` and `version` attributes New-Datadog-RUMConfiguration leaves on a site.
# Needs IIS with the datadogRum schema and section declarations (the MSI installs them).

$ErrorActionPreference = "Stop"

Import-Module WebAdministration
Import-Module (Join-Path $PSScriptRoot "..\..\resources\modules\Datadog.RUM.psm1") -Force

$siteName = "SitePsm1Test"
$sitePath = "C:\$siteName"
$psPath = "MACHINE/WEBROOT/APPHOST/$siteName"
$section = "system.webServer/datadogRum"
$failures = 0

function Get-Attribute([string]$Name) {
  (Get-WebConfigurationProperty -PSPath $psPath -Filter $section -Name $Name).Value
}

function Assert-Equal($Expected, $Actual, [string]$What) {
  if ($Expected -eq $Actual) {
    Write-Host "PASS: $What"
  } else {
    Write-Host "FAIL: $What, expected '$Expected', got '$Actual'"
    $script:failures++
  }
}

# Removes the section from the site web.config and from its applicationHost.config location.
# Nothing to remove is not an error.
function Reset-Site {
  try {
    Clear-WebConfiguration -PSPath "MACHINE/WEBROOT/APPHOST" -Location $siteName -Filter $section
  } catch {}
  try { Clear-WebConfiguration -PSPath $psPath -Filter $section } catch {}
}

function Invoke-NewRUMConfiguration([int]$SessionSampleRate = 100) {
  New-Datadog-RUMConfiguration -IISSite $siteName -ApplicationId "app" -ClientToken "token" `
    -SessionSampleRate $SessionSampleRate -WarningAction SilentlyContinue -ErrorAction Stop
}

New-Item -ItemType Directory -Force -Path $sitePath | Out-Null
New-Website -Name $siteName -Port 8089 -PhysicalPath $sitePath | Out-Null
try {
  Reset-Site
  Invoke-NewRUMConfiguration
  Assert-Equal $true (Get-Attribute "enabled") "new site: enabled"
  Assert-Equal 0 (Get-Attribute "version") "new site: version unset"
  $appId = Get-WebConfigurationProperty -PSPath $psPath -Filter "$section/option[@name='applicationId']" -Name "value"
  Assert-Equal "app" $appId.Value "new site: applicationId option"

  Reset-Site
  Set-WebConfigurationProperty -PSPath $psPath -Filter $section -Name "version" -Value 6
  Invoke-NewRUMConfiguration
  Assert-Equal 0 (Get-Attribute "version") "version 6: cleared"

  Reset-Site
  Set-WebConfigurationProperty -PSPath $psPath -Filter $section -Name "version" -Value 5
  Invoke-NewRUMConfiguration
  Assert-Equal 5 (Get-Attribute "version") "version 5: kept"

  Reset-Site
  Set-WebConfigurationProperty -PSPath "MACHINE/WEBROOT/APPHOST" -Location $siteName -Filter $section -Name "version" -Value 6
  Invoke-NewRUMConfiguration
  Assert-Equal 6 (Get-Attribute "version") "version 6 inherited from applicationHost.config: unchanged"

  Reset-Site
  Set-WebConfigurationProperty -PSPath $psPath -Filter $section -Name "enabled" -Value $false
  Invoke-NewRUMConfiguration
  Assert-Equal $true (Get-Attribute "enabled") "enabled false: enabled again"

  Reset-Site
  Set-WebConfigurationProperty -PSPath "MACHINE/WEBROOT/APPHOST" -Location $siteName -Filter $section -Name "enabled" -Value $false
  Invoke-NewRUMConfiguration
  Assert-Equal $true (Get-Attribute "enabled") "enabled false inherited from applicationHost.config: enabled again"

  Reset-Site
  Invoke-NewRUMConfiguration -SessionSampleRate 100
  Invoke-NewRUMConfiguration -SessionSampleRate 50
  $rates = @(Get-WebConfiguration -PSPath $psPath -Filter "$section/option[@name='sessionSampleRate']")
  Assert-Equal 1 $rates.Count "second run: one sessionSampleRate option"
  Assert-Equal "50" $rates[0].value "second run: sessionSampleRate updated"
} finally {
  Reset-Site
  Remove-Website -Name $siteName
  Remove-Item -Recurse -Force $sitePath
}

if ($failures -ne 0) {
  Write-Host "$failures check(s) failed"
  exit 1
}
Write-Host "All checks passed"
