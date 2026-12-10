#!/bin/sh
CONSOLE_USER=`/usr/bin/stat -f%Su /dev/console`
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall MozcConverter > /dev/null
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall MozcRenderer > /dev/null
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall mozc_zenz_scorer > /dev/null 2>&1
# Earlier versions also ran mozc_zenz_guard and llama-server from ZenzRuntime.
# llama-server is a common name, so stop only the one in Mozc.app.
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall mozc_zenz_guard > /dev/null 2>&1
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/pkill -f '^/Library/Input Methods/Mozc[.]app/Contents/Resources/ZenzRuntime/llama-server( |$)' > /dev/null 2>&1
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall Mozc > /dev/null
/usr/bin/true
