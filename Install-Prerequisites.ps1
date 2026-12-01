#requires -Version 7.2
[CmdletBinding(SupportsShouldProcess)]
param()
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'The GUI requires Windows.' }
Import-Module (Join-Path $PSScriptRoot 'Modules/ServerBuilder.Azure.psm1') -Force
Install-BuilderAzModule @PSBoundParameters
