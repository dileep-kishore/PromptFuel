#define _GNU_SOURCE
#include "CPOSIXLinux.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static void fail_setup(int control) {
    int error = -errno;
    (void)send(control, &error, sizeof(error), MSG_NOSIGNAL);
    _exit(127);
}

// A detached grandchild is adopted here when its parent dies. Only this supervisor reaps these PIDs.
static void kill_adopted(void) {
    int fd = open("/proc/thread-self/children", O_RDONLY | O_CLOEXEC);
    if (fd == -1) return;
    char buffer[512];
    pid_t pid = 0;
    ssize_t size;
    while ((size = read(fd, buffer, sizeof(buffer))) > 0) {
        for (ssize_t i = 0; i < size; ++i) {
            if (buffer[i] >= '0' && buffer[i] <= '9') {
                pid = 10 * pid + buffer[i] - '0';
            } else {
                if (pid > 1) (void)kill(pid, SIGKILL);
                pid = 0;
            }
        }
    }
    if (pid > 1) (void)kill(pid, SIGKILL);
    close(fd);
}

static void supervise(const char *binary, char *const argv[], char *const envp[],
                      int input, int output, int errors, int control) {
    if (setpgid(0, 0) || prctl(PR_SET_CHILD_SUBREAPER, 1L) ||
        dup2(input, 0) < 0 || dup2(output, 1) < 0 || dup2(errors, 2) < 0)
        fail_setup(control);
    if (control != 3 && dup2(control, 3) < 0) fail_setup(control);
    control = 3;
    if (fcntl(control, F_SETFD, FD_CLOEXEC) || close_range(4, UINT_MAX, 0)) fail_setup(control);

    struct sigaction def = {.sa_handler = SIG_DFL};
    sigemptyset(&def.sa_mask);
    if (sigaction(SIGCHLD, &def, NULL) || sigaction(SIGPIPE, &def, NULL)) fail_setup(control);
    sigset_t watched;
    sigemptyset(&watched);
    sigaddset(&watched, SIGCHLD);
    if (sigprocmask(SIG_SETMASK, &watched, NULL)) fail_setup(control);
    int signals = signalfd(-1, &watched, SFD_CLOEXEC);
    if (signals < 0) fail_setup(control);

    pid_t leader = _Fork();
    if (leader < 0) fail_setup(control);
    if (!leader) {
        sigset_t empty;
        sigemptyset(&empty);
        if (setpgid(0, 0) || sigprocmask(SIG_SETMASK, &empty, NULL)) fail_setup(control);
        execve(binary, argv, envp);
        fail_setup(control);
    }
    (void)setpgid(leader, leader);
    close(0);
    close(1);
    close(2);
    struct pollfd events[] = {{control, POLLIN, 0}, {signals, POLLIN, 0}};
    for (;;) {
        int ready = poll(events, 2, -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || events[0].revents) break;
        if (events[1].revents) {
            struct signalfd_siginfo event;
            if (read(signals, &event, sizeof(event)) != sizeof(event)) break;
            siginfo_t info = {0};
            if (waitid(P_PID, leader, &info, WEXITED | WNOHANG | WNOWAIT)) break;
            if (info.si_pid != leader) continue;
            int status = info.si_code == CLD_EXITED ? info.si_status : 128 + info.si_status;
            if (send(control, &status, sizeof(status), MSG_NOSIGNAL) != sizeof(status)) break;
            events[1].fd = -1;
        }
    }
    // Keep the leader unreaped until this kill, so the process-group ID cannot be reused.
    kill(-leader, SIGKILL);
    for (;;) {
        kill_adopted();
        if (waitpid(-1, NULL, 0) < 0 && errno != EINTR) break;
    }
    _exit(0);
}

int pf_spawn(const char *binary, char *const argv[], char *const envp[],
             int input, int output, int errors, struct pf_process *process) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair)) return errno;
    // The host may have closed a standard descriptor. Keep the child socket clear of dup2 targets.
    int control = fcntl(pair[1], F_DUPFD_CLOEXEC, 3);
    int error = errno;
    close(pair[1]);
    if (control < 0) { close(pair[0]); return error; }

    pid_t supervisor = _Fork();
    if (supervisor == 0) {
        close(pair[0]);
        supervise(binary, argv, envp, input, output, errors, control);
    }
    error = errno;
    close(control);
    if (supervisor < 0) { close(pair[0]); return error; }
    process->supervisor = supervisor;
    process->control = pair[0];
    return 0;
}

int pf_status(int control, int *status) {
    ssize_t size = recv(control, status, sizeof(*status), MSG_DONTWAIT | MSG_PEEK);
    if (size < 0 && (errno == EAGAIN || errno == EINTR)) return 0;
    if (size != sizeof(*status) || *status < 0) return -1;
    return 1;
}

int pf_cloexec_pipe(int ends[2]) { return pipe2(ends, O_CLOEXEC); }

ssize_t pf_pipe_write(int fd, const void *bytes, size_t count) {
    // Confine SIGPIPE handling to this write, retaining signals that were pending on entry.
    sigset_t blocked, original, pending;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGPIPE);
    int error = pthread_sigmask(SIG_BLOCK, &blocked, &original);
    if (error) { errno = error; return -1; }
    sigpending(&pending);
    ssize_t result = write(fd, bytes, count);
    error = errno;
    if (result < 0 && error == EPIPE && !sigismember(&pending, SIGPIPE)) {
        struct timespec now = {0};
        while (sigtimedwait(&blocked, NULL, &now) == -1 && errno == EINTR) {}
    }
    pthread_sigmask(SIG_SETMASK, &original, NULL);
    errno = error;
    return result;
}
