#!/bin/sh
# LaunchServices gives the audio app its own macOS microphone consent identity.
# Relay the Port's binary stream unchanged. open(1) requires paths for stdio.
set -u
app=${1:?missing audio app}
[ -d "$app/Contents/MacOS" ] || exit 1
umask 077
tmp=${TMPDIR:-/tmp}
work=$(/usr/bin/mktemp -d "${tmp%/}/synapsis-audio.XXXXXXXX") || exit 1
input=$work/input
output=$work/output
pidfile=$work/app.pid
opener=
receiver=
sender=
complete=false

owns_pid() {
  case $1 in ''|*[!0-9]*|0|1) return 1 ;; esac
  # A PID may have been recycled. Match the unique argument of this launch.
  command=$(/bin/ps -ww -o command= -p "$1") || return 1
  case $command in
    *"--launcher-pid-file $pidfile") return 0 ;;
    *) return 1 ;;
  esac
}

signal_launch_pid() {
  if owns_pid "$2"; then kill "-$1" "$2" 2>/dev/null || :; fi
}

stop_app() {
  [ -s "$pidfile" ] || return 0
  app_pid=$(cat "$pidfile")
  signal_launch_pid TERM "$app_pid"
  # The app reaps its BEAM child on TERM. If startup or native device I/O is
  # stuck, also reap the recorded worker after verifying this launch's marker.
  /bin/sleep 0.15
  signal_launch_pid KILL "$app_pid"
  if [ -s "$work/worker.pid" ]; then signal_launch_pid KILL "$(cat "$work/worker.pid")"; fi
}

stop_orphan() {
  [ -s "$work/worker.pid" ] || return 0
  [ -s "$pidfile" ] || return 0
  if ! owns_pid "$(cat "$pidfile")"; then
    signal_launch_pid KILL "$(cat "$work/worker.pid")"
  fi
}

cleanup() {
  trap - EXIT HUP INT TERM
  for child in "$sender" "$receiver" "$opener"; do
    [ -n "$child" ] || continue
    parent=$(/bin/ps -o ppid= -p "$child") || continue
    [ "$parent" -ne "$$" ] || kill "$child" 2>/dev/null || :
  done
  if [ "$complete" = false ]; then stop_app; fi
  wait 2>/dev/null || :
  /bin/rm -f "$input" "$output" "$pidfile" "$work/worker.pid" "$work/worker.status" "$work/launch-error"
  /bin/rmdir "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
/usr/bin/mkfifo -m 600 "$input" "$output" || exit 1
# A closed reader aborts a live stream even if the native worker is still
# blocked on another audio operation.
(
  child=
  trap '[ -z "$child" ] || kill "$child" 2>/dev/null; exit 0' HUP INT TERM
  /bin/cat "$output" &
  child=$!
  wait "$child" || { stop_app; exit 1; }
) &
receiver=$!
/usr/bin/open -n -g -W --stdin "$input" --stdout "$output" -a "$app" --args --launcher-pid-file "$pidfile" \
  </dev/null 2>"$work/launch-error" &
opener=$!

# An EOF may be a half-close after one complete request. Allow its reply to
# drain, then reap a stalled app if the Port is already gone.
exec 3<&0
(
  child=
  trap '[ -z "$child" ] || kill "$child" 2>/dev/null; exit 0' HUP INT TERM
  /bin/cat 2>/dev/null <&3 >"$input" 3<&- &
  child=$!
  wait "$child"
  /bin/sleep 15 &
  child=$!
  wait "$child"
  stop_app
  signal_launch_pid TERM "$opener"
) &
sender=$!
exec 3<&-

# A failed launch can leave a relay blocked opening a FIFO. The native app
# writes its PID before reading stdin or asking for permission.
tries=0
while [ ! -s "$pidfile" ] && kill -0 "$opener" 2>/dev/null && [ "$tries" -lt 100 ]; do
  /bin/sleep 0.05
  tries=$((tries + 1))
done
if [ ! -s "$pidfile" ]; then
  /bin/cat "$work/launch-error" >&2
  exit 1
fi
if ! wait "$opener"; then
  /bin/cat "$work/launch-error" >&2
  exit 1
fi
opener=
# A hard kill of the signed app cannot run its signal handler. Reap its
# identified worker before waiting for the final packet and FIFO EOF.
stop_orphan
wait "$receiver" || exit 1
receiver=
# open -W waits for the app but does not propagate its exit status.
[ -s "$work/worker.status" ] || exit 1
if ! IFS= read -r status <"$work/worker.status"; then exit 1; fi
case $status in ''|*[!0-9]*) exit 1 ;; esac
complete=true
exit "$status"
