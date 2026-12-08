#define _GNU_SOURCE
#include "agent_runtime.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

struct ar_process {
    pid_t pid;
    int input, output, error, control, done, code;
};

static int safe_fd(int fd) {
    if (fd < 0)
        return -1;
    int moved = fcntl(fd, F_DUPFD_CLOEXEC, 10);
    int saved = errno;
    close(fd);
    errno = saved;
    return moved;
}

static int pair(int result[2]) {
    int sockets[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) < 0)
        return -1;
    result[0] = safe_fd(sockets[0]);
    result[1] = safe_fd(sockets[1]);
    return result[0] < 0 || result[1] < 0 ? -1 : 0;
}

int ar_poll(ar_process *p, int *exit_code) {
    if (!p->done) {
        int status;
        pid_t result = waitpid(p->pid, &status, WNOHANG);
        if (result == p->pid) {
            p->done = 1;
            p->code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        } else if (result < 0 && errno != EINTR)
            return -1;
    }
    if (p->done)
        *exit_code = p->code;
    return p->done;
}
void ar_terminate(ar_process *p) {
    if (p && p->control >= 0) {
        close(p->control);
        p->control = -1;
    }
}
void ar_close(ar_process *p) {
    if (!p)
        return;
    ar_terminate(p);
    if (p->input >= 0)
        close(p->input);
    if (p->output >= 0)
        close(p->output);
    if (p->error >= 0)
        close(p->error);
    if (!p->done) {
        int status;
        while (waitpid(p->pid, &status, 0) < 0 && errno == EINTR) {
        }
    }
    free(p);
}
void ar_take_fds(ar_process *p, int *output, int *errors) {
    *output = p->output;
    *errors = p->error;
    p->output = p->error = -1;
}
int ar_take_stdin_fd(ar_process *p) {
    int fd = p->input;
    p->input = -1;
    return fd;
}

static ar_process *spawn_internal(const char *launcher, const char *cwd, const char *const *argv,
                                  const char *const *env, int with_stdin) {
    size_t argc = 0;
    while (argv[argc]) {
        if (++argc > 256) {
            errno = E2BIG;
            return NULL;
        }
    }
    char **args = calloc(argc + 3, sizeof(char *));
    if (!args)
        return NULL;
    args[0] = (char *)launcher;
    args[1] = (char *)cwd;
    for (size_t i = 0; i < argc; ++i)
        args[i + 2] = (char *)argv[i];
    int control[2] = {-1, -1}, output[2] = {-1, -1}, errors[2] = {-1, -1}, input_pair[2] = {-1, -1};
    int input_null = -1, code = 0, actions_ready = 0;
    posix_spawn_file_actions_t actions;
    if (pair(control) < 0 || pair(output) < 0 || pair(errors) < 0)
        goto failed;
    if (with_stdin) {
        if (pair(input_pair) < 0)
            goto failed;
    } else {
        input_null = safe_fd(open("/dev/null", O_RDONLY));
        if (input_null < 0)
            goto failed;
    }
    code = posix_spawn_file_actions_init(&actions);
    if (code) {
        errno = code;
        goto failed;
    }
    actions_ready = 1;
    int child_stdin = with_stdin ? input_pair[1] : input_null;
    if ((code = posix_spawn_file_actions_adddup2(&actions, child_stdin, 0)) ||
        (code = posix_spawn_file_actions_adddup2(&actions, output[1], 1)) ||
        (code = posix_spawn_file_actions_adddup2(&actions, errors[1], 2)) ||
        (code = posix_spawn_file_actions_adddup2(&actions, control[1], 3))) {
        errno = code;
        goto failed;
    }
    pid_t pid;
    code = posix_spawn(&pid, launcher, &actions, NULL, args, (char *const *)env);
    posix_spawn_file_actions_destroy(&actions);
    actions_ready = 0;
    if (code) {
        errno = code;
        goto failed;
    }
    close(control[1]);
    close(output[1]);
    if (with_stdin)
        close(input_pair[1]);
    else
        close(input_null);
    close(errors[1]);
    ar_process *p = malloc(sizeof(*p));
    if (!p) {
        int saved = errno;
        close(control[0]);
        close(output[0]);
        close(errors[0]);
        if (with_stdin)
            close(input_pair[0]);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {
        }
        free(args);
        errno = saved;
        return NULL;
    }
    *p = (ar_process){
        .pid = pid,
        .input = with_stdin ? input_pair[0] : -1,
        .output = output[0],
        .error = errors[0],
        .control = control[0],
    };
    if (p->input >= 0)
        fcntl(p->input, F_SETFL, fcntl(p->input, F_GETFL) | O_NONBLOCK);
    fcntl(p->output, F_SETFL, fcntl(p->output, F_GETFL) | O_NONBLOCK);
    fcntl(p->error, F_SETFL, fcntl(p->error, F_GETFL) | O_NONBLOCK);
    free(args);
    return p;
failed:
    code = errno;
    if (actions_ready)
        posix_spawn_file_actions_destroy(&actions);
    if (input_null >= 0)
        close(input_null);
    for (int i = 0; i < 2; ++i) {
        if (input_pair[i] >= 0)
            close(input_pair[i]);
        if (control[i] >= 0)
            close(control[i]);
        if (output[i] >= 0)
            close(output[i]);
        if (errors[i] >= 0)
            close(errors[i]);
    }
    free(args);
    errno = code;
    return NULL;
}

ar_process *ar_spawn(const char *launcher, const char *cwd, const char *const *argv, const char *const *env) {
    return spawn_internal(launcher, cwd, argv, env, 0);
}

ar_process *ar_spawn_with_stdin(const char *launcher, const char *cwd, const char *const *argv,
                                const char *const *env) {
    return spawn_internal(launcher, cwd, argv, env, 1);
}
