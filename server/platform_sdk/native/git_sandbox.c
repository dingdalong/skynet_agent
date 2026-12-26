#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/landlock.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#define MAX_EXTRA_RULES 64

typedef struct {
    const char *path;
    bool writable;
} PathRule;

static void fail(const char *operation) {
    perror(operation);
    exit(125);
}

static uint64_t file_only_mask(void) {
    uint64_t mask = LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_READ_FILE;
#ifdef LANDLOCK_ACCESS_FS_TRUNCATE
    mask |= LANDLOCK_ACCESS_FS_TRUNCATE;
#endif
#ifdef LANDLOCK_ACCESS_FS_IOCTL_DEV
    mask |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
#endif
    return mask;
}

static uint64_t handled_fs_flags(void) {
    uint64_t flags = LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_READ_FILE |
                     LANDLOCK_ACCESS_FS_READ_DIR | LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REMOVE_FILE |
                     LANDLOCK_ACCESS_FS_MAKE_CHAR | LANDLOCK_ACCESS_FS_MAKE_DIR | LANDLOCK_ACCESS_FS_MAKE_REG |
                     LANDLOCK_ACCESS_FS_MAKE_SOCK | LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_MAKE_BLOCK |
                     LANDLOCK_ACCESS_FS_MAKE_SYM | LANDLOCK_ACCESS_FS_REFER;
#ifdef LANDLOCK_ACCESS_FS_TRUNCATE
    flags |= LANDLOCK_ACCESS_FS_TRUNCATE;
#endif
#ifdef LANDLOCK_ACCESS_FS_IOCTL_DEV
    flags |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
#endif
    return flags;
}

static uint64_t readonly_dir_flags(void) {
    return LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;
}

static void add_path_rule(int rules, const char *path, uint64_t access, bool required, bool must_be_dir) {
    int flags = O_PATH | O_CLOEXEC;
    if (must_be_dir) {
        flags |= O_DIRECTORY;
    }
    int fd = open(path, flags);
    if (fd < 0) {
        if (!required && (errno == ENOENT || errno == ENOTDIR)) {
            return;
        }
        fail(path);
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        fail("fstat");
    }
    uint64_t effective = access;
    if (!S_ISDIR(st.st_mode)) {
        effective &= file_only_mask();
    }
    struct landlock_path_beneath_attr attr = {
        .allowed_access = effective,
        .parent_fd = fd,
    };
    if (syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_PATH_BENEATH, &attr, 0) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        fail(path);
    }
    close(fd);
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fputs("Usage: git-sandbox [--project=<dir> --repo=<dir>] [--ro=<path>]... [--rw=<path>]... -- <cmd> [args...]\n",
              stderr);
        return 125;
    }

    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (abi < 6) {
        fputs("git-sandbox requires Landlock ABI 6 or newer\n", stderr);
        return 125;
    }

    const char *project_dir = NULL;
    const char *repo_dir = NULL;
    PathRule extra_rules[MAX_EXTRA_RULES];
    int extra_count = 0;

    int arg = 1;
    while (arg < argc && strcmp(argv[arg], "--") != 0) {
        if (strncmp(argv[arg], "--project=", 10) == 0) {
            project_dir = argv[arg++] + 10;
        } else if (strncmp(argv[arg], "--repo=", 7) == 0) {
            repo_dir = argv[arg++] + 7;
        } else if (strncmp(argv[arg], "--ro=", 5) == 0) {
            if (extra_count >= MAX_EXTRA_RULES) {
                fputs("Too many git-sandbox path rules\n", stderr);
                return 125;
            }
            const char *path = argv[arg++] + 5;
            if (path[0] != '/') {
                fputs("--ro path must be absolute\n", stderr);
                return 125;
            }
            extra_rules[extra_count++] = (PathRule){ .path = path, .writable = false };
        } else if (strncmp(argv[arg], "--rw=", 5) == 0) {
            if (extra_count >= MAX_EXTRA_RULES) {
                fputs("Too many git-sandbox path rules\n", stderr);
                return 125;
            }
            const char *path = argv[arg++] + 5;
            if (path[0] != '/') {
                fputs("--rw path must be absolute\n", stderr);
                return 125;
            }
            extra_rules[extra_count++] = (PathRule){ .path = path, .writable = true };
        } else {
            fputs("Unknown git-sandbox argument\n", stderr);
            return 125;
        }
    }
    if (arg >= argc || strcmp(argv[arg], "--") != 0 || ++arg >= argc) {
        fputs("Missing command after --\n", stderr);
        return 125;
    }
    if (project_dir || repo_dir) {
        if (!project_dir || project_dir[0] != '/' || !repo_dir || repo_dir[0] != '/') {
            fputs("Both --project and --repo must be absolute paths\n", stderr);
            return 125;
        }
    } else if (extra_count == 0) {
        fputs("At least one path rule (--project/--repo or --ro/--rw) is required\n", stderr);
        return 125;
    }

    uint64_t fs_rw = handled_fs_flags();
    uint64_t fs_ro_dir = readonly_dir_flags();
    uint64_t fs_ro_file = LANDLOCK_ACCESS_FS_READ_FILE;
    uint64_t fs_rw_file = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_WRITE_FILE;
#ifdef LANDLOCK_ACCESS_FS_TRUNCATE
    fs_rw_file |= LANDLOCK_ACCESS_FS_TRUNCATE;
#endif
#ifdef LANDLOCK_ACCESS_FS_IOCTL_DEV
    fs_rw_file |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
#endif

    struct landlock_ruleset_attr policy = {
        .handled_access_fs = fs_rw,
        .handled_access_net = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP,
        .scoped = LANDLOCK_SCOPE_SIGNAL | LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET,
    };
    int rules = (int)syscall(SYS_landlock_create_ruleset, &policy, sizeof(policy), 0);
    if (rules < 0) {
        fail("landlock_create_ruleset");
    }

    // 系统与工具链运行必需只读白名单（含 /dev/urandom 与可选 /dev/zero）
    add_path_rule(rules, "/usr", fs_ro_dir, true, true);
    add_path_rule(rules, "/bin", fs_ro_dir, false, true);
    add_path_rule(rules, "/lib", fs_ro_dir, false, true);
    add_path_rule(rules, "/lib64", fs_ro_dir, false, true);
    add_path_rule(rules, "/etc", fs_ro_dir, true, true);
    add_path_rule(rules, "/dev/urandom", fs_ro_file, true, false);
    add_path_rule(rules, "/dev/zero", fs_ro_file, false, false);

    // 严格读写白名单：仅 /dev/null 与显式授予的工作路径（绝不放行其他用户目录或共享 /tmp）
    add_path_rule(rules, "/dev/null", fs_rw_file, true, false);
    if (project_dir) {
        add_path_rule(rules, project_dir, fs_rw, true, true);
    }
    if (repo_dir) {
        add_path_rule(rules, repo_dir, fs_rw, true, true);
    }
    for (int i = 0; i < extra_count; i++) {
        uint64_t access = extra_rules[i].writable ? fs_rw : fs_ro_dir;
        add_path_rule(rules, extra_rules[i].path, access, true, false);
    }

    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(SYS_landlock_restrict_self, rules, 0) != 0) {
        fail("landlock_restrict_self");
    }
    close(rules);

    execvp(argv[arg], argv + arg);
    fail("execvp");
}
