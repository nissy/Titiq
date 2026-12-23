# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# The decisions of typing.zsh, on the host and in the VM. The effects they ask
# for are functions of the caller; typing_test.zsh runs them against models.
#
# The guest's answer is one of these words:
#   PASS         Every scene gave its text.
#   FAIL         The package gave something else, or no answer came once
#                the update or a scene began. Never typed again to make it pass.
#   ENVIRONMENT  An app did not open or its trial never gave あ, or the clone
#                ended before the update: a new clone may help.
#   STOP         A new clone would stop in the same way.

# typing_verdict <run.zsh status> <log>: sets verdict to one of the words.
typing_verdict() {
  local line
  local -a lines answers scenes wrong clone update
  lines=("${(@f)$(<$2)}")
  answers=("${(@M)lines:#typing-result: *}")
  wrong=("${(@M)lines:#typing: *: (different|uncommitted|not-in-front|other)(| *)}")
  scenes=("${(@M)lines:#typing: scenes begin*}")
  clone=("${(@M)lines:#run: cloning *}")
  update=("${(@M)lines:#typing: updating Titiq}")
  verdict=
  if (( $#answers )); then
    line=${answers[-1]#typing-result: }
    case ${line%% *}/$1 in
      PASS/0) verdict=PASS ;;
      ENVIRONMENT/*) verdict=ENVIRONMENT ;;
      STOP/*) verdict=STOP ;;
      *) verdict=FAIL ;;
    esac
  elif (( $#scenes )); then
    line=no-answer-after-scenes verdict=FAIL
  elif (( $#update )); then
    line=no-answer-after-update-began verdict=FAIL
  elif (( $#clone )); then
    line=no-answer-before-update verdict=ENVIRONMENT
  else
    # run.zsh did not get as far as a clone (no slot, a wrong option).
    line=no-clone verdict=STOP
  fi
  (( ! $#wrong )) || verdict=FAIL
  reason=${line#* }
}

# typing_attempts <retries>: calls typing_attempt <n>, which sets verdict
# and reason, until something other than the environment answers. Sets
# attempts to the number of clones used.
typing_attempts() {
  attempts=0
  while (( attempts <= $1 )); do
    (( ++attempts ))
    typing_attempt $attempts
    [[ $verdict == ENVIRONMENT ]] || return 0
  done
}

# The exit status for all runs. A failure of the package comes first.
typing_status() {
  if (( ${@[(Ie)FAIL]} )); then return 1
  elif (( ${@[(Ie)STOP]} )); then return 2
  elif (( ${@[(Ie)ENVIRONMENT]} )); then return 3
  elif (( ! $# )); then return 2
  fi
  return 0
}

# typing_judge <text> <expected> <composing>: ok, different, uncommitted or
# recorded. Only a plain "no" shows that nothing is still being composed: the
# copied text looks the same either way.
typing_judge() {
  if [[ $2 == '?' ]]; then print -r -- recorded
  elif [[ $1 == "$2" && $3 != no ]]; then print -r -- uncommitted
  elif [[ $1 == "$2" ]]; then print -r -- ok
  else print -r -- different
  fi
}

# typing_trial <kind>: what a trial's text says (setup_input_kind). Latin
# letters or nothing are what #221 looks like. Its cause is not known, so the
# number of tries is always reported. Any other text, such as あ twice, came
# from Titiq and is its failure.
typing_trial() {
  case $1 in
    japanese) print -r -- go ;;
    other) print -r -- fail ;;
    *) print -r -- again ;;
  esac
}

# typing_read_scenes <file> <on|off>: sets scene_names, scene_texts and
# scene_keys; fails on a line it does not understand.
typing_read_scenes() {
  local line app=x
  local -a part keys
  scene_names=() scene_texts=() scene_keys=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -n $line && $line != \#* ]] || continue
    part=("${(@s:|:)line}")
    (( $#part == 4 )) && [[ -n $part[1] && $part[1] != *[^a-z0-9_]* && -n $part[2] && -n $part[3] ]] || return 1
    (( ! ${scene_names[(Ie)$part[1]]} )) || return 1
    keys=(${=part[4]})
    (( $#keys && ! ${keys[2,-1][(Ie)FAST]} )) && typing_script "$app" 0 ${${keys#FAST}:#(|AWAY)} >/dev/null || return 1
    scene_names+=("$part[1]") scene_keys+=("$part[4]")
    if [[ $2 == on ]]; then scene_texts+=("$part[2]"); else scene_texts+=("$part[3]"); fi
  done < "$1"
  (( $#scene_names ))
}

# Key codes of the US layout.
typeset -gA typing_letters=(a 0 s 1 d 2 f 3 h 4 g 5 z 6 x 7 c 8 v 9 b 11 q 12
  w 13 e 14 r 15 y 16 t 17 1 18 2 19 3 20 4 21 6 22 5 23 9 25 7 26 - 27 8 28
  0 29 o 31 u 32 i 34 p 35 l 37 j 38 k 40 , 43 / 44 n 45 m 46 . 47)
typeset -gA typing_named=(RET 36 TAB 48 SP 49 BS 51 ESC 53 EISU 102 KANA 104
  LEFT 123 RIGHT 124 DOWN 125 UP 126)
typeset -gA typing_mods=(S shift C control M command O option)

# typing_script <app> <delay> <keys>...: prints the AppleScript that types
# them while the app is in front; fails on a key it does not know.
typing_script() {
  local app=$1 delay=$2 tok ch nl=$'\n' check out
  local -a mods codes
  shift 2
  check="if not (frontmost of process \"$app\") then error \"not in front\"$nl"
  out="tell application \"System Events\"$nl$check"
  for tok; do
    if [[ $tok == W ]]; then out+="delay 0.6$nl"; continue; fi
    if [[ $tok == W<1-99> ]]; then out+="delay $(printf %.1f $(( ${tok#W} / 10.0 )))$nl"; continue; fi
    mods=()
    while [[ $tok == [SCMO]-?* ]]; do mods+=("${typing_mods[$tok[1]]} down"); tok=${tok[3,-1]}; done
    if [[ -n ${typing_named[$tok]-} ]]; then codes=($typing_named[$tok])
    else
      codes=()
      for ch in ${(s::)tok}; do
        [[ -n ${typing_letters[$ch]-} ]] || return 1
        codes+=($typing_letters[$ch])
      done
    fi
    for ch in $codes; do
      out+="key code $ch"
      (( ! $#mods )) || out+=" using {${(j:, :)mods}}"
      out+="${nl}delay $delay$nl"
    done
  done
  print -r -- "$out${check}end tell"
}

# typing_tries <trials.tsv>: how often each app needed the trial, for the
# summary: "TextEdit=1 Safari=3(latin 2)".
typing_tries() {
  [[ -f $1 ]] || return 0
  awk -F '\t' '
    !($1 in n) { order[++apps] = $1 }
    { n[$1]++; if ($3 != "japanese") bad[$1, $3]++; kinds[$3] }
    END {
      for (i = 1; i <= apps; i++) {
        app = order[i]; out = ""
        for (k in kinds) if ((app, k) in bad) out = out (out == "" ? "" : ", ") k " " bad[app, k]
        name = app; gsub(/ /, "-", name)
        printf " %s=%d%s", name, n[app], (out == "" ? "" : "(" out ")")
      }
    }' "$1"
}

# The rest runs in the VM.

# The package's part: a failure here is its result, not the environment's.
update_titiq() {
  local old_pid i
  old_pid=$(titiq_process)
  step "updating Titiq"
  install_package || finish FAIL update
  same_app || finish STOP installed-another-version
  still_enabled || finish FAIL disabled-by-update
  for (( i = 0; i < 20; i++ )); do
    titiq_pid=$(titiq_process)
    [[ $titiq_pid != <-> || $titiq_pid == "$old_pid" ]] || break
    sleep 0.5
  done
  [[ $titiq_pid == <-> && $titiq_pid != "$old_pid" ]] || finish FAIL not-started-by-update
  check_alive update
}

# Titiq must stay the process that the update started, without a crash.
check_alive() {
  [[ -z $(crash_reports) ]] || finish FAIL "crash-$1"
  [[ $(titiq_process) == "$titiq_pid" ]] || finish FAIL "titiq-process-$1"
}

# An app where nothing can be typed yet. A crash, or scenes that already gave
# another text, are never hidden by it.
unready() {
  check_alive "$1"
  if (( failed )); then finish FAIL "scenes-$failed-then-$1"; else finish ENVIRONMENT "$1"; fi
}

# A command that failed where no answer was given: the package's failure while
# it is being updated and once the scenes have begun.
guest_end() {
  if (( scenes )) || [[ $phase == update ]]; then
    finish FAIL "stopped-at-$phase"
  else
    finish ENVIRONMENT "$phase"
  fi
}

# Selecting an input source does not always reach the app (#221), and the
# selected source reads back as Hiragana even then. So only typed text
# decides: the trial selects again until あ comes out, 6 times at most.
trial() {
  local app=$1 try text kind
  for (( try = 1; try <= 6; try++ )); do
    reselect "$app" $try
    kind=unknown
    if [[ $(now_selected) != "$HIRAGANA" ]]; then kind=not-selected
    elif type_trial "$app"; then kind=$(setup_input_kind "$text" あ)
    fi
    record_trial "$app" $try $kind
    case $(typing_trial $kind) in
      go) return 0 ;;
      fail) finish FAIL trial-wrong-text ;;
    esac
  done
  return 1
}

# Whether text is still being composed: yes, no or unknown. The page puts it
# in its title. TextEdit gives the first and last character of the marked
# text, which is empty when the last comes before the first ("3, 2").
composing() {  # <app>
  local answer i
  for i in 1 2 3; do
    answer=$(composing_answer "$1") || answer=error
    case $1/$answer in
      TextEdit/<->', '<->)
        if (( ${answer#*, } < ${answer%%,*} )); then print no; else print yes; fi
        return 0 ;;
      TextEdit/*) ;;
      */composing*) print yes; return 0 ;;
      */typing*) print no; return 0 ;;
    esac
    sleep 0.3
  done
  print unknown
}
