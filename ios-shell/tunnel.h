// A local port forward over SSH (libssh2 + OpenSSL ed25519), run on one thread of its own: 127.0.0.1:<local> on
// this device reaches 127.0.0.1:<remote> on the SSH server, as `ssh -N -L local:127.0.0.1:remote` would.
#pragma once
#include <stddef.h>

typedef struct tun tun;

// Called on the tunnel's thread. kind: "up" (connected), "down" (detail: why; it retries by itself),
// "hostkey-new" / "hostkey-changed" (detail: the server's "SHA256:..."; stops until tun_reconnect),
// "auth" (the server refused this key; stops until tun_reconnect).
typedef void (*tun_event)(void *ctx, const char *kind, const char *detail);

// Binds 127.0.0.1:local_port and starts the thread, idle until tun_set. NULL with errno set when the port is taken.
tun *tun_open(int local_port, int remote_port, tun_event event, void *ctx);
// What the next connection uses: fingerprint NULL means none trusted yet (the first connect reports hostkey-new).
void tun_set(tun *t, const char *host, int port, const char *user, const unsigned char seed[32], const char *fingerprint);
// Drops the session, if any, and connects again now.
void tun_reconnect(tun *t);
// Makes the listening socket anew: call it on every return to the foreground.
void tun_relisten(tun *t);

// "ssh-ed25519 AAAA... comment" for the ed25519 key of this 32-byte seed; 0 on success.
int tun_public_line(const unsigned char seed[32], const char *comment, char *out, size_t size);
