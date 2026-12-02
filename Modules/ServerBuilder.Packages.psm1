Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PackageOsType {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Package)
    if ($Package -is [Collections.IDictionary]) {
        if (-not $Package.Contains('osType')) { return 'Windows' }
        $value = $Package['osType']
    }
    else {
        $property = $Package.PSObject.Properties['osType']
        if ($null -eq $property) { return 'Windows' }
        $value = $property.Value
    }
    if ($value -cnotin @('Windows', 'Linux')) { throw "Invalid osType '$value'; use Windows or Linux." }
    return [string]$value
}

function Get-SafePackageScriptPath {
    param([Parameter(Mandatory)][string]$RootPath, [Parameter(Mandatory)][string]$RelativePath,
        [ValidateSet('Windows','Linux')][string]$OsType = 'Windows')
    $extension = if ($OsType -eq 'Linux') { '.sh' } else { '.ps1' }
    if ([IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -match '(^|[\\/])\.\.([\\/]|$)' -or
        [IO.Path]::GetExtension($RelativePath) -ne $extension) {
        throw "Package script must be a relative $extension path without parent traversal: $RelativePath"
    }
    $root = [IO.Path]::GetFullPath($RootPath).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $full = [IO.Path]::GetFullPath((Join-Path $root $RelativePath))
    if (-not $full.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Package script is outside the catalog: $RelativePath"
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "Package script does not exist: $RelativePath" }
    # Refuse reparse points anywhere in the ancestry, including a linked catalog root.
    $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
    while ($null -ne $item) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Linked/reparse-point package paths are not permitted: $($item.FullName)"
        }
        if ($item -is [IO.FileInfo]) { $item = $item.Directory } else { $item = $item.Parent }
    }
    return $full
}

function Assert-PackageProperty {
    param([object]$Object, [string]$Name, [string]$Context)
    if ($null -eq $Object -or $null -eq $Object.PSObject.Properties[$Name]) {
        throw "$Context is missing '$Name'."
    }
}

function Import-PackageCatalog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CatalogPath)
    if (Test-Path -LiteralPath $CatalogPath -PathType Container) { $CatalogPath = Join-Path $CatalogPath 'catalog.json' }
    $catalogFile = (Get-Item -LiteralPath $CatalogPath -ErrorAction Stop).FullName
    $root = [IO.Path]::GetDirectoryName($catalogFile)
    $raw = Get-Content -LiteralPath $catalogFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    foreach ($property in @('schemaVersion', 'packages', 'roles')) { Assert-PackageProperty $raw $property 'Catalog' }
    if ($raw.schemaVersion -ne 1) { throw 'Only catalog schemaVersion 1 is supported.' }
    $packageMap = @{}
    $packages = @($raw.packages)
    foreach ($package in $packages) {
        foreach ($property in @('id','name','description','version','script','sha256','dependsOn','enabled')) {
            Assert-PackageProperty $package $property 'Package'
        }
        if ($package.id -cnotmatch '^[a-z][a-z0-9-]{0,31}$') { throw "Invalid package id: $($package.id)" }
        if ($packageMap.ContainsKey($package.id)) { throw "Duplicate package id: $($package.id)" }
        if ([string]::IsNullOrWhiteSpace($package.name) -or [string]::IsNullOrWhiteSpace($package.version)) {
            throw "Package '$($package.id)' needs a name and version."
        }
        if ($package.enabled -isnot [bool]) { throw "Package '$($package.id)' enabled must be a JSON boolean." }
        if ($package.dependsOn -isnot [array]) { throw "Package '$($package.id)' dependsOn must be a JSON array." }
        if ($package.sha256 -notmatch '^[a-fA-F0-9]{64}$') { throw "Package '$($package.id)' needs a SHA256 hash." }
        $osType = Get-PackageOsType -Package $package
        $scriptPath = Get-SafePackageScriptPath -RootPath $root -RelativePath $package.script -OsType $osType
        if ((Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256).Hash -ne $package.sha256) {
            throw "Script hash mismatch for '$($package.id)'. Review the script and explicitly update the catalog hash."
        }
        $packageMap[$package.id] = $package
    }
    foreach ($package in $packages) {
        foreach ($dependency in @($package.dependsOn)) {
            if (-not $packageMap.ContainsKey([string]$dependency)) { throw "Package '$($package.id)' has missing dependency '$dependency'." }
            if ((Get-PackageOsType $package) -ne (Get-PackageOsType $packageMap[$dependency])) { throw "Package '$($package.id)' has cross-OS dependency '$dependency'." }
            if ($package.enabled -and -not $packageMap[$dependency].enabled) { throw "Package '$($package.id)' depends on disabled package '$dependency'." }
        }
    }
    $roleIds = @{}
    foreach ($role in @($raw.roles)) {
        foreach ($property in @('id','name','description','packageIds')) { Assert-PackageProperty $role $property 'Role' }
        if ($role.id -cnotmatch '^[a-z][a-z0-9-]{0,31}$' -or $roleIds.ContainsKey($role.id)) { throw "Invalid or duplicate role id: $($role.id)" }
        if ($role.packageIds -isnot [array]) { throw "Role '$($role.id)' packageIds must be a JSON array." }
        $roleOsType = Get-PackageOsType -Package $role
        foreach ($id in $role.packageIds) {
            if (-not $packageMap.ContainsKey([string]$id) -or -not $packageMap[$id].enabled) { throw "Role '$($role.id)' references missing or disabled package '$id'." }
            if ($roleOsType -ne (Get-PackageOsType $packageMap[$id])) { throw "Role '$($role.id)' has cross-OS package '$id'." }
        }
        $roleIds[$role.id] = $true
    }
    $catalog = [pscustomobject]@{
        SchemaVersion = 1
        CatalogPath = $catalogFile
        RootPath = $root
        Packages = $packages
        Roles = @($raw.roles)
    }
    # Validate dependency cycles for the complete catalog, including disabled entries.
    $state = @{}
    function Visit-CatalogDependency([string]$Id) {
        if ($state[$Id] -eq 'visiting') { throw "Package dependency cycle includes '$Id'." }
        if ($state[$Id] -eq 'done') { return }
        $state[$Id] = 'visiting'
        foreach ($dependency in @($packageMap[$Id].dependsOn)) { Visit-CatalogDependency $dependency }
        $state[$Id] = 'done'
    }
    foreach ($id in $packageMap.Keys) { Visit-CatalogDependency $id }
    return $catalog
}

function Resolve-BuildPackages {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Catalog, [AllowEmptyCollection()][string[]]$PackageIds = @(),
        [ValidateSet('Windows','Linux')][string]$OsType = 'Windows')
    $map = @{}
    foreach ($package in $Catalog.Packages) { $map[$package.id] = $package }
    $state = @{}
    $ordered = [Collections.Generic.List[object]]::new()
    function Visit-BuildPackage([string]$Id) {
        if (-not $map.ContainsKey($Id)) { throw "Unknown package '$Id'." }
        if (-not $map[$Id].enabled) { throw "Package '$Id' is disabled." }
        if ((Get-PackageOsType $map[$Id]) -ne $OsType) { throw "Package '$Id' is not compatible with OS type '$OsType'." }
        if ($state[$Id] -eq 'visiting') { throw "Package dependency cycle includes '$Id'." }
        if ($state[$Id] -eq 'done') { return }
        $state[$Id] = 'visiting'
        foreach ($dependency in @($map[$Id].dependsOn)) { Visit-BuildPackage $dependency }
        $state[$Id] = 'done'
        $ordered.Add($map[$Id])
    }
    foreach ($id in $PackageIds) { Visit-BuildPackage $id }
    if ($ordered.Count -gt 20) { throw 'A build supports at most 20 packages, including dependencies, to keep Azure status output bounded.' }
    return $ordered.ToArray()
}

function New-PackageInstallScript {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Catalog, [AllowEmptyCollection()][string[]]$PackageIds = @(),
        [ValidateSet('Windows','Linux')][string]$OsType = 'Windows')
    $resolved = @(Resolve-BuildPackages -Catalog $Catalog -PackageIds $PackageIds -OsType $OsType)
    $payload = @(
        foreach ($package in $resolved) {
            $scriptPath = Get-SafePackageScriptPath -RootPath $Catalog.RootPath -RelativePath $package.script -OsType $OsType
            # Read once, hash those exact bytes, then embed those same bytes (no hash/read race).
            $bytes = [IO.File]::ReadAllBytes($scriptPath)
            try { $sourceText = ([Text.UTF8Encoding]::new($false, $true)).GetString($bytes) }
            catch { throw "Package '$($package.id)' must use UTF-8 encoding." }
            if ($sourceText.Contains([char]0)) { throw "Package '$($package.id)' must use UTF-8 encoding, not UTF-16 or UTF-32." }
            if ($OsType -eq 'Linux' -and ($sourceText.Contains("`r") -or ($sourceText.Length -gt 0 -and $sourceText[0] -eq [char]0xFEFF))) {
                throw "Linux package '$($package.id)' must use UTF-8 without BOM and LF line endings."
            }
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actualHash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actualHash -ne $package.sha256) { throw "Script hash mismatch for '$($package.id)'; the package changed since the catalog was loaded." }
            [ordered]@{ id = $package.id; version = $package.version; sha256 = $actualHash; content = [Convert]::ToBase64String($bytes) }
        }
    )
    $json = ConvertTo-Json -InputObject $payload -Depth 8 -Compress
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    if ($OsType -eq 'Linux') { return New-LinuxPackageRunner -EncodedPayload $encoded }
    $runner = @'
# Package runner generated by Azure VM Build Kit for Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$items = @([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) | ConvertFrom-Json)
$results = New-Object 'Collections.Generic.List[object]'
$success = $true
$rebootRequired = $false
$logRoot = Join-Path $env:ProgramData 'AzureServerBuilder\Logs'
$runId = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
$transcriptStarted = $false
try {
    New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
    Start-Transcript -Path (Join-Path $logRoot ($runId + '.log')) -Force | Out-Null
    $transcriptStarted = $true
    foreach ($item in $items) {
        if (-not $success) {
            $results.Add([pscustomobject]@{ id = $item.id; status = 'skipped'; message = 'Earlier package failed.' })
            continue
        }
        try {
            Write-Output ('Installing package ' + $item.id + ' version ' + $item.version)
            $bytes = [Convert]::FromBase64String($item.content)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actual -ne $item.sha256) { throw 'Embedded package hash mismatch.' }
            $source = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
            $output = @(& ([scriptblock]::Create($source)))
            for ($outputIndex = 0; $outputIndex -lt ($output.Count - 1); $outputIndex++) { Write-Output $output[$outputIndex] }
            $packageResult = $output | Select-Object -Last 1
            if ($null -eq $packageResult -or $null -eq $packageResult.PSObject.Properties['RebootRequired'] -or
                $packageResult.RebootRequired -isnot [bool]) {
                throw 'Package must return a final object with boolean RebootRequired and string Message.'
            }
            if ($null -eq $packageResult.PSObject.Properties['Message']) { throw 'Package result is missing Message.' }
            $rebootRequired = $rebootRequired -or $packageResult.RebootRequired
            $message = [string]$packageResult.Message
            Write-Output $message
            $entry = [ordered]@{ id = $item.id; status = 'succeeded'; message = $message }
            if ($packageResult.PSObject.Properties['ExitCode'] -and $packageResult.ExitCode -is [int]) { $entry.exitCode = $packageResult.ExitCode }
            $results.Add([pscustomobject]$entry)
        }
        catch {
            $success = $false
            Write-Output ('FAILED ' + $item.id + ': ' + $_.Exception.Message)
            $entry = [ordered]@{ id = $item.id; status = 'failed'; message = $_.Exception.Message }
            if ($_.Exception.Data['ExitCode'] -is [int]) { $entry.exitCode = $_.Exception.Data['ExitCode'] }
            $results.Add([pscustomobject]$entry)
        }
    }
}
catch {
    $success = $false
    Write-Output ('Package runner failed: ' + $_.Exception.Message)
}
finally {
    $fullResult = [ordered]@{ success = $success; rebootRequired = $rebootRequired; packages = @($results.ToArray()) }
    try {
        $fullResult | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $logRoot ($runId + '.json')) -Encoding UTF8 -ErrorAction Stop
    }
    catch { Write-Output ('Could not save package result log: ' + $_.Exception.Message) }
    if ($transcriptStarted) { try { Stop-Transcript | Out-Null } catch { } }
    # Azure Action Run Command returns only the last 4096 output bytes.
    # Keep all package IDs/statuses and bound the final sentinel to <3000 ASCII bytes.
    $compactResults = @($results.ToArray() | ForEach-Object {
        $shortMessage = [string]$_.message
        if ($shortMessage.Length -gt 32) { $shortMessage = $shortMessage.Substring(0,32) }
        $entry = [ordered]@{ id = $_.id; status = $_.status; message = $shortMessage }
        if ($_.PSObject.Properties['exitCode']) { $entry.exitCode = $_.exitCode }
        [pscustomobject]$entry
    })
    $summary = [ordered]@{ success = $success; rebootRequired = $rebootRequired; packages = $compactResults }
    $summaryJson = ConvertTo-Json -InputObject $summary -Depth 8 -Compress
    $summaryBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($summaryJson))
    if ($summaryBase64.Length -gt 2900) {
        foreach ($entry in $compactResults) { $entry.message = '' }
        $summaryJson = ConvertTo-Json -InputObject $summary -Depth 8 -Compress
        $summaryBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($summaryJson))
    }
    Write-Output ('ASB_RESULT:' + $summaryBase64)
}
if (-not $success) { exit 1 }
'@
    return $runner.Replace('__PAYLOAD__', $encoded)
}

function New-LinuxPackageRunner {
    param([Parameter(Mandatory)][string]$EncodedPayload)
    $fallback = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"success":false,"rebootRequired":false,"packages":[]}'))
    $runner = @'
#!/bin/sh
# Azure may launch this file with /bin/sh. Always enter Bash explicitly.
exec /bin/bash -s -- "$@" <<'ASB_BASH_RUNNER'
set -Eeuo pipefail
umask 077
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 'Python 3 is required on the Ubuntu guest.' 'ASB_RESULT:__FALLBACK__'
    exit 1
fi
if python3 - <<'ASB_PYTHON_RUNNER'
import base64
import hashlib
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid

PAYLOAD = "__PAYLOAD__"
LOG_ROOT = pathlib.Path("/var/log/azure-server-builder")
BASH_BIN = "/bin/bash"
REBOOT_FLAG = pathlib.Path("/var/run/reboot-required")


def run_logged(arguments, log_path, timeout_seconds):
    """Bound runtime and kill the entire process group if a package times out."""
    with log_path.open("xb") as output:
        process = subprocess.Popen(arguments, stdin=subprocess.DEVNULL, stdout=output,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            return process.wait(timeout=max(1, timeout_seconds))
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=10)
            raise RuntimeError("Command timed out; its process group was stopped.")


def wait_for_cloud_init(log_path):
    command = shutil.which("cloud-init")
    if not command:
        raise RuntimeError("cloud-init is required on supported Ubuntu images.")
    code = run_logged([command, "status", "--wait", "--long"], log_path, 900)
    if code != 0:
        raise RuntimeError("cloud-init did not finish cleanly (exit %s); inspect its log before installing packages." % code)


def tail_text(path, maximum_bytes=16384):
    with path.open("rb") as content:
        content.seek(0, 2)
        size = content.tell()
        content.seek(max(0, size - maximum_bytes))
        return content.read().decode("utf-8", errors="replace")


def main():
    items = []
    results = []
    success = False
    reboot_required = False
    run_id = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "-" + uuid.uuid4().hex[:8]
    log_ready = False
    error_message = ""
    try:
        items = json.loads(base64.b64decode(PAYLOAD, validate=True).decode("utf-8"))
        if not isinstance(items, list) or len(items) > 20:
            raise RuntimeError("Invalid package payload size.")
        seen = set()
        for item in items:
            if not isinstance(item, dict) or not re.fullmatch(r"[a-z][a-z0-9-]{0,31}", item.get("id", "")):
                raise RuntimeError("Invalid package identifier.")
            if item["id"] in seen:
                raise RuntimeError("Duplicate package identifier.")
            seen.add(item["id"])
        if os.geteuid() != 0:
            raise RuntimeError("The Linux package runner requires root privileges.")
        os.umask(0o077)
        if LOG_ROOT.is_symlink():
            raise RuntimeError("The log directory must not be a symbolic link.")
        LOG_ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
        if LOG_ROOT.stat().st_uid != 0:
            raise RuntimeError("The log directory must be owned by root.")
        log_ready = True
        deadline = time.monotonic() + 4800
        if items:
            wait_for_cloud_init(LOG_ROOT / (run_id + "-cloud-init.log"))
        success = True
        with tempfile.TemporaryDirectory(prefix="asb-", dir=str(LOG_ROOT)) as staging:
            for item in items:
                if not success:
                    results.append({"id": item["id"], "status": "skipped", "message": "Earlier package failed."})
                    continue
                code = None
                try:
                    content = base64.b64decode(item["content"], validate=True)
                    if hashlib.sha256(content).hexdigest().lower() != item["sha256"].lower():
                        raise RuntimeError("Embedded package hash mismatch.")
                    source = content.decode("utf-8")
                    if "\r" in source or "\x00" in source or source.startswith("\ufeff"):
                        raise RuntimeError("Linux scripts require UTF-8 without BOM and LF line endings.")
                    script_path = pathlib.Path(staging) / (item["id"] + ".sh")
                    script_path.write_bytes(content)
                    log_path = LOG_ROOT / (run_id + "-" + item["id"] + ".log")
                    print("Installing package %s version %s" % (item["id"], item["version"]), flush=True)
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise RuntimeError("The 80-minute package runner deadline was reached.")
                    code = run_logged([BASH_BIN, "-Eeuo", "pipefail", str(script_path)], log_path, remaining)
                    if code != 0:
                        raise RuntimeError("Package exited with code %s; see %s" % (code, log_path.name))
                    lines = tail_text(log_path).splitlines()
                    markers = [line[len("ASB_PACKAGE_RESULT:"):] for line in lines if line.startswith("ASB_PACKAGE_RESULT:")]
                    if len(markers) != 1 or not lines or not lines[-1].startswith("ASB_PACKAGE_RESULT:"):
                        raise RuntimeError("Package must finish with exactly one ASB_PACKAGE_RESULT JSON line.")
                    package_result = json.loads(markers[0])
                    if not isinstance(package_result, dict) or type(package_result.get("rebootRequired")) is not bool or not isinstance(package_result.get("message"), str):
                        raise RuntimeError("Package result requires boolean rebootRequired and string message.")
                    reboot_required = reboot_required or package_result["rebootRequired"]
                    results.append({"id": item["id"], "status": "succeeded", "message": package_result["message"], "exitCode": code})
                except Exception as error:
                    success = False
                    entry = {"id": item["id"], "status": "failed", "message": str(error)}
                    if code is not None:
                        entry["exitCode"] = code
                    results.append(entry)
    except Exception as error:
        success = False
        error_message = str(error)
        print("Package runner failed: " + error_message, flush=True)
        completed = {entry["id"] for entry in results}
        for item in items:
            if isinstance(item, dict) and isinstance(item.get("id"), str) and item["id"] not in completed:
                results.append({"id": item["id"], "status": "skipped", "message": "Runner preflight failed."})
    finally:
        reboot_required = reboot_required or REBOOT_FLAG.exists()
        full_result = {"success": success, "rebootRequired": reboot_required, "packages": results}
        if log_ready:
            try:
                with (LOG_ROOT / (run_id + ".json")).open("x", encoding="utf-8") as output:
                    json.dump(dict(full_result, error=error_message), output, ensure_ascii=True, indent=2)
            except Exception as error:
                success = False
                full_result["success"] = False
                print("Could not save package result log: " + str(error), flush=True)
        compact = [dict(entry, message=entry["message"][:32]) for entry in results]
        summary = dict(full_result, packages=compact)
        encoded = base64.b64encode(json.dumps(summary, ensure_ascii=True, separators=(",", ":")).encode("utf-8")).decode("ascii")
        if len(encoded) > 2900:
            for entry in compact:
                entry["message"] = ""
            encoded = base64.b64encode(json.dumps(summary, ensure_ascii=True, separators=(",", ":")).encode("utf-8")).decode("ascii")
        print("ASB_RESULT:" + encoded, flush=True)
    return 0 if success else 42


if __name__ == "__main__":
    sys.exit(main())
ASB_PYTHON_RUNNER
then
    exit 0
else
    runner_status=$?
fi
# 42 means Python already emitted its complete failure summary.
if [ "$runner_status" -ne 42 ]; then
    printf '%s\n' 'Linux runner could not complete.' 'ASB_RESULT:__FALLBACK__'
fi
exit 1
ASB_BASH_RUNNER
'@
    # A Windows Git checkout may give this module CRLF line endings. The generated
    # shell/Python heredocs must still use LF, independently of checkout settings.
    return $runner.Replace('__PAYLOAD__', $EncodedPayload).Replace('__FALLBACK__', $fallback).Replace("`r`n", "`n")
}

Export-ModuleMember -Function Get-PackageOsType, Import-PackageCatalog, Resolve-BuildPackages, New-PackageInstallScript
