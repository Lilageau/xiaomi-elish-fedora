#!/usr/bin/env python3
"""Generate deterministic ICC v2.4 display profiles for Xiaomi Pad 5 Pro (elish).

Provenance
----------
Extracted from the official HyperOS 1 CN fastboot image:
  elish_images_OS1.0.2.0.TKYCNXM_20240507.0000.00_13.0_cn_f8476ce7cc.tgz
  - /vendor/etc/qdcm_calib_data_xiaomi_35_02_0b_video_mode_dual_dsi_cphy_panel.xml (BOE)
  - /vendor/etc/qdcm_calib_data_xiaomi_42_02_0a_video_mode_dual_dsi_cphy_panel.xml (CSOT)
  - /vendor/etc/mdss_dsi_k81_35_02_0b_dual_cphy_video_mi.xml (BOE)
  - /vendor/etc/mdss_dsi_k81_42_02_0a_dual_cphy_video_mi.xml (CSOT)

How the stock calibration maps to ICC v2.4
------------------------------------------
Each QDCM mode applies a 1D IGC (FT=7) -> 17x17x17 3D Gamut LUT (FT=3) -> 1D GC
(FT=8).  For this v1 calibration:
  - The 3D Gamut LUT is fitted via least squares to a linear 3x3 sRGB->panel
    matrix (RMSE <= 0.0066 for BOE, 0.00113 for CSOT hal_srgb).  Each row is
    normalized so white (1, 1, 1) maps to (1, 1, 1), keeping PCS white intact;
    the panel-to-XYZ primaries are then M_srgb_to_xyz * inv(M_norm), Bradford
    adapted from D65 to the ICC D50 PCS.
  - The composed IGC->GC curve encodes the per-channel white-point gain and
    BOE's shadow lift in the 256-entry 16-bit `vcgt` tag, loaded into the SM8250
    DPU hardware GAMMA_LUT by Mutter/colord.
  - Warm/cold presets apply the stock `unlimitedCT` RGB ratios from
    mdss_dsi_k81_*_mi.xml: warm (255, 217, 209), cold (230, 222, 255).

All generated profiles are deterministic (fixed creation date 2024-05-07 and
MD5 profile ID in header bytes 84..99) so builds are reproducible.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import struct
import sys

# Standard sRGB (D65) -> CIE XYZ matrix
M_SRGB_TO_XYZ = (
    (0.4124564, 0.3575761, 0.1804375),
    (0.2126729, 0.7151522, 0.0721750),
    (0.0193339, 0.1191920, 0.9503041),
)

# ICC D50 PCS illuminant white point
D50_XYZ = (0.9642, 1.0000, 0.8249)
D65_XYZ = (0.95047, 1.00000, 1.08883)

# Bradford cone response matrix and its inverse
M_BRADFORD = (
    (0.8951, 0.2664, -0.1614),
    (-0.7502, 1.7135, 0.0367),
    (0.0389, -0.0685, 1.0296),
)

# Stock unlimitedCT RGB multipliers from mdss_dsi_k81_*_mi.xml
WARM_SCALE = (255.0 / 255.0, 217.0 / 255.0, 209.0 / 255.0)
COLD_SCALE = (230.0 / 255.0, 222.0 / 255.0, 255.0 / 255.0)

# Stock eyeCare 3x3 cubic polynomials (c0*T^3 + c1*T^2 + c2*T + c3) and
# PaperMode matrices from mdss_dsi_k81_*_mi.xml (identical on BOE and CSOT).
EYECARE_POLY = (
    (-4.928e-12, 7.184e-08, -2.851e-04, 1.145e+00),
    (-6.080e-13, 1.734e-08, -1.774e-04, 6.187e-01),
    (5.632e-14, -9.018e-10, 1.132e-06, 1.822e-02),
    (2.429e-14, -6.914e-10, 7.057e-06, -2.457e-02),
    (-4.356e-12, 5.555e-08, -1.188e-04, 5.654e-01),
    (2.303e-15, -4.873e-11, 3.038e-07, -5.263e-04),
    (-9.717e-15, 1.705e-10, -5.199e-07, -1.541e-03),
    (-1.324e-13, 2.436e-09, -9.525e-06, -8.931e-03),
    (-7.213e-12, 1.086e-07, -3.350e-04, 4.252e-01),
)
PAPER_COLOR_MAT = (
    (0.686, 0.262, 0.052),
    (0.146, 0.816, 0.038),
    (0.080, 0.268, 0.652),
)
PAPER_BW_MAT = (
    (0.218, 0.693, 0.089),
    (0.218, 0.693, 0.089),
    (0.218, 0.693, 0.089),
)

# Least-squares 3x3 sRGB->panel fits from stock QDCM FT=3 (17x17x17 3D Gamut)
MAT_BOE_HAL_SRGB = (
    (0.77799, 0.20071, 0.03439),
    (0.03791, 1.00735, -0.02807),
    (0.01798, 0.06556, 0.92052),
)
MAT_BOE_HAL_DCIP3 = (
    (0.94292, 0.03249, 0.03671),
    (0.00689, 1.03748, -0.02859),
    (0.00098, -0.00633, 1.00765),
)
MAT_CSOT_HAL_SRGB = (
    (0.77188, 0.18719, 0.03707),
    (0.03606, 0.97141, -0.01182),
    (0.01792, 0.05711, 0.91707),
)
MAT_SMART_MC = (
    (0.93527, 0.01577, 0.03610),
    (0.00602, 1.00083, -0.01490),
    (0.00112, -0.01431, 1.00392),
)

# Stock composed IGC->GC (hal_srgb Mode 18) 256-entry 16-bit VCGT curves
BOE_VCGT_R = (
        0,   704,  1408,  2817,  3074,  3330,  3586,  4035,  4227,  4419,  4611,  4931,  5091,  5251,  5539,  5683,
     5956,  6212,  6452,  6564,  6788,  7124,  7333,  7525,  7717,  8005,  8165,  8421,  8613,  8870,  9094,  9286,
     9526,  9766,  9991, 10183, 10439, 10631, 10887, 11143, 11335, 11560, 11783, 12008, 12231, 12504, 12696, 12999,
    13192, 13433, 13673, 13913, 14153, 14329, 14569, 14809, 15033, 15273, 15499, 15755, 16009, 16233, 16459, 16681,
    16939, 17177, 17420, 17612, 17900, 18124, 18348, 18572, 18828, 19052, 19308, 19532, 19788, 20044, 20300, 20492,
    20748, 20992, 21228, 21457, 21740, 21964, 22209, 22477, 22701, 22925, 23181, 23437, 23661, 23906, 24130, 24397,
    24653, 24882, 25122, 25362, 25612, 25836, 26092, 26380, 26604, 26860, 27084, 27315, 27571, 27827, 28084, 28332,
    28548, 28820, 29092, 29316, 29556, 29804, 30084, 30324, 30548, 30795, 31061, 31285, 31573, 31797, 32069, 32299,
    32565, 32805, 33045, 33285, 33541, 33781, 34037, 34293, 34549, 34806, 35062, 35318, 35590, 35798, 36054, 36326,
    36550, 36822, 37094, 37318, 37606, 37830, 38117, 38342, 38566, 38870, 39110, 39334, 39590, 39894, 40134, 40374,
    40630, 40886, 41142, 41398, 41654, 41926, 42153, 42390, 42662, 42934, 43178, 43430, 43702, 43946, 44214, 44459,
    44726, 44966, 45227, 45494, 45734, 45996, 46278, 46518, 46774, 47030, 47277, 47542, 47798, 48054, 48326, 48582,
    48854, 49071, 49350, 49622, 49904, 50118, 50406, 50629, 50929, 51157, 51441, 51685, 51954, 52210, 52485, 52725,
    52981, 53237, 53493, 53749, 54005, 54276, 54548, 54804, 55076, 55349, 55605, 55860, 56118, 56374, 56660, 56887,
    57171, 57411, 57715, 57955, 58232, 58488, 58744, 59011, 59266, 59522, 59778, 60050, 60306, 60578, 60850, 61115,
    61371, 61627, 61905, 62140, 62417, 62716, 62945, 63229, 63488, 63741, 63998, 64272, 64528, 64830, 65087, 65535,
)
BOE_VCGT_G = (
        0,   688,  1376,  2753,  3010,  3266,  3522,  3971,  4163,  4355,  4547,  4835,  4979,  5123,  5411,  5555,
     5828,  6084,  6324,  6436,  6660,  6948,  7141,  7333,  7525,  7813,  7973,  8213,  8373,  8613,  8853,  9093,
     9334,  9542,  9734,  9926, 10182, 10374, 10631, 10887, 11048, 11271, 11496, 11719, 11944, 12184, 12423, 12680,
    12872, 13112, 13352, 13592, 13770, 14008, 14248, 14442, 14698, 14888, 15177, 15371, 15625, 15849, 16075, 16297,
    16555, 16747, 17035, 17227, 17451, 17675, 17899, 18123, 18379, 18604, 18860, 19084, 19340, 19567, 19788, 20044,
    20236, 20524, 20716, 21004, 21228, 21452, 21696, 21905, 22177, 22385, 22609, 22860, 23084, 23329, 23553, 23820,
    24076, 24306, 24546, 24786, 25010, 25250, 25506, 25746, 25986, 26220, 26444, 26675, 26931, 27187, 27403, 27651,
    27907, 28115, 28387, 28675, 28851, 29099, 29380, 29579, 29844, 30068, 30347, 30580, 30804, 31028, 31338, 31556,
    31796, 32036, 32276, 32516, 32772, 33013, 33269, 33525, 33717, 33973, 34229, 34485, 34721, 34965, 35221, 35429,
    35717, 35939, 36197, 36421, 36709, 36933, 37220, 37445, 37669, 37924, 38181, 38437, 38677, 38933, 39173, 39413,
    39669, 39925, 40181, 40423, 40679, 40901, 41157, 41429, 41640, 41909, 42181, 42405, 42665, 42901, 43178, 43413,
    43637, 43941, 44165, 44405, 44651, 44907, 45189, 45429, 45685, 45941, 46181, 46445, 46701, 46957, 47173, 47429,
    47701, 47918, 48197, 48469, 48692, 48964, 49199, 49456, 49716, 49968, 50224, 50468, 50708, 50993, 51249, 51506,
    51762, 52018, 52274, 52530, 52787, 52995, 53267, 53523, 53795, 54019, 54291, 54579, 54787, 55074, 55314, 55541,
    55826, 56066, 56310, 56610, 56850, 57090, 57345, 57601, 57857, 58113, 58369, 58641, 58897, 59168, 59440, 59648,
    59936, 60208, 60432, 60720, 60943, 61243, 61471, 61755, 62012, 62255, 62524, 62780, 63037, 63293, 63549, 63998,
)
BOE_VCGT_B = (
        0,   624,  1248,  2497,  2738,  2978,  3218,  3634,  3810,  3986,  4162,  4451,  4595,  4739,  4995,  5123,
     5363,  5587,  5796,  5892,  6084,  6372,  6564,  6756,  6932,  7173,  7333,  7573,  7733,  7941,  8149,  8389,
     8581,  8774,  8966,  9158,  9350,  9542,  9798, 10007, 10151, 10374, 10599, 10791, 10983, 11223, 11415, 11655,
    11847, 12023, 12263, 12503, 12681, 12905, 13095, 13289, 13545, 13705, 13959, 14153, 14345, 14602, 14794, 14986,
    15210, 15402, 15626, 15818, 16042, 16266, 16490, 16714, 16906, 17130, 17341, 17546, 17774, 17994, 18186, 18414,
    18634, 18858, 19070, 19278, 19498, 19722, 19946, 20170, 20383, 20591, 20815, 21039, 21247, 21471, 21674, 21936,
    22154, 22320, 22560, 22800, 22986, 23200, 23456, 23690, 23872, 24128, 24304, 24561, 24753, 25009, 25201, 25449,
    25665, 25873, 26089, 26369, 26545, 26753, 27009, 27185, 27409, 27633, 27857, 28082, 28306, 28530, 28802, 28994,
    29234, 29474, 29650, 29890, 30146, 30322, 30578, 30834, 31026, 31282, 31474, 31710, 31938, 32146, 32402, 32610,
    32834, 33056, 33312, 33538, 33762, 33986, 34210, 34434, 34658, 34898, 35138, 35362, 35554, 35794, 36034, 36259,
    36466, 36722, 36964, 37170, 37412, 37634, 37860, 38098, 38306, 38565, 38786, 39010, 39218, 39462, 39718, 39910,
    40167, 40418, 40615, 40871, 41063, 41298, 41538, 41778, 42024, 42225, 42465, 42729, 42929, 43178, 43393, 43626,
    43857, 44074, 44331, 44561, 44785, 45035, 45227, 45484, 45740, 45968, 46188, 46432, 46637, 46893, 47104, 47344,
    47598, 47854, 48047, 48302, 48495, 48767, 49007, 49231, 49456, 49712, 49935, 50160, 50416, 50654, 50865, 51118,
    51342, 51570, 51822, 52061, 52274, 52530, 52733, 52989, 53235, 53437, 53692, 53940, 54156, 54388, 54645, 54901,
    55131, 55349, 55605, 55851, 56054, 56310, 56538, 56778, 57015, 57258, 57498, 57719, 57976, 58185, 58441, 58873,
)
CSOT_VCGT_R = (
        0,   208,   416,   832,  1040,  1248,  1456,  1872,  2080,  2289,  2497,  2881,  3073,  3265,  3585,  3745,
     4065,  4386,  4674,  4802,  5058,  5442,  5683,  5907,  6131,  6467,  6659,  6948,  7140,  7428,  7700,  7940,
     8228,  8485,  8709,  8901,  9221,  9461,  9734, 10037, 10246, 10502, 10758, 11014, 11239, 11526, 11782, 12039,
    12294, 12550, 12840, 13080, 13320, 13560, 13800, 14040, 14328, 14568, 14856, 15114, 15368, 15627, 15880, 16139,
    16427, 16664, 16907, 17160, 17387, 17675, 17912, 18187, 18444, 18712, 18988, 19212, 19468, 19724, 19980, 20236,
    20492, 20780, 20992, 21260, 21548, 21772, 22060, 22284, 22561, 22796, 23052, 23308, 23554, 23842, 24066, 24332,
    24594, 24844, 25122, 25362, 25612, 25891, 26147, 26387, 26627, 26924, 27148, 27404, 27660, 27916, 28172, 28460,
    28676, 28948, 29220, 29508, 29708, 29956, 30276, 30476, 30741, 31029, 31253, 31541, 31765, 32011, 32325, 32517,
    32821, 33061, 33301, 33541, 33797, 34102, 34358, 34614, 34870, 35126, 35382, 35638, 35846, 36118, 36374, 36646,
    36899, 37142, 37414, 37638, 37926, 38181, 38438, 38693, 38950, 39190, 39462, 39719, 39959, 40215, 40487, 40759,
    41015, 41271, 41527, 41783, 42039, 42281, 42537, 42775, 43047, 43319, 43562, 43815, 44087, 44311, 44599, 44823,
    45111, 45351, 45612, 45879, 46119, 46381, 46637, 46903, 47158, 47414, 47654, 47926, 48182, 48438, 48687, 48943,
    49199, 49446, 49712, 49968, 50230, 50481, 50726, 50993, 51254, 51506, 51762, 52006, 52274, 52530, 52787, 53045,
    53301, 53557, 53813, 54069, 54325, 54580, 54837, 55093, 55349, 55605, 55862, 56118, 56374, 56630, 56887, 57143,
    57399, 57655, 57912, 58168, 58424, 58680, 58937, 59193, 59449, 59705, 59962, 60218, 60474, 60730, 60987, 61243,
    61499, 61755, 62012, 62268, 62524, 62785, 63037, 63293, 63552, 63805, 64062, 64318, 64574, 64830, 65087, 65535,
)
CSOT_VCGT_G = (
        0,   192,   384,   768,   960,  1152,  1344,  1728,  1920,  2112,  2305,  2657,  2833,  3009,  3329,  3489,
     3793,  4081,  4354,  4482,  4738,  5122,  5362,  5586,  5795,  6083,  6307,  6612,  6772,  7043,  7316,  7556,
     7796,  8036,  8276,  8516,  8773,  9012,  9285,  9541,  9733,  9989, 10245, 10502, 10758, 11031, 11270, 11527,
    11719, 12023, 12263, 12503, 12743, 12983, 13223, 13463, 13752, 13992, 14218, 14504, 14730, 14986, 15240, 15464,
    15736, 15978, 16232, 16458, 16683, 16971, 17195, 17419, 17739, 17963, 18219, 18443, 18699, 18955, 19211, 19439,
    19659, 19947, 20203, 20427, 20704, 20939, 21184, 21452, 21676, 21900, 22160, 22412, 22657, 22892, 23148, 23409,
    23633, 23884, 24161, 24402, 24626, 24876, 25131, 25362, 25643, 25899, 26123, 26354, 26610, 26867, 27123, 27395,
    27587, 27859, 28131, 28395, 28595, 28843, 29123, 29363, 29587, 29876, 30100, 30324, 30612, 30836, 31108, 31300,
    31604, 31844, 32084, 32324, 32580, 32820, 33076, 33332, 33589, 33825, 34037, 34293, 34565, 34785, 35029, 35301,
    35525, 35797, 36005, 36293, 36517, 36805, 37029, 37253, 37540, 37781, 38021, 38245, 38501, 38757, 39014, 39270,
    39477, 39733, 39989, 40245, 40501, 40743, 40965, 41237, 41509, 41717, 41989, 42217, 42485, 42709, 42985, 43221,
    43445, 43749, 43973, 44213, 44453, 44693, 44933, 45173, 45429, 45685, 45932, 46197, 46453, 46701, 46917, 47173,
    47444, 47662, 47940, 48174, 48431, 48644, 48932, 49156, 49396, 49648, 49924, 50148, 50388, 50644, 50883, 51123,
    51379, 51635, 51891, 52146, 52402, 52659, 52883, 53139, 53363, 53634, 53876, 54130, 54388, 54626, 54866, 55093,
    55349, 55605, 55857, 56097, 56337, 56577, 56833, 57089, 57345, 57591, 57848, 58104, 58320, 58592, 58809, 59072,
    59321, 59567, 59834, 60079, 60303, 60543, 60794, 61051, 61307, 61563, 61790, 62030, 62285, 62541, 62780, 63229,
)
CSOT_VCGT_B = (
        0,   176,   352,   704,   864,  1024,  1184,  1520,  1696,  1872,  2048,  2369,  2529,  2689,  3009,  3169,
     3457,  3713,  3969,  4098,  4354,  4690,  4914,  5138,  5347,  5635,  5827,  6099,  6259,  6499,  6755,  7043,
     7236,  7460,  7684,  7876,  8196,  8389,  8645,  8901,  9093,  9349,  9574,  9797, 10022, 10309, 10518, 10758,
    10950, 11254, 11494, 11735, 11975, 12151, 12391, 12631, 12855, 13095, 13321, 13577, 13831, 14055, 14281, 14503,
    14761, 14999, 15241, 15433, 15703, 15946, 16170, 16394, 16650, 16874, 17130, 17354, 17581, 17802, 18058, 18286,
    18506, 18750, 18986, 19214, 19487, 19722, 19946, 20170, 20394, 20618, 20874, 21130, 21354, 21600, 21802, 22064,
    22288, 22512, 22752, 22992, 23216, 23456, 23712, 23953, 24170, 24426, 24625, 24881, 25137, 25329, 25585, 25834,
    26049, 26314, 26529, 26793, 26994, 27202, 27522, 27698, 27922, 28146, 28434, 28658, 28882, 29106, 29378, 29570,
    29810, 30050, 30290, 30531, 30787, 30963, 31219, 31475, 31731, 31923, 32179, 32415, 32643, 32915, 33107, 33315,
    33603, 33811, 34081, 34307, 34531, 34755, 34979, 35234, 35490, 35731, 35939, 36195, 36387, 36643, 36867, 37107,
    37363, 37604, 37811, 38067, 38309, 38531, 38757, 38995, 39206, 39475, 39683, 39971, 40179, 40403, 40627, 40871,
    41128, 41379, 41603, 41832, 42083, 42281, 42537, 42739, 42994, 43242, 43490, 43698, 43946, 44146, 44418, 44651,
    44882, 45099, 45356, 45586, 45810, 46060, 46306, 46530, 46769, 46993, 47233, 47457, 47697, 47953, 48174, 48431,
    48625, 48881, 49135, 49328, 49584, 49840, 50064, 50288, 50528, 50752, 50993, 51247, 51455, 51698, 51954, 52207,
    52402, 52659, 52911, 53107, 53363, 53566, 53822, 54068, 54270, 54526, 54773, 54989, 55221, 55477, 55725, 55933,
    56182, 56428, 56652, 56887, 57100, 57340, 57591, 57848, 58043, 58296, 58523, 58762, 59001, 59257, 59466, 59898,
)

IDENTITY_VCGT = tuple(int(round(i * 65535.0 / 255.0)) for i in range(256))

PROVENANCE_COPYRIGHT = (
    "Extracted from Xiaomi Pad 5 Pro HyperOS 1 OS1.0.2.0.TKYCNXM "
    "vendor QDCM calibration (v1)."
)


def matmul(a, b):
    return [
        [sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)]
        for i in range(3)
    ]


def matvec(m, v):
    return [sum(m[i][j] * v[j] for j in range(3)) for i in range(3)]


def matinv(a):
    det = (
        a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
        - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
        + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
    )
    if abs(det) < 1e-12:
        raise ValueError("singular 3x3 matrix")
    inv = [[0.0] * 3 for _ in range(3)]
    for i in range(3):
        for j in range(3):
            r = [k for k in range(3) if k != j]
            c = [k for k in range(3) if k != i]
            cof = (
                a[r[0]][c[0]] * a[r[1]][c[1]]
                - a[r[0]][c[1]] * a[r[1]][c[0]]
            ) * ((-1) ** (i + j))
            inv[i][j] = cof / det
    return inv


def bradford_matrix(src_xyz, dst_xyz):
    src_lms = matvec(M_BRADFORD, src_xyz)
    dst_lms = matvec(M_BRADFORD, dst_xyz)
    diag = [
        [dst_lms[0] / src_lms[0], 0.0, 0.0],
        [0.0, dst_lms[1] / src_lms[1], 0.0],
        [0.0, 0.0, dst_lms[2] / src_lms[2]],
    ]
    return matmul(matmul(matinv(M_BRADFORD), diag), M_BRADFORD)


M_CHAD_D65_TO_D50 = bradford_matrix(D65_XYZ, D50_XYZ)


def panel_to_pcs_d50(m_srgb_to_panel):
    m_norm = [[x / sum(row) for x in row] for row in m_srgb_to_panel]
    m_panel_to_xyz_d65 = matmul(M_SRGB_TO_XYZ, matinv(m_norm))
    return matmul(M_CHAD_D65_TO_D50, m_panel_to_xyz_d65)


def scale_vcgt(vcgt_rgb, scales):
    out = []
    for ch, s in zip(vcgt_rgb, scales):
        out.append(tuple(max(0, min(65535, int(round(v * s)))) for v in ch))
    return tuple(out)


def s15fixed16(val: float) -> int:
    return int(round(val * 65536.0))


def pack_xyz_tag(x: float, y: float, z: float) -> bytes:
    return struct.pack(
        ">4sIiii", b"XYZ ", 0, s15fixed16(x), s15fixed16(y), s15fixed16(z)
    )


def pack_sf32_tag(matrix_3x3) -> bytes:
    vals = [s15fixed16(matrix_3x3[r][c]) for r in range(3) for c in range(3)]
    return struct.pack(">4sI9i", b"sf32", 0, *vals)


def pack_text_tag(text: str) -> bytes:
    data = text.encode("ascii") + b"\x00"
    return struct.pack(">4sI", b"text", 0) + data


def pack_desc_tag(desc: str) -> bytes:
    raw = desc.encode("ascii") + b"\x00"
    # ICC v2 textDescriptionType: ASCII count + ASCII bytes,
    # Unicode language/count (0), ScriptCode code/count (0) + 67-byte pad.
    return (
        struct.pack(">4sII", b"desc", 0, len(raw))
        + raw
        + struct.pack(">IIB", 0, 0, 0)
        + b"\x00" * 67
    )


def pack_srgb_trc_tag() -> bytes:
    # 256-entry exact piecewise sRGB EOTF LUT (ICC curv type)
    entries = []
    for i in range(256):
        s = i / 255.0
        if s <= 0.04045:
            lin = s / 12.92
        else:
            lin = ((s + 0.055) / 1.055) ** 2.4
        entries.append(max(0, min(65535, int(round(lin * 65535.0)))))
    return struct.pack(">4sII", b"curv", 0, len(entries)) + struct.pack(
        f">{len(entries)}H", *entries
    )


def pack_vcgt_tag(vcgt_rgb) -> bytes:
    # Apple/colord VCGT table type: sig='vcgt', reserved=0, table_type=0,
    # channels=3, entries=256, entry_size=2 bytes (big-endian u16).
    header = struct.pack(">4sIIHHH", b"vcgt", 0, 0, 3, 256, 2)
    payload = b"".join(struct.pack(">256H", *ch) for ch in vcgt_rgb)
    return header + payload


def pad4(buf: bytes) -> bytes:
    rem = len(buf) % 4
    return buf if rem == 0 else buf + b"\x00" * (4 - rem)


def build_icc_v24(desc: str, m_srgb_to_panel, vcgt_rgb) -> bytes:
    m_pcs = panel_to_pcs_d50(m_srgb_to_panel)
    r_xyz = (m_pcs[0][0], m_pcs[1][0], m_pcs[2][0])
    g_xyz = (m_pcs[0][1], m_pcs[1][1], m_pcs[2][1])
    b_xyz = (m_pcs[0][2], m_pcs[1][2], m_pcs[2][2])

    trc_blob = pack_srgb_trc_tag()
    tags = [
        (b"desc", pack_desc_tag(desc)),
        (b"cprt", pack_text_tag(PROVENANCE_COPYRIGHT)),
        (b"wtpt", pack_xyz_tag(*D50_XYZ)),
        (b"chad", pack_sf32_tag(M_CHAD_D65_TO_D50)),
        (b"rXYZ", pack_xyz_tag(*r_xyz)),
        (b"gXYZ", pack_xyz_tag(*g_xyz)),
        (b"bXYZ", pack_xyz_tag(*b_xyz)),
        (b"rTRC", trc_blob),
        (b"gTRC", trc_blob),
        (b"bTRC", trc_blob),
        (b"vcgt", pack_vcgt_tag(vcgt_rgb)),
    ]

    tag_table_offset = 128 + 4 + 12 * len(tags)
    offset = tag_table_offset
    directory = bytearray()
    body = bytearray()
    seen_payloads = {}

    for sig, payload in tags:
        if payload in seen_payloads:
            tag_off, tag_len = seen_payloads[payload]
        else:
            tag_off = offset
            tag_len = len(payload)
            padded = pad4(payload)
            body.extend(padded)
            offset += len(padded)
            seen_payloads[payload] = (tag_off, tag_len)
        directory.extend(struct.pack(">4sII", sig, tag_off, tag_len))

    total_size = 128 + 4 + len(directory) + len(body)
    header = bytearray(128)
    struct.pack_into(">I", header, 0, total_size)
    header[4:8] = b"    "  # CMM type
    struct.pack_into(">I", header, 8, 0x02400000)  # ICC v2.4.0
    header[12:16] = b"mntr"  # Display device class
    header[16:20] = b"RGB "  # Color space
    header[20:24] = b"XYZ "  # PCS
    # Fixed creation timestamp matching HyperOS OS1.0.2.0.TKYCNXM (2024-05-07)
    struct.pack_into(">6H", header, 24, 2024, 5, 7, 0, 0, 0)
    header[36:40] = b"acsp"  # Profile file signature
    header[40:44] = b"APPL"  # Primary platform signature
    header[48:52] = b"none"  # Device manufacturer
    header[52:56] = b"none"  # Device model
    struct.pack_into(">I", header, 64, 0)  # Perceptual rendering intent
    struct.pack_into(
        ">iii",
        header,
        68,
        s15fixed16(D50_XYZ[0]),
        s15fixed16(D50_XYZ[1]),
        s15fixed16(D50_XYZ[2]),
    )
    header[80:84] = b"ELSH"  # Profile creator

    icc = bytearray(header)
    icc.extend(struct.pack(">I", len(tags)))
    icc.extend(directory)
    icc.extend(body)

    # Profile ID (MD5 with flags, intent, and profile ID zeroed per ICC spec)
    digest_input = bytearray(icc)
    digest_input[44:48] = b"\x00" * 4
    digest_input[64:68] = b"\x00" * 4
    digest_input[84:100] = b"\x00" * 16
    icc[84:100] = hashlib.md5(digest_input).digest()
    return bytes(icc)


def preset_specs(panel: str):
    boe_d65_vcgt = (BOE_VCGT_R, BOE_VCGT_G, BOE_VCGT_B)
    csot_d65_vcgt = (CSOT_VCGT_R, CSOT_VCGT_G, CSOT_VCGT_B)
    id_vcgt = (IDENTITY_VCGT, IDENTITY_VCGT, IDENTITY_VCGT)

    table = {
        "boe": [
            (
                "elish-boe-original-srgb.icc",
                "Xiaomi Pad 5 Pro (BOE) - Stock Original (sRGB D65)",
                MAT_BOE_HAL_SRGB,
                boe_d65_vcgt,
            ),
            (
                "elish-boe-vivid.icc",
                "Xiaomi Pad 5 Pro (BOE) - Stock Vivid (Wide Native)",
                MAT_SMART_MC,
                id_vcgt,
            ),
            (
                "elish-boe-p3.icc",
                "Xiaomi Pad 5 Pro (BOE) - Stock DCI-P3 (D65)",
                MAT_BOE_HAL_DCIP3,
                boe_d65_vcgt,
            ),
            (
                "elish-boe-warm.icc",
                "Xiaomi Pad 5 Pro (BOE) - Stock Warm (sRGB)",
                MAT_BOE_HAL_SRGB,
                scale_vcgt(boe_d65_vcgt, WARM_SCALE),
            ),
            (
                "elish-boe-cold.icc",
                "Xiaomi Pad 5 Pro (BOE) - Stock Cold (Wide)",
                MAT_SMART_MC,
                scale_vcgt(id_vcgt, COLD_SCALE),
            ),
        ],
        "csot": [
            (
                "elish-csot-original-srgb.icc",
                "Xiaomi Pad 5 Pro (CSOT) - Stock Original (sRGB D65)",
                MAT_CSOT_HAL_SRGB,
                csot_d65_vcgt,
            ),
            (
                "elish-csot-vivid.icc",
                "Xiaomi Pad 5 Pro (CSOT) - Stock Vivid (Wide Native)",
                MAT_SMART_MC,
                id_vcgt,
            ),
            (
                "elish-csot-p3.icc",
                "Xiaomi Pad 5 Pro (CSOT) - Stock DCI-P3 (D65)",
                MAT_SMART_MC,
                csot_d65_vcgt,
            ),
            (
                "elish-csot-warm.icc",
                "Xiaomi Pad 5 Pro (CSOT) - Stock Warm (sRGB)",
                MAT_CSOT_HAL_SRGB,
                scale_vcgt(csot_d65_vcgt, WARM_SCALE),
            ),
            (
                "elish-csot-cold.icc",
                "Xiaomi Pad 5 Pro (CSOT) - Stock Cold (Wide)",
                MAT_SMART_MC,
                scale_vcgt(id_vcgt, COLD_SCALE),
            ),
        ],
    }
    if panel == "all":
        return table["boe"] + table["csot"]
    return table[panel]


def verify_icc_bytes(name: str, data: bytes) -> None:
    if len(data) < 132:
        raise ValueError(f"{name}: truncated ICC ({len(data)} bytes)")
    size, ver = struct.unpack_from(">I4xI", data, 0)
    if size != len(data):
        raise ValueError(f"{name}: header size {size} != {len(data)}")
    if ver != 0x02400000:
        raise ValueError(f"{name}: unexpected ICC version 0x{ver:08x}")
    if data[36:40] != b"acsp":
        raise ValueError(f"{name}: missing acsp signature")
    if data[12:16] != b"mntr" or data[16:20] != b"RGB " or data[20:24] != b"XYZ ":
        raise ValueError(f"{name}: unexpected profile class/space/pcs")

    tag_count = struct.unpack_from(">I", data, 128)[0]
    tags = {}
    for i in range(tag_count):
        sig, off, length = struct.unpack_from(">4sII", data, 132 + i * 12)
        if off + length > len(data):
            raise ValueError(f"{name}: tag {sig!r} out of bounds")
        tags[sig] = data[off : off + length]

    required = {
        b"desc", b"cprt", b"wtpt", b"chad",
        b"rXYZ", b"gXYZ", b"bXYZ",
        b"rTRC", b"gTRC", b"bTRC", b"vcgt",
    }
    missing = required - set(tags)
    if missing:
        raise ValueError(f"{name}: missing tags {sorted(missing)}")

    # Verify primary columns sum to D50 PCS illuminant
    xyz_sum = [0.0, 0.0, 0.0]
    for sig in (b"rXYZ", b"gXYZ", b"bXYZ"):
        vals = struct.unpack_from(">3i", tags[sig], 8)
        for i in range(3):
            xyz_sum[i] += vals[i] / 65536.0
    for i, target in enumerate(D50_XYZ):
        if abs(xyz_sum[i] - target) > 2e-4:
            raise ValueError(
                f"{name}: XYZ sum[{i}]={xyz_sum[i]:.5f} != D50 {target:.5f}"
            )

    # Verify VCGT layout and monotonicity
    vsig, _res, vtype, nch, nent, esize = struct.unpack_from(">4sIIHHH", tags[b"vcgt"], 0)
    if (vsig, vtype, nch, nent, esize) != (b"vcgt", 0, 3, 256, 2):
        raise ValueError(f"{name}: malformed vcgt header")
    for ch in range(3):
        arr = struct.unpack_from(">256H", tags[b"vcgt"], 18 + ch * 512)
        if any(arr[i] > arr[i + 1] for i in range(255)):
            raise ValueError(f"{name}: vcgt channel {ch} is not monotonic")


def srgb_eotf(val: float) -> float:
    return val / 12.92 if val <= 0.04045 else ((val + 0.055) / 1.055) ** 2.4


def srgb_oetf(val: float) -> float:
    val = max(0.0, min(1.0, val))
    return 12.92 * val if val <= 0.0031308 else 1.055 * (val ** (1.0 / 2.4)) - 0.055


def eyecare_matrix(cct: float):
    # Evaluate stock cubic polynomial and normalize so max row sum == 1.0
    # (prevents clipping while preserving the warm chromaticity ratio).
    flat = [
        c0 * cct ** 3 + c1 * cct ** 2 + c2 * cct + c3
        for c0, c1, c2, c3 in EYECARE_POLY
    ]
    mat = [flat[0:3], flat[3:6], flat[6:9]]
    max_row = max(sum(row) for row in mat)
    if max_row > 0:
        mat = [[v / max_row for v in row] for row in mat]
    return mat


def build_cube_lut(title: str, mat_3x3, size: int = 17) -> str:
    # Adobe .cube 3D LUT format: red varies fastest, blue varies slowest.
    lines = [
        f'TITLE "{title}"',
        f"LUT_3D_SIZE {size}",
        "DOMAIN_MIN 0.0 0.0 0.0",
        "DOMAIN_MAX 1.0 1.0 1.0",
    ]
    denom = float(size - 1)
    for bi in range(size):
        b_lin = srgb_eotf(bi / denom)
        for gi in range(size):
            g_lin = srgb_eotf(gi / denom)
            for ri in range(size):
                r_lin = srgb_eotf(ri / denom)
                ro = srgb_oetf(
                    mat_3x3[0][0] * r_lin + mat_3x3[0][1] * g_lin + mat_3x3[0][2] * b_lin
                )
                go = srgb_oetf(
                    mat_3x3[1][0] * r_lin + mat_3x3[1][1] * g_lin + mat_3x3[1][2] * b_lin
                )
                bo = srgb_oetf(
                    mat_3x3[2][0] * r_lin + mat_3x3[2][1] * g_lin + mat_3x3[2][2] * b_lin
                )
                lines.append(f"{ro:.6f} {go:.6f} {bo:.6f}")
    return "\n".join(lines) + "\n"


def lut_specs():
    return [
        ("elish-eyecare-low.cube", "Elish Stock EyeCare Low (5500K)", eyecare_matrix(5500.0)),
        ("elish-eyecare-medium.cube", "Elish Stock EyeCare Medium (4700K)", eyecare_matrix(4700.0)),
        ("elish-eyecare-high.cube", "Elish Stock EyeCare High (4000K)", eyecare_matrix(4000.0)),
        ("elish-paper-color.cube", "Elish Stock PaperMode Color", PAPER_COLOR_MAT),
        ("elish-paper-bw.cube", "Elish Stock PaperMode Monochrome", PAPER_BW_MAT),
    ]


def verify_cube_text(name: str, text: str, expected_size: int = 17) -> None:
    lines = [ln.strip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")]
    if f"LUT_3D_SIZE {expected_size}" not in lines:
        raise ValueError(f"{name}: missing LUT_3D_SIZE {expected_size}")
    data_lines = [ln for ln in lines if ln[0].isdigit() or ln[0] == "-"]
    expected = expected_size ** 3
    if len(data_lines) != expected:
        raise ValueError(f"{name}: expected {expected} rows, got {len(data_lines)}")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Generate stock HyperOS 1 ICC v2.4 profiles and .cube LUTs for elish."
    )
    ap.add_argument(
        "--out",
        default="/usr/share/color/icc/elish",
        help="output directory (default: %(default)s)",
    )
    ap.add_argument(
        "--panel",
        choices=("all", "boe", "csot"),
        default="all",
        help="panel variant to generate (default: all)",
    )
    ap.add_argument(
        "--with-luts",
        action="store_true",
        help="also generate stock eyeCare and PaperMode .cube 3D LUTs",
    )
    ap.add_argument(
        "--luts-out",
        default=None,
        help="output directory for .cube LUTs (defaults to --out)",
    )
    ap.add_argument(
        "--list",
        action="store_true",
        help="list generated profile filenames and descriptions",
    )
    ap.add_argument(
        "--verify",
        action="store_true",
        help="verify header, tags, D50 white sum, monotonic VCGT, and LUT shape",
    )
    args = ap.parse_args()

    specs = preset_specs(args.panel)
    if args.list:
        for fname, desc, _mat, _vcgt in specs:
            print(f"{fname}\t{desc}")
        if args.with_luts:
            for fname, desc, _mat in lut_specs():
                print(f"{fname}\t{desc}")
        return 0

    os.makedirs(args.out, exist_ok=True)
    for fname, desc, mat, vcgt in specs:
        data = build_icc_v24(desc, mat, vcgt)
        if args.verify:
            verify_icc_bytes(fname, data)
        out_path = os.path.join(args.out, fname)
        with open(out_path, "wb") as fh:
            fh.write(data)

    if args.with_luts or args.luts_out:
        luts_dir = args.luts_out or args.out
        os.makedirs(luts_dir, exist_ok=True)
        for fname, title, mat in lut_specs():
            text = build_cube_lut(title, mat)
            if args.verify:
                verify_cube_text(fname, text)
            with open(os.path.join(luts_dir, fname), "w", encoding="ascii") as fh:
                fh.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
