"""Offline builds and hardware-free tests for NiseCapture on macOS."""

import hashlib
import os
import platform
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import cc3dsfs

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "Build"
LIBUSB = "libusb-1.0.29"
LIBUSB_SHA256 = "5977fc950f8d1395ccea9bd48c06b3f808fd3c2c961b44b0c2e6e29fc3a70a85"
DYLIB = "libusb-1.0.0.dylib"
SWIFT_MODULES = ["App/Camera.swift", "Stereo/Stereo.swift", "Recorder/MovieWriter.swift"]


def run(*args, cwd=ROOT, **kwargs):
    subprocess.run(args, cwd=cwd, check=True, **kwargs)


def swift(work, destination, *sources):
    run("swiftc", "-swift-version", "5", "-target", "arm64-apple-macosx13.0",
        "-module-cache-path", work / "Cache", "-O", *sources, "-o", destination)


def compile_libusb(work, archive, library):
    if not archive.is_file() or hashlib.sha256(archive.read_bytes()).hexdigest() != LIBUSB_SHA256:
        raise SystemExit(f"libusb のリリースファイル {LIBUSB}.tar.bz2 を指定してください。")
    run("tar", "-xjf", archive, "-C", work)
    directory = work / LIBUSB
    # Select portable pipe() even when building on an SDK that exposes pipe2().
    run("./configure", "--disable-static", "--enable-shared", cwd=directory,
        env=dict(os.environ, ac_cv_func_pipe2="no", CFLAGS="-O3 -mmacosx-version-min=13"),
        stdout=subprocess.DEVNULL)
    run("clang", "-O3", "-fvisibility=hidden", "-mmacosx-version-min=13", "-dynamiclib",
        "-I..", "-I.", "-Ios", "core.c", "descriptor.c", "hotplug.c", "io.c", "strerror.c",
        "sync.c", "os/events_posix.c", "os/threads_posix.c", "os/darwin_usb.c",
        "-framework", "IOKit", "-framework", "CoreFoundation", "-framework", "Security",
        "-lobjc", "-install_name", "@loader_path/" + DYLIB, "-o", library,
        cwd=directory / "libusb")


def build(work, upstream, archive):
    app = work / "NiseCapture.app"
    contents = app / "Contents"
    notices = contents / "Resources/notices"
    helpers = contents / "Helpers"
    for directory in [contents / "MacOS", helpers, notices]:
        directory.mkdir(parents=True)
    library = helpers / DYLIB
    helper = helpers / "NiseUSB"
    print("1/3  libusb", flush=True)
    compile_libusb(work, archive, library)
    print("2/3  NiseUSB", flush=True)
    includes = upstream / "include"
    devices = includes / "CaptureDeviceSpecific"
    run("clang++", "-std=c++20", "-O3", "-fvisibility=hidden", "-mmacosx-version-min=13",
        "-Wl,-dead_strip", "-I", work, "-I", work / LIBUSB / "libusb", "-I", includes,
        "-I", devices, "-I", devices / "CypressShared", "-I", devices / "Optimize_3DS",
        work / "protocol.cpp", upstream / "source/utils.cpp", "USB/NiseUSB.cpp", library,
        "-o", helper)
    print("3/3  NiseCapture", flush=True)
    swift(work, contents / "MacOS/NiseCapture", "App/main.swift", *SWIFT_MODULES)
    run("swift", "-module-cache-path", work / "Cache", ROOT / "Icon/Icon.swift", cwd=work)
    shutil.copyfile(work / "AppIcon.icns", contents / "Resources/AppIcon.icns")
    shutil.copyfile(ROOT / "App/Info.plist", contents / "Info.plist")
    shutil.copyfile(ROOT / "THIRD_PARTY.md", notices / "THIRD_PARTY.md")
    shutil.copyfile(upstream / "LICENSE", notices / "cc3dsfs-MIT.txt")
    shutil.copyfile(upstream / "other licenses/bin_files.txt", notices / "cc3dsfs-bin.txt")
    shutil.copyfile(work / LIBUSB / "COPYING", notices / "libusb-LGPL.txt")
    for item in (library, helper, app):
        run("codesign", "--sign", "-", "--force", item)
    run("codesign", "--verify", "--deep", "--strict", app)
    destination = OUTPUT / app.name
    if destination.exists() or destination.is_symlink():
        previous = Path(tempfile.mkdtemp(dir=OUTPUT, prefix="previous-")) / app.name
        destination.rename(previous)
        print("以前のアプリを保管しました。", previous.relative_to(ROOT))
    app.rename(destination)
    print("ビルド完了", destination.relative_to(ROOT))


def test(work, upstream):
    print("1/4  USB frame decoding", flush=True)
    run("clang++", "-std=c++20", "-O2", "-I", work, "-I", upstream / "include",
        "-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=all",
        "USB/test_frames.cpp", upstream / "source/utils.cpp", "-o", work / "frames")
    run(work / "frames", cwd=work)
    print("2/4  Stereo layouts", flush=True)
    swift(work, work / "stereo", "Stereo/Stereo.swift", "Stereo/Tests/main.swift")
    run(work / "stereo", cwd=work)
    print("3/4  Movie writing and recovery", flush=True)
    swift(work, work / "writer", "Recorder/MovieWriter.swift", "Recorder/Tests/VerifyMovieWriter.swift")
    run(work / "writer", cwd=work)
    print("4/4  Synthetic capture with a missing audio packet", flush=True)
    swift(work, work / "sync", "Tests/main.swift", *SWIFT_MODULES)
    run(work / "sync", work, ROOT / "Tests/fixture.py", cwd=work)
    print("すべてのテストに合格しました。")


def main():
    os.umask(0o077)
    is_test = sys.argv[1:2] == ["test"]
    if is_test and len(sys.argv) != 3:
        raise SystemExit("Usage: ./test.command <cc3dsfs>")
    if not is_test and len(sys.argv) != 4:
        raise SystemExit(f"Usage: ./build.command <cc3dsfs> <{LIBUSB}.tar.bz2>")
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise SystemExit("Apple Silicon の Mac でネイティブのターミナルを使用してください。")
    upstream = Path(sys.argv[2]).resolve()
    OUTPUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT, prefix=".work-") as folder:
        work = Path(folder)
        cc3dsfs.prepare(upstream, work, is_test)
        if is_test:
            test(work, upstream)
        else:
            build(work, upstream, Path(sys.argv[3]).resolve())


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        raise SystemExit(f"{error.cmd[0]} failed (exit {error.returncode})")
    except OSError as error:
        raise SystemExit(str(error))
