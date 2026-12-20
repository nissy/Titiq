# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #331: what is learned after a commit and then Delete. For each reading, in
# documents of its own: the first candidate, another one committed, the
# step, then the first candidate again. learned = the committed one came
# first, forgotten = the first one again, and then the same
# pick is committed with nothing after it: control=learned shows that the step
# made the difference.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
print -rn -- 貼 | LC_ALL=en_US.UTF-8 /usr/bin/pbcopy
typed_and_deleted() {
  local before
  look untyped; before=$observed
  press a; look marked; marked=$observed
  press delete; look unmarked
  [[ $marked == "${before}あ" && $observed == "$before" ]] || typing=failed
}
learn() {
  local reading=$1 how=$2 base picked committed step_done again pasted='' marked='' typing=ok
  open_doc "QALearn-$how"; trace_mark "QALearn-$how"
  press $reading; press space; look base; base=$observed
  press space; press space; look picked; picked=$observed
  press return; look committed; committed=$observed; note "$how committed=$observed base=$base picked=$picked"
  case $how in
    keep) ;;
    delete) press delete ;;
    ctrlDelete) press ctrlDelete ;;
    paste) press paste; look pasted; pasted=$observed; press delete ;;
    # Text typed since the paste and deleted: the mark's place is not the
    # commit's (#415). Without the paste, Delete still takes back (#327).
    # The mark must have been there and gone, or nothing was typed.
    pasteTyped) press paste; look pasted; pasted=$observed; typed_and_deleted; press delete ;;
    typed) typed_and_deleted; press delete ;;
    click) phase=learn-click; /usr/bin/open -a Finder; editor finder; sleep 1
           /usr/bin/open -a TextEdit; editor ready; editor clickEnd; press delete ;;
  esac
  look after; note "$how after=$observed"
  # The step did what it stands for: else nothing can be told from the list.
  case $how in
    # One character less; the guest's C locale cuts bytes, not characters.
    delete|typed) step_done=$(print -rn -- "$picked" | iconv -f UTF-8 -t UTF-32LE | head -c $(( 4 * $(print -rn -- "$picked" | len16) - 4 )) | iconv -f UTF-32LE -t UTF-8) ;;
    click) step_done='' ;;
    *) step_done=$picked ;;
  esac
  [[ $typing == ok && $observed == "$step_done" && $committed == "$picked" && ( $how != paste* || $pasted == "${picked}貼" ) ]] || { note "$how result=unusable"; press return; return 0; }
  open_doc "QALearn-$how-2"; trace_mark "QALearn-$how-2"
  press $reading; press space; look again; again=$observed
  if [[ $base == $picked ]]; then again=unusable
  elif [[ $again == $picked ]]; then again=learned
  elif [[ $again == $base ]]; then again=forgotten; fi
  note "$how result=$again"
  [[ $again == forgotten ]] || { press return; return 0; }
  # The control: the same pick with nothing after it must be learned.
  press space; press space; look control; note "$how control=$observed"
  [[ $observed == "$picked" ]] || { note "$how control=unusable"; press return; return 0; }
  press return
  open_doc "QALearn-$how-3"; trace_mark "QALearn-$how-3"
  press $reading; press space; look controlled
  if [[ $observed == "$picked" ]]; then note "$how control=learned"
  else note "$how control=not-learned"; fi
  press return
}
# 効果 and the like: the pick is another kanji in each, so the steps compare.
learn kouka paste
learn kouen pasteTyped
learn kikan keep
learn kansei typed
learn shikou delete
learn hashi click
learn seika ctrlDelete
