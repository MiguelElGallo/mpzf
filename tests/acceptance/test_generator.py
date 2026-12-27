"""Exercise the bundle writer in disposable projects without invoking dbt."""

import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from scripts import generate_adso as generator

NAME = "orders"
MODEL = "orders__change_log_view.sql"
FILES = {
    "_adso.yml": "version: 2\n",
    "orders__inbound_view.sql": "select 1\n",
    "orders__active_view.sql": "select 2\n",
    MODEL: "select 3\n",
}


def bundle(files):
    return generator.MARKER + json.dumps({"version": 1, "name": NAME, "files": files})


class BundleTests(unittest.TestCase):
    def test_duplicate_fields_and_filenames_are_ambiguous(self):
        output = bundle(FILES)
        for key in ('"version"', '"_adso.yml"'):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "duplicate"):
                generator.read_bundle(output.replace(key, f"{key}: null, {key}"), NAME)

    def test_blank_or_missing_model_and_extra_paths_are_rejected(self):
        for files in (
            {**FILES, MODEL: " \t\n"},
            {key: value for key, value in FILES.items() if key != MODEL},
            {**FILES, "../other.sql": "select 4"},
        ):
            with self.subTest(files=files), self.assertRaises(ValueError):
                generator.read_bundle(bundle(files), NAME)


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.project = Path(temporary.name)
        generator.install(
            self.project, NAME, generator.read_bundle(bundle(FILES), NAME)
        )
        self.folder = self.project / "models" / "adsos" / NAME
        self.model = self.folder / MODEL
        self.backup = self.folder / generator.CHANGE_LOG_BACKUP

    def test_symlink_backup_never_becomes_a_model(self):
        self.model.unlink()
        other = self.project / "unrelated.sql"
        other.write_text("select 4", encoding="utf-8")
        self.backup.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "regular file"):
            generator.restore_change_log_before_parse(self.project, NAME)
        with self.assertRaisesRegex(ValueError, "regular file"):
            generator.install(self.project, NAME, FILES)
        self.assertEqual(self.backup.readlink(), other)
        self.assertFalse(self.model.is_symlink())
        self.assertFalse(self.model.exists())

    def test_interruption_after_link_keeps_the_restored_model(self):
        self.backup.hardlink_to(self.model)
        original = self.model.stat()
        generator.restore_change_log_before_parse(self.project, NAME)
        self.assertFalse(self.backup.exists())
        self.assertEqual(original.st_ino, self.model.stat().st_ino)
        self.assertFalse(generator.install(self.project, NAME, FILES))

    def test_editor_save_during_recovery_preserves_both_files(self):
        self.model.rename(self.backup)
        self.model.write_text("select 4", encoding="utf-8")
        generator.restore_change_log_before_parse(self.project, NAME)
        with self.assertRaisesRegex(ValueError, "prior model is preserved"):
            generator.install(self.project, NAME, FILES)
        self.assertEqual(self.model.read_text(encoding="utf-8"), "select 4")
        self.assertEqual(self.backup.read_text(encoding="utf-8"), FILES[MODEL])


if __name__ == "__main__":
    unittest.main()
