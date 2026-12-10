import copy
import json
import pathlib
import tempfile
import unittest
from unittest.mock import patch

import runtime_lock as rl


class RuntimeLockTests(unittest.TestCase):
    def setUp(self):
        self.data = json.loads((rl.ROOT / rl.LOCK).read_text(encoding="utf-8")) if (rl.ROOT / rl.LOCK).exists() else None
        # In a ZIP installed at repository root, ROOT points to actual checkout.
        # When running directly in the staging tree, that also works.
        if self.data is None:
            self.data = json.loads((pathlib.Path(__file__).resolve().parents[2] / rl.LOCK).read_text())

    def test_lock_schema(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            path = root / rl.LOCK
            path.parent.mkdir(parents=True)
            path.write_text(json.dumps(self.data), encoding="utf-8")
            loaded = rl.read_lock(root)
            self.assertEqual(loaded["macos"]["upstream"], self.data["macos"]["upstream"])

    def test_reject_moving_revision_and_untracked_patch(self):
        changed = copy.deepcopy(self.data)
        changed["macos"]["upstream"]["commit"] = "main"
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            path = root / rl.LOCK
            path.parent.mkdir(parents=True)
            path.write_text(json.dumps(changed), encoding="utf-8")
            with self.assertRaises(rl.LockError):
                rl.read_lock(root)
        changed = copy.deepcopy(self.data)
        changed["patches"]["tokenizer"]["file"] = "src/untracked/tokenizer.patch"
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            path = root / rl.LOCK
            path.parent.mkdir(parents=True)
            path.write_text(json.dumps(changed), encoding="utf-8")
            with self.assertRaises(rl.LockError):
                rl.read_lock(root)

    def test_mac_bazel_llama_cpp_pin(self):
        rules = [r for r in rl.rules(self.data) if r.path == "src/MODULE.bazel"]
        self.assertEqual(len(rules), 2)
        commit = self.data["macos"]["upstream"]["commit"]
        archive = self.data["macos"]["source_archive_sha256"]
        text = (f'LLAMA_CPP_COMMIT = "{commit}"\n\n'
                'http_archive(\n    name = "other",\n    sha256 = "' + "1" * 64 + '",\n)\n\n'
                'http_archive(\n    name = "llama_cpp",\n    build_file = "x",\n'
                f'    sha256 = "{archive}",\n)\n')
        _, issues = rl.apply_rules(text, rules, write=False)
        self.assertEqual(issues, [])
        stale = text.replace(archive, "0" * 64)
        _, issues = rl.apply_rules(stale, rules, write=False)
        self.assertEqual(len(issues), 1)
        self.assertIn("stale", issues[0])
        self.assertIn("1" * 64, rl.apply_rules(stale, rules, write=True)[0])

    def test_mac_hash_consumer_case_matches_existing_shasum_convention(self):
        """macOS shasum outputs lowercase: uppercase would break strict shell compares."""
        for label in ("MODEL_SHA256", "EXPECTED_MODEL_SHA"):
            rule = next(r for r in rl.rules(self.data) if r.label == label)
            self.assertEqual(rule.value, rule.value.lower())
            sample = f'{label}="{rule.value}"\n'
            output, errors = rl.apply_rules(sample, [rule], write=False)
            self.assertEqual(errors, [], label)
            self.assertEqual(output, sample)
            uppercase = sample.replace(rule.value, rule.value.upper())
            _, errors = rl.apply_rules(uppercase, [rule], write=False)
            self.assertEqual(len(errors), 1, label)

    def test_mac_readme_two_sha256_sections_are_not_ambiguous(self):
        """The tokenizer SHA and model SHA share the same heading in README."""
        rule = next(r for r in rl.rules(self.data) if r.label == "macOS README tokenizer SHA")
        tokenizer = self.data['patches']['tokenizer']['sha256'].lower()
        model = self.data['model']['sha256'].lower()
        content = ("```text\npatches/llama-vocab-gpt2-small-japanese-char.patch\n"
                   f"SHA-256:\n{tokenizer}\n```\n"
                   f"```text\nmodel-file.gguf\nSHA-256:\n{model}\n```\n")
        output, errors = rl.apply_rules(content, [rule], write=False)
        self.assertEqual(errors, [])
        self.assertEqual(output, content)
        # Update only tokenizer while model hash remains untouched.
        stale = content.replace(tokenizer, '0' * 64, 1)
        output, errors = rl.apply_rules(stale, [rule], write=True)
        self.assertEqual(len(errors), 1)
        self.assertEqual(output, content)
        self.assertIn(model, output)
        # Absence of the named tokenizer path is structural drift, not a match
        # against the unrelated model SHA-256 section.
        wrong = content.replace('patches/llama-vocab-gpt2-small-japanese-char.patch', 'patches/other.patch')
        _, errors = rl.apply_rules(wrong, [rule], write=False)
        self.assertEqual(len(errors), 1)
        self.assertIn('expected 1 matches', errors[0])

    def test_patch_sha_check_refuses_incorrect_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            data = copy.deepcopy(self.data)
            for field in data["patches"].values():
                path = root / field["file"]
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"test fixture")
                field["sha256"] = rl.sha256_file(path)
            self.assertEqual(len(rl.validate_assets(root, data)), len(data["patches"]))
            (root / data["patches"]["tokenizer"]["file"]).write_bytes(b"altered")
            with self.assertRaisesRegex(rl.LockError, 'tokenizer SHA256 mismatch'):
                rl.validate_assets(root, data)


if __name__ == '__main__':
    unittest.main()
