// Linux harness for tunnel.c (see README): tunnel-test <seedfile> <host> <port> <user> <local> <remote>
// Prints the public key line, trusts the first host key it is shown (as the app's prompt would after a tap), and
// logs every event.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include "tunnel.h"

// SIGUSR1: shut the tunnel's listening socket from outside, as iOS may while the app is suspended.
static void shut_listener(int port) {
  for (int fd = 3; fd < 256; fd++) {
    struct sockaddr_in a; socklen_t len = sizeof a; int listening = 0; socklen_t l2 = sizeof listening;
    if (getsockname(fd, (struct sockaddr *)&a, &len) || a.sin_family != AF_INET || ntohs(a.sin_port) != port) continue;
    if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &listening, &l2) || !listening) continue;
    shutdown(fd, SHUT_RDWR);
    fprintf(stderr, "test: shut listening fd %d\n", fd);
  }
}

static tun *t;
static unsigned char seed[32];
static char *host, *user;
static int port;

static void ev(void *ctx, const char *kind, const char *detail) {
  (void)ctx;
  fprintf(stderr, "event %s %s\n", kind, detail ? detail : "");
  if (!strcmp(kind, "hostkey-new")) { tun_set(t, host, port, user, seed, detail); tun_reconnect(t); }
}

int main(int argc, char **argv) {
  if (argc != 7) { fprintf(stderr, "usage: %s seedfile host port user local remote\n", argv[0]); return 2; }
  int fd = open(argv[1], O_RDONLY);
  if (fd < 0 || read(fd, seed, 32) != 32) {
    int r = open("/dev/urandom", O_RDONLY);
    if (r < 0 || read(r, seed, 32) != 32) return 1;
    int w = open(argv[1], O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (w < 0 || write(w, seed, 32) != 32) return 1;
  }
  char line[200];
  if (tun_public_line(seed, "tunnel-test", line, sizeof line)) return 1;
  printf("%s\n", line);
  fflush(stdout);
  host = argv[2]; port = atoi(argv[3]); user = argv[4];
  sigset_t usr1;  // blocked before the tunnel's thread starts, so only sigwait below takes it
  sigemptyset(&usr1);
  sigaddset(&usr1, SIGUSR1);
  pthread_sigmask(SIG_BLOCK, &usr1, NULL);
  t = tun_open(atoi(argv[5]), atoi(argv[6]), ev, NULL);
  if (!t) { perror("tun_open"); return 1; }
  tun_set(t, host, port, user, seed, NULL);
  tun_reconnect(t);
  for (int sig;;) if (!sigwait(&usr1, &sig)) shut_listener(atoi(argv[5]));
}
