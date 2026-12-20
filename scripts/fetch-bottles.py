#!/usr/bin/env python3 -I
"""Downloads Homebrew's prebuilt packages (bottles) for one kind of Mac into a
private folder laid out like a Homebrew prefix, without installing Homebrew.

It takes the newest version of each package that Homebrew built for macOS 14
Sonoma, so the app runs on Sonoma and newer, then every library those builds
were made with, at the exact versions recorded in each bottle.

Usage: fetch-bottles.py intel|arm FOLDER
"""
import json, os, shutil, subprocess, sys, tarfile, urllib.request

KIND, ROOT = sys.argv[1], os.path.abspath(sys.argv[2])
TAG = {'intel': 'sonoma', 'arm': 'arm64_sonoma'}[KIND]
TOP = ['qemu', 'swtpm', 'freerdp', 'samba']
REGISTRY = 'https://ghcr.io/v2/homebrew/core'
CACHE = os.path.join(ROOT, 'downloads')
CELLAR = os.path.join(ROOT, 'Cellar')

def get(url, token=None, accept=None):
    request = urllib.request.Request(url)
    if token:
        request.add_header('Authorization', 'Bearer ' + token)
    if accept:
        request.add_header('Accept', accept)
    return urllib.request.urlopen(request, timeout=120)

def repo(name):
    # ghcr spells @ and + differently from formula names.
    return name.replace('@', '/').replace('+', 'x')

tokens, licenses = {}, {}
def token(name):
    if name not in tokens:
        url = f'https://ghcr.io/token?scope=repository:homebrew/core/{repo(name)}:pull'
        tokens[name] = json.load(get(url))['token']
    return tokens[name]

def index(name, tag):
    try:
        return json.load(get(f'{REGISTRY}/{repo(name)}/manifests/{tag}', token(name),
                             'application/vnd.oci.image.index.v1+json'))
    except urllib.error.HTTPError:
        return None

def ours(manifests):
    for m in manifests['manifests']:
        ref = m.get('annotations', {}).get('org.opencontainers.image.ref.name', '')
        if ref.endswith('.' + TAG):
            return m
    # Packages with no compiled code have one build for every Mac.
    for m in manifests['manifests']:
        if m.get('annotations', {}).get('org.opencontainers.image.ref.name', '').endswith('.all'):
            return m
    return None

def newest_with_bottle(name):
    tags = json.load(get(f'{REGISTRY}/{repo(name)}/tags/list', token(name)))['tags']
    def key(t):
        return [int(p) if p.isdigit() else p for p in t.replace('_', '.').replace('-', '.').split('.')]
    for tag in sorted(tags, key=key, reverse=True):
        manifests = index(name, tag)
        if manifests and ours(manifests):
            return tag, manifests
    raise SystemExit(f'Homebrew never built {name} for {TAG}')

def tags_for(dep):
    version = dep['pkg_version']
    rebuild = dep.get('bottle_rebuild', 0)
    return [f'{version}-{rebuild}', version] if rebuild else [version]

def fetch(name, manifests):
    entry = ours(manifests)
    if not entry:
        raise SystemExit(f'no {TAG} build of {name}')
    a = entry['annotations']
    licenses[name] = a.get('sh.brew.license') or ''
    digest = a['sh.brew.bottle.digest']
    tab = json.loads(a['sh.brew.tab'])
    path = os.path.join(CACHE, f'{name}--{digest[:16]}.tar.gz')
    if not os.path.exists(path):
        with get(f'{REGISTRY}/{repo(name)}/blobs/sha256:{digest}', token(name)) as r, open(path + '.part', 'wb') as f:
            shutil.copyfileobj(r, f)
        check = subprocess.check_output(['shasum', '-a', '256', path + '.part'], text=True).split()[0]
        if check != digest:
            raise SystemExit(f'{name}: download does not match its checksum')
        os.rename(path + '.part', path)
    with tarfile.open(path) as t:
        top = t.getnames()[0].split('/')[0]
        t.extractall(CELLAR, filter='tar')
    version = sorted(os.listdir(os.path.join(CELLAR, top)))[-1]
    os.makedirs(os.path.join(ROOT, 'opt'), exist_ok=True)
    link = os.path.join(ROOT, 'opt', name)
    if os.path.lexists(link):
        os.remove(link)
    os.symlink(os.path.join(CELLAR, top, version), link)
    return tab.get('runtime_dependencies') or []

def main():
    os.makedirs(CACHE, exist_ok=True)
    for d in ('Cellar', 'opt'):
        shutil.rmtree(os.path.join(ROOT, d), ignore_errors=True)
    os.makedirs(CELLAR)
    done, wanted = {}, {}
    for name in TOP:
        tag, manifests = newest_with_bottle(name)
        done[name] = tag
        for dep in fetch(name, manifests):
            wanted.setdefault(dep['full_name'], dep)
    while set(wanted) - set(done):
        for name in sorted(set(wanted) - set(done)):
            dep = wanted[name]
            for tag in tags_for(dep):
                manifests = index(name, tag)
                if manifests and ours(manifests):
                    break
            else:
                raise SystemExit(f'no {TAG} build of {name} {dep["pkg_version"]}')
            done[name] = tag
            for more in fetch(name, manifests):
                wanted.setdefault(more['full_name'], more)
    # What each package is, for the licence list (see licenses.py).
    packages = {}
    for name, tag in done.items():
        folder = os.path.realpath(os.path.join(ROOT, 'opt', name))
        source = ''
        sbom = os.path.join(folder, 'sbom.spdx.json')
        if os.path.exists(sbom):
            items = json.load(open(sbom)).get('packages', [])
            source = next((i.get('downloadLocation', '') for i in items if i.get('name') == name), '')
        packages[name] = {'version': os.path.basename(folder), 'license': licenses.get(name, ''), 'source': source}
    json.dump(packages, open(os.path.join(ROOT, 'packages.json'), 'w'), indent=1, sort_keys=True)
    print(f'{len(done)} {KIND} packages in {ROOT}: ' + ', '.join(f'{n} {done[n]}' for n in TOP))

main()
