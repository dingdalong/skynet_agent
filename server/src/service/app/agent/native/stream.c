/* Linux fd operations used by the standalone Lua project processes. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <lauxlib.h>
#include <poll.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;
static void stop(int signo) { (void)signo; stopping = 1; }

static int failed(lua_State *L, const char *op) {
    return luaL_error(L, "%s: %s", op, strerror(errno));
}
static int fdarg(lua_State *L) { return luaL_checkinteger(L, 1); }

static int unix_socket(lua_State *L, int listener) {
    size_t len;
    const char *path = luaL_checklstring(L, 1, &len);
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    luaL_argcheck(L, len > 0 && len < sizeof(addr.sun_path) && strlen(path) == len, 1, "invalid socket path");
    memcpy(addr.sun_path, path, len);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return failed(L, "socket");
    if (listener) {
        struct stat st;
        if (lstat(path, &st) == 0 && S_ISSOCK(st.st_mode)) unlink(path);
        mode_t mask = umask(0177);
        int rc = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
        umask(mask);
        if (rc < 0 || chown(path, 65532, 65532) < 0 || listen(fd, 64) < 0) goto error;
    } else if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        goto error;
    }
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0) goto error;
    lua_pushinteger(L, fd);
    return 1;
error:
    { int err = errno; close(fd); errno = err; }
    return failed(L, "unix socket");
}
static int listen_fd(lua_State *L) { return unix_socket(L, 1); }
static int connect_fd(lua_State *L) { return unix_socket(L, 0); }
static int accept_fd(lua_State *L) {
    int fd = accept4(fdarg(L), NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
    if (fd < 0) {
        if (errno == EAGAIN || errno == EINTR) return 0;
        return failed(L, "accept");
    }
    lua_pushinteger(L, fd);
    return 1;
}
static int poll_fds(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    int count = luaL_len(L, 1), timeout = luaL_checkinteger(L, 2);
    struct pollfd *fds = lua_newuserdatauv(L, sizeof(*fds) * count, 0);
    for (int i = 0; i < count; ++i) {
        lua_geti(L, 1, i + 1);
        fds[i] = (struct pollfd){.fd = luaL_checkinteger(L, -1), .events = POLLIN};
        lua_pop(L, 1);
    }
    if (poll(fds, count, timeout) < 0 && errno != EINTR) return failed(L, "poll");
    lua_newtable(L);
    int n = 0;
    for (int i = 0; i < count; ++i) {
        if (fds[i].revents) {
            lua_pushinteger(L, fds[i].fd);
            lua_seti(L, -2, ++n);
        }
    }
    return 1;
}
static int read_fd(lua_State *L) {
    char buf[32768];
    int fd = fdarg(L);
    lua_Integer size = luaL_optinteger(L, 2, sizeof(buf));
    luaL_argcheck(L, size > 0, 2, "invalid read size");
    ssize_t n = read(fd, buf, size < (lua_Integer)sizeof(buf) ? (size_t)size : sizeof(buf));
    if (n < 0) {
        if (errno == EAGAIN || errno == EINTR) return 0;
        if (errno != EIO) return failed(L, "read");
        n = 0; /* closed PTY */
    }
    lua_pushlstring(L, buf, n);
    return 1;
}
static int write_fd(lua_State *L) {
    size_t size;
    int fd = fdarg(L);
    const char *data = luaL_checklstring(L, 2, &size);
    while (size) {
        ssize_t n = write(fd, data, size);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == EAGAIN) {
            struct pollfd out = {.fd = fd, .events = POLLOUT};
            if (poll(&out, 1, 30000) > 0) continue;
            return luaL_error(L, "write timeout");
        }
        if (n <= 0) return failed(L, "write");
        size -= n;
        data += n;
    }
    return 0;
}
static int close_fd(lua_State *L) { close(fdarg(L)); return 0; }
static int half_close(lua_State *L) { shutdown(fdarg(L), SHUT_WR); return 0; }
static int raw_tty(lua_State *L) {
    int fd = fdarg(L);
    struct termios t;
    if (tcgetattr(fd, &t) < 0) return failed(L, "tcgetattr");
    cfmakeraw(&t);
    if (tcsetattr(fd, TCSANOW, &t) < 0) return failed(L, "tcsetattr");
    return 0;
}
static int now(lua_State *L) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    lua_pushnumber(L, ts.tv_sec + ts.tv_nsec / 1e9);
    return 1;
}
static int fork_handler(lua_State *L) {
    pid_t pid = fork();
    if (pid < 0) return failed(L, "fork");
    if (!pid) signal(SIGTERM, SIG_DFL);
    lua_pushinteger(L, pid);
    return 1;
}
static int finished(lua_State *L) {
    pid_t pid = waitpid(-1, NULL, WNOHANG);
    if (pid <= 0) return 0;
    lua_pushinteger(L, pid);
    return 1;
}
static int on_term(lua_State *L) { (void)L; signal(SIGTERM, stop); return 0; }
static int is_stopping(lua_State *L) { lua_pushboolean(L, stopping); return 1; }

int luaopen_project_stream(lua_State *L) {
    signal(SIGPIPE, SIG_IGN);
    const luaL_Reg ops[] = {
        {"listen", listen_fd}, {"connect", connect_fd}, {"accept", accept_fd}, {"poll", poll_fds},
        {"read", read_fd}, {"write", write_fd}, {"close", close_fd}, {"shutdown_write", half_close},
        {"raw", raw_tty}, {"now", now}, {"fork", fork_handler}, {"finished", finished},
        {"on_term", on_term}, {"stopping", is_stopping}, {NULL, NULL}
    };
    luaL_newlib(L, ops);
    return 1;
}
