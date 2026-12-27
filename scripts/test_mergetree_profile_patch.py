"""Check source selection and fail-closed behavior of the diagnostic patch helper."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from compact_nested_read_rows import SOURCE_REVISIONS

HELPER = Path(__file__).resolve().parents[1] / "benchmarks/clickhouse_read_rows/apply_profile_patch.py"
SPEC = importlib.util.spec_from_file_location("apply_profile_patch", HELPER)
profile = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(profile)


class NestedProfilePatchTests(unittest.TestCase):
    def test_profile_and_timing_pins_agree(self):
        self.assertEqual({key: pair[0] for key, pair in profile.NESTED_PROFILES.items()}, SOURCE_REVISIONS)

    def test_selects_only_the_pinned_patch(self):
        with tempfile.TemporaryDirectory() as temp:
            for flags, revision, patch_path in (
                (["--nested"], profile.NESTED_REVISION, profile.NESTED_PATCH_PATH),
                (["--nested", "--clickhouse-source", "27.1"], profile.NESTED_REVISION_27_1, profile.NESTED_PATCH_27_1),
                ([], profile.PINNED_REVISION, profile.PATCH_PATH),
            ):
                with patch("builtins.print"), patch.object(sys, "argv", [str(HELPER), temp, "--check-only", *flags]), \
                        patch.object(profile, "git", return_value=revision), patch.object(profile.subprocess, "run") as run:
                    self.assertEqual(profile.main(), 0)
                commands = [call.args[0] for call in run.call_args_list]
                self.assertEqual(commands[-1], ["git", "-C", str(Path(temp).resolve()), "apply", "--check", str(patch_path)])
                self.assertEqual(len(commands), 3)
                self.assertTrue(patch_path.is_file())

    def test_wrong_revision_never_checks_or_applies_patch(self):
        with patch.object(sys, "argv", [str(HELPER), ".", "--nested", "--clickhouse-source", "27.1"]), \
                patch.object(profile, "git", return_value=profile.NESTED_REVISION), \
                patch.object(profile.subprocess, "run") as run, self.assertRaisesRegex(SystemExit, "expected ClickHouse"):
            profile.main()
        run.assert_not_called()

    def test_modified_source_never_applies_patch(self):
        with patch.object(sys, "argv", [str(HELPER), ".", "--nested", "--clickhouse-source", "27.1"]), \
                patch.object(profile, "git", return_value=profile.NESTED_REVISION_27_1), \
                patch.object(profile.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "git")) as run, \
                self.assertRaises(subprocess.CalledProcessError):
            profile.main()
        self.assertEqual(run.call_count, 1)
        self.assertIn("diff", run.call_args.args[0])

    def test_source_choice_requires_nested_mode(self):
        with patch.object(sys, "argv", [str(HELPER), ".", "--clickhouse-source", "27.1"]), \
                patch.object(profile, "git") as git, patch("sys.stderr"), self.assertRaises(SystemExit):
            profile.main()
        git.assert_not_called()


if __name__ == "__main__":
    unittest.main()
