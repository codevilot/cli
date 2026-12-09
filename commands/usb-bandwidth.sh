#!/usr/bin/env bash

usb_bandwidth_render() {
    LC_ALL=C awk '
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
                bars = int(20 * rates[i] / fastest + 0.5)
                if (rates[i] > 0 && bars == 0)
                    bars = 1
                printf "%-*s  |", width, lines[i]
                for (j = 1; j <= 20; j++)
                    printf "%s", (j <= bars ? "#" : ".")
                print "|"
            }
        }
    '
}

usb_bandwidth_main() {
    local topology
    case "${1:-}" in
        -h|--help)
            printf 'Usage: codevilot usb-bandwidth\n\n'
            printf 'Show the USB port tree and visualize negotiated link speeds on Linux.\n'
            return 0
            ;;
    esac

    if (( $# > 0 )); then
        print_error "Unknown option for usb-bandwidth: $1"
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

    topology="$(LC_ALL=C lsusb -t)" || return $?
    [[ -n "$topology" ]] || return 0
    usb_bandwidth_render <<<"$topology"
}
