#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$DownloadOnly,
    [string]$DestinationDirectory = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AzureServerBuilder\Downloads')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Modules\ServerBuilder.Setup.psm1') -Force

function Invoke-BuilderPowerShellSetup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$DownloadOnly,
        [string]$DestinationDirectory = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'AzureServerBuilder\Downloads')
    )

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'This setup program requires Windows.' }
    if (-not $DownloadOnly) {
        $existing = Find-BuilderPowerShell
        if ($existing) {
            Write-Host ('PowerShell {0} is available: {1}' -f $existing.Version, $existing.Path)
            return [pscustomobject]@{
                PowerShellPath = $existing.Path; Version = $existing.Version
                InstallerPath = $null; AlreadyAvailable = $true; RebootRequired = $false; DownloadOnly = $false
            }
        }
    }

    $action = if ($DownloadOnly) { 'Download and verify the official PowerShell 7 LTS installer' } else { 'Download, verify and install PowerShell 7 LTS' }
    if (-not $PSCmdlet.ShouldProcess('This Windows workstation', $action)) { return }
    $architecture = Get-BuilderPowerShellArchitecture
    Write-Host "Finding Microsoft's current PowerShell 7 LTS installer for $architecture..."
    $info = Get-BuilderPowerShellInstallerInfo -Architecture $architecture
    Write-Host ('Downloading PowerShell {0}; SHA-256 and Microsoft publisher checks are required.' -f $info.Version)
    $installerPath = Save-BuilderPowerShellInstaller -Info $info -DestinationDirectory $DestinationDirectory -Confirm:$false
    if (-not $installerPath) { throw 'The installer download did not return a verified file.' }
    Write-Host "Verified installer: $installerPath"
    if ($DownloadOnly) {
        return [pscustomobject]@{
            PowerShellPath = $null; Version = $info.Version; InstallerPath = $installerPath
            AlreadyAvailable = $false; RebootRequired = $false; DownloadOnly = $true
        }
    }

    Write-Host 'Starting the Microsoft installer. Windows may request administrator approval.'
    $installation = Invoke-BuilderPowerShellInstall -InstallerPath $installerPath -ExpectedSha256 $info.Sha256 -Confirm:$false
    if (-not $installation) { throw 'The PowerShell installer did not return a result.' }
    if ($installation.RebootRequired) {
        Write-Host 'Installation completed and Windows requires a restart. Restart at a convenient time, then run Start-Builder.cmd.'
        return [pscustomobject]@{
            PowerShellPath = $null; Version = $info.Version; InstallerPath = $installerPath
            AlreadyAvailable = $false; RebootRequired = $true; DownloadOnly = $false
        }
    }
    $installed = Find-BuilderPowerShell
    if (-not $installed) {
        throw 'The installer completed, but a compatible PowerShell executable was not found. Restart Windows if requested and run Start-Builder.cmd again.'
    }
    Write-Host ('PowerShell {0} is ready. Run Start-Builder.cmd to open the application.' -f $installed.Version)
    return [pscustomobject]@{
        PowerShellPath = $installed.Path; Version = $installed.Version; InstallerPath = $installerPath
        AlreadyAvailable = $false; RebootRequired = $false; DownloadOnly = $false
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $result = Invoke-BuilderPowerShellSetup @PSBoundParameters
    if ($result) {
        $result
        if ($result.RebootRequired) { exit 3010 }
    }
}
