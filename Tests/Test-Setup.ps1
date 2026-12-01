# Offline tests. No network request, real MSI download, installation, or elevation occurs.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
$modulePath = Join-Path $project 'Modules\ServerBuilder.Setup.psm1'
Import-Module $modulePath -Force
$module = Get-Module ServerBuilder.Setup
$script:passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAILED: $Message" }
    $script:passed++
}
function Assert-Throws([scriptblock]$Action, [string]$Pattern, [string]$Message) {
    $caught = $null
    try { & $Action | Out-Null } catch { $caught = $_ }
    Assert-True ($null -ne $caught -and $caught.Exception.Message -match $Pattern) $Message
}
function New-TestRelease([string]$Version = '7.6.10', [string]$Architecture = 'x64', [string]$Digest = ('sha256:' + ('a' * 64))) {
    $name = "PowerShell-$Version-win-$Architecture.msi"
    [pscustomobject]@{
        tag_name = "v$Version"; draft = $false; prerelease = $false
        assets = @(
            [pscustomobject]@{ name = $name; browser_download_url = "https://github.com/PowerShell/PowerShell/releases/download/v$Version/$name"; digest = $Digest },
            [pscustomobject]@{ name = 'hashes.sha256'; browser_download_url = "https://github.com/PowerShell/PowerShell/releases/download/v$Version/hashes.sha256"; digest = $null }
        )
    }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('AsbSetup-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
$oldArchitecture = $env:PROCESSOR_ARCHITECTURE
$oldWowArchitecture = $env:PROCESSOR_ARCHITEW6432
$state = @{
    Candidates = @(); Versions = @{}; Metadata = [pscustomobject]@{ LTSReleaseTag = @('v7.6.10') }; Releases = @{}
    JsonCalls = (New-Object 'Collections.Generic.List[string]'); HttpCalls = 0; HashText = ''; DownloadBytes = [Text.Encoding]::UTF8.GetBytes('Mock Microsoft MSI fixture')
    SignatureStatus = 'Valid'; SignatureSubject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
    SignatureCalls = 0; LastDownload = ''; DownloadThrows = $false; DownloadCollision = $false
    IsAdmin = $false; ProcessCalls = 0; LastElevate = $null; ExitCode = 0; UacCancel = $false; StartOptions = $null
}
& $module {
    param($State)
    $script:SetupTestState = $State
    function script:Get-SetupPowerShellCandidates { return $script:SetupTestState.Candidates }
    function script:Invoke-SetupPowerShellVersion {
        param($Path)
        return $script:SetupTestState.Versions[$Path]
    }
    function script:Get-SetupJson {
        param($Uri, $AllowedHosts)
        $script:SetupTestState.JsonCalls.Add($Uri)
        if ($Uri -like 'https://raw.githubusercontent.com/*') { return $script:SetupTestState.Metadata }
        return $script:SetupTestState.Releases[($Uri -split '/')[-1]]
    }
    function script:Invoke-SetupHttp {
        param($Uri, $AllowedHosts, $OutFile, [ref]$OutFileCreated)
        $script:SetupTestState.HttpCalls++
        if (-not $OutFile) { return $script:SetupTestState.HashText }
        $script:SetupTestState.LastDownload = $OutFile
        if ($script:SetupTestState.DownloadCollision) {
            [IO.File]::WriteAllText($OutFile, 'Existing unrelated race fixture')
            throw 'CreateNew collision.'
        }
        [IO.File]::WriteAllBytes($OutFile, $script:SetupTestState.DownloadBytes)
        $OutFileCreated.Value = $true
        if ($script:SetupTestState.DownloadThrows) { throw 'Interrupted mock download.' }
    }
    function script:Get-SetupAuthenticodeSignature {
        param($Path)
        $script:SetupTestState.SignatureCalls++
        return [pscustomobject]@{ Status = $script:SetupTestState.SignatureStatus; SignerCertificate = [pscustomobject]@{ Subject = $script:SetupTestState.SignatureSubject } }
    }
    function script:Test-SetupAdministrator { return $script:SetupTestState.IsAdmin }
    function script:Start-SetupMsi {
        param($InstallerPath, $Elevate)
        $script:SetupTestState.ProcessCalls++
        $script:SetupTestState.LastElevate = $Elevate
        if ($script:SetupTestState.UacCancel) { throw (New-Object ComponentModel.Win32Exception(1223)) }
        return [pscustomobject]@{ ExitCode = $script:SetupTestState.ExitCode }
    }
} $state

try {
    $env:PROCESSOR_ARCHITECTURE = 'AMD64'; $env:PROCESSOR_ARCHITEW6432 = $null
    Assert-True ((Get-BuilderPowerShellArchitecture) -eq 'x64') 'AMD64 Windows selects x64 MSI'
    $env:PROCESSOR_ARCHITECTURE = 'x86'; $env:PROCESSOR_ARCHITEW6432 = 'ARM64'
    Assert-True ((Get-BuilderPowerShellArchitecture) -eq 'arm64') 'WOW64 OS architecture takes precedence over process architecture'
    $env:PROCESSOR_ARCHITEW6432 = 'AMD64'
    Assert-True ((Get-BuilderPowerShellArchitecture) -eq 'x64') '32-bit process on x64 Windows selects x64 MSI'
    $env:PROCESSOR_ARCHITEW6432 = $null
    Assert-Throws { Get-BuilderPowerShellArchitecture } '64-bit' '32-bit Windows is rejected'

    foreach ($entry in @(@('stable-old','7.2.0'), @('stable-new','7.6.10'), @('preview','7.7.0-preview.1'), @('future','8.0.0'), @('unsupported','7.1.9'))) {
        $directory = Join-Path $root $entry[0]
        New-Item -ItemType Directory -Path $directory | Out-Null
        $path = Join-Path $directory 'pwsh.exe'
        [IO.File]::WriteAllText($path, 'Not an executable; version invocation is mocked.')
        $state.Candidates += $path
        $state.Versions[$path] = [pscustomobject]@{ ExitCode = 0; Output = @($entry[1]) }
    }
    $found = Find-BuilderPowerShell
    Assert-True ($found.Version -eq [version]'7.6.10' -and $found.Path -like '*stable-new*') 'Discovery selects newest verified stable supported runtime'
    $stablePaths = @($state.Candidates | Where-Object { $_ -like '*stable-*' })
    foreach ($path in $stablePaths) { $state.Versions[$path].ExitCode = 1 }
    Assert-True ($null -eq (Find-BuilderPowerShell)) 'Failed, preview, future major and old runtimes are rejected'
    $state.Versions[$stablePaths[0]] = [pscustomobject]@{ ExitCode = 0; Output = @('7.6.10','unexpected output') }
    Assert-True ($null -eq (Find-BuilderPowerShell)) 'Ambiguous version output is rejected'

    $state.Releases['v7.6.10'] = New-TestRelease
    $info = Get-BuilderPowerShellInstallerInfo -Architecture x64
    Assert-True ($info.Version -eq '7.6.10' -and $info.Sha256 -ceq ('A' * 64)) 'Official asset digest selects stable LTS MSI'
    Assert-True ($state.HttpCalls -eq 0) 'Asset digest avoids a checksum-file request'
    Assert-True ($state.JsonCalls[0] -ceq 'https://raw.githubusercontent.com/PowerShell/PowerShell/master/tools/metadata.json') 'Release discovery starts at official metadata'
    $state.Releases['v7.6.10'] = New-TestRelease -Architecture arm64
    Assert-True ((Get-BuilderPowerShellInstallerInfo -Architecture arm64).FileName -eq 'PowerShell-7.6.10-win-arm64.msi') 'ARM64 uses its matching release asset'

    $state.Metadata = [pscustomobject]@{ LTSReleaseTag = @('v7.6.9','v7.6.10','v7.7.0-preview.1'); StableReleaseTag = 'v7.7.0' }
    $state.Releases['v7.6.10'] = New-TestRelease
    $state.Releases['v7.6.10'].assets = @()
    $state.Releases['v7.6.9'] = New-TestRelease -Version '7.6.9'
    Assert-True ((Get-BuilderPowerShellInstallerInfo -Architecture x64).Version -eq '7.6.9') 'Discovery falls back only among supported LTS tags with MSI assets'
    Assert-True (-not ($state.JsonCalls -contains 'https://api.github.com/repos/PowerShell/PowerShell/releases/tags/v7.7.0')) 'StableReleaseTag is never used as an MSI fallback'
    $state.Metadata = [pscustomobject]@{ LTSReleaseTag = 'v7.6.10' }
    $state.Releases['v7.6.10'] = New-TestRelease
    $state.Releases['v7.6.10'].prerelease = $true
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'published stable' 'Prerelease release metadata is rejected'
    $state.Releases['v7.6.10'] = New-TestRelease
    $state.Releases['v7.6.10'].tag_name = 'v7.6.9'
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'published stable' 'Mismatched release tags are rejected'
    $state.Releases['v7.6.10'] = New-TestRelease
    $state.Releases['v7.6.10'].assets += $state.Releases['v7.6.10'].assets[0]
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'ambiguous duplicate' 'Duplicate MSI assets are rejected'
    $state.Releases['v7.6.10'] = New-TestRelease
    $state.Releases['v7.6.10'].assets[0].browser_download_url = 'https://example.invalid/PowerShell.msi'
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'official download URL' 'An unexpected release asset host is rejected'
    $state.Releases['v7.6.10'] = New-TestRelease -Digest 'sha256:invalid'
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'invalid SHA256 digest' 'Malformed asset digests fail closed'
    $state.Releases['v7.6.10'] = New-TestRelease -Digest ''
    $state.HashText = ('b' * 64) + ' *PowerShell-7.6.10-win-x64.msi' + "`r`n" + ('c' * 64) + ' *PowerShell-7.6.10-win-arm64.msi'
    Assert-True ((Get-BuilderPowerShellInstallerInfo -Architecture x64).Sha256 -ceq ('B' * 64)) 'Checksum fallback selects the exact MSI filename'
    $state.HashText += "`n" + ('d' * 64) + ' *PowerShell-7.6.10-win-x64.msi'
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'exactly one' 'Duplicate checksum entries are rejected'
    $state.HashText = ('b' * 64) + ' *PowerShell-7.6.10-win-x64.msi.evil'
    Assert-Throws { Get-BuilderPowerShellInstallerInfo -Architecture x64 } 'exactly one' 'Checksum suffix lookalikes are rejected'

    & $module { Assert-SetupHttpsUri -Uri 'https://release-assets.githubusercontent.com/path?signature=example' -AllowedHosts @('github.com','release-assets.githubusercontent.com') }
    Assert-True $true 'HTTPS release CDN redirects are allowed'
    Assert-Throws { & $module { Assert-SetupHttpsUri -Uri 'http://github.com/path' -AllowedHosts @('github.com') } } 'Only HTTPS' 'HTTP redirects are rejected'
    Assert-Throws { & $module { Assert-SetupHttpsUri -Uri 'https://github.com.example.invalid/path' -AllowedHosts @('github.com') } } 'Only HTTPS' 'Host suffix spoofing is rejected'
    Assert-Throws { & $module { Assert-SetupHttpsUri -Uri 'https://name@github.com/path' -AllowedHosts @('github.com') } } 'Only HTTPS' 'URI credentials are rejected'

    $fixture = Join-Path $root 'fixture.msi'
    [IO.File]::WriteAllBytes($fixture, $state.DownloadBytes)
    $info.Sha256 = (Get-FileHash -LiteralPath $fixture -Algorithm SHA256).Hash
    $destination = Join-Path $root 'downloads'
    $httpBefore = $state.HttpCalls
    Save-BuilderPowerShellInstaller -Info $info -DestinationDirectory $destination -WhatIf
    Assert-True ($state.HttpCalls -eq $httpBefore -and -not (Test-Path -LiteralPath $destination)) 'Download WhatIf performs no requests or writes'
    $verified = Save-BuilderPowerShellInstaller -Info $info -DestinationDirectory $destination -Confirm:$false
    $verifiedAgain = Save-BuilderPowerShellInstaller -Info $info -DestinationDirectory $destination -Confirm:$false
    Assert-True ((Test-Path -LiteralPath $verified) -and $verified -ne $verifiedAgain) 'Verified downloads use unique paths and preserve prior files'
    $info.Sha256 = '0' * 64
    Assert-Throws { Save-BuilderPowerShellInstaller $info $destination -Confirm:$false } 'SHA256 does not match' 'Hash mismatch blocks installation'
    Assert-True (-not (Test-Path -LiteralPath $state.LastDownload) -and (Test-Path -LiteralPath $verified)) 'Hash failure deletes only its own download'
    $info.Sha256 = (Get-FileHash -LiteralPath $fixture -Algorithm SHA256).Hash
    $state.SignatureStatus = 'NotSigned'
    Assert-Throws { Save-BuilderPowerShellInstaller $info $destination -Confirm:$false } 'signature is not valid' 'Unsigned installers are rejected'
    Assert-True (-not (Test-Path -LiteralPath $state.LastDownload)) 'Signature failure removes its own download'
    $state.SignatureStatus = 'Valid'; $state.SignatureSubject = 'CN=Microsoft Corporation Imposter, O=Microsoft Corporation Imposter, C=US'
    Assert-Throws { Save-BuilderPowerShellInstaller $info $destination -Confirm:$false } 'not signed by Microsoft' 'Lookalike certificate publishers are rejected'
    $state.SignatureSubject = 'CN=Microsoft Corporation, O=Microsoft Corporation, C=US'
    $state.DownloadThrows = $true
    Assert-Throws { Save-BuilderPowerShellInstaller $info $destination -Confirm:$false } 'Interrupted mock' 'Interrupted downloads fail'
    Assert-True (-not (Test-Path -LiteralPath $state.LastDownload)) 'Interrupted owned downloads are cleaned up'
    $state.DownloadThrows = $false; $state.DownloadCollision = $true
    Assert-Throws { Save-BuilderPowerShellInstaller $info $destination -Confirm:$false } 'CreateNew collision' 'A creation collision fails without overwriting'
    Assert-True ((Get-Content -LiteralPath $state.LastDownload -Raw) -eq 'Existing unrelated race fixture') 'A failed create never deletes an unowned file'
    $state.DownloadCollision = $false
    $info.DownloadUri = 'https://github.com/attacker/PowerShell/releases/download/v7.6.10/PowerShell-7.6.10-win-x64.msi'
    Assert-Throws { Save-BuilderPowerShellInstaller $info $destination -Confirm:$false } 'allowed official' 'Repository lookalike download URLs are rejected'

    $processBefore = $state.ProcessCalls; $signatureBefore = $state.SignatureCalls
    $installOptions = @{ InstallerPath = $verified; ExpectedSha256 = $info.Sha256; Confirm = $false }
    Invoke-BuilderPowerShellInstall @installOptions -WhatIf
    Assert-True ($state.ProcessCalls -eq $processBefore -and $state.SignatureCalls -eq $signatureBefore) 'Install WhatIf does not run signature verification or an installer'
    Assert-Throws { Invoke-BuilderPowerShellInstall -InstallerPath $verified -ExpectedSha256 ('0' * 64) -Confirm:$false } 'SHA256 does not match' 'Installation checks the expected digest again'
    Assert-True ($state.ProcessCalls -eq $processBefore) 'A different MSI cannot reach the installation step'
    $install = Invoke-BuilderPowerShellInstall @installOptions
    Assert-True ($install.ExitCode -eq 0 -and -not $install.RebootRequired -and $state.LastElevate) 'Success returns without reboot and requests elevation when needed'
    $state.IsAdmin = $true; $state.ExitCode = 3010
    $install = Invoke-BuilderPowerShellInstall @installOptions
    Assert-True ($install.RebootRequired -and -not $state.LastElevate) '3010 reports reboot required without relaunching an elevated prompt'
    $state.ExitCode = 1602
    Assert-Throws { Invoke-BuilderPowerShellInstall @installOptions } 'cancelled' 'MSI cancellation is reported'
    $state.ExitCode = 1641
    Assert-Throws { Invoke-BuilderPowerShellInstall @installOptions } 'unexpectedly initiated' 'Unexpected initiated restart is not silently accepted'
    $state.ExitCode = 1603
    Assert-Throws { Invoke-BuilderPowerShellInstall @installOptions } '1603' 'MSI failure includes its exit code'
    $state.UacCancel = $true
    Assert-Throws { Invoke-BuilderPowerShellInstall @installOptions } 'cancelled at the Windows elevation' 'UAC cancellation is reported as cancellation'

    # Validate the real process wrapper's argument construction with Start-Process mocked.
    Import-Module $modulePath -Force
    $module = Get-Module ServerBuilder.Setup
    & $module {
        param($State)
        $script:SetupTestState = $State
        function script:Start-Process {
            param($FilePath, $ArgumentList, $Wait, $PassThru, $WindowStyle, $ErrorAction, $Verb)
            $script:SetupTestState.StartOptions = @{ FilePath=$FilePath; Arguments=$ArgumentList; Wait=$Wait; PassThru=$PassThru; WindowStyle=$WindowStyle; Verb=$Verb }
            [pscustomobject]@{ ExitCode=0 }
        }
        Start-SetupMsi -InstallerPath 'C:\Path With Spaces\PowerShell.msi' -Elevate $true | Out-Null
    } $state
    Assert-True ($state.StartOptions.Arguments -like '/i "C:\Path With Spaces\PowerShell.msi" *') 'MSI path is explicitly quoted'
    Assert-True ($state.StartOptions.Arguments -match '/norestart' -and $state.StartOptions.Arguments -match 'ENABLE_PSREMOTING=0') 'MSI disables automatic restart and remoting'
    Assert-True ($state.StartOptions.Arguments -match 'ADD_PATH=1' -and $state.StartOptions.Arguments -match 'REGISTER_MANIFEST=1' -and $state.StartOptions.Arguments -match '/L\*v "') 'MSI configures PATH, event manifest and a quoted install log'
    Assert-True ($state.StartOptions.Verb -eq 'RunAs' -and $state.StartOptions.Wait -and $state.StartOptions.PassThru) 'Elevation waits and retrieves the installer exit code'

    Write-Output "Setup tests passed: $script:passed assertions. Network, signatures, version execution, MSI processes and elevation were mocked."
}
finally {
    $env:PROCESSOR_ARCHITECTURE = $oldArchitecture
    $env:PROCESSOR_ARCHITEW6432 = $oldWowArchitecture
    Remove-Module ServerBuilder.Setup -Force -ErrorAction SilentlyContinue
    Import-Module $modulePath -Force
    $resolved = [IO.Path]::GetFullPath($root)
    $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolved.StartsWith($parent, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved).StartsWith('AsbSetup-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
