"""Functional tests for consumer sync as used by future upgrade operators."""
import json
import pathlib
import tempfile
import unittest
from unittest.mock import patch

import runtime_lock as rl


class SyncIntegration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.lock = json.loads((pathlib.Path(__file__).resolve().parents[2] / rl.LOCK).read_text())

    def test_sync_preview_is_read_only_and_write_changes_only_target(self):
        expected = self.lock['model']['sha256'].lower()
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            file = root / 'src/mac/installer/zenz_runtime/stage_model.zsh'
            file.parent.mkdir(parents=True)
            prior = ('MODEL_REVISION="unchanged"\n'
                     'MODEL_SHA256="' + '0' * 64 + '"\n')
            file.write_text(prior, encoding='utf-8')
            rule = next(x for x in rl.rules(self.lock) if x.label == 'MODEL_SHA256')
            with patch.object(rl, 'rules', return_value=[rule]):
                issues, changes = rl.validate_consumers(root, self.lock, write=False)
                self.assertEqual(len(issues), 1)
                self.assertEqual(changes, {})
                self.assertEqual(file.read_text(), prior)
                issues, changes = rl.validate_consumers(root, self.lock, write=True)
                self.assertEqual(issues, [])
                self.assertEqual(len(changes), 1)
                original, updated = changes[file]
                self.assertIn(expected.encode(), updated)
                self.assertIn(b'MODEL_REVISION="unchanged"', updated)
                self.assertEqual(file.read_bytes(), original)

    def test_unknown_consumer_layout_fails_without_changing_it(self):
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            file = root / 'src/mac/installer/zenz_runtime/stage_model.zsh'
            file.parent.mkdir(parents=True)
            file.write_bytes(b'# variable was renamed by upstream\n')
            rule = next(x for x in rl.rules(self.lock) if x.label == 'MODEL_SHA256')
            with patch.object(rl, 'rules', return_value=[rule]):
                issues, changes = rl.validate_consumers(root, self.lock, write=True)
                self.assertEqual(len(issues), 1)
                self.assertEqual(changes, {})
                self.assertEqual(file.read_bytes(), b'# variable was renamed by upstream\n')


if __name__ == '__main__':
    unittest.main()
