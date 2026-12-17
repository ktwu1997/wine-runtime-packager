#!/usr/bin/env python3
"""Exercise the source packager with fixture kegs and an offline Homebrew stub."""
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LICENSE = (ROOT / "LICENSE").read_bytes()
OPEN_GROUP_MIT = b'Copyright 1988, 1993, 1994, 1998  The Open Group\n\nPermission to use, copy, modify, distribute, and sell this software and its\ndocumentation for any purpose is hereby granted without fee, provided that\nthe above copyright notice appear in all copies and that both that\ncopyright notice and this permission notice appear in supporting\ndocumentation.\n\nThe above copyright notice and this permission notice shall be included in\nall copies or substantial portions of the Software.\n\nTHE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\nIMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,\nFITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE\nOPEN GROUP BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN\nAN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN\nCONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.\n\nExcept as contained in this notice, the name of The Open Group shall not be\nused in advertising or otherwise to promote the sale, use or other dealings\nin this Software without prior written authorization from The Open Group.\n'
BREW = """#!/usr/bin/env python3
import os, shutil, sys
from pathlib import Path

root = Path(__file__).parent
archive = root / "upstream.tar.gz"
cached = Path(os.environ["HOMEBREW_CACHE"]) / archive.name
if sys.argv[1] == "info":
    print((root / "metadata.json").read_text())
elif sys.argv[1] == "--cache":
    print(cached)
elif sys.argv[1] == "fetch":
    shutil.copyfile(archive, cached)
else:
    sys.exit("unexpected Homebrew command")
"""


class LicensePackagingTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        brew = self.root / "brew"
        brew.write_text(BREW)
        brew.chmod(0o700)

        self.cellar = self.root / "cellar"
        self.keg = self.cellar / "example" / "1"
        (self.keg / ".brew").mkdir(parents=True)
        (self.keg / ".brew/example.rb").touch()
        (self.keg / "INSTALL_RECEIPT.json").write_text(
            '{"source": {"tap": "homebrew/core", "spec": "stable"}}'
        )
        (self.keg / "libexample.dylib").touch()
        (self.keg / "AUTHORS").write_text("Example contributors\n")
        self.prefix = self.root / "wine-cx"
        self.prefix.mkdir()
        (self.prefix / "libexample.dylib").touch()
        (self.prefix / "BUNDLED-DEPENDENCIES.tsv").write_text("Homebrew\tlibexample.dylib\n")
        (self.prefix / "BUNDLED-HOMEBREW.tsv").write_text(
            "path\tformula\tkeg_version\tkeg_path\nlibexample.dylib\texample\t1\tlibexample.dylib\n"
        )
        self.sources = self.root / "corresponding-source"
        (self.sources / "toolchain").mkdir(parents=True)
        self.notices = self.prefix / "LICENSES/Homebrew/example/1"

    def add_toolchain(self, *, omit=None):
        inputs = {
            "llvm-mingw-test": ("LICENSE.txt",),
            "llvm-project-test": (
                "LICENSE.TXT", "llvm/LICENSE.TXT", "compiler-rt/LICENSE.TXT",
                "libcxx/LICENSE.TXT", "libcxxabi/LICENSE.TXT", "libunwind/LICENSE.TXT",
            ),
            "mingw-w64-test": (
                "COPYING", "COPYING.MinGW-w64/COPYING.MinGW-w64.txt",
                "COPYING.MinGW-w64-runtime/COPYING.MinGW-w64-runtime.txt",
                "DISCLAIMER", "DISCLAIMER.PD", "mingw-w64-libraries/winpthreads/COPYING",
            ),
        }
        for name, files in inputs.items():
            with tarfile.open(self.sources / "toolchain" / f"{name}.tar.gz", "w:gz") as output:
                for path in files:
                    if path != omit:
                        member = tarfile.TarInfo(f"{name}/{path}")
                        member.size = len(LICENSE)
                        output.addfile(member, io.BytesIO(LICENSE))

    def package(self, members, *, expression="LGPL-2.1-or-later"):
        archive = self.root / "upstream.tar.gz"
        with tarfile.open(archive, "w:gz") as output:
            for name, content in members.items():
                member = tarfile.TarInfo(f"example-1/{name}")
                member.size = len(content)
                output.addfile(member, io.BytesIO(content))
        (self.root / "metadata.json").write_text(json.dumps({"formulae": [{
            "name": "example", "versions": {"stable": "1"}, "license": expression,
            "urls": {"stable": {"url": "https://example.com/upstream.tar.gz",
                                "checksum": hashlib.sha256(archive.read_bytes()).hexdigest()}},
        }]}))
        return subprocess.run(
            [sys.executable, ROOT / "scripts/package-source.py", self.prefix, self.cellar, self.sources],
            env=dict(os.environ, PATH=f"{self.root}{os.pathsep}{os.environ['PATH']}"),
            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )

    def test_metadata_without_full_text_fails(self):
        run = self.package({"NOTICE": b"See the upstream project for license terms.\n"})
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("example: missing full license text", run.stdout)

    def test_truncated_copying_fails(self):
        run = self.package({"COPYING": LICENSE[:1000]})
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("example: missing full license text", run.stdout)

    def test_unrelated_nested_license_fails(self):
        run = self.package({"vendor/dependency/COPYING": LICENSE})
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("example: missing full license text", run.stdout)

    def test_missing_license_in_conjunction_fails(self):
        run = self.package({"COPYING": LICENSE}, expression="LGPL-2.1-or-later AND GPL-3.0-only")
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("example: missing full license text", run.stdout)

    def test_missing_compiler_runtime_license_fails(self):
        self.add_toolchain(omit="compiler-rt/LICENSE.TXT")
        run = self.package({"COPYING": LICENSE})
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("missing full license text compiler-rt/LICENSE.TXT", run.stdout)

    def test_spdx_named_license_file_is_accepted(self):
        self.add_toolchain()
        # GLib's REUSE text omits the repeated title before the terms.
        reuse_text = re.sub(
            rb"(?m)^ +GNU LESSER GENERAL PUBLIC LICENSE\n(?= +TERMS AND CONDITIONS)",
            b"", LICENSE,
        )
        path = "LICENSES/LGPL-2.1-or-later.txt"
        run = self.package({path: reuse_text})
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertEqual((self.notices / "upstream/example-1" / path).read_bytes(), reuse_text)

    def test_open_group_mit_variant_is_accepted(self):
        self.add_toolchain()
        # libXau ships the X11 form of MIT, which Homebrew declares as MIT.
        run = self.package({"COPYING": OPEN_GROUP_MIT}, expression="MIT")
        self.assertEqual(run.returncode, 0, run.stdout)

    def test_open_group_notice_without_warranty_text_fails(self):
        notice = OPEN_GROUP_MIT.split(b'THE SOFTWARE IS PROVIDED')[0]
        run = self.package({"COPYING": notice}, expression="MIT")
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("example: missing full license text", run.stdout)

    def test_upstream_full_text_is_copied_even_with_cellar_metadata(self):
        self.add_toolchain()
        run = self.package({"COPYING": LICENSE})
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertEqual((self.notices / "upstream/example-1/COPYING").read_bytes(), LICENSE)
        self.assertEqual((self.notices / "cellar/AUTHORS").read_text(), "Example contributors\n")


if __name__ == "__main__":
    unittest.main()
