#!/bin/bash
# Runs a command in its own process group and kills the group if the
# machine drops below 1.5 GB available (debug builds can use ~10 GB).
# usage: safe_run.sh LOG cmd...   runs cmd in its own process group; kills that group if MemAvailable < 1.5 GB
LOG=$1; shift
setsid "$@" > "$LOG" 2>&1 &
PID=$!
MINAVAIL=$((1500*1024))
LOW=999999999
while kill -0 $PID 2>/dev/null; do
  A=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
  [ "$A" -lt "$LOW" ] && LOW=$A
  if [ "$A" -lt "$MINAVAIL" ]; then
    echo "WATCHDOG: MemAvailable ${A}kB < ${MINAVAIL}kB, killing group $PID" | tee -a "$LOG"
    kill -TERM -- -$PID; sleep 3; kill -KILL -- -$PID 2>/dev/null
    break
  fi
  sleep 1
done
wait $PID; RC=$?
echo "rc=$RC lowest MemAvailable=$((LOW/1024))MB"
