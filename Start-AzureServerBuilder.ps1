#requires -Version 7.2
# Compatibility entry point for shortcuts and scripts that use the original name.
[CmdletBinding()]
param(
    [string]$CatalogPath,
    [switch]$Demo,
    [switch]$SmokeTest,
    [string]$ScreenshotPath
)

& (Join-Path $PSScriptRoot 'Start-AzureVMBuildKit.ps1') @PSBoundParameters
