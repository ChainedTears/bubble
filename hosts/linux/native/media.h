#pragma once
#include <stdint.h>
#include <stddef.h>

/* Sound out of the computer, and the phone's microphone and camera into it,
 * as PipeWire streams at 48 kHz. Callbacks come from the stream's own thread. */
typedef struct bubble_audio bubble_audio;
typedef void (*bubble_samples)(void *user, float *samples, uint32_t frames);

/* Everything the default output plays, stereo. */
bubble_audio *bubble_sound_start(bubble_samples heard, void *user);
/* A microphone that apps can choose, mono; `fill` must fill all of it. */
/* Plays, and records, on this computer; for the app. */
bubble_audio *bubble_speaker_start(bubble_samples fill, void *user);
bubble_audio *bubble_recorder_start(bubble_samples heard, void *user);
bubble_audio *bubble_microphone_start(bubble_samples fill, void *user);
void bubble_audio_stop(bubble_audio *a);

/* A camera that apps can choose, showing H.264 as it arrives. */
typedef struct bubble_camera bubble_camera;
bubble_camera *bubble_camera_start(uint32_t width, uint32_t height, uint32_t fps);
/* False if the picture couldn't be decoded; a keyframe is then needed. */
int bubble_camera_show(bubble_camera *c, const uint8_t *data, size_t size);
void bubble_camera_stop(bubble_camera *c);
