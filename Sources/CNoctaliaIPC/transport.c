#define _GNU_SOURCE
#include "CNoctaliaIPC.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <sys/prctl.h>

struct pf_listener {
    int socket;
    int directory;
    int lock;
};

static int64_t now_ms(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (int64_t)time.tv_sec * 1000 + time.tv_nsec / 1000000;
}

static int wait_fd(int fd, short events, int64_t end) {
    struct pollfd p = { .fd = fd, .events = events };
    for (;;) {
        int64_t remaining = end - now_ms();
        if (remaining <= 0) return -1;
        int status = poll(&p, 1, (int)remaining);
        if (status < 0 && errno == EINTR) continue;
        return status > 0 && (p.revents & events) ? 0 : -1;
    }
}

static int private_file(int fd, mode_t type, mode_t mode) {
    struct stat st;
    return fd >= 0 && fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == type
        && st.st_uid == geteuid() && (st.st_mode & 0777) == mode
        && (type != S_IFREG || st.st_nlink == 1);
}

static int location(const char *runtime, struct sockaddr_un *address, int create) {
    if (!runtime || runtime[0] != '/') return -1;
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    int used = snprintf(address->sun_path, sizeof(address->sun_path), "%s/promptfuel/ipc", runtime);
    if (used < 0 || (size_t)used >= sizeof(address->sun_path)) return -1;
    int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    int root = open(runtime, flags);
    int dir = -1;
    if (private_file(root, S_IFDIR, 0700)) {
        if (!create || mkdirat(root, "promptfuel", 0700) == 0 || errno == EEXIST) {
            dir = openat(root, "promptfuel", flags);
            if (dir >= 0 && !private_file(dir, S_IFDIR, 0700)) { close(dir); dir = -1; }
        }
    }
    if (root >= 0) close(root);
    return dir;
}

int pf_runtime_valid(const char *runtime) {
    struct sockaddr_un address;
    int dir = location(runtime, &address, 1);
    if (dir < 0) return 0;
    close(dir);
    return 1;
}

static int stream_socket(void) {
    return socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
}

static int same_user(int fd) {
    struct ucred user;
    socklen_t size = sizeof(user);
    return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &user, &size) == 0 &&
        size == sizeof(user) && user.uid == geteuid();
}

pf_listener *pf_listen(const char *runtime) {
    struct sockaddr_un address;
    int dir = location(runtime, &address, 1);
    if (dir < 0) return NULL;
    int lock = openat(dir, "lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    int fd = -1, bound = 0;
    if (!private_file(lock, S_IFREG, 0600)) goto failure;
    // Allow the retiring helper its five-second shutdown deadline before giving up the slot.
    int64_t end = now_ms() + 5500;
    while (flock(lock, LOCK_EX | LOCK_NB) < 0) {
        if ((errno != EWOULDBLOCK && errno != EINTR) || now_ms() >= end) goto failure;
        usleep(50000);
    }
    // Only the lock owner can retire a socket left by an interrupted helper.
    struct stat stale;
    if (fstatat(dir, "ipc", &stale, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISSOCK(stale.st_mode) || stale.st_uid != geteuid() || unlinkat(dir, "ipc", 0) < 0) goto failure;
    } else if (errno != ENOENT) goto failure;
    fd = stream_socket();
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0) goto failure;
    bound = 1;
    if (fchmodat(dir, "ipc", 0600, 0) < 0 || listen(fd, 12) < 0) goto failure;
    pf_listener *server = malloc(sizeof(*server));
    if (!server) goto failure;
    *server = (pf_listener){ .socket = fd, .directory = dir, .lock = lock };
    return server;
failure:
    if (bound) unlinkat(dir, "ipc", 0);
    if (fd >= 0) close(fd);
    if (lock >= 0) close(lock);
    close(dir);
    return NULL;
}

void pf_close_listener(pf_listener *server) {
    if (!server) return;
    close(server->socket);
    unlinkat(server->directory, "ipc", 0);
    close(server->directory);
    close(server->lock);
    free(server);
}

int pf_listener_fd(const pf_listener *server) { return server->socket; }

int pf_accept_client(const pf_listener *server) {
    int fd = accept4(server->socket, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
    if (fd >= 0 && !same_user(fd)) { close(fd); return -1; }
    return fd;
}

int pf_connect(const char *runtime, int timeout_ms) {
    struct sockaddr_un address;
    int dir = location(runtime, &address, 0);
    if (dir < 0) return -1;
    struct stat node;
    int valid = fstatat(dir, "ipc", &node, AT_SYMLINK_NOFOLLOW) == 0 &&
        S_ISSOCK(node.st_mode) && node.st_uid == geteuid() && (node.st_mode & 0777) == 0600;
    close(dir);
    if (!valid) return -1;
    int fd = stream_socket();
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) < 0) {
        int error = 0;
        socklen_t length = sizeof(error);
        if (errno != EINPROGRESS || wait_fd(fd, POLLOUT, now_ms() + timeout_ms) != 0 ||
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) < 0 || error) goto failure;
    }
    if (same_user(fd)) return fd;
failure:
    close(fd); return -1;
}

static int transfer(int fd, char *bytes, size_t count, int writing, int64_t end) {
    while (count > 0) {
        if (wait_fd(fd, writing ? POLLOUT : POLLIN, end) != 0) return -1;
        ssize_t n;
        if (writing) {
            n = send(fd, bytes, count, MSG_NOSIGNAL);
        } else {
            n = recv(fd, bytes, count, 0);
        }
        if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (n <= 0) return -1;
        bytes += n;
        count -= (size_t)n;
    }
    return 0;
}

int pf_read_frame(int fd, void *bytes, size_t capacity, int timeout_ms) {
    int64_t end = now_ms() + timeout_ms;
    uint32_t header;
    if (transfer(fd, (char *)&header, sizeof(header), 0, end) < 0) return -1;
    size_t count = ntohl(header);
    if (!count || count > capacity || count > INT_MAX) return -1;
    return transfer(fd, bytes, count, 0, end) == 0 ? (int)count : -1;
}

int pf_write_frame(int fd, const void *bytes, size_t count, int timeout_ms) {
    if (count == 0 || count > PF_REPLY_LIMIT) return -1;
    uint32_t header = htonl((uint32_t)count);
    int64_t end = now_ms() + timeout_ms;
    if (transfer(fd, (char *)&header, sizeof(header), 1, end) < 0) return -1;
    return transfer(fd, (char *)bytes, count, 1, end);
}

void pf_disconnect(int fd) { close(fd); }

int pf_prepare_stream(void) {
    signal(SIGPIPE, SIG_IGN);
    pid_t owner = getppid();
    if (owner == 1 || prctl(PR_SET_PDEATHSIG, SIGTERM) < 0 || getppid() != owner) return -1;
    struct stat st;
    if (fstat(STDOUT_FILENO, &st) < 0) return -1;
    if (!S_ISFIFO(st.st_mode) && !S_ISSOCK(st.st_mode)) return 0;
    int flags = fcntl(STDOUT_FILENO, F_GETFL);
    return flags == -1 ? -1 : fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK);
}

int pf_notice(const void *bytes, size_t count) {
    if (!count || count > 512) return -1;
    ssize_t written;
    do { written = write(STDOUT_FILENO, bytes, count); } while (written < 0 && errno == EINTR);
    return written == (ssize_t)count ? 0 : -1;
}
