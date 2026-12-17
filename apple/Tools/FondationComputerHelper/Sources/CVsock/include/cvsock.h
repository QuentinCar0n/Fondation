#ifndef CVSOCK_H
#define CVSOCK_H

#include <stdint.h>

/// Guest side of the host link (bots P4): `socket(AF_VSOCK, SOCK_STREAM, 0)` then `connect` to
/// `VMADDR_CID_HOST` on `port`. In a macOS guest only stream connections started by the guest
/// exist (vsock(4)). Returns the descriptor (`FD_CLOEXEC` and `SO_NOSIGPIPE` set) or `-errno`.
int cvsock_connect_host(uint32_t port);

/// `shutdown(fd, SHUT_RDWR)`: wakes a reader blocked on a socket. Returns 0 or `-errno`
/// (`-ENOTSOCK` on a pipe).
int cvsock_shutdown(int fd);

/// Sets `SO_NOSIGPIPE` on a socket, so a write to a closed peer fails with `EPIPE` instead of
/// killing the process. Returns 0 or `-errno` (`-ENOTSOCK` on a pipe).
int cvsock_no_sigpipe(int fd);

#endif
