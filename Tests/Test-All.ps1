#requires -Version 7.2
[CmdletBinding()]
param([switch]$SkipGui)
$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$files = @(Get-ChildItem -LiteralPath $project -Recurse -File | Where-Object { $_.Extension -in '.ps1','.psm1' })
foreach ($file in $files) {
    $tokens = $null; $parseErrors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw "Syntax errors in $($file.FullName): $($parseErrors.Message -join '; ')" }
}
Write-Output "PASS: PowerShell syntax ($($files.Count) files)."
foreach ($test in 'Test-Core.ps1','Test-Packages.ps1','Test-Azure.ps1') { & (Join-Path $PSScriptRoot $test) }
if (-not $SkipGui) {
    & (Join-Path $project 'Start-AzureServerBuilder.ps1') -Demo -SmokeTest
}
Write-Output 'PASS: All requested offline checks. Azure resources were not accessed.'
