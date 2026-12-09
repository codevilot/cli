#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <linux/usb/ch9.h>
#include <linux/usbdevice_fs.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

static int request(int fd, unsigned char type, unsigned char code,
                   unsigned short value, unsigned short port,
                   void *data, unsigned short size)
{
    struct usbdevfs_ctrltransfer message = {type, code, value, port, size, 1500, data};
    return ioctl(fd, USBDEVFS_CONTROL, &message);
}

static int port_power(int fd, int port, int mask)
{
    unsigned char status[4];
    if (request(fd, 0xa3, USB_REQ_GET_STATUS, 0, port, status, sizeof status) != sizeof status)
        return -1;
    return !!((status[0] | status[1] << 8) & mask);
}

static int set_power(int fd, int port, int on)
{
    const int power_feature = 8;
    return request(fd, 0x23, on ? USB_REQ_SET_FEATURE : USB_REQ_CLEAR_FEATURE,
                   power_feature, port, NULL, 0);
}

int main(int argc, char **argv)
{
    if (argc != 6)
        return 2;
    int bus = atoi(argv[1]), address = atoi(argv[2]), port = atoi(argv[4]);
    if (bus < 1 || bus > 999 || address < 2 || address > 127 || port < 1 || port > 255)
        return 2;
    const char *action = argv[5];
    int restart = !strcmp(action, "restart");
    int on = !strcmp(action, "on");
    int status = !strcmp(action, "status");
    if (!restart && !on && !status && strcmp(action, "off"))
        return 2;

    char path[32], id[10];
    snprintf(path, sizeof path, "/dev/bus/usb/%03d/%03d", bus, address);
    int fd = open(path, O_RDWR | O_NOFOLLOW);
    if (fd < 0) {
        perror(path);
        return 1;
    }
    unsigned char device[18], hub[12];
    if (read(fd, device, sizeof device) != sizeof device || device[4] != USB_CLASS_HUB) {
        fputs("Target is no longer a USB hub.\n", stderr);
        return 1;
    }
    snprintf(id, sizeof id, "%02x%02x:%02x%02x", device[9], device[8], device[11], device[10]);
    if (strcmp(id, argv[3])) {
        fputs("USB hub identity changed.\n", stderr);
        return 1;
    }
    int superspeed = device[3] >= 3;
    int descriptor = superspeed ? 0x2a : 0x29;
    int mask = superspeed ? 0x0200 : 0x0100;
    int length = request(fd, 0xa0, USB_REQ_GET_DESCRIPTOR, descriptor << 8, 0, hub, sizeof hub);
    if (length < 0) {
        perror("Read USB hub descriptor");
        return 1;
    }
    if (length < 5 || hub[1] != descriptor || port > hub[2] || (hub[3] & 3) != 1) {
        fputs("Hub does not report individual power switching for the selected port.\n", stderr);
        return 1;
    }
    int before = port_power(fd, port, mask);
    if (before < 0) {
        fputs("Could not read the USB port power state.\n", stderr);
        return 1;
    }
    if (status) {
        puts(before ? "enabled" : "disabled");
        return 0;
    }

    sigset_t interrupted;
    sigemptyset(&interrupted);
    sigaddset(&interrupted, SIGINT);
    sigaddset(&interrupted, SIGTERM);
    sigaddset(&interrupted, SIGHUP);
    if (sigprocmask(SIG_BLOCK, &interrupted, NULL) != 0)
        return 1;
    int change = set_power(fd, port, on);
    if (restart) {
        sleep(2);
        int off_state = port_power(fd, port, mask);
        int attempts = 3;
        while ((change = set_power(fd, port, 1)) < 0 && --attempts)
            sleep(1);
        if (change >= 0 && off_state != 0) {
            fputs("Port was turned back on, but its off state could not be verified.\n", stderr);
            return 1;
        }
    }
    if (change < 0) {
        perror(restart ? "Restore USB port power" : "Set USB port power");
        return 1;
    }
    if (port_power(fd, port, mask) != (on || restart)) {
        fputs("Hub did not report the requested final state.\n", stderr);
        return 1;
    }
    puts(on || restart ? "Hub reports port power on." : "Hub reports port power off.");
    return 0;
}
