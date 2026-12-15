// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int mark(const char *path) {
    int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    return close(fd);
}

static int pause_at(const char *ready, const char *gate) {
    if (!ready || !gate) return 0;
    if (mark(ready) < 0) return -1;
    struct timespec delay = {.tv_nsec = 20000000};
    for (int attempt = 0; attempt < 600; ++attempt) {
        if (!access(gate, F_OK)) return 0;
        nanosleep(&delay, NULL);
    }
    errno = ETIMEDOUT;
    return -1;
}

static ssize_t gate_png_write(int fd, const void *bytes, size_t count) {
    static const unsigned char signature[] = {137, 80, 78, 71, 13, 10, 26, 10};
    if (count >= sizeof(signature) && !memcmp(bytes, signature, sizeof(signature)) &&
        pause_at(getenv("OTENSIX_TEST_OUTPUT_READY"), getenv("OTENSIX_TEST_OUTPUT_GATE")) < 0) return -1;
    return write(fd, bytes, count);
}

static int gate_staging_open(const char *path, int flags, ...) {
    if (!(flags & O_CREAT)) return open(path, flags);
    va_list args;
    va_start(args, flags);
    int mode = va_arg(args, int);
    va_end(args);
    const char *filename = strrchr(path, '/');
    filename = filename ? filename + 1 : path;
    if (!strncmp(filename, ".otensix-image-", sizeof(".otensix-image-") - 1) &&
        pause_at(getenv("OTENSIX_TEST_CREATE_READY"), getenv("OTENSIX_TEST_CREATE_GATE")) < 0) return -1;
    return open(path, flags, mode);
}

static size_t gate_release_log(const void *bytes, size_t size, size_t count, FILE *stream) {
    static const char message[] = "Released hf.co/image/z on chip";
    if (getenv("OTENSIX_TEST_RELEASE_READY") && memmem(bytes, size * count, message, sizeof(message) - 1)) {
        if (pause_at(getenv("OTENSIX_TEST_RELEASE_READY"), getenv("OTENSIX_TEST_RELEASE_GATE")) < 0) return 0;
    }
    return fwrite(bytes, size, count, stream);
}

static int report_reap_error(idtype_t type, id_t id, siginfo_t *info, int options) {
    int result = waitid(type, id, info, options);
    const char *marker = getenv("OTENSIX_TEST_REAP_ERROR");
    if (!result && type == P_PID && options == WEXITED && marker && !access(marker, F_OK)) {
        // Reap the real child so a test of missing status does not leave a zombie.
        if (!unlink(marker)) {
            errno = ECHILD;
            return -1;
        }
    }
    return result;
}

static int report_install_wait(int fd, int operation) {
    int result = flock(fd, operation);
    const char *marker = getenv("OTENSIX_TEST_INSTALL_WAIT");
    if (result < 0 && errno == EWOULDBLOCK && marker) {
        char path[1024];
        if (fcntl(fd, F_GETPATH, path) == 0) {
            const char *filename = strrchr(path, '/');
            if (filename && !strcmp(filename, "/.installs.lock")) mark(marker);
        }
        errno = EWOULDBLOCK;
    }
    return result;
}

#define INTERPOSE(replacement, original) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { __typeof__(&original) replace; __typeof__(&original) replacee; } \
    interpose_##original = {replacement, original}

INTERPOSE(gate_png_write, write);
INTERPOSE(gate_staging_open, open);
INTERPOSE(gate_release_log, fwrite);
INTERPOSE(report_reap_error, waitid);
INTERPOSE(report_install_wait, flock);
