// ClacktileDSP — the real-time half of Clacktile.
//
// CONTRACT (do not change signatures without updating docs/ARCHITECTURE.md):
//
//  * kc_mixer_render() runs on the CoreAudio I/O thread. It never allocates,
//    never locks, never calls into Swift/ObjC, never logs. O(voices * frames).
//  * Producers push triggers through single-producer/single-consumer ring
//    buffers. Queue KC_QUEUE_INPUT is owned by the keyboard event-tap thread,
//    KC_QUEUE_UI by the main thread (previews). Each queue must only ever be
//    pushed from its one owning thread.
//  * Sample memory AND the kc_bank descriptor are owned by the caller (Swift).
//    A bank is published with kc_mixer_set_bank() as a single atomic pointer
//    swap; the caller must keep the previous bank (descriptor, sample array and
//    every sample's data) alive and unmodified until kc_mixer_bank_retired()
//    returns true for that bank's generation.
//  * All memory the mixer needs is allocated once in kc_mixer_create().

#ifndef CLACKTILE_DSP_H
#define CLACKTILE_DSP_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// One immutable mono sample (32-bit float, at the mixer's sample rate).
typedef struct kc_sample {
    const float *data;   ///< caller-owned, must stay valid while the bank is live
    uint32_t frames;
} kc_sample;

/// A request to play one sample. Plain old data, copied into the queue.
typedef struct kc_trigger {
    uint32_t sample_index; ///< index into the currently published bank
    float gain;            ///< linear, 0...4 (already includes per-press jitter)
    float pan;             ///< -1 (left) ... +1 (right), equal-power law
    float rate;            ///< playback-rate multiplier (pitch), 0.5...2.0; 1 = original
    /// Low 32 bits of the bank generation `sample_index` was resolved against
    /// (the value kc_mixer_set_bank returned). 0 = unchecked. A trigger tagged
    /// with an older generation than the bank the mixer uses is dropped
    /// (counted in triggers_dropped_bad_index), never started against the
    /// wrong bank; one tagged with a newer generation waits for that bank.
    uint32_t generation;
} kc_trigger;

/// A published set of samples. Caller-owned; immutable once published.
typedef struct kc_bank {
    const kc_sample *samples; ///< caller-owned array of `count` samples
    uint32_t count;
    uint64_t generation;      ///< written by kc_mixer_set_bank() before publishing
} kc_bank;

typedef enum kc_queue_id {
    KC_QUEUE_INPUT = 0,    ///< keyboard event-tap thread
    KC_QUEUE_UI = 1,       ///< main thread
    KC_QUEUE_COUNT = 2
} kc_queue_id;

typedef struct kc_mixer kc_mixer;

/// Allocates everything up front. max_voices is clamped to [1, 256];
/// queue_capacity is rounded up to a power of two (min 16). sample_rate is used
/// only for time constants (fades, gain smoothing); samples must already be at
/// the output rate.
kc_mixer *kc_mixer_create(uint32_t max_voices, uint32_t queue_capacity, double sample_rate);

/// Update the time-constant sample rate (call while not rendering, e.g. after
/// a device change, before restarting the audio unit).
void kc_mixer_set_sample_rate(kc_mixer *m, double sample_rate);
void kc_mixer_destroy(kc_mixer *m);

/// Producer side. Wait-free. Returns false if that queue is full (trigger dropped).
bool kc_mixer_push(kc_mixer *m, kc_queue_id queue, kc_trigger trigger);

/// Publish a new sample bank (NULL or count 0 publishes "nothing"). Main thread only.
/// Writes bank->generation, then publishes the pointer with release semantics.
/// Returns the generation number assigned (monotonic, starts at 1).
/// On the next render cycle the mixer adopts it, silences all voices that still
/// reference the old bank (with a ~2 ms fade so there is no click) and marks
/// the old generation retired once no voice can touch it any more.
uint64_t kc_mixer_set_bank(kc_mixer *m, kc_bank *bank);

/// True once the render thread can no longer read the bank with this
/// generation (i.e. a newer bank has been adopted and every old voice has
/// finished its fade-out). Also true for any generation if the mixer has
/// never rendered since that bank was replaced *and* kc_mixer_render is not
/// running (see kc_mixer_set_rendering).
bool kc_mixer_bank_retired(const kc_mixer *m, uint64_t generation);

/// Tell the mixer whether the audio unit is currently running. While not
/// rendering, kc_mixer_set_bank retires the previous bank immediately (there
/// is no render thread to acknowledge it). Call with false only after
/// AudioOutputUnitStop() has returned; call with true just before
/// AudioOutputUnitStart() (it discards triggers still queued from before the
/// stop, acting as the queues' consumer while no render thread runs).
void kc_mixer_set_rendering(kc_mixer *m, bool rendering);

/// Master gain (linear, 0...4). Smoothed per-buffer on the render thread.
void kc_mixer_set_master_gain(kc_mixer *m, float gain);

/// Drop every queued trigger and fade out every voice on the next cycle.
void kc_mixer_panic(kc_mixer *m);

/// Render `frames` frames of non-interleaved stereo float into left/right.
/// Overwrites (does not accumulate). Output is soft-limited to (-1, 1).
void kc_mixer_render(kc_mixer *m, float *left, float *right, uint32_t frames);

/// Diagnostics (safe from any thread, relaxed reads).
typedef struct kc_mixer_stats {
    uint64_t render_cycles;
    uint64_t triggers_started;
    uint64_t triggers_dropped_queue_full;
    uint64_t triggers_dropped_bad_index;
    uint64_t voices_stolen;
    uint32_t active_voices;
    uint32_t peak_active_voices;
} kc_mixer_stats;
kc_mixer_stats kc_mixer_get_stats(const kc_mixer *m);

#ifdef __cplusplus
}
#endif

#endif
