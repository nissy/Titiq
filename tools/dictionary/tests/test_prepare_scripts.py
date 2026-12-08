#!/usr/bin/env python3
"""Offline tests of the dictionary preparation scripts: no downloads, and
nothing outside a temporary folder is written."""
from __future__ import annotations

import bz2
import hashlib
from pathlib import Path
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import dictionary_common as common  # noqa: E402
import import_merge_ut  # noqa: E402
import import_nico_pixiv  # noqa: E402
import import_personal_names  # noqa: E402
import use_merge_ut_profile  # noqa: E402

MAKE_SH = (
    "#!/bin/bash\n"
    "\n"
    + "".join(f'#{name}="true"\n' for name in import_merge_ut.MAKE_FLAGS)
    + "\n"
    "python merge_dictionaries.py mozcdic-ut.txt\n"
)


class TemporaryFolderTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def write(self, name: str, data: bytes) -> Path:
        path = self.folder / name
        path.write_bytes(data)
        return path


class CommonTests(TemporaryFolderTest):
    def test_count_lines_leaves_out_empty_lines(self):
        path = self.write("a.txt", "一\n\n二\r\n三".encode("utf-8"))
        self.assertEqual(common.count_lines(path), 3)

    def test_read_head_drops_line_ends_and_bom(self):
        path = self.write("a.txt", b"\xef\xbb\xbfa\r\nb\nc\n")
        self.assertEqual(common.read_head(path, 2), ["a", "b"])

    def test_sha256_is_lower_case_hex(self):
        path = self.write("a.bin", b"mozcot")
        self.assertEqual(
            common.sha256_of(path), hashlib.sha256(b"mozcot").hexdigest())

    def test_write_json_has_no_bom_and_ends_with_newline(self):
        path = self.folder / "m.json"
        common.write_json(path, {"b": 1, "a": "日本"})
        self.assertEqual(
            path.read_bytes(),
            '{\n  "b": 1,\n  "a": "日本"\n}\n'.encode("utf-8"))

    def test_utc_now_has_seven_fraction_digits(self):
        self.assertRegex(
            common.utc_now(), r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{7}Z$")

    def test_temporary_sibling_is_next_to_the_target(self):
        temporary = common.temporary_sibling(self.folder / "sub" / "out.txt")
        self.assertEqual(temporary.parent, self.folder / "sub")
        self.assertTrue(temporary.name.startswith("out.txt."))


class MakeShTests(unittest.TestCase):
    def test_profile_switches_on_only_its_dictionaries(self):
        patched = import_merge_ut.patch_make(MAKE_SH, "daily")
        enabled = set(re.findall(r'(?m)^(\w+)="true"$', patched))
        self.assertEqual(enabled, {"place_names", "sudachidict"})
        self.assertIn('#generate_latest="true"\n', patched)

    def test_every_profile_patches(self):
        for profile, dictionaries in (
                import_merge_ut.PROFILE_DICTIONARIES.items()):
            patched = import_merge_ut.patch_make(MAKE_SH, profile)
            enabled = set(re.findall(r'(?m)^(\w+)="true"$', patched))
            self.assertEqual(enabled, dictionaries, profile)

    def test_fails_fast_and_runs_the_chosen_python(self):
        patched = import_merge_ut.patch_make(MAKE_SH, "sample")
        self.assertTrue(patched.startswith("#!/bin/bash\nset -eo pipefail\n"))
        self.assertIn(
            '\n"$MOZCOT_PYTHON" merge_dictionaries.py mozcdic-ut.txt\n',
            patched)
        self.assertNotIn("\npython ", patched)

    def test_flag_that_was_on_is_switched_off(self):
        content = MAKE_SH.replace('#jawiki="true"', 'jawiki="true"')
        patched = import_merge_ut.patch_make(content, "sample")
        self.assertIn('\n#jawiki="true"\n', patched)

    def test_crlf_line_ends_stay(self):
        patched = import_merge_ut.patch_make(
            MAKE_SH.replace("\n", "\r\n"), "sample")
        self.assertIn('\r\nplace_names="true"\r\n', patched)

    def test_missing_or_repeated_flag_stops(self):
        for content in (MAKE_SH.replace('#edict2="true"\n', ""),
                        MAKE_SH + '#edict2="true"\n'):
            with self.assertRaisesRegex(common.DictionaryError, "edict2"):
                import_merge_ut.patch_make(content, "sample")

    def test_unexpected_header_or_python_line_stops(self):
        with self.assertRaisesRegex(common.DictionaryError, "header"):
            import_merge_ut.patch_make(MAKE_SH[2:], "sample")
        with self.assertRaisesRegex(common.DictionaryError, "python command"):
            import_merge_ut.patch_make(
                MAKE_SH.replace("python merge", "python3 merge"), "sample")


class GeneratedDictionaryTests(TemporaryFolderTest):
    ENTRY = "よみ\t1\t2\t3\t表記\n"

    def test_output_names(self):
        full, sample = import_merge_ut.output_files("sample")
        self.assertEqual(
            (full.name, sample.name),
            ("mozcdic-ut-safe.txt", "mozcdic-ut-sample.txt"))
        full, sample = import_merge_ut.output_files("rich")
        self.assertEqual(
            (full.name, sample.name),
            ("mozcdic-ut-rich.txt", "mozcdic-ut-rich-sample.txt"))

    def test_check_returns_size_and_lines(self):
        data = (self.ENTRY * 3).encode("utf-8")
        generated = self.write("mozcdic-ut.txt", data)
        self.assertEqual(
            import_merge_ut.check_generated(generated), (len(data), 3))

    def test_check_refuses_missing_empty_and_malformed(self):
        with self.assertRaisesRegex(common.DictionaryError, "not generated"):
            import_merge_ut.check_generated(self.folder / "none.txt")
        with self.assertRaisesRegex(common.DictionaryError, "is empty"):
            import_merge_ut.check_generated(self.write("e.txt", b""))
        with self.assertRaisesRegex(common.DictionaryError, "no entries"):
            import_merge_ut.check_generated(self.write("n.txt", b"\n\n"))
        with self.assertRaisesRegex(common.DictionaryError, "first entry"):
            import_merge_ut.check_generated(
                self.write("m.txt", "よみ\t表記\n".encode("utf-8")))

    def test_install_writes_the_dictionary_and_its_first_lines(self):
        data = "".join(
            f"よみ{i}\t1\t2\t3\t表記\n" for i in range(5)).encode("utf-8")
        generated = self.write("mozcdic-ut.txt", data)
        out_file = self.folder / "out" / "full.txt"
        sample_file = self.folder / "out" / "sample.txt"
        import_merge_ut.install_generated(
            generated, len(data), out_file, sample_file, 2)
        self.assertEqual(out_file.read_bytes(), data)
        self.assertEqual(
            sample_file.read_bytes(), b"".join(data.splitlines(True)[:2]))
        self.assertEqual(
            sorted(p.name for p in out_file.parent.iterdir()),
            ["full.txt", "sample.txt"])

    def test_install_without_sample(self):
        data = self.ENTRY.encode("utf-8")
        generated = self.write("mozcdic-ut.txt", data)
        out_file = self.folder / "full.txt"
        sample_file = self.folder / "sample.txt"
        import_merge_ut.install_generated(
            generated, len(data), out_file, sample_file, 0)
        self.assertTrue(out_file.is_file())
        self.assertFalse(sample_file.exists())

    def test_failed_install_keeps_the_earlier_dictionary(self):
        data = self.ENTRY.encode("utf-8")
        generated = self.write("mozcdic-ut.txt", data)
        out_file = self.write("full.txt", b"earlier")
        with self.assertRaisesRegex(common.DictionaryError, "size mismatch"):
            import_merge_ut.install_generated(
                generated, len(data) + 1, out_file,
                self.folder / "sample.txt", 2)
        self.assertEqual(out_file.read_bytes(), b"earlier")
        self.assertEqual(
            sorted(p.name for p in self.folder.iterdir()),
            ["full.txt", "mozcdic-ut.txt"])


class NicoPixivTests(TemporaryFolderTest):
    def make(self, lines: int = 90000, header: str = "") -> tuple[Path, dict]:
        header = header or import_nico_pixiv.HEADER_LINE
        text = header + "\n" + "".join(
            f"よみがなよみがなよみがな{i}\t表記表記表記表記{i}\t名詞\n"
            for i in range(lines))
        data = text.encode("utf-8")
        spec = {"bytes": len(data),
                "sha256": hashlib.sha256(data).hexdigest().upper()}
        return self.write("nico.txt", data), spec

    def test_good_download_passes(self):
        path, spec = self.make()
        size, sha256, lines = import_nico_pixiv.check_download(path, spec)
        self.assertEqual((size, sha256, lines),
                         (spec["bytes"], spec["sha256"], 90001))

    def test_wrong_size_hash_header_or_line_count_stops(self):
        path, spec = self.make()
        with self.assertRaisesRegex(common.DictionaryError, "byte count"):
            import_nico_pixiv.check_download(
                path, dict(spec, bytes=spec["bytes"] + 1))
        with self.assertRaisesRegex(common.DictionaryError, "SHA256"):
            import_nico_pixiv.check_download(
                path, dict(spec, sha256="0" * 64))
        with self.assertRaisesRegex(common.DictionaryError, "small"):
            import_nico_pixiv.check_download(self.write("s.txt", b"x"), spec)
        path, spec = self.make(header="# name: something else")
        with self.assertRaisesRegex(common.DictionaryError, "look like"):
            import_nico_pixiv.check_download(path, spec)
        path, spec = self.make(lines=260000)
        with self.assertRaisesRegex(common.DictionaryError, "line count"):
            import_nico_pixiv.check_download(path, spec)


class PersonalNamesTests(TemporaryFolderTest):
    def test_unpack(self):
        data = "やまだ\t1\t2\t3\t山田\n".encode("utf-8")
        archive = self.write("names.txt.bz2", bz2.compress(data))
        text = self.folder / "names.txt"
        self.assertEqual(
            import_personal_names.unpack(archive, text), len(data))
        self.assertEqual(text.read_bytes(), data)


class ProfileSwitchTests(unittest.TestCase):
    BUILD = ('    srcs = [\n'
             '        "//data/dictionary_koyasi:mozcdic_ut_sample",\n'
             '    ],\n')

    def test_switches_to_every_profile_and_back(self):
        content = self.BUILD
        for profile in ("daily", "rich", "max", "sample"):
            target = use_merge_ut_profile.PROFILE_TARGETS[profile]
            content = use_merge_ut_profile.switch_target(content, target)
            self.assertIn(f'"{target}"', content)
        self.assertEqual(content, self.BUILD)

    def test_unknown_target_stops(self):
        with self.assertRaisesRegex(common.DictionaryError, "No known"):
            use_merge_ut_profile.switch_target('srcs = ["//x:y"]\n', "//a:b")


if __name__ == "__main__":
    unittest.main()
