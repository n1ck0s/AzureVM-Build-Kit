[CmdletBinding()]
param(
    [string]$BashPath,
    [string]$PythonPath
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'Modules\ServerBuilder.Packages.psm1') -Force
if ([string]::IsNullOrWhiteSpace($BashPath)) {
    $bashCandidates = @()
    if ($env:ProgramFiles) { $bashCandidates += Join-Path $env:ProgramFiles 'Git\bin\bash.exe' }
    if (${env:ProgramFiles(x86)}) { $bashCandidates += Join-Path ${env:ProgramFiles(x86)} 'Git\bin\bash.exe' }
    $gitCommand = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($gitCommand) { $bashCandidates += Join-Path (Split-Path (Split-Path $gitCommand.Source -Parent) -Parent) 'bin\bash.exe' }
    $BashPath = $bashCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
}
if ([string]::IsNullOrWhiteSpace($PythonPath)) {
    $pythonCommand = @('python3.exe', 'python.exe') | ForEach-Object {
        Get-Command $_ -CommandType Application -ErrorAction SilentlyContinue
    } | Where-Object { $_.Source -notmatch '[\\/]WindowsApps[\\/]' } | Select-Object -First 1
    if ($pythonCommand) { $PythonPath = $pythonCommand.Source }
}
if ([string]::IsNullOrWhiteSpace($BashPath) -or -not (Test-Path -LiteralPath $BashPath -PathType Leaf)) { throw 'Git Bash is required for synthetic Linux runner tests. Set -BashPath.' }
if ([string]::IsNullOrWhiteSpace($PythonPath) -or -not (Test-Path -LiteralPath $PythonPath -PathType Leaf)) { throw 'Python 3 is required for synthetic Linux runner tests. Set -PythonPath.' }
& $PythonPath (Join-Path $PSScriptRoot 'test_disk_safety.py')
if ($LASTEXITCODE -ne 0) { throw 'Ubuntu disk safety checks failed.' }
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('AsbLinux-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
try {
    $catalog = Import-PackageCatalog (Join-Path $project 'Catalog')
    $runner = New-PackageInstallScript -Catalog $catalog -PackageIds @('nginx') -OsType Linux
    $runnerPath = Join-Path $testRoot 'runner.sh'
    [IO.File]::WriteAllText($runnerPath, $runner, [Text.UTF8Encoding]::new($false))
    # Syntax checks never execute the production apt scripts or root preflight.
    foreach ($path in @($runnerPath, (Join-Path $project 'Catalog\Scripts\Install-Nginx.sh'), (Join-Path $project 'Catalog\Scripts\Install-UbuntuBaseTools.sh'))) {
        & $BashPath --noprofile --norc -n ($path.Replace('\','/'))
        if ($LASTEXITCODE -ne 0) { throw "Bash syntax validation failed for $path" }
    }
    $match = [regex]::Match($runner, "(?s)if python3 - <<'ASB_PYTHON_RUNNER'\n(.*?)\nASB_PYTHON_RUNNER\n")
    if (-not $match.Success) { throw 'Could not extract the generated Python runner for synthetic tests.' }
    $pythonSource = Join-Path $testRoot 'runner.py'
    [IO.File]::WriteAllText($pythonSource, $match.Groups[1].Value, [Text.UTF8Encoding]::new($false))
    $harness = @'
import base64
import contextlib
import hashlib
import io
import json
import os
import pathlib
import shlex
import subprocess
import sys
from unittest.mock import patch

source_path, bash_path, test_root, shell_source_path = sys.argv[1:]
test_root = pathlib.Path(test_root)
namespace = {"__name__": "asb_test"}
exec(compile(pathlib.Path(source_path).read_text(encoding="utf-8"), source_path, "exec"), namespace)
passed = 0

def check(condition, message):
    global passed
    if not condition:
        raise AssertionError(message)
    passed += 1

def package(identifier, body):
    content = ("#!/bin/bash\nset -Eeuo pipefail\n" + body + "\n").encode("utf-8")
    return {"id": identifier, "version": "test", "content": base64.b64encode(content).decode("ascii"), "sha256": hashlib.sha256(content).hexdigest()}

def marker(reboot=False, message="Synthetic test succeeded."):
    text = "ASB_PACKAGE_RESULT:" + json.dumps({"rebootRequired": reboot, "message": message}, ensure_ascii=True, separators=(",", ":"))
    return "printf '%s\\n' '" + text.replace("'", "'\\''") + "'"

sequence = 0
def run(items, root_uid=0, cloud_error=None, reboot_file=False):
    global sequence
    sequence += 1
    log_root = test_root / ("logs-%d" % sequence)
    flag = test_root / ("reboot-%d" % sequence)
    if reboot_file:
        flag.touch()
    namespace["PAYLOAD"] = base64.b64encode(json.dumps(items).encode("utf-8")).decode("ascii")
    namespace["LOG_ROOT"] = log_root
    namespace["BASH_BIN"] = bash_path
    namespace["REBOOT_FLAG"] = flag
    waited = []
    def fake_wait(log_path):
        waited.append(True)
        if cloud_error:
            raise RuntimeError(cloud_error)
    original_wait = namespace["wait_for_cloud_init"]
    namespace["wait_for_cloud_init"] = fake_wait
    captured = io.StringIO()
    try:
        # Test-only monkeypatches: production runner exposes no environment bypass or log override.
        with patch.object(os, "geteuid", return_value=root_uid, create=True), contextlib.redirect_stdout(captured):
            code = namespace["main"]()
    finally:
        namespace["wait_for_cloud_init"] = original_wait
    output = captured.getvalue().splitlines()
    sentinels = [line for line in output if line.startswith("ASB_RESULT:")]
    check(len(sentinels) == 1, "Exactly one result marker is emitted")
    check(output[-1] == sentinels[0], "Result marker is the final output")
    check(len(sentinels[0]) < 3000, "Result marker fits Azure output limits")
    result = json.loads(base64.b64decode(sentinels[0][11:]))
    return code, result, log_root, waited

code, result, logs, waited = run([package("first", marker()), package("second", marker())])
check(code == 0 and result["success"], "Synthetic Bash packages execute successfully")
check([item["id"] for item in result["packages"]] == ["first", "second"], "Package order is preserved")
check([item["status"] for item in result["packages"]] == ["succeeded", "succeeded"], "Each package succeeds")
check(len(waited) == 1, "Cloud-init preflight runs before packages")
check(len(list(logs.glob("*.log"))) == 2 and len(list(logs.glob("*.json"))) == 1, "Per-package logs and summary are saved")

code, result, logs, waited = run([])
check(code == 0 and result["success"] and result["packages"] == [] and waited == [], "Empty selection succeeds without package execution")

code, result, logs, waited = run([package("failure", "false\n" + marker()), package("after", marker())])
check(code == 42 and not result["success"], "Nonzero Bash command fails the build")
check([item["status"] for item in result["packages"]] == ["failed", "skipped"], "A failed package prevents subsequent execution")
check(result["packages"][0]["exitCode"] == 1 and "exitCode" not in result["packages"][1], "Only executed packages report a process exit code")
check(len(list(logs.glob("*.log"))) == 1, "Skipped packages are not executed")

code, result, _, _ = run([package("pipeline", "false | cat\n" + marker())])
check(code == 42 and not result["success"], "pipefail catches a failed pipeline member")

code, result, _, _ = run([package("restart", marker(reboot=True))])
check(code == 0 and result["rebootRequired"], "Package restart requirement propagates")
code, result, _, _ = run([package("flag", marker())], reboot_file=True)
check(code == 0 and result["rebootRequired"], "Ubuntu reboot-required file propagates")

bad_hash = package("tampered", marker())
bad_hash["sha256"] = "0" * 64
code, result, logs, _ = run([bad_hash])
check(code == 42 and not result["success"] and list(logs.glob("*.log")) == [], "Guest hash verification blocks changed payload bytes")

code, result, _, _ = run([package("invalid", "printf '%s\\n' 'No result contract'")])
check(code == 42 and not result["success"], "Missing package result marker fails")
code, result, _, _ = run([package("invalid-type", "printf '%s\\n' 'ASB_PACKAGE_RESULT:{\"rebootRequired\":\"false\",\"message\":\"invalid\"}'")])
check(code == 42 and not result["success"], "Wrong result JSON types fail")

code, result, logs, waited = run([package("no-root", marker())], root_uid=1000)
check(code == 42 and not result["success"] and not logs.exists() and not waited, "Non-root preflight blocks all writes and package execution")
code, result, logs, _ = run([package("cloud-error", marker())], cloud_error="Cloud-init did not finish cleanly")
check(code == 42 and not result["success"] and result["packages"][0]["status"] == "skipped", "Cloud-init failure stops package installation")

actual_wait = namespace["wait_for_cloud_init"]
recorded = []
def mock_logged(arguments, log_path, timeout_seconds):
    recorded.append((arguments, timeout_seconds))
    return 2
original_logged = namespace["run_logged"]
namespace["run_logged"] = mock_logged
try:
    with patch.object(namespace["shutil"], "which", return_value="cloud-init"):
        try:
            actual_wait(test_root / "unused.log")
            check(False, "Cloud-init exit 2 must be rejected")
        except RuntimeError:
            check(True, "Cloud-init degraded exit 2 is rejected")
finally:
    namespace["run_logged"] = original_logged
check(recorded[0] == (["cloud-init", "status", "--wait", "--long"], 900), "Cloud-init uses wait mode and a bounded timeout")

many = [package("package-%02d" % index + "x" * 22, marker(message="\u2603" * 100)) for index in range(20)]
code, result, _, _ = run(many)
check(code == 0 and len(result["packages"]) == 20, "All 20 package statuses survive long Unicode messages")

# Exercise the actual /bin/sh -> Bash heredoc -> Python wrapper too. All changed
# constants/preflight functions exist only in this temporary test copy.
stub_dir = test_root / "commands"
stub_dir.mkdir()
(stub_dir / "python3").write_text("#!/bin/sh\nexec " + shlex.quote(sys.executable.replace("\\", "/")) + ' "$@"\n', encoding="utf-8", newline="\n")
for fail in (False, True):
    wrapper_id = "wrapper-failure" if fail else "wrapper-success"
    content = package(wrapper_id, "exit 7" if fail else marker())
    mock_source = "\n".join([
        "os.geteuid = lambda: 0",
        "LOG_ROOT = pathlib.Path(" + repr(str(test_root / wrapper_id)) + ")",
        "REBOOT_FLAG = pathlib.Path(" + repr(str(test_root / "absent-reboot")) + ")",
        "BASH_BIN = " + repr(bash_path),
        "wait_for_cloud_init = lambda path: None",
        "PAYLOAD = " + repr(base64.b64encode(json.dumps([content]).encode("utf-8")).decode("ascii")),
        "",
    ])
    wrapper_source = pathlib.Path(shell_source_path).read_text(encoding="utf-8").replace('if __name__ == "__main__":', mock_source + 'if __name__ == "__main__":')
    wrapper_path = test_root / (wrapper_id + ".sh")
    wrapper_path.write_text(wrapper_source, encoding="utf-8", newline="\n")
    environment = dict(os.environ)
    environment["PATH"] = str(stub_dir) + os.pathsep + environment.get("PATH", "")
    completed = subprocess.run([bash_path, "--noprofile", "--norc", "-c", 'exec /bin/sh "$1"', "asb-test", str(wrapper_path)], env=environment, capture_output=True, text=True, timeout=30)
    marker_lines = [line for line in completed.stdout.splitlines() if line.startswith("ASB_RESULT:")]
    check(len(marker_lines) == 1, "Full shell wrapper emits exactly one marker: " + completed.stderr)
    wrapped_result = json.loads(base64.b64decode(marker_lines[0][11:]))
    check(completed.returncode == (1 if fail else 0) and wrapped_result["success"] == (not fail), "Shell wrapper maps Python handled failures correctly")

print("Linux runner tests passed: %d assertions; production apt scripts were syntax-checked only." % passed)
print("Windows Git Bash exercised synthetic scripts; root, cloud-init, log destination and reboot flag were test-only mocks.")
'@
    $harnessPath = Join-Path $testRoot 'test_runner.py'
    [IO.File]::WriteAllText($harnessPath, $harness, [Text.UTF8Encoding]::new($false))
    & $PythonPath $harnessPath $pythonSource ($BashPath.Replace('\','/')) $testRoot $runnerPath
    if ($LASTEXITCODE -ne 0) { throw 'Synthetic Linux runner tests failed.' }
}
finally {
    $resolvedTemp = [IO.Path]::GetFullPath($testRoot)
    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolvedTemp.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedTemp).StartsWith('AsbLinux-')) {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
    }
}
