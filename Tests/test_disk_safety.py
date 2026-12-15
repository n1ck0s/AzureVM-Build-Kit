"""Test Ubuntu disk selection without running any guest commands."""
import ast
import re
from pathlib import Path, PurePosixPath

source = (Path(__file__).parent.parent / 'Guests/Initialize-DataDisks.sh').read_text()
tree = ast.parse(source.split("<<'PY'\n")[1].rsplit('\nPY', 1)[0])
resolver = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'resolve')

class FakePath(PurePosixPath):
    def resolve(self, strict):
        return FakePath('/dev/sdc')
    def is_symlink(self):
        return str(self).startswith('/dev/disk/azure/scsi1/')
    def is_block_device(self):
        return True
    def is_mount(self):
        return False
    def exists(self):
        return False
    def read_text(self):
        return fstab

def fake_run(*args):
    key = args[-2] if args[0] != 'wipefs' else 'wipefs'
    return replies[key]

fstab = ''
replies = {'TYPE': 'disk', 'MOUNTPOINTS': '', 'wipefs': '', '--getsize64': str(128 * 2**30), '--getro': '0'}
env = dict(Path=FakePath, run=fake_run, re=re)
exec(compile(ast.Module(body=[resolver], type_ignores=[]), 'guest', 'exec'), env)
request = dict(Lun=1, SizeGiB=128, Target='/data/files')
assert env['resolve'](request)[0] == FakePath('/dev/sdc')

def reject():
    try:
        env['resolve'](request)
    except RuntimeError:
        return
    raise AssertionError('Unsafe Ubuntu disk accepted')

for field, bad in [('TYPE', 'disk\npart'), ('MOUNTPOINTS', '/'), ('wipefs', 'ext4'), ('--getsize64', '1'), ('--getro', '1')]:
    original = replies[field]
    replies[field] = bad
    reject()
    replies[field] = original
fstab = 'UUID=other /data/files ext4 defaults 0 2'
reject()
print('PASS: Ubuntu guest disk selection with synthetic devices and fstab.')
