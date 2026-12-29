"""Restore timestamps for byte-identical source files between ephemeral Xcode runners."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

cache = Path(sys.argv[1]) / 'source-times.json'
cache.parent.mkdir(parents=True, exist_ok=True)
previous = json.loads(cache.read_text()) if cache.is_file() else {}
current = {}
restored = 0
files = subprocess.check_output(['git', 'ls-files', '--recurse-submodules', '-z'])
for name in files.decode().split('\0'):
    path = Path(name)
    if not name or path.is_symlink() or not path.is_file():
        continue
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    timestamp = path.stat().st_mtime_ns
    if name in previous and previous[name][0] == digest:
        timestamp = previous[name][1]
        os.utime(path, ns=(timestamp, timestamp))
        restored += 1
    current[name] = [digest, timestamp]
cache.write_text(json.dumps(current))
print(f'Restored timestamps for {restored} of {len(current)} source files.')
