#!/usr/bin/env bash

usb_power_hub_modes() {
    LC_ALL=C "$@" lsusb -v 2>/dev/null | LC_ALL=C awk '
        /^Bus [0-9]+ Device [0-9]+:/ {
            bus = $2 + 0
            device = $4 + 0
        }
        /Per-port power switching/ { print "power", bus, device, "per-port power" }
        /Ganged power switching/ { print "power", bus, device, "shared power" }
        /No power switching/ { print "power", bus, device, "no power switching" }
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

usb_power_menu() (
    local root=/sys/bus/usb/devices hub port child name model bus address state id
    local ascii="$1" color="$2" topology
    local pick action key modes picked_hub picked_port picked_child label child_address driver
    local temp="" native=""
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
        printf '\nUSB port power\n\n'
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
                if [[ -r "$port/disable" ]]; then
                    driver=sysfs
                    case "$(<"$port/disable")" in
                        0) state=enabled ;;
                        1) state=disabled ;;
                        *) continue ;;
                    esac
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
                fi
                child="$hub.${port##*port}"
                name="$(cat "$child/product" 2>/dev/null | LC_ALL=C tr -d '[:cntrl:]')"
                model="$(cat "$hub/product" 2>/dev/null | LC_ALL=C tr -d '[:cntrl:]')"
                hubs+=("$hub") ports+=("$port") children+=("$child")
                buses+=("$bus") addresses+=("$address")
                ids+=("$id") drivers+=("$driver")
                child_addresses+=("$(cat "$child/devnum" 2>/dev/null)")
                printf '  %d) %s (%s) / port %s [%s]  %s\n' "${#ports[@]}" "${model:-USB hub}" "${hub##*/}" "${port##*port}" "$state" "${name:-no device}"
            done
        done
        if (( ${#ports[@]} == 0 )); then
            printf 'No independently switchable hub ports found.\n'
            return 0
        fi
        pick="$(read_from_tty 'Port number (r refreshes, 0 exits): ')" || return 1
        case "$pick" in
            0) return 0 ;;
            r|R) continue ;;
        esac
        [[ "$pick" =~ ^[1-9][0-9]{0,5}$ ]] && (( pick <= ${#ports[@]} )) || continue
        picked_hub="${hubs[pick-1]}" picked_port="${ports[pick-1]}" picked_child="${children[pick-1]}"
        bus="${buses[pick-1]}" address="${addresses[pick-1]}"
        id="${ids[pick-1]}" driver="${drivers[pick-1]}"
        child_address="${child_addresses[pick-1]}"
        label="$(cat "$picked_child/product" 2>/dev/null | LC_ALL=C tr -d '[:cntrl:]')"
        printf '\n%s port %s (%s)\n' "${picked_hub##*/}" "${picked_port##*port}" "${label:-empty or powered off}"
        action="$(read_from_tty '1) Restart   2) Off   3) On   0) Back: ')" || return 1
        case "$action" in
            1) action=restart ;;
            2) action=off ;;
            3) action=on ;;
            *) continue ;;
        esac
        confirm "Apply $action to ${picked_hub##*/} port ${picked_port##*port} and anything connected to it?" || continue
        if [[ ! -d "$picked_port" || -L "$picked_port/peer" ||
            "$(<"$picked_hub/busnum")" != "$bus" || "$(<"$picked_hub/devnum")" != "$address" ||
            "$(<"$picked_hub/idVendor"):$(<"$picked_hub/idProduct")" != "$id" ||
            "$(cat "$picked_child/devnum" 2>/dev/null)" != "$child_address" ]]; then
            print_error "USB topology changed. Select the port again."
            continue
        fi
        if [[ "$driver" == sysfs ]]; then
            usb_power_apply "$picked_port/disable" "$action" || print_error "USB port power operation failed."
        else
            usb_power_run_native "$native" "$bus" "$address" "$id" "${picked_port##*port}" "$action" ||
                print_error "USB port power operation failed."
        fi
    done
)
