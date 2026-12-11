#!/bin/sh
# The default (non-installable) Mozcot package: build and inspect ONLY.
# Only a build with --define=MOZCOT_INSTALLABLE=1 gets the release preflight.
echo "Mozcot.app stage-1 PKG is NOT INSTALLABLE: migration gate." >&2
exit 1
