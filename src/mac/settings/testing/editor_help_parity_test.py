# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause

"""Compare the external dictionary help and the copyable English prompt to Qt."""

import json
import os
from pathlib import Path
import plistlib
import re
import unittest


# Under Bazel all three inputs must come from this test's declared runfiles.
RUNFILES = os.environ.get('TEST_SRCDIR') or os.environ.get('RUNFILES_DIR')
if RUNFILES:
    SRC = Path(RUNFILES) / os.environ.get('TEST_WORKSPACE', '_main')
else:
    SRC = Path(__file__).absolute().parents[3]
CPP_STRING = r'"(?:[^"\\]|\\.)*"'
QT_LITERAL = re.compile(r'QStringLiteral\(\s*((?:' + CPP_STRING + r'\s*)+)\)')


def qt_literals(source):
    return [
        ''.join(json.loads(token) for token in re.findall(CPP_STRING, group))
        for group in QT_LITERAL.findall(source)
    ]


class EditorHelpParityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with (SRC / 'mac/settings/EditorHelp.plist').open('rb') as resource:
            cls.topics = plistlib.load(resource)

    def test_external_topics_and_examples(self):
        source = (SRC / 'gui/base/external_dictionary_settings_dialog.cc').read_text(encoding='utf-8')
        help_body = source.split('void ShowHelp(QWidget* parent)', 1)[1]
        intro_block = help_body.split('auto* intro = new QLabel(', 1)[1]
        intro, = qt_literals(intro_block.split('intro->setWordWrap', 1)[0])
        page_block = help_body.split('root->addWidget(tabs', 1)[0]
        pages = re.split(r'\badd_page\s*\(', page_block)[1:]
        expected = []
        for index, page in enumerate(pages):
            title, text, *example = qt_literals(page)
            entry = {'title': title, 'text': intro + '\n\n' + text if index == 0 else text}
            if example:
                self.assertEqual(len(example), 1, title)
                entry['example'] = example[0]
            expected.append(entry)
        self.assertGreater(len(expected), 0)
        self.assertEqual(self.topics['external'], expected)

    def test_copyable_english_prompt(self):
        source = (SRC / 'gui/config_dialog/config_dialog.cc').read_text(encoding='utf-8')
        prompt = source.split('R"MOZCOTAI(', 1)[1].split(')MOZCOTAI"', 1)[0]
        examples = [page['example'] for page in self.topics['english'] if 'example' in page]
        self.assertEqual(examples, [prompt.replace(r'\t', '\t')])


if __name__ == '__main__':
    unittest.main()
