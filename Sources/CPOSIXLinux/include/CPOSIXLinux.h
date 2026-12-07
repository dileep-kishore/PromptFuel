#ifndef PF_POSIX_LINUX_H
#define PF_POSIX_LINUX_H

#include <sys/types.h>

struct pf_process {
    pid_t supervisor;
    int control;
};

int pf_spawn(const char *binary, char *const argv[], char *const envp[],
             int input, int output, int errors, struct pf_process *process);
int pf_status(int control, int *status);
int pf_cloexec_pipe(int ends[2]);
ssize_t pf_pipe_write(int descriptor, const void *bytes, size_t count);

#endif
