#!/usr/bin/env python3
"""Relocate and verify the Mach-O files in a native WineCx runtime."""
import argparse
import os
import re
import shutil
import subprocess
import tempfile
from collections import deque
from pathlib import Path

MACH_MAGIC = {
    bytes.fromhex(value) for value in
    ("feedfacf", "cffaedfe", "feedface", "cefaedfe", "cafebabe", "bebafeca",
     "cafebabf", "bfbafeca")
}
DYLIB_COMMANDS = {
    "LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_ID_DYLIB",
    "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB",
}
SONAME_DEFINE = re.compile(r"^([ \t]*#[ \t]*define[ \t]+)(SONAME_LIB\w+)([ \t]+)([^\n]+)$", re.M)
REQUIRED_SONAMES = {"SONAME_LIBFREETYPE", "SONAME_LIBGNUTLS", "SONAME_LIBODBC",
                    "SONAME_LIBSDL2", "SONAME_LIBVULKAN"}
INVENTORY = "BUNDLED-DEPENDENCIES.tsv"
HOMEBREW_INVENTORY = "BUNDLED-HOMEBREW.tsv"


def run(*args):
    return subprocess.check_output(args, text=True)


def system_path(name):
    normalized = os.path.normpath(name)
    return any((name == root or name.startswith(root + "/")) and
               (normalized == root or normalized.startswith(root + "/"))
               for root in ("/usr/lib", "/System"))


def is_macho(path):
    with path.open("rb") as binary:
        return binary.read(4) in MACH_MAGIC


def load_commands(path, arch):
    blocks = run("otool", "-arch", arch, "-l", path).split("\nLoad command ")[1:]
    if not blocks:
        raise SystemExit(f"{path}: otool returned no Mach-O load commands")
    commands = []
    for block in blocks:
        lines = (line.split(maxsplit=1) for line in block.splitlines())
        fields = {line[0]: line[1] for line in lines if len(line) == 2}
        command = fields.get("cmd")
        if command == "LC_RPATH" or command in DYLIB_COMMANDS:
            key = "path" if command == "LC_RPATH" else "name"
            if key not in fields:
                raise SystemExit(f"{path}: missing {key} in {command}")
            commands.append((command, fields[key].rsplit(" (offset ", 1)[0]))
    return commands


def inside(path, root):
    return path == root or root in path.parents


def macho_files(prefix):
    for file in sorted(prefix.rglob("*")):
        if file.is_symlink():
            target = file.readlink()
            if target.is_absolute() or not inside(file.resolve(strict=True), prefix):
                raise SystemExit(f"Wine install contains an escaping symlink: {file} -> {target}")
        elif file.is_file() and is_macho(file):
            yield file


def sonames(config_text):
    names = {}
    for _, macro, _, value in SONAME_DEFINE.findall(config_text):
        match = re.fullmatch(r'"([^"\s]+)"[ \t]*', value)
        if not match or macro in names:
            raise SystemExit(f"invalid or repeated Wine library definition: {macro} {value}")
        names[macro] = match[1]
    missing = REQUIRED_SONAMES - names.keys()
    if missing:
        raise SystemExit(f"Wine did not configure: {', '.join(sorted(missing))}")
    return names


def library_name(value):
    name = value.removeprefix("@rpath/")
    if not re.fullmatch(r"[a-zA-Z0-9_.+-]+\.dylib", name):
        raise SystemExit(f"unsupported Wine dylib name: {value}")
    return name


def homebrew_library(brew, name):
    linked = brew / "lib" / name
    if linked.is_file() and inside(linked.resolve(), brew):
        return linked
    # Keg-only formulae may not expose their libraries at the prefix.
    matches = {file.resolve(): file for file in sorted((brew / "opt").glob(f"*/lib/{name}"))
               if file.is_file() and inside(file.resolve(), brew)}
    if len(matches) > 1:
        raise SystemExit(f"ambiguous Homebrew library {name}: {', '.join(map(str, matches))}")
    return next(iter(matches.values()), None)


def configure_sonames(config, brew, sdk):
    text = config.read_text()
    names = sonames(text)
    for macro, value in names.items():
        if system_path(value):
            continue
        # WINE_CHECK_SONAME strips the Darwin install name to a basename.
        # The Wine dlopen callers pass it directly to dyld. Give each bundled
        # library an explicit @rpath name and let dyld find Apple libraries
        # in the shared cache by their system paths.
        name = library_name(value)
        stub = (sdk / "usr/lib" / name).with_suffix(".tbd")
        if homebrew_library(brew, name):
            names[macro] = f"@rpath/{name}"
        elif stub.is_file():
            names[macro] = f"/usr/lib/{name}"
        else:
            raise SystemExit(f"{macro}: no Homebrew dylib or macOS SDK stub for {name}")

    patched = SONAME_DEFINE.sub(lambda match: f'{match[1]}{match[2]}{match[3]}"{names[match[2]]}"', text)
    if patched != text:
        fd, path = tempfile.mkstemp(prefix=f"{config.name}.next.", dir=config.parent)
        temporary = Path(path)
        try:
            with os.fdopen(fd, "w") as output:
                output.write(patched)
            temporary.replace(config)
        finally:
            temporary.unlink(missing_ok=True)


def verify_inventory(prefix):
    inventory = prefix / INVENTORY
    if inventory.is_symlink():
        raise SystemExit(f"{inventory}: expected a regular dependency inventory")
    if not inventory.exists():
        return
    for line in inventory.read_text().splitlines():
        _, name = line.split("\t", maxsplit=1)
        if system_path(name):
            continue
        path = prefix / name
        if not inside(path.resolve(), prefix) or not path.is_file() or not is_macho(path):
            raise SystemExit(f"missing bundled dependency: {name}")


def audit(prefix, arch="arm64"):
    verify_inventory(prefix)
    binaries = {file: load_commands(file, arch) for file in macho_files(prefix)}
    if not binaries:
        raise SystemExit(f"{prefix}: no Mach-O files")
    errors = []
    for binary, commands in binaries.items():
        executable_dir = prefix / "bin"
        if binary.parent == prefix / "libexec/gstreamer-1.0":
            executable_dir = binary.parent

        def local_paths(name):
            for token, base in (("@loader_path", binary.parent), ("@executable_path", executable_dir)):
                if name == token or name.startswith(token + "/"):
                    yield base / name[len(token):].lstrip("/")

        rpaths = [path for command, name in commands if command == "LC_RPATH"
                  for path in local_paths(name)]
        for command, name in commands:
            if system_path(name):
                continue
            paths = list(local_paths(name))
            if name.startswith("@rpath/"):
                rel = name[len("@rpath/"):]
                if command == "LC_ID_DYLIB":
                    paths = [binary.parent / rel]
                else:
                    paths = [root / rel for root in rpaths]
            if not paths and not name.startswith(("@rpath/", "@loader_path/", "@executable_path/")):
                errors.append(f"{binary}: unwanted final {command} {name}")
                continue
            if command == "LC_RPATH":
                resolved = any(path.is_dir() and inside(path.resolve(), prefix) for path in paths)
            else:
                resolved = any(path.resolve() in binaries for path in paths)
            if not resolved:
                errors.append(f"{binary}: {command} does not resolve within the bundle: {name}")
    if errors:
        raise SystemExit("\n".join(errors))
    for binary in binaries:
        run("codesign", "--verify", binary)
        print(f"Mach-O relocation and ad-hoc signature verified: {binary.relative_to(prefix)}")
    print(f"Verified Mach-O files: {len(binaries)}")


def bundle(prefix, brew, gst, config, arch="arm64"):
    lib = prefix / "lib"
    plugins_dir = lib / "gstreamer-1.0"
    scanner_dir = prefix / "libexec" / "gstreamer-1.0"
    bin_dir = prefix / "bin"
    plugins_dir.mkdir(parents=True, exist_ok=True)
    scanner_dir.mkdir(parents=True, exist_ok=True)
    bin_dir.mkdir(parents=True, exist_ok=True)
    plugins = """
    coreelements typefindfunctions playback app videoconvertscale
    audioconvert audioresample audiorate videorate videofilter deinterlace
    isomp4 matroska audioparsers wavparse id3demux autodetect videoparsersbad applemedia libav
    """.split()

    def expand(name, owner):
        if name == "@loader_path" or name.startswith("@loader_path/"):
            return owner.parent / name[len("@loader_path"):].lstrip("/")
        if name == "@executable_path" or name.startswith("@executable_path/"):
            # Inspect the originating executable first, then the Wine bin root
            # for libraries meant to be loaded by Wine.
            rel = name[len("@executable_path"):].lstrip("/")
            local = owner.parent / rel
            return local if local.exists() else prefix / "bin" / rel
        return Path(name)

    def resolve(name, owner, rpaths):
        if name.startswith("@rpath/"):
            rel = name[len("@rpath/"):]
            candidates = [expand(path, owner) / rel for path in rpaths]
            candidates += [owner.parent / rel, brew / "lib" / rel]
        elif name.startswith(("/", "@loader_path/", "@executable_path/")):
            candidates = [expand(name, owner)]
        else:
            candidates = [owner.parent / name, brew / "lib" / name]
        for path in candidates:
            path = Path(os.path.normpath(path))
            if system_path(str(path)):
                # Modern system libraries can exist in the dyld cache only.
                return path
            if (inside(path, brew) or inside(path, prefix)) and path.is_file():
                return path
        raise SystemExit(f"{owner}: unresolved install name {name}")

    # Map each original Mach-O to its staged path. Copying by original realpath
    # retains Homebrew's versioned filenames and resolves its opt symlinks.
    pending = deque()
    staged = {}
    aliases = set()

    def register(source, destination):
        real = source.resolve(strict=True)
        old = staged.get(real)
        if old is not None:
            if old != destination:
                raise SystemExit(f"{real}: requested at both {old} and {destination}")
            return
        arches = run("lipo", "-archs", real).split()
        if arch not in arches or (source == destination and len(arches) != 1):
            raise SystemExit(f"{real}: unexpected Mach-O architectures {arches}")
        if source != destination:
            if destination.exists() or destination.is_symlink():
                raise SystemExit(f"bundle filename collision: {destination} from {real}")
            if len(arches) > 1:
                run("lipo", real, "-thin", arch, "-output", destination)
                shutil.copymode(real, destination)
            else:
                shutil.copy2(real, destination)
        staged[real] = destination
        pending.append((real, destination))

    def dependency(source):
        real = source.resolve(strict=True)
        if real in staged:
            destination = staged[real]
        elif inside(real, brew):
            destination = lib / real.name
            register(real, destination)
        else:
            raise SystemExit(f"dependency must come from Wine or native Homebrew: {source} -> {real}")
        if source.name != destination.name and destination.parent == lib:
            alias = lib / source.name
            if not alias.is_symlink() or alias.readlink() != Path(destination.name):
                if alias.is_symlink() or alias.exists():
                    raise SystemExit(f"bundle alias collision: {alias} -> {destination}")
                alias.symlink_to(destination.name)
            aliases.add(alias)
            return alias
        return destination

    for file in macho_files(prefix):
        register(file, file)

    gst_plugins = gst / "lib" / "gstreamer-1.0"
    for plugin in plugins:
        file = gst_plugins / f"libgst{plugin}.dylib"
        register(file, plugins_dir / file.name)
    scanner = gst / "libexec" / "gstreamer-1.0" / "gst-plugin-scanner"
    register(scanner, scanner_dir / scanner.name)
    inspect = gst / "bin" / "gst-inspect-1.0"
    register(inspect, bin_dir / inspect.name)

    # These roots have no LC_LOAD_DYLIB edge from their dlopen callers.
    inventory = {}
    for macro, value in sonames(config.read_text()).items():
        if system_path(value):
            inventory[macro] = value
            continue
        if not value.startswith("@rpath/"):
            raise SystemExit(f"{macro}: expected a configured @rpath or system dylib: {value}")
        source = homebrew_library(brew, library_name(value))
        if source is None:
            raise SystemExit(f"{macro}: missing Homebrew dylib {value}")
        inventory[macro] = dependency(source).relative_to(prefix)

    # Homebrew's sdl2-compat calls dlopen("@loader_path/libSDL3.dylib") first.
    # https://github.com/libsdl-org/sdl2-compat/blob/release-2.32.76/src/sdl2_compat.c#L396-L446
    sdl3 = brew / "opt" / "sdl3" / "lib" / "libSDL3.dylib"
    if not sdl3.is_file():
        raise SystemExit(f"sdl2-compat requires libSDL3.dylib: missing {sdl3}")
    inventory["sdl2-compat"] = dependency(sdl3).relative_to(prefix)

    # First record the closure and edits. Wine files serve as both input and
    # output, so leave their original load commands intact throughout discovery.
    edits = {}
    while pending:
        source, destination = pending.popleft()
        commands = load_commands(source, arch)
        origin_rpaths = [name for command, name in commands if command == "LC_RPATH"]
        changes = []
        rewritten = set()
        for command, name in commands:
            if command == "LC_ID_DYLIB":
                new_id = f"@rpath/{destination.name}"
                if name != new_id:
                    changes += ["-id", new_id]
            elif command.endswith("_DYLIB") and name not in rewritten and not system_path(name):
                rewritten.add(name)
                original_dependency = resolve(name, source, origin_rpaths)
                if system_path(str(original_dependency)):
                    new_name = str(original_dependency)
                else:
                    relocated = dependency(original_dependency)
                    new_name = "@loader_path/" + os.path.relpath(relocated, destination.parent)
                if name != new_name:
                    changes += ["-change", name, new_name]

        # Wine's dlopen callers use this runpath. All linked edges already carry
        # their own loader-relative path, so no Homebrew search roots are needed.
        lib_rel = os.path.relpath(lib, destination.parent)
        local_rpath = "@loader_path" if lib_rel == "." else f"@loader_path/{lib_rel}"
        for name in dict.fromkeys(origin_rpaths):
            if name != local_rpath:
                changes += ["-delete_rpath", name]
        if local_rpath not in origin_rpaths:
            changes += ["-add_rpath", local_rpath]
        edits[destination] = changes

    for destination, changes in edits.items():
        if changes:
            destination.chmod(destination.stat().st_mode | 0o200)
            run("install_name_tool", *changes, destination)
        run("codesign", "--force", "--sign", "-", destination)

    cellar = (brew / "Cellar").resolve(strict=True)
    origins = {}
    for original, destination in staged.items():
        if original == destination:
            continue
        if not inside(original, cellar) or len(original.relative_to(cellar).parts) < 3:
            raise SystemExit(f"{original}: bundled Homebrew file has no Cellar owner")
        origins[destination] = original.relative_to(cellar)
    for alias in aliases:
        origins[alias] = origins[alias.resolve(strict=True)]

    provenance = ["path\tformula\tkeg_version\tkeg_path"]
    for destination, original in sorted(origins.items()):
        formula, version, *file = original.parts
        provenance.append(f"{destination.relative_to(prefix)}\t{formula}\t{version}\t{'/'.join(file)}")
    (prefix / HOMEBREW_INVENTORY).write_text("\n".join(provenance) + "\n")
    rows = [f"{name}\t{path}" for name, path in sorted(inventory.items())]
    rows += [f"Homebrew\t{file.relative_to(prefix)}" for file in sorted(origins)]
    (prefix / INVENTORY).write_text("\n".join(rows) + "\n")
    print("\n".join(rows))
    audit(prefix, arch)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "x86_64"), default="arm64")
    parser.add_argument("mode", choices=("audit", "configure", "bundle"))
    parser.add_argument("paths", nargs="+", type=Path)
    args = parser.parse_args()
    paths = [path.resolve(strict=True) for path in args.paths]
    if args.mode == "audit":
        audit(*paths, arch=args.arch)
    elif args.mode == "configure":
        configure_sonames(*paths)
    else:
        bundle(*paths, arch=args.arch)
