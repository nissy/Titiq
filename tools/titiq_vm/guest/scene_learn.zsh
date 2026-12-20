# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #331: what is learned after a commit and then Delete. For each reading, in
# documents of its own: the first candidate, another one committed, the
# step, then the first candidate again. learned = the committed one came
# first, forgotten = the first one again.
print -rn -- 貼 | LC_ALL=en_US.UTF-8 /usr/bin/pbcopy
learn() {
  local reading=$1 how=$2 base picked again
  open_doc "QALearn-$how"; trace_mark "QALearn-$how"
  press $reading; press space; look base; base=$observed
  press space; press space; look picked; picked=$observed
  press return; look committed; note "$how committed=$observed base=$base picked=$picked"
  case $how in
    keep) ;;
    delete) press delete ;;
    ctrlDelete) press ctrlDelete ;;
    paste) press paste; look pasted; press delete ;;
    click) phase=learn-click; /usr/bin/open -a Finder; editor finder; sleep 1
           /usr/bin/open -a TextEdit; editor ready; editor clickEnd; press delete ;;
  esac
  look after; note "$how after=$observed"
  open_doc "QALearn-$how-2"; trace_mark "QALearn-$how-2"
  press $reading; press space; look again; again=$observed
  if [[ $base == $picked ]]; then again=unusable
  elif [[ $again == $picked ]]; then again=learned
  elif [[ $again == $base ]]; then again=forgotten; fi
  note "$how result=$again"
  press return
}
# 効果 and the like: the pick is another kanji in each, so the steps compare.
learn kouka paste
learn kikan keep
learn shikou delete
learn hashi click
learn seika ctrlDelete
