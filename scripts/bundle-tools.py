#!/usr/bin/env python3 -I
"""Copies QEMU, swtpm, FreeRDP and Samba with every library they load into
macWinBoat.app/Contents/Resources/deps, and makes them find each other there.

Usage: bundle-tools.py APP
"""
import os, re, shutil, subprocess, sys

APP = os.path.abspath(sys.argv[1])
DEPS = os.path.join(APP, 'Contents/Resources/deps')
BIN, LIB = os.path.join(DEPS, 'bin'), os.path.join(DEPS, 'lib')
FRAMEWORKS = os.path.join(APP, 'Contents/Frameworks')

def brew(formula):
    return subprocess.check_output(['brew', '--prefix', formula], text=True).strip()

def real(path):
    return os.path.realpath(path)

PROGRAMS = {
    'qemu-system-aarch64': real(brew('qemu') + '/bin/qemu-system-aarch64'),
    'qemu-img': real(brew('qemu') + '/bin/qemu-img'),
    'swtpm': real(brew('swtpm') + '/bin/swtpm'),
    'sdl-freerdp': real(brew('freerdp') + '/bin/sdl-freerdp'),
    'samba-dot-org-smbd': real(brew('samba') + '/sbin/samba-dot-org-smbd'),
    'pdbedit': real(brew('samba') + '/bin/pdbedit'),
}
# FreeRDP loads its channel plug-ins (sound, drives...) by file name.
PLUGINS = [real(os.path.join(brew('freerdp'), 'lib/freerdp3', f))
           for f in sorted(os.listdir(brew('freerdp') + '/lib/freerdp3')) if f.endswith('.dylib')]
QEMU_DATA = ['edk2-aarch64-code.fd', 'edk2-arm-vars.fd', 'efi-virtio.rom', 'keymaps']

def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL)

def load_commands(path):
    out = subprocess.check_output(['otool', '-l', path], text=True)
    rpaths = re.findall(r'cmd LC_RPATH\n\s+cmdsize \d+\n\s+path (.+?) \(offset', out)
    deps = subprocess.check_output(['otool', '-L', path], text=True).splitlines()[1:]
    names = [d.strip().split(' (compatibility')[0] for d in deps]
    own = subprocess.check_output(['otool', '-D', path], text=True).splitlines()[1:]
    own = own[0].strip() if own else None
    return rpaths, [n for n in names if n != own], own

def resolve(name, loader, rpaths, executable):
    if name.startswith('@loader_path/'):
        return real(os.path.join(os.path.dirname(loader), name[len('@loader_path/'):]))
    if name.startswith('@executable_path/'):
        return real(os.path.join(os.path.dirname(executable), name[len('@executable_path/'):]))
    if name.startswith('@rpath/'):
        for rp in rpaths:
            rp = rp.replace('@loader_path', os.path.dirname(loader)).replace('@executable_path', os.path.dirname(executable))
            candidate = os.path.join(rp, name[len('@rpath/'):])
            if os.path.exists(candidate):
                return real(candidate)
        raise SystemExit(f'cannot resolve {name} for {loader}')
    return real(name)

def system(path):
    return path.startswith('/usr/lib/') or path.startswith('/System/')

copied = {}   # source realpath -> bundled file name

def alias(short, name):
    """Also offers a library under the name programs ask for (libx.1.dylib for
    libx.1.2.3.dylib): FreeRDP and Samba load some by name."""
    link = os.path.join(LIB, short)
    if short != name and not os.path.lexists(link):
        os.symlink(name, link)

def bundle_library(source, executable, rpaths_from_loader):
    """Copies a library and what it needs; returns the name it has in LIB."""
    if source in copied:
        return copied[source]
    name = os.path.basename(source)
    if name in copied.values():
        raise SystemExit(f'two different libraries are named {name}')
    copied[source] = name
    target = os.path.join(LIB, name)
    shutil.copy2(source, target)
    os.chmod(target, 0o755)
    fix(target, source, executable, rpaths_from_loader)
    return name

def fix(target, source, executable, inherited_rpaths):
    rpaths, names, own = load_commands(source)
    # @rpath in a library is searched with its own and its loaders' paths.
    search = rpaths + inherited_rpaths
    resolved_search = [rp.replace('@loader_path', os.path.dirname(source)) for rp in search]
    changes = []
    for name in names:
        if system(name):
            continue
        dep = resolve(name, source, resolved_search, executable)
        new = bundle_library(dep, executable, resolved_search)
        alias(os.path.basename(name), new)
        changes += ['-change', name, '@rpath/' + new]
    wanted = '@loader_path' if os.path.dirname(target) == LIB else '@loader_path/' + os.path.relpath(LIB, os.path.dirname(target))
    for rp in rpaths:
        if rp != wanted:
            changes += ['-delete_rpath', rp]
    if own:
        changes += ['-id', '@rpath/' + os.path.basename(target)]
    if wanted not in rpaths:
        changes += ['-add_rpath', wanted]
    run('install_name_tool', *changes, target)

def entitlements(path):
    out = subprocess.run(['codesign', '-d', '--entitlements', ':-', path], capture_output=True).stdout
    return out if b'<plist' in out else None

def main():
    if os.path.exists(DEPS):
        shutil.rmtree(DEPS)
    for d in (BIN, LIB, os.path.join(DEPS, 'share/qemu')):
        os.makedirs(d)
    rights = {}
    for name, source in PROGRAMS.items():
        target = os.path.join(BIN, name)
        shutil.copy2(source, target)
        os.chmod(target, 0o755)
        rights[target] = entitlements(source)
        fix(target, source, source, [])
    for plugin in PLUGINS:
        bundle_library(plugin, PROGRAMS['sdl-freerdp'], [os.path.dirname(PROGRAMS['sdl-freerdp']) + '/../lib'])
    # DockBridge runs inside FreeRDP and must use the same copies of its libraries.
    bridge = os.path.join(FRAMEWORKS, 'libDockBridge.dylib')
    if os.path.exists(bridge):
        _, names, _ = load_commands(bridge)
        changes = []
        for name in names:
            if not system(name) and not name.startswith('@'):
                new = bundle_library(real(name), PROGRAMS['sdl-freerdp'], [])
                alias(os.path.basename(name), new)
                changes += ['-change', name, '@rpath/' + new]
        changes += ['-add_rpath', '@loader_path/../Resources/deps/lib']
        run('install_name_tool', *changes, bridge)
    share = brew('qemu') + '/share/qemu'
    for item in QEMU_DATA:
        source, target = os.path.join(share, item), os.path.join(DEPS, 'share/qemu', item)
        (shutil.copytree if os.path.isdir(source) else shutil.copy2)(source, target)
    # Sign libraries first, then programs (keeping QEMU's hypervisor right).
    for name in sorted(os.listdir(LIB)):
        if os.path.islink(os.path.join(LIB, name)):
            continue
        run('codesign', '--force', '--sign', '-', os.path.join(LIB, name))
    for target, ent in rights.items():
        args = ['codesign', '--force', '--sign', '-']
        if ent:
            ent_file = target + '.entitlements'
            open(ent_file, 'wb').write(ent)
            args += ['--entitlements', ent_file]
        run(*args, target)
        if ent:
            os.remove(ent_file)
    if os.path.exists(bridge):
        run('codesign', '--force', '--sign', '-', bridge)
    # Which Homebrew packages the files came from, for licences.
    import json
    sources = list(PROGRAMS.values()) + list(copied)
    cellars = sorted({m.group(1) for f in sources for m in [re.match(r'.*/Cellar/([^/]+/[^/]+)/', f)] if m})
    json.dump(cellars, open(os.path.join(DEPS, 'packages.json'), 'w'), indent=1)
    print(f'{len(PROGRAMS)} programs and {len(copied)} libraries in {DEPS}')

main()
