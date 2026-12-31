#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

/* PipeWire capture into a VAAPI encoder without copying frames through the CPU. */
typedef struct bubble_capture bubble_capture;

typedef struct {
    const uint8_t *data;
    size_t size;
    bool keyframe;
    uint32_t width, height;
    uint64_t sequence;   /* counts pictures captured, including any skipped */
    int64_t captured_ns; /* compositor time, CLOCK_MONOTONIC */
    int64_t received_ns; /* when the capture reached us */
    int64_t encoded_ns;  /* when the encoded frame was ready */
} bubble_frame;

/* Never called concurrently. An error means nothing more will be sent. */
typedef void (*bubble_on_frame)(void *user, const bubble_frame *frame);
typedef void (*bubble_on_error)(void *user, const char *message);

typedef struct {
    const uint8_t *pixels; /* premultiplied */
    uint32_t stride, width, height;
    int32_t hot_x, hot_y;
    bool bgra;
} bubble_cursor;
typedef void (*bubble_on_cursor)(void *user, const bubble_cursor *cursor);

/* No AV1: it hung the encoder of the AMD chip it was tried on (vcn_unified_1 ring timeout, 2026-12-30). */
enum { BUBBLE_HEVC = 0, BUBBLE_H264 = 1 };

bubble_capture *bubble_capture_start(uint32_t node, uint32_t width, uint32_t height, uint32_t fps,
                                     int codec, int64_t bitrate, bubble_on_frame on_frame,
                                     bubble_on_error on_error, bubble_on_cursor on_cursor, void *user);
void bubble_capture_resize(bubble_capture *c, uint32_t width, uint32_t height, uint32_t fps);
void bubble_capture_set_bitrate(bubble_capture *c, int64_t bitrate);
void bubble_capture_request_keyframe(bubble_capture *c);
void bubble_capture_stop(bubble_capture *c);
