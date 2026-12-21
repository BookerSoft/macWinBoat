#!/usr/bin/env python3 -I
"""Puts the licence of every bundled package, and where to get its source,
into macWinBoat.app/Contents/Resources/Licenses.

Usage: licenses.py APP PREFIX...   (folders made by fetch-bottles.py)
"""
import json, os, shutil, sys

APP = os.path.abspath(sys.argv[1])
OUT = os.path.join(APP, 'Contents/Resources/Licenses')
NAMES = ('COPYING', 'LICENSE', 'LICENCE', 'NOTICE', 'COPYRIGHT', 'AUTHORS')

if os.path.exists(OUT):
    shutil.rmtree(OUT)
os.makedirs(OUT)
rows = {}
for prefix in sys.argv[2:]:
    for name, p in json.load(open(os.path.join(prefix, 'packages.json'))).items():
        folder = os.path.realpath(os.path.join(prefix, 'opt', name))
        target = os.path.join(OUT, name, p['version'])
        if os.path.exists(target):
            continue
        os.makedirs(target)
        found = 0
        for root, dirs, files in os.walk(folder):
            if os.path.relpath(root, folder).count(os.sep) > 2:
                continue
            for f in files:
                if f.upper().startswith(NAMES) and not f.endswith(('.dylib', '.h')):
                    shutil.copy2(os.path.join(root, f), os.path.join(target, f'{found}-{f}' if os.path.exists(os.path.join(target, f)) else f))
                    found += 1
        rows[(name, p['version'])] = (f"| {name} | {p['version']} | {p['license'] or 'see its source'} | {p['source']} |"
                                      + ('' if found else ' (no licence file in the package; see its source)'))
with open(os.path.join(OUT, 'README.md'), 'w') as f:
    f.write('# Software inside macWinBoat.app\n\n'
            'macWinBoat includes these programs and libraries, unchanged, as built by Homebrew\n'
            '(https://brew.sh). Apple silicon and Intel Macs use separate builds, so some\n'
            'packages are listed twice. Each folder here holds a package\'s licence files.\n'
            'FreeRDP is the exception: macWinBoat builds it from its unchanged source,\n'
            'without its X11, server and FFmpeg parts.\n'
            'The source code of each version is at the link in the table; Homebrew\'s build\n'
            'recipes are at https://github.com/Homebrew/homebrew-core. Programs under the GPL\n'
            'or LGPL, such as QEMU and Samba, are covered by those licences, not by\n'
            'macWinBoat\'s.\n\n'
            '| Package | Version | Licence | Source |\n|---|---|---|---|\n' + '\n'.join(rows[k] for k in sorted(rows)) + '\n')
print(f'licences for {len(rows)} packages in {OUT}')
