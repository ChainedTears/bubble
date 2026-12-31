#include "media.h"

#include <libavcodec/avcodec.h>
#include <pipewire/pipewire.h>
#include <pthread.h>
#include <spa/param/audio/format-utils.h>
#include <spa/param/video/format-utils.h>
#include <string.h>

struct bubble_audio {
    struct pw_thread_loop *loop;
    struct pw_stream *stream;
    bubble_samples call;
    void *user;
    uint32_t channels;
    int output;
};

static void on_audio(void *data) {
    bubble_audio *a = data;
    struct pw_buffer *b = pw_stream_dequeue_buffer(a->stream);
    if (!b) return;
    struct spa_data *d = &b->buffer->datas[0];
    uint32_t frame = a->channels * sizeof(float);
    if (d->data && a->output) {
        uint32_t n = d->maxsize / frame;
        if (b->requested && b->requested < n) n = b->requested;
        a->call(a->user, d->data, n);
        d->chunk->offset = 0;
        d->chunk->stride = frame;
        d->chunk->size = n * frame;
    } else if (d->data) {
        uint32_t offset = SPA_MIN(d->chunk->offset, d->maxsize), size = SPA_MIN(d->chunk->size, d->maxsize - offset);
        if (size >= frame) a->call(a->user, SPA_PTROFF(d->data, offset, float), size / frame);
    }
    pw_stream_queue_buffer(a->stream, b);
}

static const struct pw_stream_events audio_events = {PW_VERSION_STREAM_EVENTS, .process = on_audio};

static bubble_audio *start_audio(const char *name, struct pw_properties *props, enum pw_direction way, uint32_t channels,
                                 enum pw_stream_flags flags, bubble_samples call, void *user) {
    pw_init(NULL, NULL);
    bubble_audio *a = calloc(1, sizeof *a);
    a->call = call; a->user = user; a->channels = channels; a->output = way == PW_DIRECTION_OUTPUT;
    a->loop = pw_thread_loop_new(name, NULL);
    pw_thread_loop_lock(a->loop);
    pw_thread_loop_start(a->loop);
    a->stream = pw_stream_new_simple(pw_thread_loop_get_loop(a->loop), name, props, &audio_events, a);
    uint8_t buffer[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    struct spa_audio_info_raw info = {.format = SPA_AUDIO_FORMAT_F32, .rate = 48000, .channels = channels};
    if (channels == 1) info.position[0] = SPA_AUDIO_CHANNEL_MONO;
    else { info.position[0] = SPA_AUDIO_CHANNEL_FL; info.position[1] = SPA_AUDIO_CHANNEL_FR; }
    const struct spa_pod *params[] = {spa_format_audio_raw_build(&b, SPA_PARAM_EnumFormat, &info)};
    int err = a->stream ? pw_stream_connect(a->stream, way, PW_ID_ANY, flags | PW_STREAM_FLAG_MAP_BUFFERS, params, 1) : -1;
    pw_thread_loop_unlock(a->loop);
    if (err < 0) { bubble_audio_stop(a); return NULL; }
    return a;
}

bubble_audio *bubble_sound_start(bubble_samples heard, void *user) {
    return start_audio("Bubble sound", pw_properties_new(PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Capture",
        PW_KEY_NODE_NAME, "bubble-sound", PW_KEY_STREAM_CAPTURE_SINK, "true", PW_KEY_NODE_LATENCY, "480/48000", NULL),
        PW_DIRECTION_INPUT, 2, PW_STREAM_FLAG_AUTOCONNECT, heard, user);
}

bubble_audio *bubble_microphone_start(bubble_samples fill, void *user) {
    /* The priority makes it the default unless the user has chosen another. */
    return start_audio("Bubble microphone", pw_properties_new(PW_KEY_MEDIA_CLASS, "Audio/Source", PW_KEY_NODE_NAME, "bubble-microphone",
        PW_KEY_NODE_DESCRIPTION, "iPhone microphone", PW_KEY_NODE_VIRTUAL, "true", PW_KEY_PRIORITY_SESSION, "3000",
        PW_KEY_NODE_LATENCY, "480/48000", NULL), PW_DIRECTION_OUTPUT, 1, 0, fill, user);
}

bubble_audio *bubble_speaker_start(bubble_samples fill, void *user) {
    return start_audio("Bubble", pw_properties_new(PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Playback",
        PW_KEY_NODE_NAME, "bubble-speaker", PW_KEY_NODE_LATENCY, "480/48000", NULL),
        PW_DIRECTION_OUTPUT, 2, PW_STREAM_FLAG_AUTOCONNECT, fill, user);
}

bubble_audio *bubble_recorder_start(bubble_samples heard, void *user) {
    return start_audio("Bubble", pw_properties_new(PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Communication",
        PW_KEY_NODE_NAME, "bubble-recorder", PW_KEY_NODE_LATENCY, "480/48000", NULL),
        PW_DIRECTION_INPUT, 1, PW_STREAM_FLAG_AUTOCONNECT, heard, user);
}

void bubble_audio_stop(bubble_audio *a) {
    pw_thread_loop_stop(a->loop);
    if (a->stream) pw_stream_destroy(a->stream);
    pw_thread_loop_destroy(a->loop);
    free(a);
}

struct bubble_camera {
    struct pw_thread_loop *loop;
    struct pw_stream *stream;
    struct spa_hook listener;
    uint32_t width, height;
    struct spa_video_info_raw format;
    AVCodecContext *decoder;
    AVPacket *packet;
    AVFrame *decoding, *shown; /* `shown` is guarded by the loop's lock */
};

static void copy(uint8_t *to, uint32_t to_stride, const uint8_t *from, int from_stride, uint32_t width, uint32_t rows) {
    for (uint32_t y = 0; y < rows; y++) memcpy(to + y * to_stride, from + y * (ptrdiff_t)from_stride, width);
}

static void on_camera(void *data) {
    bubble_camera *c = data;
    struct pw_buffer *b = pw_stream_dequeue_buffer(c->stream);
    if (!b) return;
    struct spa_data *d = &b->buffer->datas[0];
    uint32_t w = c->width, h = c->height, size = w * h * 3 / 2;
    AVFrame *f = c->shown;
    d->chunk->offset = 0;
    d->chunk->stride = w;
    d->chunk->size = 0;
    if (d->data && d->maxsize >= size && f->data[0]) {
        uint8_t *out = d->data, *chroma = out + w * h;
        copy(out, w, f->data[0], f->linesize[0], w, h);
        if (c->format.format == SPA_VIDEO_FORMAT_NV12) {
            for (uint32_t y = 0; y < h / 2; y++) for (uint32_t x = 0; x < w / 2; x++) {
                chroma[y * w + 2 * x] = f->data[1][y * f->linesize[1] + x];
                chroma[y * w + 2 * x + 1] = f->data[2][y * f->linesize[2] + x];
            }
        } else {
            copy(chroma, w / 2, f->data[1], f->linesize[1], w / 2, h / 2);
            copy(chroma + w * h / 4, w / 2, f->data[2], f->linesize[2], w / 2, h / 2);
        }
        d->chunk->size = size;
    }
    pw_stream_queue_buffer(c->stream, b);
}

static void on_camera_param(void *data, uint32_t id, const struct spa_pod *param) {
    bubble_camera *c = data;
    if (id != SPA_PARAM_Format || !param || spa_format_video_raw_parse(param, &c->format) < 0) return;
    uint8_t buffer[512];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    const struct spa_pod *params[] = {spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8), SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
        SPA_PARAM_BUFFERS_size, SPA_POD_Int(c->width * c->height * 3 / 2), SPA_PARAM_BUFFERS_stride, SPA_POD_Int(c->width))};
    pw_stream_update_params(c->stream, params, 1);
}

static const struct pw_stream_events camera_events = {
    PW_VERSION_STREAM_EVENTS, .process = on_camera, .param_changed = on_camera_param,
};

bubble_camera *bubble_camera_start(uint32_t width, uint32_t height, uint32_t fps) {
    pw_init(NULL, NULL);
    bubble_camera *c = calloc(1, sizeof *c);
    c->width = width; c->height = height;
    c->packet = av_packet_alloc(); c->decoding = av_frame_alloc(); c->shown = av_frame_alloc();
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    c->decoder = avcodec_alloc_context3(codec);
    c->decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    c->decoder->thread_type = FF_THREAD_SLICE; /* frame threads would hold pictures back */
    if (avcodec_open2(c->decoder, codec, NULL) < 0) { bubble_camera_stop(c); return NULL; }
    c->loop = pw_thread_loop_new("bubble-camera", NULL);
    pw_thread_loop_lock(c->loop);
    pw_thread_loop_start(c->loop);
    c->stream = pw_stream_new_simple(pw_thread_loop_get_loop(c->loop), "Bubble camera", pw_properties_new(
        PW_KEY_MEDIA_CLASS, "Video/Source", PW_KEY_MEDIA_ROLE, "Camera", PW_KEY_NODE_NAME, "bubble-camera",
        PW_KEY_NODE_DESCRIPTION, "iPhone camera", PW_KEY_NODE_VIRTUAL, "true", PW_KEY_PRIORITY_SESSION, "3000", NULL), &camera_events, c);
    uint8_t buffer[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    const struct spa_pod *params[] = {spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video), SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_I420, SPA_VIDEO_FORMAT_I420, SPA_VIDEO_FORMAT_NV12),
        SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(width, height)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(fps, 1)))};
    int err = c->stream ? pw_stream_connect(c->stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
        PW_STREAM_FLAG_DRIVER | PW_STREAM_FLAG_MAP_BUFFERS, params, 1) : -1;
    pw_thread_loop_unlock(c->loop);
    if (err < 0) { bubble_camera_stop(c); return NULL; }
    return c;
}

int bubble_camera_show(bubble_camera *c, const uint8_t *data, size_t size) {
    if (av_new_packet(c->packet, size) < 0) return 0;
    memcpy(c->packet->data, data, size);
    int err = avcodec_send_packet(c->decoder, c->packet), good = err >= 0;
    av_packet_unref(c->packet);
    while (good && avcodec_receive_frame(c->decoder, c->decoding) >= 0) {
        AVFrame *f = c->decoding;
        if (f->flags & AV_FRAME_FLAG_CORRUPT || f->decode_error_flags) good = 0;
        else if ((f->format == AV_PIX_FMT_YUV420P || f->format == AV_PIX_FMT_YUVJ420P) &&
                 f->width == (int)c->width && f->height == (int)c->height) {
            pw_thread_loop_lock(c->loop);
            av_frame_unref(c->shown);
            av_frame_move_ref(c->shown, f);
            pw_stream_trigger_process(c->stream);
            pw_thread_loop_unlock(c->loop);
        }
        av_frame_unref(f);
    }
    return good;
}

void bubble_camera_stop(bubble_camera *c) {
    if (c->loop) pw_thread_loop_stop(c->loop);
    if (c->stream) pw_stream_destroy(c->stream);
    if (c->loop) pw_thread_loop_destroy(c->loop);
    avcodec_free_context(&c->decoder);
    av_packet_free(&c->packet);
    av_frame_free(&c->decoding);
    av_frame_free(&c->shown);
    free(c);
}
