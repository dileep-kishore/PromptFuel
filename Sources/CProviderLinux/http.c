#include "CProviderLinux.h"
#include <curl/curl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

struct pf_http {
    CURL *curl;
    struct curl_slist *headers;
    atomic_bool cancelled;
    uint8_t *bytes;
    size_t length, capacity, limit;
    long status;
    int oversized;
    char retry[160];
};

struct pf_http *pf_http_create(void) {
    struct pf_http *request = calloc(1, sizeof(*request));
    if (!request) return NULL;
    request->curl = curl_easy_init();
    if (!request->curl) {
        free(request);
        return NULL;
    }
    atomic_init(&request->cancelled, 0);
    return request;
}

void pf_http_cancel(struct pf_http *request) {
    atomic_store(&request->cancelled, 1);
}

static int cancelled(void *context, curl_off_t total_in, curl_off_t in, curl_off_t total_out, curl_off_t out) {
    (void)total_in; (void)in; (void)total_out; (void)out;
    return atomic_load(&((struct pf_http *)context)->cancelled);
}

static size_t receive_body(char *data, size_t width, size_t count, void *context) {
    struct pf_http *request = context;
    size_t length = width * count;
    if (request->status != 200) return 0;
    if (length > request->limit - request->length) {
        request->oversized = 1;
        return 0;
    }
    size_t needed = length + request->length;
    if (needed > request->capacity) {
        size_t capacity = needed + needed / 2;
        if (capacity > request->limit) capacity = request->limit;
        uint8_t *bytes = realloc(request->bytes, capacity);
        if (!bytes) return 0;
        request->bytes = bytes;
        request->capacity = capacity;
    }
    if (length) memcpy(request->bytes + request->length, data, length);
    request->length = needed;
    return length;
}

static size_t receive_header(char *data, size_t width, size_t count, void *context) {
    struct pf_http *request = context;
    size_t length = width * count;
    if (length > 5 && !strncmp(data, "HTTP/", 5)) {
        const char *space = memchr(data, ' ', length);
        if (space && (data + length - space) >= 4 &&
            space[1] >= '1' && space[1] <= '5' && space[2] >= '0' && space[2] <= '9' &&
            space[3] >= '0' && space[3] <= '9') {
            request->status = (space[1] - '0') * 100 + (space[2] - '0') * 10 + (space[3] - '0');
            request->retry[0] = 0;
        }
    } else if (length >= 12 && !strncasecmp(data, "Retry-After:", 12)) {
        data += 12;
        length -= 12;
        while (length && (*data == ' ' || *data == '\t')) { ++data; --length; }
        while (length && (data[length - 1] == '\r' || data[length - 1] == '\n')) --length;
        if (length < sizeof(request->retry)) {
            memcpy(request->retry, data, length);
            request->retry[length] = 0;
        }
    }
    return width * count;
}

int pf_http_header(struct pf_http *request, const char *header) {
    if (strpbrk(header, "\r\n")) return 0;
    struct curl_slist *headers = curl_slist_append(request->headers, header);
    if (!headers) return 0;
    request->headers = headers;
    return 1;
}

enum pf_http_status pf_http_send(struct pf_http *request, const char *url, const char *post_body, size_t limit) {
    request->limit = limit;
    CURL *curl = request->curl;
    #define SET_OPTION(option, value) if (curl_easy_setopt(curl, option, value) != CURLE_OK) return PF_HTTP_NETWORK
    SET_OPTION(CURLOPT_URL, url);
    SET_OPTION(CURLOPT_PROTOCOLS_STR, "https");
    SET_OPTION(CURLOPT_FOLLOWLOCATION, 0L);
    SET_OPTION(CURLOPT_NOSIGNAL, 1L);
    SET_OPTION(CURLOPT_CONNECTTIMEOUT_MS, 8000L);
    SET_OPTION(CURLOPT_TIMEOUT_MS, 12000L);
    SET_OPTION(CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)limit);
    SET_OPTION(CURLOPT_HTTPHEADER, request->headers);
    SET_OPTION(CURLOPT_WRITEFUNCTION, receive_body);
    SET_OPTION(CURLOPT_WRITEDATA, request);
    SET_OPTION(CURLOPT_HEADERFUNCTION, receive_header);
    SET_OPTION(CURLOPT_HEADERDATA, request);
    SET_OPTION(CURLOPT_NOPROGRESS, 0L);
    SET_OPTION(CURLOPT_XFERINFOFUNCTION, cancelled);
    SET_OPTION(CURLOPT_XFERINFODATA, request);
    if (post_body) { SET_OPTION(CURLOPT_POSTFIELDS, post_body); }
    #undef SET_OPTION
    CURLcode code = curl_easy_perform(curl);
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &request->status);
    if (atomic_load(&request->cancelled)) return PF_HTTP_CANCELLED;
    if (request->oversized || (code == CURLE_FILESIZE_EXCEEDED && request->status == 200)) return PF_HTTP_LIMIT;
    if (code == CURLE_OPERATION_TIMEDOUT) return PF_HTTP_TIMEOUT;
    if ((code == CURLE_WRITE_ERROR || code == CURLE_FILESIZE_EXCEEDED) &&
        request->status >= 200 && request->status != 200) return PF_HTTP_OK;
    return code == CURLE_OK ? PF_HTTP_OK : PF_HTTP_NETWORK;
}

long pf_http_code(const struct pf_http *request) { return request->status; }
const uint8_t *pf_http_data(const struct pf_http *request, size_t *length) {
    *length = request->length;
    return request->bytes;
}
const char *pf_http_retry(const struct pf_http *request) { return request->retry; }

void pf_http_free(struct pf_http *request) {
    if (!request) return;
    curl_easy_cleanup(request->curl);
    curl_slist_free_all(request->headers);
    free(request->bytes);
    free(request);
}
