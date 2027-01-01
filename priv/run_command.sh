#!/usr/bin/env bash

script_status="running"

# A temporary browser profile to delete once the program is gone. Done
# here because this script outlives the BEAM, however that exits.
profile_dir="$SURF_BOARD_PROFILE_DIR"
unset SURF_BOARD_PROFILE_DIR

remove_profile(){
    [ -n "$profile_dir" ] || return
    # The browser's helper processes outlive it briefly and can write to
    # the profile, or recreate it, so check it has stayed gone.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        rm -rf "$profile_dir"
        sleep 0.3
        [ -e "$profile_dir" ] || return
    done
}

# Start the program in the background
exec "$@" &
pid1=$!

echo "PID: $pid1"

shutdown(){
    local pid1=$1
    local pid2=$2

    if [ $script_status = "running" ]; then
        script_status="shutting down"
        wait $pid1
        ret=$?
        kill -KILL $pid2
        remove_profile
        exit $ret
    fi
}

# Silence warnings from here on
exec >/dev/null 2>&1

# Read from stdin in the background and
# kill running program when stdin closes
exec 0<&0 "$(
    while read -r; do :; done
    kill -KILL $pid1
)" &
pid2=$!

# Clean up
trap 'shutdown $pid1 $pid2' INT HUP TERM
shutdown $pid1 $pid2
