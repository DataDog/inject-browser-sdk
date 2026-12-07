# Unless explicitly stated otherwise all files in this repository are licensed
# under the Apache 2.0 License. This product includes software developed at
# Datadog (https://www.datadoghq.com/).
#
# Copyright 2025-Present Datadog, Inc.

# Tests the Fleet hooks of RUMTools.ps1 on a fake Fleet package.
# Runs in the IIS test container, with the repository at C:\inject-browser-sdk.

$ErrorActionPreference = "Stop"
Import-Module WebAdministration
. "C:\inject-browser-sdk\injector_IIS\resources\RUMTools.ps1"

$repo = "C:\inject-browser-sdk"
$packages = "C:\ProgramData\Datadog\Installer\packages\datadog-apm-library-iis-rum"
$inetsrv = "$env:SystemRoot\System32\inetsrv"
$appcmd = "$inetsrv\appcmd.exe"
$appHostConfig = "$inetsrv\config\applicationHost.config"
$schema = "$inetsrv\config\schema\RUM_schema.xml"
$eventSource = "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Datadog-RUM-Instrumentation"

function Assert($Condition, $Message) {
    if (-not $Condition) {
        throw "FAILED: $Message"
    }
    Write-Host "ok: $Message"
}

function Wait-Until($Message, [scriptblock]$Condition, $TimeoutSec = 60) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastError = $null
    while ($true) {
        try {
            if (& $Condition) {
                Write-Host "ok: $Message"
                return
            }
        } catch {
            $lastError = $_
        }
        if ((Get-Date) -gt $deadline) {
            throw "FAILED: $Message (timed out, last error: $lastError)"
        }
        Start-Sleep -Seconds 1
    }
}

function New-PackageVersion($Version) {
    $dir = Join-Path $packages $Version
    foreach ($sub in "library", "installer", "modules\Datadog.RUM", "schema") {
        New-Item -ItemType Directory -Force -Path (Join-Path $dir $sub) | Out-Null
    }
    Copy-Item "$repo\injector_IIS\build\iis_injector.dll" "$dir\library\injector_IIS.dll"
    Copy-Item "$repo\injector_IIS\resources\RUMTools.ps1" "$dir\installer\"
    Copy-Item "$repo\injector_IIS\resources\modules\Datadog.RUM.psm1", "$repo\injector_IIS\resources\modules\Datadog.RUM.psd1" "$dir\modules\Datadog.RUM\"
    Copy-Item "$repo\injector_IIS\resources\RUM_schema.xml" "$dir\schema\"
    Set-Content -Path "$dir\version" -Value $Version
    return $dir
}

# Same command line as the Datadog Agent Fleet hooks. Returns the exit code and
# keeps the output, stderr included, in $script:hookOutput.
function Invoke-Hook($Function, $Dir) {
    $command = '$ErrorActionPreference = ''Stop''; . ''{0}\installer\RUMTools.ps1''; {1} -PackagePath ''{0}''' -f $Dir, $Function
    $ErrorActionPreference = "Continue"
    $script:hookOutput = (& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $exitCode = $LASTEXITCODE
    Write-Host $script:hookOutput
    return $exitCode
}

function New-TestSite($Name, $Port) {
    Copy-Item "$repo\tests\integration_tests\static" "C:\$Name" -Recurse
    New-IISSite -Name $Name -BindingInformation "*:${Port}:" -PhysicalPath "C:\$Name"
    # A page cached by IIS is served without the module.
    Set-WebConfigurationProperty -PSPath "MACHINE/WEBROOT/APPHOST" -Location $Name -Filter "system.webServer/caching" -Name "enabled" -Value $false
    Set-WebConfigurationProperty -PSPath "MACHINE/WEBROOT/APPHOST" -Location $Name -Filter "system.webServer/caching" -Name "enableKernelCache" -Value $false
}

# Throws unless the response is 200.
function Test-Injected($Port) {
    $response = Invoke-WebRequest -UseBasicParsing -Uri "http://localhost:$Port/index.html?r=$([guid]::NewGuid())"
    if ($response.StatusCode -ne 200) {
        throw "status $($response.StatusCode)"
    }
    $header = $response.Headers.Keys | Where-Object { $_ -eq "x-datadog-rum-injected" }
    return [bool]$header -and $response.Content.Contains("datadog-rum")
}

function Get-AppHost {
    return [xml](Get-Content -Raw $appHostConfig)
}

function Get-ModuleNodes($Xml, $Section) {
    return ,@($Xml.SelectNodes("//$Section/add[@name='DDRumModule']"))
}

# Where an entry is and its attributes, without the image.
function Get-NodeShape($Node) {
    $path = @()
    for ($parent = $Node.ParentNode; $parent -is [System.Xml.XmlElement]; $parent = $parent.ParentNode) {
        $tag = $parent.Name
        if ($tag -eq "location") {
            $tag += "[@path='$($parent.GetAttribute("path"))']"
        }
        $path = @($tag) + $path
    }
    $attributes = $Node.Attributes | Where-Object { $_.Name -ne "image" } | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }
    return ($path -join "/") + " " + ($attributes -join " ")
}

# Fleet deletes old version directories, so no worker may keep the DLL open.
function Test-Unlocked($Path) {
    try {
        [System.IO.File]::Open($Path, "Open", "ReadWrite", "None").Dispose()
        return $true
    } catch {
        return $false
    }
}

function Wait-Loaded($Port, $Dll) {
    Wait-Until "w3wp loads only $Dll" {
        Test-Injected $Port | Out-Null
        $images = @(Get-Datadog-RUMLoadedImages)
        $images.Count -gt 0 -and -not ($images | Where-Object { $_ -ne $Dll })
    }
}

function Assert-Registered($Dir) {
    $dll = "$Dir\library\injector_IIS.dll"
    $xml = Get-AppHost
    $global = Get-ModuleNodes $xml "globalModules"
    Assert ($global.Count -eq 1) "globalModules has one DDRumModule"
    Assert ($global[0].image -eq $dll) "globalModules image is $dll"
    Assert ($global[0].preCondition -eq "bitness64") "globalModules preCondition is bitness64"
    Assert ((Get-ModuleNodes $xml "modules").Count -eq 1) "modules has one DDRumModule"

    $rum = @($xml.SelectNodes("/configuration/configSections/sectionGroup[@name='system.webServer']/section[@name='datadogRum']"))
    Assert ($rum.Count -eq 1 -and $rum[0].overrideModeDefault -eq "Allow") "datadogRum declared once, overrideModeDefault Allow"
    $server = @($xml.SelectNodes("/configuration/configSections/sectionGroup[@name='system.applicationHost']/section[@name='datadogRumServer']"))
    Assert ($server.Count -eq 1 -and $server[0].allowDefinition -eq "AppHostOnly" -and $server[0].overrideModeDefault -eq "Deny") "datadogRumServer declared once, AppHostOnly, Deny"

    Assert (Test-Path $schema) "schema installed"
    $key = Get-Item $eventSource
    $messageFile = '%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\EventLogMessages.dll'
    Assert ($key.GetValue("EventMessageFile", $null, "DoNotExpandEnvironmentNames") -eq $messageFile -and $key.GetValueKind("EventMessageFile") -eq "ExpandString") "event source points at $messageFile"
    Assert ($key.GetValue("TypesSupported") -eq 7 -and $key.GetValueKind("TypesSupported") -eq "DWord") "event source TypesSupported is 7"
}

try {
    Write-Host "== Setup"
    $v1 = New-PackageVersion "1.0.0"
    $v2 = New-PackageVersion "2.0.0"
    $v1Dll = "$v1\library\injector_IIS.dll"
    $v2Dll = "$v2\library\injector_IIS.dll"
    New-TestSite "FleetRumOn" 8180
    New-TestSite "FleetRumOff" 8181
    # Start the worker before the install: no step below may need iisreset.
    Assert (-not (Test-Injected 8180)) "FleetRumOn served before install"
    Assert (-not (Test-Injected 8181)) "FleetRumOff served before install"

    $ErrorActionPreference = "Continue"
    & powershell.exe -NoProfile -NonInteractive -Command ". '$v1\installer\RUMTools.ps1'; if (Get-Module WebAdministration) { exit 2 }"
    $ErrorActionPreference = "Stop"
    Assert ($LASTEXITCODE -eq 0) "dot-sourcing RUMTools.ps1 does not import WebAdministration"

    Write-Host "== Install twice"
    Assert ((Invoke-Hook "Install-Datadog-RUMModule" $v1) -eq 0) "first install succeeds"
    Assert ((Invoke-Hook "Install-Datadog-RUMModule" $v1) -eq 0) "second install succeeds"
    Assert-Registered $v1
    $xml = Get-AppHost
    $fleetShapes = @((Get-NodeShape (Get-ModuleNodes $xml "globalModules")[0]), (Get-NodeShape (Get-ModuleNodes $xml "modules")[0]))

    Write-Host "== Configure a site"
    Import-Module "$v1\modules\Datadog.RUM"
    New-Datadog-RUMConfiguration -IISSite "FleetRumOn" -ApplicationId "foo" -ClientToken "bar"
    & $appcmd set config -section:system.applicationHost/datadogRumServer /logLevel:debug /commit:apphost | Out-Host
    Assert ($LASTEXITCODE -eq 0) "datadogRumServer set"
    Wait-Until "FleetRumOn injected without iisreset" { Test-Injected 8180 }
    Assert (-not (Test-Injected 8181)) "FleetRumOff not injected"
    Wait-Loaded 8180 $v1Dll

    Write-Host "== Upgrade to 2.0.0"
    Assert ((Invoke-Hook "Install-Datadog-RUMModule" $v2) -eq 0) "install 2.0.0 succeeds"
    Assert-Registered $v2
    Wait-Loaded 8180 $v2Dll
    Assert (Test-Injected 8180) "FleetRumOn injected by 2.0.0"
    Wait-Until "1.0.0 DLL not locked" { Test-Unlocked $v1Dll }

    Write-Host "== Roll back to 1.0.0"
    Assert ((Invoke-Hook "Install-Datadog-RUMModule" $v1) -eq 0) "install 1.0.0 succeeds"
    Assert-Registered $v1
    Wait-Loaded 8180 $v1Dll
    Assert (Test-Injected 8180) "FleetRumOn injected by 1.0.0"

    # Rendering an event keeps the message file open in this process until it exits.
    # The DLL lock checks below then fail if the message file is the package DLL.
    Write-Host "== Render a RUM event"
    $rumEvent = Get-WinEvent -FilterHashtable @{LogName = "Application"; ProviderName = "Datadog-RUM-Instrumentation"} -MaxEvents 1
    Assert ($rumEvent.Message) "RUM event text renders: $($rumEvent.Message)"

    Write-Host "== Uninstall twice"
    Assert ((Invoke-Hook "Uninstall-Datadog-RUMModule" $v1) -eq 0) "first uninstall succeeds"
    Assert (@(Get-Datadog-RUMLoadedImages).Count -eq 0) "no w3wp loads the DLL when uninstall returns"
    Assert (Test-Unlocked $v1Dll) "1.0.0 DLL not locked when uninstall returns"
    Assert ((Invoke-Hook "Uninstall-Datadog-RUMModule" $v1) -eq 0) "second uninstall succeeds"
    $xml = Get-AppHost
    Assert ((Get-ModuleNodes $xml "globalModules").Count -eq 0) "DDRumModule gone from globalModules"
    Assert ((Get-ModuleNodes $xml "modules").Count -eq 0) "DDRumModule gone from modules"
    Assert (-not $xml.SelectSingleNode("/configuration/system.applicationHost/datadogRumServer")) "datadogRumServer element removed"
    Assert ($xml.SelectSingleNode("/configuration/configSections/sectionGroup[@name='system.webServer']/section[@name='datadogRum']")) "datadogRum declaration kept"
    Assert ($xml.SelectSingleNode("/configuration/configSections/sectionGroup[@name='system.applicationHost']/section[@name='datadogRumServer']")) "datadogRumServer declaration kept"
    Assert (Test-Path $schema) "schema kept"
    Assert (-not (Test-Path $eventSource)) "event source removed"
    Assert (Get-WebConfiguration -PSPath "MACHINE/WEBROOT/APPHOST/FleetRumOn" -Filter "system.webServer/datadogRum/option") "FleetRumOn datadogRum section kept"
    Wait-Until "FleetRumOn returns 200 and is not injected" { -not (Test-Injected 8180) }

    Write-Host "== Module registered by the MSI"
    New-Item -ItemType Directory -Force -Path "C:\MsiRum" | Out-Null
    Copy-Item $v1Dll "C:\MsiRum\injector_IIS.dll"
    & $appcmd install module /name:DDRumModule /image:C:\MsiRum\injector_IIS.dll /precondition:bitness64 | Out-Host
    Assert ($LASTEXITCODE -eq 0) "appcmd install module succeeds"
    $xml = Get-AppHost
    $appcmdShapes = @((Get-NodeShape (Get-ModuleNodes $xml "globalModules")[0]), (Get-NodeShape (Get-ModuleNodes $xml "modules")[0]))
    Write-Host "Install-Datadog-RUMModule: $($fleetShapes -join ' | ')"
    Write-Host "appcmd install module:     $($appcmdShapes -join ' | ')"
    Assert (($fleetShapes -join "|") -eq ($appcmdShapes -join "|")) "Install-Datadog-RUMModule writes the same entries as appcmd"
    Assert ((Invoke-Hook "Install-Datadog-RUMModule" $v2) -ne 0) "install fails when the MSI owns DDRumModule"
    # The console wraps long lines.
    Assert (($script:hookOutput -replace "\s", "").Contains("UninstalltheMSIfirst")) "install failure shows the error message"
    Assert ((Get-ModuleNodes (Get-AppHost) "globalModules")[0].image -eq "C:\MsiRum\injector_IIS.dll") "MSI module image unchanged after install"
    Assert ((Invoke-Hook "Uninstall-Datadog-RUMModule" $v2) -eq 0) "uninstall succeeds when the MSI owns DDRumModule"
    Assert ((Get-ModuleNodes (Get-AppHost) "globalModules").Count -eq 1) "MSI module kept after uninstall"
    & $appcmd uninstall module DDRumModule | Out-Host
    Assert ($LASTEXITCODE -eq 0) "appcmd uninstall module succeeds"

    Write-Host "== MSI uninstall custom action"
    $ErrorActionPreference = "Continue"
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ". '$v1\installer\RUMTools.ps1'; Uninstall-Datadog-RUMConfiguration" | Out-Host
    $ErrorActionPreference = "Stop"
    Assert ($LASTEXITCODE -eq 0) "Uninstall-Datadog-RUMConfiguration succeeds"
    Assert (-not (Get-WebConfiguration -PSPath "MACHINE/WEBROOT/APPHOST/FleetRumOn" -Filter "system.webServer/datadogRum/option")) "FleetRumOn datadogRum section removed"

    Write-Host "All Fleet package tests passed"
} catch {
    Write-Host $_
    Write-Host "== globalModules"
    & $appcmd list config -section:system.webServer/globalModules | Out-Host
    Write-Host "== Datadog-RUM-Instrumentation events"
    Get-EventLog -LogName Application -Source "Datadog-RUM-Instrumentation" -Newest 20 -ErrorAction SilentlyContinue | Format-List TimeGenerated, EntryType, Message | Out-Host
    exit 1
}
