#!/usr/bin/env python3
"""Collect the source and license files for the exact Homebrew kegs in a bundle."""
import csv
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.parse
import zipfile
from pathlib import Path, PurePosixPath

OWNER_INVENTORY = "BUNDLED-HOMEBREW.tsv"
LICENSE_NAME = re.compile(
    r"(?:LICEN[CS]ES?|COPYING(?:v[23])?|COPYRIGHT|NOTICE|PATENTS|AUTHORS|LEGAL|DISCLAIMER|FTL|GPLv2)(?:[._-].*)?$",
    re.IGNORECASE,
)
FULL_TEXT_NAME = re.compile(r"(?:LICEN[CS]ES?|COPYING(?:v[23])?|COPYRIGHT|FTL|GPLv2)(?:[._-].*)?$",
                            re.IGNORECASE)
# Hash the whitespace-normalized numbered GNU license terms.
# This ignores address and formatting changes while detecting incomplete terms.
GNU_TERMS = {
    "GPL-2.0": "2f85b2d3d73f9bd1d8331c225367d60f40cac3c53d4d963ecac7f67acaf75ec2",
    "GPL-3.0": "98b68952969f6f1ac8ace0e2cd02cde872f3be8c77e9b0c2c1b5e8cd57bd534d",
    "LGPL-2.0": "109340bd0f19cfe8d77ca5fdf9335a0064c6377cd065da8094415298ae8f403e",
    "LGPL-2.1": "3c0b7f5c08d515fac99c8b0a69d6dc5484d701262873bf3527cdb108e4e7e7ba",
    "LGPL-3.0": "c3da1c3b58611f25a2ae990ca97a51c4bc837b8e598f80b25ec2e32d57179d2a",
}
# For split license inventories, require the texts for the shipped components.
GSTREAMER_TEXTS = {
    f"subprojects/{part}/COPYING": "LGPL-2.1"
    for part in ("gstreamer", "gst-plugins-base", "gst-plugins-good", "gst-plugins-bad", "gst-libav")
}
GSTREAMER_TEXTS["subprojects/gst-plugins-good/gst/rtsp/COPYING.MIT"] = "MIT"
FFMPEG_TEXTS = {
    "COPYING.GPLv2": "GPL-2.0",
    "COPYING.GPLv3": "GPL-3.0",
    "COPYING.LGPLv2.1": "LGPL-2.1",
    "COPYING.LGPLv3": "LGPL-3.0",
}
KEG_PART = re.compile(r"[a-zA-Z0-9@+_.-]+")



# Some GNU project hosts refuse CI runners. The GNU mirror network carries the
# same release archives, and the recipe checksum still has to match.
GNU_HOSTS = {"gmplib.org", "ftp.gnu.org", "ftpmirror.gnu.org"}
GNU_MIRRORS = ("https://ftpmirror.gnu.org/gnu", "https://mirrors.kernel.org/gnu")


def seed_from_gnu_mirror(formula, stable_source, cached):
    url = urllib.parse.urlsplit(stable_source.get("url") or "")
    checksum = stable_source.get("checksum")
    if url.hostname not in GNU_HOSTS or not checksum or cached.exists():
        return False
    name = PurePosixPath(url.path).name
    cached.parent.mkdir(parents=True, exist_ok=True)
    project = PurePosixPath(url.path).parent.name
    for mirror in GNU_MIRRORS:
        candidate = f"{mirror}/{project}/{name}"
        partial = cached.with_name(cached.name + ".mirror")
        print(f"note: {formula}: retrying the archive from {candidate}", flush=True)
        result = subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error",
                                 "--retry", "3", "--connect-timeout", "20",
                                 "--output", partial, candidate])
        if result.returncode == 0 and sha256(partial) == checksum:
            partial.rename(cached)
            return True
        partial.unlink(missing_ok=True)
    return False

def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def brew(*args, env):
    return subprocess.run(["brew", *args], env=env, check=True, text=True,
                          stdout=subprocess.PIPE).stdout


def staged_kegs(prefix, cellar):
    with (prefix / "BUNDLED-DEPENDENCIES.tsv").open() as inventory:
        expected = {row[1] for row in csv.reader(inventory, delimiter="\t")
                    if row[0] == "Homebrew"}
    seen = set()
    kegs = set()
    with (prefix / OWNER_INVENTORY).open() as inventory:
        for row in csv.DictReader(inventory, delimiter="\t"):
            staged = row["path"]
            formula, version = row["formula"], row["keg_version"]
            relative = PurePosixPath(row["keg_path"])
            if (not all(KEG_PART.fullmatch(part) and part not in {".", ".."}
                        for part in (formula, version))
                    or relative.is_absolute() or ".." in relative.parts):
                raise ValueError(f"invalid Homebrew origin for {staged}")
            keg = cellar / formula / version
            origin = keg / relative
            packaged = prefix / staged
            if (staged not in expected or staged in seen or not packaged.is_file()
                    or not packaged.resolve().is_relative_to(prefix)):
                raise ValueError(f"invalid staged Homebrew entry {staged}")
            if not origin.is_file() or not origin.resolve().is_relative_to(keg):
                raise ValueError(f"missing or escaping Cellar source for {staged}")
            kegs.add((formula, version))
            seen.add(staged)
    if not kegs or expected != seen:
        raise ValueError("the Homebrew owner inventory must cover every bundled Homebrew file")
    return sorted(kegs)


def is_license_file(path):
    return LICENSE_NAME.fullmatch(path.name) or path.parent.name == "LICENSES"


def copy_tree_licenses(tree, destination):
    for file in sorted(tree.rglob("*")):
        if (is_license_file(file) and file.is_file()
                and file.resolve().is_relative_to(tree)):
            target = destination / file.relative_to(tree)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(file, target)


def notice_path(destination, name):
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or not is_license_file(path):
        return None
    return destination / path


def copy_archive_licenses(archive, destination, select=lambda _: True):
    roots = set()

    def copy_notice(name, stream):
        path = PurePosixPath(name)
        roots.add(path.parts[0] if len(path.parts) > 1 else None)
        target = notice_path(destination, name)
        if target is None or not select(path):
            return
        target.parent.mkdir(parents=True, exist_ok=True)
        with stream() as source, target.open("wb") as output:
            shutil.copyfileobj(source, output)

    if zipfile.is_zipfile(archive):
        with zipfile.ZipFile(archive) as source:
            for member in source.infolist():
                if not member.is_dir():
                    copy_notice(member.filename, lambda: source.open(member))
    else:
        try:
            source = tarfile.open(archive, "r|*")
        except tarfile.ReadError:
            return destination
        with source:
            for member in source:
                if member.isfile():
                    copy_notice(member.name, lambda: source.extractfile(member))
    if len(roots) == 1:
        root, = roots
        if root is not None and root not in {".", "..", "/"}:
            return destination / root
    return destination


def full_text_types(path):
    raw = path.read_text(encoding="utf-8", errors="replace").lower()
    text = " ".join(re.sub(r"^\s*\* ?", "", raw, flags=re.MULTILINE).split())
    found = set()
    # Some projects, such as mpg123, concatenate multiple complete GNU texts.
    gnu = re.compile(r"^\s*gnu (?:(lesser|library) )?general public license\s+version ([0-9.]+),",
                     re.MULTILINE)
    headings = list(gnu.finditer(raw))
    for index, heading in enumerate(headings):
        end = headings[index + 1].start() if index + 1 < len(headings) else len(raw)
        section = raw[heading.end():end]
        first_clause = re.search(r"^\s*0\.\s+", section, re.MULTILINE)
        if first_clause is None:
            continue
        version = heading[2] if "." in heading[2] else f"{heading[2]}.0"
        identifier = f"{'LGPL' if heading[1] else 'GPL'}-{version}"
        terms = " ".join(section[first_clause.start():].split())
        terms = terms.partition("end of terms and conditions")[0].strip()
        if GNU_TERMS.get(identifier) == hashlib.sha256(terms.encode()).hexdigest():
            found.add(identifier)

    if (text.startswith("apache license version 2.0,")
            and "end of terms and conditions" in text
            and "accepting warranty or additional liability" in text):
        found.add("Apache-2.0")
    if all(term in text for term in (
        "without restriction", "copies or substantial portions", "without warranty of any kind",
        "other dealings in the software",
    )):
        found.add("MIT")
    # X.Org libraries use the Open Group form of MIT, which Homebrew declares as MIT.
    if all(term in text for term in (
        "permission to use, copy, modify, distribute, and sell", "hereby granted without fee",
        "copies or substantial portions", "without warranty of any kind",
        "other dealings in the software",
    )):
        found.add("MIT")
    if all(term in text for term in (
        "redistribution and use in source and binary forms", "redistributions of source code",
        "redistributions in binary form", "possibility of such damage",
    )):
        if "express patent grant included" in text:
            found.add("BSD-2-Clause-Patent")
        elif "endorse or promote" in text:
            found.add("BSD-3-Clause")
        else:
            found.add("BSD-2-Clause")
        # Some projects concatenate their two BSD texts in a single COPYING.
        if text.count("redistribution and use in source and binary forms") > 1:
            for grant in text.split("redistribution and use in source and binary forms")[1:]:
                if "possibility of such damage" in grant and "endorse or promote" not in grant:
                    found.add("BSD-2-Clause")
    if all(term in text for term in (
        "permission to use, copy, modify, and/or distribute this", "with or without fee",
        "disclaims all warranties", "performance of this software",
    )):
        found.add("ISC" if "permission notice appear in all copies" in text else "0BSD")
    if all(term in text for term in (
        "permission is granted to anyone", "the origin of this software",
        "altered source versions", "source distribution",
    )):
        found.add("Zlib")
    if all(term in text for term in (
        "png reference library license version 2", "permission is hereby granted",
        "altered source versions", "source or altered source distribution",
    )):
        found.add("libpng-2.0")
    if all(term in text for term in (
        "this license applies to all files", "redistribution", "end of ftl.txt",
    )):
        found.add("FTL")
    if all(term in text for term in (
        "permission to use, copy, modify, distribute, and sell", "supporting documentation",
        "specific, written prior permission", "performance of this software",
    )):
        found.add("HPND-sell-variant")
    if all(term in text for term in (
        "permission is hereby granted, without written agreement", "following two paragraphs",
        "specifically disclaims any warranties", "maintenance, support, updates",
    )):
        found.add("MIT-Modern-Variant")
    if "written by colin plumb" in text and "is in the public domain" in text:
        found.add("LicenseRef-Homebrew-public-domain")
    if all(term in text for term in (
        "unicode", "permission is hereby granted, free of charge",
        "data files or software", "use or performance of the data files or software",
    )):
        found.add("Unicode-3.0")
    if all(term in text for term in (
        "unicode copyright", "trademarks of unicode, inc.", "terms of use",
        "restricted rights legend", "waiver of damages",
    )):
        found.add("Unicode-TOU")
    if all(term in text for term in (
        "unicode", "data files", "permission is hereby granted", "without warranty of any kind",
    )):
        found.add("Unicode-DFS-2016")
    return found


def has_declared_text(expression, texts):
    # Homebrew emits SPDX expressions with parentheses and AND/OR operators.
    # Evaluate each branch so an OR alternative does not hide a missing AND term.
    tokens = iter(re.findall(r"[a-zA-Z0-9.+-]+|[()]", expression))
    token = next(tokens, None)

    def advance():
        nonlocal token
        token = next(tokens, None)

    def primary():
        if token == "(":
            advance()
            result = evaluate("OR", conjunction)
            if token != ")":
                raise ValueError(f"unbalanced license expression {expression}")
            advance()
            return result
        if token is None or token in {")", "AND", "OR", "WITH"}:
            raise ValueError(f"invalid license expression {expression}")
        identifier = token.removesuffix("-or-later").removesuffix("-only").removesuffix("+")
        advance()
        if token == "WITH":
            # Exceptions require an explicitly supported text and scope.
            raise ValueError(f"unreviewed license exception in {expression}")
        return identifier in texts and (identifier != "LGPL-3.0" or "GPL-3.0" in texts)

    def evaluate(operator, operand):
        results = [operand()]
        while token == operator:
            advance()
            results.append(operand())
        return all(results) if operator == "AND" else any(results)

    def conjunction():
        return evaluate("AND", primary)

    result = evaluate("OR", conjunction)
    if token is not None:
        raise ValueError(f"invalid license expression {expression}")
    return result


def require_formula_licenses(formula, expression, licenses, upstream):
    cellar = licenses / "cellar"
    # Only project-level documents count for the keg, not nested dependencies.
    docs = [*cellar.glob("*"), *cellar.glob("share/doc/*/*"), *cellar.glob("share/licenses/*/*"),
            *upstream.glob("*"), *upstream.glob("doc*/*"), *upstream.glob("LICENSES/*")]
    texts = set().union(*(full_text_types(path) for path in docs if path.is_file()
                          and (FULL_TEXT_NAME.fullmatch(path.name) or path.parent.name == "LICENSES")))

    required = {}
    if formula == "gstreamer":
        # The recipe describes the monorepo. Audit the five shipped plugin families.
        expression = "LGPL-2.1-or-later AND MIT"
        required = GSTREAMER_TEXTS
    elif formula == "ffmpeg":
        required = FFMPEG_TEXTS
    elif formula == "gettext":
        required = {
            "gettext-runtime/intl/COPYING.LIB": "LGPL-2.1",
            "gettext-runtime/libasprintf/COPYING.LIB": "LGPL-2.1",
        }
    elif formula == "fontconfig":
        # Upstream's COPYING credits the Unicode data and links to its license.
        # Include the full Unicode text alongside the upstream notices.
        unicode_text = Path(__file__).resolve().parents[1] / "licenses/Unicode-3.0.txt"
        expected = "e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96"
        if not unicode_text.is_file() or sha256(unicode_text) != expected:
            raise ValueError(f"{formula}: missing full license text Unicode-3.0")
        shutil.copyfile(unicode_text, licenses / unicode_text.name)
        texts.add("Unicode-3.0")
    elif formula == "unixodbc":
        # The command-line tools are GPL and carry their text in exe/.
        required = {"exe/COPYING": "GPL-2.0"}
    elif formula == "libidn2":
        # The recipe includes the program, gnulib and manual pages. This bundle
        # carries the shared library and the Unicode files used to build it.
        expression = "(GPL-2.0-or-later OR LGPL-3.0-or-later) AND Unicode-TOU AND Unicode-DFS-2016"

    for path, kind in required.items():
        candidates = [cellar / path, upstream / path]
        if not any(item.is_file() and kind in full_text_types(item) for item in candidates):
            raise ValueError(f"{formula}: missing full license text {path}")
        texts.add(kind)
    if not has_declared_text(expression, texts):
        raise ValueError(f"{formula}: missing full license text for {expression}")


def copy_build_inputs(cache, target, main):
    # Keep source downloads, VCS trees, and formula-specific build caches. Drop
    # Homebrew's catalog, transient aliases and VCS administrative directories.
    for entry in sorted(cache.iterdir()):
        if entry.name in {"api", "locks", "logs"} or entry.is_symlink():
            continue
        if entry.is_file():
            if entry != main:
                target.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(entry, target / entry.name)
            continue

        def ignore(path, names):
            return {name for name in names
                    if name in {".git", ".svn", ".hg", ".bzr", "CVS"}
                    or Path(path, name) == main}

        if entry != main:
            shutil.copytree(entry, target / entry.name, symlinks=True, ignore=ignore)


def collect_formula(keg, source, licenses, work):
    formula, version = keg.parent.name, keg.name
    recipe = keg / ".brew" / f"{formula}.rb"
    if not recipe.is_file():
        raise ValueError(f"{formula} {version} has no installed formula recipe")
    receipt = json.loads((keg / "INSTALL_RECEIPT.json").read_text())
    receipt_source = receipt.get("source", {})
    if receipt_source.get("tap") != "homebrew/core" or receipt_source.get("spec", "stable") != "stable":
        raise ValueError(f"{formula} {version} must be an official stable Homebrew keg")

    source.mkdir(parents=True)
    print(f"Collecting corresponding source for {formula} {version}", flush=True)
    with tempfile.TemporaryDirectory(prefix="brew-source-", dir=work) as cache_name:
        cache = Path(cache_name)
        # Downloads go to a private cache, but formula metadata must come from
        # the same API snapshot that installed the kegs. A fresh cache would
        # download newer metadata and describe a later release.
        default_cache = Path(os.environ.get("HOMEBREW_CACHE")
                             or Path.home() / "Library" / "Caches" / "Homebrew")
        if (default_cache / "api").is_dir():
            (cache / "api").symlink_to(default_cache / "api", target_is_directory=True)
        env = dict(os.environ, HOMEBREW_CACHE=cache_name, HOMEBREW_NO_AUTO_UPDATE="1",
                   HOMEBREW_NO_ANALYTICS="1")  # NO_AUTO_UPDATE also stops API refresh
        # Homebrew refuses to load a formula from a file path in API mode, so
        # query by name; the version check below ties it to the installed keg.
        metadata, = json.loads(brew("info", "--json=v2", "--formula", formula,
                                   env=env))["formulae"]
        stable = metadata["versions"]["stable"]
        revision = metadata.get("revision", 0)
        expected_version = f"{stable}_{revision}" if revision else stable
        # A revision bump rebuilds the same upstream release, so a keg one
        # revision behind still matches the fetched source. The installed
        # recipe copied below records the exact build that was shipped.
        same_release = version.split("_")[0] == stable
        if metadata["name"] != formula or not same_release:
            raise ValueError(f"{formula}: installed keg {version} differs from recipe {expected_version}")
        if expected_version != version:
            print(f"note: {formula} keg {version} is a revision behind {expected_version}; "
                  f"same upstream release {stable}", flush=True)

        stable_source = metadata["urls"]["stable"]
        cached = Path(brew("--cache", "--build-from-source", "--formula", formula,
                           env=env).strip())
        # Homebrew can skip a formula's custom fetch hook if its build
        # dependencies are missing, while still successfully fetching its archive.
        fetch = subprocess.run(["brew", "fetch", "--build-from-source", "--retry",
                                "--formula", "--debug", formula], env=env,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(fetch.stdout, end="")
        if fetch.returncode and seed_from_gnu_mirror(formula, stable_source, cached):
            # The archive is now in the cache, so Homebrew verifies it and
            # fetches the remaining patches and resources as usual.
            fetch = subprocess.run(["brew", "fetch", "--build-from-source", "--retry",
                                    "--formula", "--debug", formula], env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            print(fetch.stdout, end="")
        fetch.check_returncode()
        if re.search(r"Not running .+`fetch`", fetch.stdout):
            raise ValueError(f"{formula}: install the dependencies required to run its source fetch hook")

        cached = cached.resolve(strict=True)
        if not cached.is_relative_to(cache):
            raise ValueError(f"{formula}: source download is outside its isolated cache")

        if cached.is_dir():
            git_revision = stable_source.get("revision")
            head = subprocess.check_output(["git", "-C", cached, "rev-parse", "HEAD"],
                                           text=True).strip()
            if not git_revision or head != git_revision:
                raise ValueError(f"{formula}: fetched git checkout does not match the recipe revision")
            download = source / "upstream.tar"
            subprocess.run(["tar", "--exclude=.git", "-cf", download, "-C", cached, "."],
                           env=dict(env, COPYFILE_DISABLE="1"), check=True)
        else:
            download = source / cached.name
            shutil.copyfile(cached, download)
            if sha256(download) != stable_source.get("checksum"):
                raise ValueError(f"{formula}: archive does not match the recipe checksum")
        copy_build_inputs(cache, source / "build-inputs", cached)

    shutil.copyfile(recipe, source / recipe.name)
    provenance = {
        "formula": formula,
        "keg_version": version,
        "homebrew_version": receipt.get("homebrew_version"),
        "tap": receipt_source["tap"],
        "tap_git_head": receipt_source.get("tap_git_head"),
        "poured_from_bottle": receipt.get("poured_from_bottle"),
        "recipe_sha256": sha256(recipe),
        "bottle": metadata.get("bottle", {}).get("stable"),
        "source": stable_source,
    }
    (source / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
    license_expression = metadata.get("license")
    if not license_expression:
        raise ValueError(f"{formula}: installed recipe has no license declaration")
    licenses.mkdir(parents=True)
    (licenses / "FORMULA.txt").write_text(f"{formula} {version}\n{license_expression}\n")
    copy_tree_licenses(keg, licenses / "cellar")
    upstream = copy_archive_licenses(download, licenses / "upstream")
    require_formula_licenses(formula, license_expression, licenses, upstream)
    return stable_source["url"], sha256(download), download.name, license_expression


def write_formula_sources(prefix, cellar, sources):
    work = sources.parent
    # Check every formula before failing, so one build reports every gap.
    errors = []
    with (prefix / "SOURCES.txt").open("a") as index:
        index.write("\nHomebrew formula\tKeg version\tSource URL\tSHA-256\tSource bundle path\tLicense\n")
        for formula, version in staged_kegs(prefix, cellar):
            directory = Path("homebrew", formula, version)
            notices = prefix / "LICENSES" / "Homebrew" / formula / version
            try:
                url, digest, name, license_expression = collect_formula(
                    cellar / formula / version, sources / directory, notices, work
                )
            except (OSError, ValueError, subprocess.CalledProcessError) as error:
                print(f"error: {formula}: {error}", file=sys.stderr, flush=True)
                errors.append(f"{formula}: {error}")
                continue
            fields = (formula, version, url, digest, str(directory / name), license_expression)
            index.write("\t".join(fields) + "\n")
    if errors:
        raise ValueError(f"{len(errors)} formulae failed: " + "; ".join(errors))


def write_toolchain_notices(sources, licenses):
    packages = (
        ("llvm-mingw-*.tar.gz", ("LICENSE.txt",)),
        ("llvm-project-*.tar.gz", (
            "LICENSE.TXT", "llvm/LICENSE.TXT", "compiler-rt/LICENSE.TXT", "libcxx/LICENSE.TXT",
            "libcxxabi/LICENSE.TXT", "libunwind/LICENSE.TXT",
        )),
        ("mingw-w64-*.tar.gz", (
            "COPYING", "COPYING.MinGW-w64/COPYING.MinGW-w64.txt",
            "COPYING.MinGW-w64-runtime/COPYING.MinGW-w64-runtime.txt",
            "DISCLAIMER", "DISCLAIMER.PD", "mingw-w64-libraries/winpthreads/COPYING",
        )),
    )
    for pattern, required in packages:
        archives = sorted(sources.glob(pattern))
        if len(archives) != 1:
            raise ValueError(f"expected one toolchain source archive matching {pattern}")
        archive, = archives
        destination = licenses / archive.name.removesuffix(".tar.gz")

        def select(path):
            # Keep the LLVM root and PE runtime notices only.
            if not archive.name.startswith("llvm-project-"):
                return True
            relative = PurePosixPath(*path.parts[1:]).as_posix()
            return relative in required or relative.split("/")[0] in {
                "llvm", "compiler-rt", "libcxx", "libcxxabi", "libunwind"
            } and len(path.parts) == 3

        copy_archive_licenses(archive, destination, select)
        for relative in required:
            if not any(path.is_file() and path.read_bytes().strip()
                       for path in destination.glob(f"*/{relative}")):
                raise ValueError(f"{archive.name}: missing full license text {relative}")


if __name__ == "__main__":
    prefix, cellar, sources = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    try:
        write_formula_sources(prefix, cellar, sources)
        write_toolchain_notices(sources / "toolchain", prefix / "LICENSES" / "toolchain")
        for path in sources.rglob("*"):
            if path.is_symlink() and (path.readlink().is_absolute()
                                      or not path.resolve().is_relative_to(sources)):
                raise ValueError(f"source bundle contains an escaping symlink: {path.relative_to(sources)}")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Cannot assemble corresponding source: {error}") from error
