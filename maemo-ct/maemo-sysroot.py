#!/usr/bin/env python3
"""Build a cross compiler's sysroot from Maemo 5 (Fremantle) packages.

    maemo-sysroot.py DIRECTORY PACKAGE...

Downloads the packages and everything they depend on, in the newest version
of the package repositories, checks them against the repositories' checksums
and unpacks them. Nothing is executed or installed, and no privileges are
needed. Run it again with more packages to extend a sysroot.

MAEMO_REPO, MAEMO_CLOSED and MAEMO_NOKIA change the mirrors; file:// works,
too. Downloaded packages are kept in the directory that MAEMO_CACHE names, by
default "debs" next to the sysroot.
"""
import functools
import gzip
import hashlib
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
import urllib.request

REPO = os.environ.get("MAEMO_REPO")
# This copy has the files of Nokia's closed components, such as the OpenGL ES
# headers, which the first one only lists
CLOSED = os.environ.get("MAEMO_CLOSED")
NOKIA = os.environ.get("MAEMO_NOKIA")

# Location of a package index: what its file names are relative to
INDEXES = {
    f"{REPO}/dists/fremantle/sdk/free/binary-armel/": REPO,
    f"{REPO}/dists/fremantle/sdk/non-free/binary-armel/": REPO,
    f"{REPO}/dists/fremantle/4bc37c7c77ebe90177c050b805a8dc79/"
    "nokia-binaries/binary-armel/": CLOSED,
    # The libraries of the last firmware, PR1.3
    f"{NOKIA}/fremantle/ssu/mr0/": f"{NOKIA}/fremantle/ssu/mr0",
}

# Programs and data that development packages drag in, but compilers ignore
SKIP = re.compile(
    r"(.*-(doc|docs|dbg|bin|utils|common-data|l10n.*)|(gcc|g\+\+|cpp).*|"
    r"libstdc\+\+.*|binutils|dpkg|debconf.*|python.*|perl.*|pkg-config|"
    r"install-info|bash|coreutils|busybox.*|mawk|sed|make|autotools-dev|"
    r"automake.*|autoconf.*|libtool|gettext.*|fontconfig|ttf-.*|upstart.*|"
    r"sysvinit.*|initscripts|adduser|passwd|tzdata|locales.*|ucf|udev|dsme|"
    r"mce|pulseaudio|osso-af-.*|hildon-theme.*|gconf2|xserver.*|gtk-doc.*)$")


def get(url):
    with urllib.request.urlopen(url, timeout=60) as reply:
        return reply.read()


def compare_versions(a, b):
    """Debian's order of version numbers."""
    def split(version):
        epoch, _, rest = version.rpartition(":")
        upstream, _, revision = rest.rpartition("-")
        return int(epoch or 0), upstream or revision, \
            revision if upstream else ""

    def order(c):
        return -1 if c == "~" else ord(c) if c.isalpha() else ord(c) + 256

    def compare(a, b):
        while a or b:
            text_a, text_b = (re.match(r"\D*", s)[0] for s in (a, b))
            a, b = a[len(text_a):], b[len(text_b):]
            for i in range(max(len(text_a), len(text_b))):
                x, y = (order(t[i]) if i < len(t) else 0
                        for t in (text_a, text_b))
                if x != y:
                    return x - y
            number_a, number_b = (re.match(r"\d*", s)[0] for s in (a, b))
            a, b = a[len(number_a):], b[len(number_b):]
            if int(number_a or 0) != int(number_b or 0):
                return int(number_a or 0) - int(number_b or 0)
        return 0

    a, b = split(a), split(b)
    return a[0] - b[0] or compare(a[1], b[1]) or compare(a[2], b[2])


def read_indexes():
    packages, providers = {}, {}
    for index, base in INDEXES.items():
        text = gzip.decompress(get(index + "Packages.gz"))
        for entry in text.decode("utf-8", "replace").split("\n\n"):
            p = dict(re.findall(r"^([\w-]+): *(.*)$", entry, re.M))
            if "Package" not in p:
                continue
            name = p["Package"]
            p["url"] = f"{base}/" + urllib.parse.quote(
                re.sub(r"^\./", "", p["Filename"]))
            packages.setdefault(name, []).append(p)
            for virtual in re.split(r",\s*", p.get("Provides", "")):
                providers.setdefault(virtual, set()).add(name)
    newest = functools.cmp_to_key(
        lambda a, b: compare_versions(a["Version"], b["Version"]))
    return {n: max(v, key=newest) for n, v in packages.items()}, providers


def resolve(names, packages, providers):
    """The packages and all their dependencies."""
    chosen, queue = {}, list(names)
    while queue:
        name = queue.pop(0)
        if name in chosen:
            continue
        if name not in packages:
            sys.exit(f"maemo-sysroot: no package {name}")
        chosen[name] = packages[name]
        depends = ",".join(packages[name].get(k, "")
                           for k in ("Pre-Depends", "Depends"))
        for choice in filter(None, re.split(r"\s*,\s*", depends)):
            options = [re.match(r"[^\s(]+", c)[0]
                       for c in re.split(r"\s*\|\s*", choice.strip())]
            if any(SKIP.match(o) for o in options):
                continue
            options += [p for o in options
                        for p in sorted(providers.get(o, ()))]
            found = next((o for o in options if o in packages), None)
            if found:
                queue.append(found)
            else:
                print(f"maemo-sysroot: {name} needs {choice}, not found")
    return chosen


def download(package, cache):
    path = os.path.join(cache, os.path.basename(package["Filename"]))
    if os.path.exists(path):
        with open(path, "rb") as f:
            data = f.read()
    else:
        data = get(package["url"])
    # The repositories date from 2010: most have nothing better than MD5
    for field, kind in ("SHA256", "sha256"), ("MD5sum", "md5"):
        if field in package:
            if hashlib.new(kind, data).hexdigest() != package[field]:
                sys.exit(f"maemo-sysroot: wrong checksum: {path}")
            break
    else:
        sys.exit(f"maemo-sysroot: no checksum for {path}")
    if not os.path.exists(path):
        with open(path + ".part", "wb") as f:
            f.write(data)
        os.replace(path + ".part", path)
    return path


def relocate(root):
    """Make absolute links relative, as they would leave the sysroot."""
    for directory, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(directory, name)
            if not os.path.islink(path):
                continue
            target = os.readlink(path)
            if target.startswith("/"):
                os.unlink(path)
                os.symlink(os.path.relpath(root + target, directory), path)
                if not os.path.exists(path) and \
                        re.search(r"\.(so|a)\b", name):
                    print(f"maemo-sysroot: dangling link {name} -> {target}")


def declare_long_double(root):
    """
    On Arm, long double is the same as double. Maemo's libm has the functions
    for it all the same, but its headers do not declare them, without which
    GCC's C++ library considers the whole of C99's mathematics missing.
    """
    for header in "math.h", "complex.h":
        path = os.path.join(root, "usr/include", header)
        if not os.path.exists(path):
            continue
        with open(path, encoding="latin-1") as f:
            text = f.read()
        condition = (r"(# *if \(__STDC__ - 0 \|\| __GNUC__ - 0\)) *\\\n"
                     r" *&& \(!defined __NO_LONG_DOUBLE_MATH"
                     r" \|\| defined __LDBL_COMPAT\)")
        text, count = re.subn(condition, r"\1", text)
        if count != 1:
            sys.exit(f"maemo-sysroot: {path} is not as expected")
        with open(path, "w", encoding="latin-1") as f:
            f.write(text)


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    root = os.path.abspath(sys.argv[1])
    cache = os.environ.get("MAEMO_CACHE",
                           os.path.join(os.path.dirname(root), "debs"))
    os.makedirs(cache, exist_ok=True)
    os.makedirs(root, exist_ok=True)
    chosen = resolve(sys.argv[2:], *read_indexes())
    for name, package in sorted(chosen.items()):
        print(f"{name} {package['Version']}")
        subprocess.run(["dpkg-deb", "-x", download(package, cache), root],
                       check=True)
    # Compilers need none of these
    for unused in ("bin", "sbin", "usr/bin", "usr/sbin", "etc", "var",
                   "usr/share/doc", "usr/share/man", "usr/share/locale",
                   "usr/lib/gconv", "opt"):
        shutil.rmtree(os.path.join(root, unused), ignore_errors=True)
    relocate(root)
    if "libc6-dev" in chosen:
        declare_long_double(root)


if __name__ == "__main__":
    main()
