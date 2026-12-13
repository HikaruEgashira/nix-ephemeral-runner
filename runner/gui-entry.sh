#!/usr/bin/env bash
# GUI job entry point: a virtual display, a window manager and noVNC on :6080, then the runner.
export DISPLAY=:99
Xvfb :99 -screen 0 1920x1080x24 -nolisten tcp &
for _ in $(seq 50); do xdpyinfo >/dev/null 2>&1 && break; sleep 0.05; done
fluxbox >/dev/null 2>&1 &
x11vnc -display :99 -forever -shared -nopw -localhost -quiet -rfbport 5900 >/dev/null 2>&1 &
websockify --web /usr/share/novnc 6080 localhost:5900 >/dev/null 2>&1 &
exec /opt/actions-runner/run.sh "$@"
