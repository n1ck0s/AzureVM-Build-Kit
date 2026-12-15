# Loaded by ServerBuilder.Azure.psm1. Retail prices are public and never need an Azure token.
function Get-BuilderRetailRows {
    param([string]$Filter)
    $next = 'https://prices.azure.com/api/retail/prices?api-version=2023-01-01-preview&$filter=' + [uri]::EscapeDataString($Filter)
    for ($page = 0; $next -and $page -lt 8; $page++) {
        $uri = [uri]$next
        if ($uri.Scheme -ne 'https' -or $uri.Host -ne 'prices.azure.com' -or -not $uri.IsDefaultPort -or $uri.AbsolutePath -ne '/api/retail/prices') {
            throw 'Unexpected retail price page URL.'
        }
        $response = Invoke-RestMethod -Uri $uri -TimeoutSec 12 -MaximumRedirection 0 -ErrorAction Stop
        $response.Items
        $next = $response.NextPageLink
    }
    if ($next) { throw 'Incomplete retail price results.' }
}

function Get-BuilderRetailRate {
    param([string]$Filter, [string]$Unit, [scriptblock]$Match)
    try {
        $rows = @(Get-BuilderRetailRows $Filter)
        $rates = @(foreach ($row in $rows) {
            if ($row.type -ne 'Consumption' -or $row.currencyCode -ne 'USD' -or $row.unitOfMeasure -ne $Unit -or
                $row.isPrimaryMeterRegion -ne $true -or $row.tierMinimumUnits -ne 0 -or $row.retailPrice -le 0 -or
                [datetimeoffset]$row.effectiveStartDate -gt [datetimeoffset]::UtcNow) { continue }
            if (& $Match $row) { [decimal]::Parse([string]$row.retailPrice, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture) }
        })
        $distinct = @($rates | Sort-Object -Unique)
        if ($distinct.Count -eq 1) { return $distinct[0] }
    } catch {
        Write-Verbose "Retail price lookup failed: $($_.Exception.Message)"
    }
    return $null
}

function Get-BuilderRetailEstimate {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Plan)
    $region = ([string]$Plan.Location).Replace("'", "''")
    $vmSize = ([string]$Plan.VmSize).Replace("'", "''")
    $os = Get-BuildOsType -Plan $Plan
    $baseFilter = "armRegionName eq '$region' and priceType eq 'Consumption'"
    $vmFilter = "$baseFilter and serviceName eq 'Virtual Machines' and armSkuName eq '$vmSize'"
    $hourly = Get-BuilderRetailRate $vmFilter '1 Hour' {
        param($row)
        if ($row.armRegionName -ne $Plan.Location -or $row.armSkuName -ne $Plan.VmSize -or "$($row.skuName) $($row.meterName)" -match 'Spot|Low Priority') { return $false }
        if ($os -eq 'Windows') { return $row.productName -like 'Virtual Machines * Windows' }
        return $row.productName -like 'Virtual Machines * Series'
    }

    $rates = @{}
    function Get-DiskQuote($Type, $Size) {
        # Azure bills managed disks at the smallest tier that holds the requested GiB.
        $tiers = [ordered]@{ '4'=1; '8'=2; '16'=3; '32'=4; '64'=6; '128'=10; '256'=15; '512'=20; '1024'=30; '2048'=40; '4096'=50; '8192'=60; '16384'=70; '32767'=80 }
        $capacity = $tiers.Keys | Where-Object { [int]$_ -ge [int]$Size } | Select-Object -First 1
        switch ($Type) {
            'StandardSSD_LRS' { $prefix = 'E'; $product = 'Standard SSD Managed Disks' }
            'Premium_LRS'     { $prefix = 'P'; $product = 'Premium SSD Managed Disks' }
            default { throw "Unsupported disk type '$($Type)'." }
        }
        if (-not $capacity -or $Size -lt 1) { throw 'Unsupported disk capacity for the estimate.' }
        $tier = "$prefix$($tiers[$capacity]) LRS"
        if ($rates.ContainsKey($tier)) { return $rates[$tier] }
        $meter = "$tier Disk"
        $diskFilter = "$baseFilter and serviceName eq 'Storage' and productName eq '$product' and meterName eq '$meter'"
        $disk = Get-BuilderRetailRate $diskFilter '1/Month' {
            param($row)
            $row.armRegionName -eq $Plan.Location -and $row.productName -eq $product -and $row.skuName -eq $tier -and $row.meterName -eq $meter
        }
        $rates[$tier] = @{ Rate=$disk; Tier=$tier; Capacity=$capacity }
        return $rates[$tier]
    }
    $quote = Get-DiskQuote $Plan.OsDiskType $Plan.OsDiskSizeGB
    $disk = $quote.Rate
    $tier = $quote.Tier
    $capacity = $quote.Capacity
    $dataCost = [decimal]0
    foreach ($entry in @(Get-BuilderValue $Plan 'DataDisks' @())) {
        $rate = (Get-DiskQuote $entry.Type $entry.SizeGiB).Rate
        if ($null -eq $rate) { $dataCost = $null; break }
        $dataCost += $rate
    }
    $dataText = if ($null -eq $dataCost) { 'unavailable' } else { 'USD {0:N2}' -f $dataCost }
    $compute = $null
    $total = $null
    $computeText = $diskText = $totalText = 'unavailable'
    if ($null -ne $hourly) { $compute = $hourly * 730; $computeText = 'USD {0:N2}' -f $compute }
    if ($null -ne $disk) { $diskText = 'USD {0:N2}' -f $disk }
    if ($null -ne $compute -and $null -ne $disk -and $null -ne $dataCost) { $total = $compute + $disk + $dataCost; $totalText = 'USD {0:N2}' -f $total }
    [pscustomobject]@{
        Currency = 'USD'; Hours = 730; HourlyRate = $hourly; ComputeMonthly = $compute; DiskMonthly = $disk; DataDiskMonthly = $dataCost; DiskTier = $tier; TotalMonthly = $total
        Summary = "Monthly retail estimate for $($Plan.VmSize) in $($Plan.Location) · $totalText`n$os compute (730 hours)  $computeText    |    OS disk ($tier, $capacity GiB billed)  $diskText    |    Data disks  $dataText`nPay-as-you-go list prices. Excludes discounts, tax, network and disk operations."
    }
}

function Get-BuilderCpuQuota {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Sku, [Parameter(Mandatory)][string]$Location, [Parameter(Mandatory)]$Context)
    $needed = [int]$Sku.Cores
    $family = [string](Get-BuilderValue $Sku 'Family')
    $snapshot = [ordered]@{ RequiredCores=$needed; Family=$family; RegionalUsed=$null; RegionalLimit=$null; FamilyUsed=$null; FamilyLimit=$null; Status='Unknown'; Summary='' }
    try { $usage = @(Get-AzVMUsage -Location $Location -DefaultProfile $Context -ErrorAction Stop) }
    catch {
        $snapshot.Summary = "vCPU quota unavailable in $Location. Check subscription quota read access and retry. $($_.Exception.Message)"
        return [pscustomobject]$snapshot
    }

    $status = 'Sufficient'
    $lines = foreach ($bucket in @(@{ Label = 'Regional'; Id = 'cores' }, @{ Label = "VM family ($family)"; Id = $family })) {
        $entries = @($usage | Where-Object { $bucket.Id -and (Get-BuilderValue (Get-BuilderValue $_ 'Name') 'Value') -eq $bucket.Id })
        $used = $limit = 0L
        if ($entries.Count -ne 1 -or $needed -le 0 -or
            -not [long]::TryParse([string](Get-BuilderValue $entries[0] 'CurrentValue'), [ref]$used) -or
            -not [long]::TryParse([string](Get-BuilderValue $entries[0] 'Limit'), [ref]$limit) -or $used -lt 0 -or $limit -lt 0) {
            if ($status -ne 'Insufficient') { $status = 'Unknown' }
            "$($bucket.Label) vCPU quota unavailable"
            continue
        }
        $remaining = [Math]::Max(0L, $limit - $used)
        $key = if ($bucket.Id -eq 'cores') { 'Regional' } else { 'Family' }
        $snapshot["${key}Used"] = $used
        $snapshot["${key}Limit"] = $limit
        $outcome = 'sufficient'
        if ($remaining -lt $needed) { $status = 'Insufficient'; $outcome = 'insufficient' }
        "$($bucket.Label) vCPUs · $remaining remaining ($used of $limit used), $needed required · $outcome"
    }
    $snapshot.Status = $status
    $snapshot.Summary = $lines -join [Environment]::NewLine
    [pscustomobject]$snapshot
}
