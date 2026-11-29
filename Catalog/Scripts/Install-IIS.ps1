# Runs inside a Windows Server guest as SYSTEM. Do not reboot in package scripts.
$ErrorActionPreference = 'Stop'
Import-Module ServerManager -ErrorAction Stop
$feature = Get-WindowsFeature -Name Web-Server -ErrorAction Stop
if ($feature.Installed) {
    [pscustomobject]@{ RebootRequired = $false; Message = 'IIS is already installed.' }
    return
}
$result = Install-WindowsFeature -Name Web-Server -IncludeManagementTools -ErrorAction Stop
if (-not $result.Success) { throw 'IIS installation did not succeed.' }
[pscustomobject]@{
    RebootRequired = ([string]$result.RestartNeeded -eq 'Yes')
    Message = 'IIS installed. Configure sites, certificates, and network access separately.'
}
