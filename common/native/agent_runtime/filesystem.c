#define _GNU_SOURCE
#include "agent_runtime.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
static atomic_ulong temp_sequence = 0;
void ar_free(void *buffer) { free(buffer); }
char *ar_realpath(const char *path) { return realpath(path, NULL); }
static int openat_dir_nofollow(int parent, const char *name, int flags) {
    int fd = openat(parent, name, flags | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 && errno == ENOTDIR) {
        struct stat st;
        if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode))
            errno = ELOOP;
        else
            errno = ENOTDIR;
    }
    return fd;
}
/* Walk each parent through descriptors so a swapped symlink cannot redirect file access. */
static int parent_directory(const char *path, char **storage, char **name) {
    if (path[0] != '/') {
        errno = EINVAL;
        return -1;
    }
    *storage = strdup(path + 1);
    if (!*storage)
        return -1;
#ifdef __APPLE__
    int directory_flags = O_SEARCH | O_DIRECTORY | O_CLOEXEC;
#else
    int directory_flags = O_PATH | O_DIRECTORY | O_CLOEXEC;
#endif
    int fd = open("/", directory_flags);
    char *part = *storage, *slash;
    while (fd >= 0 && (slash = strchr(part, '/'))) {
        *slash = '\0';
        int next = openat_dir_nofollow(fd, part, directory_flags);
        int saved = errno;
        close(fd);
        fd = next;
        errno = saved;
        part = slash + 1;
    }
    *name = part;
    if (fd < 0) {
        int saved = errno;
        free(*storage);
        *storage = NULL;
        errno = saved;
        return -1;
    }
    if (!*part || strcmp(part, ".") == 0 || strcmp(part, "..") == 0) {
        close(fd);
        free(*storage);
        *storage = NULL;
        errno = EINVAL;
        return -1;
    }
    return fd;
}

static int valid_single_name(const char *name) {
    if (!name || !*name || strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
        return 0;
    size_t len = strlen(name);
    if (len > 255)
        return 0;
    if (strchr(name, '/') != NULL)
        return 0;
    return 1;
}

static int open_rel_dir_in_root(const char *root, const char *rel_dir) {
    if (!root || root[0] != '/') {
        errno = EINVAL;
        return -1;
    }
#ifdef __APPLE__
    int directory_flags = O_SEARCH | O_DIRECTORY | O_CLOEXEC;
#else
    int directory_flags = O_PATH | O_DIRECTORY | O_CLOEXEC;
#endif
    int fd = open(root, directory_flags | O_NOFOLLOW);
    if (fd < 0)
        return -1;
    if (!rel_dir || !*rel_dir)
        return fd;
    if (rel_dir[0] == '/') {
        close(fd);
        errno = EINVAL;
        return -1;
    }
    char *copy = strdup(rel_dir);
    if (!copy) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    char *part = copy;
    while (fd >= 0 && *part) {
        char *slash = strchr(part, '/');
        if (slash)
            *slash = '\0';
        if (!*part || strcmp(part, ".") == 0 || strcmp(part, "..") == 0) {
            close(fd);
            free(copy);
            errno = EINVAL;
            return -1;
        }
        int next = openat_dir_nofollow(fd, part, directory_flags);
        int saved = errno;
        close(fd);
        fd = next;
        errno = saved;
        if (!slash)
            break;
        part = slash + 1;
        if (!*part) {
            if (fd >= 0)
                close(fd);
            free(copy);
            errno = EINVAL;
            return -1;
        }
    }
    int saved = errno;
    free(copy);
    if (fd < 0)
        errno = saved;
    return fd;
}

int ar_open_dir_in_root(const char *root, const char *rel_dir) {
    if (!root || root[0] != '/') {
        errno = EINVAL;
        return -1;
    }
    if (!rel_dir || !*rel_dir) {
        return open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    }
    if (rel_dir[0] == '/') {
        errno = EINVAL;
        return -1;
    }
    char *dir_part = NULL, *leaf = NULL;
    const char *slash = strrchr(rel_dir, '/');
    if (!slash) {
        if (!valid_single_name(rel_dir)) {
            errno = EINVAL;
            return -1;
        }
        int parent = open_rel_dir_in_root(root, "");
        if (parent < 0)
            return -1;
        int fd = openat_dir_nofollow(parent, rel_dir, O_RDONLY);
        int saved = errno;
        close(parent);
        if (fd < 0)
            errno = saved;
        return fd;
    }
    if (slash == rel_dir || !valid_single_name(slash + 1)) {
        errno = EINVAL;
        return -1;
    }
    size_t dlen = (size_t)(slash - rel_dir);
    dir_part = malloc(dlen + 1);
    if (!dir_part)
        return -1;
    memcpy(dir_part, rel_dir, dlen);
    dir_part[dlen] = '\0';
    leaf = (char *)(slash + 1);
    int parent = open_rel_dir_in_root(root, dir_part);
    int saved = errno;
    free(dir_part);
    if (parent < 0) {
        errno = saved;
        return -1;
    }
    int fd = openat_dir_nofollow(parent, leaf, O_RDONLY);
    saved = errno;
    close(parent);
    if (fd < 0)
        errno = saved;
    return fd;
}

void ar_free_dir_entries(ar_dir_entry *entries, size_t count) {
    if (!entries)
        return;
    for (size_t i = 0; i < count; ++i)
        free(entries[i].name);
    free(entries);
}

int ar_list_dir_in_root(const char *root, const char *rel_dir, size_t max_entries,
                        ar_dir_entry **entries_out, size_t *count_out, int *truncated_out) {
    if (!entries_out || !count_out || max_entries == 0) {
        errno = EINVAL;
        return -1;
    }
    *entries_out = NULL;
    *count_out = 0;
    if (truncated_out)
        *truncated_out = 0;
    int fd = ar_open_dir_in_root(root, rel_dir);
    if (fd < 0)
        return -1;
    DIR *dp = fdopendir(fd);
    if (!dp) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    int dfd = dirfd(dp);
    ar_dir_entry *list = NULL;
    size_t count = 0, cap = 0;
    int truncated = 0;
    int code = 0;
    for (;;) {
        errno = 0;
        struct dirent *ent = readdir(dp);
        if (!ent) {
            if (errno != 0)
                code = errno;
            break;
        }
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0)
            continue;
        if (count >= max_entries) {
            truncated = 1;
            break;
        }
        struct stat st;
        if (fstatat(dfd, ent->d_name, &st, AT_SYMLINK_NOFOLLOW) < 0) {
            if (errno == ENOENT)
                continue;
            code = errno;
            break;
        }
        if (count == cap) {
            size_t next_cap = cap ? cap * 2 : 32;
            if (next_cap > max_entries)
                next_cap = max_entries;
            ar_dir_entry *grown = realloc(list, next_cap * sizeof(*list));
            if (!grown) {
                code = ENOMEM;
                break;
            }
            list = grown;
            cap = next_cap;
        }
        char *name_copy = strdup(ent->d_name);
        if (!name_copy) {
            code = ENOMEM;
            break;
        }
        char kind = 'o';
        uint64_t size_bytes = 0;
        if (S_ISLNK(st.st_mode)) {
            kind = 'l';
        } else if (S_ISDIR(st.st_mode)) {
            kind = 'd';
        } else if (S_ISREG(st.st_mode)) {
            kind = 'f';
            size_bytes = st.st_size >= 0 ? (uint64_t)st.st_size : 0;
        }
        list[count].name = name_copy;
        list[count].kind = kind;
        list[count].size_bytes = size_bytes;
        list[count].mtime = (int64_t)st.st_mtime;
        count += 1;
    }
    closedir(dp);
    if (code) {
        ar_free_dir_entries(list, count);
        errno = code;
        return -1;
    }
    *entries_out = list;
    *count_out = count;
    if (truncated_out)
        *truncated_out = truncated;
    return 0;
}

static int split_rel_path(const char *rel_path, char **dir_out, char **leaf_out) {
    if (!rel_path || !*rel_path || rel_path[0] == '/') {
        errno = EINVAL;
        return -1;
    }
    const char *slash = strrchr(rel_path, '/');
    if (!slash) {
        if (!valid_single_name(rel_path)) {
            errno = EINVAL;
            return -1;
        }
        *dir_out = strdup("");
        *leaf_out = strdup(rel_path);
    } else {
        const char *leaf = slash + 1;
        if (!valid_single_name(leaf) || slash == rel_path) {
            errno = EINVAL;
            return -1;
        }
        size_t dir_len = (size_t)(slash - rel_path);
        *dir_out = malloc(dir_len + 1);
        *leaf_out = strdup(leaf);
        if (*dir_out) {
            memcpy(*dir_out, rel_path, dir_len);
            (*dir_out)[dir_len] = '\0';
        }
    }
    if (!*dir_out || !*leaf_out) {
        int saved = errno ? errno : ENOMEM;
        free(*dir_out);
        free(*leaf_out);
        *dir_out = NULL;
        *leaf_out = NULL;
        errno = saved;
        return -1;
    }
    return 0;
}

int ar_open_read_in_root(const char *root, const char *rel_path, uint64_t *out_size) {
    char *rel_dir = NULL, *leaf = NULL;
    if (split_rel_path(rel_path, &rel_dir, &leaf) < 0)
        return -1;
    int parent = open_rel_dir_in_root(root, rel_dir);
    if (parent < 0) {
        int saved = errno;
        free(rel_dir);
        free(leaf);
        errno = saved;
        return -1;
    }
    int fd = openat(parent, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    int saved = errno;
    close(parent);
    free(rel_dir);
    free(leaf);
    if (fd < 0) {
        errno = saved;
        return -1;
    }
    struct stat st;
    if (fstat(fd, &st) < 0) {
        saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    if (!S_ISREG(st.st_mode)) {
        close(fd);
        errno = S_ISDIR(st.st_mode) ? EISDIR : EINVAL;
        return -1;
    }
    if (out_size)
        *out_size = st.st_size >= 0 ? (uint64_t)st.st_size : 0;
    return fd;
}

int ar_commit_file_in_root(const char *tmp_path, const char *root, const char *rel_dir, const char *filename,
                           int create_only) {
    if (!tmp_path || !valid_single_name(filename)) {
        errno = EINVAL;
        return -1;
    }
    char *tmp_storage = NULL, *tmp_name = NULL;
    int tmp_dir = parent_directory(tmp_path, &tmp_storage, &tmp_name);
    if (tmp_dir < 0)
        return -1;
    int dest_dir = open_rel_dir_in_root(root, rel_dir);
    if (dest_dir < 0) {
        int saved = errno;
        close(tmp_dir);
        free(tmp_storage);
        errno = saved;
        return -1;
    }
    int code = 0;
    struct stat existing;
    if (fstatat(dest_dir, filename, &existing, AT_SYMLINK_NOFOLLOW) == 0) {
        if (create_only) {
            code = EEXIST;
        } else if (S_ISLNK(existing.st_mode)) {
            code = ELOOP;
        } else if (!S_ISREG(existing.st_mode)) {
            code = S_ISDIR(existing.st_mode) ? EISDIR : EINVAL;
        }
    } else if (errno != ENOENT) {
        code = errno;
    }
    if (!code) {
        if (create_only) {
#if defined(__linux__) && defined(RENAME_NOREPLACE)
            if (renameat2(tmp_dir, tmp_name, dest_dir, filename, RENAME_NOREPLACE) < 0) {
                if (errno == ENOSYS || errno == EINVAL) {
                    if (linkat(tmp_dir, tmp_name, dest_dir, filename, 0) < 0)
                        code = errno;
                    else
                        unlinkat(tmp_dir, tmp_name, 0);
                } else {
                    code = errno;
                }
            }
#else
            if (linkat(tmp_dir, tmp_name, dest_dir, filename, 0) < 0)
                code = errno;
            else
                unlinkat(tmp_dir, tmp_name, 0);
#endif
        } else if (renameat(tmp_dir, tmp_name, dest_dir, filename) < 0) {
            code = errno;
        }
    }
    close(dest_dir);
    close(tmp_dir);
    free(tmp_storage);
    if (code) {
        errno = code;
        return -1;
    }
    return 0;
}

int ar_mkdir_in_root(const char *root, const char *rel_dir, const char *name, int exist_ok) {
    if (!valid_single_name(name)) {
        errno = EINVAL;
        return -1;
    }
    int parent = open_rel_dir_in_root(root, rel_dir);
    if (parent < 0)
        return -1;
    int code = 0;
    if (mkdirat(parent, name, 0755) < 0) {
        if (errno == EEXIST && exist_ok) {
            struct stat st;
            if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                if (!S_ISDIR(st.st_mode))
                    code = S_ISLNK(st.st_mode) ? ELOOP : ENOTDIR;
            } else {
                code = errno;
            }
        } else {
            code = errno;
        }
    }
    close(parent);
    if (code) {
        errno = code;
        return -1;
    }
    return 0;
}

int ar_remove_in_root(const char *root, const char *rel_path) {
    char *rel_dir = NULL, *leaf = NULL;
    if (split_rel_path(rel_path, &rel_dir, &leaf) < 0)
        return -1;
    int parent = open_rel_dir_in_root(root, rel_dir);
    if (parent < 0) {
        int saved = errno;
        free(rel_dir);
        free(leaf);
        errno = saved;
        return -1;
    }
    int code = 0;
    struct stat st;
    if (fstatat(parent, leaf, &st, AT_SYMLINK_NOFOLLOW) < 0) {
        code = errno;
    } else if (S_ISLNK(st.st_mode)) {
        code = ELOOP;
    } else if (S_ISREG(st.st_mode)) {
        if (unlinkat(parent, leaf, 0) < 0)
            code = errno;
    } else if (S_ISDIR(st.st_mode)) {
        if (unlinkat(parent, leaf, AT_REMOVEDIR) < 0)
            code = errno;
    } else {
        code = EINVAL;
    }
    close(parent);
    free(rel_dir);
    free(leaf);
    if (code) {
        errno = code;
        return -1;
    }
    return 0;
}

char *ar_read_file(const char *path, size_t limit, size_t *length) {
    char *storage = NULL, *name;
    int directory = parent_directory(path, &storage, &name);
    if (directory < 0)
        return NULL;
    int fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    int code = fd < 0 ? errno : 0;
    close(directory);
    free(storage);
    if (code) {
        errno = code;
        return NULL;
    }
    struct stat metadata;
    if (fstat(fd, &metadata) < 0)
        code = errno;
    else if (!S_ISREG(metadata.st_mode))
        code = EINVAL;
    if (limit > 16 * 1024 * 1024)
        code = EFBIG;
    char *result = code ? NULL : malloc(limit + 2);
    if (!result && !code)
        code = ENOMEM;
    size_t used = 0;
    while (!code && used <= limit) {
        ssize_t n = read(fd, result + used, limit + 1 - used);
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0) {
            code = errno;
            break;
        }
        if (!n)
            break;
        used += (size_t)n;
    }
    close(fd);
    if (code) {
        free(result);
        errno = code;
        return NULL;
    }
    result[used] = 0;
    *length = used;
    return result;
}
int ar_atomic_write(const char *path, const char *content, size_t size, int create_only) {
    char *storage = NULL, *name;
    int directory = parent_directory(path, &storage, &name), fd = -1, code = 0;
    char temporary[96] = "";
    struct stat previous;
    if (directory < 0)
        return -1;
    int exists = fstatat(directory, name, &previous, AT_SYMLINK_NOFOLLOW) == 0;
    if (exists) {
        if (!S_ISREG(previous.st_mode) || create_only) {
            code = create_only ? EEXIST : EINVAL;
            goto finished;
        }
    } else if (errno != ENOENT) {
        code = errno;
        goto finished;
    }
    unsigned long seq = atomic_fetch_add_explicit(&temp_sequence, 1, memory_order_relaxed);
    for (int attempt = 0; attempt < 1000; ++attempt) {
        snprintf(temporary, sizeof(temporary), ".agent-patch-%ld-%lu-%d", (long)getpid(), seq, attempt);
        fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
        if (fd >= 0 || errno != EEXIST)
            break;
    }
    if (fd < 0) {
        code = errno;
        temporary[0] = '\0';
        goto finished;
    }
    if (exists && fchmod(fd, previous.st_mode & 0777) < 0) {
        code = errno;
        goto finished;
    }
    for (size_t position = 0; position < size;) {
        ssize_t count = write(fd, content + position, size - position);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0) {
            code = errno ? errno : EIO;
            goto finished;
        }
        position += (size_t)count;
    }
    if (close(fd) < 0) {
        fd = -1;
        code = errno;
        goto finished;
    }
    fd = -1;
    if (create_only) {
        if (linkat(directory, temporary, directory, name, 0) < 0)
            code = errno;
    } else if (renameat(directory, temporary, directory, name) < 0) {
        code = errno;
    } else {
        temporary[0] = '\0';
    }
finished:
    if (fd >= 0)
        close(fd);
    if (temporary[0])
        unlinkat(directory, temporary, 0);
    close(directory);
    free(storage);
    if (code) {
        errno = code;
        return -1;
    }
    return 0;
}

int ar_remove_file(const char *path) {
    char *storage = NULL, *name;
    int directory = parent_directory(path, &storage, &name);
    if (directory < 0)
        return -1;
    struct stat metadata;
    int result = fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW);
    if (result == 0 && S_ISREG(metadata.st_mode))
        result = unlinkat(directory, name, 0);
    else {
        result = -1;
        errno = EINVAL;
    }
    int code = errno;
    close(directory);
    free(storage);
    if (result < 0) {
        errno = code;
        return -1;
    }
    return 0;
}

char *ar_temporary_file(const char *content, size_t length) {
    char path[] = "/tmp/skynet-agent-XXXXXX";
    int fd = mkstemp(path);
    if (fd < 0)
        return NULL;
    size_t used = 0;
    while (used < length) {
        ssize_t n = write(fd, content + used, length - used);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            int code = errno;
            close(fd);
            unlink(path);
            errno = code;
            return NULL;
        }
        used += (size_t)n;
    }
    close(fd);
    char *resolved = ar_realpath(path);
    if (!resolved) {
        int code = errno;
        unlink(path);
        errno = code;
    }
    return resolved;
}
int ar_inside(const char *path, const char *root) {
    size_t n = strlen(root);
    return !strcmp(root, "/") || (!strncmp(path, root, n) && (!path[n] || path[n] == '/'));
}
char *ar_resolve(const char *path, const char *base) {
    char *joined = NULL;
    if (*path == '/') {
        joined = strdup(path);
        if (!joined)
            return NULL;
    } else if (asprintf(&joined, "%s/%s", base, path) < 0)
        return NULL;
    char *normalized = calloc(strlen(joined) + 2, 1);
    if (!normalized) {
        free(joined);
        return NULL;
    }
    strcpy(normalized, "/");
    char *save = NULL;
    for (char *part = strtok_r(joined, "/", &save); part; part = strtok_r(NULL, "/", &save)) {
        if (!strcmp(part, "."))
            continue;
        if (!strcmp(part, "..")) {
            char *slash = strrchr(normalized, '/');
            if (slash != normalized)
                *slash = 0;
            else
                normalized[1] = 0;
            continue;
        }
        if (strlen(normalized) > 1)
            strcat(normalized, "/");
        strcat(normalized, part);
    }
    free(joined);
    char *resolved = ar_realpath(normalized);
    if (resolved) {
        free(normalized);
        return resolved;
    }
    if (errno != ENOENT) {
        free(normalized);
        return NULL;
    }
    char *slash = strrchr(normalized, '/');
    char *name = strdup(slash + 1);
    if (!name) {
        free(normalized);
        return NULL;
    }
    *slash = 0;
    char *parent = ar_resolve(*normalized ? normalized : "/", "/");
    char *result = NULL;
    if (parent) {
        if (asprintf(&result, "%s%s%s", parent, !strcmp(parent, "/") ? "" : "/", name) < 0)
            result = NULL;
    }
    free(normalized);
    free(name);
    free(parent);
    return result;
}
