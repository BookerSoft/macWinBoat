#!/usr/bin/env python3 -I
"""Puts the licence of every bundled package, and where to get its source,
into macWinBoat.app/Contents/Resources/Licenses.

Usage: licenses.py APP
"""
import json, os, shutil, subprocess, sys

APP = os.path.abspath(sys.argv[1])
DEPS = os.path.join(APP, 'Contents/Resources/deps')
OUT = os.path.join(APP, 'Contents/Resources/Licenses')
NAMES = ('COPYING', 'LICENSE', 'LICENCE', 'NOTICE', 'COPYRIGHT', 'AUTHORS')

packages = json.load(open(os.path.join(DEPS, 'packages.json')))
os.remove(os.path.join(DEPS, 'packages.json'))
info = json.loads(subprocess.check_output(['brew', 'info', '--json=v2'] + [p.split('/')[0] for p in packages]))
details = {f['name']: f for f in info['formulae']}
cellar = subprocess.check_output(['brew', '--cellar'], text=True).strip()
if os.path.exists(OUT):
    shutil.rmtree(OUT)
os.makedirs(OUT)
rows = []
for package in packages:
    name, version = package.split('/')
    formula = details.get(name, {})
    folder = os.path.join(cellar, name, version)
    target = os.path.join(OUT, name)
    os.makedirs(target)
    found = 0
    for root, dirs, files in os.walk(folder):
        if os.path.relpath(root, folder).count(os.sep) > 2:
            continue
        for f in files:
            if f.upper().startswith(NAMES) and not f.endswith(('.dylib', '.h')):
                shutil.copy2(os.path.join(root, f), os.path.join(target, f if not os.path.exists(os.path.join(target, f)) else f'{found}-{f}'))
                found += 1
    stable = formula.get('urls', {}).get('stable', {})
    url = stable.get('url', formula.get('homepage', ''))
    # Homebrew lists its current version; point at the one bundled here.
    current, bundled = formula.get('versions', {}).get('stable', ''), version.split('_')[0]
    if current and current != bundled:
        url = url.replace(current, bundled).replace('.'.join(current.split('.')[:2]), '.'.join(bundled.split('.')[:2]))
    rows.append(f"| {name} | {version} | {formula.get('license') or 'see folder'} | {url} |")
    if not found:
        rows[-1] += ' (no licence file in the package; see the source)'
with open(os.path.join(OUT, 'README.md'), 'w') as f:
    f.write('# Software inside macWinBoat.app\n\n'
            'macWinBoat includes these programs and libraries, unchanged, as built by Homebrew\n'
            '(https://brew.sh). Each folder here holds a package\'s licence files. The source\n'
            'code of each version is at the link below; Homebrew\'s build recipes are at\n'
            'https://github.com/Homebrew/homebrew-core. Programs under the GPL or LGPL, such\n'
            'as QEMU and Samba, are covered by those licences, not by macWinBoat\'s.\n\n'
            '| Package | Version | Licence | Source |\n|---|---|---|---|\n' + '\n'.join(rows) + '\n')
print(f'licences for {len(packages)} packages in {OUT}')
