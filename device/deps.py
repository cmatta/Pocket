"""Fetch pinned macOS 26 arm64 libraries for the build, never at app launch."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import re

BASE = Path(__file__).resolve().parent / ".build" / "tahoe"
# Homebrew's arm64_tahoe artifacts, pinned independently of the build OS.
PACKAGES = {
    "gdk-pixbuf": ("2.44.8", "f0ac042950d94a60fac215407e17eb883fbc9881c2943d972b947512d7b981aa"),
    "glib": ("2.90.3", "3cc289a3035f676a2964cd4a274725068411bfab0c7c630b753930d1a6dcfcb3"),
    "gettext": ("1.0", "3af5392939e50a6ef73e42799fc3ead6ef72fe0040c0a45183d04a4008306d6a"),
    "libpng": ("1.6.59", "de1c24778cb63a442682c1e6a391560662046a68c2f0c207ecb4abbc81e98cff"),
    "jpeg-turbo": ("3.2.2", "d867d0cb08cfb5cb393179bfff6ebb58ee3ba7e19d50c2023addd91ac6074ced"),
    "pcre2": ("10.50", "502f474e64361a467974dfed30cb604170c147eb13be8e046412a7a0bdb18be4"),
}


def run(*argv):
    return subprocess.check_output(argv, text=True)


def fetch(name):
    version, checksum = PACKAGES[name]
    archive = BASE / f"{name}-{checksum}.tar.gz"
    if not archive.exists():
        url = f"https://ghcr.io/v2/homebrew/core/{name}/blobs/sha256:{checksum}"
        with tempfile.NamedTemporaryFile(dir=BASE) as tmp:
            # Public, anonymous GHCR bottle request.
            run("curl", "-fsSL", "--retry", "3", "-H", "Authorization: Bearer QQ==", url, "-o", tmp.name)
            if sha256(Path(tmp.name).read_bytes()).hexdigest() != checksum:
                raise ValueError(f"Checksum mismatch: {name}")
            shutil.copyfile(tmp.name, archive)
    if sha256(archive.read_bytes()).hexdigest() != checksum:
        raise ValueError(f"Corrupt cache: {archive}")
    dest = BASE / name
    if not (dest / checksum).exists():
        with tempfile.TemporaryDirectory(dir=BASE) as stage:
            run("tar", "xf", archive, "-C", stage)
            path = Path(stage) / name / version
            if not path.is_dir():
                raise ValueError(f"Unexpected archive layout for {name}")
            if dest.exists():
                shutil.rmtree(dest)
            path.rename(dest)
            (dest / checksum).touch()


def relocate(path, prefix):
    """Give each image direct relative links, with no global search paths."""
    commands = run("otool", "-l", path)
    flags = []
    if path.suffix == ".dylib":
        flags += ["-id", "@loader_path/" + path.name]
    needed = []
    for item in commands.split("Load command "):
        if "cmd LC_RPATH" in item:
            flags += ["-delete_rpath", re.search(r"path (.+) \(offset", item)[1]]
        if "cmd LC_ID_DYLIB" in item or "DYLIB" not in item:
            continue
        match = re.search(r"name (.+) \(offset", item)
        if not match or match[1].startswith(("/usr/lib/", "/System/Library/")):
            continue
        name = Path(match[1]).name
        flags += ["-change", match[1], prefix + name]
        needed.append(name)
    path.chmod(0o755)
    if flags:
        run("install_name_tool", *flags, path)
    run("codesign", "-f", "-s", "-", path)
    return needed


def stage(bridge):
    frameworks = bridge.parent / "Frameworks"
    frameworks.mkdir(exist_ok=True)
    needed = relocate(bridge, "@loader_path/Frameworks/")
    seen = set()
    while needed:
        name = needed.pop()
        if name in seen:
            continue
        seen.add(name)
        source, = [BASE / pkg / "lib" / name for pkg in PACKAGES if (BASE / pkg / "lib" / name).is_file()]
        target = frameworks / name
        shutil.copyfile(source, target)
        needed.extend(relocate(target, "@loader_path/"))


def bundle(contents):
    frameworks = contents / "Frameworks"
    shutil.copytree(BASE.parents[1] / "Frameworks", frameworks)
    relocate(contents / "MacOS/bridge", "@loader_path/../Frameworks/")
    notices = contents / "Resources" / "Licenses"
    notices.mkdir(parents=True, exist_ok=True)
    for pkg, license in {
        "gdk-pixbuf": "COPYING", "glib": "LGPL-2.1-or-later.txt",
        "libpng": "LICENSE", "jpeg-turbo": "LICENSE.md", "pcre2": "LICENCE.md",
    }.items():
        shutil.copyfile(BASE / pkg / license, notices / f"{pkg}.txt")
    shutil.copyfile(notices / "glib.txt", notices / "gettext-libintl.txt")
    for name in ["COPYING", "AUTHORS"]:
        (notices / f"libgpod-{name}.txt").write_bytes(subprocess.check_output(
            ["tar", "xOf", BASE.parent / "libgpod.tar.bz2", f"libgpod-0.8.3/{name}"]))
    versions = "\n".join(f"{name} {value[0]} (arm64_tahoe, SHA256 {value[1]})" for name, value in PACKAGES.items())
    (notices / "Device.txt").write_text("libgpod 0.8.3 (modified; see device/build.sh). "
        "Bundled libraries from Homebrew; install names relocated. Only libintl from gettext is included.\n" + versions + "\n")


if __name__ == "__main__" and len(sys.argv) == 1:
    BASE.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(4) as pool:
        list(pool.map(fetch, PACKAGES))
elif __name__ == "__main__":
    {"stage": stage, "bundle": bundle}[sys.argv[1]](Path(sys.argv[2]))
