#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <errno.h>
#include <limits.h>

typedef int BOOL;

// values taken from bass.h
#define BASS_CONFIG_DEV_BUFFER		27
#define BASS_CONFIG_DEV_PERIOD		53

#define PFX	"osu-latency-tweaker: "

// Returns 1 and sets *out if the env variable is set to an int, else returns 0 (osu's value stays).
int BASSCALLWRAP_getenv_int(const char *name, int *out) {
    const char *env = getenv(name);
    if (!env || *env == '\0') {
        fprintf(stderr, PFX"env %s not set or empty, keeping osu's value\n", name);
        return 0;
    }

    char *end;
    errno = 0;
    long val = strtol(env, &end, 10);

    if (errno != 0 || *end != '\0' || val < INT_MIN || val > INT_MAX) {
        fprintf(stderr, PFX"invalid value for env %s='%s', keeping osu's value\n", name, env);
        return 0;
    }

    fprintf(stderr, PFX"envvar OK: %s=%ld\n", name, val);
    *out = (int)val;
    return 1;
}

typedef int (*bass_setconfig_fn_t)(
    int option,
    int value
);

// https://www.un4seen.com/doc/#bass/BASS_SetConfig.html
void BASSCALLWRAP_BASS_SetConfig(int option, int value) {
    static bass_setconfig_fn_t BASS_SetConfig = NULL;

    if (!BASS_SetConfig) {
        BASS_SetConfig = (bass_setconfig_fn_t)dlsym(RTLD_DEFAULT, "BASS_SetConfig");
    }

    fprintf(stderr, PFX"BASS_SetConfig call (option=%d, value=%d)\n", option, value);

    BASS_SetConfig(option, value);
}

typedef int (*bass_init_fn_t)(
    int device,
    int freq,
    int flags,
    int *win,
    int *clsid
);

// https://www.un4seen.com/doc/#bass/BASS_Init.html
BOOL BASS_Init(int device, int _freq, int flags, int *win, int *clsid) {
    static bass_init_fn_t BASS_Init__orig = NULL;

    fprintf(stderr, PFX"BASS_Init intercepted!\n");

    if (!BASS_Init__orig) {
        BASS_Init__orig = (bass_init_fn_t)dlsym(RTLD_DEFAULT, "BASS_Init__orig");
    }

    int freq = _freq;
    if (BASSCALLWRAP_getenv_int("OSU_LATENCY_TWEAKER_FREQ", &freq))
        fprintf(stderr, PFX"requested=%d, forcing=%d\n", _freq, freq);

    // Without the variable, osu's own period (BASS's default of 10 ms) and buffer (10 ms) stay.
    int period;
    if (BASSCALLWRAP_getenv_int("OSU_LATENCY_TWEAKER_PERIOD", &period)) {
        // Device period normally is in milliseconds, but it might be set to a negative
        // value too for an exact sample size, e.g. -256 for 256 samples.
        // https://www.un4seen.com/doc/#bass/BASS_CONFIG_DEV_PERIOD.html
        BASSCALLWRAP_BASS_SetConfig(BASS_CONFIG_DEV_PERIOD, period);

        // 1ms is definitely too low, but we're setting such low number on purpose,
        // in order for BASS to automatically set it to twice the length of BASS_CONFIG_DEV_PERIOD,
        // This behaviour is documented.
        // The resulting buffer is max(2 * period, 1 ms), e.g. 192 frames for period 32 at 192 kHz.
        // https://www.un4seen.com/doc/#bass/BASS_CONFIG_DEV_BUFFER.html
        BASSCALLWRAP_BASS_SetConfig(BASS_CONFIG_DEV_BUFFER, 1);
    }

    return BASS_Init__orig(device, freq, flags, win, clsid);
}
