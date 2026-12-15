# Private report schema. Only project typed or constrained fields into this record.
# Never attach a plan, Azure object, Run Command result, exception or log to it.
function Get-ReportText($Value, [string]$Pattern = '^[A-Za-z0-9_.()-]{1,128}$') {
    if ($Value -is [string] -and $Value -match $Pattern) { return $Value }
    return $null
}

function Get-ReportNumber($Value) {
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [decimal] -or $Value -is [double]) {
        if ($Value -ge 0 -and $Value -le [decimal]::MaxValue) { return [decimal]$Value }
    }
    return $null
}

function New-BuilderReport($Plan, $Review) {
    $subnetPattern = '^/subscriptions/[a-f0-9-]{36}/resourceGroups/[\w.()-]+/providers/Microsoft\.Network/virtualNetworks/[\w.-]+/subnets/[\w.-]+$'
    $subscription = [guid]::Empty
    $subscriptionId = if ([guid]::TryParse([string](Get-BuilderValue $Plan 'SubscriptionId'), [ref]$subscription)) { $subscription.ToString() }
    $os = Get-BuilderValue $Plan 'OsType'
    if ((Get-BuilderValue $Plan 'SchemaVersion') -eq 1) { $os = 'Windows' }
    $target = [ordered]@{
        VmName = Get-ReportText (Get-BuilderValue $Plan 'VmName') '^[a-z0-9-]{1,15}$'
        SubscriptionId = $subscriptionId
        ResourceGroup = Get-ReportText (Get-BuilderValue $Plan 'ResourceGroupName') '^[\p{L}\p{Nd}_().-]{1,90}$'
        Region = Get-ReportText (Get-BuilderValue $Plan 'Location')
        Size = Get-ReportText (Get-BuilderValue $Plan 'VmSize')
        OperatingSystem = Get-ReportText $os '^(Windows|Linux)$'
        ImageOffer = if ($os -eq 'Windows') { 'WindowsServer' } else { Get-ReportText (Get-BuilderValue $Plan 'ImageOffer') }
        ImageSku = Get-ReportText (Get-BuilderValue $Plan 'ImageSku')
        ImageVersion = 'latest'
        DiskType = Get-ReportText (Get-BuilderValue $Plan 'OsDiskType')
        DiskGiB = Get-ReportNumber (Get-BuilderValue $Plan 'OsDiskSizeGB')
        SubnetId = Get-ReportText (Get-BuilderValue $Plan 'SubnetId') $subnetPattern
        Role = Get-ReportText (Get-BuilderValue $Plan 'RoleId')
    }
    $snapshot = $null
    if ($Review) {
        $cost = Get-BuilderValue $Review 'Cost'
        $quota = Get-BuilderValue $Review 'Quota'
        $snapshot = [ordered]@{
            CheckedUtc = if ((Get-BuilderValue $Review 'CheckedUtc') -is [datetimeoffset]) { $Review.CheckedUtc.UtcDateTime.ToString('o') }
            ApprovedUtc = if ((Get-BuilderValue $Review 'ApprovedUtc') -is [datetimeoffset]) { $Review.ApprovedUtc.UtcDateTime.ToString('o') }
            Currency = Get-ReportText (Get-BuilderValue $cost 'Currency') '^USD$'
            HoursPerMonth = Get-ReportNumber (Get-BuilderValue $cost 'Hours')
            ComputeMonthly = Get-ReportNumber (Get-BuilderValue $cost 'ComputeMonthly')
            DiskMonthly = Get-ReportNumber (Get-BuilderValue $cost 'DiskMonthly')
            DataDiskMonthly = Get-ReportNumber (Get-BuilderValue $cost 'DataDiskMonthly')
            TotalMonthly = Get-ReportNumber (Get-BuilderValue $cost 'TotalMonthly')
            QuotaStatus = Get-ReportText (Get-BuilderValue $quota 'Status') '^(Sufficient|Insufficient|Unknown)$'
            Family = Get-ReportText (Get-BuilderValue $quota 'Family')
        }
        foreach ($field in 'RequiredCores','RegionalUsed','RegionalLimit','FamilyUsed','FamilyLimit') {
            $snapshot[$field] = Get-ReportNumber (Get-BuilderValue $quota $field)
        }
    }
    [ordered]@{
        SchemaVersion = 1; BuildId = [guid]::NewGuid().ToString('N'); StartedUtc = [datetime]::UtcNow.ToString('o'); FinishedUtc = $null
        Outcome = 'Failed'; Stage = 'Preflight'; DeploymentId = $null; Target = $target
        Infrastructure = [ordered]@{ VmState='Not submitted'; VmId=$null; Region=$null; Size=$null; ImagePublisher=$null; ImageOffer=$null; ImageSku=$null; ImageVersion=$null; DiskType=$null; DiskGiB=$null; SubnetId=$null; PrivateIp=$null }
        DataDisks = @()
        ConfirmedResources = @(); ApprovedReview = $snapshot; RebootRequired = $null
        GuestLogDirectory = if ($os -in 'Windows','Linux') { Get-BuilderGuestLogPath -OsType $os }
        Packages = @(foreach ($id in @(Get-BuilderValue $Plan 'PackageIds')) {
            if (Get-ReportText $id '^[a-z][a-z0-9-]{0,63}$') { [ordered]@{ Id=$id; CatalogVersion=$null; Status='Not started'; ExitCode=$null } }
        })
    }
}

function Set-BuilderObservedVm($Report, $Plan, $Context) {
    # VM inventory is supplemental. A read failure must preserve the deployment outcome.
    try {
        $vm = Get-AzVM -ResourceGroupName $Plan.ResourceGroupName -Name $Plan.VmName -DefaultProfile $Context -ErrorAction Stop
        $actual = $Report.Infrastructure
        if (-not $vm -or (Get-BuilderValue $vm 'Id') -ne $actual.VmId) { return }
        $actual.Region = Get-ReportText (Get-BuilderValue $vm 'Location')
        $actual.Size = Get-ReportText (Get-BuilderValue (Get-BuilderValue $vm 'HardwareProfile') 'VmSize')
        $storage = Get-BuilderValue $vm 'StorageProfile'
        $image = Get-BuilderValue $storage 'ImageReference'
        $actual.ImagePublisher = Get-ReportText (Get-BuilderValue $image 'Publisher')
        $actual.ImageOffer = Get-ReportText (Get-BuilderValue $image 'Offer')
        $actual.ImageSku = Get-ReportText (Get-BuilderValue $image 'Sku')
        $version = Get-BuilderValue $image 'ExactVersion'
        if (-not $version) { $version = Get-BuilderValue $image 'Version' }
        if ($version -ne 'latest') { $actual.ImageVersion = Get-ReportText $version }
        $disk = Get-BuilderValue $storage 'OsDisk'
        $actual.DiskGiB = Get-ReportNumber (Get-BuilderValue $disk 'DiskSizeGB')
        $actual.DiskType = Get-ReportText (Get-BuilderValue (Get-BuilderValue $disk 'ManagedDisk') 'StorageAccountType')
    } catch { Write-Verbose 'Additional VM inventory was unavailable.' }
}

function Set-BuilderArmEvidence($Report, $Plan, $Context, $Deployment) {
    $base = "/subscriptions/$($Report.Target.SubscriptionId)/resourceGroups/$($Report.Target.ResourceGroup)/providers"
    $vmId = "$base/Microsoft.Compute/virtualMachines/$($Report.Target.VmName)"
    if ($Deployment) {
        # The kit's templates create this VM, NIC, NSG and OS disk together.
        $Report.Infrastructure.VmState = 'Created'
        $Report.Infrastructure.VmId = $vmId
        $outputs = Get-BuilderValue $Deployment 'Outputs'
        $ip = $null
        $value = Get-BuilderValue (Get-BuilderValue $outputs 'privateIpAddress') 'Value'
        if ([ipaddress]::TryParse([string]$value, [ref]$ip) -and $ip.AddressFamily -eq 'InterNetwork') { $Report.Infrastructure.PrivateIp = $ip.ToString() }
        $subnet = Get-BuilderValue (Get-BuilderValue $outputs 'subnetId') 'Value'
        if ($subnet -and $subnet -eq $Report.Target.SubnetId) { $Report.Infrastructure.SubnetId = $Report.Target.SubnetId }
    }
    $allowedIds = @($vmId, "$base/Microsoft.Network/networkInterfaces/$($Plan.VmName)-nic",
        "$base/Microsoft.Network/networkSecurityGroups/$($Plan.VmName)-nsg", "$base/Microsoft.Compute/disks/$($Plan.VmName)-osdisk")
    foreach ($entry in $Report.DataDisks) {
        $allowedIds += "$base/Microsoft.Compute/disks/$($entry.Name)"
        if ($Deployment) { $entry.Status = 'Attached' }
    }
    if ($Deployment) { $Report.ConfirmedResources = $allowedIds }
    else {
        # Correlate partial resources with THIS submission. Looking up a VM by name
        # alone could accidentally attribute another admin's VM to a failed build.
        try {
            # The operations REST response distinguishes Create from Read. The
            # flattened Az cmdlet output can omit provisioningOperation.
            $operationsPath = "$($Report.DeploymentId)/operations"
            $path = $operationsPath + '?api-version=2022-09-01'
            $seen = @{}
            while ($path -and -not $seen.ContainsKey($path)) {
                $seen[$path] = $true
                $response = Invoke-AzRestMethod -Method GET -Path $path -DefaultProfile $Context -ErrorAction Stop
                if ($response.StatusCode -ne 200) { break }
                $page = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                foreach ($operation in $page.value) {
                    $detail = Get-BuilderValue $operation 'properties'
                    $id = Get-BuilderValue (Get-BuilderValue $detail 'targetResource') 'id'
                    if ($id -in $allowedIds -and $id -notin $Report.ConfirmedResources -and
                        (Get-BuilderValue $detail 'provisioningOperation') -eq 'Create' -and (Get-BuilderValue $detail 'provisioningState') -eq 'Succeeded') {
                        $Report.ConfirmedResources += [string]$id
                    }
                }
                $next = [uri](Get-BuilderValue $page 'nextLink')
                $path = if ($next -and $next.IsAbsoluteUri -and [uri]::UnescapeDataString($next.AbsolutePath) -eq $operationsPath) { $next.PathAndQuery }
            }
        } catch { Write-Verbose 'Could not verify partial ARM deployment operations.' }
        if ($vmId -in $Report.ConfirmedResources) { $Report.Infrastructure.VmState = 'Created'; $Report.Infrastructure.VmId = $vmId }
    }
    if ($Report.Infrastructure.VmState -eq 'Created') { Set-BuilderObservedVm $Report $Plan $Context }
}

function ConvertTo-ReportHtmlText($Value) {
    if ($null -eq $Value -or [string]$Value -eq '') { return '—' }
    [Net.WebUtility]::HtmlEncode([string]$Value)
}

function ConvertTo-ReportHtmlTable($Fields) {
    $rows = foreach ($key in $Fields.Keys) {
        $label = $key -creplace '(?<=[a-z])(?=[A-Z])',' '
        "<tr><th>$(ConvertTo-ReportHtmlText $label)</th><td>$(ConvertTo-ReportHtmlText $Fields[$key])</td></tr>"
    }
    return '<table>' + ($rows -join '') + '</table>'
}

function Save-BuilderReport($Report, [string]$Directory) {
    $Report.FinishedUtc = [datetime]::UtcNow.ToString('o')
    $summary = [ordered]@{ Outcome=$Report.Outcome; Stage=$Report.Stage; StartedUtc=$Report.StartedUtc; FinishedUtc=$Report.FinishedUtc; BuildId=$Report.BuildId; DeploymentId=$Report.DeploymentId; RebootRequired=$Report.RebootRequired; GuestLogDirectory=$Report.GuestLogDirectory }
    $diskTables = @($Report.DataDisks | ForEach-Object { ConvertTo-ReportHtmlTable $_ }) -join ''
    if (-not $diskTables) { $diskTables = '<p>No data disks requested.</p>' }
    $packageRows = foreach ($package in $Report.Packages) {
        "<tr><td>$(ConvertTo-ReportHtmlText $package.Id)</td><td>$(ConvertTo-ReportHtmlText $package.CatalogVersion)</td><td>$(ConvertTo-ReportHtmlText $package.Status)</td><td>$(ConvertTo-ReportHtmlText $package.ExitCode)</td></tr>"
    }
    $packages = if ($packageRows) { '<table><thead><tr><th>Package</th><th>Catalogue version</th><th>Status</th><th>Exit code</th></tr></thead><tbody>' + ($packageRows -join '') + '</tbody></table>' } else { '<p>No packages selected.</p>' }
    $resources = @($Report.ConfirmedResources | ForEach-Object { '<li>' + (ConvertTo-ReportHtmlText $_) + '</li>' })
    $resourceList = if ($resources.Count) { '<ul>' + ($resources -join '') + '</ul>' } else { '<p>No confirmed resource IDs.</p>' }
    $estimate = if ($Report.ApprovedReview) { ConvertTo-ReportHtmlTable $Report.ApprovedReview } else { '<p>No approval snapshot was supplied.</p>' }
    $html = @"
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>As-built report · $(ConvertTo-ReportHtmlText $Report.Target.VmName)</title>
<style>body{max-width:56rem;margin:2rem auto;padding:0 1rem;color:#172b42;font:16px/1.45 "Segoe UI",Arial,sans-serif}header{border-bottom:3px solid #236082}h1{margin:.2rem 0 1rem}h2{font-size:1.2rem;margin:1.6rem 0 .4rem}table{border-collapse:collapse;width:100%}th,td{padding:.35rem .6rem;text-align:left;vertical-align:top;border-bottom:1px solid #dce3e9;overflow-wrap:anywhere}th{background:#f1f5f8}li{overflow-wrap:anywhere}@media print{body{margin:0}tr{break-inside:avoid}h2{break-after:avoid}}</style></head>
<body><header>Azure VM Build Kit<h1>As-built report · $(ConvertTo-ReportHtmlText $Report.Target.VmName)</h1></header>
<h2>Build outcome</h2>$(ConvertTo-ReportHtmlTable $summary)
<h2>Observed infrastructure</h2>$(ConvertTo-ReportHtmlTable $Report.Infrastructure)$resourceList
<h2>Data disks</h2>$diskTables
<h2>Applications</h2>$packages<h2>Requested configuration</h2>$(ConvertTo-ReportHtmlTable $Report.Target)
<h2>Approved retail estimate and vCPU quota</h2>$estimate</body></html>
"@
    $root = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($Directory)).FullName
    $stamp = [datetimeoffset]::Parse($Report.StartedUtc).UtcDateTime.ToString('yyyyMMdd-HHmmss')
    $final = Join-Path $root "$stamp-$($Report.BuildId)"
    $staging = Join-Path $root ('.writing-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($staging)
    try {
        [IO.File]::WriteAllText((Join-Path $staging 'build.json'), ($Report | ConvertTo-Json -Depth 8))
        [IO.File]::WriteAllText((Join-Path $staging 'build.html'), $html)
        [IO.Directory]::Move($staging, $final)
    } finally {
        if ([IO.Directory]::Exists($staging)) {
            foreach ($file in 'build.json','build.html') { [IO.File]::Delete((Join-Path $staging $file)) }
            [IO.Directory]::Delete($staging)
        }
    }
    return Join-Path $final 'build.html'
}
