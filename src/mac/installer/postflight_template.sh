#!/bin/sh
CONSOLE_USER=`/usr/bin/stat -f%Su /dev/console`
# Stop only Mozcot's own processes. Mozc and Mozkey run processes of their own
# names, which must keep running.
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall @@@MAC_PRODUCT_NAME@@@Converter > /dev/null 2>&1
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall @@@MAC_PRODUCT_NAME@@@Renderer > /dev/null 2>&1
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall mozcot_zenz_scorer > /dev/null 2>&1
/usr/bin/sudo -u $CONSOLE_USER /usr/bin/killall @@@MAC_PRODUCT_NAME@@@ > /dev/null 2>&1
/usr/bin/true
