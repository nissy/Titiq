#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Observation only (#221). allow_input.applescript runs this while it waits
# for the confirmation sheet:   observe_sources.zsh allow-wait
# It records the input source states when they differ from the last record
# of this helper. It never selects, registers, clicks or stops anything.

emulate -L zsh
setopt no_unset pipe_fail
(( $# == 1 )) || exit 2
source ./textedit_setup.zsh || exit 4
# Bound the read so the caller's deadline stays meaningful.
setup_read_sources() { sources=$(/usr/bin/perl -e 'alarm 2; exec @ARGV' ./tis_tool list) }
readonly last=$OUT/.source-last
observed_sources=''
[[ -f $last && ! -L $last ]] && observed_sources=$(<"$last")
sources=''
setup_read_sources 2>/dev/null || sources=''
setup_observe_change "$1" "$sources"
