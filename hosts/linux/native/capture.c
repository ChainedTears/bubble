#include "capture.h"

#include <drm_fourcc.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_drm.h>
#include <libavutil/opt.h>
#include <pthread.h>
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

/* Capture runs on the PipeWire loop and encoding on its own thread, so a slow
 * frame never delays the compositor. One picture can wait; a newer one
 * replaces it. PipeWire buffers are only ever returned from the loop. */
typedef struct {
    struct pw_buffer *buffer;
    uint64_t sequence;
    int64_t captured, received;
} picture;

struct bubble_capture {
    struct pw_thread_loop *loop;
    struct pw_context *context;
    struct pw_core *core;
    struct pw_stream *stream;
    struct spa_hook listener;
    struct spa_video_info_raw format;
    bool have_format;
    atomic_bool failed;
    uint64_t sequence;

    pthread_t thread;
    bool thread_started;
    pthread_mutex_t lock; /* guards the fields below */
    pthread_cond_t changed;
    picture waiting;
    struct pw_buffer *finished;
    bool busy, quit, reopen;
    struct spa_source *finished_event;
    pthread_mutex_t callback_lock;

    AVBufferRef *device;
    AVBufferRef *import_frames; /* describes captured buffers to VAAPI */
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    AVCodecContext *encoder;
    AVPacket *packet;
    AVBSFContext *crop;   /* corrects the picture size written in keyframes */
    AVFrame *last;        /* the newest picture, kept for a keyframe while nothing changes */
    picture last_picture;

    int codec;
    uint32_t fps;
    _Atomic int64_t bitrate;
    atomic_bool want_keyframe;

    bubble_on_frame on_frame;
    bubble_on_error on_error;
    bubble_on_cursor on_cursor;
    void *user;
};

static int64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

static void fail(bubble_capture *c, const char *what, int err) {
    if (atomic_exchange(&c->failed, true)) return;
    char detail[128] = "", message[256];
    if (err) av_strerror(err, detail, sizeof detail);
    snprintf(message, sizeof message, "%s%s%s", what, err ? ": " : "", detail);
    pthread_mutex_lock(&c->callback_lock);
    c->on_error(c->user, message);
    pthread_mutex_unlock(&c->callback_lock);
}

static void close_encoder(bubble_capture *c) {
    av_frame_free(&c->last);
    av_bsf_free(&c->crop);
    avcodec_free_context(&c->encoder);
    avfilter_graph_free(&c->graph);
    av_buffer_unref(&c->import_frames);
}

/* captured RGB on the GPU -> NV12 on the GPU -> encoder */
static bool open_encoder(bubble_capture *c) {
    static const char *names[] = {"hevc_vaapi", "h264_vaapi"};
    int w = c->format.size.width, h = c->format.size.height, err;

    if (!(c->import_frames = av_hwframe_ctx_alloc(c->device))) return fail(c, "out of memory", 0), false;
    AVHWFramesContext *f = (AVHWFramesContext *)c->import_frames->data;
    f->format = AV_PIX_FMT_VAAPI;
    f->sw_format = AV_PIX_FMT_BGR0;
    f->width = w;
    f->height = h;
    if ((err = av_hwframe_ctx_init(c->import_frames)) < 0) return fail(c, "import context", err), false;

    c->graph = avfilter_graph_alloc();
    c->source = avfilter_graph_alloc_filter(c->graph, avfilter_get_by_name("buffer"), "in");
    AVBufferSrcParameters *p = av_buffersrc_parameters_alloc();
    p->format = AV_PIX_FMT_VAAPI;
    p->width = w;
    p->height = h;
    p->time_base = (AVRational){1, 1000000};
    p->hw_frames_ctx = c->import_frames;
    p->color_space = AVCOL_SPC_RGB;
    p->color_range = AVCOL_RANGE_JPEG;
    err = av_buffersrc_parameters_set(c->source, p);
    av_free(p);
    if (err < 0 || (err = avfilter_init_str(c->source, NULL)) < 0) return fail(c, "filter input", err), false;
    AVFilterContext *scale;
    if ((err = avfilter_graph_create_filter(&scale, avfilter_get_by_name("scale_vaapi"), "convert",
             "format=nv12:out_color_matrix=bt709:out_range=tv", NULL, c->graph)) < 0 ||
        (err = avfilter_graph_create_filter(&c->sink, avfilter_get_by_name("buffersink"), "out", NULL, NULL, c->graph)) < 0 ||
        (err = avfilter_link(c->source, 0, scale, 0)) < 0 || (err = avfilter_link(scale, 0, c->sink, 0)) < 0 ||
        (err = avfilter_graph_config(c->graph, NULL)) < 0)
        return fail(c, "color conversion", err), false;

    const AVCodec *codec = avcodec_find_encoder_by_name(names[c->codec]);
    if (!codec) return fail(c, "encoder not available", 0), false;
    AVCodecContext *e = c->encoder = avcodec_alloc_context3(codec);
    e->width = w;
    e->height = h;
    e->pix_fmt = AV_PIX_FMT_VAAPI;
    e->time_base = (AVRational){1, 1000000};
    e->framerate = (AVRational){c->fps, 1};
    e->bit_rate = e->rc_max_rate = c->bitrate;
    e->rc_buffer_size = c->bitrate / c->fps * 2; /* keep any one frame from ballooning */
    e->gop_size = 1 << 20;                       /* keyframes only on request */
    e->max_b_frames = 0;
    e->colorspace = AVCOL_SPC_BT709;
    e->color_primaries = AVCOL_PRI_BT709;
    e->color_trc = AVCOL_TRC_BT709;
    e->color_range = AVCOL_RANGE_MPEG;
    e->hw_frames_ctx = av_buffer_ref(av_buffersink_get_hw_frames_ctx(c->sink));
    av_opt_set_int(e->priv_data, "async_depth", 1, 0);
    if ((err = avcodec_open2(e, codec, NULL)) < 0) return fail(c, "encoder", err), false;
    c->want_keyframe = true;
    return true;
}

/* The encoder pads pictures to its block size and, on AMD, doesn't fully say
 * so, which shows as a green edge. This writes the true size into the header.
 * If it can't, the packet is left as it was. */
static void fix_size(bubble_capture *c) {
    int w = c->format.size.width, h = c->format.size.height;
    if (!c->crop) {
        AVCodecParserContext *parser = av_parser_init(c->encoder->codec_id);
        AVCodecContext *scratch = avcodec_alloc_context3(NULL);
        uint8_t *out;
        int size;
        if (parser && scratch) {
            parser->flags |= PARSER_FLAG_COMPLETE_FRAMES;
            scratch->codec_id = c->encoder->codec_id;
            av_parser_parse2(parser, scratch, &out, &size, c->packet->data, c->packet->size, 0, 0, 0);
        }
        int right = parser ? parser->coded_width - w : -1, bottom = parser ? parser->coded_height - h : -1;
        av_parser_close(parser);
        avcodec_free_context(&scratch);
        const AVBitStreamFilter *f = av_bsf_get_by_name(c->codec == BUBBLE_HEVC ? "hevc_metadata" : "h264_metadata");
        if (right < 0 || bottom < 0 || right > 256 || bottom > 256 || !f || av_bsf_alloc(f, &c->crop) < 0) return;
        c->crop->par_in->codec_id = c->encoder->codec_id;
        av_opt_set_int(c->crop->priv_data, "crop_right", right, 0);
        av_opt_set_int(c->crop->priv_data, "crop_bottom", bottom, 0);
        if (av_bsf_init(c->crop) < 0) { av_bsf_free(&c->crop); return; }
    }
    AVPacket *in = av_packet_clone(c->packet), *out = av_packet_alloc();
    if (in && out && av_bsf_send_packet(c->crop, in) >= 0 && av_bsf_receive_packet(c->crop, out) >= 0) {
        av_packet_unref(c->packet);
        av_packet_move_ref(c->packet, out);
    } else av_bsf_flush(c->crop);
    av_packet_free(&in);
    av_packet_free(&out);
}

static void encode_nv12(bubble_capture *c, AVFrame *nv12, const picture *pic) {
    int err;
    nv12->pict_type = atomic_exchange(&c->want_keyframe, false) ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    if ((err = avcodec_send_frame(c->encoder, nv12)) < 0) return fail(c, "encode", err);
    while ((err = avcodec_receive_packet(c->encoder, c->packet)) >= 0) {
        if (c->packet->flags & AV_PKT_FLAG_KEY) fix_size(c);
        bubble_frame out = {
            .data = c->packet->data, .size = c->packet->size,
            .keyframe = c->packet->flags & AV_PKT_FLAG_KEY,
            .width = c->format.size.width, .height = c->format.size.height,
            .sequence = pic->sequence, .captured_ns = pic->captured, .received_ns = pic->received,
            .encoded_ns = now_ns(),
        };
        pthread_mutex_lock(&c->callback_lock);
        c->on_frame(c->user, &out);
        pthread_mutex_unlock(&c->callback_lock);
        av_packet_unref(c->packet);
    }
    if (err != AVERROR(EAGAIN)) fail(c, "encode", err);
}

/* A still screen sends no pictures, so a keyframe repeats the last one. */
static void encode_last(bubble_capture *c) {
    if (!c->encoder || !c->last) return;
    c->last_picture.received = c->last_picture.captured = now_ns();
    c->last->pts = c->last_picture.received / 1000;
    encode_nv12(c, c->last, &c->last_picture);
}

static void encode(bubble_capture *c, const picture *pic) {
    struct spa_buffer *b = pic->buffer->buffer;
    if (!c->encoder && !open_encoder(c)) return;
    AVDRMFrameDescriptor desc = {.nb_objects = 1, .nb_layers = 1};
    desc.objects[0].fd = b->datas[0].fd;
    desc.objects[0].size = lseek(b->datas[0].fd, 0, SEEK_END);
    desc.objects[0].format_modifier = c->format.modifier;
    desc.layers[0].format = DRM_FORMAT_XRGB8888;
    desc.layers[0].nb_planes = 1;
    desc.layers[0].planes[0].offset = b->datas[0].chunk->offset;
    desc.layers[0].planes[0].pitch = b->datas[0].chunk->stride;

    AVFrame *drm = av_frame_alloc(), *in = av_frame_alloc(), *nv12 = av_frame_alloc();
    int err;
    drm->format = AV_PIX_FMT_DRM_PRIME;
    drm->width = c->format.size.width;
    drm->height = c->format.size.height;
    drm->data[0] = (uint8_t *)&desc;
    /* av_hwframe_map keeps a reference to the source, so it must be refcounted. */
    drm->buf[0] = av_buffer_alloc(1);
    in->format = AV_PIX_FMT_VAAPI;
    in->hw_frames_ctx = av_buffer_ref(c->import_frames);
    if ((err = av_hwframe_map(in, drm, AV_HWFRAME_MAP_READ)) < 0) { fail(c, "GPU import", err); goto done; }
    in->width = drm->width;
    in->height = drm->height;
    in->pts = pic->received / 1000;
    in->color_range = AVCOL_RANGE_JPEG;
    in->colorspace = AVCOL_SPC_RGB;
    if ((err = av_buffersrc_add_frame(c->source, in)) < 0 || (err = av_buffersink_get_frame(c->sink, nv12)) < 0) {
        fail(c, "color conversion", err);
        goto done;
    }
    av_frame_free(&c->last);
    c->last = av_frame_clone(nv12);
    c->last_picture = *pic;
    encode_nv12(c, nv12, pic);
done:
    av_frame_free(&nv12);
    av_frame_free(&in);
    av_frame_free(&drm);
}

static void *encoder_thread(void *data) {
    bubble_capture *c = data;
    pthread_mutex_lock(&c->lock);
    while (!c->quit) {
        /* `finished` must be collected before another picture is started. */
        if (!c->waiting.buffer && c->want_keyframe && c->last && !c->failed) {
            /* Give a real picture a moment to arrive first. */
            struct timespec t;
            clock_gettime(CLOCK_REALTIME, &t);
            t.tv_nsec += 25000000;
            if (t.tv_nsec >= 1000000000) { t.tv_sec++; t.tv_nsec -= 1000000000; }
            pthread_cond_timedwait(&c->changed, &c->lock, &t);
            if (c->quit || c->waiting.buffer || !c->want_keyframe || !c->last) continue;
            c->busy = true;
            pthread_mutex_unlock(&c->lock);
            encode_last(c);
            pthread_mutex_lock(&c->lock);
            c->busy = false;
            pthread_cond_broadcast(&c->changed);
            continue;
        }
        if (!c->waiting.buffer || c->finished) { pthread_cond_wait(&c->changed, &c->lock); continue; }
        picture pic = c->waiting;
        c->waiting.buffer = NULL;
        c->busy = true;
        if (c->reopen) close_encoder(c);
        c->reopen = false;
        pthread_mutex_unlock(&c->lock);
        if (!c->failed) encode(c, &pic);
        pthread_mutex_lock(&c->lock);
        c->busy = false;
        c->finished = pic.buffer;
        pthread_cond_broadcast(&c->changed);
        pw_loop_signal_event(pw_thread_loop_get_loop(c->loop), c->finished_event);
    }
    pthread_mutex_unlock(&c->lock);
    return NULL;
}

static void return_finished(void *data, uint64_t count) {
    bubble_capture *c = data;
    pthread_mutex_lock(&c->lock);
    struct pw_buffer *b = c->finished;
    c->finished = NULL;
    pthread_cond_broadcast(&c->changed);
    pthread_mutex_unlock(&c->lock);
    if (b) pw_stream_queue_buffer(c->stream, b);
}

/* On the loop: takes every buffer back from the encoder thread. */
static void reclaim_buffers(bubble_capture *c) {
    pthread_mutex_lock(&c->lock);
    struct pw_buffer *w = c->waiting.buffer;
    c->waiting.buffer = NULL;
    while (c->busy) pthread_cond_wait(&c->changed, &c->lock);
    pthread_mutex_unlock(&c->lock);
    if (w) pw_stream_queue_buffer(c->stream, w);
    return_finished(c, 0);
}

/* The pointer's picture, sent only when it changes. */
static void read_cursor(bubble_capture *c, struct spa_buffer *b) {
    struct spa_meta *m = spa_buffer_find_meta(b, SPA_META_Cursor);
    if (!m || m->size < sizeof(struct spa_meta_cursor)) return;
    struct spa_meta_cursor *cur = m->data;
    if (!spa_meta_cursor_is_valid(cur) || cur->bitmap_offset < sizeof *cur ||
        cur->bitmap_offset + sizeof(struct spa_meta_bitmap) > m->size) return;
    struct spa_meta_bitmap *p = SPA_PTROFF(cur, cur->bitmap_offset, struct spa_meta_bitmap);
    uint64_t start = (uint64_t)cur->bitmap_offset + p->offset, w = p->size.width, h = p->size.height;
    if (!w || !h || w > 256 || h > 256 || p->stride < (int32_t)(w * 4) ||
        start + (uint64_t)p->stride * h > m->size) return;
    if (p->format != SPA_VIDEO_FORMAT_RGBA && p->format != SPA_VIDEO_FORMAT_BGRA) return;
    bubble_cursor out = {
        .pixels = SPA_PTROFF(cur, start, uint8_t), .stride = p->stride, .width = w, .height = h,
        .hot_x = cur->hotspot.x, .hot_y = cur->hotspot.y, .bgra = p->format == SPA_VIDEO_FORMAT_BGRA,
    };
    pthread_mutex_lock(&c->callback_lock);
    c->on_cursor(c->user, &out);
    pthread_mutex_unlock(&c->callback_lock);
}

static void on_process(void *data) {
    bubble_capture *c = data;
    struct pw_buffer *latest = NULL, *b;
    /* If we fell behind, only the newest picture matters. */
    while ((b = pw_stream_dequeue_buffer(c->stream))) {
        struct spa_data *d = &b->buffer->datas[0];
        read_cursor(c, b->buffer);
        bool picture = d->chunk->size > 0 && !(d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED);
        if (!picture) { pw_stream_queue_buffer(c->stream, b); continue; }
        if (latest) pw_stream_queue_buffer(c->stream, latest);
        latest = b;
    }
    if (!latest) return;
    int64_t received = now_ns();
    struct spa_meta_header *h = spa_buffer_find_meta_data(latest->buffer, SPA_META_Header, sizeof *h);
    picture pic = {latest, c->sequence++, h && h->pts > 0 ? h->pts : received, received};
    if (latest->buffer->datas[0].type != SPA_DATA_DmaBuf) fail(c, "compositor did not share GPU memory", 0);
    if (c->failed || !c->have_format) { pw_stream_queue_buffer(c->stream, latest); return; }
    pthread_mutex_lock(&c->lock);
    struct pw_buffer *skipped = c->waiting.buffer;
    c->waiting = pic;
    pthread_cond_broadcast(&c->changed);
    pthread_mutex_unlock(&c->lock);
    if (skipped) pw_stream_queue_buffer(c->stream, skipped);
}

static const struct spa_pod *format_param(struct spa_pod_builder *b, uint32_t w, uint32_t h, uint32_t fps) {
    return spa_pod_builder_add_object(b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_Id(SPA_VIDEO_FORMAT_BGRx),
        SPA_FORMAT_VIDEO_modifier, SPA_POD_Long(DRM_FORMAT_MOD_LINEAR),
        SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(w, h)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
        SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_Fraction(&SPA_FRACTION(fps, 1)));
}

static void on_param_changed(void *data, uint32_t id, const struct spa_pod *param) {
    bubble_capture *c = data;
    if (id != SPA_PARAM_Format) return;
    reclaim_buffers(c);
    close_encoder(c);
    c->have_format = false;
    if (!param) return;
    c->have_format = spa_format_video_raw_parse(param, &c->format) >= 0;
    if (!c->have_format) return fail(c, "unexpected capture format", 0);
    uint8_t buffer[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    const struct spa_pod *params[3];
    params[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8),
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int(1 << SPA_DATA_DmaBuf));
    params[1] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
        SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
        SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header)));
    int cursor = sizeof(struct spa_meta_cursor) + sizeof(struct spa_meta_bitmap);
    params[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
        SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Cursor),
        SPA_PARAM_META_size, SPA_POD_CHOICE_RANGE_Int(cursor + 64 * 64 * 4, cursor + 4, cursor + 256 * 256 * 4));
    pw_stream_update_params(c->stream, params, 3);
}

/* A buffer's memory goes away after this, so nobody may still be reading it. */
static void on_remove_buffer(void *data, struct pw_buffer *b) { reclaim_buffers(data); }

static void on_state(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    if (state == PW_STREAM_STATE_ERROR) fail(data, error ? error : "stream error", 0);
}

static const struct pw_stream_events events = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_state,
    .param_changed = on_param_changed,
    .remove_buffer = on_remove_buffer,
    .process = on_process,
};

bubble_capture *bubble_capture_start(uint32_t node, uint32_t width, uint32_t height, uint32_t fps,
                                     int codec, int64_t bitrate, bubble_on_frame on_frame,
                                     bubble_on_error on_error, bubble_on_cursor on_cursor, void *user) {
    pw_init(NULL, NULL);
    bubble_capture *c = calloc(1, sizeof *c);
    c->codec = codec; c->fps = fps; c->bitrate = bitrate;
    c->on_frame = on_frame; c->on_error = on_error; c->on_cursor = on_cursor; c->user = user;
    c->packet = av_packet_alloc();
    pthread_mutex_init(&c->lock, NULL);
    pthread_mutex_init(&c->callback_lock, NULL);
    pthread_cond_init(&c->changed, NULL);
    int err = av_hwdevice_ctx_create(&c->device, AV_HWDEVICE_TYPE_VAAPI, "/dev/dri/renderD128", NULL, 0);
    if (err < 0) { fail(c, "opening the GPU", err); goto error; }
    c->loop = pw_thread_loop_new("bubble-capture", NULL);
    c->finished_event = pw_loop_add_event(pw_thread_loop_get_loop(c->loop), return_finished, c);
    c->thread_started = pthread_create(&c->thread, NULL, encoder_thread, c) == 0;
    c->context = pw_context_new(pw_thread_loop_get_loop(c->loop), NULL, 0);
    pw_thread_loop_lock(c->loop);
    pw_thread_loop_start(c->loop);
    c->core = pw_context_connect(c->context, NULL, 0);
    if (!c->core) { pw_thread_loop_unlock(c->loop); fail(c, "connecting to PipeWire", 0); goto error; }
    c->stream = pw_stream_new(c->core, "bubble", pw_properties_new(PW_KEY_MEDIA_TYPE, "Video",
        PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Screen", NULL));
    pw_stream_add_listener(c->stream, &c->listener, &events, c);
    uint8_t buffer[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    const struct spa_pod *params[] = {format_param(&b, width, height, fps)};
    err = pw_stream_connect(c->stream, PW_DIRECTION_INPUT, node, PW_STREAM_FLAG_AUTOCONNECT, params, 1);
    pw_thread_loop_unlock(c->loop);
    if (err < 0) { fail(c, "connecting the stream", 0); goto error; }
    return c;
error:
    bubble_capture_stop(c);
    return NULL;
}

void bubble_capture_resize(bubble_capture *c, uint32_t width, uint32_t height, uint32_t fps) {
    uint8_t buffer[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    pw_thread_loop_lock(c->loop);
    c->fps = fps;
    const struct spa_pod *params[] = {format_param(&b, width, height, fps)};
    pw_stream_update_params(c->stream, params, 1);
    pw_thread_loop_unlock(c->loop);
}

void bubble_capture_set_bitrate(bubble_capture *c, int64_t bitrate) {
    pthread_mutex_lock(&c->lock);
    if (c->bitrate != bitrate) {
        c->bitrate = bitrate;
        c->reopen = true; /* FFmpeg's VAAPI encoders have no live rate change */
    }
    pthread_mutex_unlock(&c->lock);
}

void bubble_capture_request_keyframe(bubble_capture *c) {
    pthread_mutex_lock(&c->lock);
    c->want_keyframe = true;
    pthread_cond_broadcast(&c->changed);
    pthread_mutex_unlock(&c->lock);
}

void bubble_capture_stop(bubble_capture *c) {
    if (c->loop) pw_thread_loop_stop(c->loop);
    if (c->thread_started) {
        pthread_mutex_lock(&c->lock);
        c->quit = true;
        c->waiting.buffer = NULL;
        pthread_cond_broadcast(&c->changed);
        pthread_mutex_unlock(&c->lock);
        pthread_join(c->thread, NULL);
    }
    if (c->stream) pw_stream_destroy(c->stream);
    if (c->core) pw_core_disconnect(c->core);
    if (c->context) pw_context_destroy(c->context);
    if (c->loop) pw_thread_loop_destroy(c->loop);
    close_encoder(c);
    av_packet_free(&c->packet);
    av_buffer_unref(&c->device);
    free(c);
}
