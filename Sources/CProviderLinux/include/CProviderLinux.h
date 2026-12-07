#ifndef PROMPTFUEL_PROVIDER_LINUX_H
#define PROMPTFUEL_PROVIDER_LINUX_H

#include <stddef.h>
#include <stdint.h>

enum pf_secret_status { PF_SECRET_OK, PF_SECRET_ABSENT, PF_SECRET_INACCESSIBLE, PF_SECRET_INVALID };
enum pf_secret_action { PF_SECRET_READ, PF_SECRET_WRITE, PF_SECRET_REMOVE };
enum pf_secret_status pf_secret(enum pf_secret_action action, const char *provider, const char *value,
                                char **output);
void pf_secret_free(char *value);

struct pf_http;
enum pf_http_status { PF_HTTP_OK, PF_HTTP_NETWORK, PF_HTTP_TIMEOUT, PF_HTTP_CANCELLED, PF_HTTP_LIMIT };
struct pf_http *pf_http_create(void);
void pf_http_cancel(struct pf_http *request);
int pf_http_header(struct pf_http *request, const char *header);
enum pf_http_status pf_http_send(struct pf_http *request, const char *url, const char *post_body, size_t limit);
long pf_http_code(const struct pf_http *request);
const uint8_t *pf_http_data(const struct pf_http *request, size_t *length);
const char *pf_http_retry(const struct pf_http *request);
void pf_http_free(struct pf_http *request);

#endif
