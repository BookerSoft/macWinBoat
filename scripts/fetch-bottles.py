#!/usr/bin/env python3 -I
"""Downloads Homebrew's prebuilt packages (bottles) for one kind of Mac into a
private folder laid out like a Homebrew prefix, without installing Homebrew.

It takes the newest version of each package that Homebrew built for macOS 14
Sonoma, so the app runs on Sonoma and newer, then every library those builds
were made with, at the exact versions recorded in each bottle.

Usage: fetch-bottles.py intel|arm FOLDER [NAME=VERSION...]

NAME=VERSION picks an older version of one of the four programs, such as
qemu=10.0.3.
"""
import json, os, re, shutil, subprocess, sys, tarfile, urllib.request

KIND, ROOT = sys.argv[1], os.path.abspath(sys.argv[2])
TAG = {'intel': 'sonoma', 'arm': 'arm64_sonoma'}[KIND]
TOP = ['qemu', 'swtpm', 'freerdp', 'samba']
PINS = dict(arg.split('=', 1) for arg in sys.argv[3:])
REGISTRY = 'https://ghcr.io/v2/homebrew/core'
CACHE = os.path.join(ROOT, 'downloads')
CELLAR = os.path.join(ROOT, 'Cellar')

def get_once(url, token=None, accept=None):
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
def get(url, token=None, accept=None):
    """Like get_once, but reads the whole answer, retrying cut-off downloads."""
    import io, http.client, time
    for attempt in range(5):
        try:
            with get_once(url, token, accept) as r:
                return io.BytesIO(r.read())
        except (http.client.IncompleteRead, ConnectionError, TimeoutError) as e:
            if attempt == 4:
                raise
            time.sleep(2 * (attempt + 1))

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

def tab(manifests):
    return json.loads(ours(manifests)['annotations']['sh.brew.tab'])

def fetch(name, manifests):
    entry = ours(manifests)
    a = entry['annotations']
    licenses[name] = a.get('sh.brew.license') or ''
    digest = a['sh.brew.bottle.digest']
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

def version_key(version):
    return [int(p) if p.isdigit() else p for p in re.split(r'[._-]', version)]

def main():
    os.makedirs(CACHE, exist_ok=True)
    for d in ('Cellar', 'opt'):
        shutil.rmtree(os.path.join(ROOT, d), ignore_errors=True)
    os.makedirs(CELLAR)
    # First decide every package's version without downloading: a library
    # several packages need gets the newest version any of them was built
    # with, since newer libraries keep working with older programs.
    chosen = {}     # name -> (pkg_version, tag, manifests)
    queue = []
    for name in TOP:
        if name in PINS:
            manifests = index(name, PINS[name])
            if not (manifests and ours(manifests)):
                raise SystemExit(f'Homebrew has no {TAG} build of {name} {PINS[name]}')
            tag = PINS[name]
        else:
            tag, manifests = newest_with_bottle(name)
        chosen[name] = (tag.split('-')[0], tag, manifests)
        queue += tab(manifests).get('runtime_dependencies') or []
    while queue:
        dep = queue.pop(0)
        # Older bottles record only version and revision.
        if 'pkg_version' not in dep:
            dep['pkg_version'] = dep['version'] + (f"_{dep['revision']}" if dep.get('revision') else '')
        name, version = dep['full_name'], dep['pkg_version']
        if name in chosen and version_key(chosen[name][0]) >= version_key(version):
            continue
        for tag in tags_for(dep):
            manifests = index(name, tag)
            if manifests and ours(manifests):
                break
        else:
            raise SystemExit(f'no {TAG} build of {name} {version}')
        chosen[name] = (version, tag, manifests)
        queue += tab(manifests).get('runtime_dependencies') or []
    for name, (_, _, manifests) in sorted(chosen.items()):
        fetch(name, manifests)
    done = {name: tag for name, (_, tag, _) in chosen.items()}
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
