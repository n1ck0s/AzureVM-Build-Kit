#requires -Version 5.1
# All setup and child-process operations are replaced with in-memory test doubles.
# This suite never downloads an installer, starts msiexec, or launches the GUI.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$script:Passed = 0
function Assert-True {
    param([bool]$Condition, [string]$Description)
    if (-not $Condition) { throw "FAIL: $Description" }
    $script:Passed++
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern, [string]$Description)
    try { & $Action | Out-Null } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw "FAIL: $Description. Unexpected error: $($_.Exception.Message)" }
        $script:Passed++
        return
    }
    throw "FAIL: $Description. Expected an exception."
}

$bootstrapPath = Join-Path $project 'Start-BuilderBootstrap.ps1'
$installerPath = Join-Path $project 'Install-PowerShell7.ps1'
$setupModulePath = Join-Path $project 'Modules\ServerBuilder.Setup.psm1'
foreach ($path in @($bootstrapPath, $installerPath, $setupModulePath, $PSCommandPath)) {
    $tokens = $null; $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) "Bootstrap source parses in PowerShell $($PSVersionTable.PSVersion): $([IO.Path]::GetFileName($path))"
    $requiredVersion = $ast.ScriptRequirements.RequiredPSVersion
    Assert-True ($null -eq $requiredVersion -or $requiredVersion -le [version]'5.1') "Bootstrap source accepts Windows PowerShell 5.1: $([IO.Path]::GetFileName($path))"
}

# A dynamic module contains the dot-sourced wrapper and its mocks, avoiding changes
# to commands imported by other tests in the caller's PowerShell session.
$bootstrap = New-Module -Name ('BootstrapTests_' + [guid]::NewGuid().ToString('N')) -ArgumentList $bootstrapPath -ScriptBlock {
    param($Source)
    . $Source
    $script:TestState = @{}
    function script:Find-BuilderPowerShell {
        $script:TestState.FindCalls++
        if ($script:TestState.FindCalls -eq 1) { return $script:TestState.InitialRuntime }
        return $script:TestState.InstalledRuntime
    }
    function script:Request-BuilderPowerShellSetup {
        $script:TestState.PromptCalls++
        return $script:TestState.Approved
    }
    function script:Invoke-BuilderSetupStep {
        $script:TestState.SetupCalls++
        if ($script:TestState.SetupError) { throw $script:TestState.SetupError }
        return $script:TestState.SetupResult
    }
    function script:Invoke-BuilderProcess {
        param([string]$FilePath, [string[]]$ArgumentList)
        $script:TestState.LaunchCalls++
        $script:TestState.LaunchPath = $FilePath
        $script:TestState.LaunchArguments = @($ArgumentList)
        return $script:TestState.LaunchExitCode
    }
}

function Reset-BootstrapFixture {
    & $bootstrap {
        $runtime = [pscustomobject]@{ Path = 'C:\Program Files\PowerShell\7\pwsh.exe'; Version = [version]'7.4.99' }
        $script:TestState = @{
            InitialRuntime = $runtime; InstalledRuntime = $runtime
            Approved = $false; SetupError = $null
            SetupResult = [pscustomobject]@{ PowerShellPath = $runtime.Path; RebootRequired = $false }
            FindCalls = 0; PromptCalls = 0; SetupCalls = 0; LaunchCalls = 0
            LaunchPath = $null; LaunchArguments = @(); LaunchExitCode = 0
        }
    }
}

try {
    Reset-BootstrapFixture
    $exitCode = & $bootstrap { Invoke-BuilderBootstrap }
    $state = & $bootstrap { $script:TestState }
    Assert-True ($exitCode -eq 0 -and $state.LaunchCalls -eq 1) 'An existing suitable runtime launches the builder'
    Assert-True ($state.PromptCalls -eq 0 -and $state.SetupCalls -eq 0) 'An existing runtime needs no prompt, download, or installation'
    Assert-True ($state.LaunchPath -eq $state.InitialRuntime.Path) 'The selected PowerShell executable is used explicitly'
    $expectedArguments = @('-NoLogo', '-NoProfile', '-STA', '-File', (Join-Path $project 'Start-AzureServerBuilder.ps1'))
    Assert-True (($state.LaunchArguments -join "`n") -eq ($expectedArguments -join "`n")) 'Default launch passes the GUI script to an STA PowerShell process'

    Reset-BootstrapFixture
    $catalogPath = 'C:\Package repositories\reviewed & approved\catalog.json'
    $screenshotPath = "C:\Build previews\administrator's preview.png"
    $exitCode = & $bootstrap {
        param($Catalog, $Screenshot)
        Invoke-BuilderBootstrap -Demo -CatalogPath $Catalog -SmokeTest -ScreenshotPath $Screenshot
    } $catalogPath $screenshotPath
    $state = & $bootstrap { $script:TestState }
    $expectedArguments += @('-Demo', '-CatalogPath', $catalogPath, '-SmokeTest', '-ScreenshotPath', $screenshotPath)
    Assert-True ($exitCode -eq 0 -and ($state.LaunchArguments -join "`n") -eq ($expectedArguments -join "`n")) 'Demo, catalog, smoke-test, and screenshot options retain their exact values'

    Reset-BootstrapFixture
    & $bootstrap { $script:TestState.InitialRuntime = $null }
    $exitCode = & $bootstrap { Invoke-BuilderBootstrap }
    $state = & $bootstrap { $script:TestState }
    Assert-True ($exitCode -eq 0 -and $state.PromptCalls -eq 1) 'A declined setup exits cleanly after one prompt'
    Assert-True ($state.SetupCalls -eq 0 -and $state.LaunchCalls -eq 0) 'Declining setup performs no installation or GUI launch'

    Reset-BootstrapFixture
    & $bootstrap { $script:TestState.InitialRuntime = $null }
    $exitCode = & $bootstrap { Invoke-BuilderBootstrap -NonInteractive }
    $state = & $bootstrap { $script:TestState }
    Assert-True ($exitCode -eq 2 -and $state.PromptCalls -eq 0) 'A missing runtime in noninteractive mode returns the documented exit code without prompting'
    Assert-True ($state.SetupCalls -eq 0 -and $state.LaunchCalls -eq 0) 'Noninteractive mode cannot silently download or install PowerShell'

    Reset-BootstrapFixture
    & $bootstrap { $script:TestState.InitialRuntime = $null; $script:TestState.Approved = $true }
    $exitCode = & $bootstrap { Invoke-BuilderBootstrap -Demo }
    $state = & $bootstrap { $script:TestState }
    Assert-True ($exitCode -eq 0 -and $state.SetupCalls -eq 1 -and $state.LaunchCalls -eq 1) 'Accepted setup invokes the setup wrapper once, then launches'
    Assert-True ($state.FindCalls -eq 2 -and $state.LaunchPath -eq $state.InstalledRuntime.Path) 'Successful setup discovers and uses the installed runtime'
    Assert-True ($state.LaunchArguments[-1] -eq '-Demo') 'Demo mode remains selected after installing the runtime'

    Reset-BootstrapFixture
    & $bootstrap {
        $script:TestState.InitialRuntime = $null; $script:TestState.Approved = $true
        $script:TestState.SetupResult.RebootRequired = $true
    }
    $exitCode = & $bootstrap { Invoke-BuilderBootstrap }
    $state = & $bootstrap { $script:TestState }
    Assert-True ($exitCode -eq 3010 -and $state.LaunchCalls -eq 0) 'A required reboot is preserved without launching the GUI'

    Reset-BootstrapFixture
    & $bootstrap {
        $script:TestState.InitialRuntime = $null; $script:TestState.Approved = $true
        $script:TestState.InstalledRuntime = $null
    }
    Assert-Throws { & $bootstrap { Invoke-BuilderBootstrap } } 'PowerShell|runtime|install' 'Setup success cannot launch a runtime that was not discovered'
    Assert-True ((& $bootstrap { $script:TestState.LaunchCalls }) -eq 0) 'An undiscoverable runtime is never launched'

    Reset-BootstrapFixture
    & $bootstrap {
        $script:TestState.InitialRuntime = $null; $script:TestState.Approved = $true
        $script:TestState.SetupError = 'Synthetic installer failure'
    }
    Assert-Throws { & $bootstrap { Invoke-BuilderBootstrap } } 'Synthetic installer failure' 'Installer failures propagate instead of appearing successful'
    Assert-True ((& $bootstrap { $script:TestState.LaunchCalls }) -eq 0) 'A failed installation cannot launch the GUI'

    Reset-BootstrapFixture
    & $bootstrap { $script:TestState.LaunchExitCode = 37 }
    $exitCode = & $bootstrap { Invoke-BuilderBootstrap -NonInteractive }
    Assert-True ($exitCode -eq 37) 'The builder child-process exit code is preserved'
    Assert-True ((& $bootstrap { $script:TestState.PromptCalls + $script:TestState.SetupCalls }) -eq 0) 'Noninteractive mode uses an existing runtime without setup'
} finally {
    Remove-Module $bootstrap -Force -ErrorAction SilentlyContinue
}

$installer = New-Module -Name ('InstallerWrapperTests_' + [guid]::NewGuid().ToString('N')) -ArgumentList $installerPath -ScriptBlock {
    param($Source)
    . $Source
    $script:TestState = @{}
    function script:Find-BuilderPowerShell {
        $script:TestState.FindCalls++
        if ($script:TestState.FindCalls -eq 1) { return $script:TestState.InitialRuntime }
        return $script:TestState.InstalledRuntime
    }
    function script:Get-BuilderPowerShellArchitecture {
        $script:TestState.ArchitectureCalls++
        return 'x64'
    }
    function script:Get-BuilderPowerShellInstallerInfo {
        param([string]$Architecture)
        $script:TestState.InfoCalls++
        $script:TestState.InfoArchitecture = $Architecture
        if ($script:TestState.InfoError) { throw $script:TestState.InfoError }
        return [pscustomobject]@{ Version = '7.4.99'; Architecture = $Architecture; FileName = 'PowerShell-7.4.99-win-x64.msi'; Sha256 = 'a' * 64 }
    }
    function script:Save-BuilderPowerShellInstaller {
        [CmdletBinding(SupportsShouldProcess)]
        param($Info, [string]$DestinationDirectory)
        $script:TestState.SaveCalls++
        $script:TestState.DestinationDirectory = $DestinationDirectory
        if ($script:TestState.SaveError) { throw $script:TestState.SaveError }
        return $script:TestState.VerifiedInstaller
    }
    function script:Invoke-BuilderPowerShellInstall {
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$InstallerPath, [string]$ExpectedSha256)
        $script:TestState.InstallCalls++
        $script:TestState.InstallerPath = $InstallerPath
        $script:TestState.ExpectedSha256 = $ExpectedSha256
        if ($script:TestState.InstallError) { throw $script:TestState.InstallError }
        return $script:TestState.InstallResult
    }
}

function Reset-InstallerFixture {
    & $installer {
        $script:TestState = @{
            InitialRuntime = $null
            InstalledRuntime = [pscustomobject]@{ Path = 'C:\Program Files\PowerShell\7\pwsh.exe'; Version = [version]'7.4.99' }
            ArchitectureCalls = 0; FindCalls = 0; InfoCalls = 0; SaveCalls = 0; InstallCalls = 0
            InfoArchitecture = $null; DestinationDirectory = $null; InstallerPath = $null
            InfoError = $null; SaveError = $null; InstallError = $null
            VerifiedInstaller = 'C:\Offline test fixtures\PowerShell-7.4.99-win-x64.msi'
            InstallResult = [pscustomobject]@{ ExitCode = 0; RebootRequired = $false }
        }
    }
}

try {
    Reset-InstallerFixture
    & $installer { $script:TestState.InitialRuntime = $script:TestState.InstalledRuntime }
    $result = & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false }
    $state = & $installer { $script:TestState }
    Assert-True ($result.AlreadyAvailable -and $result.PowerShellPath -eq $state.InitialRuntime.Path) 'Setup reuses an existing suitable runtime'
    Assert-True (($state.ArchitectureCalls + $state.InfoCalls + $state.SaveCalls + $state.InstallCalls) -eq 0) 'Existing-runtime setup performs no metadata lookup, download, or installation'

    Reset-InstallerFixture
    $result = & $installer { Invoke-BuilderPowerShellSetup -WhatIf }
    $state = & $installer { $script:TestState }
    Assert-True ($null -eq $result) 'Setup WhatIf returns no installed-runtime claim'
    Assert-True (($state.ArchitectureCalls + $state.InfoCalls + $state.SaveCalls + $state.InstallCalls) -eq 0) 'Setup WhatIf does not fetch metadata, download, or install'

    Reset-InstallerFixture
    $result = & $installer { Invoke-BuilderPowerShellSetup -DownloadOnly -WhatIf }
    $state = & $installer { $script:TestState }
    Assert-True ($null -eq $result -and ($state.FindCalls + $state.ArchitectureCalls + $state.InfoCalls + $state.SaveCalls + $state.InstallCalls) -eq 0) 'Download-only WhatIf performs no runtime probe, metadata lookup, download, or installation'

    Reset-InstallerFixture
    $destination = 'C:\Reviewed installers\PowerShell LTS'
    $result = & $installer { param($Directory) Invoke-BuilderPowerShellSetup -DownloadOnly -DestinationDirectory $Directory -Confirm:$false } $destination
    $state = & $installer { $script:TestState }
    Assert-True ($result.DownloadOnly -and $result.InstallerPath -eq $state.VerifiedInstaller -and $null -eq $result.PowerShellPath) 'Download-only returns the verified MSI without claiming an installed runtime'
    Assert-True ($state.SaveCalls -eq 1 -and $state.InstallCalls -eq 0 -and $state.FindCalls -eq 0) 'Download-only saves once and never invokes the installer'
    Assert-True ($state.InfoArchitecture -eq 'x64' -and $state.DestinationDirectory -eq $destination) 'Installer architecture and destination are forwarded unchanged'

    Reset-InstallerFixture
    $result = & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false }
    $state = & $installer { $script:TestState }
    Assert-True (-not $result.AlreadyAvailable -and -not $result.DownloadOnly -and -not $result.RebootRequired -and $result.PowerShellPath -eq $state.InstalledRuntime.Path) 'Successful setup returns the newly discovered runtime'
    Assert-True ($state.SaveCalls -eq 1 -and $state.InstallCalls -eq 1 -and $state.FindCalls -eq 2) 'Setup verifies the download, installs once, then discovers the runtime again'
    Assert-True ($state.InstallerPath -eq $state.VerifiedInstaller -and $state.ExpectedSha256 -eq ('a' * 64)) 'Installation receives the verified MSI and its official release digest'

    Reset-InstallerFixture
    & $installer { $script:TestState.InstallResult = [pscustomobject]@{ ExitCode = 3010; RebootRequired = $true } }
    $result = & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false }
    $state = & $installer { $script:TestState }
    Assert-True ($result.RebootRequired -and $null -eq $result.PowerShellPath -and $state.FindCalls -eq 1) 'Reboot-required setup returns the restart requirement without probing a not-yet-ready runtime'

    Reset-InstallerFixture
    & $installer { $script:TestState.InfoError = 'Synthetic metadata failure' }
    Assert-Throws { & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false } } 'Synthetic metadata failure' 'Installer metadata failures propagate'
    Assert-True ((& $installer { $script:TestState.SaveCalls + $script:TestState.InstallCalls }) -eq 0) 'Failed metadata cannot download or install anything'

    Reset-InstallerFixture
    & $installer { $script:TestState.SaveError = 'Synthetic SHA-256 verification failure' }
    Assert-Throws { & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false } } 'SHA-256 verification failure' 'Installer verification failures propagate'
    Assert-True ((& $installer { $script:TestState.InstallCalls }) -eq 0) 'Failed verification cannot invoke installation'

    Reset-InstallerFixture
    & $installer { $script:TestState.VerifiedInstaller = $null }
    Assert-Throws { & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false } } 'verified file' 'A missing verified download result blocks installation'
    Assert-True ((& $installer { $script:TestState.InstallCalls }) -eq 0) 'An absent installer file is not passed to installation'

    Reset-InstallerFixture
    & $installer { $script:TestState.InstallError = 'Synthetic MSI failure 1603' }
    Assert-Throws { & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false } } 'MSI failure 1603' 'MSI failures propagate instead of returning setup success'

    Reset-InstallerFixture
    & $installer { $script:TestState.InstalledRuntime = $null }
    Assert-Throws { & $installer { Invoke-BuilderPowerShellSetup -Confirm:$false } } 'compatible PowerShell executable was not found' 'Setup cannot claim success if the runtime remains undiscoverable'
} finally {
    Remove-Module $installer -Force -ErrorAction SilentlyContinue
}

# CMD wrappers are checked as text so the suite cannot trigger actual bootstrap or
# setup operations through a second interpreter.
foreach ($entry in @(
    @{ Name = 'Start-Builder.cmd'; Script = 'Start-BuilderBootstrap.ps1' },
    @{ Name = 'Install-PowerShell7.cmd'; Script = 'Install-PowerShell7.ps1' }
)) {
    $cmdText = [IO.File]::ReadAllText((Join-Path $project $entry.Name))
    Assert-True ($cmdText -match ('-File\s+"%~dp0' + [regex]::Escape($entry.Script) + '"\s+%\*')) "$($entry.Name) uses a quoted sibling script path and forwards arguments"
    Assert-True ($cmdText -match '(?is)set\s+"ASB_EXIT=%ERRORLEVEL%".*exit\s+/b\s+%ASB_EXIT%') "$($entry.Name) saves and returns the child exit code"
    Assert-True ($cmdText -match 'WindowsPowerShell\\v1\.0\\powershell\.exe') "$($entry.Name) provides a Windows PowerShell fallback"
}

Write-Output "PASS: $script:Passed bootstrap checks in PowerShell $($PSVersionTable.PSVersion) (mocked setup/process operations; no downloads or installation)."
