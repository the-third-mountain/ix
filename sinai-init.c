#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <linux/magic.h>
#include <net/if.h>
#include <net/route.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/vfs.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define CODEX "/bin/codex"
#define SOCKET "/run/codex.sock"
#define ENDPOINT "unix://" SOCKET

static void fail(const char *operation)
{
    perror(operation);
    exit(EXIT_FAILURE);
}

static void mount_proc(void)
{
    struct statfs fs;

    if (statfs("/proc", &fs) == 0 && fs.f_type == PROC_SUPER_MAGIC)
        return;
    if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) < 0)
        fail("sinai: mount /proc");
}

static void init_devices(void)
{
    if (access("/dev/null", R_OK | W_OK) < 0 &&
        mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, "mode=0755") < 0)
        fail("sinai: mount /dev");

    for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; fd++) {
        if (fcntl(fd, F_GETFD) >= 0)
            continue;
        int console = open("/dev/console", O_RDWR | O_NOCTTY);
        if (console < 0)
            fail("sinai: open boot console");
        if (console != fd) {
            if (dup2(console, fd) < 0)
                fail("sinai: attach boot console");
            close(console);
        }
    }
}

static bool kernel_flag(const char *flag)
{
    FILE *cmdline = fopen("/proc/cmdline", "r");
    char word[256];
    bool enabled = false;

    if (!cmdline)
        return false;
    while (fscanf(cmdline, "%255s", word) == 1) {
        if (strcmp(word, flag) == 0) {
            enabled = true;
            break;
        }
    }
    fclose(cmdline);
    return enabled;
}

static void set_ipv4(struct sockaddr *address, const char *value)
{
    struct sockaddr_in *ipv4 = (struct sockaddr_in *)address;

    ipv4->sin_family = AF_INET;
    inet_pton(AF_INET, value, &ipv4->sin_addr);
}

static void init_qemu_network(void)
{
    int module = open("/lib/e1000.ko", O_RDONLY | O_CLOEXEC);
    if (module >= 0) {
        if (syscall(SYS_finit_module, module, "", 0) < 0 && errno != EEXIST)
            fail("sinai: load e1000");
        close(module);
    }

    struct if_nameindex *interfaces = if_nameindex();
    if (!interfaces)
        fail("sinai: list network interfaces");
    struct if_nameindex *nic = interfaces;
    while (nic->if_index && strcmp(nic->if_name, "lo") == 0)
        nic++;
    if (!nic->if_index) {
        fprintf(stderr, "sinai: QEMU network interface missing\n");
        exit(EXIT_FAILURE);
    }

    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        fail("sinai: open network control socket");
    struct ifreq link = {0};
    snprintf(link.ifr_name, sizeof(link.ifr_name), "%s", nic->if_name);
    if (ioctl(fd, SIOCGIFFLAGS, &link) < 0)
        fail("sinai: get interface flags");
    link.ifr_flags |= IFF_UP;
    if (ioctl(fd, SIOCSIFFLAGS, &link) < 0)
        fail("sinai: raise interface");
    set_ipv4(&link.ifr_addr, "10.0.2.15");
    if (ioctl(fd, SIOCSIFADDR, &link) < 0)
        fail("sinai: set IP address");
    set_ipv4(&link.ifr_netmask, "255.255.255.0");
    if (ioctl(fd, SIOCSIFNETMASK, &link) < 0)
        fail("sinai: set netmask");

    struct rtentry route = {.rt_flags = RTF_UP | RTF_GATEWAY, .rt_dev = nic->if_name};
    set_ipv4(&route.rt_dst, "0.0.0.0");
    set_ipv4(&route.rt_genmask, "0.0.0.0");
    set_ipv4(&route.rt_gateway, "10.0.2.2");
    if (ioctl(fd, SIOCADDRT, &route) < 0)
        fail("sinai: set default route");
    close(fd);
    if_freenameindex(interfaces);

    FILE *dns = fopen("/etc/resolv.conf", "w");
    if (!dns || fputs("nameserver 10.0.2.3\n", dns) == EOF || fclose(dns) == EOF)
        fail("sinai: set DNS resolver");
}

static unsigned int read_id(const char *value)
{
    char *end;
    errno = 0;
    unsigned long id = strtoul(value, &end, 10);
    if (value == end || *end || errno || id >= (unsigned int)-1) {
        fprintf(stderr, "sinai: invalid IX_UID or IX_GID\n");
        exit(EXIT_FAILURE);
    }
    return (unsigned int)id;
}

static void set_identity(void)
{
    const char *uid = getenv("IX_UID");
    const char *gid = getenv("IX_GID");

    if (!uid && !gid)
        return;
    if (!uid || !gid) {
        fprintf(stderr, "sinai: set both IX_UID and IX_GID\n");
        exit(EXIT_FAILURE);
    }
    if (setgroups(0, NULL) < 0 || setgid(read_id(gid)) < 0 || setuid(read_id(uid)) < 0)
        fail("sinai: configure service identity");
}

static void lock_service(bool direct)
{
    /* Direct mode keeps this lock in the app server after exec. */
    int fd = open("/run/sinai.lock", O_CREAT | O_RDWR | O_NOFOLLOW |
                  (direct ? 0 : O_CLOEXEC), 0600);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) < 0)
        fail("sinai: lock the Codex service");

    struct stat endpoint;
    if (lstat(SOCKET, &endpoint) == 0) {
        if ((!S_ISSOCK(endpoint.st_mode) && !S_ISLNK(endpoint.st_mode)) ||
            endpoint.st_uid != geteuid()) {
            fprintf(stderr, "sinai: unexpected file at %s\n", SOCKET);
            exit(EXIT_FAILURE);
        }
        if (unlink(SOCKET) < 0)
            fail("sinai: clear stale Codex socket");
    } else if (errno != ENOENT) {
        fail("sinai: check Codex socket");
    }
}

static void run_server(void)
{
    execl(CODEX, CODEX, "app-server", "--listen", ENDPOINT, "--disable", "code_mode_host",
          "--disable", "shell_tool", "--disable", "shell_snapshot", (char *)NULL);
    fail("sinai: exec Codex app server");
}

static void run_client(bool serial)
{
    if (serial) {
        if (setsid() < 0)
            fail("sinai: create console session");
        int tty = open("/dev/ttyS0", O_RDWR);
        if (tty < 0 || ioctl(tty, TIOCSCTTY, 0) < 0)
            fail("sinai: open serial console");
        for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; fd++) {
            if (dup2(tty, fd) < 0)
                fail("sinai: attach serial console");
        }
        if (tty > STDERR_FILENO)
            close(tty);
    }

    struct winsize size = {0};
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 && (!size.ws_row || !size.ws_col)) {
        size.ws_row = 30;
        size.ws_col = 100;
        ioctl(STDIN_FILENO, TIOCSWINSZ, &size);
    }

    const struct timespec pause = {.tv_nsec = 200 * 1000 * 1000};
    struct stat endpoint;
    for (int attempt = 0; attempt < 150; attempt++) {
        if (stat(SOCKET, &endpoint) == 0 && S_ISSOCK(endpoint.st_mode)) {
            execl(CODEX, CODEX, "--remote", ENDPOINT, "-C", "/home", "--disable",
                  "code_mode_host", "--disable", "shell_tool", "--disable", "shell_snapshot",
                  (char *)NULL);
            fail("sinai: exec Codex console");
        }
        nanosleep(&pause, NULL);
    }
    fprintf(stderr, "sinai: Codex app server socket did not appear\n");
    exit(EXIT_FAILURE);
}

static void supervise(bool console, bool serial)
{
    sigset_t signals, inherited;
    sigemptyset(&signals);
    sigaddset(&signals, SIGCHLD);
    sigaddset(&signals, SIGINT);
    sigaddset(&signals, SIGTERM);
    if (sigprocmask(SIG_BLOCK, &signals, &inherited) < 0)
        fail("sinai: block service signals");

    pid_t server = fork();
    if (server < 0)
        fail("sinai: fork Codex app server");
    if (server == 0) {
        sigprocmask(SIG_SETMASK, &inherited, NULL);
        run_server();
    }

    pid_t client = -1;
    if (console) {
        client = fork();
        if (client < 0)
            fail("sinai: fork Codex console");
        if (client == 0) {
            sigprocmask(SIG_SETMASK, &inherited, NULL);
            run_client(serial);
        }
    }

    for (;;) {
        int signal = sigwaitinfo(&signals, NULL);
        if (signal < 0)
            continue;
        if (signal == SIGINT || signal == SIGTERM) {
            kill(server, signal);
            if (client > 0)
                kill(client, signal);
        }

        int status;
        pid_t child;
        while ((child = waitpid(-1, &status, WNOHANG)) > 0) {
            if (child == server) {
                if (WIFEXITED(status))
                    fprintf(stderr, "sinai: Codex app server exited with status %d\n",
                            WEXITSTATUS(status));
                else if (WIFSIGNALED(status))
                    fprintf(stderr, "sinai: Codex app server died from signal %d\n",
                            WTERMSIG(status));
                exit(EXIT_FAILURE);
            }
            if (child == client) {
                fputs("sinai: Codex console closed; app server stays online\n", stderr);
                client = -1;
            }
        }
    }
}

int main(int argc, char **argv)
{
    bool direct = false;
    bool console = false;

    if (getpid() != 1) {
        fprintf(stderr, "sinai: /etc/init must run as PID 1\n");
        return EXIT_FAILURE;
    }
    if (argc == 2 && strcmp(argv[1], "--exec") == 0)
        direct = true;
    else if (argc == 2 && strcmp(argv[1], "--console") == 0)
        console = true;
    else if (argc != 1 && !(argc == 2 && strcmp(argv[1], "--daemon-only") == 0)) {
        fprintf(stderr, "usage: /etc/init [--exec|--console|--daemon-only]\n");
        return EXIT_FAILURE;
    }

    mount_proc();
    direct = direct || (argc == 1 && kernel_flag("sinai.exec=1"));
    bool serial = argc == 1 && kernel_flag("sinai.console=1");
    init_devices();
    if (argc == 1 && kernel_flag("sinai.qemu=1"))
        init_qemu_network();

    if (setenv("HOME", "/home", 1) < 0 || setenv("CODEX_HOME", "/home/.codex", 1) < 0 ||
        setenv("PATH", "/bin", 1) < 0 ||
        setenv("SSL_CERT_FILE", "/etc/ca-certificates.crt", 1) < 0)
        fail("sinai: set environment");
    const char *term = getenv("TERM");
    if ((!term || strcmp(term, "dumb") == 0) && setenv("TERM", "xterm", 1) < 0)
        fail("sinai: set terminal type");
    set_identity();
    umask(077);
    if (mkdir("/home/.codex", 0700) < 0 && errno != EEXIST)
        fail("sinai: create Codex home");
    lock_service(direct);
    if (direct) {
        fprintf(stderr, "sinai: exec Codex app server as PID 1 at %s\n", ENDPOINT);
        run_server();
    }
    fprintf(stderr, "sinai: PID 1 starting the Codex app server at %s\n", ENDPOINT);
    supervise(console || serial, serial);
    return EXIT_FAILURE;
}
