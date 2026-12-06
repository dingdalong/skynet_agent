#define _GNU_SOURCE
#include <errno.h>
#include <linux/landlock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

static void fail(const char *operation) {
    perror(operation);
    exit(125);
}

static void allow_tcp_ports(int rules, const char *ports) {
    if (!*ports) {
        fputs("Invalid workspace TCP port\n", stderr);
        exit(125);
    }
    for (;;) {
        if (*ports < '0' || *ports > '9') {
            fputs("Invalid workspace TCP port\n", stderr);
            exit(125);
        }
        char *end;
        errno = 0;
        unsigned long number = strtoul(ports, &end, 10);
        if (errno != 0 || end == ports || (*end && *end != ',') || number < 1 || number > 65535 ||
            number == 18000 || number == 18081 || number == 18082 || number == 18083) {
            fputs("Invalid workspace TCP port\n", stderr);
            exit(125);
        }
        struct landlock_net_port_attr port = {.port = number, .allowed_access = LANDLOCK_ACCESS_NET_CONNECT_TCP};
        if (syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_NET_PORT, &port, 0) != 0)
            fail("landlock network");
        if (!*end)
            break;
        ports = end + 1;
    }
}

int main(int argc, char **argv) {
    if (argc < 3)
        return 125;
    if (syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION) < 6) {
        fputs("Agent workspace requires Landlock ABI 6 or newer\n", stderr);
        return 125;
    }
    struct landlock_ruleset_attr policy = {
        .handled_access_fs = 0,
        .handled_access_net = LANDLOCK_ACCESS_NET_CONNECT_TCP,
        .scoped = LANDLOCK_SCOPE_SIGNAL | LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET,
    };
    int rules = syscall(SYS_landlock_create_ruleset, &policy, sizeof(policy), 0);
    if (rules < 0)
        fail("landlock_create_ruleset");
    int argument = 1;
    const char *ports = "53,80,443";
    if (argument < argc && !strncmp(argv[argument], "--tcp=", 6))
        ports = argv[argument++] + 6;
    if (argument >= argc || strcmp(argv[argument], "--") != 0 || ++argument >= argc)
        return 125;
    allow_tcp_ports(rules, ports);
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(SYS_landlock_restrict_self, rules, 0) != 0)
        fail("landlock_restrict_self");
    close(rules);
    execvp(argv[argument], argv + argument);
    fail("execvp");
}
