<#
.SYNOPSIS
    Migrates RUM configuration from JSON into IIS Site or Application web.config

.DESCRIPTION
    The script converts JSON RUM configuration settings from Datadog's
    directories into IIS Site or Application configurations. 
#>
function Migrate-Datadog-RUMConfiguration {
    Import-Module WebAdministration

    function Migrate-Directory {
        param (
            [Parameter(Mandatory=$true)]
            [string]$DirectoryPath,
            
            [Parameter(Mandatory=$true)]
            [string]$CurrentPath
        )

        $configPath = Join-Path $DirectoryPath "rum-config.json"
        Write-Host "Migrating configuration for site $CurrentPath from $configPath"
        if (Test-Path $configPath) {
            $config = Get-Content $configPath | ConvertFrom-Json
            if ($config.rum) {
                $RUMConfig = @{
                    IISSite = $CurrentPath
                    ApplicationId = $config.rum.applicationId
                    ClientToken = $config.rum.clientToken
                }

                if ($config.rum.PSObject.Properties.Name -contains "site") {
                    $RUMConfig.DatadogSite = $config.rum.site
                }
                if ($config.rum.PSObject.Properties.Name -contains "sessionSampleRate") {
                    $RUMConfig.SessionSampleRate = $config.rum.sessionSampleRate
                }
                if ($config.rum.PSObject.Properties.Name -contains "sessionReplaySampleRate") {
                    $RUMConfig.SessionReplaySampleRate = $config.rum.sessionReplaySampleRate
                }
                if ($config.rum.PSObject.Properties.Name -contains "service") {
                    $RUMConfig.Service = $config.rum.service
                }

                New-Datadog-RUMConfiguration @RUMConfig
            }
        }

        $subDirs = Get-ChildItem -Path $DirectoryPath -Directory
        foreach ($subDir in $subDirs) {
            $newPath = "$CurrentPath/$($subDir.Name)"
            Migrate-Directory -DirectoryPath $subDir.FullName -CurrentPath $newPath
        }
    }

    $registryPath = "HKLM:\Software\DataDog\Datadog RUM"
    $defaultConfigPath = "C:\ProgramData\Datadog RUM\"

    if (Test-Path -Path $registryPath) {
        $configDir = Get-ItemPropertyValue -Path $registryPath -Name "ConfigRoot" -ErrorAction SilentlyContinue
        if (-not $configDir) {
            Write-Host "ConfigRoot value not found in registry. Using default path: $defaultConfigPath"
            $configDir = $defaultConfigPath
        }
    } else {
        Write-Host "The registry key '$registryPath' doesn't exist. Using default path: $defaultConfigPath"
        $configDir = $defaultConfigPath
    }

    if (Test-Path -Path $configDir) {
        $sites = Get-ChildItem -Path $configDir -Directory
        foreach ($site in $sites) {
            Migrate-Directory -DirectoryPath $site.FullName -CurrentPath $site.Name
        }
    } else {
        Write-Warning "Configuration directory '$configDir' doesn't exist. No sites to migrate."
    }
}

<#
.SYNOPSIS
Removes Datadog RUM configuration from all IIS sites and applications.

.DESCRIPTION
The Uninstall-Datadog-RUMConfiguration function removes Datadog RUM configuration
from all IIS sites and their nested applications at any depth.
#>
function Uninstall-Datadog-RUMConfiguration {
    Import-Module WebAdministration

    function Remove-DatadogRumFromApp {
        param (
            [string]$SiteName,
            [string]$AppPath
        )
        
        $sectionPath = "system.webServer/datadogRum"
        $psPath = "MACHINE/WEBROOT/APPHOST/$SiteName$AppPath"
    
        if (Get-WebConfiguration -Filter $sectionPath -PSPath $psPath -ErrorAction SilentlyContinue) {
            try {
                Start-WebCommitDelay
    
                $options = Get-WebConfiguration -PSPath $psPath -Filter "$sectionPath/option" -ErrorAction SilentlyContinue
                foreach ($option in $options) {
                    Clear-WebConfiguration -PSPath $psPath -Filter "$sectionPath/option[@name='$($option.name)']" -ErrorAction Stop
                }
                Clear-WebConfiguration -PSPath $psPath -Filter $sectionPath -ErrorAction Stop

                Stop-WebCommitDelay -Commit $True
                Write-Host "Successfully removed Datadog RUM configuration from '$SiteName$AppPath'"
            }
            catch {
                Stop-WebCommitDelay -Commit $False
                Write-Warning "Failed to remove Datadog RUM configuration from '$SiteName$AppPath': $_"
            }
        }
        else {
            Write-Verbose "No Datadog RUM configuration found for '$SiteName$AppPath'"
        }

        if ($AppPath -eq "") {
            $childApps = Get-WebApplication -Site $SiteName -ErrorAction SilentlyContinue
        } 
        else {
            $allApps = Get-WebApplication -Site $SiteName -ErrorAction SilentlyContinue
            $childApps = $allApps | Where-Object { $_.Path -like "$AppPath/*" -and $_.Path -ne $AppPath }
        }
        
        foreach ($childApp in $childApps) {
            $childPath = if ($AppPath -eq "") { $childApp.Path } else { "$AppPath$($childApp.Path.Substring($AppPath.Length))" }
            Remove-DatadogRumFromApp -SiteName $SiteName -AppPath $childPath
        }
    }

    function Remove-DatadogRumFromLocations {
        param (
            [string]$SiteName
        )

        $sectionPath = "system.webServer/datadogRum"
        $psPath = "MACHINE/WEBROOT/APPHOST/$SiteName"

        try {
            $locations = Get-WebConfigurationLocation -Name $SiteName -ErrorAction Stop
        }
        catch {
            Write-Warning "Unable to enumerate location configurations for site '$SiteName': $_"
            return
        }
        foreach ($location in $locations) {
            $locationPath = $location.Name
            if (-not $locationPath) { continue }

            $rumConfig = Get-WebConfiguration -Filter $sectionPath -PSPath $psPath -Location $locationPath -ErrorAction SilentlyContinue
            if (-not $rumConfig) { continue }

            try {
                Start-WebCommitDelay

                $options = Get-WebConfiguration -PSPath $psPath -Location $locationPath -Filter "$sectionPath/option" -ErrorAction SilentlyContinue
                foreach ($option in $options) {
                    Clear-WebConfiguration -PSPath $psPath -Location $locationPath -Filter "$sectionPath/option[@name='$($option.name)']" -ErrorAction Stop
                }
                Clear-WebConfiguration -PSPath $psPath -Location $locationPath -Filter $sectionPath -ErrorAction Stop

                Stop-WebCommitDelay -Commit $True
                Write-Host "Successfully removed Datadog RUM configuration from '$SiteName' location '$locationPath'"
            }
            catch {
                Stop-WebCommitDelay -Commit $False
                Write-Warning "Failed to remove Datadog RUM configuration from '$SiteName' location '$locationPath': $_"
            }
        }
    }

    try {
        $sites = Get-ChildItem IIS:\Sites -ErrorAction Stop
    } catch {
        Write-Error "Unable to enumerate IIS sites: $_"
        return
    }

    foreach ($site in $sites) {
        Remove-DatadogRumFromApp -SiteName $site.Name -AppPath ""
        Remove-DatadogRumFromLocations -SiteName $site.Name
    }
}

# Returns a ServerManager, or $null when IIS is not installed. Throws when the
# Microsoft.Web.Administration assembly cannot be loaded.
function Get-Datadog-RUMServerManager {
    $inetsrv = Join-Path $env:SystemRoot "System32\inetsrv"
    if (-not (Test-Path (Join-Path $inetsrv "appcmd.exe"))) {
        return $null
    }
    $assembly = Join-Path $inetsrv "Microsoft.Web.Administration.dll"
    if (Test-Path $assembly) {
        Add-Type -Path $assembly
    } else {
        # Without the IIS management console, the assembly is only in the GAC.
        Add-Type -AssemblyName "Microsoft.Web.Administration, Version=7.0.0.0, Culture=neutral, PublicKeyToken=31bf3856ad364e35"
    }
    return New-Object Microsoft.Web.Administration.ServerManager
}

# Paths of the injector_IIS.dll files loaded by IIS worker processes.
function Get-Datadog-RUMLoadedImages {
    $images = @()
    foreach ($process in Get-Process w3wp -ErrorAction SilentlyContinue) {
        try {
            $images += @($process.Modules | Where-Object { $_.ModuleName -eq "injector_IIS.dll" } | ForEach-Object { $_.FileName })
        } catch {
            # The process exited while being read.
        }
    }
    return $images
}

function Get-Datadog-RUMModuleEntry {
    param ($Collection)

    foreach ($entry in $Collection) {
        if ($entry["name"] -eq "DDRumModule") {
            return $entry
        }
    }
    return $null
}

# The Fleet package root holds every version directory. An image outside of it
# belongs to the MSI.
function Test-Datadog-RUMModuleFleetOwned {
    param (
        [Parameter(Mandatory=$true)]
        [string]$Image,

        [Parameter(Mandatory=$true)]
        [string]$PackagePath
    )

    $root = [System.IO.Path]::GetFullPath((Split-Path -Parent $PackagePath)).TrimEnd("\") + "\"
    $path = [System.IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Image))
    return $path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
}

<#
.SYNOPSIS
    Registers the RUM module of a Fleet package version with IIS.

.DESCRIPTION
    Called by the Datadog Agent Fleet hooks with the version directory.
    Safe to run again, and to run with another version to switch to it.
    Does nothing when IIS is not installed.
#>
function Install-Datadog-RUMModule {
    param (
        [Parameter(Mandatory=$true)]
        [string]$PackagePath
    )

    $serverManager = Get-Datadog-RUMServerManager
    if (-not $serverManager) {
        Write-Warning "IIS is not installed, the Datadog RUM module is not registered. Reinstall this package after installing IIS."
        return
    }

    # Typed: COM rejects the PSObject that Join-Path returns.
    [string]$image = Join-Path $PackagePath "library\injector_IIS.dll"
    $config = $serverManager.GetApplicationHostConfiguration()
    $globalModules = $config.GetSection("system.webServer/globalModules").GetCollection()
    $module = Get-Datadog-RUMModuleEntry $globalModules
    if ($module -and -not (Test-Datadog-RUMModuleFleetOwned -Image $module["image"] -PackagePath $PackagePath)) {
        throw "DDRumModule is already registered from '$($module["image"])', most likely by the Datadog RUM MSI. Uninstall the MSI first. The MSI uninstall removes the RUM configuration of every site."
    }

    # IIS needs the schema to parse the sections declared below.
    Copy-Item -Path (Join-Path $PackagePath "schema\RUM_schema.xml") `
        -Destination (Join-Path $env:SystemRoot "System32\inetsrv\config\schema\RUM_schema.xml") -Force

    $eventSource = "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Datadog-RUM-Instrumentation"
    if (-not (Test-Path $eventSource)) {
        New-Item -Path $eventSource | Out-Null
    }
    # A system file: readers of the event log keep the message file open, so it must not be in the package.
    New-ItemProperty -Path $eventSource -Name "EventMessageFile" -PropertyType ExpandString `
        -Value '%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\EventLogMessages.dll' -Force | Out-Null
    New-ItemProperty -Path $eventSource -Name "TypesSupported" -PropertyType DWord -Value 7 -Force | Out-Null

    $groups = $config.RootSectionGroup.SectionGroups
    $webServer = $groups | Where-Object { $_.Name -eq "system.webServer" }
    if (-not ($webServer.Sections | Where-Object { $_.Name -eq "datadogRum" })) {
        $section = $webServer.Sections.Add("datadogRum")
        $section.OverrideModeDefault = "Allow"
    }
    $appHost = $groups | Where-Object { $_.Name -eq "system.applicationHost" }
    if (-not ($appHost.Sections | Where-Object { $_.Name -eq "datadogRumServer" })) {
        $section = $appHost.Sections.Add("datadogRumServer")
        $section.AllowDefinition = "AppHostOnly"
        $section.OverrideModeDefault = "Deny"
    }

    # Same entries as `appcmd install module /precondition:bitness64`.
    if (-not $module) {
        $module = $globalModules.CreateElement("add")
        $module["name"] = "DDRumModule"
        $globalModules.Add($module) | Out-Null
    }
    $module["image"] = $image
    $module["preCondition"] = "bitness64"

    $modules = $config.GetSection("system.webServer/modules").GetCollection()
    $entry = Get-Datadog-RUMModuleEntry $modules
    if (-not $entry) {
        $entry = $modules.CreateElement("add")
        $entry["name"] = "DDRumModule"
        $modules.Add($entry) | Out-Null
    }
    $entry["preCondition"] = "bitness64"

    $serverManager.CommitChanges()
    Write-Host "Registered DDRumModule from '$image'"
}

<#
.SYNOPSIS
    Unregisters the RUM module of a Fleet package from IIS.

.DESCRIPTION
    Called by the Datadog Agent Fleet hooks with the version directory.
    Keeps the schema, the section declarations and the datadogRum section of
    each site: IIS returns 500.19 for a site whose datadogRum section has no
    declaration, and the sections do nothing once the module is gone.
    Leaves a module registered by the MSI untouched.
#>
function Uninstall-Datadog-RUMModule {
    param (
        [Parameter(Mandatory=$true)]
        [string]$PackagePath
    )

    $serverManager = Get-Datadog-RUMServerManager
    if (-not $serverManager) {
        return
    }

    $config = $serverManager.GetApplicationHostConfiguration()
    $globalModules = $config.GetSection("system.webServer/globalModules").GetCollection()
    $module = Get-Datadog-RUMModuleEntry $globalModules
    if ($module) {
        if (-not (Test-Datadog-RUMModuleFleetOwned -Image $module["image"] -PackagePath $PackagePath)) {
            Write-Warning "DDRumModule is registered from '$($module["image"])', not by this package. Leaving it in place."
            return
        }
        $globalModules.Remove($module)
    }

    $modules = $config.GetSection("system.webServer/modules").GetCollection()
    $entry = Get-Datadog-RUMModuleEntry $modules
    if ($entry) {
        $modules.Remove($entry)
    }

    $appHost = $config.RootSectionGroup.SectionGroups | Where-Object { $_.Name -eq "system.applicationHost" }
    if ($appHost.Sections | Where-Object { $_.Name -eq "datadogRumServer" }) {
        $config.GetSection("system.applicationHost/datadogRumServer").RevertToParent()
    }

    $serverManager.CommitChanges()

    $eventSource = "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Datadog-RUM-Instrumentation"
    if (Test-Path $eventSource) {
        Remove-Item -Path $eventSource -Recurse -Force
    }
    Write-Host "Unregistered DDRumModule"

    if (-not $module) {
        return
    }
    # Fleet deletes the package directory next. Draining workers still map the DLL.
    $deadline = (Get-Date).AddSeconds(120)
    while (Get-Datadog-RUMLoadedImages | Where-Object { Test-Datadog-RUMModuleFleetOwned -Image $_ -PackagePath $PackagePath }) {
        if ((Get-Date) -gt $deadline) {
            Write-Warning "IIS worker processes still load DDRumModule after 120 seconds. The package files may stay locked."
            return
        }
        Start-Sleep -Seconds 1
    }
}
