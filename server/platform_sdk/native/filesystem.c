#include "agent_runtime.h"
#include <errno.h>
#include <fcntl.h>
#include <lauxlib.h>
#include <lua.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define READER_MT "skynet.agent_filesystem.reader"
#define MAX_STREAM_READ_BYTES (4 * 1024 * 1024)

typedef struct {
    int fd;
    uint64_t size;
} file_reader;

static const char *errno_code_name(int err) {
    switch (err) {
    case ENOENT:
        return "ENOENT";
    case EEXIST:
        return "EEXIST";
    case ENOTEMPTY:
        return "ENOTEMPTY";
    case ELOOP:
        return "ELOOP";
    case ENOTDIR:
        return "ENOTDIR";
    case EISDIR:
        return "EISDIR";
    case EINVAL:
        return "EINVAL";
    case EACCES:
    case EPERM:
        return "EACCES";
    case ENOSPC:
        return "ENOSPC";
    default:
        return "EIO";
    }
}

static int push_errno_error(lua_State *L, int err) {
    lua_pushnil(L);
    lua_pushstring(L, strerror(err));
    lua_pushstring(L, errno_code_name(err));
    return 3;
}

static int reader_size(lua_State *L) {
    file_reader *reader = luaL_checkudata(L, 1, READER_MT);
    lua_pushinteger(L, (lua_Integer)reader->size);
    return 1;
}

static int reader_close(lua_State *L) {
    file_reader *reader = luaL_checkudata(L, 1, READER_MT);
    if (reader->fd >= 0) {
        close(reader->fd);
        reader->fd = -1;
    }
    return 0;
}

static int reader_read(lua_State *L) {
    file_reader *reader = luaL_checkudata(L, 1, READER_MT);
    lua_Integer want = luaL_optinteger(L, 2, 262144);
    luaL_argcheck(L, want > 0 && want <= MAX_STREAM_READ_BYTES, 2, "invalid read size");
    if (reader->fd < 0)
        return push_errno_error(L, EBADF);
    luaL_Buffer buf;
    char *dst = luaL_buffinitsize(L, &buf, (size_t)want);
    size_t got = 0;
    while (got < (size_t)want) {
        ssize_t n = read(reader->fd, dst + got, (size_t)want - got);
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0)
            return push_errno_error(L, errno);
        if (n == 0)
            break;
        got += (size_t)n;
    }
    if (got == 0) {
        lua_pushnil(L);
        return 1;
    }
    luaL_pushresultsize(&buf, got);
    return 1;
}

static int open_read(lua_State *L) {
    const char *root = luaL_checkstring(L, 1);
    const char *rel_path = luaL_checkstring(L, 2);
    uint64_t size = 0;
    int fd = ar_open_read_in_root(root, rel_path, &size);
    if (fd < 0)
        return push_errno_error(L, errno);
    file_reader *reader = lua_newuserdatauv(L, sizeof(file_reader), 0);
    reader->fd = fd;
    reader->size = size;
    luaL_setmetatable(L, READER_MT);
    return 1;
}

static int commit_file(lua_State *L) {
    const char *tmp_path = luaL_checkstring(L, 1);
    const char *root = luaL_checkstring(L, 2);
    const char *rel_dir = luaL_checkstring(L, 3);
    const char *filename = luaL_checkstring(L, 4);
    int create_only = 0;
    if (lua_istable(L, 5)) {
        lua_getfield(L, 5, "create_only");
        create_only = lua_toboolean(L, -1);
        lua_pop(L, 1);
    }
    if (ar_commit_file_in_root(tmp_path, root, rel_dir, filename, create_only) < 0)
        return push_errno_error(L, errno);
    lua_pushboolean(L, 1);
    return 1;
}

static int mkdir_in_root(lua_State *L) {
    const char *root = luaL_checkstring(L, 1);
    const char *rel_dir = luaL_checkstring(L, 2);
    const char *name = luaL_checkstring(L, 3);
    int exist_ok = 0;
    if (lua_istable(L, 4)) {
        lua_getfield(L, 4, "exist_ok");
        exist_ok = lua_toboolean(L, -1);
        lua_pop(L, 1);
    }
    if (ar_mkdir_in_root(root, rel_dir, name, exist_ok) < 0)
        return push_errno_error(L, errno);
    lua_pushboolean(L, 1);
    return 1;
}

static int remove_in_root(lua_State *L) {
    const char *root = luaL_checkstring(L, 1);
    const char *rel_path = luaL_checkstring(L, 2);
    if (ar_remove_in_root(root, rel_path) < 0)
        return push_errno_error(L, errno);
    lua_pushboolean(L, 1);
    return 1;
}

static int list_dir_in_root(lua_State *L) {
    const char *root = luaL_checkstring(L, 1);
    const char *rel_dir = luaL_optstring(L, 2, "");
    lua_Integer max_entries = luaL_optinteger(L, 3, 1000);
    luaL_argcheck(L, max_entries > 0 && max_entries <= 10000, 3, "invalid max_entries");
    ar_dir_entry *entries = NULL;
    size_t count = 0;
    int truncated = 0;
    if (ar_list_dir_in_root(root, rel_dir, (size_t)max_entries, &entries, &count, &truncated) < 0)
        return push_errno_error(L, errno);

    lua_createtable(L, 0, 2);
    lua_createtable(L, (int)count, 0);
    for (size_t i = 0; i < count; ++i) {
        const char *kind = "other";
        if (entries[i].kind == 'd')
            kind = "dir";
        else if (entries[i].kind == 'f')
            kind = "file";
        else if (entries[i].kind == 'l')
            kind = "link";
        lua_createtable(L, 0, 4);
        lua_pushstring(L, entries[i].name);
        lua_setfield(L, -2, "name");
        lua_pushstring(L, kind);
        lua_setfield(L, -2, "kind");
        lua_pushinteger(L, (lua_Integer)entries[i].size_bytes);
        lua_setfield(L, -2, "size_bytes");
        lua_pushinteger(L, (lua_Integer)entries[i].mtime);
        lua_setfield(L, -2, "mtime");
        lua_rawseti(L, -2, (lua_Integer)(i + 1));
    }
    ar_free_dir_entries(entries, count);
    lua_setfield(L, -2, "entries");
    lua_pushboolean(L, truncated != 0);
    lua_setfield(L, -2, "truncated");
    return 1;
}

static int real_path(lua_State *L) {
    char *value = ar_realpath(luaL_checkstring(L, 1));
    if (!value) {
        lua_pushnil(L);
        lua_pushstring(L, strerror(errno));
        return 2;
    }
    lua_pushstring(L, value);
    ar_free(value);
    return 1;
}
static int temporary_file(lua_State *L) {
    size_t n;
    const char *text = luaL_checklstring(L, 1, &n);
    char *value = ar_temporary_file(text, n);
    if (!value)
        return luaL_error(L, "temporary file: %s", strerror(errno));
    lua_pushstring(L, value);
    ar_free(value);
    return 1;
}
static int read_file(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    lua_Integer limit = luaL_checkinteger(L, 2);
    luaL_argcheck(L, limit >= 0, 2, "invalid read limit");
    size_t n;
    char *value = ar_read_file(path, (size_t)limit, &n);
    if (!value)
        return luaL_error(L, "read file: %s", strerror(errno));
    lua_pushlstring(L, value, n);
    ar_free(value);
    return 1;
}
static int atomic_write(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    size_t n;
    const char *text = luaL_checklstring(L, 2, &n);
    if (ar_atomic_write(path, text, n, lua_toboolean(L, 3)))
        return luaL_error(L, "write file: %s", strerror(errno));
    lua_pushboolean(L, 1);
    return 1;
}
static int remove_file(lua_State *L) {
    if (ar_remove_file(luaL_checkstring(L, 1)))
        return luaL_error(L, "remove file: %s", strerror(errno));
    lua_pushboolean(L, 1);
    return 1;
}
static int make_directory_removable(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    struct stat entry;
    if (lstat(path, &entry) != 0)
        return luaL_error(L, "inspect directory: %s", strerror(errno));
    if (!S_ISDIR(entry.st_mode))
        return luaL_error(L, "not a directory");
    if (fchmodat(AT_FDCWD, path, S_IRWXU, AT_SYMLINK_NOFOLLOW) != 0)
        return luaL_error(L, "make directory removable: %s", strerror(errno));
    return 0;
}
static int apply_patch(lua_State *L) {
    char *result = ar_patch(luaL_checkstring(L, 1), luaL_checkstring(L, 2));
    if (!result)
        return luaL_error(L, "patch: %s", strerror(errno));
    lua_pushstring(L, result);
    ar_free(result);
    return 1;
}
static int prepare_patch(lua_State *L) {
    char *result = ar_prepare_patch(luaL_checkstring(L, 1), luaL_checkstring(L, 2));
    if (!result)
        return luaL_error(L, "patch: %s", strerror(errno));
    lua_pushstring(L, result);
    ar_free(result);
    return 1;
}
int luaopen_agent_filesystem(lua_State *L) {
    if (luaL_newmetatable(L, READER_MT)) {
        const luaL_Reg methods[] = {
            {"size", reader_size},
            {"read", reader_read},
            {"close", reader_close},
            {NULL, NULL},
        };
        luaL_newlib(L, methods);
        lua_setfield(L, -2, "__index");
        lua_pushcfunction(L, reader_close);
        lua_setfield(L, -2, "__close");
        lua_pushcfunction(L, reader_close);
        lua_setfield(L, -2, "__gc");
    }
    lua_pop(L, 1);

    const luaL_Reg functions[] = {
        {"realpath", real_path},
        {"temporary_file", temporary_file},
        {"read_file", read_file},
        {"atomic_write", atomic_write},
        {"remove_file", remove_file},
        {"open_read", open_read},
        {"commit_file", commit_file},
        {"mkdir_in_root", mkdir_in_root},
        {"remove_in_root", remove_in_root},
        {"list_dir_in_root", list_dir_in_root},
        {"make_directory_removable", make_directory_removable},
        {"prepare_patch", prepare_patch},
        {"apply_patch", apply_patch},
        {NULL, NULL},
    };
    luaL_newlib(L, functions);
    return 1;
}
