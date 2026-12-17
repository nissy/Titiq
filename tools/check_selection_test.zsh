#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
root=$(mktemp -d -t titiq_selection) || exit 1
readonly root
trap 'rm -rf -- "$root"' EXIT
export HOME=$root BAZEL=$root/bin/bazel BAZEL_STARTUP_ARGS=
cd "$root"
mkdir -p src/mac/swift_input/tests docs bin tools/{titiq_vm,titiq_verify}
cp $here/check.zsh tools/
touch tools/{check_input,check_input_test,check_selection_test}.zsh
touch tools/titiq_verify/{run_lock_test.zsh,verify_test.zsh,session_matrix_test.py}
for stub in bin/{swiftlint,buildifier} tools/titiq_vm/xctests_test.zsh; do
  print '#!/bin/sh\nexit 0' > $stub
  chmod +x $stub
done

# Use a tree as the comparison point without creating any commits.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
git init -q
touch docs/table.md src/mac/swift_input/BUILD.bazel
ln -s ../../../../docs/table.md src/mac/swift_input/tests/matrix.md
git add docs src
export TREE REAL_GIT=${commands[git]}
TREE=$(git write-tree)
cat > bin/git <<'SH'
#!/bin/sh
if [ "$3" = merge-base ]; then echo "$TREE"; else exec "$REAL_GIT" "$@"; fi
SH
cat > $BAZEL <<'SH'
#!/bin/zsh -f
case $1 in
  query)
    if [[ $3 == tests* ]]; then
      print -l //mac/swift_input:{generate_matrix_test,input_contract_test,other_test}
    fi ;;
  cquery)
    [[ -z $FAIL_QUERY ]] || exit 1
    cat <<'DOT'
digraph {
  "//mac/swift_input:generate_matrix_test (cfg)" -> "//mac/swift_input:tests/matrix.md (null)"
  "//mac/swift_input:input_contract_test (cfg)" -> "//mac/swift_input:matrix_data (cfg)"
  "//mac/swift_input:matrix_data (cfg)" -> "//mac/swift_input:tests/matrix.md (null)"
  "//mac/swift_input:other_test (cfg)" -> "//mac/swift_input:other.swift (null)"
}
DOT
    ;;
  test)
    if (( ${argv[(Ie)//mac/swift_input:input_contract_test]} )); then
      (( ${argv[(Ie)--features=swift.enable_testing]} )) || exit 1
    else
      (( ! ${argv[(Ie)--features=swift.enable_testing]} )) || exit 1
    fi
    print -l -- ${(M)@:#//*} >> ../selected ;;
  *) exit 1 ;;
esac
SH
chmod +x bin/git $BAZEL
export PATH=$root/bin:$PATH

check() {
  local name=$1 expected=$2 want_rc=$3 rc=0
  shift 3
  : > selected
  zsh -f tools/check.zsh --no-verify --no-vm "$@" >log 2>&1 || rc=$?
  local actual=$(sed 's@^//mac/swift_input:@@' selected | sort | paste -sd ' ' -)
  if [[ $rc != $want_rc || $actual != $expected ]]; then
    cat log >&2
    print -u2 -- "FAIL $name: exit $rc, selected '$actual', expected $want_rc '$expected'"
    exit 1
  fi
  print -- "PASS $name"
}

matrix='generate_matrix_test input_contract_test'
touch docs/other.md
check unrelated '' 0
rm docs/other.md
check all "$matrix other_test" 0 --all
print changed > docs/table.md
check linked "$matrix" 0
FAIL_QUERY=1 check query-failure '' 1
ln -s /usr/bin/false bin/readlink
check link-failure '' 1
rm bin/readlink
rm docs/table.md
check deleted "$matrix other_test" 0
git rm -q --cached docs/table.md
TREE=$(git write-tree)
touch docs/table.md
check untracked "$matrix" 0
git add docs/table.md
TREE=$(git write-tree)
touch src/mac/swift_input/other.swift
check source other_test 0
