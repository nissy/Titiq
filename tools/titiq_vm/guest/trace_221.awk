# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
  NR > 512 || $1 != sprintf("%d", NR) ||
  $0 !~ /^[1-9][0-9]* t221-v2 (activation (entered|imk-accepted|imk-rejected|core-accepted|core-not-accepted|prepared|prepare-failed|deactivating|field-failed|settings-failed|bind-failed)|input (received|imk-rejected|driver-rejected|inactive|preparing|unprepared|character|unmapped|other|handled|returned)|consumed (yes|no|missing)|kana (before|after) (direct|hiragana|fullKatakana|halfASCII|fullASCII|halfKatakana)|converter (testKey|key|submit|resetContext|toggleKana|commitRaw|getStatus|turnOff|turnOn|mode|correct|callback|candidate|reconvert|prepareUndo|undo) (not-dispatched|no-reply|sent|failed)|mark (present|absent|unknown))$/ {
    invalid = 1
    exit 2
  }
  { print $0 }
  END { if (invalid || !NR) exit 2 }
