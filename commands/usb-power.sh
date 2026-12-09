#!/usr/bin/env bash

usb_power_hub_modes() {
    LC_ALL=C "$@" lsusb -v 2>/dev/null | usb_power_parse_hubs
}

usb_power_parse_hubs() {
    LC_ALL=C awk '
        /^Bus [0-9]+ Device [0-9]+:/ {
            bus = $2 + 0
            device = $4 + 0
            ports = 0
        }
        /Per-port power switching/ { print "power", bus, device, "per-port power" }
        /Ganged power switching/ { print "power", bus, device, "shared power" }
        /No power switching/ { print "power", bus, device, "no power switching" }
        /^[[:space:]]*Hub Port Status:/ { ports = 1 }
        ports && $1 == "Port" && $2 ~ /^[0-9]+:$/ && /(^|[[:space:]])connect([[:space:]]|$)/ {
            print "connected", bus, device, $2 + 0
        }
    '
}

usb_power_write() {
    local file="$1" value="$2"
    if (( EUID == 0 )); then
        printf '%s\n' "$value" >"$file"
    else
        printf '%s\n' "$value" | sudo -n tee "$file" >/dev/null
    fi
}

usb_power_apply() (
    local file="$1" action="$2" expected=1
    case "$action" in
        off) ;;
        on) expected=0 ;;
        restart)
            trap 'usb_power_write "$file" 0' EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM HUP
            usb_power_write "$file" 1 || return 1
            sleep 2 || return 1
            if [[ "$(<"$file")" != 1 ]]; then
                print_error "Kernel did not report the port disabled."
                return 1
            fi
            expected=0
            ;;
        *) return 2 ;;
    esac
    usb_power_write "$file" "$expected" || return 1
    if [[ "$(<"$file")" != "$expected" ]]; then
        print_error "Kernel did not report the requested final state."
        return 1
    fi
    trap - EXIT
    if (( expected )); then
        printf 'Kernel reports port disabled.\n'
    else
        printf 'Kernel reports port enabled.\n'
    fi
)

usb_power_run_native() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo -n "$@"
    fi
}

usb_power_restart_result() {
    local child="$1" old_address="$2" old_speed="$3" started="$4" expected_id="$5"
    local address speed current previous="" stable=0 sample logs path="${1##*/}" device_id progress
    for sample in {0..15}; do
        address="$(cat "$child/devnum" 2>/dev/null)" || address=""
        speed="$(cat "$child/speed" 2>/dev/null)" || speed=""
        device_id="$(cat "$child/idVendor" 2>/dev/null):$(cat "$child/idProduct" 2>/dev/null)"
        current="$address:$speed:$device_id"
        progress="waiting for USB enumeration"
        if [[ -n "$address" && "$address" != "$old_address" && "$speed" =~ ^[0-9]+([.][0-9]+)?$ &&
            "$device_id" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{4}$ &&
            ( -z "$expected_id" || "$device_id" == "$expected_id" ) ]]; then
            if [[ "$current" == "$previous" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi
            previous="$current"
            progress="$speed Mbps (device $address)"
        else
            stable=0
            previous=""
        fi
        if [[ -t 2 ]]; then
            printf '\r%-76s' "$path  $sample/15s  $progress" >&2
        fi
        [[ "$sample" == 15 ]] || sleep 1
    done
    if [[ -t 2 ]]; then
        printf '\n' >&2
    fi

    if (( stable >= 5 )); then
        if [[ -z "$old_address" ]]; then
            printf '%s detected device %s at %s Mbps.\n' "$path" "$device_id" "$speed"
        elif [[ "$old_speed" == "$speed" ]]; then
            printf '%s reconnected at %s Mbps (speed unchanged).\n' "$path" "$speed"
        else
            printf '%s reconnected at %s Mbps (previously %s Mbps).\n' "$path" "$speed" "${old_speed:-unknown}"
        fi
    elif [[ -z "$address" ]]; then
        printf '%s has no enumerated device after 15 seconds.\n' "$path"
    else
        printf '%s stable re-enumeration could not be verified after 15 seconds.\n' "$path"
    fi

    if command -v journalctl >/dev/null 2>&1 &&
        logs="$(usb_power_run_native journalctl -k --since "@$started" --no-pager -o cat 2>/dev/null)"; then
        LC_ALL=C awk -v path="$path" '
            index($0, "usb " path ":") || index($0, "usb " hub "-port" port ":") {
                if (/USB disconnect/) disconnects++
                if (/\(-71\)|[: ]-71([[:space:].,)]|$)/) protocol++
                if (/\(-32\)|[: ]-32([[:space:].,)]|$)/) stalled++
                if (/unable to enumerate USB device/) enumeration++
            }
            BEGIN { hub = path; sub(/[.][0-9]+$/, "", hub); port = substr(path, length(hub) + 2) }
            END {
                if (disconnects || protocol || stalled)
                    printf "Kernel during restart: %d disconnect(s), %d protocol error(s) (-71), %d stalled request(s) (-32).\n",
                        disconnects, protocol, stalled
                if (enumeration)
                    printf "Kernel could not enumerate the device %d time(s).\n", enumeration
            }
        ' <<<"$logs"
    fi
}

usb_power_menu() (
    local root=/sys/bus/usb/devices hub port child name model bus address state id
    local ascii="$1" color="$2" topology
    local pick key modes picked_hub picked_port picked_child child_address driver fresh location
    local temp="" native=""
    local last_result="" action_output started old_speed child_id
    local -a hubs ports children buses addresses child_addresses ids drivers
    trap 'if [[ -n "$temp" ]]; then rm -rf -- "$temp"; fi' EXIT
    local can_control=1
    if (( EUID != 0 )) && ! { command -v sudo >/dev/null 2>&1 && sudo -v </dev/tty; }; then
        can_control=0
    fi

    while true; do
        hubs=() ports=() children=() buses=() addresses=() child_addresses=() ids=() drivers=()
        if (( EUID == 0 || ! can_control )); then
            modes="$(usb_power_hub_modes)"
        else
            # Hub class descriptors often require privileged USB reads.
            modes="$(usb_power_hub_modes sudo -n)" || return 1
        fi
        topology="$(LC_ALL=C lsusb -t)" || return $?
        usb_bandwidth_snapshot "$topology" "$ascii" "$color" "$modes" || return $?
        if [[ -n "$last_result" ]]; then
            printf '\n%s\n' "$last_result"
            last_result=""
        fi
        printf '\nRestartable USB ports\n\n'
        if (( ! can_control )); then
            printf 'Root or sudo is required to change USB port power.\n'
            return 0
        fi
        for hub in "$root"/*; do
            [[ "${hub##*/}" =~ ^[0-9]+-[0-9]+([.][0-9]+)*$ ]] || continue
            [[ -r "$hub/bDeviceClass" && "$(<"$hub/bDeviceClass")" == 09 ]] || continue
            bus="$(<"$hub/busnum")" address="$(<"$hub/devnum")"
            [[ "$bus" =~ ^[0-9]+$ && "$address" =~ ^[0-9]+$ ]] || continue
            key="power $((10#$bus)) $((10#$address)) per-port power"
            [[ $'\n'"$modes"$'\n' == *$'\n'"$key"$'\n'* ]] || continue
            id="$(<"$hub/idVendor"):$(<"$hub/idProduct")"
            for port in "$hub"/*/"${hub##*/}"-port*; do
                [[ -d "$port" ]] || continue
                # A paired connector needs coordinated USB 2 and SuperSpeed control.
                [[ ! -L "$port/peer" ]] || continue
                child="$hub.${port##*port}"
                child_address="$(cat "$child/devnum" 2>/dev/null)" || child_address=""
                if [[ -z "$child_address" ]]; then
                    key="connected $((10#$bus)) $((10#$address)) ${port##*port}"
                    [[ $'\n'"$modes"$'\n' == *$'\n'"$key"$'\n'* ]] || continue
                else
                    [[ "$child_address" =~ ^[0-9]+$ ]] || continue
                fi
                if [[ -r "$port/disable" ]]; then
                    driver=sysfs
                    [[ "$(<"$port/disable")" == 0 ]] || continue
                else
                    driver=native
                    if [[ -z "$temp" ]]; then
                        temp="$(mktemp -d "${TMPDIR:-/tmp}/codevilot-usb-power.XXXXXX")" || return 1
                        if usb_power_unpack_native "$(uname -m)" >"$temp/port-power" &&
                            chmod 700 "$temp/port-power"; then
                            native="$temp/port-power"
                        fi
                    fi
                    [[ -n "$native" ]] || continue
                    state="$(usb_power_run_native "$native" "$bus" "$address" "$id" "${port##*port}" status 2>/dev/null)" || continue
                    [[ "$state" == enabled ]] || continue
                fi
                name="$(cat "$child/product" 2>/dev/null | LC_ALL=C tr -d '[:cntrl:]')"
                if [[ -z "$child_address" ]]; then
                    name="Connected, USB device not enumerated"
                fi
                model="$(cat "$hub/product" 2>/dev/null | LC_ALL=C tr -d '[:cntrl:]')"
                hubs+=("$hub") ports+=("$port") children+=("$child")
                buses+=("$bus") addresses+=("$address")
                ids+=("$id") drivers+=("$driver")
                child_addresses+=("$child_address")
                printf '  %d) %s (%s) / port %s  %s\n' "${#ports[@]}" "${model:-USB hub}" "${hub##*/}" "${port##*port}" "${name:-${child##*/}}"
            done
        done
        if (( ${#ports[@]} == 0 )); then
            printf 'No connected USB ports can be restarted from this menu.\n'
            return 0
        fi
        pick="$(read_from_tty 'Number to restart (r refreshes, 0 exits): ')" || return 1
        case "$pick" in
            0) return 0 ;;
            r|R) continue ;;
        esac
        [[ "$pick" =~ ^[1-9][0-9]{0,5}$ ]] && (( pick <= ${#ports[@]} )) || continue
        picked_hub="${hubs[pick-1]}" picked_port="${ports[pick-1]}" picked_child="${children[pick-1]}"
        bus="${buses[pick-1]}" address="${addresses[pick-1]}"
        id="${ids[pick-1]}" driver="${drivers[pick-1]}"
        child_address="${child_addresses[pick-1]}"
        if [[ ! -d "$picked_port" || -L "$picked_port/peer" ||
            "$(<"$picked_hub/busnum")" != "$bus" || "$(<"$picked_hub/devnum")" != "$address" ||
            "$(<"$picked_hub/idVendor"):$(<"$picked_hub/idProduct")" != "$id" ||
            "$(cat "$picked_child/devnum" 2>/dev/null)" != "$child_address" ]]; then
            print_error "USB topology changed. Select the port again."
            continue
        fi
        old_speed="" child_id=""
        if [[ -n "$child_address" ]]; then
            old_speed="$(cat "$picked_child/speed" 2>/dev/null)" || old_speed=""
            child_id="$(cat "$picked_child/idVendor" 2>/dev/null):$(cat "$picked_child/idProduct" 2>/dev/null)"
            if [[ ! "$child_id" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{4}$ ]]; then
                print_error "USB device identity changed. Select the port again."
                continue
            fi
        else
            printf -v location '%03d:%03d' "$((10#$bus))" "$((10#$address))"
            fresh="$(LC_ALL=C usb_power_run_native lsusb -v -s "$location" 2>/dev/null | usb_power_parse_hubs)"
            key="connected $((10#$bus)) $((10#$address)) ${picked_port##*port}"
            if [[ $'\n'"$fresh"$'\n' != *$'\n'"$key"$'\n'* || -e "$picked_child/devnum" ]]; then
                print_error "USB port connection changed. Select the port again."
                continue
            fi
        fi
        started="$(date +%s)"
        printf '\nRestarting %s port %s and waiting for the device...\n' "${picked_hub##*/}" "${picked_port##*port}"
        if [[ "$driver" == sysfs ]]; then
            if ! action_output="$(usb_power_apply "$picked_port/disable" restart 2>&1)"; then
                last_result="Port restart failed. $action_output"
            fi
        else
            if ! action_output="$(usb_power_run_native "$native" "$bus" "$address" "$id" "${picked_port##*port}" restart 2>&1)"; then
                last_result="Port restart failed. $action_output"
            fi
        fi
        last_result="${last_result:+$last_result$'\n'}$(usb_power_restart_result "$picked_child" "$child_address" "$old_speed" "$started" "$child_id")"
    done
)
