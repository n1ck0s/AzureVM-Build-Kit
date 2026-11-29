$ErrorActionPreference = 'Stop'
Import-Module ServerManager -ErrorAction Stop
$feature = Get-WindowsFeature -Name FS-FileServer -ErrorAction Stop
if ($feature.Installed) {
    [pscustomobject]@{ RebootRequired = $false; Message = 'File Server is already installed.' }
    return
}
$result = Install-WindowsFeature -Name FS-FileServer -IncludeManagementTools -ErrorAction Stop
if (-not $result.Success) { throw 'File Server installation did not succeed.' }
[pscustomobject]@{
    RebootRequired = ([string]$result.RestartNeeded -eq 'Yes')
    Message = 'File Server installed. Configure data disks, shares, and permissions separately.'
}
