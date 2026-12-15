#requires -Version 7.2
# Simulate Retail Prices responses, including pagination and partial outages.
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Core.psm1') -Force
$module = Import-Module (Join-Path $PSScriptRoot '../Modules/ServerBuilder.Azure.psm1') -Force -PassThru
$plan = @{ OsType='Windows'; Location='australiaeast'; VmSize='Standard_D2s_v5'; OsDiskType='StandardSSD_LRS'; OsDiskSizeGB=127 }
$passed = 0
function Assert-Price([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:passed++
}
$base = @{
    type='Consumption'; unitOfMeasure='1 Hour'; armRegionName=$plan.Location; currencyCode='USD'; isPrimaryMeterRegion=$true
    tierMinimumUnits=0; effectiveStartDate='2020-01-01T00:00:00Z'; armSkuName=$plan.VmSize; skuName='D2s v5'; meterName='D2s v5'
}
$linux = $base + @{ productName='Virtual Machines Dsv5 Series'; retailPrice=0.1 }
$windows = $base + @{ productName='Virtual Machines Dsv5 Series Windows'; retailPrice=0.2 }
$disk = $base + @{ productName='Standard SSD Managed Disks'; retailPrice=12.34 }
$disk.unitOfMeasure='1/Month'; $disk.skuName='E10 LRS'; $disk.meterName='E10 LRS Disk'
$fixture = @{ Vm=@($linux); Second=@($windows); Disk=@($disk); FailDisk=$false }
foreach ($override in @(
    @{skuName='D2s v5 Spot'}, @{meterName='D2s v5 Low Priority'}, @{type='DevTestConsumption'}, @{type='Reservation'},
    @{unitOfMeasure='1/Month'}, @{effectiveStartDate='2100-01-01'}, @{currencyCode='AUD'}, @{armRegionName='eastus'},
    @{armSkuName='Standard_D4s_v5'}, @{isPrimaryMeterRegion=$false}, @{tierMinimumUnits=20}
)) {
    $other = $windows.Clone()
    $other.retailPrice = 0.001
    foreach ($key in $override.Keys) { $other[$key] = $override[$key] }
    $fixture.Vm += $other
}
try {
    & $module {
        param($Fixture)
        $script:fixture = $Fixture
        function script:Invoke-RestMethod {
            [CmdletBinding()]param([uri]$Uri, $TimeoutSec, $MaximumRedirection)
            if ($Uri.Host -ne 'prices.azure.com') { throw 'Unexpected pricing host' }
            if ($Uri.Query -eq '?page=2') { return @{ Items=$script:fixture.Second; NextPageLink='' } }
            $query = [uri]::UnescapeDataString($Uri.Query)
            if ($query -like "*serviceName eq 'Virtual Machines'*") {
                return @{ Items=$script:fixture.Vm; NextPageLink='https://prices.azure.com/api/retail/prices?page=2' }
            }
            if ($script:fixture.FailDisk) { throw 'Synthetic pricing outage' }
            return @{ Items=$script:fixture.Disk; NextPageLink='' }
        }
    } $fixture
    $price = Get-BuilderRetailEstimate $plan
    Assert-Price ($price.HourlyRate -eq 0.2d -and $price.ComputeMonthly -eq 146 -and $price.TotalMonthly -eq 158.34d) 'Windows uses the paginated on-demand hourly rate and adds the monthly disk once'
    Assert-Price ($price.DiskTier -eq 'E10 LRS' -and $price.Currency -eq 'USD') '127 GiB selects the 128 GiB standard tier'
    $plan.DataDisks = @(@{SizeGiB=128;Type='StandardSSD_LRS'}) * 2
    $price = Get-BuilderRetailEstimate $plan
    Assert-Price ($price.DataDiskMonthly -eq 24.68d -and $price.TotalMonthly -eq 183.02d) 'Bill each data disk in addition to the OS disk'
    $plan.DataDisks = @()
    $plan.OsType='Linux'
    Assert-Price ((Get-BuilderRetailEstimate $plan).ComputeMonthly -eq 73) 'Ubuntu uses the base VM price'
    $plan.OsDiskType='Premium_LRS'; $plan.OsDiskSizeGB=129
    $disk.productName='Premium SSD Managed Disks'; $disk.skuName='P15 LRS'; $disk.meterName='P15 LRS Disk'
    $blob = $disk.Clone(); $blob.productName='Premium Page Blob'; $blob.retailPrice=9
    $fixture.Disk += $blob
    $price = Get-BuilderRetailEstimate $plan
    Assert-Price ($price.DiskTier -eq 'P15 LRS' -and $price.DiskMonthly -eq 12.34d) '129 GiB rounds up to P15 and excludes page blob pricing'
    $fixture.FailDisk=$true
    $price = Get-BuilderRetailEstimate $plan
    Assert-Price ($null -eq $price.DiskMonthly -and $null -eq $price.TotalMonthly -and $price.ComputeMonthly -eq 73) 'Missing disk price preserves known compute and withholds the total'
    $fixture.FailDisk=$false
    $conflict = $linux.Clone(); $conflict.retailPrice=0.3; $fixture.Vm += $conflict
    $price = Get-BuilderRetailEstimate $plan
    Assert-Price ($null -eq $price.HourlyRate -and $null -eq $price.TotalMonthly -and $price.DiskMonthly -eq 12.34d) 'Ambiguous VM rates cannot produce a quote'
    Write-Output "PASS: $passed retail estimate checks (offline meter fixtures)."
} finally { Remove-Module $module -Force }
