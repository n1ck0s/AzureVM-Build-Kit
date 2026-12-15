function New-BuilderDiskScript($Targets, $OsType) {
    $file = if ($OsType -eq 'Windows') { 'Initialize-DataDisks.ps1' } else { 'Initialize-DataDisks.sh' }
    $template = Get-Content -LiteralPath (Join-Path $PSScriptRoot "../Guests/$file") -Raw -ErrorAction Stop
    $json = ConvertTo-Json -InputObject @($Targets | ForEach-Object {
        @{ Lun=$_.Lun; SizeGiB=$_.SizeGiB; Target=$_.Target }
    }) -Compress
    $template.Replace('__DISKS__', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))).Replace("`r`n","`n")
}

function Invoke-BuilderDiskSetup($Plan, $Context, $Targets, $CommandId, $ScriptText) {
    $vm = Get-AzVM -ResourceGroupName $Plan.ResourceGroupName -Name $Plan.VmName -DefaultProfile $Context -ErrorAction Stop
    $base = "/subscriptions/$($Plan.SubscriptionId)/resourceGroups/$($Plan.ResourceGroupName)/providers/Microsoft.Compute"
    if ($vm.Id -ne "$base/virtualMachines/$($Plan.VmName)") { throw 'Unexpected VM identity. Disk setup stopped.' }
    foreach ($entry in $Targets) {
        $matchesAtLun = @($vm.StorageProfile.DataDisks | Where-Object { $null -ne $_.Lun -and $_.Lun -eq $entry.Lun })
        if ($matchesAtLun.Count -ne 1 -or $matchesAtLun[0].ManagedDisk.Id -ne "$base/disks/$($entry.Name)" -or
            $matchesAtLun[0].CreateOption -ne 'Empty' -or $matchesAtLun[0].DiskSizeGB -ne $entry.SizeGiB -or
            $matchesAtLun[0].ManagedDisk.StorageAccountType -ne $entry.Type) {
            throw "Could not verify new data disk at LUN $($entry.Lun). No formatting requested from the guest."
        }
    }
    foreach ($entry in $Targets) { $entry.Status = 'Unverified' }
    $result = Invoke-AzVMRunCommand -ResourceGroupName $Plan.ResourceGroupName -VMName $Plan.VmName -CommandId $CommandId -ScriptString $ScriptText -DefaultProfile $Context -ErrorAction Stop
    $output = @($result.Value | ForEach-Object { $_.Message }) -join "`n"
    foreach ($entry in $Targets) {
        if ($output -match "(?m)^ASB_DISK_READY:$($entry.Lun)\r?$") { $entry.Status = 'Ready' }
    }
    if ($output -notmatch '(?m)^ASB_DISKS_OK\r?$' -or @($Targets | Where-Object { $_.Status -ne 'Ready' }).Count) {
        throw 'Data disk setup could not be verified. Inspect guest disk state before making further changes. Applications were not installed.'
    }
}
