#!/bin/sh
set -eu
if command -v cloud-init >/dev/null; then cloud-init status --wait; fi
exec python3 - <<'PY'
import base64, json, os, re, subprocess
from pathlib import Path

def run(*args):
    return subprocess.check_output(args, text=True).strip()

def resolve(req):
    lun = str(req["Lun"])
    links = [Path("/dev/disk/azure/scsi1/lun" + lun), Path("/dev/disk/azure/data/by-lun/" + lun)]
    devices = {p.resolve(strict=True) for p in links if p.is_symlink()}
    if len(devices) != 1:
        raise RuntimeError("Cannot identify Azure data LUN " + lun)
    dev = devices.pop()
    if (not dev.is_block_device() or run("lsblk", "-nr", "-o", "TYPE", dev) != "disk"
            or run("lsblk", "-nr", "-o", "MOUNTPOINTS", dev)
            or run("wipefs", "--no-act", "--noheadings", "--output", "TYPE", dev)
            or int(run("blockdev", "--getsize64", dev)) != req["SizeGiB"] * 2**30
            or run("blockdev", "--getro", dev) != "0"):
        raise RuntimeError("Unsafe data disk at LUN " + lun)
    target = Path(req["Target"])
    if (not re.fullmatch(r"/(data|srv|mnt)/[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}", str(target))
            or target.parent.is_symlink() or target.is_symlink() or target.is_mount()
            or (target.exists() and (not target.is_dir() or any(target.iterdir())))):
        raise RuntimeError("Unsafe mount point")
    for line in Path("/etc/fstab").read_text().splitlines():
        fields = line.split("#", 1)[0].split()
        if len(fields) > 1 and Path(fields[1]) == target:
            raise RuntimeError("Mount point already in fstab")
    return dev, target

requests = json.loads(base64.b64decode("__DISKS__"))
run("udevadm", "settle")
pairs = [resolve(req) for req in requests]
if len({dev for dev, _ in pairs}) != len(pairs) or len({path for _, path in pairs}) != len(pairs):
    raise RuntimeError("Duplicate disk or mount point")
for req, (dev, target) in zip(requests, pairs):
    target.mkdir(parents=True, exist_ok=True)
    if resolve(req) != (dev, target):
        raise RuntimeError("Disk mapping changed")
    run("mkfs.ext4", "-q", dev)
    uuid = run("blkid", "-s", "UUID", "-o", "value", dev)
    if not re.fullmatch(r"[0-9a-f-]{36}", uuid):
        raise RuntimeError("No filesystem UUID")
    run("mount", "-t", "ext4", dev, target)
    if run("findmnt", "-nr", "-o", "UUID", "--mountpoint", target) != uuid:
        raise RuntimeError("Mount verification failed")
    with open("/etc/fstab", "a") as f:
        f.write(f"\nUUID={uuid} {target} ext4 defaults,nofail 0 2\n")
        f.flush()
        os.fsync(f.fileno())
    print("ASB_DISK_READY:" + str(req["Lun"]), flush=True)
print("ASB_DISKS_OK")
PY
