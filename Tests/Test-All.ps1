#requires -Version 7.2
[CmdletBinding()]
param(
    [switch]$SkipGui,
    [switch]$SkipLinuxRunner,
    [string]$BashPath,
    [string]$PythonPath
)
$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$files = @(Get-ChildItem -LiteralPath $project -Recurse -File | Where-Object { $_.Extension -in '.ps1','.psm1' })
foreach ($file in $files) {
    $tokens = $null; $parseErrors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw "Syntax errors in $($file.FullName): $($parseErrors.Message -join '; ')" }
}
Write-Output "PASS: PowerShell syntax ($($files.Count) files)."
foreach ($test in 'Test-Setup.ps1','Test-Bootstrap.ps1','Test-AzModuleSetup.ps1','Test-Core.ps1','Test-DiskSafety.ps1','Test-Packages.ps1','Test-RetailEstimate.ps1','Test-Azure.ps1') { & (Join-Path $PSScriptRoot $test) }
if ($SkipLinuxRunner) {
    Write-Warning 'SKIPPED: Synthetic Linux runner execution (-SkipLinuxRunner).'
} else {
    $runnerOptions = @{}
    if ($BashPath) { $runnerOptions.BashPath = $BashPath }
    if ($PythonPath) { $runnerOptions.PythonPath = $PythonPath }
    & (Join-Path $PSScriptRoot 'Test-LinuxRunner.ps1') @runnerOptions
}
if (-not $SkipGui) {
    & (Join-Path $project 'Start-AzureVMBuildKit.ps1') -Demo -SmokeTest
}
Write-Output 'PASS: All requested offline checks. Azure resources were not accessed.'
