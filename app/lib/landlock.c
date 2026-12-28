/* One domain per service. Readers and encoders inherit the web domain and
 * install a second, narrower ruleset before executing native code. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/landlock.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

#define READ LANDLOCK_ACCESS_FS_READ_FILE
#define TREE (READ | LANDLOCK_ACCESS_FS_READ_DIR)
#define RUN (READ | LANDLOCK_ACCESS_FS_EXECUTE)
#define WRITE (LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_TRUNCATE)
#define STORE (TREE | WRITE | LANDLOCK_ACCESS_FS_MAKE_REG | LANDLOCK_ACCESS_FS_MAKE_DIR | \
               LANDLOCK_ACCESS_FS_REMOVE_FILE | LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REFER)

static _Noreturn void fail(const char *operation) {
    fprintf(stderr, "Landlock: %s: %s\n", operation, strerror(errno));
    exit(125);
}

static int abi_version(void) {
    int abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (abi >= 0) return abi;
    if (errno == ENOSYS || errno == EOPNOTSUPP) return 0;
    fail("ABI query failed");
}

static void close_inherited(void) {
    if (!close_range(3, UINT_MAX, 0)) return;
    if (errno != ENOSYS) fail("close inherited descriptors");
    // Older kernels in explicit compatibility mode may predate close_range.
    long limit = sysconf(_SC_OPEN_MAX);
    if (limit < 0 || limit > INT_MAX) fail("query descriptor limit");
    for (int fd = 3; fd < limit; ++fd) close(fd);
}

static void allow(int rules, const char *path, uint64_t access, bool optional) {
    int fd = open(path, O_PATH | O_CLOEXEC);
    if (fd < 0 && optional && errno == ENOENT) return;
    if (fd < 0) fail(path);
    struct landlock_path_beneath_attr rule = {
        .allowed_access = access, .parent_fd = fd
    };
    if (syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_PATH_BENEATH, &rule, 0) < 0)
        fail(path);
    close(fd);
}

static void local_source(int rules) {
    const char *path = getenv("NVR_LOCAL_ROOT");
    if (!path || !*path) return;
    // This optional test fixture must never grant the web service a parent
    // of a protected volume or an alias of a system directory.
    const char *blocked[] = {"/tls", "/backups", "/keys", "/config", "/data",
                             "/proc", "/sys", "/dev", "/etc", "/run"};
    char actual[PATH_MAX];
    if (!realpath(path, actual)) fail("local test source");
    if (strcmp(path, actual) || !strcmp(actual, "/")) goto invalid;
    for (size_t i = 0; i < sizeof blocked / sizeof *blocked; ++i) {
        size_t len = strlen(blocked[i]);
        if (!strncmp(actual, blocked[i], len) && (!actual[len] || actual[len] == '/'))
            goto invalid;
    }
    allow(rules, path, TREE, false);
    return;
invalid:
    errno = EINVAL;
    fail("unsafe NVR_LOCAL_ROOT");
}

static void restrict_process(int abi, bool web, bool proxy, bool media, bool reader) {
    struct landlock_ruleset_attr attr = {
        // Handle every filesystem access through TRUNCATE (ABI 3) and
        // device ioctls where available (ABI 5).
        .handled_access_fs = (LANDLOCK_ACCESS_FS_TRUNCATE << 1) - 1
    };
    if (abi >= 5) attr.handled_access_fs |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
    if (media && abi >= 4)
        attr.handled_access_net = LANDLOCK_ACCESS_NET_CONNECT_TCP | LANDLOCK_ACCESS_NET_BIND_TCP;
    if (abi >= 6 && (media || reader))
        attr.scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL;
    int rules = syscall(SYS_landlock_create_ruleset, &attr, sizeof attr, 0);
    if (rules < 0) fail("create ruleset");

    // The dynamic linker also needs EXECUTE. Resolve its actual name on
    // this architecture without granting execution to the entire library tree.
    Dl_info loader;
    if (!dladdr((void *)getauxval(AT_BASE), &loader)) {
        errno = ENOEXEC;
        fail("locate ELF interpreter");
    }
    allow(rules, loader.dli_fname, RUN, false);
    allow(rules, "/usr/lib", TREE, false);
    allow(rules, "/etc/ld.so.cache", READ, true);
    allow(rules, "/dev/null", READ | WRITE, false);
    allow(rules, "/dev/urandom", READ, false);
    allow(rules, "/usr/share/locale", TREE, true);
    if (!media) {
        const char *runtime[] = {"/etc/hosts", "/etc/resolv.conf", "/etc/nsswitch.conf",
                                 "/etc/passwd", "/etc/group", "/etc/services", "/etc/localtime",
                                 "/etc/gai.conf", "/etc/host.conf", NULL};
        for (size_t i = 0; runtime[i]; ++i) allow(rules, runtime[i], READ, true);
        allow(rules, "/usr/share/zoneinfo", TREE, false);
    }
    if (web || proxy) {
        allow(rules, "/etc/ssl/certs", TREE, true);
        allow(rules, "/usr/share/ca-certificates", TREE, true);
    }
    if (web) {
        allow(rules, "/app", TREE, false);
        allow(rules, "/usr/bin/ruby", RUN, false);
        allow(rules, "/app/bin/landlock", RUN, false);
        allow(rules, "/app/bin/healthcheck", RUN, true);
        allow(rules, "/usr/share/rubygems-integration", TREE, true);
        allow(rules, "/etc/ssl/openssl.cnf", READ, true);
        allow(rules, "/data", STORE, false);
        allow(rules, "/config", STORE, false);
        allow(rules, "/keys", TREE, false);
        allow(rules, "/tmp", STORE | LANDLOCK_ACCESS_FS_MAKE_SOCK, false);
        allow(rules, "/proc/self/status", READ, false);
        allow(rules, "/proc/self/io", READ, false);
        local_source(rules);
    }
    if (proxy) {
        allow(rules, "/usr/bin/caddy", RUN, false);
        allow(rules, "/app/Caddyfile", READ, false);
        allow(rules, "/tls", STORE, false);
    }
    if (web || media) {
        allow(rules, "/usr/bin/timeout", RUN, false);
        allow(rules, "/usr/bin/ffmpeg", RUN, false);
    }
    if (web || reader) {
        allow(rules, "/app/lib/storage/reader", RUN, false);
        allow(rules, "/usr/share/samba", TREE, true);
        allow(rules, "/etc/samba/smb.conf", READ, true);
    }
    if (syscall(SYS_landlock_restrict_self, rules, 0) < 0) fail("restrict process");
    close(rules);
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--abi")) {
        printf("%d\n", abi_version());
        return 0;
    }
    bool web = argc >= 3 && !strcmp(argv[1], "web");
    bool proxy = argc >= 3 && !strcmp(argv[1], "proxy");
    bool media = argc >= 3 && !strcmp(argv[1], "media");
    bool reader = argc >= 3 && !strcmp(argv[1], "reader");
    if (!(web || proxy || media || reader)) {
        fputs("Usage: landlock --abi | landlock {web|proxy|media|reader} COMMAND [args...]\n", stderr);
        return 125;
    }
    const char *mode = getenv("NVR_LANDLOCK");
    bool automatic = mode && !strcmp(mode, "auto");
    if (mode && !automatic && strcmp(mode, "required")) {
        fputs("Landlock: NVR_LANDLOCK must be required or auto.\n", stderr);
        return 125;
    }
    int abi = abi_version();
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) fail("set no_new_privs");
    close_inherited();
    if (abi >= 3) {
        restrict_process(abi, web, proxy, media, reader);
    } else {
        fprintf(stderr, "Landlock ABI 3 or newer required (detected %d). %s\n", abi,
                automatic ? "WARNING: auto mode is running without Landlock." : "Refusing to start.");
        if (!automatic) return 125;
    }
    if (web) {
        char active[16];
        snprintf(active, sizeof active, "%d", abi >= 3 ? abi : 0);
        if (setenv("NVR_LANDLOCK_ABI", active, 1)) fail("report active ABI");
    }
    execvp(argv[2], &argv[2]);
    fail("execute command");
}
