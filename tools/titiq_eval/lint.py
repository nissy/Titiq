# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Pilot C++ checks for learning, ranking, correction and their Session harness."""
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / 'src'
TARGETS = ('session:session', 'session:session_handler_main', 'session:session_handler_tool',
           'converter:converter', 'engine:engine_converter', 'rewriter:user_segment_history_rewriter')
OPTIONS = ('-c', 'opt', '--config=oss_macos', '--define=TITIQ_VERIFY_INSTANCE=1')
CHECKS = 'bugprone-use-after-move,bugprone-infinite-loop,bugprone-branch-clone,readability-function-cognitive-complexity'


def output(*args):
  return subprocess.check_output(args, cwd=SRC, text=True).strip()


def main(base):
  for tool in ('clang-format', 'clang-tidy'):
    if 'version 22.1.8' not in output(tool, '--version'):
      sys.exit(f'expected {tool} 22.1.8')
  directories = sorted({f'src/{label.split(":")[0]}' for label in TARGETS})
  subprocess.run(['git-clang-format', '--diff', base, '--', *directories], cwd=ROOT, check=True)
  targets = ['//' + label for label in TARGETS]
  # clang-tidy runs outside Bazel and needs generated headers even on cache hits.
  subprocess.run(['bazelisk', 'build', *OPTIONS, '--remote_download_outputs=all', *targets], cwd=SRC, check=True)
  query = 'mnemonic("CppCompile", ' + ' + '.join(targets) + ')'
  actions = json.loads(output('bazelisk', 'aquery', query, *OPTIONS, '--output=jsonproto'))
  root = output('bazelisk', 'info', 'execution_root')
  sdk = output('xcrun', '--sdk', 'macosx', '--show-sdk-path')
  dev = output('xcode-select', '-p')
  checked = set()
  for action in actions['actions']:
    args = action['arguments']
    source = args[args.index('-c') + 1]
    # The Apple wrapper resolves these placeholders before invoking clang.
    # Drop only the wrapper, dependency file and source/object output options.
    flags = args[1:args.index('-MD')] + args[args.index('-MF') + 2:args.index('-c')]
    flags = [s.replace('__BAZEL_XCODE_SDKROOT__', sdk)
             .replace('__BAZEL_XCODE_DEVELOPER_DIR__', dev)
             .replace('__BAZEL_EXECUTION_ROOT__', root) for s in flags]
    settings = {'Checks': '-*,' + CHECKS,
                'WarningsAsErrors': 'bugprone-use-after-move,bugprone-infinite-loop',
                'CheckOptions': {'readability-function-cognitive-complexity.DescribeBasicIncrements': 'false'}}
    subprocess.run(['clang-tidy', '--quiet', '--config=' + json.dumps(settings),
                    '--line-filter=' + json.dumps([{'name': source}]), source, '--', *flags], cwd=root, check=True)
    checked.add(source)
  if not checked:
    sys.exit('no C++ compile actions')
  print(f'Checked {len(checked)} C++ files')


if __name__ == '__main__':
  main(sys.argv[1])
