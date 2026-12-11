#!/bin/sh
# The default (non-installable) Titiq package: build and inspect ONLY.
# Only a build with --define=TITIQ_INSTALLABLE=1 gets the release preflight.
echo "Titiq.app stage-1 PKG is NOT INSTALLABLE: migration gate." >&2
exit 1
