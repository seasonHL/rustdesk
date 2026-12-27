"""Build only the static macOS libraries used by the ARM64 client."""

import hashlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

ARCHIVES = {
    'aom': ('https://storage.googleapis.com/aom-releases/libaom-3.14.1.tar.gz',
            '44bf90dbd23e734d50e70a8c41c285193922938bd0d3bc2ee56764d181d55ef5'),
    'ffmpeg': ('https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/refs/tags/n7.1.1',
               'f117507dc501f2a6c11f9241d8d0c3213846cfad91764361af37befd6b6c523d'),
    'fmdb': ('https://codeload.github.com/ccgus/fmdb/tar.gz/refs/tags/2.7.12',
             '5100c9e1156f8099f4e92a495c482ef20574ebeafe96128ed215c6b067d63123'),
}


def run(*args, cwd=None):
    subprocess.run(args, check=True, cwd=cwd)


def unpack(work, name, dest):
    if name == 'yuv':
        # Gitiles tarballs include request timestamps. Fetch the exact vcpkg revision.
        rev = '0faf8dd0e004520a61a603a4d2996d5ecc80dc3f'
        run('git', 'init', '-q', dest)
        run('git', 'fetch', '--depth=1', 'https://chromium.googlesource.com/libyuv/libyuv', rev, cwd=dest)
        run('git', 'checkout', '--detach', rev, cwd=dest)
        return
    url, digest = ARCHIVES[name]
    archive = work / 'downloads' / (name + '.tar.gz')
    archive.parent.mkdir(exist_ok=True)
    if not archive.exists():
        tmp = archive.with_suffix('.part')
        run('curl', '-fLsS', '--retry', '3', '--connect-timeout', '20', '-o', tmp, url)
        tmp.replace(archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise RuntimeError(f'SHA-256 mismatch for {archive}')
    dest.mkdir(exist_ok=True)
    run('tar', '-xzf', archive, '--strip-components', '1', '-C', dest)


def ffmpeg(src, prefix, jobs):
    port = Path(__file__).resolve().parents[1] / 'vcpkg/ffmpeg'
    for number in ('0024', '0040', '0043', 'patch/0004', 'patch/0012', 'patch/0015'):
        patch, = port.glob(number + '-*.patch')
        run('patch', '-p1', '-i', patch, cwd=src)
    # Keep the common and VideoToolbox switches identical to the vcpkg overlay.
    recipe = (port / 'portfile.cmake').read_text()
    common = recipe.split('set(OPTIONS "', 1)[1].split('")', 1)[0]
    mac = recipe.split('elseif(VCPKG_TARGET_IS_OSX)', 1)[1].split('")', 1)[0]
    flags = re.findall(r'^--\S+', common + '\n' + mac, re.M)
    run('./configure', f'--prefix={prefix}', '--cc=clang', '--cxx=clang++', *flags, cwd=src)
    run('make', f'-j{jobs}', 'install', cwd=src)


def prepare(work, jobs):
    prefix = work / 'installed/arm64-osx'
    lib = prefix / 'lib'
    lib.mkdir(parents=True, exist_ok=True)
    brew = Path(subprocess.check_output(['brew', '--prefix'], text=True).strip()) / 'opt'
    for formula, archive in [('libvpx', 'libvpx.a'), ('opus', 'libopus.a'), ('jpeg-turbo', 'libjpeg.a')]:
        path = brew / formula
        if not (path / 'lib' / archive).is_file():
            raise RuntimeError(f'Missing {archive}. Run brew install {formula}')
        if not (lib / archive).exists():
            shutil.copyfile(path / 'lib' / archive, lib / archive)
            shutil.copytree(path / 'include', prefix / 'include', dirs_exist_ok=True)

    if not (work / 'fmdb/src/fmdb/FMDB.h').exists():
        unpack(work, 'fmdb', work / 'fmdb')
    for name, libraries in [('yuv', ['yuv']), ('aom', ['aom']), ('ffmpeg', ['avcodec', 'avformat', 'avutil'])]:
        if all((lib / f'lib{item}.a').exists() for item in libraries):
            continue
        with tempfile.TemporaryDirectory(dir=work) as scratch:
            src, build = Path(scratch) / name, Path(scratch) / 'build'
            unpack(work, name, src)
            if name == 'ffmpeg':
                ffmpeg(src, prefix, jobs)
                continue
            flags = ['-DCMAKE_BUILD_TYPE=Release', f'-DCMAKE_INSTALL_PREFIX={prefix}']
            if name == 'aom':
                flags += [f'-DENABLE_{k}=OFF' for k in ('DOCS', 'EXAMPLES', 'TESTDATA', 'TESTS', 'TOOLS')]
            else:
                flags += [f'-DJPEG_LIBRARY={lib}/libjpeg.a', f'-DJPEG_INCLUDE_DIR={prefix}/include']
            run('cmake', '-S', src, '-B', build, '-G', 'Ninja', *flags)
            run('cmake', '--build', build, '-j', str(jobs), '--target', 'install' if name == 'aom' else 'yuv')
            if name == 'yuv':
                shutil.copytree(src / 'include', prefix / 'include', dirs_exist_ok=True)
                shutil.copyfile(build / 'libyuv.a', lib / 'libyuv.a')
