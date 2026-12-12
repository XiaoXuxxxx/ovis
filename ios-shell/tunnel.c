#include "tunnel.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <libssh2.h>
#include <openssl/evp.h>

#define MAX_CONNS 64
#define BUF 16384

typedef struct conn {
  int fd;                    // -1 once closed; the channel may still be waiting to be freed
  LIBSSH2_CHANNEL *ch;
  time_t born, asked;       // asked: when its channel was first requested
  char up[BUF], dn[BUF];     // up: local socket -> channel, dn: channel -> local socket
  size_t upn, upo, dnn, dno;
  int fd_eof, eof_sent, ch_eof, wr_shut;
} conn;

struct tun {
  int listen_fd, ctl[2], local_port, remote_port;
  tun_event event;
  void *ctx;
  pthread_mutex_t lock;      // guards the fields tun_set writes
  char host[256], user[64], fingerprint[80];
  int port, configured, halted;
  unsigned char seed[32];
  // the thread's own
  int sock;
  LIBSSH2_SESSION *sess;
  conn *conns[MAX_CONNS];
  int nconns;
  time_t next_try;
  int backoff;
};

static time_t now(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return ts.tv_sec; }

static void nonblock(int fd) { fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK); }

static void nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#else
  (void)fd;
#endif
}

static void b64(const unsigned char *in, int n, char *out) {
  int len = EVP_EncodeBlock((unsigned char *)out, in, n);
  while (len > 0 && out[len - 1] == '=') out[--len] = 0;  // OpenSSH prints fingerprints unpadded
}

static EVP_PKEY *key_of(const unsigned char seed[32]) {
  return EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL, seed, 32);
}

// The SSH wire form: string "ssh-ed25519", string pub[32].
static int public_blob(const unsigned char seed[32], unsigned char blob[51]) {
  EVP_PKEY *k = key_of(seed);
  size_t len = 32;
  int ok = k && EVP_PKEY_get_raw_public_key(k, blob + 19, &len) == 1 && len == 32;
  EVP_PKEY_free(k);
  memcpy(blob, "\0\0\0\x0bssh-ed25519\0\0\0\x20", 19);
  return ok ? 0 : -1;
}

int tun_public_line(const unsigned char seed[32], const char *comment, char *out, size_t size) {
  unsigned char blob[51];
  char text[80];
  if (public_blob(seed, blob)) return -1;
  b64(blob, sizeof blob, text);  // 51 bytes: no padding to lose
  return snprintf(out, size, "ssh-ed25519 %s %s", text, comment) < (int)size ? 0 : -1;
}

// libssh2 wraps the raw 64-byte signature itself, and frees it with the session's allocator (malloc).
static int sign(LIBSSH2_SESSION *s, unsigned char **sig, size_t *len, const unsigned char *data, size_t n, void **abstract) {
  (void)s;
  EVP_PKEY *k = key_of((const unsigned char *)*abstract);
  EVP_MD_CTX *m = EVP_MD_CTX_new();
  *len = 64;
  *sig = malloc(64);
  int ok = k && m && *sig && EVP_DigestSignInit(m, NULL, NULL, NULL, k) == 1 && EVP_DigestSign(m, *sig, len, data, n) == 1;
  EVP_MD_CTX_free(m);
  EVP_PKEY_free(k);
  if (!ok) { free(*sig); *sig = NULL; return -1; }
  return 0;
}

static void event(tun *t, const char *kind, const char *detail) { t->event(t->ctx, kind, detail); }

static int listen_on(int port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
  if (fd < 0) return -1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 32)) { int e = errno; close(fd); errno = e; return -1; }
  nonblock(fd);
  return fd;
}

// iOS may take a suspended app's listening socket back (TN2277): it is made anew on any error, and on every resume.
static void relisten(tun *t) {
  if (t->listen_fd >= 0) close(t->listen_fd);
  t->listen_fd = listen_on(t->local_port);  // -1 (port briefly busy): the loop tries again each second
}

// ---- connections

static void close_fd(conn *c) {
  if (c->fd >= 0) close(c->fd);
  c->fd = -1;
}

// A channel's free can want the network again (EAGAIN): the conn stays listed, fd closed, until it is done.
static int reap(tun *t, int i) {
  conn *c = t->conns[i];
  if (c->ch) {
    if (libssh2_channel_free(c->ch) == LIBSSH2_ERROR_EAGAIN) return 0;
    c->ch = NULL;
  }
  free(c);
  t->conns[i] = t->conns[--t->nconns];
  return 1;
}

static int session_error(int rc) {
  switch (rc) {
  case LIBSSH2_ERROR_EAGAIN: case LIBSSH2_ERROR_CHANNEL_CLOSED: case LIBSSH2_ERROR_CHANNEL_EOF_SENT:
  case LIBSSH2_ERROR_CHANNEL_FAILURE: case LIBSSH2_ERROR_CHANNEL_UNKNOWN: case LIBSSH2_ERROR_CHANNEL_WINDOW_FULL:
  case LIBSSH2_ERROR_CHANNEL_REQUEST_DENIED:
    return 0;
  default:
    return rc < 0;
  }
}

// Moves what can move without blocking. Returns <0 for a session-wide failure, else 0.
static int pump(tun *t, conn *c) {
  if (c->fd < 0) return 0;
  if (!c->ch) {
    if (!c->asked) c->asked = now();
    c->ch = libssh2_channel_direct_tcpip_ex(t->sess, "127.0.0.1", t->remote_port, "127.0.0.1", t->local_port);
    if (!c->ch) {
      int rc = libssh2_session_last_errno(t->sess);
      // a session that went quiet (the phone changed networks, the PC slept) never answers: start over
      if (rc == LIBSSH2_ERROR_EAGAIN) return now() - c->asked > 8 ? LIBSSH2_ERROR_TIMEOUT : 0;
      if (session_error(rc)) return rc;  // the session died, not this request: it waits for the reconnect
      close_fd(c);  // refused (permitopen, nothing listening there): this connection only
      return 0;
    }
  }
  for (;;) {  // local socket -> channel
    if (c->upo < c->upn) {
      ssize_t n = libssh2_channel_write(c->ch, c->up + c->upo, c->upn - c->upo);
      if (n == LIBSSH2_ERROR_EAGAIN) break;
      if (n < 0) { close_fd(c); return session_error((int)n) ? (int)n : 0; }
      c->upo += (size_t)n;
      continue;
    }
    if (c->fd_eof) {
      if (!c->eof_sent) {
        int rc = libssh2_channel_send_eof(c->ch);
        if (rc == LIBSSH2_ERROR_EAGAIN) break;
        c->eof_sent = 1;
      }
      break;
    }
    ssize_t r = read(c->fd, c->up, BUF);
    if (r > 0) { c->upn = (size_t)r; c->upo = 0; continue; }
    if (r < 0 && (errno == EAGAIN || errno == EINTR)) break;
    if (r < 0) { close_fd(c); return 0; }
    c->fd_eof = 1;
  }
  for (;;) {  // channel -> local socket
    if (c->dno < c->dnn) {
      ssize_t n = write(c->fd, c->dn + c->dno, c->dnn - c->dno);
      if (n < 0 && (errno == EAGAIN || errno == EINTR)) break;
      if (n < 0) { close_fd(c); return 0; }
      c->dno += (size_t)n;
      continue;
    }
    if (c->ch_eof) {
      if (!c->wr_shut) { shutdown(c->fd, SHUT_WR); c->wr_shut = 1; }
      break;
    }
    ssize_t n = libssh2_channel_read(c->ch, c->dn, BUF);
    if (n > 0) { c->dnn = (size_t)n; c->dno = 0; continue; }
    if (n == LIBSSH2_ERROR_EAGAIN) break;
    if (n < 0) { close_fd(c); return session_error((int)n) ? (int)n : 0; }
    if (libssh2_channel_eof(c->ch)) c->ch_eof = 1;
    else break;
  }
  if (c->eof_sent && c->wr_shut) close_fd(c);
  return 0;
}

// ---- the session

// Connections that never got a channel keep waiting (their request is still unread), to be served after a reconnect.
static void drop(tun *t) {
  for (int i = t->nconns - 1; i >= 0; i--) {
    conn *c = t->conns[i];
    if (!c->ch && c->fd >= 0) { c->asked = 0; continue; }
    close_fd(c);
    free(c);  // its channel goes with the session
    t->conns[i] = t->conns[--t->nconns];
  }
  // shut first, so the session's goodbyes below fail at once instead of waiting; closed after, so the number is not reused
  if (t->sock >= 0) shutdown(t->sock, SHUT_RDWR);
  if (t->sess) { libssh2_session_set_blocking(t->sess, 1); libssh2_session_free(t->sess); t->sess = NULL; }
  if (t->sock >= 0) { close(t->sock); t->sock = -1; }
}

static void retry_later(tun *t, const char *why) {
  drop(t);
  t->next_try = now() + t->backoff;  // the first retry at once, then 1, 2, 4, 8, 10 s apart
  t->backoff = t->backoff ? (t->backoff * 2 > 10 ? 10 : t->backoff * 2) : 1;
  event(t, "down", why);
}

static int dial(const char *host, int port, char *why, size_t size) {
  char service[8];
  struct addrinfo hints = {.ai_socktype = SOCK_STREAM}, *list, *a;
  snprintf(service, sizeof service, "%d", port);
  int rc = getaddrinfo(host, service, &hints, &list);
  if (rc) { snprintf(why, size, "%s: %s", host, gai_strerror(rc)); return -1; }
  int fd = -1;
  for (a = list; a && fd < 0; a = a->ai_next) {
    fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
    if (fd < 0) continue;
    nonblock(fd);
    int err = 0;
    socklen_t len = sizeof err;
    if (connect(fd, a->ai_addr, a->ai_addrlen) && errno != EINPROGRESS) err = errno;
    else {
      struct pollfd p = {fd, POLLOUT, 0};
      if (poll(&p, 1, 8000) != 1) err = ETIMEDOUT;
      else getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
    }
    if (err) { snprintf(why, size, "%s:%d: %s", host, port, strerror(err)); close(fd); fd = -1; }
  }
  freeaddrinfo(list);
  if (fd >= 0) {
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    nosigpipe(fd);
  }
  return fd;
}

// Blocking handshake and sign-in (bounded by timeouts), then the session turns non-blocking for the loop.
static void connect_session(tun *t) {
  char host[256], user[64], fingerprint[80], why[300];
  unsigned char seed[32];
  int port;
  pthread_mutex_lock(&t->lock);
  memcpy(host, t->host, sizeof host); memcpy(user, t->user, sizeof user);
  memcpy(fingerprint, t->fingerprint, sizeof fingerprint); memcpy(seed, t->seed, sizeof seed);
  port = t->port;
  pthread_mutex_unlock(&t->lock);

  t->sock = dial(host, port, why, sizeof why);
  if (t->sock < 0) { retry_later(t, why); return; }
  t->sess = libssh2_session_init();
  libssh2_session_set_timeout(t->sess, 10000);
  // the ed25519 host key first, so the fingerprint matches what `ssh-keygen -lf` prints for it on the PC
  libssh2_session_method_pref(t->sess, LIBSSH2_METHOD_HOSTKEY, "ssh-ed25519,rsa-sha2-512,rsa-sha2-256");
  if (libssh2_session_handshake(t->sess, t->sock)) {
    char *msg;
    libssh2_session_last_error(t->sess, &msg, NULL, 0);
    snprintf(why, sizeof why, "SSH handshake: %s", msg);
    retry_later(t, why);
    return;
  }
  const char *hash = libssh2_hostkey_hash(t->sess, LIBSSH2_HOSTKEY_HASH_SHA256);
  char seen[80] = "SHA256:";
  b64((const unsigned char *)hash, 32, seen + 7);
  if (strcmp(seen, fingerprint)) {
    drop(t);
    t->halted = 1;
    event(t, fingerprint[0] ? "hostkey-changed" : "hostkey-new", seen);
    return;
  }
  unsigned char blob[51];
  void *abstract = seed;
  if (public_blob(seed, blob) ||
      libssh2_userauth_publickey(t->sess, user, blob, sizeof blob, sign, &abstract)) {
    int rc = libssh2_session_last_errno(t->sess);
    if (rc == LIBSSH2_ERROR_AUTHENTICATION_FAILED || rc == LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED || rc == 0) {
      drop(t);
      t->halted = 1;
      event(t, "auth", NULL);
    } else {
      char *msg;
      libssh2_session_last_error(t->sess, &msg, NULL, 0);
      snprintf(why, sizeof why, "SSH sign-in: %s", msg);
      retry_later(t, why);
    }
    return;
  }
  libssh2_keepalive_config(t->sess, 0, 15);  // no reply wanted: nothing would read it while no page is open
  libssh2_session_set_blocking(t->sess, 0);
  nonblock(t->sock);
  t->backoff = 0;
  event(t, "up", NULL);
}

// Returns -1 when the listener itself failed.
static int accept_all(tun *t) {
  for (;;) {
    int fd = accept(t->listen_fd, NULL, NULL);
    if (fd < 0 && (errno == EINTR || errno == ECONNABORTED)) continue;
    if (fd < 0) return errno == EAGAIN || errno == EWOULDBLOCK || errno == EMFILE || errno == ENFILE ? 0 : -1;
    if (t->nconns == MAX_CONNS) { close(fd); continue; }
    nonblock(fd);
    nosigpipe(fd);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    conn *c = calloc(1, sizeof *c);
    if (!c) { close(fd); continue; }
    c->fd = fd;
    c->born = now();
    t->conns[t->nconns++] = c;
  }
}

static void *run(void *arg) {
  tun *t = arg;
  for (;;) {
    pthread_mutex_lock(&t->lock);
    int ready = t->configured && !t->halted;
    pthread_mutex_unlock(&t->lock);
    if (t->listen_fd < 0) relisten(t);
    if (!t->sess && ready && now() >= t->next_try) connect_session(t);

    struct pollfd p[MAX_CONNS + 3];
    int n = 0, timeout = 1000;
    p[n++] = (struct pollfd){t->ctl[0], POLLIN, 0};
    p[n++] = (struct pollfd){t->listen_fd, POLLIN, 0};
    int ssh_at = -1;
    if (t->sess) {
      int dir = libssh2_session_block_directions(t->sess), want_in = dir & LIBSSH2_SESSION_BLOCK_INBOUND;
      for (int i = 0; i < t->nconns; i++) {
        conn *c = t->conns[i];
        if (c->fd >= 0 && c->ch && !c->ch_eof && c->dno >= c->dnn) want_in = 1;  // a channel that can take data
      }
      short ev = (short)((want_in ? POLLIN : 0) | (dir & LIBSSH2_SESSION_BLOCK_OUTBOUND ? POLLOUT : 0));
      ssh_at = n;
      p[n++] = (struct pollfd){t->sock, ev, 0};
      int next = 15;
      if (libssh2_keepalive_send(t->sess, &next)) {
        retry_later(t, "the connection to the PC was lost");
        continue;
      }
      timeout = next * 1000;
    } else if (ready) {
      time_t wait = t->next_try - now();
      timeout = wait > 0 ? (int)wait * 1000 : 0;
    } else {
      timeout = -1;
    }
    if ((t->listen_fd < 0 || (!t->sess && t->nconns)) && (timeout < 0 || timeout > 1000)) timeout = 1000;  // relisten, time out waiting conns
    for (int i = 0; i < t->nconns; i++) {
      conn *c = t->conns[i];
      short ev = 0;
      if (c->fd >= 0 && t->sess) {
        if (!c->fd_eof && c->upo >= c->upn) ev |= POLLIN;
        if (c->dno < c->dnn) ev |= POLLOUT;
      }
      p[n++] = (struct pollfd){ev ? c->fd : -1, ev, 0};  // a socket the peer closed would report POLLHUP on every pass
    }
    poll(p, (nfds_t)n, timeout);

    if (p[0].revents & POLLIN) {
      char cmd[16];
      ssize_t got = read(t->ctl[0], cmd, sizeof cmd);
      int reconnect = 0;
      for (ssize_t i = 0; i < got; i++) {
        if (cmd[i] == 'l') relisten(t);
        if (cmd[i] == 'r') reconnect = 1;
      }
      if (reconnect) {
        drop(t);
        t->backoff = 0;
        t->next_try = 0;
      }
      if (got > 0) continue;  // the poll results are stale now
    }
    if (p[1].revents & (POLLERR | POLLHUP | POLLNVAL)) relisten(t);
    else if ((p[1].revents & POLLIN) && accept_all(t) < 0) relisten(t);
    if (ssh_at >= 0 && (p[ssh_at].revents & (POLLERR | POLLHUP | POLLNVAL))) {
      retry_later(t, "the connection to the PC was lost");
      continue;
    }
    if (t->sess) {
      for (int i = 0; i < t->nconns; i++) {
        int rc = pump(t, t->conns[i]);
        if (rc < 0) {
          char *msg;
          libssh2_session_last_error(t->sess, &msg, NULL, 0);
          char why[300];
          snprintf(why, sizeof why, "the connection to the PC was lost (%s)", msg);
          retry_later(t, why);
          break;
        }
      }
      for (int i = t->nconns - 1; t->sess && i >= 0; i--)
        if (t->conns[i]->fd < 0) reap(t, i);
    } else {
      time_t cut = now() - 15;  // the page gives up on its own before long; this frees the slots
      for (int i = t->nconns - 1; i >= 0; i--)
        if (t->conns[i]->born < cut) { close_fd(t->conns[i]); reap(t, i); }
    }
  }
  return NULL;
}

tun *tun_open(int local_port, int remote_port, tun_event ev, void *ctx) {
  signal(SIGPIPE, SIG_IGN);  // a socket closed under a write must not end the app
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, (void (*)(void))libssh2_init);
  int fd = listen_on(local_port);
  if (fd < 0) return NULL;
  tun *t = calloc(1, sizeof *t);
  if (!t || pipe(t->ctl)) { close(fd); free(t); return NULL; }
  nonblock(t->ctl[0]);
  t->listen_fd = fd;
  t->sock = -1;
  t->local_port = local_port;
  t->remote_port = remote_port;
  t->event = ev;
  t->ctx = ctx;
  pthread_mutex_init(&t->lock, NULL);
  pthread_t th;
  pthread_create(&th, NULL, run, t);
  pthread_detach(th);
  return t;
}

void tun_set(tun *t, const char *host, int port, const char *user, const unsigned char seed[32], const char *fingerprint) {
  pthread_mutex_lock(&t->lock);
  snprintf(t->host, sizeof t->host, "%s", host);
  snprintf(t->user, sizeof t->user, "%s", user);
  snprintf(t->fingerprint, sizeof t->fingerprint, "%s", fingerprint ? fingerprint : "");
  memcpy(t->seed, seed, 32);
  t->port = port;
  t->configured = 1;
  t->halted = 0;
  pthread_mutex_unlock(&t->lock);
}

void tun_reconnect(tun *t) {
  pthread_mutex_lock(&t->lock);
  t->halted = 0;
  pthread_mutex_unlock(&t->lock);
  (void)!write(t->ctl[1], "r", 1);
}

void tun_relisten(tun *t) { (void)!write(t->ctl[1], "l", 1); }
