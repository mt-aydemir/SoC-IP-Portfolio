/*
 * tfa_softmax.h - golden model of the online softmax unit (tfa_softmax_spec).
 *
 * One pass over a row keeps, per partial sum, an integer running maximum k
 * of the base-2 exponents and a sum d of 2^(t - k) in fp32. When k grows,
 * d is rescaled by a power of two: an exponent subtraction, exact, so no
 * second exponential is needed. A second pass over the stored row writes
 * p = bf16(2^(t - k) x bf16(1/d)).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_SOFTMAX_H
#define TFA_SOFTMAX_H

#include <stdint.h>

#define TFA_OSM_SUBACC 4       /* partial sums per lane (spec 4.2) */
#define TFA_OSM_K_EMPTY (-128) /* k of a partial that has seen no element */

/* A partial result: integer maximum k and sum d (fp32 bits, d >= +0). */
typedef struct {
    int32_t k;
    uint32_t d;
} tfa_osm_t;

/* The empty partial: k = -128, d = +0. */
tfa_osm_t tfa_osm_empty(void);

/* d * 2^s for d >= +0 and s <= 0, exact; a result below 2^-126 is +0. */
uint32_t tfa_osm_scale2(uint32_t d, int32_t s);

/* Add one element, given as its Q8.16 base-2 argument t (spec 4.1). */
void tfa_osm_push(tfa_osm_t *p, int64_t t);

/* (k1, d1) (+) (k2, d2): max of k, then scale2(d1) + scale2(d2). */
tfa_osm_t tfa_osm_merge(tfa_osm_t a, tfa_osm_t b);

/*
 * Softmax of one row of `len` bf16 elements arriving `lanes` per beat
 * (len a multiple of lanes, lanes a power of two from 1 to 16).
 * keep[i] == 0 masks element i: it takes no part and its output is +0;
 * keep == NULL keeps every element. Writes p[0..len-1] (bf16 bits) and,
 * if stats is non-NULL, the row's merged (k, d).
 * Returns 0, or -1 for parameters out of range.
 */
int tfa_softmax_row(const uint16_t *x, const uint8_t *keep, unsigned len,
                    unsigned lanes, uint16_t *p, tfa_osm_t *stats);

#endif /* TFA_SOFTMAX_H */
