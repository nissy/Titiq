#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Exercises the decisions of typing.zsh against models, without a VM.
emulate -L zsh
setopt err_exit no_unset pipe_fail
source "${0:A:h}/guest/typing_flow.zsh"
readonly tmp=$(mktemp -d -t titiq_typing)
trap 'rm -rf $tmp' EXIT
fail() { print -u2 -r -- "FAIL $*"; exit 1; }

readonly clone='run: cloning a to b' ok="typing: Safari word: ok 'x'" bad="typing: Safari word: different 'x'"
readonly away="typing: Safari word: not-in-front ''" none='typing: trial in Safari, try 6: latin'
readonly twice='typing: trial in Safari, try 1: other' begin='typing: scenes begin' open="typing: Safari word: uncommitted 'x'"
check_verdict() {  # <status> <verdict> <reason> <line>...
  local rc=$1 wanted=$2 why=$3 verdict='' reason=''
  shift 3
  print -rl -- "$@" > $tmp/log
  typing_verdict $rc $tmp/log
  [[ $verdict == $wanted && $reason == $why ]] || fail "verdict $verdict/$reason, expected $wanted/$why: $*"
}
check_verdict 0 PASS '7 scenes' "$clone" "$ok" 'typing-result: PASS 7 scenes'
# A pass counts only when run.zsh agrees.
check_verdict 1 FAIL '7 scenes' "$clone" "$ok" 'typing-result: PASS 7 scenes'
check_verdict 1 FAIL scenes-1 "$clone" "$bad" 'typing-result: FAIL scenes-1'
check_verdict 1 FAIL update "$clone" 'typing-result: FAIL update'
check_verdict 1 ENVIRONMENT trial "$clone" "$none" 'typing-result: ENVIRONMENT trial'
check_verdict 1 ENVIRONMENT trial "$clone" "$ok" "$none" 'typing-result: ENVIRONMENT trial'
# Whatever the guest says, another text is never typed again.
check_verdict 1 FAIL trial "$clone" "$bad" 'typing-result: ENVIRONMENT trial'
check_verdict 0 FAIL '7 scenes' "$clone" "$bad" 'typing-result: PASS 7 scenes'
check_verdict 0 FAIL '7 scenes' "$clone" "$twice" "$ok" 'typing-result: PASS 7 scenes'
check_verdict 0 FAIL '7 scenes' "$clone" "$open" 'typing-result: PASS 7 scenes'
check_verdict 137 FAIL no-answer-before-update "$clone" "$twice"
check_verdict 1 FAIL trial "$clone" "$away" 'typing-result: ENVIRONMENT trial'
check_verdict 4 STOP base "$clone" 'typing-result: STOP base'
check_verdict 1 FAIL odd "$clone" 'typing-result: other odd'
check_verdict 255 FAIL no-answer-after-scenes "$clone" "$begin"
check_verdict 137 FAIL no-answer-after-update-began "$clone" 'typing: updating Titiq' "$none"
check_verdict 255 ENVIRONMENT no-answer-before-update "$clone"
check_verdict 0 ENVIRONMENT no-answer-before-update "$clone"
check_verdict 2 STOP no-clone 'run: 2 VMs are running already'
check_verdict 2 STOP no-clone ''
print 'PASS answers of a clone'

check_attempts() {  # <retries> <answers> <clones> <verdict>
  local verdict='' reason='' attempts=0
  local -a answers=(${=2})
  typing_attempt() { verdict=$answers[$1]; }
  typing_attempts $1
  [[ $attempts == $3 && $verdict == $4 ]] || fail "attempts $attempts/$verdict for $2"
}
check_attempts 2 'PASS' 1 PASS
check_attempts 2 'FAIL PASS' 1 FAIL
check_attempts 2 'STOP PASS' 1 STOP
check_attempts 2 'ENVIRONMENT PASS' 2 PASS
check_attempts 2 'ENVIRONMENT FAIL PASS' 2 FAIL
check_attempts 2 'ENVIRONMENT ENVIRONMENT ENVIRONMENT PASS' 3 ENVIRONMENT
check_attempts 0 'ENVIRONMENT PASS' 1 ENVIRONMENT
print 'PASS new clones only for the environment'

check_status() { local rc=0; typing_status ${=1} || rc=$?; [[ $rc == $2 ]] || fail "status $rc for $1"; }
check_status 'PASS PASS' 0
check_status 'PASS FAIL ENVIRONMENT' 1
check_status 'PASS ENVIRONMENT' 3
check_status 'FAIL STOP' 1
check_status 'PASS STOP' 2
check_status '' 2
print 'PASS exit status'

[[ $(typing_judge 日本 日本 no) == ok && $(typing_judge 日本 にほん no) == different &&
   $(typing_judge '' 日本 no) == different && $(typing_judge $'日本\n' 日本 no) == different &&
   $(typing_judge 日本 日本 yes) == uncommitted && $(typing_judge 日本 日本 unknown) == uncommitted &&
   $(typing_judge x '?' yes) == recorded ]] || fail judge
[[ $(typing_trial japanese) == go && $(typing_trial other) == fail && $(typing_trial latin) == again &&
   $(typing_trial empty) == again && $(typing_trial unknown) == again &&
   $(typing_trial not-selected) == again ]] || fail trial
[[ $(typing_script TextEdit 0.1 S-a M-S-LEFT W W3 a-) == 'tell application "System Events"
if not (frontmost of process "TextEdit") then error "not in front"
key code 0 using {shift down}
delay 0.1
key code 123 using {command down, shift down}
delay 0.1
delay 0.6
delay 0.3
key code 0
delay 0.1
key code 27
delay 0.1
if not (frontmost of process "TextEdit") then error "not in front"
end tell' ]] || fail script
for bad_key in A あ X-a '"'; do
  if typing_script TextEdit 0 "$bad_key" >/dev/null; then fail "accepted $bad_key"; fi
done
print 'PASS keys and comparison'

check_scenes() {  # <expected status> <text>
  local rc=0
  local -a scene_names scene_texts scene_keys
  print -r -- "$2" > $tmp/scenes
  typing_read_scenes $tmp/scenes on || rc=$?
  [[ $rc == $1 ]] || fail "scenes gave $rc: $2"
}
check_scenes 0 'a|x|y|abc RET'
check_scenes 0 $'# c\n\na|x|y|FAST ab AWAY RET\nb|?|?|c'
for text in '' 'a|x|y' 'a|x|y|' 'a|x|y|a|b' 'A|x|y|a' 'a b|x|y|a' '|x|y|a' 'a||y|a' 'a|x||a' \
            'a|x|y|Q' 'a|x|y|b FAST c' $'a|x|y|a\na|x|y|b'; do
  check_scenes 1 "$text"
done
for mode in on off; do
  typing_read_scenes "${0:A:h}/guest/typing_scenes.txt" $mode || fail "typing_scenes.txt"
  (( $#scene_names == 8 && $#scene_texts == 8 && $#scene_keys == 8 )) || fail "scene count"
  [[ $scene_texts[1] == ${${(M)mode:#on}:+日本}${${(M)mode:#off}:+にほん} ]] || fail "text for $mode"
done
print 'PASS scene list'

# The limit on a command that hangs, and a clone that does not go away.
tart() { [[ $1 == delete ]] && (( ++deletes )); [[ $1 != get ]] || (( deletes < gone_after )); }
sleep() { :; }
source "${0:A:h}/common.zsh"
rc=0; started=$SECONDS; vm_limited 1 /bin/sleep 20 || rc=$?
(( rc == 137 && SECONDS - started < 10 )) || fail "limit gave $rc"
rc=0; vm_limited 5 /bin/sh -c 'exit 7' || rc=$?
(( rc == 7 )) || fail "limited status $rc"
[[ $(print x | vm_limited 0 /bin/cat) == x ]] || fail "limited input"
for gone_after in 1 2 9; do
  deletes=0
  vm_destroy model > $tmp/log
  [[ $deletes == $(( gone_after < 3 ? gone_after : 3 )) &&
     $(grep -c 'could not delete the VM model' $tmp/log) == $(( gone_after == 9 )) ]] || fail "delete $gone_after"
done
print 'PASS limit and leftover clones'

# The guest's decisions, with models of what they ask for. finish ends the
# subshell, as it ends the guest.
source "${0:A:h}/guest/setup_flow.zsh"
readonly HIRAGANA=hiragana
step() { :; }
finish() { print -r -- "$1 $2"; exit 0; }
record_trial() { :; }
reselect() { (( ++selected )); }
type_trial() { text=$answers[$selected]; }
model() {  # <expected> <command> [assignments]: healthy unless assigned
  local wanted=$1 command=$2 got
  got=$(
    failed=0 scenes=0 phase=trial selected=0 titiq_pid=2 pids=(2) crashes= now=hiragana answers=(あ)
    installed=0 same=0 enabled=0
    [[ -z ${3-} ]] || eval "$3"
    titiq_process() { (( $#pids > 1 )) && [[ -e $tmp/started ]] && print $pids[2] || print $pids[1]; }
    crash_reports() { print -r -- "$crashes"; }
    now_selected() { print $now; }
    install_package() { : > $tmp/started; return $installed; }
    same_app() { return $same; }
    still_enabled() { return $enabled; }
    rm -f $tmp/started
    eval "$command" && print "went on $selected" || print "gave up $selected"
  )
  [[ $got == "$wanted" ]] || fail "$command with ${3-} gave $got, expected $wanted"
}
model 'went on 1' 'trial App'
model 'went on 3' 'trial App' 'answers=(a "" あ)'
model 'went on 6' 'trial App' 'answers=(a a a a a あ)'
model 'gave up 6' 'trial App' 'answers=(a a a a a a あ)'
model 'gave up 6' 'trial App' 'now=other'
model 'FAIL trial-wrong-text' 'trial App' 'answers=(ああ あ)'
model 'FAIL trial-wrong-text' 'trial App' 'answers=($'"'あ\\n'"' あ)'
model 'ENVIRONMENT x' 'unready x'
model 'FAIL scenes-1-then-x' 'unready x' 'failed=1'
model 'FAIL crash-x' 'unready x' 'crashes=Titiq.ips'
model 'FAIL titiq-process-x' 'unready x' 'pids=(none)'
model 'FAIL titiq-process-x' 'unready x' 'pids=(3)'
model 'ENVIRONMENT trial' guest_end
model 'FAIL stopped-at-update' guest_end 'phase=update'
model 'FAIL stopped-at-open' guest_end 'phase=open scenes=1'
model 'went on 0' update_titiq 'pids=(1 2)'
model 'went on 0' update_titiq 'pids=(none 2)'
model 'FAIL update' update_titiq 'pids=(1 2) installed=1'
model 'STOP installed-another-version' update_titiq 'pids=(1 2) same=1'
model 'FAIL disabled-by-update' update_titiq 'pids=(1 2) enabled=1'
model 'FAIL not-started-by-update' update_titiq 'pids=(1 1)'
model 'FAIL not-started-by-update' update_titiq 'pids=(1 none)'
model 'FAIL crash-update' update_titiq 'pids=(1 2) crashes=Titiq.ips'
check_composing() {
  composing_answer() { print -r -- "$shown"; }
  local shown=$2
  [[ $(composing "$1") == $3 ]] || fail "composing $1 $2"
}
check_composing TextEdit '3, 2' no
check_composing TextEdit '1, 1' yes
check_composing TextEdit '1, 2' yes
check_composing TextEdit '' unknown
check_composing Safari typing no
check_composing Safari composing yes
check_composing Safari '' unknown
check_composing 'Google Chrome' 'composing - Google Chrome' yes
print -r -- $'TextEdit\t1\tjapanese\nGoogle Chrome\t1\tlatin\nGoogle Chrome\t2\tjapanese' > $tmp/trials
[[ $(typing_tries $tmp/trials) == ' TextEdit=1 Google-Chrome=2(latin 1)' ]] || fail tries
print 'PASS decisions in the VM'

# What models cannot reach: the guest asks for each decision, and the traps
# answer when a command fails.
guest=$(<"${0:A:h}/guest/typing.zsh")
for part in "trap 'at_end \$?' EXIT" "trap 'at_end \$?' ZERR" $'phase=update\nupdate_titiq\n' \
            '  if ! trial "$app"; then' '    unready "trial-' '  open_app "$app" || unready "open-' \
            '(( failed )) || check_alive "after-' 'open=$(composing "$app")' \
            'word=$(typing_judge "$text" "$wanted" "$open")' $'  /usr/bin/diff -rq "$packed[1]" "$APP" > "$OUT/app-diff.txt" 2>&1\n}\n' \
            $'  text=$(/usr/bin/pbpaste; print -n .)\n  text=${text%.}\n}\n' \
            '"$HOME"/Library/Logs/DiagnosticReports/Titiq*(N)' \
            '  check_alive "before-' '(( compared )) || finish STOP nothing-compared'; do
  [[ $guest == *"$part"* ]] || fail "guest lacks: $part"
done

[[ $(<"${0:A:h}/run.zsh") == *$'    vm_limit=$limit\n    vm_ssh $VM "cd ~/titiq_vm/in'* ]] || fail "run.zsh ignores --limit"

# The host, with a model of run.zsh and of tart.
unfunction tart sleep
mkdir -p $tmp/host/guest $tmp/bin
cp "${0:A:h}"/{typing,common}.zsh "${0:A:h}"/tis_tool.swift $tmp/host/
cp "${0:A:h}"/guest/{typing_flow.zsh,typing_scenes.txt} $tmp/host/guest/
print -r -- $'#!/bin/zsh\nexit 0' > $tmp/bin/tart
cat > $tmp/host/run.zsh <<'MODEL'
#!/bin/zsh
print -r -- "$TITIQ_VM_GOLDEN ${(M)@:#--limit=*} ${@[-5,-1]}" >> $MODEL_CALLS
n=$(wc -l < $MODEL_CALLS)
print 'run: cloning a to b'
for a; do [[ $a != --out=* ]] || print -r -- $'TextEdit\t1\tlatin\nTextEdit\t2\tjapanese' > "${a#--out=}/trials.tsv"; done
answers=("${(@s:,:)MODEL_ANSWERS}") answer=$answers[n]
[[ $answer != leftover ]] || { print "run: could not delete the VM b; x"; answer=PASS; }
[[ $answer == none ]] || print "typing-result: $answer x"
[[ $answer == PASS ]]
MODEL
chmod +x $tmp/bin/tart $tmp/host/*.zsh
: > $tmp/Titiq.pkg
host() {  # <expected status> <expected clones> <answers> [options]
  local rc=0 wanted=$1 clones=$2 answers=$3
  shift 3
  rm -rf $tmp/out; : > $tmp/calls
  PATH=$tmp/bin:$PATH TITIQ_VM_READY=ready MODEL_CALLS=$tmp/calls MODEL_ANSWERS=$answers \
    $tmp/host/typing.zsh --pkg=$tmp/Titiq.pkg --out=$tmp/out "$@" > $tmp/host.log 2>&1 || rc=$?
  [[ $rc == $wanted && $(wc -l < $tmp/calls) -eq $clones ]] || fail "host $answers $*: $rc, $(<$tmp/calls)"
}
host 0 2 PASS,PASS
[[ $(<$tmp/calls) == $'ready --limit=900 on normal TextEdit Google Chrome Safari\nready --limit=900 off normal TextEdit Google Chrome Safari' ]] ||
  fail "host calls $(<$tmp/calls)"
[[ $(grep -c '; TextEdit=2(latin 1)$' $tmp/out/summary.txt) == 2 ]] || fail "tries in the summary"
host 3 6 ENVIRONMENT,ENVIRONMENT,none,ENVIRONMENT,ENVIRONMENT,ENVIRONMENT
[[ $(grep -c '^run=' $tmp/out/summary.txt) == 6 ]] || fail "summary of replaced clones"
host 0 2 ENVIRONMENT,PASS --live=on
host 1 2 FAIL,PASS
host 1 2 FAIL,STOP --repeat=3
host 2 1 leftover --live=off
host 2 0 PASS --retries=3
print 'PASS host with models of run.zsh and tart'
