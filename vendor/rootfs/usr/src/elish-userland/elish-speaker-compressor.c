/*
 * elish-speaker-compressor.c
 *
 * Minimal stereo-linked feed-forward compressor + peak limiter exposed as a
 * LADSPA plugin for PipeWire/WirePlumber's filter-graph.
 *
 * This is the hand-rolled stopgap ("山寨版") for the elish speaker path while
 * the Android HAL/ADSP dynamic compression is still being investigated.  It is
 * deliberately self-contained: only libc/libm are required, no external DSP
 * package is pulled in.
 *
 * SPDX-License-Identifier: MIT
 */

#include <math.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef float LADSPA_Data;

typedef int LADSPA_PortDescriptor;
typedef int LADSPA_PortRangeHintDescriptor;
typedef int LADSPA_Properties;

#define LADSPA_PORT_INPUT 0x1
#define LADSPA_PORT_OUTPUT 0x2
#define LADSPA_PORT_CONTROL 0x4
#define LADSPA_PORT_AUDIO 0x8

#define LADSPA_HINT_BOUNDED_BELOW 0x1
#define LADSPA_HINT_BOUNDED_ABOVE 0x2
#define LADSPA_HINT_TOGGLED 0x4
#define LADSPA_HINT_INTEGER 0x8
#define LADSPA_HINT_DEFAULT_LOW 0x10
#define LADSPA_HINT_DEFAULT_HIGH 0x20
#define LADSPA_HINT_DEFAULT_ZERO 0x40
#define LADSPA_HINT_LOGARITHMIC 0x80
#define LADSPA_HINT_SAMPLERATE 0x100
#define LADSPA_HINT_DEFAULT_MIDDLE 0x200

#define LADSPA_PROPERTY_REALTIME 0x1
#define LADSPA_PROPERTY_INPLACE_BROKEN 0x2
#define LADSPA_PROPERTY_HARD_RT_CAPABLE 0x4

#define LIMITER_LOOKAHEAD_MS 5.0
#define LIMITER_MAX_LOOKAHEAD 1024

typedef struct {
    LADSPA_PortRangeHintDescriptor HintDescriptor;
    LADSPA_Data LowerBound;
    LADSPA_Data UpperBound;
} LADSPA_PortRangeHint;

typedef struct _LADSPA_Descriptor {
    unsigned long UniqueID;
    const char *Label;
    LADSPA_Properties Properties;
    const char *Name;
    const char *Maker;
    const char *Copyright;
    unsigned long PortCount;
    const LADSPA_PortDescriptor *PortDescriptors;
    const char *const *PortNames;
    const LADSPA_PortRangeHint *PortRangeHints;
    void *ImplementationData;
    void *(*instantiate)(const struct _LADSPA_Descriptor *, unsigned long);
    void (*connect_port)(void *, unsigned long, LADSPA_Data *);
    void (*activate)(void *);
    void (*run)(void *, unsigned long);
    void (*run_adding)(void *, unsigned long);
    void (*set_run_adding_gain)(void *, LADSPA_Data);
    void (*deactivate)(void *);
    void (*cleanup)(void *);
} LADSPA_Descriptor;

enum {
    PORT_IN_L = 0,
    PORT_IN_R,
    PORT_OUT_L,
    PORT_OUT_R,
    PORT_THRESHOLD,
    PORT_RATIO,
    PORT_ATTACK,
    PORT_RELEASE,
    PORT_KNEE,
    PORT_MAKEUP,
    PORT_CEILING,
    PORT_LIMITER_RELEASE,
    PORT_SAMPLE_RATE,
    PORT_COUNT
};

static const LADSPA_PortDescriptor port_descriptors[PORT_COUNT] = {
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
};

static const char *const port_names[PORT_COUNT] = {
    "In L",
    "In R",
    "Out L",
    "Out R",
    "Threshold (dB)",
    "Ratio",
    "Attack (ms)",
    "Release (ms)",
    "Knee (dB)",
    "Makeup (dB)",
    "Ceiling (dB)",
    "Limiter Release (ms)",
    "Sample Rate",
};

static const LADSPA_PortRangeHint port_range_hints[PORT_COUNT] = {
    { 0, 0.0f, 0.0f },
    { 0, 0.0f, 0.0f },
    { 0, 0.0f, 0.0f },
    { 0, 0.0f, 0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE,
      -60.0f, 0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,
      1.0f, 20.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,
      0.1f, 100.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,
      10.0f, 1000.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_ZERO,
      0.0f, 24.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_ZERO,
      -24.0f, 24.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_HIGH,
      -24.0f, 0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,
      10.0f, 500.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_SAMPLERATE |
          LADSPA_HINT_DEFAULT_MIDDLE,
      8000.0f, 192000.0f },
};

typedef struct {
    const LADSPA_Data *in_l;
    const LADSPA_Data *in_r;
    LADSPA_Data *out_l;
    LADSPA_Data *out_r;

    const LADSPA_Data *threshold_db;
    const LADSPA_Data *ratio;
    const LADSPA_Data *attack_ms;
    const LADSPA_Data *release_ms;
    const LADSPA_Data *knee_db;
    const LADSPA_Data *makeup_db;
    const LADSPA_Data *ceiling_db;
    const LADSPA_Data *limiter_release_ms;
    const LADSPA_Data *sample_rate;

    double envelope;
    double limiter_gain;
    double attack_coef;
    double release_coef;
    double limiter_attack_coef;
    double limiter_release_coef;
    double last_sample_rate;
    double last_attack_ms;
    double last_release_ms;
    double last_limiter_release_ms;
    int lookahead_samples;
    int lookahead_pos;
    int last_lookahead_samples;
    double delay_l[LIMITER_MAX_LOOKAHEAD];
    double delay_r[LIMITER_MAX_LOOKAHEAD];
    double look_peaks[LIMITER_MAX_LOOKAHEAD];
} Compressor;

static double clamp_double(double value, double low, double high) {
    if (value < low) {
        return low;
    }
    if (value > high) {
        return high;
    }
    return value;
}

static double control_or(const LADSPA_Data *port, double fallback) {
    return port == NULL ? fallback : (double)*port;
}

static void update_time_constants(Compressor *self) {
    double sample_rate = clamp_double(control_or(self->sample_rate, 48000.0), 8000.0, 192000.0);
    double attack_ms = clamp_double(control_or(self->attack_ms, 5.0), 0.05, 1000.0);
    double release_ms = clamp_double(control_or(self->release_ms, 150.0), 1.0, 5000.0);
    double limiter_release_ms =
        clamp_double(control_or(self->limiter_release_ms, 80.0), 1.0, 5000.0);

    if (sample_rate != self->last_sample_rate) {
        self->last_sample_rate = sample_rate;
        int lookahead = (int)lround(LIMITER_LOOKAHEAD_MS * 0.001 * sample_rate);
        if (lookahead < 1) {
            lookahead = 1;
        }
        if (lookahead > LIMITER_MAX_LOOKAHEAD - 1) {
            lookahead = LIMITER_MAX_LOOKAHEAD - 1;
        }
        self->lookahead_samples = lookahead;
        self->limiter_attack_coef = exp(-1.0 / (0.5 * 0.001 * sample_rate));
    }
    if (attack_ms != self->last_attack_ms) {
        self->last_attack_ms = attack_ms;
        self->attack_coef = exp(-1.0 / (attack_ms * 0.001 * sample_rate));
    }
    if (release_ms != self->last_release_ms) {
        self->last_release_ms = release_ms;
        self->release_coef = exp(-1.0 / (release_ms * 0.001 * sample_rate));
    }
    if (limiter_release_ms != self->last_limiter_release_ms) {
        self->last_limiter_release_ms = limiter_release_ms;
        self->limiter_release_coef = exp(-1.0 / (limiter_release_ms * 0.001 * sample_rate));
    }
}

static void compressor_activate(void *handle) {
    Compressor *self = (Compressor *)handle;
    if (self == NULL) {
        return;
    }
    self->envelope = 0.0;
    self->limiter_gain = 1.0;
    self->last_sample_rate = 0.0;
    self->last_attack_ms = -1.0;
    self->last_release_ms = -1.0;
    self->last_limiter_release_ms = -1.0;
    self->attack_coef = 0.0;
    self->release_coef = 0.0;
    self->limiter_attack_coef = 0.0;
    self->limiter_release_coef = 0.0;
    self->lookahead_samples = 0;
    self->lookahead_pos = 0;
    self->last_lookahead_samples = -1;
    memset(self->delay_l, 0, sizeof(self->delay_l));
    memset(self->delay_r, 0, sizeof(self->delay_r));
    memset(self->look_peaks, 0, sizeof(self->look_peaks));
    update_time_constants(self);
}

static void *compressor_instantiate(const LADSPA_Descriptor *descriptor,
                                    unsigned long sample_rate) {
    (void)descriptor;
    (void)sample_rate;
    Compressor *self = (Compressor *)calloc(1, sizeof(*self));
    if (self == NULL) {
        return NULL;
    }
    self->envelope = 0.0;
    self->limiter_gain = 1.0;
    compressor_activate(self);
    return self;
}

static void compressor_connect_port(void *handle, unsigned long port, LADSPA_Data *data) {
    Compressor *self = (Compressor *)handle;
    if (self == NULL) {
        return;
    }
    switch (port) {
    case PORT_IN_L:
        self->in_l = data;
        break;
    case PORT_IN_R:
        self->in_r = data;
        break;
    case PORT_OUT_L:
        self->out_l = data;
        break;
    case PORT_OUT_R:
        self->out_r = data;
        break;
    case PORT_THRESHOLD:
        self->threshold_db = data;
        break;
    case PORT_RATIO:
        self->ratio = data;
        break;
    case PORT_ATTACK:
        self->attack_ms = data;
        break;
    case PORT_RELEASE:
        self->release_ms = data;
        break;
    case PORT_KNEE:
        self->knee_db = data;
        break;
    case PORT_MAKEUP:
        self->makeup_db = data;
        break;
    case PORT_CEILING:
        self->ceiling_db = data;
        break;
    case PORT_LIMITER_RELEASE:
        self->limiter_release_ms = data;
        break;
    case PORT_SAMPLE_RATE:
        self->sample_rate = data;
        break;
    default:
        break;
    }
}

static void compressor_run(void *handle, unsigned long sample_count) {
    Compressor *self = (Compressor *)handle;
    if (self == NULL || self->in_l == NULL || self->in_r == NULL ||
        self->out_l == NULL || self->out_r == NULL) {
        return;
    }

    update_time_constants(self);

    const double threshold_db = control_or(self->threshold_db, -12.0);
    const double ratio = clamp_double(control_or(self->ratio, 3.0), 1.0, 100.0);
    const double knee_db = clamp_double(control_or(self->knee_db, 6.0), 0.0, 48.0);
    const double makeup_db = clamp_double(control_or(self->makeup_db, 0.0), -48.0, 48.0);
    const double ceiling_lin =
        pow(10.0, clamp_double(control_or(self->ceiling_db, -1.0), -60.0, 0.0) / 20.0);
    const double slope = 1.0 - (1.0 / ratio);

    double envelope = self->envelope;
    double limiter_gain = self->limiter_gain;
    const double attack_coef = self->attack_coef;
    const double release_coef = self->release_coef;
    const double limiter_attack_coef = self->limiter_attack_coef;
    const double limiter_release_coef = self->limiter_release_coef;
    int lookahead = self->lookahead_samples;
    if (lookahead < 1) {
        lookahead = 1;
    }
    if (lookahead > LIMITER_MAX_LOOKAHEAD - 1) {
        lookahead = LIMITER_MAX_LOOKAHEAD - 1;
    }
    const int ring = lookahead + 1;
    if (self->last_lookahead_samples != lookahead) {
        self->last_lookahead_samples = lookahead;
        self->lookahead_pos = 0;
        memset(self->delay_l, 0, sizeof(self->delay_l));
        memset(self->delay_r, 0, sizeof(self->delay_r));
        memset(self->look_peaks, 0, sizeof(self->look_peaks));
    }
    int pos = self->lookahead_pos;
    if (pos < 0 || pos >= ring) {
        pos = 0;
    }

    for (unsigned long i = 0; i < sample_count; ++i) {
        const double in_l = (double)self->in_l[i];
        const double in_r = (double)self->in_r[i];
        const double peak = fmax(fabs(in_l), fabs(in_r));

        if (peak > envelope) {
            envelope = attack_coef * envelope + (1.0 - attack_coef) * peak;
        } else {
            envelope = release_coef * envelope + (1.0 - release_coef) * peak;
        }

        double gain_db = makeup_db;
        if (envelope > 1.0e-12) {
            const double level_db = 20.0 * log10(envelope);
            const double over = level_db - threshold_db;
            double reduction_db = 0.0;

            if (knee_db > 0.0 && over > -0.5 * knee_db && over < 0.5 * knee_db) {
                const double knee_x = over + 0.5 * knee_db;
                reduction_db = slope * knee_x * knee_x / (2.0 * knee_db);
            } else if (over >= 0.5 * knee_db) {
                reduction_db = slope * over;
            }
            gain_db -= reduction_db;
        }

        const double compressor_gain = pow(10.0, gain_db / 20.0);
        const double comp_l = in_l * compressor_gain;
        const double comp_r = in_r * compressor_gain;
        const double comp_peak = fmax(fabs(comp_l), fabs(comp_r));

        self->look_peaks[pos] = comp_peak;
        self->delay_l[pos] = comp_l;
        self->delay_r[pos] = comp_r;

        double window_peak = 0.0;
        for (int k = 0; k < ring; ++k) {
            if (self->look_peaks[k] > window_peak) {
                window_peak = self->look_peaks[k];
            }
        }
        double target_gain = 1.0;
        if (window_peak > ceiling_lin) {
            target_gain = ceiling_lin / window_peak;
        }
        if (target_gain < limiter_gain) {
            limiter_gain = limiter_attack_coef * limiter_gain +
                           (1.0 - limiter_attack_coef) * target_gain;
        } else {
            limiter_gain = limiter_release_coef * limiter_gain +
                           (1.0 - limiter_release_coef) * target_gain;
        }
        limiter_gain = clamp_double(limiter_gain, 0.0, 1.0);

        const int read_pos = (pos + 1) % ring;
        double out_l = self->delay_l[read_pos] * limiter_gain;
        double out_r = self->delay_r[read_pos] * limiter_gain;

        /* Guard against NaN/Inf and guarantee the configured ceiling. */
        if (!isfinite(out_l)) {
            out_l = 0.0;
        }
        if (!isfinite(out_r)) {
            out_r = 0.0;
        }
        if (out_l > ceiling_lin) {
            out_l = ceiling_lin;
        } else if (out_l < -ceiling_lin) {
            out_l = -ceiling_lin;
        }
        if (out_r > ceiling_lin) {
            out_r = ceiling_lin;
        } else if (out_r < -ceiling_lin) {
            out_r = -ceiling_lin;
        }

        self->out_l[i] = (LADSPA_Data)out_l;
        self->out_r[i] = (LADSPA_Data)out_r;
        pos = (pos + 1) % ring;
    }

    self->lookahead_pos = pos;
    self->envelope = envelope;
    self->limiter_gain = limiter_gain;
}

static void compressor_cleanup(void *handle) {
    free(handle);
}

static const LADSPA_Descriptor descriptor = {
    .UniqueID = 0x454C5348UL,
    .Label = "elish_speaker_compressor",
    .Properties = LADSPA_PROPERTY_REALTIME | LADSPA_PROPERTY_HARD_RT_CAPABLE,
    .Name = "elish speaker compressor",
    .Maker = "arch4elish",
    .Copyright = "MIT",
    .PortCount = PORT_COUNT,
    .PortDescriptors = port_descriptors,
    .PortNames = port_names,
    .PortRangeHints = port_range_hints,
    .ImplementationData = NULL,
    .instantiate = compressor_instantiate,
    .connect_port = compressor_connect_port,
    .activate = compressor_activate,
    .run = compressor_run,
    .run_adding = NULL,
    .set_run_adding_gain = NULL,
    .deactivate = NULL,
    .cleanup = compressor_cleanup,
};

const LADSPA_Descriptor *ladspa_descriptor(unsigned long index) {
    return index == 0 ? &descriptor : NULL;
}
