/*
 * elish-speaker-dsp.c
 *
 * Native PipeWire/WirePlumber LADSPA speaker DSP plugin for Xiaomi Mi Pad 5 Pro
 * (xiaomi-elish).  Ports the Audio X speaker calibration curve and psychoacoustic
 * low-end extension (derived from dax-default.xml speaker_landscape) into a
 * self-contained, zero-blob, real-time-safe C plugin, with:
 *
 *   1. 50 Hz sub-bass extraction HPF
 *   2. Psychoacoustic Virtual Bass (40-135 Hz -> 2nd/3rd harmonics 70-240 Hz)
 *   3. 4-band Linkwitz-Riley (LR4) crossover + Audio X 20-band optimizer EQ
 *      + per-band dynamic regulator (including sibilance & bass excursion control)
 *   4. 10-band User Graphic EQ (31 Hz - 16 kHz, +/-12 dB)
 *   5. Always-active stereo-linked safety compressor + 5 ms lookahead peak
 *      limiter (-2 dBFS ceiling, carried over from elish-speaker-compressor)
 *
 * Real-time parameter updates arrive lock-free via a seqlock-protected mmap
 * file ($ELISH_SPEAKER_DSP_SHM, or $XDG_RUNTIME_DIR/elish-speaker-dsp.shm).
 *
 * SPDX-License-Identifier: MIT
 */

#include <fcntl.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "elish-speaker-dsp-ctl.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

typedef float LADSPA_Data;
typedef int LADSPA_PortDescriptor;
typedef int LADSPA_PortRangeHintDescriptor;
typedef int LADSPA_Properties;

#define LADSPA_PORT_INPUT   0x1
#define LADSPA_PORT_OUTPUT  0x2
#define LADSPA_PORT_CONTROL 0x4
#define LADSPA_PORT_AUDIO   0x8

#define LADSPA_HINT_BOUNDED_BELOW  0x1
#define LADSPA_HINT_BOUNDED_ABOVE  0x2
#define LADSPA_HINT_TOGGLED        0x4
#define LADSPA_HINT_INTEGER        0x8
#define LADSPA_HINT_DEFAULT_LOW    0x10
#define LADSPA_HINT_DEFAULT_HIGH   0x20
#define LADSPA_HINT_DEFAULT_ZERO   0x40
#define LADSPA_HINT_LOGARITHMIC    0x80
#define LADSPA_HINT_SAMPLERATE     0x100
#define LADSPA_HINT_DEFAULT_MIDDLE 0x200

#define LADSPA_PROPERTY_REALTIME        0x1
#define LADSPA_PROPERTY_INPLACE_BROKEN  0x2
#define LADSPA_PROPERTY_HARD_RT_CAPABLE 0x4

#define LIMITER_LOOKAHEAD_MS  5.0
#define LIMITER_MAX_LOOKAHEAD 1024
#define AUDIOX_BANDS          20
#define REG_BANDS             4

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
    LADSPA_PORT_INPUT  | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT  | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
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
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, -60.0f, 0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,     1.0f,  20.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,     0.1f, 200.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,     5.0f, 2000.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,     0.0f,  24.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_ZERO,  -24.0f,  24.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_HIGH,  -24.0f,   0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW,     5.0f, 1000.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, 8000.0f, 192000.0f },
};

/*
 * Audio X speaker_landscape 20-band optimizer table from dax-default.xml.
 * Gains are Q4 (1/16 dB) converted directly to dB.
 * Band zone assignment matches the 4-band LR4 crossover:
 *   0: < 180 Hz       (Sub/Low Bass)
 *   1: 180 - 1800 Hz  (Low-Mid / Body)
 *   2: 1800 - 5200 Hz (Presence / Sibilance)
 *   3: > 5200 Hz      (Highs + Resonance Notches)
 */
typedef struct {
    double freq;
    double gain_db;
    double q;
    int    zone;
} AudioXBand;

static const AudioXBand AUDIOX_TABLE[AUDIOX_BANDS] = {
    {    47.0,  521.0 / 16.0, 3.4, 0 }, /* +32.56 dB */
    {   141.0,  361.0 / 16.0, 3.4, 0 }, /* +22.56 dB */
    {   234.0,  251.0 / 16.0, 3.6, 1 }, /* +15.69 dB */
    {   328.0,  151.0 / 16.0, 3.6, 1 }, /*  +9.44 dB */
    {   469.0,  114.0 / 16.0, 3.6, 1 }, /*  +7.13 dB */
    {   656.0,   72.0 / 16.0, 3.6, 1 }, /*  +4.50 dB */
    {   844.0,   70.0 / 16.0, 3.6, 1 }, /*  +4.38 dB */
    {  1031.0,  106.0 / 16.0, 3.6, 1 }, /*  +6.63 dB */
    {  1313.0,  114.0 / 16.0, 3.6, 1 }, /*  +7.13 dB */
    {  1688.0,  123.0 / 16.0, 3.6, 1 }, /*  +7.69 dB */
    {  2250.0,  388.0 / 16.0, 3.8, 2 }, /* +24.25 dB */
    {  3000.0,  317.0 / 16.0, 3.8, 2 }, /* +19.81 dB */
    {  3750.0,  295.0 / 16.0, 3.8, 2 }, /* +18.44 dB */
    {  4688.0,  527.0 / 16.0, 4.0, 2 }, /* +32.94 dB */
    {  5813.0, -576.0 / 16.0, 4.2, 3 }, /* -36.00 dB resonance notch */
    {  7125.0, -618.0 / 16.0, 4.2, 3 }, /* -38.63 dB resonance notch */
    {  9000.0, -152.0 / 16.0, 3.6, 3 }, /*  -9.50 dB */
    { 11250.0, -123.0 / 16.0, 3.6, 3 }, /*  -7.69 dB */
    { 13875.0, -152.0 / 16.0, 3.6, 3 }, /*  -9.50 dB */
    { 19688.0, -177.0 / 16.0, 3.2, 3 }, /* -11.06 dB */
};

/*
 * Per-zone dynamic regulator targets modeled after dax-default.xml
 * regulator-tuning (isolated_band thresholds) and regulator-sibilance-suppress.
 */
typedef struct {
    double threshold_db;
    double ratio;
    double attack_ms;
    double release_ms;
    double knee_db;
} RegulatorConfig;

static const RegulatorConfig REG_CONFIGS[REG_BANDS] = {
    /* B0 (<180 Hz): protect aggressive 47/141 Hz bass boost against excursion */
    { -14.0, 6.0, 4.0,  80.0, 6.0 },
    /* B1 (180-1800 Hz): warm body, gentle control */
    { -12.0, 3.0, 8.0, 120.0, 6.0 },
    /* B2 (1800-5200 Hz): presence + sibilance suppression */
    { -16.0, 6.0, 3.0,  70.0, 6.0 },
    /* B3 (>5200 Hz): highs after deep resonance notch */
    { -14.0, 4.0, 5.0,  90.0, 6.0 },
};

/* Direct Form II Transposed biquad */
typedef struct {
    double b0, b1, b2;
    double a1, a2;
    double z1, z2;
} Biquad;

/* 4th-order Linkwitz-Riley (two cascaded 2nd-order Butterworth filters) */
typedef struct {
    Biquad lp1, lp2;
    Biquad hp1, hp2;
} LR4Split;

typedef struct {
    double env;
    double attack_coef;
    double release_coef;
} BandRegulator;

typedef struct {
    LADSPA_Data *in_l;
    LADSPA_Data *in_r;
    LADSPA_Data *out_l;
    LADSPA_Data *out_r;

    LADSPA_Data *threshold_db;
    LADSPA_Data *ratio;
    LADSPA_Data *attack_ms;
    LADSPA_Data *release_ms;
    LADSPA_Data *knee_db;
    LADSPA_Data *makeup_db;
    LADSPA_Data *ceiling_db;
    LADSPA_Data *limiter_release_ms;
    LADSPA_Data *sample_rate;

    double host_sr;
    double active_sr;

    /* Shared-memory live control */
    int shm_fd;
    ElishDspControl *shm_ptr;
    char shm_path[256];
    uint32_t last_shm_seq;
    unsigned long shm_retry_samples;

    /* Active DSP parameters */
    int    bypass_dsp;
    double wet_mix;       /* smoothed 0.0 (bypass) .. 1.0 (active) */
    double wet_target;
    double wet_slew_coef;
    double intensity;     /* 0.0 .. 1.5 */
    double virtual_bass;  /* 0.0 .. 1.5 */
    double geq_db[ELISH_DSP_GEQ_BANDS];
    int    geq_active[ELISH_DSP_GEQ_BANDS];

    /* Stage 1: 50 Hz HPF */
    Biquad hpf_l, hpf_r;

    /* Stage 2: Virtual Bass */
    Biquad vb_src_bp;
    Biquad vb_dc_block;
    Biquad vb_out_bp;

    /* Stage 3: 4-band LR4 crossover (L & R) + 20-band Audio X EQ + 4-band Regulator */
    LR4Split xover_mid_l, xover_mid_r;     /* 1800 Hz */
    LR4Split xover_low_l, xover_low_r;     /*  180 Hz */
    LR4Split xover_high_l, xover_high_r;   /* 5200 Hz */
    Biquad   audiox_l[AUDIOX_BANDS];
    Biquad   audiox_r[AUDIOX_BANDS];
    BandRegulator reg[REG_BANDS];

    /* Stage 4: 10-band User GEQ */
    Biquad geq_l[ELISH_DSP_GEQ_BANDS];
    Biquad geq_r[ELISH_DSP_GEQ_BANDS];

    /* Stage 5: Safety Compressor + Lookahead Peak Limiter */
    double envelope;
    double limiter_gain;
    double attack_coef;
    double release_coef;
    double limiter_attack_coef;
    double limiter_release_coef;
    double last_attack_ms;
    double last_release_ms;
    double last_limiter_release_ms;
    double last_sample_rate;
    int lookahead_samples;
    int last_lookahead_samples;
    int lookahead_pos;
    double delay_l[LIMITER_MAX_LOOKAHEAD];
    double delay_r[LIMITER_MAX_LOOKAHEAD];
    double look_peaks[LIMITER_MAX_LOOKAHEAD];
} SpeakerDsp;

static double clamp_double(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static double control_or(const LADSPA_Data *port, double fallback) {
    if (port == NULL) return fallback;
    double v = (double)(*port);
    return isfinite(v) ? v : fallback;
}

static double time_coef_ms(double ms, double sr) {
    if (ms <= 0.0 || sr <= 0.0) return 0.0;
    return exp(-1.0 / (0.001 * ms * sr));
}

static void biquad_reset(Biquad *b) {
    b->z1 = 0.0;
    b->z2 = 0.0;
}

static void biquad_set_identity(Biquad *b) {
    b->b0 = 1.0; b->b1 = 0.0; b->b2 = 0.0;
    b->a1 = 0.0; b->a2 = 0.0;
}

static void biquad_set_hpf(Biquad *b, double sr, double freq, double q) {
    double f = clamp_double(freq, 5.0, 0.45 * sr);
    double w0 = 2.0 * M_PI * f / sr;
    double cw = cos(w0);
    double sw = sin(w0);
    double alpha = sw / (2.0 * q);
    double a0 = 1.0 + alpha;
    b->b0 =  ((1.0 + cw) * 0.5) / a0;
    b->b1 = -(1.0 + cw) / a0;
    b->b2 =  ((1.0 + cw) * 0.5) / a0;
    b->a1 = (-2.0 * cw) / a0;
    b->a2 = (1.0 - alpha) / a0;
}

static void biquad_set_lpf(Biquad *b, double sr, double freq, double q) {
    double f = clamp_double(freq, 5.0, 0.45 * sr);
    double w0 = 2.0 * M_PI * f / sr;
    double cw = cos(w0);
    double sw = sin(w0);
    double alpha = sw / (2.0 * q);
    double a0 = 1.0 + alpha;
    b->b0 = ((1.0 - cw) * 0.5) / a0;
    b->b1 = (1.0 - cw) / a0;
    b->b2 = ((1.0 - cw) * 0.5) / a0;
    b->a1 = (-2.0 * cw) / a0;
    b->a2 = (1.0 - alpha) / a0;
}

static void biquad_set_bpf(Biquad *b, double sr, double freq, double q) {
    double f = clamp_double(freq, 5.0, 0.45 * sr);
    double w0 = 2.0 * M_PI * f / sr;
    double cw = cos(w0);
    double sw = sin(w0);
    double alpha = sw / (2.0 * q);
    double a0 = 1.0 + alpha;
    b->b0 =  alpha / a0;
    b->b1 =  0.0;
    b->b2 = -alpha / a0;
    b->a1 = (-2.0 * cw) / a0;
    b->a2 = (1.0 - alpha) / a0;
}

static void biquad_set_peaking(Biquad *b, double sr, double freq, double q, double gain_db) {
    if (fabs(gain_db) < 0.05) {
        biquad_set_identity(b);
        return;
    }
    double f = clamp_double(freq, 10.0, 0.45 * sr);
    double a = pow(10.0, gain_db / 40.0);
    double w0 = 2.0 * M_PI * f / sr;
    double cw = cos(w0);
    double sw = sin(w0);
    double alpha = sw / (2.0 * q);
    double a0 = 1.0 + alpha / a;
    b->b0 = (1.0 + alpha * a) / a0;
    b->b1 = (-2.0 * cw) / a0;
    b->b2 = (1.0 - alpha * a) / a0;
    b->a1 = (-2.0 * cw) / a0;
    b->a2 = (1.0 - alpha / a) / a0;
}

static inline double biquad_process(Biquad *b, double x) {
    double y = b->b0 * x + b->z1;
    double z1 = b->b1 * x - b->a1 * y + b->z2;
    double z2 = b->b2 * x - b->a2 * y;
    /* Denormal guard */
    b->z1 = (fabs(z1) < 1.0e-25) ? 0.0 : z1;
    b->z2 = (fabs(z2) < 1.0e-25) ? 0.0 : z2;
    return y;
}

static void lr4_init(LR4Split *s, double sr, double freq) {
    const double butter_q = 0.70710678118654752440;
    biquad_set_lpf(&s->lp1, sr, freq, butter_q);
    biquad_set_lpf(&s->lp2, sr, freq, butter_q);
    biquad_set_hpf(&s->hp1, sr, freq, butter_q);
    biquad_set_hpf(&s->hp2, sr, freq, butter_q);
}

static void lr4_reset(LR4Split *s) {
    biquad_reset(&s->lp1); biquad_reset(&s->lp2);
    biquad_reset(&s->hp1); biquad_reset(&s->hp2);
}

static inline void lr4_process(LR4Split *s, double x, double *low, double *high) {
    *low  = biquad_process(&s->lp2, biquad_process(&s->lp1, x));
    *high = biquad_process(&s->hp2, biquad_process(&s->hp1, x));
}

static void resolve_shm_path(char *buf, size_t len) {
    const char *override = getenv("ELISH_SPEAKER_DSP_SHM");
    if (override != NULL && override[0] != '\0') {
        snprintf(buf, len, "%s", override);
        return;
    }
    const char *xdg = getenv("XDG_RUNTIME_DIR");
    if (xdg != NULL && xdg[0] != '\0') {
        snprintf(buf, len, "%s/elish-speaker-dsp.shm", xdg);
        return;
    }
    snprintf(buf, len, "/tmp/elish-speaker-dsp-%u.shm", (unsigned)getuid());
}

static void try_attach_shm(SpeakerDsp *self) {
    if (self->shm_ptr != NULL) return;
    int fd = open(self->shm_path, O_RDONLY);
    if (fd < 0) return;
    struct stat st;
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < sizeof(ElishDspControl)) {
        close(fd);
        return;
    }
    void *ptr = mmap(NULL, sizeof(ElishDspControl), PROT_READ, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED) {
        close(fd);
        return;
    }
    self->shm_fd = fd;
    self->shm_ptr = (ElishDspControl *)ptr;
    self->last_shm_seq = 0xFFFFFFFFU; /* force initial sync */
}

static void update_audiox_filters(SpeakerDsp *self) {
    const double sr = self->active_sr;
    /*
     * Overlap compensation factor (0.72) keeps cascaded narrow-Q peaking
     * filters aligned with the dax-default.xml 20-band QMF envelope while
     * preserving the aggressive boosts and deep 5.8/7.1 kHz resonance notches.
     */
    const double scale = self->intensity * 0.72;
    for (int i = 0; i < AUDIOX_BANDS; ++i) {
        double g = clamp_double(AUDIOX_TABLE[i].gain_db * scale, -42.0, 36.0);
        biquad_set_peaking(&self->audiox_l[i], sr, AUDIOX_TABLE[i].freq, AUDIOX_TABLE[i].q, g);
        biquad_set_peaking(&self->audiox_r[i], sr, AUDIOX_TABLE[i].freq, AUDIOX_TABLE[i].q, g);
    }
}

static void update_geq_filters(SpeakerDsp *self) {
    const double sr = self->active_sr;
    for (int i = 0; i < ELISH_DSP_GEQ_BANDS; ++i) {
        double g = clamp_double(self->geq_db[i], -12.0, 12.0);
        self->geq_active[i] = (fabs(g) >= 0.05) ? 1 : 0;
        if (self->geq_active[i]) {
            biquad_set_peaking(&self->geq_l[i], sr, ELISH_DSP_GEQ_FREQS[i], 1.41, g);
            biquad_set_peaking(&self->geq_r[i], sr, ELISH_DSP_GEQ_FREQS[i], 1.41, g);
        } else {
            biquad_set_identity(&self->geq_l[i]);
            biquad_set_identity(&self->geq_r[i]);
        }
    }
}

static void update_dsp_sample_rate(SpeakerDsp *self, double sr) {
    const double butter_q = 0.70710678118654752440;
    self->active_sr = sr;

    /* Stage 1: 50 Hz HPF */
    biquad_set_hpf(&self->hpf_l, sr, 50.0, butter_q);
    biquad_set_hpf(&self->hpf_r, sr, 50.0, butter_q);

    /* Stage 2: Virtual Bass sidechain */
    biquad_set_bpf(&self->vb_src_bp, sr, 75.0, 0.9);
    biquad_set_hpf(&self->vb_dc_block, sr, 25.0, butter_q);
    biquad_set_bpf(&self->vb_out_bp, sr, 135.0, 0.85);

    /* Stage 3: 4-band LR4 crossover & regulators */
    lr4_init(&self->xover_mid_l,  sr, 1800.0);
    lr4_init(&self->xover_mid_r,  sr, 1800.0);
    lr4_init(&self->xover_low_l,  sr,  180.0);
    lr4_init(&self->xover_low_r,  sr,  180.0);
    lr4_init(&self->xover_high_l, sr, 5200.0);
    lr4_init(&self->xover_high_r, sr, 5200.0);

    for (int z = 0; z < REG_BANDS; ++z) {
        self->reg[z].attack_coef  = time_coef_ms(REG_CONFIGS[z].attack_ms,  sr);
        self->reg[z].release_coef = time_coef_ms(REG_CONFIGS[z].release_ms, sr);
    }

    self->wet_slew_coef = time_coef_ms(15.0, sr);

    update_audiox_filters(self);
    update_geq_filters(self);
}

static void poll_shm_control(SpeakerDsp *self, unsigned long sample_count) {
    if (self->shm_ptr == NULL) {
        self->shm_retry_samples += sample_count;
        if (self->shm_retry_samples >= (unsigned long)(self->active_sr * 0.05)) {
            self->shm_retry_samples = 0;
            try_attach_shm(self);
        }
        if (self->shm_ptr == NULL) return;
    }

    const ElishDspControl *shm = self->shm_ptr;
    uint32_t s1 = __atomic_load_n(&shm->seq, __ATOMIC_ACQUIRE);
    if ((s1 & 1U) != 0 || s1 == self->last_shm_seq) {
        return;
    }

    ElishDspControl snap;
    memcpy(&snap, shm, sizeof(snap));
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    uint32_t s2 = __atomic_load_n(&shm->seq, __ATOMIC_ACQUIRE);
    if (s1 != s2 || snap.magic != ELISH_DSP_SHM_MAGIC || snap.version != ELISH_DSP_SHM_VERSION) {
        return;
    }

    self->last_shm_seq = s1;
    self->bypass_dsp = (snap.bypass_dsp != 0) ? 1 : 0;
    self->wet_target = self->bypass_dsp ? 0.0 : 1.0;

    double new_intensity = isfinite(snap.intensity) ? clamp_double((double)snap.intensity, 0.0, 1.5) : 1.0;
    double new_vb = isfinite(snap.virtual_bass) ? clamp_double((double)snap.virtual_bass, 0.0, 1.5) : 1.0;
    self->virtual_bass = new_vb;

    if (fabs(new_intensity - self->intensity) > 1.0e-4) {
        self->intensity = new_intensity;
        update_audiox_filters(self);
    }

    int geq_changed = 0;
    for (int i = 0; i < ELISH_DSP_GEQ_BANDS; ++i) {
        double g = isfinite(snap.geq_db[i]) ? clamp_double((double)snap.geq_db[i], -12.0, 12.0) : 0.0;
        if (fabs(g - self->geq_db[i]) > 1.0e-4) {
            self->geq_db[i] = g;
            geq_changed = 1;
        }
    }
    if (geq_changed) {
        update_geq_filters(self);
    }
}

static inline double regulator_gain(BandRegulator *r, const RegulatorConfig *cfg, double peak) {
    if (peak > r->env) {
        r->env = r->attack_coef * r->env + (1.0 - r->attack_coef) * peak;
    } else {
        r->env = r->release_coef * r->env + (1.0 - r->release_coef) * peak;
    }
    if (r->env <= 1.0e-12) {
        return 1.0;
    }
    double level_db = 20.0 * log10(r->env);
    double over = level_db - cfg->threshold_db;
    double slope = 1.0 - (1.0 / cfg->ratio);
    double red_db = 0.0;
    if (cfg->knee_db > 0.0 && over > -0.5 * cfg->knee_db && over < 0.5 * cfg->knee_db) {
        double x = over + 0.5 * cfg->knee_db;
        red_db = slope * x * x / (2.0 * cfg->knee_db);
    } else if (over >= 0.5 * cfg->knee_db) {
        red_db = slope * over;
    }
    if (red_db <= 0.0) return 1.0;
    return pow(10.0, -red_db / 20.0);
}

static void update_compressor_constants(SpeakerDsp *self) {
    const double sr = clamp_double(control_or(self->sample_rate, self->host_sr), 8000.0, 192000.0);
    const double attack_ms = clamp_double(control_or(self->attack_ms, 5.0), 0.1, 200.0);
    const double release_ms = clamp_double(control_or(self->release_ms, 150.0), 5.0, 2000.0);
    const double limiter_release_ms = clamp_double(control_or(self->limiter_release_ms, 120.0), 5.0, 1000.0);

    if (fabs(sr - self->active_sr) > 1.0) {
        update_dsp_sample_rate(self, sr);
    }

    if (attack_ms == self->last_attack_ms &&
        release_ms == self->last_release_ms &&
        limiter_release_ms == self->last_limiter_release_ms &&
        sr == self->last_sample_rate) {
        return;
    }

    self->last_attack_ms = attack_ms;
    self->last_release_ms = release_ms;
    self->last_limiter_release_ms = limiter_release_ms;
    self->last_sample_rate = sr;

    self->attack_coef = time_coef_ms(attack_ms, sr);
    self->release_coef = time_coef_ms(release_ms, sr);
    self->limiter_attack_coef = time_coef_ms(0.2, sr);
    self->limiter_release_coef = time_coef_ms(limiter_release_ms, sr);

    int lookahead = (int)lround((LIMITER_LOOKAHEAD_MS * 0.001) * sr);
    if (lookahead < 1) lookahead = 1;
    if (lookahead > LIMITER_MAX_LOOKAHEAD - 1) lookahead = LIMITER_MAX_LOOKAHEAD - 1;
    self->lookahead_samples = lookahead;
}

static void dsp_activate(void *handle) {
    SpeakerDsp *self = (SpeakerDsp *)handle;
    if (self == NULL) return;

    biquad_reset(&self->hpf_l);
    biquad_reset(&self->hpf_r);
    biquad_reset(&self->vb_src_bp);
    biquad_reset(&self->vb_dc_block);
    biquad_reset(&self->vb_out_bp);
    lr4_reset(&self->xover_mid_l);  lr4_reset(&self->xover_mid_r);
    lr4_reset(&self->xover_low_l);  lr4_reset(&self->xover_low_r);
    lr4_reset(&self->xover_high_l); lr4_reset(&self->xover_high_r);
    for (int i = 0; i < AUDIOX_BANDS; ++i) {
        biquad_reset(&self->audiox_l[i]);
        biquad_reset(&self->audiox_r[i]);
    }
    for (int z = 0; z < REG_BANDS; ++z) {
        self->reg[z].env = 0.0;
    }
    for (int i = 0; i < ELISH_DSP_GEQ_BANDS; ++i) {
        biquad_reset(&self->geq_l[i]);
        biquad_reset(&self->geq_r[i]);
    }

    self->envelope = 0.0;
    self->limiter_gain = 1.0;
    self->last_attack_ms = -1.0;
    self->last_release_ms = -1.0;
    self->last_limiter_release_ms = -1.0;
    self->last_sample_rate = -1.0;
    self->lookahead_pos = 0;
    self->last_lookahead_samples = -1;
    memset(self->delay_l, 0, sizeof(self->delay_l));
    memset(self->delay_r, 0, sizeof(self->delay_r));
    memset(self->look_peaks, 0, sizeof(self->look_peaks));

    update_dsp_sample_rate(self, self->host_sr);
    update_compressor_constants(self);
}

static void *dsp_instantiate(const LADSPA_Descriptor *descriptor, unsigned long sample_rate) {
    (void)descriptor;
    SpeakerDsp *self = (SpeakerDsp *)calloc(1, sizeof(*self));
    if (self == NULL) return NULL;

    self->host_sr = (sample_rate >= 8000 && sample_rate <= 192000) ? (double)sample_rate : 48000.0;
    self->active_sr = self->host_sr;
    self->shm_fd = -1;
    self->shm_ptr = NULL;
    self->last_shm_seq = 0xFFFFFFFFU;
    resolve_shm_path(self->shm_path, sizeof(self->shm_path));

    /* Default Audio X active state */
    self->bypass_dsp = 0;
    self->wet_mix = 1.0;
    self->wet_target = 1.0;
    self->intensity = 1.0;
    self->virtual_bass = 1.0;
    for (int i = 0; i < ELISH_DSP_GEQ_BANDS; ++i) {
        self->geq_db[i] = 0.0;
        self->geq_active[i] = 0;
    }

    try_attach_shm(self);
    poll_shm_control(self, 0);
    self->wet_mix = self->wet_target; /* snap on startup */

    dsp_activate(self);
    return self;
}

static void dsp_connect_port(void *handle, unsigned long port, LADSPA_Data *data) {
    SpeakerDsp *self = (SpeakerDsp *)handle;
    if (self == NULL) return;
    switch (port) {
    case PORT_IN_L:            self->in_l = data; break;
    case PORT_IN_R:            self->in_r = data; break;
    case PORT_OUT_L:           self->out_l = data; break;
    case PORT_OUT_R:           self->out_r = data; break;
    case PORT_THRESHOLD:       self->threshold_db = data; break;
    case PORT_RATIO:           self->ratio = data; break;
    case PORT_ATTACK:          self->attack_ms = data; break;
    case PORT_RELEASE:         self->release_ms = data; break;
    case PORT_KNEE:            self->knee_db = data; break;
    case PORT_MAKEUP:          self->makeup_db = data; break;
    case PORT_CEILING:         self->ceiling_db = data; break;
    case PORT_LIMITER_RELEASE: self->limiter_release_ms = data; break;
    case PORT_SAMPLE_RATE:     self->sample_rate = data; break;
    default: break;
    }
}

static void dsp_run(void *handle, unsigned long sample_count) {
    SpeakerDsp *self = (SpeakerDsp *)handle;
    if (self == NULL || self->in_l == NULL || self->in_r == NULL ||
        self->out_l == NULL || self->out_r == NULL) {
        return;
    }

    update_compressor_constants(self);
    poll_shm_control(self, sample_count);

    const double threshold_db = control_or(self->threshold_db, -15.0);
    const double ratio = clamp_double(control_or(self->ratio, 4.0), 1.0, 100.0);
    const double knee_db = clamp_double(control_or(self->knee_db, 6.0), 0.0, 48.0);
    const double makeup_db = clamp_double(control_or(self->makeup_db, 0.0), -48.0, 48.0);
    const double ceiling_lin =
        pow(10.0, clamp_double(control_or(self->ceiling_db, -2.0), -60.0, 0.0) / 20.0);
    const double slope = 1.0 - (1.0 / ratio);

    /* Internal -9 dB pre-trim before aggressive Audio X boosts */
    const double audiox_pre_trim = 0.35481338923357547; /* 10^(-9/20) */
    const double vb_amount = self->virtual_bass;
    const double wet_target = self->wet_target;
    const double wet_slew = self->wet_slew_coef;
    double wet_mix = self->wet_mix;

    double envelope = self->envelope;
    double limiter_gain = self->limiter_gain;
    const double attack_coef = self->attack_coef;
    const double release_coef = self->release_coef;
    const double limiter_attack_coef = self->limiter_attack_coef;
    const double limiter_release_coef = self->limiter_release_coef;

    int lookahead = self->lookahead_samples;
    if (lookahead < 1) lookahead = 1;
    if (lookahead > LIMITER_MAX_LOOKAHEAD - 1) lookahead = LIMITER_MAX_LOOKAHEAD - 1;
    const int ring = lookahead + 1;
    if (self->last_lookahead_samples != lookahead) {
        self->last_lookahead_samples = lookahead;
        self->lookahead_pos = 0;
        memset(self->delay_l, 0, sizeof(self->delay_l));
        memset(self->delay_r, 0, sizeof(self->delay_r));
        memset(self->look_peaks, 0, sizeof(self->look_peaks));
    }
    int pos = self->lookahead_pos;
    if (pos < 0 || pos >= ring) pos = 0;

    for (unsigned long i = 0; i < sample_count; ++i) {
        const double raw_l = isfinite(self->in_l[i]) ? (double)self->in_l[i] : 0.0;
        const double raw_r = isfinite(self->in_r[i]) ? (double)self->in_r[i] : 0.0;

        wet_mix = wet_slew * wet_mix + (1.0 - wet_slew) * wet_target;

        double proc_l = raw_l;
        double proc_r = raw_r;

        if (wet_mix > 1.0e-5) {
            /* Stage 1: 50 Hz sub-bass protection HPF */
            double x_l = biquad_process(&self->hpf_l, raw_l);
            double x_r = biquad_process(&self->hpf_r, raw_r);

            /* Stage 2: Psychoacoustic Virtual Bass (harmonic synthesis) */
            if (vb_amount > 1.0e-4) {
                double mono = 0.5 * (raw_l + raw_r);
                double sub = biquad_process(&self->vb_src_bp, mono);
                /* 2nd harmonic (even, rectified) + 3rd harmonic (odd, soft clip) */
                double h2 = biquad_process(&self->vb_dc_block, fabs(sub));
                double h3 = tanh(3.0 * sub) - sub;
                double harm = 0.89 * h2 + 0.63 * h3;
                harm = tanh(biquad_process(&self->vb_out_bp, harm) * 1.5);
                double vb_add = vb_amount * 0.38 * harm;
                x_l += vb_add;
                x_r += vb_add;
            }

            /* Pre-trim before aggressive Audio X 20-band optimizer */
            x_l *= audiox_pre_trim;
            x_r *= audiox_pre_trim;

            /* Stage 3: 4-band LR4 crossover + Audio X 20-band EQ + 4-band Regulator */
            double lm_l, hm_l, lm_r, hm_r;
            lr4_process(&self->xover_mid_l, x_l, &lm_l, &hm_l);
            lr4_process(&self->xover_mid_r, x_r, &lm_r, &hm_r);

            double b_l[REG_BANDS], b_r[REG_BANDS];
            lr4_process(&self->xover_low_l,  lm_l, &b_l[0], &b_l[1]);
            lr4_process(&self->xover_low_r,  lm_r, &b_r[0], &b_r[1]);
            lr4_process(&self->xover_high_l, hm_l, &b_l[2], &b_l[3]);
            lr4_process(&self->xover_high_r, hm_r, &b_r[2], &b_r[3]);

            /* Apply positive Audio X bands inside their crossover zones */
            for (int k = 0; k < AUDIOX_BANDS; ++k) {
                if (AUDIOX_TABLE[k].gain_db >= 0.0) {
                    int z = AUDIOX_TABLE[k].zone;
                    b_l[z] = biquad_process(&self->audiox_l[k], b_l[z]);
                    b_r[z] = biquad_process(&self->audiox_r[k], b_r[z]);
                }
            }

            /* Apply per-zone dynamic regulator and recombine */
            double sum_l = 0.0, sum_r = 0.0;
            for (int z = 0; z < REG_BANDS; ++z) {
                double zpeak = fmax(fabs(b_l[z]), fabs(b_r[z]));
                double rg = regulator_gain(&self->reg[z], &REG_CONFIGS[z], zpeak);
                sum_l += b_l[z] * rg;
                sum_r += b_r[z] * rg;
            }

            /* Apply negative Audio X resonance notches (e.g. 5813/7125 Hz)
             * post-recombine so crossover tails never fill in the deep notches. */
            for (int k = 0; k < AUDIOX_BANDS; ++k) {
                if (AUDIOX_TABLE[k].gain_db < 0.0) {
                    sum_l = biquad_process(&self->audiox_l[k], sum_l);
                    sum_r = biquad_process(&self->audiox_r[k], sum_r);
                }
            }

            /* Stage 4: 10-band User GEQ */
            for (int k = 0; k < ELISH_DSP_GEQ_BANDS; ++k) {
                if (self->geq_active[k]) {
                    sum_l = biquad_process(&self->geq_l[k], sum_l);
                    sum_r = biquad_process(&self->geq_r[k], sum_r);
                }
            }

            proc_l = wet_mix * sum_l + (1.0 - wet_mix) * raw_l;
            proc_r = wet_mix * sum_r + (1.0 - wet_mix) * raw_r;
        }

        /* Stage 5: Always-Active Safety Compressor + 5 ms Lookahead Peak Limiter */
        const double peak = fmax(fabs(proc_l), fabs(proc_r));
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

        const double comp_gain = pow(10.0, gain_db / 20.0);
        const double comp_l = proc_l * comp_gain;
        const double comp_r = proc_r * comp_gain;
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

        if (!isfinite(out_l)) out_l = 0.0;
        if (!isfinite(out_r)) out_r = 0.0;
        if (out_l >  ceiling_lin) out_l =  ceiling_lin;
        if (out_l < -ceiling_lin) out_l = -ceiling_lin;
        if (out_r >  ceiling_lin) out_r =  ceiling_lin;
        if (out_r < -ceiling_lin) out_r = -ceiling_lin;

        self->out_l[i] = (LADSPA_Data)out_l;
        self->out_r[i] = (LADSPA_Data)out_r;
        pos = (pos + 1) % ring;
    }

    self->wet_mix = wet_mix;
    self->lookahead_pos = pos;
    self->envelope = envelope;
    self->limiter_gain = limiter_gain;
}

static void dsp_cleanup(void *handle) {
    SpeakerDsp *self = (SpeakerDsp *)handle;
    if (self == NULL) return;
    if (self->shm_ptr != NULL) {
        munmap(self->shm_ptr, sizeof(ElishDspControl));
        self->shm_ptr = NULL;
    }
    if (self->shm_fd >= 0) {
        close(self->shm_fd);
        self->shm_fd = -1;
    }
    free(self);
}

static const LADSPA_Descriptor descriptor = {
    .UniqueID = 0x454C5349UL,
    .Label = "elish_speaker_dsp",
    .Properties = LADSPA_PROPERTY_REALTIME | LADSPA_PROPERTY_HARD_RT_CAPABLE,
    .Name = "elish Audio X speaker DSP + safety limiter",
    .Maker = "elish-archlinux",
    .Copyright = "MIT",
    .PortCount = PORT_COUNT,
    .PortDescriptors = port_descriptors,
    .PortNames = port_names,
    .PortRangeHints = port_range_hints,
    .ImplementationData = NULL,
    .instantiate = dsp_instantiate,
    .connect_port = dsp_connect_port,
    .activate = dsp_activate,
    .run = dsp_run,
    .run_adding = NULL,
    .set_run_adding_gain = NULL,
    .deactivate = NULL,
    .cleanup = dsp_cleanup,
};

const LADSPA_Descriptor *ladspa_descriptor(unsigned long index) {
    return index == 0 ? &descriptor : NULL;
}
