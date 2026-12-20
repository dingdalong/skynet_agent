#ifndef AGENT_RUNTIME_H
#define AGENT_RUNTIME_H
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
typedef struct ar_process ar_process;
typedef struct {
    char *name;
    char kind;
    uint64_t size_bytes;
    int64_t mtime;
} ar_dir_entry;
/* Returned buffers belong to the caller and must be released with ar_free. */
void ar_free(void *buffer);
char *ar_realpath(const char *path);
char *ar_read_file(const char *path, size_t limit, size_t *length);
int ar_open_dir_in_root(const char *root, const char *rel_dir);
int ar_list_dir_in_root(const char *root, const char *rel_dir, size_t max_entries,
                        ar_dir_entry **entries_out, size_t *count_out, int *truncated_out);
void ar_free_dir_entries(ar_dir_entry *entries, size_t count);
int ar_open_read_in_root(const char *root, const char *rel_path, uint64_t *out_size);
int ar_commit_file_in_root(const char *tmp_path, const char *root, const char *rel_dir, const char *filename,
                           int create_only);
int ar_mkdir_in_root(const char *root, const char *rel_dir, const char *name, int exist_ok);
int ar_remove_in_root(const char *root, const char *rel_path);
int ar_atomic_write(const char *path, const char *content, size_t length, int create_only);
int ar_remove_file(const char *path);
char *ar_temporary_file(const char *content, size_t length);
ar_process *ar_spawn(const char *launcher, const char *cwd, const char *const *argv, const char *const *env);
ar_process *ar_spawn_with_stdin(const char *launcher, const char *cwd, const char *const *argv, const char *const *env);
int ar_poll(ar_process *process, int *exit_code);
void ar_terminate(ar_process *process);
void ar_close(ar_process *process);
void ar_take_fds(ar_process *process, int *output, int *errors);
int ar_take_stdin_fd(ar_process *process);
char *ar_patch(const char *patch, const char *root);
char *ar_prepare_patch(const char *patch, const char *root);
char *ar_resolve(const char *path, const char *base);
int ar_inside(const char *path, const char *root);
#endif
