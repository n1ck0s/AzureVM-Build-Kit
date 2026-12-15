# Exercise only the read-only resolver in isolation with synthetic hardware.
$ErrorActionPreference = 'Stop'
$source = Get-Content (Join-Path $PSScriptRoot '../Guests/Initialize-DataDisks.ps1') -Raw
$ast = [scriptblock]::Create($source).Ast
$resolver = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Resolve-BlankDisk' }, $true)
. ([scriptblock]::Create($resolver.Extent.Text))
function Get-CimInstance { $devices }
function Get-Disk { param($Number) $fakeDisk }
function Get-PSDrive { param($Name,$ErrorAction) }
function Get-Volume { $volumes }
$devices = @(@{SCSIPort=2; SCSITargetId=0; SCSILogicalUnit=1; Index=5})
$volumes = @()
$fakeDisk = @{BusType='SCSI'; IsBoot=$false; IsSystem=$false; IsReadOnly=$false; PartitionStyle='RAW'; NumberOfPartitions=0; Size=128GB; Number=5}
$request = @{Lun=1; SizeGiB=128; Target='E'}
if ((Resolve-BlankDisk $request).Number -ne 5) { throw 'Blank disk not found.' }
function Assert-Refused {
    try { [void](Resolve-BlankDisk $request) } catch { return }
    throw 'Unsafe Windows disk accepted.'
}
$invalid = @{IsBoot=$true; IsSystem=$true; IsReadOnly=$true; PartitionStyle='GPT'; NumberOfPartitions=1; Size=32GB; BusType='NVMe'}
foreach ($field in $invalid.Keys) {
    $original = $fakeDisk[$field]
    $fakeDisk[$field] = $invalid[$field]
    Assert-Refused
    $fakeDisk[$field] = $original
}
$volumes = @(@{ DriveLetter='E' })
Assert-Refused
$volumes = @()
$devices *= 2
Assert-Refused
Write-Output 'PASS: Windows guest disk selection with synthetic disks and volumes.'
