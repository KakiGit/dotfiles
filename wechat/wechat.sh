#!/bin/sh
# Launch WeChat inside the sandbox container with fcitx5 input-method support.
# WeChat's chat input lives in its Qt main shell, whose bundled fcitx plugin
# talks to this container's fcitx5 over D-Bus (client-side IME; candidates are
# drawn by classicui on the X11 display). fcitx5 here must NOT connect to the
# compositor: the host fcitx5 owns sway's input-method seat, and if this one
# binds it too, the embedded WeChatAppEx browser's IC steals focus from the
# chat input and typing breaks.
bus=unix:path=/tmp/dbus-session
export DBUS_SESSION_BUS_ADDRESS="$bus"
export QT_IM_MODULE=fcitx GTK_IM_MODULE=fcitx XMODIFIERS=@im=fcitx

# dbus-daemon cannot use a root-owned XDG_RUNTIME_DIR for its transient service
# directory; give it a private, correctly-permissioned one.
dbus_rt="/tmp/dbus-runtime-$(id -u)"
mkdir -p "$dbus_rt" && chmod 700 "$dbus_rt"

# Restart the session bus if it is not actually serving (a stale socket file
# survives container restarts and would silently leave fcitx5 busless).
if ! dbus-send --address="$bus" --dest=org.freedesktop.DBus --type=method_call \
        --print-reply / org.freedesktop.DBus.ListNames >/dev/null 2>&1; then
    pkill -x fcitx5 2>/dev/null
    rm -f /tmp/dbus-session
    env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$dbus_rt" \
        dbus-daemon --session --address="$bus" --fork
fi

pgrep -x fcitx5 >/dev/null || \
    setsid env -u WAYLAND_DISPLAY fcitx5 -d >/tmp/fcitx5_container.log 2>&1 </dev/null &

# Wait until fcitx5 is actually serving on the bus. A fixed sleep races the
# cold Rime start and leaves WeChat's Qt plugin without an IME (first launch
# fails, a later launch works because fcitx5 is by then already warm).
i=0
while [ "$i" -lt 120 ]; do
    if dbus-send --address="$bus" --dest=org.freedesktop.DBus --type=method_call \
            --print-reply / org.freedesktop.DBus.NameHasOwner \
            string:org.fcitx.Fcitx5 2>/dev/null | grep -q 'boolean true' &&
        fcitx5-remote -n >/dev/null 2>&1; then
        break
    fi
    i=$((i + 1))
    sleep 0.25
done

exec /opt/wechat/wechat "$@"
