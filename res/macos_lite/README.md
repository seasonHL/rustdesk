# Building RustDesk on Apple Silicon with Command Line Tools

From the repository root, run `python3 build_macos_lite.py`. The script produces
`build/RustDesk.app`, verifies its ad hoc signature and checks its version.
Use `python3 build_macos_lite.py --dmg` to also create and verify
`build/RustDesk-<version>-macos-arm64.dmg`. Start the app with
`open -n build/RustDesk.app`. If another RustDesk service is already running,
use `open -n build/RustDesk.app --args --no-server` for a UI smoke test.
The standard `build.py --flutter` and CI paths are unchanged.

## Prerequisites

- Apple Silicon macOS with standalone Command Line Tools in
  `/Library/Developer/CommandLineTools`, Git, Python 3.9+, Rust and Flutter with
  macOS artifacts. Tested on macOS 26.2 with Flutter 3.41.6 and Rust 1.95.
- Homebrew static libraries from `brew install libvpx opus jpeg-turbo`.
  Supply CMake 3.x and Ninja, or install `uv` to let the script provision them
  under `build/macos-lite/tools`.
- Initialize `libs/hbb_common` with `git submodule update --init libs/hbb_common`.
  On a fresh checkout, extract the matching ARM64 bridge artifact from the
  [bridge workflow](../../.github/workflows/bridge.yml) at the repository root.
  Its Rust, Dart and macOS header files are ignored by Git.
- The first build needs network access for Cargo, Pub and native library sources.
  Use a checkout path without spaces for the FFmpeg build.

## Scope

The script applies the repository's Apple Silicon Flutter patch to a staged copy.
It uses Flutter's release assembler, compiles the registered macOS plugins and
generates AppKit menu setup from the runner's XIB. A Cargo-only adapter compiles
cidre's Pomace Objective-C libraries with Clang and libtool. It accepts only that
project's ARM64 release invocation. No global tool paths are changed.

The app includes the native Rust service. Building does not install or replace
a system service. Use the standard release pipeline for distribution signing
and notarization. macOS permissions may need separate approval for this build.

The private build cache is `build/macos-lite/`. Remove it between builds when
changing SDKs, native dependency versions or patches. The finished app is outside
that directory.
