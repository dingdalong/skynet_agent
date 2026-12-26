#define _POSIX_C_SOURCE 200809L

#include "agent_runtime.h"
#include <archive.h>
#include <archive_entry.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <lauxlib.h>
#include <lua.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define STREAM_CHUNK_SIZE 65536
#define MAX_STDERR_BYTES 65536
#define MAX_WALK_DEPTH 64
#define MAX_REL_PATH 4096
#define DEFAULT_MAX_ARCHIVE_FILES 10000ULL
#define DEFAULT_MAX_ARCHIVE_BYTES (256ULL * 1024ULL * 1024ULL)
#define DEFAULT_SCAN_STEP_ENTRIES 64
#define DEFAULT_WRITER_MAX_OUTPUT (256 * 1024)
#define DEFAULT_WRITER_MAX_INPUT (512 * 1024)
#define DEFAULT_WRITER_MAX_ENTRIES 64

typedef struct {
    int out_fd;
    int err_fd;
    int err_eof;
    int64_t deadline_ms;
    int timed_out;
    char buf[STREAM_CHUNK_SIZE];
    char err_buf[MAX_STDERR_BYTES];
    size_t err_len;
} StreamState;

typedef struct {
    struct archive *reader;
    la_int64_t remaining;
    StreamState stream;
} ArchiveReader;

static const char *const archive_type = "skynet.agent-archive";
static const char *const scanner_type = "skynet.agent-archive.scanner";
static const char *const writer_type = "skynet.agent-archive.writer";

static const char *archive_errno_code(int err) {
    switch (err) {
    case ENOENT:
        return "ENOENT";
    case ELOOP:
        return "ELOOP";
    case ENOTDIR:
        return "ENOTDIR";
    case EISDIR:
        return "EISDIR";
    case EINVAL:
        return "EINVAL";
    case ENAMETOOLONG:
        return "ENAMETOOLONG";
    case EACCES:
    case EPERM:
        return "EACCES";
    case ENOMEM:
        return "ENOMEM";
    default:
        return "EIO";
    }
}

static int push_err_triplet(lua_State *L, const char *msg, const char *code) {
    lua_pushnil(L);
    lua_pushstring(L, msg ? msg : "未知错误");
    lua_pushstring(L, code ? code : "EIO");
    return 3;
}

static int join_rel_path(const char *prefix, const char *name, char *dst, size_t dst_cap) {
    size_t nlen = strlen(name);
    if (!prefix || !*prefix) {
        if (nlen >= dst_cap) {
            errno = ENAMETOOLONG;
            return -1;
        }
        memcpy(dst, name, nlen + 1);
        return 0;
    }
    size_t plen = strlen(prefix);
    if (plen + 1 + nlen >= dst_cap) {
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(dst, prefix, plen);
    dst[plen] = '/';
    memcpy(dst + plen + 1, name, nlen + 1);
    return 0;
}

/* 共享的描述符级增量目录遍历状态机（openat/fdopendir + O_NOFOLLOW），供预扫描与增量打包共同复用。 */
typedef struct {
    DIR *dir;
    int dirfd;
    char rel_prefix[MAX_REL_PATH];
} WalkerFrame;

typedef struct {
    WalkerFrame frames[MAX_WALK_DEPTH];
    int depth;
    int done;
} DirWalker;

typedef enum {
    WALK_ITEM_SKIP = 0,
    WALK_ITEM_DIR = 1,
    WALK_ITEM_FILE = 2,
} WalkItemKind;

typedef struct {
    WalkItemKind kind;
    int parent_fd;
    char leaf_name[256];
    char rel_path[MAX_REL_PATH];
    struct stat st;
} WalkItem;

static void walker_close(DirWalker *w) {
    for (int i = w->depth - 1; i >= 0; --i) {
        if (w->frames[i].dir) {
            closedir(w->frames[i].dir);
            w->frames[i].dir = NULL;
        }
    }
    w->depth = 0;
    w->done = 1;
}

static int walker_init(DirWalker *w, const char *root, const char *rel_path) {
    memset(w, 0, sizeof(*w));
    int fd = ar_open_dir_in_root(root, rel_path);
    if (fd < 0)
        return -1;
    DIR *dir = fdopendir(fd);
    if (!dir) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    w->frames[0].dir = dir;
    w->frames[0].dirfd = dirfd(dir);
    w->frames[0].rel_prefix[0] = '\0';
    w->depth = 1;
    w->done = 0;
    return 0;
}

/* 每次调用最多推进 1 个目录项；返回 1=产出项（含 SKIP），0=遍历结束，-1=出错（errno）。 */
static int walker_next(DirWalker *w, WalkItem *out) {
    while (w->depth > 0) {
        WalkerFrame *frame = &w->frames[w->depth - 1];
        errno = 0;
        struct dirent *ent = readdir(frame->dir);
        if (!ent) {
            if (errno != 0)
                return -1;
            closedir(frame->dir);
            frame->dir = NULL;
            w->depth -= 1;
            continue;
        }
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0)
            continue;
        size_t name_len = strlen(ent->d_name);
        if (name_len == 0 || name_len >= sizeof(out->leaf_name)) {
            errno = ENAMETOOLONG;
            return -1;
        }
        if (join_rel_path(frame->rel_prefix, ent->d_name, out->rel_path, sizeof(out->rel_path)) < 0)
            return -1;
        struct stat st;
        if (fstatat(frame->dirfd, ent->d_name, &st, AT_SYMLINK_NOFOLLOW) < 0) {
            if (errno == ENOENT) {
                out->kind = WALK_ITEM_SKIP;
                return 1;
            }
            return -1;
        }
        /* 跳过符号链接、FIFO、socket 与设备文件，绝不跟随符号链接。 */
        if (S_ISLNK(st.st_mode)) {
            out->kind = WALK_ITEM_SKIP;
            return 1;
        }
        if (S_ISDIR(st.st_mode)) {
            if (w->depth >= MAX_WALK_DEPTH) {
                errno = ELOOP;
                return -1;
            }
            int subfd = openat(frame->dirfd, ent->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (subfd < 0) {
                if (errno == ENOENT || errno == ELOOP || errno == ENOTDIR) {
                    out->kind = WALK_ITEM_SKIP;
                    return 1;
                }
                return -1;
            }
            DIR *subdir = fdopendir(subfd);
            if (!subdir) {
                int saved = errno;
                close(subfd);
                errno = saved;
                return -1;
            }
            WalkerFrame *child = &w->frames[w->depth];
            child->dir = subdir;
            child->dirfd = dirfd(subdir);
            memcpy(child->rel_prefix, out->rel_path, sizeof(child->rel_prefix));
            w->depth += 1;
            out->kind = WALK_ITEM_DIR;
            out->parent_fd = frame->dirfd;
            memcpy(out->leaf_name, ent->d_name, name_len + 1);
            out->st = st;
            return 1;
        }
        if (S_ISREG(st.st_mode)) {
            out->kind = WALK_ITEM_FILE;
            out->parent_fd = frame->dirfd;
            memcpy(out->leaf_name, ent->d_name, name_len + 1);
            out->st = st;
            return 1;
        }
        out->kind = WALK_ITEM_SKIP;
        return 1;
    }
    w->done = 1;
    return 0;
}

typedef struct {
    DirWalker walker;
    int open;
    uint64_t files;
    uint64_t visited;
    uint64_t bytes;
    uint64_t max_files;
    uint64_t max_visited;
    uint64_t max_total_bytes;
} TreeScanner;

static int scanner_close(lua_State *L) {
    TreeScanner *sc = luaL_checkudata(L, 1, scanner_type);
    if (sc->open) {
        walker_close(&sc->walker);
        sc->open = 0;
    }
    return 0;
}

static int scanner_step(lua_State *L) {
    TreeScanner *sc = luaL_checkudata(L, 1, scanner_type);
    lua_Integer max_entries = luaL_optinteger(L, 2, DEFAULT_SCAN_STEP_ENTRIES);
    luaL_argcheck(L, max_entries > 0 && max_entries <= 4096, 2, "invalid max_entries");
    if (!sc->open) {
        lua_createtable(L, 0, 3);
        lua_pushboolean(L, 1);
        lua_setfield(L, -2, "done");
        lua_pushinteger(L, (lua_Integer)sc->files);
        lua_setfield(L, -2, "files");
        lua_pushinteger(L, (lua_Integer)sc->bytes);
        lua_setfield(L, -2, "bytes");
        return 1;
    }
    WalkItem item;
    for (lua_Integer i = 0; i < max_entries; ++i) {
        int rc = walker_next(&sc->walker, &item);
        if (rc < 0) {
            int saved = errno;
            walker_close(&sc->walker);
            sc->open = 0;
            return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
        }
        if (rc == 0) {
            walker_close(&sc->walker);
            sc->open = 0;
            lua_createtable(L, 0, 3);
            lua_pushboolean(L, 1);
            lua_setfield(L, -2, "done");
            lua_pushinteger(L, (lua_Integer)sc->files);
            lua_setfield(L, -2, "files");
            lua_pushinteger(L, (lua_Integer)sc->bytes);
            lua_setfield(L, -2, "bytes");
            return 1;
        }
        sc->visited += 1;
        if (sc->visited > sc->max_visited) {
            walker_close(&sc->walker);
            sc->open = 0;
            return push_err_triplet(L, "导出目录包含过多条目", "TOO_MANY_FILES");
        }
        if (item.kind == WALK_ITEM_DIR) {
            if (sc->files >= sc->max_files) {
                walker_close(&sc->walker);
                sc->open = 0;
                return push_err_triplet(L, "导出文件与目录数量超过上限", "TOO_MANY_FILES");
            }
            sc->files += 1;
        } else if (item.kind == WALK_ITEM_FILE) {
            uint64_t fsize = item.st.st_size >= 0 ? (uint64_t)item.st.st_size : 0;
            if (sc->files >= sc->max_files) {
                walker_close(&sc->walker);
                sc->open = 0;
                return push_err_triplet(L, "导出文件数量超过上限", "TOO_MANY_FILES");
            }
            if (fsize > sc->max_total_bytes || sc->bytes > sc->max_total_bytes - fsize) {
                walker_close(&sc->walker);
                sc->open = 0;
                return push_err_triplet(L, "导出文件总大小超过上限", "TOO_LARGE");
            }
            sc->files += 1;
            sc->bytes += fsize;
        }
    }
    lua_createtable(L, 0, 3);
    lua_pushboolean(L, 0);
    lua_setfield(L, -2, "done");
    lua_pushinteger(L, (lua_Integer)sc->files);
    lua_setfield(L, -2, "files");
    lua_pushinteger(L, (lua_Integer)sc->bytes);
    lua_setfield(L, -2, "bytes");
    return 1;
}

static int open_tree_scanner(lua_State *L) {
    const char *root = luaL_checkstring(L, 1);
    const char *rel_path = luaL_optstring(L, 2, "");
    lua_Integer max_files = luaL_optinteger(L, 3, (lua_Integer)DEFAULT_MAX_ARCHIVE_FILES);
    lua_Integer max_total_bytes = luaL_optinteger(L, 4, (lua_Integer)DEFAULT_MAX_ARCHIVE_BYTES);
    luaL_argcheck(L, max_files > 0, 3, "invalid max_files");
    luaL_argcheck(L, max_total_bytes > 0, 4, "invalid max_total_bytes");

    TreeScanner *sc = lua_newuserdatauv(L, sizeof(*sc), 0);
    memset(sc, 0, sizeof(*sc));
    luaL_setmetatable(L, scanner_type);
    if (walker_init(&sc->walker, root, rel_path) < 0) {
        int saved = errno;
        return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
    }
    sc->open = 1;
    sc->max_files = (uint64_t)max_files;
    sc->max_visited = sc->max_files <= UINT64_MAX / 2 ? sc->max_files * 2 : UINT64_MAX;
    sc->max_total_bytes = (uint64_t)max_total_bytes;
    return 1;
}

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t read_pos;
} OutBuf;

static size_t outbuf_avail(const OutBuf *b) {
    return b->len > b->read_pos ? b->len - b->read_pos : 0;
}

static int outbuf_append(OutBuf *b, const void *src, size_t n) {
    if (n == 0)
        return 0;
    if (b->read_pos > 0) {
        size_t remain = b->len - b->read_pos;
        if (remain > 0)
            memmove(b->data, b->data + b->read_pos, remain);
        b->len = remain;
        b->read_pos = 0;
    }
    if (n > SIZE_MAX - b->len)
        return -1;
    size_t needed = b->len + n;
    if (needed > b->cap) {
        size_t next_cap = b->cap ? b->cap : 65536;
        while (next_cap < needed) {
            if (next_cap > SIZE_MAX / 2) {
                next_cap = needed;
                break;
            }
            next_cap *= 2;
        }
        uint8_t *grown = realloc(b->data, next_cap);
        if (!grown)
            return -1;
        b->data = grown;
        b->cap = next_cap;
    }
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return 0;
}

typedef struct {
    DirWalker walker;
    struct archive *archive;
    OutBuf out;
    int cur_fd;
    uint64_t cur_remaining;
    uint64_t files;
    uint64_t visited;
    uint64_t bytes;
    uint64_t max_files;
    uint64_t max_visited;
    uint64_t max_total_bytes;
    char prefix[256];
    int finalized;
    int closed;
} TarGzWriter;

static la_ssize_t mem_write_cb(struct archive *a, void *client_data, const void *buffer, size_t length) {
    TarGzWriter *w = (TarGzWriter *)client_data;
    if (outbuf_append(&w->out, buffer, length) < 0) {
        archive_set_error(a, ENOMEM, "out of memory buffering archive output");
        return -1;
    }
    return (la_ssize_t)length;
}

static void writer_release(TarGzWriter *w) {
    if (w->cur_fd >= 0) {
        close(w->cur_fd);
        w->cur_fd = -1;
    }
    walker_close(&w->walker);
    if (w->archive) {
        archive_write_free(w->archive);
        w->archive = NULL;
    }
    if (w->out.data) {
        free(w->out.data);
        w->out.data = NULL;
    }
    w->out.len = 0;
    w->out.cap = 0;
    w->out.read_pos = 0;
    w->closed = 1;
}

/* 必须在释放 w->archive 之前将 archive_error_string 拷贝到栈缓冲区，避免 UAF。 */
static int writer_fail_archive(lua_State *L, TarGzWriter *w, const char *fallback) {
    char errbuf[256];
    const char *raw = w->archive ? archive_error_string(w->archive) : NULL;
    snprintf(errbuf, sizeof(errbuf), "%s", (raw && *raw) ? raw : fallback);
    writer_release(w);
    return push_err_triplet(L, errbuf, "EIO");
}

static int writer_close(lua_State *L) {
    TarGzWriter *w = luaL_checkudata(L, 1, writer_type);
    if (!w->closed)
        writer_release(w);
    return 0;
}

static int writer_read_chunk(lua_State *L) {
    TarGzWriter *w = luaL_checkudata(L, 1, writer_type);
    lua_Integer max_out = luaL_optinteger(L, 2, DEFAULT_WRITER_MAX_OUTPUT);
    lua_Integer max_in = luaL_optinteger(L, 3, DEFAULT_WRITER_MAX_INPUT);
    lua_Integer max_entries = luaL_optinteger(L, 4, DEFAULT_WRITER_MAX_ENTRIES);
    luaL_argcheck(L, max_out > 0 && max_out <= 4 * 1024 * 1024, 2, "invalid max_output_bytes");
    luaL_argcheck(L, max_in > 0 && max_in <= 8 * 1024 * 1024, 3, "invalid max_input_bytes");
    luaL_argcheck(L, max_entries > 0 && max_entries <= 4096, 4, "invalid max_entries");

    if (w->closed)
        return push_err_triplet(L, "归档写入器已关闭", "CLOSED");

    size_t input_processed = 0;
    lua_Integer entries_processed = 0;
    char read_buf[STREAM_CHUNK_SIZE];
    char entry_path[MAX_REL_PATH];

    while (outbuf_avail(&w->out) < (size_t)max_out
           && !w->finalized
           && input_processed < (size_t)max_in
           && entries_processed < max_entries) {
        if (w->cur_fd >= 0) {
            size_t budget = (size_t)max_in - input_processed;
            size_t want = budget < sizeof(read_buf) ? budget : sizeof(read_buf);
            if (w->cur_remaining < want)
                want = (size_t)w->cur_remaining;
            if (want == 0) {
                close(w->cur_fd);
                w->cur_fd = -1;
                if (archive_write_finish_entry(w->archive) != ARCHIVE_OK)
                    return writer_fail_archive(L, w, "归档条目结束失败");
                continue;
            }
            ssize_t n = read(w->cur_fd, read_buf, want);
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0) {
                int saved = errno;
                writer_release(w);
                return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
            }
            if (n == 0) {
                writer_release(w);
                return push_err_triplet(L, "文件在导出过程中被截断", "CHANGED");
            }
            la_ssize_t written = archive_write_data(w->archive, read_buf, (size_t)n);
            if (written < 0 || (size_t)written != (size_t)n)
                return writer_fail_archive(L, w, "写入归档数据失败");
            w->cur_remaining -= (uint64_t)n;
            input_processed += (size_t)n;
            if (w->cur_remaining == 0) {
                close(w->cur_fd);
                w->cur_fd = -1;
                if (archive_write_finish_entry(w->archive) != ARCHIVE_OK)
                    return writer_fail_archive(L, w, "归档条目结束失败");
            }
            continue;
        }

        WalkItem item;
        int rc = walker_next(&w->walker, &item);
        entries_processed += 1;
        if (rc < 0) {
            int saved = errno;
            writer_release(w);
            return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
        }
        if (rc == 0) {
            if (archive_write_close(w->archive) != ARCHIVE_OK)
                return writer_fail_archive(L, w, "归档收尾失败");
            archive_write_free(w->archive);
            w->archive = NULL;
            w->finalized = 1;
            break;
        }
        w->visited += 1;
        if (w->visited > w->max_visited) {
            writer_release(w);
            return push_err_triplet(L, "导出目录包含过多条目", "TOO_MANY_FILES");
        }
        if (item.kind == WALK_ITEM_SKIP)
            continue;

        if (join_rel_path(w->prefix, item.rel_path, entry_path, sizeof(entry_path)) < 0) {
            writer_release(w);
            return push_err_triplet(L, "归档路径过长", "ENAMETOOLONG");
        }
        if (item.kind == WALK_ITEM_DIR) {
            if (w->files >= w->max_files) {
                writer_release(w);
                return push_err_triplet(L, "导出文件与目录数量超过上限", "TOO_MANY_FILES");
            }
            w->files += 1;
            struct archive_entry *ae = archive_entry_new();
            if (!ae) {
                writer_release(w);
                return push_err_triplet(L, "内存不足", "ENOMEM");
            }
            archive_entry_set_pathname(ae, entry_path);
            archive_entry_set_filetype(ae, AE_IFDIR);
            archive_entry_set_perm(ae, (mode_t)(item.st.st_mode & 0777));
            archive_entry_set_mtime(ae, item.st.st_mtime, 0);
            archive_entry_set_size(ae, 0);
            int hr = archive_write_header(w->archive, ae);
            archive_entry_free(ae);
            if (hr != ARCHIVE_OK && hr != ARCHIVE_WARN)
                return writer_fail_archive(L, w, "写入目录头失败");
            if (archive_write_finish_entry(w->archive) != ARCHIVE_OK)
                return writer_fail_archive(L, w, "目录条目结束失败");
            continue;
        }
        if (item.kind == WALK_ITEM_FILE) {
            int fd = openat(item.parent_fd, item.leaf_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
            if (fd < 0) {
                if (errno == ENOENT || errno == ELOOP)
                    continue;
                int saved = errno;
                writer_release(w);
                return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
            }
            struct stat fst;
            if (fstat(fd, &fst) < 0) {
                int saved = errno;
                close(fd);
                writer_release(w);
                return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
            }
            if (!S_ISREG(fst.st_mode)) {
                close(fd);
                continue;
            }
            uint64_t fsize = fst.st_size >= 0 ? (uint64_t)fst.st_size : 0;
            if (w->files >= w->max_files) {
                close(fd);
                writer_release(w);
                return push_err_triplet(L, "导出文件数量超过上限", "TOO_MANY_FILES");
            }
            if (fsize > w->max_total_bytes || w->bytes > w->max_total_bytes - fsize) {
                close(fd);
                writer_release(w);
                return push_err_triplet(L, "导出文件总大小超过上限", "TOO_LARGE");
            }
            w->files += 1;
            w->bytes += fsize;
            struct archive_entry *ae = archive_entry_new();
            if (!ae) {
                close(fd);
                writer_release(w);
                return push_err_triplet(L, "内存不足", "ENOMEM");
            }
            archive_entry_set_pathname(ae, entry_path);
            archive_entry_set_filetype(ae, AE_IFREG);
            archive_entry_set_perm(ae, (mode_t)(fst.st_mode & 0777));
            archive_entry_set_mtime(ae, fst.st_mtime, 0);
            archive_entry_set_size(ae, (la_int64_t)fsize);
            int hr = archive_write_header(w->archive, ae);
            archive_entry_free(ae);
            if (hr != ARCHIVE_OK && hr != ARCHIVE_WARN) {
                close(fd);
                return writer_fail_archive(L, w, "写入文件头失败");
            }
            if (fsize == 0) {
                close(fd);
                if (archive_write_finish_entry(w->archive) != ARCHIVE_OK)
                    return writer_fail_archive(L, w, "空文件条目结束失败");
            } else {
                w->cur_fd = fd;
                w->cur_remaining = fsize;
            }
        }
    }

    size_t avail = outbuf_avail(&w->out);
    if (avail > 0) {
        size_t take = avail < (size_t)max_out ? avail : (size_t)max_out;
        lua_pushlstring(L, (const char *)(w->out.data + w->out.read_pos), take);
        w->out.read_pos += take;
        if (w->out.read_pos >= w->out.len) {
            w->out.len = 0;
            w->out.read_pos = 0;
        }
        int eof = w->finalized && outbuf_avail(&w->out) == 0;
        if (eof)
            writer_release(w);
        lua_pushboolean(L, eof);
        return 2;
    }
    if (w->finalized) {
        writer_release(w);
        lua_pushliteral(L, "");
        lua_pushboolean(L, 1);
        return 2;
    }
    /* 本轮已达输入字节或条目让出预算，但 gzip 内部尚未刷出新压缩块：返回 ("", false) 让调用方 yield 后继续。 */
    lua_pushliteral(L, "");
    lua_pushboolean(L, 0);
    return 2;
}

static int open_tar_gz_writer(lua_State *L) {
    const char *root = luaL_checkstring(L, 1);
    const char *rel_path = luaL_optstring(L, 2, "");
    uint64_t max_files = DEFAULT_MAX_ARCHIVE_FILES;
    uint64_t max_total_bytes = DEFAULT_MAX_ARCHIVE_BYTES;
    char prefix_buf[256] = "";

    if (lua_istable(L, 3)) {
        lua_getfield(L, 3, "max_files");
        if (!lua_isnil(L, -1)) {
            lua_Integer v = luaL_checkinteger(L, -1);
            luaL_argcheck(L, v > 0, 3, "invalid max_files");
            max_files = (uint64_t)v;
        }
        lua_pop(L, 1);

        lua_getfield(L, 3, "max_total_bytes");
        if (!lua_isnil(L, -1)) {
            lua_Integer v = luaL_checkinteger(L, -1);
            luaL_argcheck(L, v > 0, 3, "invalid max_total_bytes");
            max_total_bytes = (uint64_t)v;
        }
        lua_pop(L, 1);

        lua_getfield(L, 3, "prefix");
        if (!lua_isnil(L, -1)) {
            size_t plen = 0;
            const char *p = luaL_checklstring(L, -1, &plen);
            if (plen >= sizeof(prefix_buf)
                || memchr(p, '\0', plen) != NULL
                || memchr(p, '/', plen) != NULL
                || strcmp(p, ".") == 0
                || strcmp(p, "..") == 0) {
                lua_pop(L, 1);
                return push_err_triplet(L, "归档前缀名无效", "EINVAL");
            }
            memcpy(prefix_buf, p, plen + 1);
        }
        lua_pop(L, 1);
    }

    TarGzWriter *w = lua_newuserdatauv(L, sizeof(*w), 0);
    memset(w, 0, sizeof(*w));
    w->cur_fd = -1;
    w->closed = 1;
    luaL_setmetatable(L, writer_type);

    if (walker_init(&w->walker, root, rel_path) < 0) {
        int saved = errno;
        return push_err_triplet(L, strerror(saved), archive_errno_code(saved));
    }
    w->archive = archive_write_new();
    if (!w->archive
        || archive_write_add_filter_gzip(w->archive) != ARCHIVE_OK
        || archive_write_set_format_pax_restricted(w->archive) != ARCHIVE_OK
        || archive_write_set_bytes_per_block(w->archive, 16384) != ARCHIVE_OK
        || archive_write_set_bytes_in_last_block(w->archive, 1) != ARCHIVE_OK
        || archive_write_open2(w->archive, w, NULL, mem_write_cb, NULL, NULL) != ARCHIVE_OK)
        return writer_fail_archive(L, w, "无法初始化归档写入器");
    w->max_files = max_files;
    w->max_visited = w->max_files <= UINT64_MAX / 2 ? w->max_files * 2 : UINT64_MAX;
    w->max_total_bytes = max_total_bytes;
    memcpy(w->prefix, prefix_buf, sizeof(w->prefix));
    w->closed = 0;
    return 1;
}

static int set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0)
        return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void drain_stderr(StreamState *st) {
    if (st->err_fd < 0 || st->err_eof)
        return;
    for (;;) {
        char tmp[4096];
        ssize_t n = read(st->err_fd, tmp, sizeof(tmp));
        if (n > 0) {
            if (st->err_len < sizeof(st->err_buf)) {
                size_t take = (size_t)n;
                if (take > sizeof(st->err_buf) - st->err_len)
                    take = sizeof(st->err_buf) - st->err_len;
                memcpy(st->err_buf + st->err_len, tmp, take);
                st->err_len += take;
            }
        } else if (n == 0) {
            st->err_eof = 1;
            return;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return;
        } else {
            st->err_eof = 1;
            return;
        }
    }
}

static la_ssize_t stream_read_cb(struct archive *a, void *client_data, const void **buffer) {
    StreamState *st = (StreamState *)client_data;
    *buffer = st->buf;
    for (;;) {
        int64_t remaining = st->deadline_ms - monotonic_ms();
        if (remaining <= 0) {
            st->timed_out = 1;
            archive_set_error(a, ETIMEDOUT, "archive stream timeout");
            return -1;
        }
        struct pollfd pfds[2];
        nfds_t nfds = 1;
        pfds[0].fd = st->out_fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        if (st->err_fd >= 0 && !st->err_eof) {
            pfds[1].fd = st->err_fd;
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            nfds = 2;
        }
        int wait_ms = remaining < 50 ? (int)remaining : 50;
        int ready = poll(pfds, nfds, wait_ms);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            archive_set_error(a, errno, "poll failed");
            return -1;
        }
        if (ready == 0)
            continue;
        if (nfds == 2 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)))
            drain_stderr(st);
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(st->out_fd, st->buf, sizeof(st->buf));
            if (n > 0)
                return (la_ssize_t)n;
            if (n == 0) {
                drain_stderr(st);
                return 0;
            }
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            archive_set_error(a, errno, "read failed");
            return -1;
        }
    }
}

static ArchiveReader *check(lua_State *L) {
    ArchiveReader *pkg = luaL_checkudata(L, 1, archive_type);
    if (!pkg->reader)
        luaL_error(L, "归档已关闭");
    return pkg;
}

static int close_archive(lua_State *L) {
    ArchiveReader *pkg = luaL_checkudata(L, 1, archive_type);
    if (pkg->reader) {
        archive_read_free(pkg->reader);
        pkg->reader = NULL;
    }
    return 0;
}

static int next_entry(lua_State *L) {
    ArchiveReader *pkg = check(L);
    struct archive_entry *entry = NULL;
    if (pkg->remaining > 0)
        return luaL_error(L, "上一归档条目未读完");
    int status = archive_read_next_header(pkg->reader, &entry);
    if (status == ARCHIVE_EOF)
        return 0;
    if (status != ARCHIVE_OK && status != ARCHIVE_WARN) {
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        return luaL_error(L, "归档条目损坏: %s", archive_error_string(pkg->reader));
    }
    const char *path = archive_entry_pathname(entry);
    unsigned int type = archive_entry_filetype(entry);
    la_int64_t size = archive_entry_size(entry);
    int has_link = archive_entry_hardlink(entry) != NULL || archive_entry_symlink(entry) != NULL;
    int has_sparse = archive_entry_sparse_count(entry) > 0;
    int size_ok = archive_entry_size_is_set(entry) && size >= 0;

    const char *kind = "other";
    if (path && !has_link && !has_sparse && size_ok) {
        if (type == AE_IFREG) {
            kind = "file";
            pkg->remaining = size;
        } else if (type == AE_IFDIR && size == 0) {
            kind = "dir";
        }
    }
    lua_pushstring(L, path ? path : "");
    lua_pushstring(L, kind);
    lua_pushinteger(L, size_ok ? size : 0);
    return 3;
}

static int read_entry(lua_State *L) {
    ArchiveReader *pkg = check(L);
    lua_Integer limit = luaL_checkinteger(L, 2);
    char buffer[STREAM_CHUNK_SIZE];
    if (limit < 1 || limit > (lua_Integer)sizeof(buffer))
        return luaL_argerror(L, 2, "归档读取量无效");
    if (limit > pkg->remaining)
        limit = pkg->remaining;
    if (limit == 0) {
        lua_pushliteral(L, "");
        return 1;
    }
    la_ssize_t n = archive_read_data(pkg->reader, buffer, (size_t)limit);
    if (n <= 0 || n > limit) {
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        return luaL_error(L, "归档条目提前结束");
    }
    pkg->remaining -= n;
    lua_pushlstring(L, buffer, (size_t)n);
    return 1;
}

static int skip_entry(lua_State *L) {
    ArchiveReader *pkg = check(L);
    int status = archive_read_data_skip(pkg->reader);
    pkg->remaining = 0;
    if (status != ARCHIVE_OK && status != ARCHIVE_WARN) {
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        return luaL_error(L, "跳过归档条目失败: %s", archive_error_string(pkg->reader));
    }
    return 0;
}

static int get_stderr(lua_State *L) {
    ArchiveReader *pkg = luaL_checkudata(L, 1, archive_type);
    lua_pushlstring(L, pkg->stream.err_buf, pkg->stream.err_len);
    return 1;
}

static ArchiveReader *alloc_reader(lua_State *L) {
    ArchiveReader *pkg = lua_newuserdatauv(L, sizeof(*pkg), 0);
    memset(pkg, 0, sizeof(*pkg));
    pkg->stream.out_fd = -1;
    pkg->stream.err_fd = -1;
    pkg->reader = archive_read_new();
    luaL_setmetatable(L, archive_type);
    if (!pkg->reader
        || archive_read_support_filter_gzip(pkg->reader) != ARCHIVE_OK
        || archive_read_support_format_tar(pkg->reader) != ARCHIVE_OK
        || archive_read_support_format_empty(pkg->reader) != ARCHIVE_OK)
        luaL_error(L, "无法初始化归档读取器");
    return pkg;
}

static int open_file(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    ArchiveReader *pkg = alloc_reader(L);
    if (archive_read_open_filename(pkg->reader, path, STREAM_CHUNK_SIZE) != ARCHIVE_OK)
        return luaL_error(L, "无法读取归档文件: %s", archive_error_string(pkg->reader));
    return 1;
}

static int open_fd(lua_State *L) {
    int out_fd = (int)luaL_checkinteger(L, 1);
    int err_fd = (int)luaL_optinteger(L, 2, -1);
    lua_Integer timeout_ms = luaL_optinteger(L, 3, 45000);
    luaL_argcheck(L, out_fd >= 0, 1, "invalid stdout fd");
    luaL_argcheck(L, timeout_ms > 0, 3, "invalid timeout_ms");
    if (set_nonblocking(out_fd) < 0 || (err_fd >= 0 && set_nonblocking(err_fd) < 0))
        return luaL_error(L, "无法设置归档流非阻塞: %s", strerror(errno));
    ArchiveReader *pkg = alloc_reader(L);
    pkg->stream.out_fd = out_fd;
    pkg->stream.err_fd = err_fd;
    pkg->stream.deadline_ms = monotonic_ms() + (int64_t)timeout_ms;
    if (archive_read_open2(pkg->reader, &pkg->stream, NULL, stream_read_cb, NULL, NULL) != ARCHIVE_OK) {
        drain_stderr(&pkg->stream);
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        if (pkg->stream.err_len > 0) {
            return luaL_error(
                L,
                "无法打开归档流: %s (%.*s)",
                archive_error_string(pkg->reader),
                (int)pkg->stream.err_len,
                pkg->stream.err_buf
            );
        }
        return luaL_error(L, "无法打开归档流: %s", archive_error_string(pkg->reader));
    }
    return 1;
}

LUAMOD_API int luaopen_agent_archive(lua_State *L) {
    luaL_newmetatable(L, archive_type);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    const luaL_Reg methods[] = {
        {"next", next_entry},
        {"read", read_entry},
        {"skip", skip_entry},
        {"stderr", get_stderr},
        {"__close", close_archive},
        {"__gc", close_archive},
        {NULL, NULL},
    };
    luaL_setfuncs(L, methods, 0);
    lua_pop(L, 1);

    luaL_newmetatable(L, scanner_type);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    const luaL_Reg scanner_methods[] = {
        {"step", scanner_step},
        {"close", scanner_close},
        {"__close", scanner_close},
        {"__gc", scanner_close},
        {NULL, NULL},
    };
    luaL_setfuncs(L, scanner_methods, 0);
    lua_pop(L, 1);

    luaL_newmetatable(L, writer_type);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    const luaL_Reg writer_methods[] = {
        {"read_chunk", writer_read_chunk},
        {"close", writer_close},
        {"__close", writer_close},
        {"__gc", writer_close},
        {NULL, NULL},
    };
    luaL_setfuncs(L, writer_methods, 0);
    lua_pop(L, 1);

    const luaL_Reg api[] = {
        {"open_file", open_file},
        {"open_fd", open_fd},
        {"open_tree_scanner", open_tree_scanner},
        {"open_tar_gz_writer", open_tar_gz_writer},
        {NULL, NULL},
    };
    luaL_newlib(L, api);
    return 1;
}
