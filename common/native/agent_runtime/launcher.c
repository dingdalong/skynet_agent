#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/* The launcher is single threaded; fork never duplicates a Skynet/Lua VM. */
int main(int argc, char **argv) {
    if (argc < 3)
        return 125;
    DIR *descriptors = opendir("/dev/fd");
    if (descriptors) {
        struct dirent *entry;
        while ((entry = readdir(descriptors))) {
            int fd = atoi(entry->d_name);
            if (fd >= 4 && fd != dirfd(descriptors))
                close(fd);
        }
        closedir(descriptors);
    } else {
        int closed_range = 0;
#if defined(__linux__) && defined(__NR_close_range)
        if (syscall(__NR_close_range, 4, ~0U, 0) == 0)
            closed_range = 1;
#endif
        if (!closed_range) {
            long open_max = sysconf(_SC_OPEN_MAX);
            int limit = (open_max > 0 && open_max <= 65536) ? (int)open_max : 65536;
            for (int fd = 4; fd < limit; ++fd)
                close(fd);
        }
    }
    pid_t child = fork();
    if (child < 0) {
        perror("process_launcher fork");
        return 125;
    }
    if (child == 0) {
        close(3);
        if (setsid() < 0)
            _exit(125);
        if (chdir(argv[1]) < 0) {
            perror("process_launcher chdir");
            _exit(125);
        }
        struct rlimit core = {0, 0};
        setrlimit(RLIMIT_CORE, &core);
        execv(argv[2], argv + 2);
        perror("process_launcher execv");
        _exit(127);
    }
    close(0);
    close(1);
    close(2);
    int status = 0, stopping = 0, killed = 0, grace = 0;
    for (;;) {
        pid_t waited = waitpid(child, &status, WNOHANG);
        if (waited == child)
            break;
        if (waited < 0 && errno != EINTR) {
            if (!stopping)
                close(3);
            return 125;
        }
        if (!stopping) {
            struct pollfd control = {.fd = 3, .events = POLLIN | POLLHUP};
            int ready = poll(&control, 1, 20);
            if (ready > 0) {
                char command;
                if ((control.revents & (POLLHUP | POLLERR)) || read(3, &command, 1) != 1 || command == 'T') {
                    stopping = 1;
                    close(3);
                    kill(-child, SIGTERM);
                    kill(child, SIGTERM);
                }
            }
        } else {
            poll(NULL, 0, 20);
            if (!killed && ++grace >= 10) {
                killed = 1;
                kill(-child, SIGKILL);
                kill(child, SIGKILL);
            }
        }
    }
    /* A shell exiting must not leave untracked background children behind. */
    kill(-child, SIGKILL);
    if (!stopping)
        close(3);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
