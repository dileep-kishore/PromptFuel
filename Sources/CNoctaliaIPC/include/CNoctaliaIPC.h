#ifndef PROMPTFUEL_NOCTALIA_IPC_H
#define PROMPTFUEL_NOCTALIA_IPC_H

#include <stdint.h>
#include <stddef.h>

enum { PF_REQUEST_LIMIT = 2048, PF_REPLY_LIMIT = 131071 };

typedef struct pf_listener pf_listener;
int pf_runtime_valid(const char *runtime);
pf_listener *pf_listen(const char *runtime);
int pf_listener_fd(const pf_listener *server);
int pf_accept_client(const pf_listener *server);
void pf_close_listener(pf_listener *server);
int pf_connect(const char *runtime, int timeout_ms);
int pf_read_frame(int fd, void *bytes, size_t capacity, int timeout_ms);
int pf_write_frame(int fd, const void *bytes, size_t count, int timeout_ms);
void pf_disconnect(int fd);
int pf_prepare_stream(void);
int pf_notice(const void *bytes, size_t count);

#endif
