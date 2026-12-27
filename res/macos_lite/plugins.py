"""Compile the macOS plugins registered by Flutter without a Pods project."""

import json
import re
import subprocess
from pathlib import Path


def compile_plugins(work):
    root = work / 'flutter'
    modules = work / 'plugins'
    modules.mkdir(exist_ok=True)
    registrant = root / 'macos/Flutter/GeneratedPluginRegistrant.swift'
    imports = re.findall(r'^import (\w+)', registrant.read_text(), re.M)
    plugins = json.loads((root / '.flutter-plugins-dependencies').read_text())['plugins']['macos']
    paths = {p['name']: Path(p['path']) / ('darwin' if p.get('shared_darwin_source')
                                           else 'macos') for p in plugins}
    search = ['-F', work / 'out', '-I', modules, '-I', work / 'fmdb/src']
    objects = []
    for name in ['FMDB'] + [i for i in imports if i not in ('FlutterMacOS', 'Foundation')]:
        print(f'Compiling {name}', flush=True)
        if name == 'FMDB':
            dirs = [work / 'fmdb/src/fmdb']
        else:
            base = paths[name]
            sources = base / name / 'Sources'
            dirs = [base / 'Classes'] if not sources.exists() else [
                d for d in (sources / name, sources / (name + '_macos')) if d.is_dir()]
        files = sorted(file for d in dirs for file in d.rglob('*') if file.is_file())
        swift = [s for s in files if s.suffix == '.swift']
        objc = [s for s in files if s.suffix in ('.m', '.mm')]
        if not swift and not objc:
            raise RuntimeError(f'Missing native sources for {name}')
        folder = modules / name
        folder.mkdir(exist_ok=True)
        headers = {'sqflite': 'SqflitePlugin.h', 'window_size': 'FLEWindowSizePlugin.h',
                   'package_info_plus': 'FPPPackageInfoPlusPlugin.h',
                   'video_player_avfoundation': 'FVPVideoPlayerPlugin.h'}
        if name in headers:
            header = next(f for f in files if f.name == headers[name])
            (folder / 'module.modulemap').write_text(
                f'module {name} {{ header "{header}" export * }}\n')
        if swift:
            obj = folder / (name + '.o')
            flags = ['-import-underlying-module'] if name in headers else []
            if name == 'texture_rgba_renderer':
                flags += ['-emit-objc-header-path', folder / (name + '-Swift.h')]
            subprocess.run(['swiftc', '-swift-version', '5', '-O', '-whole-module-optimization',
                            '-parse-as-library', '-module-name', name, '-emit-module-path',
                            modules / (name + '.swiftmodule'), '-emit-object', '-o', obj,
                            *search, *flags, *swift], check=True)
            objects.append(obj)
        for source in objc:
            obj = folder / (source.stem + '.o')
            subprocess.run(['clang', '-O2', '-fobjc-arc', '-fmodules', *search,
                            '-c', source, '-o', obj], check=True)
            objects.append(obj)
    return objects
