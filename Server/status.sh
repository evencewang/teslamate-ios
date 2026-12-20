#!/bin/sh
set -eu
umask 077
exec >/dev/null 2>&1
cd /run/vehicle
rm -f status status.tmp
car=${STATUS_CAR_ID:-}
case "$car" in ''|0*|*[!0-9]*|???????????*) exit 1 ;; esac
[ "$car" -le 2147483647 ] || exit 1

prefix="teslamate/cars/$car/"
fields="state:state healthy:feedAt locked:locked windows_open:windowsOpen \
    driver_front_window_open:driverFront driver_rear_window_open:driverRear \
    passenger_front_window_open:passengerFront passenger_rear_window_open:passengerRear \
    doors_open:doorsOpen frunk_open:frunkOpen trunk_open:trunkOpen \
    is_climate_on:climateOn plugged_in:pluggedIn"
# Hex framing keeps embedded newlines and empty MQTT payloads unambiguous.
set -- -h mosquitto -q 1 -F '%U %r %t %x'
for field in $fields; do set -- "$@" -t "$prefix${field%:*}"; done
mosquitto_sub "$@" | awk -v car="$car" -v prefix="$prefix" -v fields="$fields" '
BEGIN {
    n = split(fields, pairs)
    for (i = 1; i <= n; i++) {
        split(pairs[i], pair, ":")
        name[prefix pair[1]] = pair[2]
    }
    state["61736c656570"] = "asleep"
    state["6f6e6c696e65"] = "online"
    state["73757370656e646564"] = "suspended"
    state["64726976696e67"] = "driving"
    state["6368617267696e67"] = "charging"
    state["6f66666c696e65"] = "offline"
    state["756e617661696c61626c65"] = "unavailable"
    state["7570646174696e67"] = "updating"
}
($3 in name) && $2 ~ /^[01]$/ && $1 ~ /^[1-9][0-9]*([.][0-9]+)?$/ {
    key = name[$3]
    # Live updates may interleave with the initial retained batch.
    if ($2 == 1) {
        if ((key in seen) || (lastRetained && $1 - lastRetained > 1)) {
            for (k in seen) delete seen[k]
            for (k in value) delete value[k]
        }
        lastRetained = $1
        seen[key] = 1
    }
    payload = NF == 4 ? $4 : ""
    if (key == "feedAt") {
        split($1, stamp, /[.]/)
        if ($2 == 0 && payload ~ /^74727565$/ && length(stamp[1]) <= 10) {
            # Bound tmpfs writes when TeslaMate streams frequent summaries.
            if (key in value && stamp[1] >= value[key] && stamp[1] - value[key] < 15) next
            value[key] = stamp[1]
        } else delete value[key]
    } else if (key == "state") {
        if (payload in state) value[key] = "\"" state[payload] "\""
        else delete value[key]
    } else if (payload ~ /^74727565$/) value[key] = "true"
    else if (payload ~ /^66616c7365$/) value[key] = "false"
    else delete value[key]

    printf "{\"carID\":%s", car > "status.tmp"
    for (k in value) printf ",\"%s\":%s", k, value[k] > "status.tmp"
    print "}" > "status.tmp"
    if (close("status.tmp") != 0 || system("mv -f status.tmp status") != 0) exit 1
}'
exit 1
