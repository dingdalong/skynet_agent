#define _GNU_SOURCE
#include "agent_runtime.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#define CHECK(value)                                                                                         \
    do {                                                                                                     \
        if (!(value)) {                                                                                      \
            fprintf(stderr, "runtime check failed at %d: %s\n", __LINE__, #value);                           \
            return 1;                                                                                        \
        }                                                                                                    \
    } while (0)
static int test_patch_diffs(const char *root) {
    char path[8192];
    snprintf(path, sizeof path, "%s/report.md", root);
    const char *before = "first\nheading\n| category |\nseparator\nextra\nspace\nmarker\nold\nlast\n";
    CHECK(!ar_atomic_write(path, before, strlen(before), 1));
    const char *patch = "*** Begin Patch\n*** Update File: report.md\n@@\n-| category |\n+dingdalong\n+| category |\n"
                        "@@\n-old\n+new\n*** End Patch";
    char *result = ar_prepare_patch(patch, root);
    CHECK(result && strstr(result, "\"ok\":true") && !strstr(result, "patch_diff"));
    ar_free(result);
    result = ar_patch(patch, root);
    CHECK(result && strstr(result, "\"ok\":true"));
    CHECK(strstr(result, "\"path\":\"report.md\",\"operation\":\"update\""));
    CHECK(strstr(result, "@@ -2,2 +2,3 @@\\u000a heading\\u000a+dingdalong\\u000a | category |\\u000a"));
    CHECK(strstr(result, "@@ -7,3 +8,3 @@\\u000a marker\\u000a-old\\u000a+new\\u000a last\\u000a"));
    ar_free(result);
    result = ar_patch("*** Begin Patch\n*** Update File: report.md\n@@\n-new\n+new\n*** End Patch", root);
    CHECK(result && strstr(result, "\"unified_diff\":\"\""));
    ar_free(result);
    CHECK(!ar_remove_file(path));

    CHECK(!ar_atomic_write(path, "heading\nsame\nend\n", 17, 1));
    result = ar_patch("*** Begin Patch\n*** Update File: report.md\n@@\n heading\n+same\n same\n end\n*** End Patch", root);
    CHECK(result && strstr(result, "@@ -1,2 +1,3 @@\\u000a heading\\u000a+same\\u000a same\\u000a"));
    ar_free(result);
    result = ar_patch("*** Begin Patch\n*** Update File: report.md\n@@\n heading\n same\n-same\n end\n*** End Patch", root);
    CHECK(result && strstr(result, "@@ -2,3 +2,2 @@\\u000a same\\u000a-same\\u000a end\\u000a"));
    ar_free(result);
    CHECK(!ar_remove_file(path));

    CHECK(!ar_atomic_write(path, "a\nb", 3, 1));
    result = ar_patch("*** Begin Patch\n*** Update File: report.md\n@@\n-b\n*** End Patch", root);
    CHECK(result && strstr(result, "@@ -1,2 +1,1 @@\\u000a-a\\u000a-b\\u000a\\\\ No newline"));
    ar_free(result);
    CHECK(!ar_remove_file(path));
    CHECK(!ar_atomic_write(path, "a\n\nb", 4, 1));
    result = ar_patch("*** Begin Patch\n*** Update File: report.md\n@@\n-b\n*** End Patch", root);
    CHECK(result && strstr(result, "@@ -1,3 +1,1 @@\\u000a a\\u000a-\\u000a-b"));
    ar_free(result);
    CHECK(!ar_remove_file(path));

    result = ar_patch("*** Begin Patch\n*** Add File: report.md\n+new file\n"
                      "*** Add File: report.md/child\n+cannot write below a file\n*** End Patch", root);
    CHECK(result && strstr(result, "\"ok\":false") && strstr(result, "@@ -0,0 +1,1 @@"));
    CHECK(!strstr(result, "cannot write below a file"));
    ar_free(result);
    result = ar_patch("*** Begin Patch\n*** Delete File: report.md\n*** End Patch", root);
    CHECK(result && strstr(result, "\"operation\":\"delete\"") && strstr(result, "@@ -1,1 +0,0 @@\\u000a-new file"));
    ar_free(result);

    char big[50 * 1024];
    memset(big, 'a', sizeof(big));
    CHECK(!ar_atomic_write(path, big, sizeof(big), 1));
    result = ar_patch("*** Begin Patch\n*** Delete File: report.md\n*** End Patch", root);
    CHECK(result && strstr(result, "\"ok\":true") && strstr(result, "\"patch_diff_omitted\":true") && access(path, F_OK));
    ar_free(result);
    return 0;
}
int main(int argc, char **argv) {
    CHECK(argc == 2);
    char template[] = "/tmp/skynet-core-XXXXXX";
    CHECK(mkdtemp(template));
    char *root = ar_realpath(template);
    CHECK(root);
    CHECK(!test_patch_diffs(root));
    {
        /* 描述符级安全原语单测：防符号链接目录/叶子偷换、create_only 冲突、mkdir_in_root(exist_ok)、删非空目录、删项目根与不存在的 root。 */
        char proj[4096], outside[4096], tmp_dir[4096];
        char tmp_file[8192], sym_dir[8192], sym_leaf[8192];
        CHECK((size_t)snprintf(proj, sizeof proj, "%s/proj", root) < sizeof proj);
        CHECK((size_t)snprintf(outside, sizeof outside, "%s/outside", root) < sizeof outside);
        CHECK((size_t)snprintf(tmp_dir, sizeof tmp_dir, "%s/tmp", root) < sizeof tmp_dir);
        CHECK(!mkdir(proj, 0755));
        CHECK(!mkdir(outside, 0755));
        CHECK(!mkdir(tmp_dir, 0755));

        /* mkdir_in_root: 创建、exist_ok=1 对已存在真目录成功、exist_ok=0 返 EEXIST、同名文件/符号链接拒访。 */
        CHECK(!ar_mkdir_in_root(proj, "", ".skynet-attachments", 1));
        CHECK(!ar_mkdir_in_root(proj, "", ".skynet-attachments", 1));
        errno = 0;
        CHECK(ar_mkdir_in_root(proj, "", ".skynet-attachments", 0) == -1 && errno == EEXIST);
        CHECK(!ar_mkdir_in_root(proj, "", "sub", 0));

        snprintf(tmp_file, sizeof tmp_file, "%s/upload-1.tmp", tmp_dir);
        CHECK(!ar_atomic_write(tmp_file, "hello-world", 11, 1));
        CHECK(!ar_commit_file_in_root(tmp_file, proj, ".skynet-attachments", "a1-note.txt", 1));
        CHECK(access(tmp_file, F_OK) == -1);

        /* 同名文件时 mkdir_in_root(exist_ok=1) 拒绝（ENOTDIR）。 */
        errno = 0;
        CHECK(ar_mkdir_in_root(proj, ".skynet-attachments", "a1-note.txt", 1) == -1 && errno == ENOTDIR);

        /* create_only=1 冲突返 EEXIST 且不覆盖；create_only=0 原子覆盖。 */
        snprintf(tmp_file, sizeof tmp_file, "%s/upload-2.tmp", tmp_dir);
        CHECK(!ar_atomic_write(tmp_file, "second", 6, 1));
        errno = 0;
        CHECK(ar_commit_file_in_root(tmp_file, proj, ".skynet-attachments", "a1-note.txt", 1) == -1 && errno == EEXIST);
        CHECK(!ar_commit_file_in_root(tmp_file, proj, ".skynet-attachments", "a1-note.txt", 0));

        /* open_read_in_root 读取提交后的文件并核对大小与字节。 */
        uint64_t rsize = 0;
        int rfd = ar_open_read_in_root(proj, ".skynet-attachments/a1-note.txt", &rsize);
        CHECK(rfd >= 0 && rsize == 6);
        char rbuf[16] = "";
        CHECK(read(rfd, rbuf, sizeof rbuf) == 6 && !memcmp(rbuf, "second", 6));
        close(rfd);

        /* 符号链接目录与叶子符号链接均被阻断。 */
        snprintf(sym_dir, sizeof sym_dir, "%s/escape-dir", proj);
        CHECK(!symlink(outside, sym_dir));
        errno = 0;
        CHECK(ar_mkdir_in_root(proj, "", "escape-dir", 1) == -1 && errno == ELOOP);
        snprintf(tmp_file, sizeof tmp_file, "%s/upload-3.tmp", tmp_dir);
        CHECK(!ar_atomic_write(tmp_file, "evil", 4, 1));
        CHECK(ar_commit_file_in_root(tmp_file, proj, "escape-dir", "pwn.txt", 0) == -1);
        CHECK(ar_open_read_in_root(proj, "../outside/x", &rsize) == -1);
        snprintf(sym_leaf, sizeof sym_leaf, "%s/sub/leaf-link", proj);
        CHECK(!symlink(outside, sym_leaf));
        CHECK(ar_open_read_in_root(proj, "sub/leaf-link", &rsize) == -1);
        CHECK(ar_commit_file_in_root(tmp_file, proj, "sub", "leaf-link", 0) == -1);
        CHECK(ar_remove_in_root(proj, "sub/leaf-link") == -1);

        /* list_dir_in_root: 识别目录/普通文件/符号链接，支持截断标记并拒绝符号链接目录与越界路径。 */
        {
            ar_dir_entry *entries = NULL;
            size_t count = 0;
            int truncated = 0;
            CHECK(!ar_list_dir_in_root(proj, "", 100, &entries, &count, &truncated));
            CHECK(count == 3 && truncated == 0);
            int saw_att = 0, saw_sub = 0, saw_link = 0;
            for (size_t i = 0; i < count; ++i) {
                if (strcmp(entries[i].name, ".skynet-attachments") == 0) {
                    CHECK(entries[i].kind == 'd');
                    saw_att = 1;
                } else if (strcmp(entries[i].name, "sub") == 0) {
                    CHECK(entries[i].kind == 'd');
                    saw_sub = 1;
                } else if (strcmp(entries[i].name, "escape-dir") == 0) {
                    CHECK(entries[i].kind == 'l');
                    saw_link = 1;
                }
            }
            CHECK(saw_att && saw_sub && saw_link);
            ar_free_dir_entries(entries, count);

            /* 截断上限测试。 */
            CHECK(!ar_list_dir_in_root(proj, "", 2, &entries, &count, &truncated));
            CHECK(count == 2 && truncated == 1);
            ar_free_dir_entries(entries, count);

            /* 子目录包含普通文件与符号链接。 */
            CHECK(!ar_list_dir_in_root(proj, ".skynet-attachments", 10, &entries, &count, &truncated));
            CHECK(count == 1 && truncated == 0 && strcmp(entries[0].name, "a1-note.txt") == 0 &&
                  entries[0].kind == 'f' && entries[0].size_bytes == 6);
            ar_free_dir_entries(entries, count);

            /* 拒绝打开符号链接目录与 .. 路径。 */
            errno = 0;
            CHECK(ar_list_dir_in_root(proj, "escape-dir", 10, &entries, &count, &truncated) == -1 &&
                  (errno == ELOOP || errno == ENOTDIR));
            CHECK(ar_list_dir_in_root(proj, "../outside", 10, &entries, &count, &truncated) == -1);
        }

        unlink(sym_leaf);
        unlink(sym_dir);
        unlink(tmp_file);

        /* 非空目录拒绝删除，清空后可删；项目根不可删；已删项目 root 不重建。 */
        errno = 0;
        CHECK(ar_remove_in_root(proj, ".skynet-attachments") == -1 && (errno == ENOTEMPTY || errno == EEXIST));
        CHECK(ar_remove_in_root(proj, "") == -1);
        CHECK(ar_remove_in_root(proj, ".") == -1);
        CHECK(!ar_remove_in_root(proj, ".skynet-attachments/a1-note.txt"));
        CHECK(!ar_remove_in_root(proj, ".skynet-attachments"));
        CHECK(!ar_remove_in_root(proj, "sub"));
        CHECK(!rmdir(proj));
        snprintf(tmp_file, sizeof tmp_file, "%s/upload-4.tmp", tmp_dir);
        CHECK(!ar_atomic_write(tmp_file, "ghost", 5, 1));
        errno = 0;
        CHECK(ar_commit_file_in_root(tmp_file, proj, "", "ghost.txt", 1) == -1 && errno == ENOENT);
        CHECK(access(proj, F_OK) == -1);
        unlink(tmp_file);
        rmdir(tmp_dir);
        rmdir(outside);
    }
    char file[8192], link[8192], moved[8192];
    snprintf(file, sizeof file, "%s/first", root);
    snprintf(link, sizeof link, "%s/link", root);
    snprintf(moved, sizeof moved, "%s/moved", root);
    CHECK(!ar_atomic_write(file, "a\r\nb\r\n", 6, 1));
    CHECK(ar_atomic_write(file, "overwrite", 9, 1) == -1);
    CHECK(!symlink(file, link));
    CHECK(ar_atomic_write(link, "bad", 3, 0) == -1);
    size_t length;
    CHECK(!ar_read_file(link, 128, &length));
    char missing_parent[8192];
    snprintf(missing_parent, sizeof missing_parent, "%s/nonexistent-dir/file", root);
    errno = 0;
    CHECK(!ar_read_file(missing_parent, 128, &length) && errno == ENOENT);
    char *rejected =
        ar_prepare_patch("*** Begin Patch\n*** Update File: link\n@@\n-a\n+bad\n*** End Patch", root);
    CHECK(rejected && strstr(rejected, "\"ok\":false"));
    ar_free(rejected);
    const char *patch =
        "*** Begin Patch\n*** Update File: first\n*** Move to: moved\n@@\n a\n-b\n+c\n*** End Patch\n";
    char *result = ar_prepare_patch(patch, root);
    CHECK(result && strstr(result, "\"ok\":true"));
    ar_free(result);
    CHECK(!access(file, F_OK) && access(moved, F_OK));
    result = ar_patch(patch, root);
    CHECK(result && strstr(result, "\"ok\":true"));
    CHECK(strstr(result, "\"move_to\":\"moved\"") && strstr(result, "@@ -1,2 +1,2 @@"));
    ar_free(result);
    char *text = ar_read_file(moved, 128, &length);
    CHECK(text && length == 6 && !memcmp(text, "a\r\nc\r\n", 6));
    ar_free(text);
    result = ar_patch(
        "*** Begin Patch\n*** Add File: safe\n+one\n*** Add File: ../outside\n+no\n*** End Patch", root);
    CHECK(result && strstr(result, "\"ok\":false"));
    ar_free(result);
    snprintf(file, sizeof file, "%s/safe", root);
    CHECK(access(file, F_OK));
    result = ar_patch(
        "*** Begin Patch\n*** Add File: safe\n+你好\n*** Update File: missing\n@@\n-old\n+new\n*** End Patch",
        root);
    CHECK(result && strstr(result, "\"ok\":false") && access(file, F_OK));
    ar_free(result);
    result = ar_patch("*** Begin Patch\n*** Add File: safe\n+one\n*** Add File: safe\n+two\n*** End Patch",
                      root);
    CHECK(result && strstr(result, "\"ok\":false") && access(file, F_OK));
    ar_free(result);
    result = ar_patch("*** Begin Patch\n*** Add File: safe\n+你好\n*** Delete File: moved\n*** End Patch",
                      root);
    CHECK(result && strstr(result, "\"ok\":true"));
    ar_free(result);
    text = ar_read_file(file, 128, &length);
    CHECK(text && !strcmp(text, "你好\n") && access(moved, F_OK));
    ar_free(text);
    result = ar_patch("*** Begin Patch\n*** Add File: safe\n+overwrite\n*** End Patch", root);
    CHECK(result && strstr(result, "\"ok\":false"));
    ar_free(result);
    const char *command[] = {"/bin/bash", "-c", "printf core-ok", NULL};
    const char *env[] = {"PATH=/usr/bin:/bin", NULL};
    ar_process *process = ar_spawn(argv[1], root, command, env);
    CHECK(process);
    int out_fd = -1, err_fd = -1;
    ar_take_fds(process, &out_fd, &err_fd);
    CHECK(out_fd >= 0 && err_fd >= 0);
    int code = 0, done = 0;
    char output[128] = "";
    size_t used = 0;
    for (int i = 0; i < 1000; ++i) {
        ssize_t n = read(out_fd, output + used, sizeof output - 1 - used);
        if (n > 0)
            used += (size_t)n;
        done = ar_poll(process, &code);
        if (done) {
            ssize_t tail = read(out_fd, output + used, sizeof output - 1 - used);
            if (tail > 0)
                used += (size_t)tail;
            break;
        }
        usleep(1000);
    }
    close(out_fd);
    close(err_fd);
    CHECK(done == 1 && code == 0 && !strcmp(output, "core-ok"));
    ar_close(process);
    const char *graceful[] = {"/bin/bash", "-c",
                              "trap 'sleep 0.08; exit 42' TERM; printf ready; while :; do sleep 0.02; done", NULL};
    process = ar_spawn(argv[1], root, graceful, env);
    CHECK(process);
    ar_take_fds(process, &out_fd, &err_fd);
    char ready_buf[16] = "";
    size_t ready_used = 0;
    for (int i = 0; i < 1000 && ready_used < 5; ++i) {
        ssize_t n = read(out_fd, ready_buf + ready_used, sizeof ready_buf - 1 - ready_used);
        if (n > 0)
            ready_used += (size_t)n;
        else
            usleep(1000);
    }
    CHECK(ready_used == 5 && !strcmp(ready_buf, "ready"));
    ar_terminate(process);
    done = 0;
    for (int i = 0; i < 1000; ++i) {
        done = ar_poll(process, &code);
        if (done)
            break;
        usleep(1000);
    }
    close(out_fd);
    close(err_fd);
    CHECK(done == 1 && code == 42);
    ar_close(process);
    const char *stubborn[] = {"/bin/bash", "-c", "trap '' TERM; printf up; while :; do sleep 0.05; done", NULL};
    process = ar_spawn(argv[1], root, stubborn, env);
    CHECK(process);
    ar_take_fds(process, &out_fd, &err_fd);
    ready_used = 0;
    for (int i = 0; i < 1000 && ready_used < 2; ++i) {
        ssize_t n = read(out_fd, ready_buf + ready_used, 2 - ready_used);
        if (n > 0)
            ready_used += (size_t)n;
        else
            usleep(1000);
    }
    CHECK(ready_used == 2);
    ar_terminate(process);
    done = 0;
    for (int i = 0; i < 2000; ++i) {
        done = ar_poll(process, &code);
        if (done)
            break;
        usleep(1000);
    }
    close(out_fd);
    close(err_fd);
    CHECK(done == 1 && code == 128 + 9);
    ar_close(process);

    /* 流式写入 stdin 并在关闭写端后触发子进程观察 EOF 正常退出。 */
    const char *echo_stdin[] = {"/bin/bash", "-c", "IFS= read -r line; printf 'stdin:%s' \"$line\"; cat >/dev/null",
                                NULL};
    process = ar_spawn_with_stdin(argv[1], root, echo_stdin, env);
    CHECK(process);
    int in_fd = ar_take_stdin_fd(process);
    CHECK(in_fd >= 0);
    CHECK(ar_take_stdin_fd(process) == -1);
    ar_take_fds(process, &out_fd, &err_fd);
    CHECK(out_fd >= 0 && err_fd >= 0);
    const char *msg = "hello-stream\n";
    CHECK(write(in_fd, msg, strlen(msg)) == (ssize_t)strlen(msg));
    memset(output, 0, sizeof output);
    used = 0;
    for (int i = 0; i < 1000 && used < strlen("stdin:hello-stream"); ++i) {
        ssize_t n = read(out_fd, output + used, sizeof output - 1 - used);
        if (n > 0)
            used += (size_t)n;
        else
            usleep(1000);
    }
    CHECK(!strcmp(output, "stdin:hello-stream"));
    /* 未关闭 stdin 前 cat 仍等待输入。 */
    CHECK(ar_poll(process, &code) == 0);
    close(in_fd);
    done = 0;
    for (int i = 0; i < 1000; ++i) {
        done = ar_poll(process, &code);
        if (done)
            break;
        usleep(1000);
    }
    close(out_fd);
    close(err_fd);
    CHECK(done == 1 && code == 0);
    ar_close(process);

    unlink(link);
    unlink(moved);
    unlink(file);
    rmdir(root);
    ar_free(root);
    puts("Shared C runtime: files, patches, process I/O and cancellation passed");
    return 0;
}
