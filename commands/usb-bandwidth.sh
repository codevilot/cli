#!/usr/bin/env bash

usb_bandwidth_render() {
    LC_ALL=C awk -v ascii="$1" '
        BEGIN {
            split("▏ ▎ ▍ ▌ ▋ ▊ ▉ █", blocks, " ")
        }
        {
            lines[NR] = $0
            if ($NF ~ /^[0-9]+([.][0-9]+)?M$/) {
                rates[NR] = $NF + 0
                if (rates[NR] > fastest)
                    fastest = rates[NR]
                if (length($0) > width)
                    width = length($0)
            }
        }
        END {
            if (fastest > 0)
                printf "USB link speed (full bar = %g Mbps)\n\n", fastest
            for (i = 1; i <= NR; i++) {
                if (!(i in rates) || fastest <= 0) {
                    print lines[i]
                    continue
                }
                steps = ascii ? 20 : 160
                filled = int(steps * rates[i] / fastest + 0.5)
                if (rates[i] > 0 && filled == 0)
                    filled = 1
                printf "%-*s  ", width, lines[i]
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
    '
}

usb_bandwidth_main() {
    local topology watch=0 interval=1 ascii=0
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                cat <<'EOF'
Usage: codevilot usb-bandwidth [options]

Show the USB port tree and negotiated link speeds once on Linux.

  --watch [seconds]   Refresh until Ctrl-C (default interval: 1 second)
  --watch=<seconds>   Set the refresh interval
  --ascii             Use ASCII bars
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

    while true; do
        topology="$(LC_ALL=C lsusb -t)" || return $?
        if (( watch )); then
            if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
                printf '\033[H\033[2J'
            fi
            printf '%s  (refresh every %ss, Ctrl-C to stop)\n\n' "$(date '+%F %T')" "$interval"
        fi
        if [[ -n "$topology" ]]; then
            usb_bandwidth_render "$ascii" <<<"$topology" || return $?
        fi
        (( watch )) || return 0
        sleep "$interval" || return $?
    done
}
