param([string]$AzureResourceId = '')

$ErrorActionPreference = 'SilentlyContinue'

function Clean-Field {
    param([object]$Value)
    if ($null -eq $Value) { return '' }
    return (($Value.ToString() -replace "`t", ' ' -replace "`r?`n", ' ') -replace '\s+', ' ').Trim()
}

function Emit-Inventory {
    param(
        [string]$Category,
        [string]$Name,
        [string]$Version = '',
        [string]$Vendor = '',
        [string]$Architecture = '',
        [string]$State = '',
        [string]$Evidence = '',
        [string]$Path = '',
        [string]$Port = '',
        [string]$Protocol = '',
        [string]$Details = ''
    )
    $fields = @('SI', $Category, $Name, $Version, $Vendor, $Architecture, $State,
        $Evidence, $Path, $Port, $Protocol, $Details, $AzureResourceId) | ForEach-Object { Clean-Field $_ }
    Write-Output ($fields -join "`t")
}

$os = Get-CimInstance Win32_OperatingSystem
Emit-Inventory -Category 'operating-system' -Name $os.Caption -Version $os.Version `
    -Architecture $os.OSArchitecture -State 'Active' -Evidence 'Win32_OperatingSystem' `
    -Details ("Build={0}; Host={1}; LastBoot={2:o}" -f $os.BuildNumber, $env:COMPUTERNAME, $os.LastBootUpTime)

# Programs and Features equivalent. Do not use Win32_Product.
$registrySources = @(
    @{ Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'; Architecture = 'x64-or-neutral' },
    @{ Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Architecture = 'x86' }
)
$seenApps = @{}
foreach ($source in $registrySources) {
    foreach ($app in Get-ItemProperty $source.Path) {
        if ([string]::IsNullOrWhiteSpace($app.DisplayName)) { continue }
        $key = ('{0}|{1}|{2}' -f $app.DisplayName, $app.DisplayVersion, $app.Publisher).ToLowerInvariant()
        if ($seenApps.ContainsKey($key)) { continue }
        $seenApps[$key] = $true
        Emit-Inventory -Category 'software' -Name $app.DisplayName -Version $app.DisplayVersion `
            -Vendor $app.Publisher -Architecture $source.Architecture -State 'Installed' `
            -Evidence 'Windows uninstall registry' -Path $app.InstallLocation `
            -Details ("InstallDate={0}; UninstallKey={1}" -f $app.InstallDate, $app.PSPath)
    }
}

# Installed Windows Server features and roles.
if (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) {
    foreach ($feature in Get-WindowsFeature | Where-Object Installed) {
        Emit-Inventory -Category 'windows-feature' -Name $feature.Name -Version '' `
            -State 'Installed' -Evidence 'ServerManager' -Details $feature.DisplayName
    }
}

# IIS must be validated through role, service, configuration and process evidence.
$iisRegistry = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\InetStp' -ErrorAction SilentlyContinue
$iisRole = Get-WindowsFeature -Name Web-Server -ErrorAction SilentlyContinue
$iisServices = @(Get-CimInstance Win32_Service | Where-Object Name -in @('W3SVC', 'WAS', 'IISADMIN'))
$iisConfig = "$env:windir\System32\inetsrv\config\applicationHost.config"
$iisActive = [bool]($iisRole.Installed -and ($iisServices | Where-Object { $_.Name -eq 'W3SVC' -and $_.State -eq 'Running' }))
$iisState = if ($iisActive) { 'Active' } elseif ($iisRole.Installed) { 'Installed' } elseif ($iisRegistry -or (Test-Path $iisConfig)) { 'Artifact only' } else { 'Absent' }
Emit-Inventory -Category 'web-server' -Name 'Microsoft IIS' -Version $iisRegistry.VersionString `
    -Vendor 'Microsoft' -State $iisState -Evidence 'ServerManager+InetStp+services+configuration' `
    -Path $iisConfig -Details ("RoleInstalled={0}; ConfigExists={1}; Services={2}" -f `
        [bool]$iisRole.Installed, (Test-Path $iisConfig), (($iisServices | ForEach-Object { "$($_.Name):$($_.State)" }) -join ','))

if ($iisRole.Installed -and (Get-Command Get-Website -ErrorAction SilentlyContinue)) {
    foreach ($site in Get-Website) {
        Emit-Inventory -Category 'web-server' -Name ("IIS site: {0}" -f $site.Name) -State $site.State `
            -Evidence 'WebAdministration' -Path $site.PhysicalPath `
            -Details (($site.Bindings.Collection.bindingInformation) -join ';')
    }
    foreach ($pool in Get-ChildItem IIS:\AppPools) {
        Emit-Inventory -Category 'runtime' -Name ("IIS app pool: {0}" -f $pool.Name) `
            -Version $pool.managedRuntimeVersion -State $pool.State -Evidence 'WebAdministration' `
            -Details $pool.managedPipelineMode
    }
}

# .NET Framework and modern .NET.
$netFx = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue
if ($netFx) {
    Emit-Inventory -Category 'runtime' -Name '.NET Framework' -Version $netFx.Version `
        -Vendor 'Microsoft' -State 'Installed' -Evidence 'NDP registry' `
        -Details ("Release={0}" -f $netFx.Release)
}
if (Get-Command dotnet -ErrorAction SilentlyContinue) {
    foreach ($line in @(& dotnet --list-runtimes 2>&1)) {
        if ($line -match '^(\S+)\s+(\S+)\s+\[(.+)\]$') {
            Emit-Inventory -Category 'runtime' -Name $Matches[1] -Version $Matches[2] `
                -Vendor 'Microsoft' -State 'Installed' -Evidence 'dotnet --list-runtimes' -Path $Matches[3]
        }
    }
    foreach ($line in @(& dotnet --list-sdks 2>&1)) {
        if ($line -match '^(\S+)\s+\[(.+)\]$') {
            Emit-Inventory -Category 'runtime' -Name '.NET SDK' -Version $Matches[1] `
                -Vendor 'Microsoft' -State 'Installed' -Evidence 'dotnet --list-sdks' -Path $Matches[2]
        }
    }
}

function Emit-CommandVersion {
    param([string]$Command, [string[]]$Arguments, [string]$DisplayName, [string]$Vendor = '')
    $resolved = Get-Command $Command -ErrorAction SilentlyContinue
    if (-not $resolved) { return }
    $output = @(& $resolved.Source @Arguments 2>&1)
    $first = $output | Select-Object -First 1
    $fileVersion = (Get-Item $resolved.Source -ErrorAction SilentlyContinue).VersionInfo.ProductVersion
    $version = if ($fileVersion) { $fileVersion } else { $first }
    Emit-Inventory -Category 'runtime' -Name $DisplayName -Version $version -Vendor $Vendor `
        -State 'Installed' -Evidence ("{0} {1}" -f $Command, ($Arguments -join ' ')) -Path $resolved.Source `
        -Details $first
}

Emit-CommandVersion -Command 'java' -Arguments @('-version') -DisplayName 'Java'
Emit-CommandVersion -Command 'openssl' -Arguments @('version') -DisplayName 'OpenSSL'
Emit-CommandVersion -Command 'python' -Arguments @('--version') -DisplayName 'Python'
Emit-CommandVersion -Command 'python3' -Arguments @('--version') -DisplayName 'Python 3'
Emit-CommandVersion -Command 'node' -Arguments @('--version') -DisplayName 'Node.js'
Emit-CommandVersion -Command 'npm' -Arguments @('--version') -DisplayName 'npm'
Emit-CommandVersion -Command 'php' -Arguments @('--version') -DisplayName 'PHP'

foreach ($hotfix in Get-HotFix) {
    Emit-Inventory -Category 'patch' -Name $hotfix.HotFixID -Version '' -Vendor $hotfix.InstalledBy `
        -State 'Installed' -Evidence 'Get-HotFix' -Details ("InstalledOn={0:O}; Description={1}" -f $hotfix.InstalledOn, $hotfix.Description)
}

# Running services provide active-use evidence.
foreach ($service in Get-CimInstance Win32_Service | Where-Object State -eq 'Running') {
    Emit-Inventory -Category 'service' -Name $service.Name -Version '' -State 'Active' `
        -Evidence 'Win32_Service' -Path $service.PathName -Details $service.DisplayName
}

# Listeners identify the active executable, not only stale installation artifacts.
foreach ($listener in Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue) {
    $process = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
    $productVersion = ''
    if ($process.Path) { $productVersion = (Get-Item $process.Path -ErrorAction SilentlyContinue).VersionInfo.ProductVersion }
    Emit-Inventory -Category 'listener' -Name $process.ProcessName -Version $productVersion `
        -State 'Exposed locally' -Evidence 'Get-NetTCPConnection+Get-Process' -Path $process.Path `
        -Port $listener.LocalPort -Protocol 'tcp' `
        -Details ("Address={0}; PID={1}" -f $listener.LocalAddress, $listener.OwningProcess)
}

foreach ($runtime in @('docker', 'podman')) {
    if (-not (Get-Command $runtime -ErrorAction SilentlyContinue)) { continue }
    $version = @(& $runtime --version 2>&1) | Select-Object -First 1
    Emit-Inventory -Category 'container-runtime' -Name $runtime -Version $version -State 'Installed' `
        -Evidence ("{0} --version" -f $runtime)
    $format = "{{.Names}}`t{{.Image}}`t{{.Status}}`t{{.Ports}}"
    foreach ($line in @(& $runtime ps --format $format 2>&1)) {
        $parts = $line -split "`t", 4
        if ($parts.Count -ge 2) {
            Emit-Inventory -Category 'container-image' -Name $parts[1] -State 'Active' `
                -Evidence ("{0} ps" -f $runtime) -Details ("Container={0}; Status={1}; Ports={2}" -f $parts[0], $parts[2], $parts[3])
        }
    }
}

Emit-Inventory -Category 'collection-gap' -Name 'Per-user Windows applications' -State 'Unknown' `
    -Evidence 'Collector limitation' -Details 'Unloaded user registry hives and portable applications are not exhaustively enumerated.'
Write-Output "SI_END`t1"
