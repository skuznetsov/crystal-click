"""Exercise the installed shard outside the repository with no global source path."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class RequireLayoutTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name)
        self.env = os.environ.copy()
        self.env.pop("CRYSTAL_PATH", None)

    def run_command(self, *command):
        result = subprocess.run(command, cwd=self.app, env=self.env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode, 0, result.stdout)

    def install(self, with_db=False):
        manifest = (
            "name: import_probe\nversion: 0.1.0\ndependencies:\n"
            f"  crystal-click:\n    path: {ROOT}\n"
        )
        if with_db:
            db = ROOT / "lib/db"
            if not (db / "shard.yml").is_file():
                self.skipTest("install development dependencies with shards install")
            manifest += f"  db:\n    path: {db}\n"
        (self.app / "shard.yml").write_text(manifest)
        self.run_command("shards", "install", "--local", "--without-development",
                         "--skip-postinstall", "--skip-executables")

    def check(self, imports, types):
        source = "".join(f'require "{name}"\n' for name in imports)
        source += "".join(f"puts CrystalClick::{name}.name\n" for name in types)
        (self.app / "probe.cr").write_text(source)
        self.run_command("crystal", "build", "--no-codegen", "probe.cr")

    def test_public_imports_are_self_contained(self):
        self.install()
        self.assertFalse((self.app / "lib/db").exists())
        for name, exposed in (
            ("crystal-click", "OfflineCatalog"),
            ("crystal-click/core", "Batch"),
            ("crystal-click/formats", "Native::Reader"),
            ("crystal-click/client", "Client"),
            ("crystal-click/storage", "PartSource"),
        ):
            with self.subTest(entry=name):
                self.check([name], [exposed])

    def test_checkout_forwarder_and_public_imports_share_definitions(self):
        self.install()
        legacy = "./lib/crystal-click/src/crystal_click"
        self.check([legacy], ["OfflineCatalog"])
        imports = [legacy, "crystal-click", "crystal-click/client", "crystal-click/storage"]
        for order in (imports, list(reversed(imports))):
            with self.subTest(first=order[0]):
                self.check(order, ["OfflineCatalog", "Client", "PartSource"])

    def test_legacy_name_on_an_explicit_source_path(self):
        paths = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"],
                                        env=self.env, text=True).strip()
        self.env["CRYSTAL_PATH"] = os.pathsep.join((str(ROOT / "src"), paths))
        self.check(["crystal_click", "crystal-click", "crystal-click/client"],
                   ["OfflineCatalog", "Client"])

    def test_optional_adapter(self):
        self.install(with_db=True)
        self.check(["crystal-click/db"], ["DBConnection", "Client"])


if __name__ == "__main__":
    unittest.main()
