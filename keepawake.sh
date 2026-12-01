#!/bin/bash
# keepawake.sh — run by launchd (as root) every 30 s.
# On AC power:  pmset disablesleep 1  -> Mac stays awake even with the lid closed,
#               so the Cliq build bot keeps working.
# On battery:   pmset disablesleep 0  -> normal sleep (safe in a bag).
# Installed to /Library/Application Support/cliq-apk-bot/ by `sudo ./install.sh keepawake`.
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
LOG="/Library/Logs/cliq-apk-keepawake.log"

if pmset -g ps | head -n 1 | grep -q "AC Power"; then want=1; src="AC power"; else want=0; src="battery"; fi
have=$(pmset -g | awk '/SleepDisabled/ {print $2}')
have=${have:-0}

if [ "$have" != "$want" ]; then
  if pmset -a disablesleep "$want"; then
    echo "$(date '+%F %T') on $src -> disablesleep $want" >> "$LOG"
  else
    echo "$(date '+%F %T') failed to set disablesleep $want" >> "$LOG"
  fi
fi
