#!/bin/sh
set -eu
script="$(cd "$(dirname "$0")" && pwd)/status.sh"
tmp=$(mktemp -d /tmp/drive-status.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

# Run the unmodified subscriber against a mock in a disposable directory.
mosquitto_sub() {
    touch attempted
    [ ! -e status ] || exit 1
    [ "$1 $2 $3 $4 $5 $6" = "-h mosquitto -q 1 -F %U %r %t %x" ] || exit 1
    shift 6
    for topic in state healthy locked windows_open driver_front_window_open driver_rear_window_open \
        passenger_front_window_open passenger_rear_window_open doors_open frunk_open trunk_open is_climate_on plugged_in
    do
        [ "$1 $2" = "-t teslamate/cars/$STATUS_CAR_ID/$topic" ] || exit 1
        shift 2
    done
    [ "$#" = 0 ] || exit 1
    cat
}

run() {
    echo stale > status
    if (cd() { [ "$1" = /run/vehicle ] || exit 1; }; . "$script"); then
        echo "Unexpected success after subscriber exit" >&2
        exit 1
    fi
    [ ! -e status.tmp ]
}

for STATUS_CAR_ID in "" 0 01 -1 + 1/# 2147483648 10000000000; do
    run </dev/null
    [ ! -e attempted ] && [ ! -e status ] || exit 1
done

STATUS_CAR_ID=42
p=teslamate/cars/42
yes=74727565
no=66616c7365
run <<EOF
1731000010.123456789 1 $p/state 73757370656e646564
1731000010.123456789 1 $p/locked $no
1731000010.123456789 1 $p/windows_open $yes
1731000010.123456789 1 $p/driver_front_window_open $yes
1731000010.123456789 1 $p/healthy $yes
1731000010.123456789 0 teslamate/cars/43/locked $yes
1731000010.123456789 0 $p/unexpected $yes
EOF
grep -q '"state":"suspended"' status
grep -q '"locked":false' status
grep -q '"windowsOpen":true' status
grep -q '"driverFront":true' status
if grep -qE 'feedAt|unexpected' status; then exit 1; fi

run <<EOF
1731000010.0 1 $p/locked $yes
1731000011.0 0 $p/healthy $yes
1731000012.0 0 $p/locked
1731000013.0 0 $p/healthy $yes
1731000015.0 0 $p/state 61736c6565700a
1731000016.0 0 $p/windows_open ${no}0a
EOF
grep -q '"feedAt":1731000011' status
if grep -qE 'locked|state|windowsOpen' status; then exit 1; fi

run <<EOF
1731000010.0 1 $p/locked $yes
1731000010.1 0 $p/healthy $yes
1731000010.2 1 $p/windows_open $no
EOF
grep -q '"locked":true' status
grep -q '"feedAt":1731000010' status
grep -q '"windowsOpen":false' status

for last in "0 $p/healthy $no" "0 $p/healthy" "1 $p/locked $no"; do
    run <<EOF
1731000010.0 1 $p/locked $yes
1731000011.0 0 $p/healthy $yes
1731000012.0 $last
EOF
    grep -q '"carID":42' status
    if grep -q feedAt status; then exit 1; fi
done
echo "Synthetic vehicle status checks passed"
