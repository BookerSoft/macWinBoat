#!/usr/bin/env python3 -I
"""Copies QEMU, swtpm, FreeRDP and Samba with every library they load into
macWinBoat.app/Contents/Resources/deps-ARCH, and makes them find each other
there. The programs come from a folder made by fetch-bottles.py.

Usage: bundle-tools.py APP intel|arm PREFIX DOCKBRIDGE

DOCKBRIDGE is DockBridge built for the same kind of Mac; it is changed to use
the bundled FreeRDP.
"""
import os, re, shutil, subprocess, sys

APP, KIND, PREFIX, BRIDGE = os.path.abspath(sys.argv[1]), sys.argv[2], os.path.realpath(sys.argv[3]), sys.argv[4]
ARCH = {'intel': 'x86_64', 'arm': 'arm64'}[KIND]
DEPS = os.path.join(APP, f'Contents/Resources/deps-{ARCH}')
BIN, LIB = os.path.join(DEPS, 'bin'), os.path.join(DEPS, 'lib')
QEMU = 'qemu-system-aarch64' if KIND == 'arm' else 'qemu-system-x86_64'

def opt(formula):
    return os.path.join(PREFIX, 'opt', formula)

def real(path):
    return os.path.realpath(path)

PROGRAMS = {
    QEMU: real(opt('qemu') + '/bin/' + QEMU),
    'qemu-img': real(opt('qemu') + '/bin/qemu-img'),
    'swtpm': real(opt('swtpm') + '/bin/swtpm'),
    'sdl-freerdp': real(opt('freerdp') + '/bin/sdl-freerdp'),
    'samba-dot-org-smbd': real(opt('samba') + '/sbin/samba-dot-org-smbd'),
    'pdbedit': real(opt('samba') + '/bin/pdbedit'),
}
# FreeRDP loads its channel plug-ins (sound, drives...) by file name.
PLUGINS = [real(os.path.join(opt('freerdp'), 'lib/freerdp3', f))
           for f in sorted(os.listdir(opt('freerdp') + '/lib/freerdp3')) if f.endswith('.dylib')
           ] if os.path.isdir(opt('freerdp') + '/lib/freerdp3') else []  # built in when built from source
QEMU_DATA = {'arm': ['edk2-aarch64-code.fd', 'edk2-arm-vars.fd', 'efi-virtio.rom', 'keymaps'],
             'intel': ['edk2-x86_64-code.fd', 'edk2-i386-vars.fd', 'efi-e1000e.rom', 'vgabios-stdvga.bin',
                       'bios-256k.bin', 'kvmvapic.bin', 'linuxboot_dma.bin', 'keymaps']}[KIND]
HYPERVISOR = b'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.hypervisor</key><true/></dict></plist>
'''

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

def placeholders(path):
    # Bottles name Homebrew's folders this way until Homebrew installs them.
    return path.replace('@@HOMEBREW_PREFIX@@', PREFIX).replace('@@HOMEBREW_CELLAR@@', PREFIX + '/Cellar')

def resolve(name, loader, rpaths, executable):
    name = placeholders(name)
    if name.startswith('@loader_path/'):
        return real(os.path.join(os.path.dirname(loader), name[len('@loader_path/'):]))
    if name.startswith('@executable_path/'):
        return real(os.path.join(os.path.dirname(executable), name[len('@executable_path/'):]))
    if name.startswith('@rpath/'):
        for rp in rpaths:
            rp = placeholders(rp).replace('@loader_path', os.path.dirname(loader)).replace('@executable_path', os.path.dirname(executable))
            candidate = os.path.join(rp, name[len('@rpath/'):])
            if os.path.exists(candidate):
                return real(candidate)
        raise SystemExit(f'cannot resolve {name} for {loader}')
    if not os.path.exists(name):
        raise SystemExit(f'{loader} needs {name}, which is missing')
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
    search = [placeholders(rp).replace('@loader_path', os.path.dirname(source)) for rp in rpaths + inherited_rpaths]
    changes = []
    for name in names:
        if system(name):
            continue
        dep = resolve(name, source, search, executable)
        new = bundle_library(dep, executable, search)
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

def main():
    if os.path.exists(DEPS):
        shutil.rmtree(DEPS)
    for d in (BIN, LIB, os.path.join(DEPS, 'share/qemu')):
        os.makedirs(d)
    for name, source in PROGRAMS.items():
        target = os.path.join(BIN, name)
        shutil.copy2(source, target)
        os.chmod(target, 0o755)
        fix(target, source, source, [])
    for plugin in PLUGINS:
        bundle_library(plugin, PROGRAMS['sdl-freerdp'], [os.path.dirname(PROGRAMS['sdl-freerdp']) + '/../lib'])
    # DockBridge runs inside FreeRDP and must use the same copies of its
    # libraries. It asks for them by short names, which are the same in the
    # Intel and Arm folders, so one universal DockBridge serves both.
    _, names, _ = load_commands(BRIDGE)
    changes = []
    for name in names:
        if not system(name) and not name.startswith('@rpath/'):
            new = bundle_library(resolve(name, BRIDGE, [], BRIDGE), PROGRAMS['sdl-freerdp'], [])
            alias(os.path.basename(name), new)
            changes += ['-change', name, '@rpath/' + os.path.basename(name)]
    rpaths, _, _ = load_commands(BRIDGE)
    for rp in rpaths:
        changes += ['-delete_rpath', rp]
    changes += ['-add_rpath', f'@loader_path/../Resources/deps-{ARCH}/lib']
    run('install_name_tool', *changes, BRIDGE)
    share = opt('qemu') + '/share/qemu'
    for item in QEMU_DATA:
        source, target = os.path.join(share, item), os.path.join(DEPS, 'share/qemu', item)
        (shutil.copytree if os.path.isdir(source) else shutil.copy2)(source, target)
    # Sign libraries first, then programs; QEMU needs the right to use the
    # Mac's hypervisor.
    for name in sorted(os.listdir(LIB)):
        if not os.path.islink(os.path.join(LIB, name)):
            run('codesign', '--force', '--sign', '-', os.path.join(LIB, name))
    rights = os.path.join(DEPS, 'hypervisor.entitlements')
    open(rights, 'wb').write(HYPERVISOR)
    for name in PROGRAMS:
        extra = ['--entitlements', rights] if name == QEMU else []
        run('codesign', '--force', '--sign', '-', *extra, os.path.join(BIN, name))
    os.remove(rights)
    print(f'{KIND}: {len(PROGRAMS)} programs and {len(copied)} libraries in {DEPS}')

main()
