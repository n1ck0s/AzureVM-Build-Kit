# Azure Windows guest only. Never infer a disk from its enumeration order.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$requests = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__DISKS__')) | ConvertFrom-Json
function Resolve-BlankDisk($Request) {
    $devices = @(Get-CimInstance Win32_DiskDrive | Where-Object {
        $_.SCSIPort -eq 2 -and $_.SCSITargetId -eq 0 -and $_.SCSILogicalUnit -eq $Request.Lun
    })
    if ($devices.Count -ne 1) { throw 'Cannot uniquely identify the Azure SCSI data disk.' }
    $disk = Get-Disk -Number $devices[0].Index
    if ($disk.BusType -ne 'SCSI' -or $disk.IsBoot -or $disk.IsSystem -or $disk.IsReadOnly -or
        $disk.PartitionStyle -ne 'RAW' -or $disk.NumberOfPartitions -ne 0 -or $disk.Size -ne ($Request.SizeGiB * 1GB) -or
        $Request.Target -cnotmatch '^[E-Z]\z' -or (Get-PSDrive -Name $Request.Target -ErrorAction SilentlyContinue) -or
        (Get-Volume | Where-Object { $_.DriveLetter -eq $Request.Target })) { throw 'Unsafe disk or unavailable drive letter.' }
    return $disk
}
$seen = @{}
foreach ($request in $requests) {
    $disk = Resolve-BlankDisk $request
    if ($seen.ContainsKey($disk.Number)) { throw 'Duplicate disk mapping.' }
    $seen[$disk.Number] = $request.Lun
}
foreach ($request in $requests) {
    $disk = Resolve-BlankDisk $request
    if ($seen[$disk.Number] -ne $request.Lun) { throw 'Disk mapping changed.' }
    if ($disk.IsOffline) {
        Set-Disk -InputObject $disk -IsOffline $false
        $disk = Resolve-BlankDisk $request
    }
    $partition = Initialize-Disk -InputObject $disk -PartitionStyle GPT -PassThru |
        New-Partition -UseMaximumSize -DriveLetter $request.Target
    $volume = Format-Volume -Partition $partition -FileSystem NTFS -Confirm:$false
    if ($volume.FileSystem -ne 'NTFS' -or $volume.DriveLetter -ne $request.Target) { throw 'Failed to verify NTFS volume.' }
    "ASB_DISK_READY:$($request.Lun)"
}
'ASB_DISKS_OK'
