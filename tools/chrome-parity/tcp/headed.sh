#!/bin/bash
# usage: headed.sh CMD...: run CMD with a private headless GNOME compositor, so
# headed Chrome opens no window on the desktop.
#
# Its D-Bus session has no service directories: nothing gets activated, so no
# portal mounts the user's documents in here and no account daemon starts.
R=$(mktemp -d /tmp/lp-headed.XXXXXX); chmod 700 "$R"
cat > "$R/bus.conf" <<X
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>unix:path=$R/bus</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy>
</busconfig>
X
export XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=lp-tcp XDG_SESSION_TYPE=wayland GSETTINGS_BACKEND=memory
export DBUS_SESSION_BUS_ADDRESS=unix:path=$R/bus
unset DISPLAY
dbus-daemon --config-file="$R/bus.conf" --nofork >"$R/bus.log" 2>&1 & D=$!
for i in $(seq 50); do [ -S "$R/bus" ] && break; sleep 0.05; done
gnome-shell --headless --no-x11 --virtual-monitor 1920x1080 --wayland-display=lp-tcp >"$R/shell.log" 2>&1 & S=$!
for i in $(seq 150); do [ -S "$R/lp-tcp" ] && break; sleep 0.1; done
if [ -S "$R/lp-tcp" ]; then "$@"; rc=$?; else echo "no compositor:"; tail -5 "$R/shell.log"; rc=1; fi
kill $S; wait $S 2>/dev/null; kill $D; wait $D 2>/dev/null
# Only what this script and the compositor made, and never through a mount.
grep -q " $R" /proc/mounts && echo "left $R: something is mounted in it" || rm -rf --one-file-system "$R"
exit $rc
