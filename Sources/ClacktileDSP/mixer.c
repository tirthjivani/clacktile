// ClacktileDSP mixer: the real-time half of Clacktile.
//
// Threads and who touches what
// ----------------------------
//   producer (event tap)  kc_mixer_push(KC_QUEUE_INPUT)  -> queue[0].head
//   producer (main)       kc_mixer_push(KC_QUEUE_UI)     -> queue[1].head
//   main                  set_bank / set_rendering / set_master_gain / panic
//   render (CoreAudio)    kc_mixer_render                -> queue tails, voices,
//                                                          retired_upto, stats
//
// Everything is allocated in kc_mixer_create, pre-touched (no first-touch
// fault) and wired with mlock, so idle-time compression or swap cannot page
// the voice/queue memory out between keystrokes. (The code pages themselves
// are file-backed and not wired.) After that, no function in this
// file allocates, locks, logs or makes a system call, so the resident
// footprint cannot grow no matter how many triggers arrive.
//
// Real-time safety rules followed below:
//   * The render thread only ever performs wait-free operations: plain loads/
//     stores and C11 atomics (single LDAR/STLR/LDADD/SWP on arm64).
//   * The render thread never waits for anything. If something cannot be done
//     this cycle (a trigger that would need a slot while the fade pool is
//     full), it is retried next cycle instead.
//   * No recursive filter state exists anywhere (fades are linear to exactly
//     zero, master gain snaps to its target), so nothing can decay into
//     denormals; the output stage additionally flushes denormals, NaN and Inf
//     by bit pattern, which -ffast-math cannot optimise away.

#include "ClacktileDSP.h"

#include <math.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

// ---------------------------------------------------------------------------
// Tunables
// ---------------------------------------------------------------------------

/// Apple Silicon L1/L2 line size is 128 bytes (hw.cachelinesize). Separating
/// producer- and consumer-written fields by this much avoids false sharing.
#define KC_CACHE_LINE 128

#define KC_MAX_VOICES_LIMIT 256u
#define KC_QUEUE_MIN 16u
#define KC_QUEUE_MAX (1u << 20)

/// Fade used when a bank is swapped out or on panic.
#define KC_FADE_BANK_SECONDS 0.002
/// Fade for a stolen voice (moved to the fade pool).
#define KC_FADE_STEAL_SECONDS 0.001
/// Emergency fade for the oldest fade-pool entry when the pool is full.
#define KC_FADE_FAST_SECONDS 0.00025
/// Master gain one-pole time constant (applied per buffer as a linear ramp).
#define KC_GAIN_TAU_SECONDS 0.005

/// Soft limiter knee: identity below this (-1.94 dBFS; a single key at full
/// volume stays clean, only overlapping keys get limited), smooth saturation
/// towards 1.0 above it.
#define KC_LIMIT_KNEE 0.8f
/// Largest float strictly below 1.0f: the output never reaches +-1.
#define KC_OUT_MAX 0x1.fffffep-1f
/// Inputs beyond this are clamped before the limiter so its arithmetic can
/// never overflow (and the limiter output is ~1.0 there anyway).
#define KC_LIMIT_INPUT_CLAMP 1.0e6f

/// 1.0 in 32.32 fixed point.
#define KC_FP_ONE (UINT64_C(1) << 32)

// ---------------------------------------------------------------------------
// Data structures
// ---------------------------------------------------------------------------

/// One playing sample. 64-bit fields first to avoid padding.
typedef struct kc_voice {
    const float *data;     ///< sample data (owned by the bank, not by us)
    uint64_t pos;          ///< read position, 32.32 fixed point, in source frames
    uint64_t step;         ///< position increment per output frame (= rate)
    uint64_t generation;   ///< bank generation this voice reads from
    uint64_t serial;       ///< monotonically increasing; age within the fade pool
    float gl, gr;          ///< equal-power pan gains * trigger gain
    float env;             ///< fade envelope at the start of the next frame (1 = none)
    float dec;             ///< envelope decrement per frame while fading
    uint32_t frames;       ///< sample length
    uint32_t fade_left;    ///< frames until the fade reaches 0; 0 = not fading
    uint32_t fresh;        ///< started this cycle and not yet mixed (inaudible so far)
} kc_voice;

/// Lamport single-producer/single-consumer ring of triggers.
///
/// head and tail are free-running 32-bit counters (head - tail = fill level,
/// correct across wrap because capacity <= 2^20 < 2^31). The producer owns
/// head (+ a cached copy of tail), the consumer owns tail (+ nothing else);
/// each lives on its own cache line so the two threads never false-share.
typedef struct kc_queue {
    // Producer line.
    _Alignas(KC_CACHE_LINE) _Atomic uint32_t head;
    uint32_t cached_tail;              ///< producer-private snapshot of tail
    _Atomic uint64_t dropped;          ///< single writer (the producer), relaxed
    // Consumer line.
    _Alignas(KC_CACHE_LINE) _Atomic uint32_t tail;
    // Read-only after create.
    _Alignas(KC_CACHE_LINE) kc_trigger *slots;
    uint32_t mask;
    uint32_t capacity;
} kc_queue;

struct kc_mixer {
    kc_queue queues[KC_QUEUE_COUNT];

    // --- Written by the main thread, read by the render thread ------------
    //
    // The published bank is a single atomic word so that (pointer, generation)
    // always travel together through one location:
    //   * even value: a kc_bank* (or 0 = nothing ever published); its
    //     generation is the descriptor's own field, written before the release
    //     store and immutable afterwards.
    //   * odd value: "nothing" (NULL was published); generation = value >> 1.
    //     A kc_bank is 8-byte aligned, so an odd value can never be a pointer.
    // Keeping it to one location matters: coherence then guarantees that once
    // the render thread has seen publication N it never reads an older one,
    // so it can never dereference a descriptor the caller freed after it was
    // retired.
    _Alignas(KC_CACHE_LINE) _Atomic uintptr_t published;
    _Atomic uint32_t master_gain_bits;   ///< target master gain (float bits)
    _Atomic uint32_t panic_pending;
    _Atomic uint32_t reset_pending;      ///< set by set_rendering(false)
    _Atomic uint32_t fade_bank_frames;   ///< time constants (set_sample_rate)
    _Atomic uint32_t fade_steal_frames;
    _Atomic uint32_t fade_fast_frames;
    _Atomic uint32_t gain_tau_frames_bits;

    // --- Main-thread only --------------------------------------------------
    uint64_t last_generation;            ///< last generation handed out
    _Atomic uint32_t rendering;          ///< main-thread flag (atomic for TSan/any-thread reads)

    // --- Written by the render thread, read by anyone ---------------------
    _Alignas(KC_CACHE_LINE) _Atomic uint64_t retired_upto;
    _Atomic uint64_t render_cycles;
    _Atomic uint64_t triggers_started;
    _Atomic uint64_t triggers_dropped_bad_index;
    _Atomic uint64_t voices_stolen;
    _Atomic uint32_t active_voices;
    _Atomic uint32_t peak_active_voices;

    // --- Render-thread only ------------------------------------------------
    _Alignas(KC_CACHE_LINE) const kc_sample *cur_samples;
    uint32_t cur_count;
    uint64_t cur_gen;
    float gain_cur;                      ///< master gain reached at the end of the last buffer
    uint32_t peak;
    uint64_t serial;

    kc_voice *voices;                    ///< densely packed: [0, n_voices) are live
    uint32_t n_voices;
    uint32_t max_voices;

    kc_voice *fades;                     ///< fade pool for stolen voices, densely packed
    uint32_t n_fades;
    uint32_t fade_cap;
};

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

static inline uint32_t kc_f2u(float f) { uint32_t u; memcpy(&u, &f, sizeof u); return u; }
static inline float kc_u2f(uint32_t u) { float f; memcpy(&f, &u, sizeof f); return f; }

/// True if x is NaN or +-Inf. Bit-pattern test: unlike isnan()/isfinite(),
/// -ffast-math (which lets the compiler assume no NaN/Inf exist) cannot fold
/// it away, because it is integer arithmetic.
static inline bool kc_nonfinite(float x) {
    return (kc_f2u(x) & 0x7f800000u) == 0x7f800000u;
}

static inline float kc_clampf(float x, float lo, float hi, float if_nonfinite) {
    if (kc_nonfinite(x)) return if_nonfinite;
    return x < lo ? lo : (x > hi ? hi : x);
}

/// ceil(a / b) for b > 0, without the overflow of (a + b - 1) / b.
static inline uint64_t kc_ceil_div(uint64_t a, uint64_t b) {
    return a / b + (a % b != 0);
}

static uint32_t kc_seconds_to_frames(double seconds, double sample_rate) {
    double f = seconds * sample_rate + 0.5;
    if (!(f >= 1.0)) return 1;          // also catches NaN
    if (f > 1.0e6) return 1000000;
    return (uint32_t)f;
}

static double kc_valid_rate(double sample_rate) {
    // Comparisons rather than isnan(): this file is built with -ffast-math.
    if (!(sample_rate >= 1000.0 && sample_rate <= 1.0e6)) return 48000.0;
    return sample_rate;
}

static void kc_store_time_constants(kc_mixer *m, double sample_rate) {
    double sr = kc_valid_rate(sample_rate);
    atomic_store_explicit(&m->fade_bank_frames, kc_seconds_to_frames(KC_FADE_BANK_SECONDS, sr), memory_order_relaxed);
    atomic_store_explicit(&m->fade_steal_frames, kc_seconds_to_frames(KC_FADE_STEAL_SECONDS, sr), memory_order_relaxed);
    atomic_store_explicit(&m->fade_fast_frames, kc_seconds_to_frames(KC_FADE_FAST_SECONDS, sr), memory_order_relaxed);
    atomic_store_explicit(&m->gain_tau_frames_bits, kc_f2u((float)(KC_GAIN_TAU_SECONDS * sr)), memory_order_relaxed);
}

/// Raise retired_upto to at least g (never lowers it). Release so that a
/// thread that acquires the new value also sees that we are done reading.
static void kc_retire_through(kc_mixer *m, uint64_t g) {
    uint64_t prev = atomic_load_explicit(&m->retired_upto, memory_order_relaxed);
    if (g > prev) atomic_store_explicit(&m->retired_upto, g, memory_order_release);
}

static void *kc_alloc_zeroed(size_t size) {
    void *p = NULL;
    if (size == 0) size = KC_CACHE_LINE;
    if (posix_memalign(&p, KC_CACHE_LINE, size) != 0) return NULL;
    // memset both zeroes and touches every page now, on a non-RT thread, so
    // the render thread never takes a first-touch page fault. mlock then keeps
    // the pages resident: a page touched once can still be compressed or
    // swapped out while the user is not typing, and the next keystroke would
    // fault on the I/O thread. The pages are already resident, so the
    // footprint does not change; a failure only loses that guarantee.
    memset(p, 0, size);
    (void)mlock(p, size);
    return p;
}

static void kc_free_wired(void *p, size_t size) {
    if (!p) return;
    if (size == 0) size = KC_CACHE_LINE;
    (void)munlock(p, size);
    free(p);
}

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

kc_mixer *kc_mixer_create(uint32_t max_voices, uint32_t queue_capacity, double sample_rate) {
    if (max_voices < 1) max_voices = 1;
    if (max_voices > KC_MAX_VOICES_LIMIT) max_voices = KC_MAX_VOICES_LIMIT;

    uint32_t cap = KC_QUEUE_MIN;
    if (queue_capacity > KC_QUEUE_MAX) queue_capacity = KC_QUEUE_MAX;
    while (cap < queue_capacity) cap <<= 1;

    kc_mixer *m = kc_alloc_zeroed(sizeof *m);
    if (!m) return NULL;

    m->max_voices = max_voices;
    // One fade slot per voice: a cycle can steal at most max_voices *audible*
    // voices (fresh, not-yet-audible ones are replaced without a fade), so the
    // pool only overflows if fades from earlier cycles are still running,
    // i.e. with buffers shorter than the 1 ms steal fade. That case is
    // handled (see kc_start_trigger) without clicking.
    m->fade_cap = max_voices < 4 ? 4 : max_voices;
    m->voices = kc_alloc_zeroed(sizeof(kc_voice) * max_voices);
    m->fades = kc_alloc_zeroed(sizeof(kc_voice) * m->fade_cap);
    if (!m->voices || !m->fades) { kc_mixer_destroy(m); return NULL; }

    for (int q = 0; q < KC_QUEUE_COUNT; q++) {
        kc_queue *qu = &m->queues[q];
        qu->slots = kc_alloc_zeroed(sizeof(kc_trigger) * cap);
        if (!qu->slots) { kc_mixer_destroy(m); return NULL; }
        qu->capacity = cap;
        qu->mask = cap - 1;
        qu->cached_tail = 0;
        atomic_init(&qu->head, 0);
        atomic_init(&qu->tail, 0);
        atomic_init(&qu->dropped, 0);
    }

    atomic_init(&m->published, (uintptr_t)0);
    atomic_init(&m->master_gain_bits, kc_f2u(1.0f));
    atomic_init(&m->panic_pending, 0);
    atomic_init(&m->reset_pending, 0);
    atomic_init(&m->fade_bank_frames, 1);
    atomic_init(&m->fade_steal_frames, 1);
    atomic_init(&m->fade_fast_frames, 1);
    atomic_init(&m->gain_tau_frames_bits, kc_f2u(1.0f));
    kc_store_time_constants(m, sample_rate);
    atomic_init(&m->rendering, 0);
    atomic_init(&m->retired_upto, 0);
    atomic_init(&m->render_cycles, 0);
    atomic_init(&m->triggers_started, 0);
    atomic_init(&m->triggers_dropped_bad_index, 0);
    atomic_init(&m->voices_stolen, 0);
    atomic_init(&m->active_voices, 0);
    atomic_init(&m->peak_active_voices, 0);

    m->last_generation = 0;
    m->cur_samples = NULL;
    m->cur_count = 0;
    m->cur_gen = 0;
    m->gain_cur = 1.0f;
    return m;
}

void kc_mixer_set_sample_rate(kc_mixer *m, double sample_rate) {
    if (!m) return;
    kc_store_time_constants(m, sample_rate);
}

void kc_mixer_destroy(kc_mixer *m) {
    if (!m) return;
    for (int q = 0; q < KC_QUEUE_COUNT; q++)
        kc_free_wired(m->queues[q].slots, sizeof(kc_trigger) * m->queues[q].capacity);
    kc_free_wired(m->voices, sizeof(kc_voice) * m->max_voices);
    kc_free_wired(m->fades, sizeof(kc_voice) * m->fade_cap);
    kc_free_wired(m, sizeof *m);
}

// ---------------------------------------------------------------------------
// Producer side
// ---------------------------------------------------------------------------

bool kc_mixer_push(kc_mixer *m, kc_queue_id queue, kc_trigger trigger) {
    if (!m || (unsigned)queue >= (unsigned)KC_QUEUE_COUNT) return false;
    kc_queue *q = &m->queues[queue];

    // head is ours: relaxed is enough to read our own last store.
    const uint32_t h = atomic_load_explicit(&q->head, memory_order_relaxed);
    if (h - q->cached_tail >= q->capacity) {
        // Looks full from our stale snapshot; refresh it. Acquire pairs with
        // the consumer's release of tail, so the slot it freed is really free
        // (its read of the slot happened before we overwrite it).
        q->cached_tail = atomic_load_explicit(&q->tail, memory_order_acquire);
        if (h - q->cached_tail >= q->capacity) {
            atomic_fetch_add_explicit(&q->dropped, 1, memory_order_relaxed);
            return false;
        }
    }
    q->slots[h & q->mask] = trigger;
    // Release: the slot contents become visible before the new head.
    atomic_store_explicit(&q->head, h + 1, memory_order_release);
    return true;
}

// ---------------------------------------------------------------------------
// Main-thread control
// ---------------------------------------------------------------------------

static void kc_flush_queue(kc_queue *q);

uint64_t kc_mixer_set_bank(kc_mixer *m, kc_bank *bank) {
    if (!m) return 0;
    const uint64_t gen = ++m->last_generation;
    uintptr_t word;
    if (bank) {
        bank->generation = gen;          // plain write, published by the release below
        word = (uintptr_t)bank;
    } else {
        word = ((uintptr_t)gen << 1) | 1u;
    }
    atomic_store_explicit(&m->published, word, memory_order_release);

    // No render thread to acknowledge the swap: nobody can be reading the old
    // bank, so it is retired right away. The render thread, when it starts
    // again, drops any voice of a retired generation before touching it.
    if (!atomic_load_explicit(&m->rendering, memory_order_relaxed)) kc_retire_through(m, gen - 1);
    return gen;
}

bool kc_mixer_bank_retired(const kc_mixer *m, uint64_t generation) {
    if (!m) return true;
    // Acquire pairs with the render thread's release: if this returns true,
    // every read the render thread made of that bank happened before now.
    kc_mixer *mm = (kc_mixer *)m;  // atomic_load on a const-qualified object is not portable C11
    return generation <= atomic_load_explicit(&mm->retired_upto, memory_order_acquire);
}

void kc_mixer_set_rendering(kc_mixer *m, bool rendering) {
    if (!m) return;
    if (rendering) {
        // Called before AudioOutputUnitStart, while no render thread runs, so
        // this thread may act as the queues' consumer for a moment. Anything
        // still queued was pushed before the stop and is stale: discard it
        // here rather than on the first render (a flag consumed by the first
        // render would also eat keystrokes pushed between now and then).
        // A panic requested before the stop is moot as well: the reset
        // requested by set_rendering(false) already drops every voice.
        for (int q = 0; q < KC_QUEUE_COUNT; q++) kc_flush_queue(&m->queues[q]);
        atomic_store_explicit(&m->panic_pending, 0u, memory_order_relaxed);
    }
    atomic_store_explicit(&m->rendering, rendering ? 1u : 0u, memory_order_release);
    if (!rendering) {
        // The unit has stopped (contract: called after AudioOutputUnitStop
        // returned), so every bank except the latest published one is
        // unreachable now. Voices that were cut off mid-sound must not resume
        // their tail on the next start (that would begin mid-waveform, i.e.
        // click), so the render thread discards them on its next cycle.
        if (m->last_generation > 0) kc_retire_through(m, m->last_generation - 1);
        atomic_store_explicit(&m->reset_pending, 1u, memory_order_release);
    }
}

void kc_mixer_set_master_gain(kc_mixer *m, float gain) {
    if (!m || kc_nonfinite(gain)) return;
    gain = gain < 0.0f ? 0.0f : (gain > 4.0f ? 4.0f : gain);
    atomic_store_explicit(&m->master_gain_bits, kc_f2u(gain), memory_order_relaxed);
}

void kc_mixer_panic(kc_mixer *m) {
    if (!m) return;
    atomic_store_explicit(&m->panic_pending, 1u, memory_order_release);
}

kc_mixer_stats kc_mixer_get_stats(const kc_mixer *m) {
    kc_mixer_stats s;
    memset(&s, 0, sizeof s);
    if (!m) return s;
    kc_mixer *mm = (kc_mixer *)m;
    s.render_cycles = atomic_load_explicit(&mm->render_cycles, memory_order_relaxed);
    s.triggers_started = atomic_load_explicit(&mm->triggers_started, memory_order_relaxed);
    s.triggers_dropped_queue_full = atomic_load_explicit(&mm->queues[0].dropped, memory_order_relaxed)
                                  + atomic_load_explicit(&mm->queues[1].dropped, memory_order_relaxed);
    s.triggers_dropped_bad_index = atomic_load_explicit(&mm->triggers_dropped_bad_index, memory_order_relaxed);
    s.voices_stolen = atomic_load_explicit(&mm->voices_stolen, memory_order_relaxed);
    s.active_voices = atomic_load_explicit(&mm->active_voices, memory_order_relaxed);
    s.peak_active_voices = atomic_load_explicit(&mm->peak_active_voices, memory_order_relaxed);
    return s;
}

// ---------------------------------------------------------------------------
// Render thread: voices
// ---------------------------------------------------------------------------

/// Begin (or shorten) a linear fade to zero over `len` frames, starting from
/// the voice's current envelope so an already-fading voice never jumps.
static inline void kc_voice_fade(kc_voice *v, uint32_t len) {
    if (len < 1) len = 1;
    if (v->fade_left == 0) {
        v->env = 1.0f;
        v->fade_left = len;
        v->dec = 1.0f / (float)len;
    } else if (len < v->fade_left) {
        v->fade_left = len;
        v->dec = v->env / (float)len;
    }
}

/// Remaining audible "energy" used to pick a steal victim:
/// remaining output frames (bounded by an ongoing fade) * loudest channel gain.
static inline float kc_voice_energy(const kc_voice *v) {
    const uint64_t end = (uint64_t)v->frames << 32;
    float remaining = v->pos < end ? (float)(end - v->pos) / (float)v->step : 0.0f;
    float level = v->gl > v->gr ? v->gl : v->gr;
    if (v->fade_left) {
        if ((float)v->fade_left < remaining) remaining = (float)v->fade_left;
        level *= v->env;
    }
    return remaining * level;
}

// Mixing kernels. All pointers are restrict so clang can vectorise: the
// output buffers and the (const) sample data never alias.

/// rate == 1, no fade: the hot common case. Pure multiply-add, vectorised.
static void kc_mix_unity(float *restrict L, float *restrict R, const float *restrict s,
                         float gl, float gr, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        const float x = s[i];
        L[i] += gl * x;
        R[i] += gr * x;
    }
}

/// rate == 1 while fading. e_i = env - dec*(i+1), clamped at 0: the first
/// frame is already slightly attenuated and the last one lands on ~0.
static void kc_mix_unity_fade(float *restrict L, float *restrict R, const float *restrict s,
                              float gl, float gr, float env, float dec, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        float e = env - dec * (float)(i + 1);
        e = e > 0.0f ? e : 0.0f;
        const float x = s[i] * e;
        L[i] += gl * x;
        R[i] += gr * x;
    }
}

/// Resampled playback with linear interpolation. Positions whose right-hand
/// neighbour would be past the end interpolate towards 0, so the sample ends
/// on a ramp rather than reading out of bounds. Returns the new position.
/// Pass env = 1, dec = 0 when not fading (e is then exactly 1).
static uint64_t kc_mix_interp(float *restrict L, float *restrict R, const float *restrict d,
                              uint32_t frames, uint64_t pos, uint64_t step,
                              float gl, float gr, float env, float dec, uint32_t n) {
    const float inv = 0x1p-32f;
    const uint64_t safe_end = (uint64_t)(frames - 1) << 32;  // pos < safe_end => idx+1 < frames
    uint32_t n_safe = 0;
    if (pos < safe_end) {
        const uint64_t k = kc_ceil_div(safe_end - pos, step);
        n_safe = k < n ? (uint32_t)k : n;
    }
    uint32_t i = 0;
    for (; i < n_safe; i++) {
        const uint32_t idx = (uint32_t)(pos >> 32);
        const float frac = (float)(uint32_t)pos * inv;
        const float a = d[idx];
        const float x = a + frac * (d[idx + 1] - a);
        float e = env - dec * (float)(i + 1);
        e = e > 0.0f ? e : 0.0f;
        L[i] += gl * e * x;
        R[i] += gr * e * x;
        pos += step;
    }
    for (; i < n; i++) {
        const uint32_t idx = (uint32_t)(pos >> 32);
        const float frac = (float)(uint32_t)pos * inv;
        const float x = d[idx] * (1.0f - frac);
        float e = env - dec * (float)(i + 1);
        e = e > 0.0f ? e : 0.0f;
        L[i] += gl * e * x;
        R[i] += gr * e * x;
        pos += step;
    }
    return pos;
}

/// Mix up to n frames of one voice into L/R. Returns false when the voice has
/// finished (sample end or fade end) and its slot should be freed.
static bool kc_mix_voice(kc_voice *v, float *restrict L, float *restrict R, uint32_t n) {
    const uint64_t end = (uint64_t)v->frames << 32;
    if (v->pos >= end) return false;

    uint32_t run = n;
    const uint64_t to_end = kc_ceil_div(end - v->pos, v->step);
    if (to_end < run) run = (uint32_t)to_end;
    const bool fading = v->fade_left != 0;
    if (fading && v->fade_left < run) run = v->fade_left;

    if (v->step == KC_FP_ONE) {
        // Exact fast path: position stays integral, no interpolation at all.
        const float *s = v->data + (uint32_t)(v->pos >> 32);
        if (fading) kc_mix_unity_fade(L, R, s, v->gl, v->gr, v->env, v->dec, run);
        else kc_mix_unity(L, R, s, v->gl, v->gr, run);
        v->pos += (uint64_t)run << 32;
    } else {
        v->pos = kc_mix_interp(L, R, v->data, v->frames, v->pos, v->step, v->gl, v->gr,
                               fading ? v->env : 1.0f, fading ? v->dec : 0.0f, run);
    }
    v->fresh = 0;

    if (fading) {
        v->fade_left -= run;
        v->env -= v->dec * (float)run;
        if (v->fade_left == 0) return false;
    }
    return v->pos < end;
}

/// Mix a densely packed pool; finished voices are swap-removed.
static uint32_t kc_mix_pool(kc_voice *pool, uint32_t count, float *restrict L, float *restrict R,
                            uint32_t n) {
    uint32_t i = 0;
    while (i < count) {
        if (kc_mix_voice(&pool[i], L, R, n)) {
            i++;
        } else {
            pool[i] = pool[--count];
        }
    }
    return count;
}

/// Remove (without fading) every voice whose generation is <= g. Only used
/// for generations retired while not rendering: those banks may already be
/// freed, so the voices must not read another sample. Output was stopped
/// when they were cut, so dropping them is silent.
static uint32_t kc_drop_retired(kc_voice *pool, uint32_t count, uint64_t g) {
    uint32_t i = 0;
    while (i < count) {
        if (pool[i].generation <= g) pool[i] = pool[--count];
        else i++;
    }
    return count;
}

enum { KC_START_OK, KC_START_BAD, KC_START_DEFER };

static int kc_start_trigger(kc_mixer *m, const kc_trigger *t) {
    // sample_index means something only in the bank it was resolved against.
    // Bank adoption (step 1 of render) runs before the queues drain, so a
    // trigger pushed just before load() published the next bank would
    // otherwise index the new bank with the old bank's index. Signed 32-bit
    // difference so the comparison survives wrap-around.
    if (t->generation != 0) {
        const int32_t d = (int32_t)(t->generation - (uint32_t)m->cur_gen);
        if (d < 0) return KC_START_BAD;    // resolved against an older bank: drop
        if (d > 0) return KC_START_DEFER;  // newer bank published, adopted next cycle
    }
    if (t->sample_index >= m->cur_count) return KC_START_BAD;
    const kc_sample *smp = &m->cur_samples[t->sample_index];
    if (smp->frames == 0 || smp->data == NULL) return KC_START_BAD;

    kc_voice *v;
    if (m->n_voices < m->max_voices) {
        v = &m->voices[m->n_voices++];
    } else {
        // All voices busy: steal the one with the least remaining energy.
        uint32_t best = 0;
        float best_e = kc_voice_energy(&m->voices[0]);
        for (uint32_t i = 1; i < m->n_voices; i++) {
            const float e = kc_voice_energy(&m->voices[i]);
            if (e < best_e) { best_e = e; best = i; }
        }
        v = &m->voices[best];
        if (!v->fresh) {
            // It has been audible: never hard-cut it. Hand it to the fade pool
            // where it keeps playing from exactly where it is while fading out.
            if (m->n_fades < m->fade_cap) {
                kc_voice *f = &m->fades[m->n_fades++];
                *f = *v;
                f->serial = ++m->serial;
                kc_voice_fade(f, atomic_load_explicit(&m->fade_steal_frames, memory_order_relaxed));
            } else {
                // Fade pool full too (only possible with very short buffers
                // under a trigger storm). Cutting anything would click, so
                // instead speed up the oldest fade so a slot frees within a
                // fraction of a millisecond, and defer this trigger to the
                // next cycle (it stays in its queue, order preserved).
                uint32_t oldest = 0;
                for (uint32_t i = 1; i < m->n_fades; i++)
                    if (m->fades[i].serial < m->fades[oldest].serial) oldest = i;
                kc_voice_fade(&m->fades[oldest], atomic_load_explicit(&m->fade_fast_frames, memory_order_relaxed));
                return KC_START_DEFER;
            }
        }
        // else: started earlier in this same cycle and never mixed, so
        // replacing it is inaudible and needs no fade.
        atomic_fetch_add_explicit(&m->voices_stolen, 1, memory_order_relaxed);
    }

    const float gain = kc_clampf(t->gain, 0.0f, 4.0f, 0.0f);
    const float pan = kc_clampf(t->pan, -1.0f, 1.0f, 0.0f);
    const float rate = kc_clampf(t->rate, 0.5f, 2.0f, 1.0f);

    // Equal-power pan, written mirror-symmetrically so that pan = 0 gives
    // bit-identical L/R and pan = +-1 gives exactly 0 on the far side:
    //   gL = gain*cos((pan+1)*pi/4),  gR = gain*cos((1-pan)*pi/4) = gain*sin((pan+1)*pi/4).
    // cos(pi/2) evaluates to -4.4e-8 in float; clamping at 0 makes it exact.
    const float q = 0.785398163397448309616f;  // pi/4
    float cl = cosf((pan + 1.0f) * q);
    float cr = cosf((1.0f - pan) * q);
    cl = cl > 0.0f ? cl : 0.0f;
    cr = cr > 0.0f ? cr : 0.0f;
    float gl = gain * cl, gr = gain * cr;
    if (gl < 1e-20f) gl = 0.0f;   // no denormal gains
    if (gr < 1e-20f) gr = 0.0f;

    v->data = smp->data;
    v->frames = smp->frames;
    v->pos = 0;
    // rate 1.0f -> exactly 2^32, which selects the exact unity fast path.
    v->step = (uint64_t)((double)rate * 4294967296.0 + 0.5);
    v->generation = m->cur_gen;
    v->serial = 0;
    v->gl = gl;
    v->gr = gr;
    v->env = 1.0f;
    v->dec = 0.0f;
    v->fade_left = 0;
    v->fresh = 1;
    atomic_fetch_add_explicit(&m->triggers_started, 1, memory_order_relaxed);
    return KC_START_OK;
}

/// Consume a queue. Starts every pending trigger at frame 0 of this cycle.
static void kc_drain_queue(kc_mixer *m, kc_queue *q) {
    uint32_t t = atomic_load_explicit(&q->tail, memory_order_relaxed);   // ours
    // Acquire pairs with the producer's release of head: slot contents up to
    // head are visible.
    const uint32_t h = atomic_load_explicit(&q->head, memory_order_acquire);
    uint64_t bad = 0;
    while (t != h) {
        const kc_trigger trig = q->slots[t & q->mask];
        const int r = kc_start_trigger(m, &trig);
        if (r == KC_START_DEFER) break;
        if (r == KC_START_BAD) bad++;
        t++;
    }
    if (bad) atomic_fetch_add_explicit(&m->triggers_dropped_bad_index, bad, memory_order_relaxed);
    // Release: our reads of the slots happen before the producer may reuse them.
    atomic_store_explicit(&q->tail, t, memory_order_release);
}

/// Discard everything queued (panic).
static void kc_flush_queue(kc_queue *q) {
    const uint32_t h = atomic_load_explicit(&q->head, memory_order_acquire);
    atomic_store_explicit(&q->tail, h, memory_order_release);
}

// ---------------------------------------------------------------------------
// Render thread: output stage
// ---------------------------------------------------------------------------

/// Map NaN/Inf to 0 and flush denormals to 0, by bit pattern (immune to
/// -ffast-math, and vectorises as integer compare + select).
static inline float kc_sanitize(float x) {
    const uint32_t b = kc_f2u(x);
    const uint32_t e = b & 0x7f800000u;
    return (e == 0x7f800000u || e == 0u) ? 0.0f : x;
}

/// Soft limiter. Identity for |x| <= knee (0.8, about -1.9 dBFS). Above it:
///   y = knee + (1-knee) * u/(1+u),  u = (|x|-knee)/(1-knee)
/// which is continuous with slope 1 at the knee (no audible corner) and
/// approaches 1 asymptotically. Input must already be finite.
static inline float kc_limit(float x) {
    const float knee = KC_LIMIT_KNEE;
    const float span = 1.0f - KC_LIMIT_KNEE;
    float a = fabsf(x);
    a = a < KC_LIMIT_INPUT_CLAMP ? a : KC_LIMIT_INPUT_CLAMP;
    const float over = a > knee ? a - knee : 0.0f;
    const float u = over * (1.0f / span);
    float y = (a < knee ? a : knee) + span * (u / (1.0f + u));
    y = y < KC_OUT_MAX ? y : KC_OUT_MAX;
    return copysignf(y, x);
}

/// Apply the master-gain ramp g0 -> g1 across the buffer, sanitise, limit.
static void kc_output_stage(float *restrict buf, uint32_t n, float g0, float g1) {
    const float dg = (g1 - g0) / (float)n;
    for (uint32_t i = 0; i < n; i++) {
        const float g = g0 + dg * (float)(i + 1);
        buf[i] = kc_limit(kc_sanitize(buf[i] * g));
    }
}

// ---------------------------------------------------------------------------
// Render
// ---------------------------------------------------------------------------

void kc_mixer_render(kc_mixer *m, float *left, float *right, uint32_t frames) {
    if (!m || !left || !right || frames == 0) return;

    // (0) Housekeeping after a stop/start or a bank swap while stopped.
    if (atomic_exchange_explicit(&m->reset_pending, 0u, memory_order_acquire)) {
        m->n_voices = 0;
        m->n_fades = 0;
    }
    {
        const uint64_t r = atomic_load_explicit(&m->retired_upto, memory_order_acquire);
        // Normally impossible (we compute retired_upto from our own voices);
        // only true after the main thread retired a bank while not rendering.
        if (r >= m->cur_gen && (m->n_voices | m->n_fades)) {
            m->n_voices = kc_drop_retired(m->voices, m->n_voices, r);
            m->n_fades = kc_drop_retired(m->fades, m->n_fades, r);
        }
    }

    // (1) Adopt a newly published bank.
    {
        const uintptr_t w = atomic_load_explicit(&m->published, memory_order_acquire);
        const kc_bank *b = (w & 1u) ? NULL : (const kc_bank *)w;
        const uint64_t g = (w & 1u) ? (uint64_t)(w >> 1) : (b ? b->generation : 0);
        if (g > m->cur_gen) {
            m->cur_gen = g;
            if (b && b->samples && b->count) {
                m->cur_samples = b->samples;
                m->cur_count = b->count;
            } else {
                m->cur_samples = NULL;
                m->cur_count = 0;
            }
            // Fade every voice of an older generation (~2 ms, no click). They
            // still read the old bank until the fade ends; retired_upto below
            // tells the caller when that has happened.
            const uint32_t fl = atomic_load_explicit(&m->fade_bank_frames, memory_order_relaxed);
            for (uint32_t i = 0; i < m->n_voices; i++)
                if (m->voices[i].generation < g) kc_voice_fade(&m->voices[i], fl);
            for (uint32_t i = 0; i < m->n_fades; i++)
                if (m->fades[i].generation < g) kc_voice_fade(&m->fades[i], fl);
        }
    }

    // (2) Panic: drop queued triggers, fade everything.
    if (atomic_exchange_explicit(&m->panic_pending, 0u, memory_order_acquire)) {
        for (int q = 0; q < KC_QUEUE_COUNT; q++) kc_flush_queue(&m->queues[q]);
        const uint32_t fl = atomic_load_explicit(&m->fade_bank_frames, memory_order_relaxed);
        for (uint32_t i = 0; i < m->n_voices; i++) kc_voice_fade(&m->voices[i], fl);
        for (uint32_t i = 0; i < m->n_fades; i++) kc_voice_fade(&m->fades[i], fl);
    }

    // (3) Start everything that was triggered since the last cycle at frame 0.
    // Keyboard first: it is the latency-critical producer.
    kc_drain_queue(m, &m->queues[KC_QUEUE_INPUT]);
    kc_drain_queue(m, &m->queues[KC_QUEUE_UI]);

    const uint32_t sounding = m->n_voices + m->n_fades;
    if (sounding > m->peak) {
        m->peak = sounding;
        atomic_store_explicit(&m->peak_active_voices, sounding, memory_order_relaxed);
    }

    // (4) Mix. Output is overwritten, not accumulated.
    memset(left, 0, sizeof(float) * frames);
    memset(right, 0, sizeof(float) * frames);
    m->n_voices = kc_mix_pool(m->voices, m->n_voices, left, right, frames);
    m->n_fades = kc_mix_pool(m->fades, m->n_fades, left, right, frames);

    // (5) Master gain: one-pole smoothing evaluated once per buffer, applied
    // as a linear ramp inside the buffer, so there are no per-buffer steps
    // (zipper noise). Snapping when close leaves no state to go denormal.
    const float target = kc_u2f(atomic_load_explicit(&m->master_gain_bits, memory_order_relaxed));
    const float g0 = m->gain_cur;
    float g1 = target;
    if (g0 != target) {
        const float tau = kc_u2f(atomic_load_explicit(&m->gain_tau_frames_bits, memory_order_relaxed));
        const float k = 1.0f - expf(-(float)frames / (tau > 1.0f ? tau : 1.0f));
        g1 = g0 + (target - g0) * k;
        if (fabsf(target - g1) < 1e-5f) g1 = target;
    }
    m->gain_cur = g1;

    // (6) Sanitise + soft-limit into (-1, 1).
    kc_output_stage(left, frames, g0, g1);
    kc_output_stage(right, frames, g0, g1);

    // (7) Retirement: every generation older than the oldest live voice (or
    // older than the current bank when nothing plays) can no longer be read.
    // This is the last thing we do, after all sample reads of the cycle;
    // the release store orders those reads before it.
    uint64_t min_gen = m->cur_gen;
    for (uint32_t i = 0; i < m->n_voices; i++)
        if (m->voices[i].generation < min_gen) min_gen = m->voices[i].generation;
    for (uint32_t i = 0; i < m->n_fades; i++)
        if (m->fades[i].generation < min_gen) min_gen = m->fades[i].generation;
    if (min_gen > 0) kc_retire_through(m, min_gen - 1);

    atomic_store_explicit(&m->active_voices, m->n_voices + m->n_fades, memory_order_relaxed);
    atomic_fetch_add_explicit(&m->render_cycles, 1, memory_order_relaxed);
}
