/*
 * HonorSchedulerUnlock - touchfix helper (touch_rate_fix, v2.6.0)
 *
 * Talks to the Honor aptouch daemon through libthpinterface.so's
 * thp_runCommand() and toggles the TSA "high-rate game" scenario bit (0x4).
 * On LDY-AN00 / MagicOS 11 TSA_ScenarioProcess then selects the project's
 * high scan rate (TSA prm+0x12b0 = 300 Hz; supported list 120/180/240/300).
 *
 * TSA's command tokenizer stores the first argument separately from the
 * remaining '#'-separated tokens; the Enable/DisableScenario handlers read the
 * latter, so the single numeric argument is passed as "x#4" (proven live:
 * THP_EnableScenario x#4 -> OK#5, runtime rate 120 -> 300).
 *
 * usage: thpctl on|off|ensure|get
 *   on     assert scenario bit 0x4
 *   off    clear scenario bit 0x4
 *   ensure assert only if the bit is not already set (no write when on)
 *   get    print THP_GetScenarios reply (e.g. OK#5)
 * exit status 0 on success/bit set, 1 otherwise.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

typedef const char *(*thp_run_t)(const char *, const char *);

static thp_run_t g_run;

static const char *do_cmd(const char *cmd, const char *arg) {
    return g_run ? g_run(cmd, arg) : NULL;
}

static int parse_scenarios(const char *r, unsigned long *out) {
    if (!r || strncmp(r, "OK#", 3) != 0) return -1;
    char *end = NULL;
    unsigned long v = strtoul(r + 3, &end, 0);
    if (end == r + 3) return -1;
    if (out) *out = v;
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s on|off|ensure|get\n", argv[0]);
        return 2;
    }
    void *h = dlopen("libthpinterface.so", RTLD_NOW);
    if (!h) return 3;
    g_run = (thp_run_t)dlsym(h, "thp_runCommand");
    if (!g_run) return 4;

    const char *mode = argv[1];
    if (strcmp(mode, "get") == 0) {
        const char *r = do_cmd("THP_GetScenarios", NULL);
        if (!r) return 1;
        printf("%s\n", r);
        unsigned long v = 0;
        return parse_scenarios(r, &v) == 0 ? 0 : 1;
    }
    if (strcmp(mode, "ensure") == 0) {
        unsigned long v = 0;
        const char *r = do_cmd("THP_GetScenarios", NULL);
        if (parse_scenarios(r, &v) == 0 && (v & 4UL)) return 0;
        r = do_cmd("THP_EnableScenario", "x#4");
        if (!r || strncmp(r, "OK", 2) != 0) return 1;
        r = do_cmd("THP_GetScenarios", NULL);
        if (parse_scenarios(r, &v) == 0 && (v & 4UL)) return 0;
        return 1;
    }
    if (strcmp(mode, "on") == 0) {
        const char *r = do_cmd("THP_EnableScenario", "x#4");
        if (!r || strncmp(r, "OK", 2) != 0) return 1;
        unsigned long v = 0;
        r = do_cmd("THP_GetScenarios", NULL);
        return (parse_scenarios(r, &v) == 0 && (v & 4UL)) ? 0 : 1;
    }
    if (strcmp(mode, "off") == 0) {
        const char *r = do_cmd("THP_DisableScenario", "x#4");
        if (!r || strncmp(r, "OK", 2) != 0) return 1;
        unsigned long v = 0;
        r = do_cmd("THP_GetScenarios", NULL);
        return (parse_scenarios(r, &v) == 0 && !(v & 4UL)) ? 0 : 1;
    }
    return 2;
}
