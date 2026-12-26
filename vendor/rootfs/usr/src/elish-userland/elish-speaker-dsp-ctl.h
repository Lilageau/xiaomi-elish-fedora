/*
 * elish-speaker-dsp-ctl.h
 *
 * Shared lock-free control structure between elish-speaker-dsp.so (PipeWire
 * LADSPA audio thread) and elish-speaker-dsp-ctl / future GTK4 GUI.
 *
 * SPDX-License-Identifier: MIT
 */

#ifndef ELISH_SPEAKER_DSP_CTL_H
#define ELISH_SPEAKER_DSP_CTL_H

#include <stdint.h>

#define ELISH_DSP_SHM_MAGIC   0x45445350U /* "EDSP" */
#define ELISH_DSP_SHM_VERSION 1U
#define ELISH_DSP_GEQ_BANDS   10

static const double ELISH_DSP_GEQ_FREQS[ELISH_DSP_GEQ_BANDS] = {
    31.0, 62.0, 125.0, 250.0, 500.0,
    1000.0, 2000.0, 4000.0, 8000.0, 16000.0
};

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t seq;         /* seqlock: odd while writing, even when stable */
    uint32_t bypass_dsp;  /* 0 = Audio X + VB + GEQ active; 1 = bypass (safety comp/lim stays ON) */
    float    intensity;   /* 0.0 .. 1.5 (default 1.0 = 100% Audio X curve) */
    float    virtual_bass;/* 0.0 .. 1.5 (default 1.0 = dax-default harmonic mix) */
    float    geq_db[ELISH_DSP_GEQ_BANDS]; /* -12.0 .. +12.0 dB */
    float    reserved[8]; /* reserved for Phase 2 GUI controls */
} ElishDspControl;

#endif /* ELISH_SPEAKER_DSP_CTL_H */
