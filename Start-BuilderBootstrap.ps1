#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Demo,
    [string]$CatalogPath,
    [switch]$SmokeTest,
    [string]$ScreenshotPath,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$script:BuilderBootstrapRoot = $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Modules\ServerBuilder.Setup.psm1') -Force

function Request-BuilderPowerShellSetup {
    $answer = Read-Host 'PowerShell 7.2 or later is required. Download and install Microsoft PowerShell 7 LTS now? [y/N]'
    return ([string]$answer).Trim() -match '^(?i:y|yes)$'
}

function Invoke-BuilderSetupStep {
    & (Join-Path $script:BuilderBootstrapRoot 'Install-PowerShell7.ps1')
}

function Invoke-BuilderProcess {
    param([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string[]]$ArgumentList)
    & $FilePath @ArgumentList | Out-Host
    return [int]$LASTEXITCODE
}

function Invoke-BuilderBootstrap {
    [CmdletBinding()]
    param(
        [switch]$Demo,
        [string]$CatalogPath,
        [switch]$SmokeTest,
        [string]$ScreenshotPath,
        [switch]$NonInteractive
    )
    $runtime = Find-BuilderPowerShell
    if (-not $runtime) {
        if ($NonInteractive) {
            Write-Host 'PowerShell 7.2 or later was not found. Run Install-PowerShell7.cmd, then launch the builder again.'
            return 2
        }
        if (-not (Request-BuilderPowerShellSetup)) {
            Write-Host 'Setup skipped. Run Install-PowerShell7.cmd when you are ready.'
            return 0
        }
        $setup = Invoke-BuilderSetupStep
        if (-not $setup) { throw 'PowerShell setup did not return a result.' }
        if ($setup.RebootRequired) { return 3010 }
        # Search the standard install directory as well as PATH, which may still be stale.
        $runtime = Find-BuilderPowerShell
        if (-not $runtime) { throw 'PowerShell 7.2 or later was not found after setup. Run Install-PowerShell7.cmd and check the installer result.' }
    }
    $arguments = @('-NoLogo', '-NoProfile', '-STA', '-File', (Join-Path $script:BuilderBootstrapRoot 'Start-AzureServerBuilder.ps1'))
    if ($Demo) { $arguments += '-Demo' }
    if ($CatalogPath) { $arguments += @('-CatalogPath', $CatalogPath) }
    if ($SmokeTest) { $arguments += '-SmokeTest' }
    if ($ScreenshotPath) { $arguments += @('-ScreenshotPath', $ScreenshotPath) }
    return Invoke-BuilderProcess -FilePath $runtime.Path -ArgumentList $arguments
}

if ($MyInvocation.InvocationName -ne '.') {
    try { exit (Invoke-BuilderBootstrap @PSBoundParameters) }
    catch { Write-Error -Message $_.Exception.Message -ErrorAction Continue; exit 1 }
}
