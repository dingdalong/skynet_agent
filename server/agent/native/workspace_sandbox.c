#define _GNU_SOURCE
#include <errno.h>
#include <linux/landlock.h>
#include <stdbool.h>
#include <stdint.h>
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

static bool parse_port_list(const char *ports, void (*on_port)(unsigned long port, void *ctx), void *ctx) {
    if (!ports || !*ports)
        return false;
    for (;;) {
        if (*ports < '0' || *ports > '9')
            return false;
        char *end;
        errno = 0;
        unsigned long number = strtoul(ports, &end, 10);
        if (errno != 0 || end == ports || (*end && *end != ',') || number < 1 || number > 65535)
            return false;
        on_port(number, ctx);
        if (!*end)
            return true;
        ports = end + 1;
    }
}

static void mark_blocked_port(unsigned long port, void *ctx) {
    uint8_t *blocked = (uint8_t *)ctx;
    blocked[port >> 3] |= (uint8_t)(1u << (port & 7u));
}

typedef struct {
    int rules;
    const uint8_t *blocked;
} AllowContext;

static void add_allowed_port(unsigned long port, void *ctx) {
    AllowContext *allow = (AllowContext *)ctx;
    if ((allow->blocked[port >> 3] & (uint8_t)(1u << (port & 7u))) != 0) {
        fputs("Invalid workspace TCP port\n", stderr);
        exit(125);
    }
    struct landlock_net_port_attr attr = {.port = port, .allowed_access = LANDLOCK_ACCESS_NET_CONNECT_TCP};
    if (syscall(SYS_landlock_add_rule, allow->rules, LANDLOCK_RULE_NET_PORT, &attr, 0) != 0)
        fail("landlock network");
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
    const char *blocked_spec = "18000,18081,18082,18083";
    while (argument < argc && strcmp(argv[argument], "--") != 0) {
        if (!strncmp(argv[argument], "--tcp=", 6)) {
            ports = argv[argument++] + 6;
        } else if (!strncmp(argv[argument], "--block=", 8)) {
            blocked_spec = argv[argument++] + 8;
        } else {
            return 125;
        }
    }
    if (argument >= argc || strcmp(argv[argument], "--") != 0 || ++argument >= argc)
        return 125;

    uint8_t blocked[8192] = {0};
    if (!parse_port_list(blocked_spec, mark_blocked_port, blocked)) {
        fputs("Invalid blocked workspace TCP port\n", stderr);
        return 125;
    }
    AllowContext allow = {.rules = rules, .blocked = blocked};
    if (!parse_port_list(ports, add_allowed_port, &allow)) {
        fputs("Invalid workspace TCP port\n", stderr);
        return 125;
    }
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(SYS_landlock_restrict_self, rules, 0) != 0)
        fail("landlock_restrict_self");
    close(rules);
    execvp(argv[argument], argv + argument);
    fail("execvp");
}
