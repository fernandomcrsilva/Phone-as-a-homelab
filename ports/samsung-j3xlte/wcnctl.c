/* wcnctl — liga/desliga/reseta o chip WCN (marlin) via /dev/power_ctl
 * ioctls de drivers/misc/sprd_dwnload/sprd_power_ctl.c (_IO('z', 1..3)) */
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>

#define POWER_ON  _IO('z', 0x01)
#define POWER_OFF _IO('z', 0x02)
#define POWER_RST _IO('z', 0x03)

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "uso: wcnctl on|off|rst\n"); return 2; }
    int fd = open("/dev/power_ctl", O_RDWR);
    if (fd < 0) { perror("open /dev/power_ctl"); return 1; }
    unsigned long cmd;
    if      (!strcmp(argv[1], "on"))  cmd = POWER_ON;
    else if (!strcmp(argv[1], "off")) cmd = POWER_OFF;
    else if (!strcmp(argv[1], "rst")) cmd = POWER_RST;
    else { fprintf(stderr, "comando invalido\n"); close(fd); return 2; }
    int r = ioctl(fd, cmd, 0);
    if (r < 0) { perror("ioctl"); close(fd); return 1; }
    printf("wcnctl %s ok\n", argv[1]);
    close(fd);
    return 0;
}
