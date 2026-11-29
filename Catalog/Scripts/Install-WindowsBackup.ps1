$ErrorActionPreference = 'Stop'
Import-Module ServerManager -ErrorAction Stop
$feature = Get-WindowsFeature -Name Windows-Server-Backup -ErrorAction Stop
if ($feature.Installed) {
    [pscustomobject]@{ RebootRequired = $false; Message = 'Windows Server Backup is already installed.' }
    return
}
$result = Install-WindowsFeature -Name Windows-Server-Backup -IncludeManagementTools -ErrorAction Stop
if (-not $result.Success) { throw 'Windows Server Backup installation did not succeed.' }
[pscustomobject]@{
    RebootRequired = ([string]$result.RestartNeeded -eq 'Yes')
    Message = 'Backup feature installed. A backup destination and schedule are still required.'
}
