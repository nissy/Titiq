#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs once in the VM that becomes the golden VM (see ../make_golden.zsh), as
# the auto-login user over SSH, with passwordless sudo. Exits non-zero if a
# setting does not take effect.

emulate -L zsh
setopt err_exit no_unset pipe_fail

step() { print -- "golden: $*"; }
fail() { print -u2 -- "golden: $*"; exit 1; }

# SSH: keys only from now on. The image's password still works on the
# login window and for screen sharing, which only this Mac can reach.
step "turning off SSH password login"
sudo tee /etc/ssh/sshd_config.d/100-mozcot-vm.conf >/dev/null <<'CONF'
# tools/mozcot_vm: key login only.
PasswordAuthentication no
KbdInteractiveAuthentication no
CONF
sudo sshd -t || fail "sshd -t"

step "turning Gatekeeper on"
sudo spctl --global-enable
[[ $(spctl --status) == 'assessments enabled' ]] || fail "Gatekeeper: $(spctl --status)"

step "done"
