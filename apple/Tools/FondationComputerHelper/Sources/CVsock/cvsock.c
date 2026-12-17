#include "cvsock.h"

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/vsock.h>
#include <unistd.h>

int cvsock_no_sigpipe(int fd) {
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
        return -errno;
    }
    return 0;
}

int cvsock_shutdown(int fd) {
    if (shutdown(fd, SHUT_RDWR) < 0) {
        return -errno;
    }
    return 0;
}

int cvsock_connect_host(uint32_t port) {
    int fd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (fd < 0) {
        return -errno;
    }
    /* macOS has no SOCK_CLOEXEC: set FD_CLOEXEC at once, so no child process inherits the
       host link. */
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        int err = errno;
        close(fd);
        return -err;
    }
    struct sockaddr_vm addr;
    memset(&addr, 0, sizeof(addr));
    addr.svm_len = sizeof(addr);
    addr.svm_family = AF_VSOCK;
    addr.svm_port = port;
    addr.svm_cid = VMADDR_CID_HOST;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        int err = errno;
        close(fd);
        return -err;
    }
    (void)cvsock_no_sigpipe(fd);
    return fd;
}
