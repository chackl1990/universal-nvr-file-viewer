/*
 * One read-only libnfs/libsmbclient operation per process. Passwords arrive
 * over a private pipe, never in URLs or arguments. SIGALRM also bounds a
 * blocked resolver, remote library or downstream pipe. See docs/storage.md.
 */
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <libsmbclient.h>
#include <nfsc/libnfs.h>
#include <nfsc/libnfs-raw-nfs.h>

#define PATH_CAP 4096
#define CHUNK 131072
#define REPARSE_POINT 0x400

static SMBCCTX *smb;
static struct nfs_context *nfs;
static char *host, *share, *user, *password, *domain;
static char root[PATH_CAP];

// Configuration fields are NUL-delimited. Never print data from the server.
static char *field(void) {
    char *value = NULL;
    size_t capacity = 0;
    ssize_t n = getdelim(&value, &capacity, 0, stdin);
    if (n <= 0 || n > PATH_CAP || value[n - 1]) exit(2);
    return value;
}

static void authenticate(const char *server, const char *service, char *wg,
                         int nw, char *name, int nn, char *pwd, int np) {
    if (strcasecmp(server, host) || strcasecmp(service, share)) exit(3);
    if ((*domain && snprintf(wg, nw, "%s", domain) >= nw) ||
        snprintf(name, nn, "%s", user) >= nn ||
        snprintf(pwd, np, "%s", password) >= np) exit(3);
}

// Escape path components only. A percent sign in a returned name must remain
// a percent sign, never become a second separator or a decoded parent path.
static char *smb_url(const char *path) {
    static char url[PATH_CAP * 3 + 300];
    int i = snprintf(url, sizeof url, "smb://%s", host);
    if (i < 0 || (size_t)i >= sizeof url - PATH_CAP * 3) exit(2);
    for (const unsigned char *p = (const unsigned char *)path; *p; ++p) {
        if (strchr("/-_.~", *p) || (*p >= '0' && *p <= '9') ||
            (*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z')) {
            url[i++] = *p;
        } else {
            i += sprintf(url + i, "%%%02X", *p);
        }
    }
    url[i] = 0;
    return url;
}

static void connect_share(void) {
    char *protocol = field();
    host = field();
    share = field();
    char *folder = field();
    if (!strcmp(protocol, "smb")) {
        domain = field();
        user = field();
        password = field();
        smb = smbc_new_context();
        if (!smb) exit(3);
        smbc_setDebug(smb, 0);
        smbc_setOptionDebugToStderr(smb, 1);
        smbc_setOptionNoAutoAnonymousLogin(smb, *user != 0);
        smbc_setOptionUseKerberos(smb, 0);
        smbc_setOptionUseCCache(smb, 0);
        smbc_setOptionUrlEncodeReaddirEntries(smb, 0);
        smbc_setFunctionAuthData(smb, authenticate);
        smbc_setTimeout(smb, 5000);
        if (!smbc_setOptionProtocols(smb, "SMB2", "SMB3") || !smbc_init_context(smb)) exit(3);
        if (snprintf(root, PATH_CAP, "/%s%s%s", share, *folder ? "/" : "", folder) >= PATH_CAP) exit(2);
        struct stat st;
        if (smbc_getFunctionStat(smb)(smb, smb_url(root), &st) || !S_ISDIR(st.st_mode)) exit(3);
        smbc_setTimeout(smb, 30000);
    } else if (!strcmp(protocol, "nfs")) {
        nfs = nfs_init_context();
        if (!nfs || nfs_set_version(nfs, atoi(field()))) exit(3);
        nfs_set_uid(nfs, atoi(field()));
        nfs_set_gid(nfs, atoi(field()));
        nfs_set_auxiliary_gids(nfs, 0, NULL);
        nfs_set_autoreconnect(nfs, 0);
        nfs_set_dircache(nfs, 0);
        nfs_set_timeout(nfs, 5000);
        if (nfs_mount(nfs, host, share)) exit(3);
        nfs_set_timeout(nfs, 30000);
        if (snprintf(root, PATH_CAP, "/%s", folder) >= PATH_CAP) exit(2);
    } else exit(2);
}

static void join(char *dest, const char *dir, const char *name) {
    if (snprintf(dest, PATH_CAP, "%s%s%s", dir, !strcmp(dir, "/") ? "" : "/", name) >= PATH_CAP) exit(4);
}

static void verify_nfs_path(char *path, int file) {
    // Refuse symlinks in the camera folder and all components on playback.
    for (char *p = path + 1; *p;) {
        p = strchrnul(p, '/');
        char separator = *p;
        *p = 0;
        struct nfs_stat_64 st;
        if (nfs_lstat64(nfs, path, &st)) exit(4);
        if (!separator && file) {
            if (!S_ISREG(st.nfs_mode) || st.nfs_nlink != 1) exit(4);
        } else if (!S_ISDIR(st.nfs_mode)) exit(4);
        if (!separator) break;
        *p++ = separator;
    }
}

static void scan(const char *dir, int depth) {
    if (depth > 32) exit(4);
    SMBCFILE *sd = NULL;
    struct nfsdir *nd = NULL;
    if (smb) {
        sd = smbc_getFunctionOpendir(smb)(smb, smb_url(dir));
        if (!sd) exit(4);
    } else if (nfs_opendir(nfs, dir, &nd)) exit(4);

    for (;;) {
        const char *name;
        int is_dir;
        uint64_t size;
        int64_t mtime;
        if (smb) {
            errno = 0;
            const struct libsmb_file_info *e = smbc_getFunctionReaddirPlus(smb)(smb, sd);
            if (!e && errno) exit(4);
            if (!e) break;
            if (e->attrs & REPARSE_POINT) continue;
            name = e->name;
            is_dir = e->attrs & SMBC_DOS_MODE_DIRECTORY;
            size = e->size;
            mtime = e->mtime_ts.tv_sec;
        } else {
            struct nfsdirent *e = nfs_readdir(nfs, nd);
            if (!e) break;
            if (e->type != NF3DIR && e->type != NF3REG) continue;
            name = e->name;
            is_dir = e->type == NF3DIR;
            size = e->size;
            mtime = e->mtime.tv_sec;
        }
        if (!*name || *name == '.' || !strcmp(name, "@eaDir") ||
            strpbrk(name, "/\\\r\n\t") || (smb && strpbrk(name, ":*?"))) continue;
        char path[PATH_CAP];
        join(path, dir, name);
        if (is_dir) scan(path, depth + 1);
        else {
            const char *relative = path + strlen(root);
            if (*relative == '/') relative++;
            if (printf("%" PRIu64 "\t%" PRId64 "\t%s%c", size, mtime, relative, 0) < 0) exit(4);
        }
    }
    if (smb) smbc_getFunctionClosedir(smb)(smb, sd);
    else nfs_closedir(nfs, nd);
}

static void stream(void) {
    char path[PATH_CAP];
    join(path, root, field());
    int64_t offset = strtoll(field(), NULL, 10);
    int64_t left = strtoll(field(), NULL, 10);
    struct nfsfh *nf = NULL;
    SMBCFILE *sf = NULL;
    if (smb) {
        sf = smbc_getFunctionOpen(smb)(smb, smb_url(path), O_RDONLY, 0);
        struct stat st;
        if (!sf || smbc_getFunctionFstat(smb)(smb, sf, &st) ||
            !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
            smbc_getFunctionLseek(smb)(smb, sf, offset, SEEK_SET) != offset) exit(4);
    } else {
        verify_nfs_path(path, 1);
        if (nfs_open(nfs, path, O_RDONLY | O_NOFOLLOW, &nf)) exit(4);
        struct nfs_stat_64 st;
        if (nfs_fstat64(nfs, nf, &st) || !S_ISREG(st.nfs_mode) || st.nfs_nlink != 1) exit(4);
    }
    while (left > 0) {
        alarm(30);
        char buffer[CHUNK];
        size_t count = left < CHUNK ? left : CHUNK;
        ssize_t got = smb ? smbc_getFunctionRead(smb)(smb, sf, buffer, count)
                          : nfs_pread(nfs, nf, offset, count, buffer);
        if (got <= 0 || fwrite(buffer, 1, got, stdout) != (size_t)got) exit(4);
        left -= got;
        offset += got;
    }
    if (smb) smbc_getFunctionClose(smb)(smb, sf);
    else nfs_close(nfs, nf);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    alarm(5);
    connect_share();
    if (!strcmp(argv[1], "list")) {
        alarm(1800);
        if (nfs) verify_nfs_path(root, 0);
        scan(root, 0);
    } else if (!strcmp(argv[1], "read")) {
        alarm(30);
        stream();
    } else return 2;
    alarm(5);
    if (fflush(stdout)) return 4;
    if (smb) smbc_free_context(smb, 1);
    else nfs_destroy_context(nfs);
    return 0;
}
