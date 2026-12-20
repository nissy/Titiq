# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# #403, #411: Eisu and Kana in one call with other keys, with Titiq's own
# Roman mode as the last Roman source used, which macOS then goes to.
(( ${+functions[observe]} )) || exit 2  # Only from split_textedit.zsh, in the VM.
typed_a() { press a; state "$1-a"; press return; state "$1-return"; }
open_doc QAModesRoman; trace_mark QAModesRoman
menu_pick '英数 (Titiq)'; state menu
press kana; state kana
for i in 1 2 3; do
  for burst in eisuA kanaA aEisuAKanaA eisuKanaEisuA; do
    press $burst; state "$i-$burst"; press return; state "$i-$burst-return"
  done
  press kana; state "$i-back"
done
press nihonn; state marked; press eisu; state marked-eisu; typed_a marked-eisu
press kana; state end
