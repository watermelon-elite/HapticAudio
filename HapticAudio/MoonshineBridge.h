#include <stddef.h>
#include <stdint.h>

// Layout from the Moonshine C API v30000, used with the pinned 0.1.6 runtime.
typedef struct {
    const char *text;
    const float *audio_data;
    size_t audio_data_count;
    float start_time;
    float duration;
    uint64_t id;
    int8_t is_complete;
    int8_t is_updated;
    int8_t is_new;
    int8_t has_text_changed;
    int8_t have_speakers_changed;
    const void *speaker_spans;
    uint64_t speaker_span_count;
    uint32_t last_transcription_latency_ms;
    const void *words;
    uint64_t word_count;
} MoonshineLine;

typedef struct {
    MoonshineLine *lines;
    uint64_t line_count;
} MoonshineTranscript;
