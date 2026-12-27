#!/usr/bin/env python3
"""Build the Apple Silicon RustDesk client with standalone Command Line Tools."""

import argparse
import os
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from res.macos_lite import deps
from res.macos_lite.plugins import compile_plugins
from res.macos_lite.runner import generate_runner

ROOT = Path(__file__).resolve().parent
WORK = ROOT / 'build/macos-lite'
FLUTTER = WORK / 'flutter'
OUT = WORK / 'out'
RUNNER = FLUTTER / 'macos/Runner'
RELEASE = WORK / 'cargo/release'
DEPLOYMENT = '12.3'
JOBS = 5


def run(*args, cwd=ROOT, **kwargs):
    subprocess.run(args, check=True, cwd=cwd, **kwargs)


def prepare_flutter():
    # Apply the repository's Apple Silicon compatibility patch outside the checkout.
    # Its git apply must run at a work tree root, and BSD sed needs a backup suffix.
    patches = WORK / '.github/patches'
    patches.mkdir(parents=True, exist_ok=True)
    lock = '.github/patches/flutter_3.44_pubspec.lock.diff'
    shutil.copyfile(ROOT / lock, WORK / lock)
    for name in ['lib', 'assets', 'macos']:
        if (FLUTTER / name).exists():
            shutil.rmtree(FLUTTER / name)
        ignore = shutil.ignore_patterns('Pods', 'ephemeral', 'xcuserdata', 'build') if name == 'macos' else None
        shutil.copytree(ROOT / 'flutter' / name, FLUTTER / name, ignore=ignore)
    for name in ['.metadata', 'pubspec.yaml', 'pubspec.lock']:
        shutil.copyfile(ROOT / 'flutter' / name, FLUTTER / name)
    patch = (ROOT / '.github/patches/apply_flutter_3.44_source_patches.sh').read_text()
    with tempfile.TemporaryDirectory(dir=WORK) as repo:
        run('git', 'init', '-q', repo)
        run('/bin/bash', cwd=WORK, input=patch.replace('sed -i ', "/usr/bin/sed -i '' "), text=True,
            env=dict(os.environ, GIT_DIR=str(Path(repo) / '.git'), GIT_WORK_TREE=str(WORK)))
    if subprocess.run(['flutter', 'pub', 'get', '--offline'], cwd=FLUTTER).returncode:
        run('flutter', 'pub', 'get', cwd=FLUTTER)
    run('flutter', 'assemble', '--no-version-check', f'--output={OUT}', '-dTargetPlatform=darwin',
        '-dTargetFile=lib/main.dart', '-dBuildMode=release', '-dDarwinArchs=arm64',
        f'-dSdkRoot={os.environ["SDKROOT"]}', '-dTreeShakeIcons=false',
        'release_macos_bundle_flutter_assets', cwd=FLUTTER)
    for dsym in OUT.glob('*.framework.dSYM'):
        shutil.rmtree(dsym)


def compile_rust():
    shim = WORK / 'pomace-bin/xcodebuild'
    shim.parent.mkdir(exist_ok=True)
    shutil.copyfile(ROOT / 'res/macos_lite/pomace.sh', shim)
    shim.chmod(0o755)
    env = dict(os.environ, VCPKG_ROOT=str(WORK), CARGO_TARGET_DIR=str(WORK / 'cargo'),
               PATH=f'{shim.parent}:{os.environ["PATH"]}', CARGO_BUILD_JOBS=str(JOBS),
               CARGO_PROFILE_RELEASE_LTO='off', CARGO_PROFILE_RELEASE_CODEGEN_UNITS='16',
               CARGO_PROFILE_RELEASE_STRIP='debuginfo')
    env.pop('VCPKG_INSTALLED_ROOT', None)
    run('cargo', 'build', '--locked', '--release', '--lib', '--bin', 'service', '--features',
        'flutter,hwcodec,unix-file-copy-paste,screencapturekit', env=env)


def write_info(contents):
    name, number = re.search(r'^version: ([\d.]+)\+(\d+)', (FLUTTER / 'pubspec.yaml').read_text(), re.M).groups()
    info = plistlib.loads((RUNNER / 'Info.plist').read_bytes())
    info.pop('NSMainNibFile')
    copyright_line = (RUNNER / 'Configs/AppInfo.xcconfig').read_text().split('PRODUCT_COPYRIGHT = ')[1]
    info.update(CFBundleDevelopmentRegion='en', CFBundleExecutable='RustDesk',
                CFBundleIdentifier='com.carriez.rustdesk', CFBundleName='RustDesk',
                CFBundleShortVersionString=name, CFBundleVersion=number, CFBundleIconFile='AppIcon.icns',
                LSMinimumSystemVersion=DEPLOYMENT, NSHumanReadableCopyright=copyright_line.strip())
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))


def package(app, objects):
    contents = app / 'Contents'
    mac, frameworks = contents / 'MacOS', contents / 'Frameworks'
    for folder in [mac, frameworks, contents / 'Resources']:
        folder.mkdir(parents=True)
    write_info(contents)
    shutil.copyfile(RUNNER / 'AppIcon.icns', contents / 'Resources/AppIcon.icns')
    for name in ['App.framework', 'FlutterMacOS.framework']:
        run('ditto', OUT / name, frameworks / name)
        run('codesign', '--force', '--sign', '-', frameworks / name)
    core = frameworks / 'liblibrustdesk.dylib'
    shutil.copy(RELEASE / core.name, core)
    shutil.copy(RELEASE / 'service', mac / 'service')
    for binary in [core, mac / 'service']:
        run('codesign', '--force', '--sign', '-', binary)

    delegate = WORK / 'AppDelegate.swift'
    generate_runner(RUNNER, delegate)
    run('swiftc', '-swift-version', '5', '-O', '-parse-as-library', '-module-name', 'RustDesk',
        '-F', OUT, '-I', WORK / 'plugins', '-I', WORK / 'fmdb/src',
        '-import-objc-header', RUNNER / 'bridge_generated.h', delegate,
        RUNNER / 'MainFlutterWindow.swift', FLUTTER / 'macos/Flutter/GeneratedPluginRegistrant.swift',
        *objects, core, '-framework', 'FlutterMacOS', '-framework', 'AppKit', '-lsqlite3', '-lc++',
        '-Xlinker', '-rpath', '-Xlinker', '@executable_path/../Frameworks', '-o', mac / 'RustDesk')
    run('codesign', '--force', '--sign', '-', '--entitlements', RUNNER / 'Release.entitlements', app)
    run('codesign', '--verify', '--strict', '--deep', app)
    version = subprocess.check_output([mac / 'RustDesk', '--version'], text=True, timeout=20).strip()
    if version != plistlib.loads((contents / 'Info.plist').read_bytes())['CFBundleShortVersionString']:
        raise RuntimeError(f'Unexpected RustDesk version: {version!r}')
    print(f'RustDesk {version} verified')


def create_dmg(app):
    version = plistlib.loads((app / 'Contents/Info.plist').read_bytes())['CFBundleShortVersionString']
    image = app.with_name(f'RustDesk-{version}-macos-arm64.dmg')
    with tempfile.TemporaryDirectory(dir=WORK) as temp:
        files = Path(temp) / 'files'
        files.mkdir()
        run('ditto', app, files / app.name)
        staged = Path(temp) / image.name
        run('hdiutil', 'create', '-fs', 'HFS+', '-format', 'UDZO', '-volname', 'RustDesk ARM64',
            '-srcfolder', files, staged)
        run('hdiutil', 'verify', staged)
        staged.replace(image)
    print(image)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dmg', action='store_true', help='Also create and verify a local disk image')
    args = parser.parse_args()
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        raise SystemExit('This build is for Apple Silicon Macs.')
    for file in ['src/bridge_generated.rs', 'src/bridge_generated.io.rs',
                 'flutter/lib/generated_bridge.dart', 'flutter/lib/generated_bridge.freezed.dart',
                 'flutter/macos/Runner/bridge_generated.h']:
        if not (ROOT / file).is_file():
            raise SystemExit(f'Missing {file}. Restore the matching CI bridge artifact first.')
    work_bin = WORK / 'tools/bin'
    os.environ.update(DEVELOPER_DIR='/Library/Developer/CommandLineTools',
                      MACOSX_DEPLOYMENT_TARGET=DEPLOYMENT, FLUTTER_SUPPRESS_ANALYTICS='true')
    os.environ['SDKROOT'] = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    os.environ['LIBCLANG_PATH'] = os.environ['DEVELOPER_DIR'] + '/usr/lib'
    WORK.mkdir(parents=True, exist_ok=True)
    if not (shutil.which('cmake') and shutil.which('ninja')):
        if not (work_bin / 'cmake').exists() or not (work_bin / 'ninja').exists():
            if not shutil.which('uv'):
                raise SystemExit('Install cmake and ninja, or provide uv for an isolated install.')
            run('uv', 'venv', WORK / 'tools')
            run('uv', 'pip', 'install', '--python', work_bin / 'python', 'cmake==3.31.6', 'ninja==1.13.2')
        os.environ['PATH'] = f'{work_bin}:{os.environ["PATH"]}'
    print('Preparing native libraries', flush=True)
    deps.prepare(WORK, JOBS)
    print('Building Rust core and service', flush=True)
    compile_rust()
    print('Building Flutter runtime and assets', flush=True)
    prepare_flutter()
    objects = compile_plugins(WORK)
    output = ROOT / 'build/RustDesk.app'
    with tempfile.TemporaryDirectory(dir=WORK) as temp:
        staged = Path(temp) / output.name
        package(staged, objects)
        if output.exists():
            output.rename(Path(temp) / 'previous.app')
        try:
            staged.rename(output)
        except OSError:
            if (Path(temp) / 'previous.app').exists():
                (Path(temp) / 'previous.app').rename(output)
            raise
    print(output)
    if args.dmg:
        create_dmg(output)


if __name__ == '__main__':
    main()
