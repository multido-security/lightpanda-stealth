// LD_PRELOAD for Lightpanda: *.test resolves to $TCP_IP, as Chrome's
// --host-resolver-rules does it. Build: cc -shared -fPIC -o resolve.so resolve.c
#define _GNU_SOURCE
#include <dlfcn.h>
#include <netdb.h>
#include <stdlib.h>
#include <string.h>

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
  static int (*real)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
  if (!real) real = dlsym(RTLD_NEXT, "getaddrinfo");
  const char *ip = getenv("TCP_IP");
  size_t n = node ? strlen(node) : 0;
  if (ip && n > 5 && strcmp(node + n - 5, ".test") == 0) node = ip;
  return real(node, service, hints, res);
}
