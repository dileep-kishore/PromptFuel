#include "CProviderLinux.h"
#include <libsecret/secret.h>
#include <string.h>

static const SecretSchema billing_schema = {
    .name = "io.github.dileep-kishore.PromptFuel.billing.v1",
    .flags = SECRET_SCHEMA_NONE,
    .attributes = { { "provider", SECRET_SCHEMA_ATTRIBUTE_STRING }, { NULL, 0 } }
};

struct deadline {
    GCancellable *cancel;
    GMutex mutex;
    GCond condition;
    gint64 until;
    gboolean done;
};

static gpointer cancel_after_deadline(gpointer data) {
    struct deadline *deadline = data;
    g_mutex_lock(&deadline->mutex);
    while (!deadline->done) {
        if (!g_cond_wait_until(&deadline->condition, &deadline->mutex, deadline->until)) {
            g_cancellable_cancel(deadline->cancel);
            break;
        }
    }
    g_mutex_unlock(&deadline->mutex);
    return NULL;
}

enum pf_secret_status pf_secret(enum pf_secret_action action, const char *provider, const char *value,
                                char **output) {
    *output = NULL;
    enum pf_secret_status status = PF_SECRET_INACCESSIBLE;
    g_autoptr(GCancellable) cancel = g_cancellable_new();
    struct deadline deadline = { .cancel = cancel, .until = g_get_monotonic_time() + 3 * G_TIME_SPAN_SECOND };
    g_mutex_init(&deadline.mutex);
    g_cond_init(&deadline.condition);
    GThread *timer = g_thread_new("promptfuel-keyring", cancel_after_deadline, &deadline);
    g_autoptr(GError) error = NULL;
    g_autoptr(SecretService) service = secret_service_get_sync(SECRET_SERVICE_OPEN_SESSION, cancel, &error);
    g_autoptr(SecretCollection) collection = NULL;
    g_autoptr(GHashTable) attributes = NULL;
    g_autoptr(SecretValue) payload = NULL;
    GList *items = NULL;
    if (!service || error) goto finish;
    collection = secret_collection_for_alias_sync(service, SECRET_COLLECTION_DEFAULT,
                                                   SECRET_COLLECTION_NONE, cancel, &error);
    if (error || !collection || secret_collection_get_locked(collection)) goto finish;
    attributes = secret_attributes_build(&billing_schema, "provider", provider, NULL);
    items = secret_collection_search_sync(collection, &billing_schema, attributes, SECRET_SEARCH_ALL, cancel, &error);
    if (error) goto finish;
    if (items && items->next) {
        status = PF_SECRET_INVALID;
        goto finish;
    }
    SecretItem *item = items ? SECRET_ITEM(items->data) : NULL;
    if (item && secret_item_get_locked(item)) goto finish;
    if (action == PF_SECRET_READ) {
        if (!item) {
            status = PF_SECRET_ABSENT;
            goto finish;
        }
        if (!secret_item_load_secret_sync(item, cancel, &error)) goto finish;
        payload = secret_item_get_secret(item);
        if (!payload) goto finish;
        gsize length;
        const char *bytes = secret_value_get(payload, &length);
        if (!bytes || length < 1 || length > 4200 || memchr(bytes, 0, length)) {
            status = PF_SECRET_INVALID;
            goto finish;
        }
        *output = g_strndup(bytes, length);
    } else if (action == PF_SECRET_WRITE) {
        if (!value) goto finish;
        payload = secret_value_new(value, -1, "text/plain");
        if (item) {
            if (!secret_item_set_secret_sync(item, payload, cancel, &error)) goto finish;
        } else {
            g_autofree char *label = g_strdup_printf("PromptFuel · %s", provider);
            g_autoptr(SecretItem) created = secret_item_create_sync(collection, &billing_schema, attributes, label,
                                               payload, SECRET_ITEM_CREATE_REPLACE, cancel, &error);
            if (!created || error) goto finish;
        }
    } else if (action == PF_SECRET_REMOVE) {
        if (item && !secret_item_delete_sync(item, cancel, &error)) goto finish;
    } else {
        goto finish;
    }
    status = PF_SECRET_OK;
finish:
    g_list_free_full(items, g_object_unref);
    g_mutex_lock(&deadline.mutex);
    deadline.done = TRUE;
    g_cond_signal(&deadline.condition);
    g_mutex_unlock(&deadline.mutex);
    g_thread_join(timer);
    g_cond_clear(&deadline.condition);
    g_mutex_clear(&deadline.mutex);
    return status;
}

void pf_secret_free(char *value) {
    if (value) {
        explicit_bzero(value, strlen(value));
        g_free(value);
    }
}
