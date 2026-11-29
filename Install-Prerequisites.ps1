#requires -Version 7.2
[CmdletBinding(SupportsShouldProcess)]
param()
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'The GUI requires Windows.' }
foreach ($name in 'Az.Accounts','Az.Resources','Az.Compute','Az.Network') {
    if ($PSCmdlet.ShouldProcess("$name from PSGallery", 'Install module for current user')) {
        Install-Module -Name $name -Repository PSGallery -Scope CurrentUser -AllowClobber -ErrorAction Stop
    }
}
Write-Output 'Prerequisite step finished. Run Start-Builder.cmd to open the desktop application.'
