#!/usr/bin/env bash

usb_bandwidth_device_names() {
    local device bus number name vendor product
    for device in "$1"/*; do
        { IFS= read -r bus <"$device/busnum" &&
            IFS= read -r number <"$device/devnum"; } 2>/dev/null || continue
        if ! { IFS= read -r name <"$device/product"; } 2>/dev/null || [[ -z "$name" ]]; then
            { IFS= read -r vendor <"$device/idVendor" &&
                IFS= read -r product <"$device/idProduct"; } 2>/dev/null || continue
            name="$vendor:$product"
        fi
        printf '%s %s %s\n' "$bus" "$number" "$name"
    done
}

usb_bandwidth_render() {
    LC_ALL=C awk -v ascii="$1" -v color="$3" '
        BEGIN {
            split("▏ ▎ ▍ ▌ ▋ ▊ ▉ █", blocks, " ")
        }
        function speed_label(rate) {
            return rate >= 1000 ? sprintf("%g Gbps", rate / 1000) : sprintf("%g Mbps", rate)
        }
        function highlight(value, code) {
            return color && code ? sprintf("%c[%dm%s%c[0m", 27, code, value, 27) : value
        }
        FILENAME != "-" {
            if ($1 == "connected")
                next
            if ($1 == "power") {
                key = ($2 + 0) SUBSEP ($3 + 0)
                sub(/^power [^ ]+ [^ ]+ /, "")
                power_modes[key] = $0
                next
            }
            key = ($1 + 0) SUBSEP ($2 + 0)
            sub(/^[^ ]+ [^ ]+ /, "")
            gsub(/[[:cntrl:]]/, " ")
            gsub(/^ +| +$/, "")
            names[key] = $0
            next
        }
        {
            if ($0 ~ /^\/:[[:space:]]+Bus[[:space:]]+[0-9]+/)
                bus = $3 + 0
            line = $0
            if ($NF ~ /^[0-9]+([.][0-9]+)?M$/) {
                rates[FNR] = $NF + 0
                if (rates[FNR] > fastest)
                    fastest = rates[FNR]
                sub(/[0-9]+([.][0-9]+)?M[[:space:]]*$/, "", line)
                name = ""
                power = ""
                if (match(line, /[[:space:]]Dev +[0-9]+,/)) {
                    device = substr(line, RSTART + 4, RLENGTH - 4) + 0
                    key = bus SUBSEP device
                    if (names[key] != "")
                        name = names[key] ", "
                    if ($0 ~ /, Class=(Hub|root_hub),/) {
                        power = power_modes[key]
                        if (power == "")
                            power = "power unknown"
                        power = " [" power "]"
                    }
                }
                speed = speed_label(rates[FNR]) power
                columns[FNR] = length(line name speed)
                if (columns[FNR] > width)
                    width = columns[FNR]
                model = tolower(name)
                name_color = model ~ /^zed([^[:alnum:]]|$)/ ? 96 : (model ~ /realsense/ ? 95 : 0)
                speed_color = 0
                if ($0 ~ /, Class=Video,/ && rates[FNR] > 0 && rates[FNR] <= 480)
                    speed_color = 93
                line = line highlight(name, name_color) highlight(speed, speed_color)
            }
            count = FNR
            lines[count] = line
        }
        END {
            if (fastest > 0)
                printf "USB link speed (full bar = %s)\n\n", speed_label(fastest)
            for (i = 1; i <= count; i++) {
                if (!(i in rates) || fastest <= 0) {
                    print lines[i]
                    continue
                }
                steps = ascii ? 20 : 160
                filled = int(steps * rates[i] / fastest + 0.5)
                if (rates[i] > 0 && filled == 0)
                    filled = 1
                printf "%s%*s  ", lines[i], width - columns[i], ""
                for (j = 0; j < 20; j++) {
                    if (ascii)
                        printf "%s", (j < filled ? "=" : ".")
                    else {
                        part = filled - 8 * j
                        printf "%s", (part >= 8 ? blocks[8] : part > 0 ? blocks[part] : "░")
                    }
                }
                print ""
            }
        }
    ' "$2" -
}

usb_bandwidth_snapshot() {
    local topology="$1" ascii="$2" color="$3" modes="$4"
    [[ -n "$topology" ]] || return 0
    usb_bandwidth_render "$ascii" <(
        usb_bandwidth_device_names /sys/bus/usb/devices
        printf '%s\n' "$modes"
    ) "$color" <<<"$topology"
}

usb_bandwidth_main() {
    local topology previous_topology="" modes="" frame header watch=0 interval=1 ascii=0 color=0 power_menu=0
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                cat <<'EOF'
Usage: codevilot usb-bandwidth [options]

Show USB device names and negotiated link speeds in the Linux port tree.

  --watch [seconds]   Refresh until Ctrl-C (default interval: 1 second)
  --watch=<seconds>   Set the refresh interval
  --ascii             Use ASCII bars
  --power             Show the USB tree with interactive port power controls
  -h, --help          Show help
EOF
                return 0
                ;;
            --watch)
                watch=1
                interval=1
                if [[ $# -gt 1 && "$2" != -* ]]; then
                    interval="$2"
                    shift
                fi
                ;;
            --watch=*)
                watch=1
                interval="${1#--watch=}"
                ;;
            --ascii)
                ascii=1
                ;;
            --power)
                power_menu=1
                ;;
            *)
                print_error "Unknown option for usb-bandwidth: $1"
                return 2
                ;;
        esac
        shift
    done
    if [[ ! "$interval" =~ ^[0-9]+([.][0-9]+)?$ || "$interval" != *[1-9]* ]]; then
        print_error "--watch interval must be a positive number of seconds."
        return 2
    fi
    if ! is_linux; then
        print_error "usb-bandwidth requires Linux."
        return 1
    fi
    if ! command -v lsusb >/dev/null 2>&1; then
        print_error "lsusb is required. Install the usbutils package (Ubuntu/Jetson: sudo apt install usbutils)."
        return 1
    fi
    if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]]; then
        color=1
    fi
    if (( power_menu )); then
        if (( watch )); then
            print_error "--power and --watch cannot be used together."
            return 2
        fi
        usb_power_menu "$ascii" "$color"
        return $?
    fi

    while true; do
        topology="$(LC_ALL=C lsusb -t)" || return $?
        if [[ "$topology" != "$previous_topology" ]]; then
            modes="$(usb_power_hub_modes)"
            previous_topology="$topology"
        fi
        frame="$(usb_bandwidth_snapshot "$topology" "$ascii" "$color" "$modes")" || return $?
        if (( watch )); then
            printf -v header '%s  (refresh every %ss, Ctrl-C to stop)' "$(date '+%F %T')" "$interval"
            frame="$header${frame:+$'\n\n'$frame}"
            if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
                # Overwrite the previous frame, clearing only leftover text.
                printf '\033[H%s\033[J\n' "${frame//$'\n'/$'\033[K\r\n'}"
            else
                printf '%s\n' "$frame"
            fi
        elif [[ -n "$frame" ]]; then
            printf '%s\n' "$frame"
        fi
        (( watch )) || return 0
        sleep "$interval" || return $?
    done
}
