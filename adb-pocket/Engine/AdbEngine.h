// ADB client engine: connects to a device over Wi-Fi, authorizes, pairs and opens streams.
#ifndef ADB_ENGINE_H
#define ADB_ENGINE_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct ap_conn ap_conn;
typedef struct ap_stream ap_stream;

enum {
    AP_OK = 0,
    AP_ERR_NETWORK = 1,       // can't reach the device
    AP_ERR_UNAUTHORIZED = 2,  // the device refused this phone's key
    AP_ERR_PROTOCOL = 3,      // unexpected answer
    AP_ERR_PAIRING = 4,       // wrong pairing code
    AP_ERR_CLOSED = 5,
    AP_ERR_TIMEOUT = 6
};

/// Creates a new RSA key as PEM text. Free the result with ap_free.
char *ap_generate_key(void);
void ap_free(void *ptr);

/// Pairs with a device that shows a six-digit code. guid receives the device's ID.
int ap_pair(const char *host, int port, const char *code, const char *key_pem,
            const char *name, char *guid, size_t guid_size, char *err, size_t err_size);

/// Called once if the device is showing its "Allow debugging?" prompt.
typedef void (*ap_prompt_fn)(void *context);

/// Connects and authorizes. Blocks; waits up to auth_timeout_ms for the prompt.
ap_conn *ap_connect(const char *host, int port, const char *key_pem, const char *name,
                    int auth_timeout_ms, ap_prompt_fn prompt, void *context,
                    int *code, char *err, size_t err_size);
/// The device's identity banner. Valid while the connection exists.
const char *ap_banner(ap_conn *conn);
int ap_is_alive(ap_conn *conn);
/// Shuts the connection down. Blocked reads return. Streams stay valid until closed.
void ap_shutdown(ap_conn *conn);
/// Shuts down and drops the caller's reference.
void ap_release(ap_conn *conn);

/// Opens a service such as "shell:ls". Returns NULL if the device refuses it.
ap_stream *ap_open(ap_conn *conn, const char *service, int timeout_ms);
/// Reads up to size bytes. Returns the count, 0 at the end, -1 on timeout.
long ap_read(ap_stream *stream, void *buffer, size_t size, int timeout_ms);
/// Writes everything. Returns 0, or an error code.
int ap_write(ap_stream *stream, const void *data, size_t size, int timeout_ms);
/// Asks the device to end the stream. Safe from any thread; blocked reads return.
void ap_cancel(ap_stream *stream);
/// Ends the stream and frees it. No other call may be using it.
void ap_close(ap_stream *stream);

/// Copies a local file to the device. progress may be NULL and returns 0 to stop.
typedef int (*ap_progress_fn)(void *context, uint64_t sent, uint64_t total);
int ap_push(ap_conn *conn, const char *local_path, const char *remote_path,
            ap_progress_fn progress, void *context, char *err, size_t err_size);

#ifdef __cplusplus
}
#endif
#endif
