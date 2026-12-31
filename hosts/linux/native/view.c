#include "view.h"

#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/log.h>
#include <libswscale/swscale.h>
#include <string.h>

struct bubble_view {
    AVCodecContext *decoder;
    AVBufferRef *device;
    AVPacket *packet;
    AVFrame *frame, *plain;
    struct SwsContext *convert;
    uint8_t *pixels;
    size_t room;
    int hardware;
};

static enum AVPixelFormat choose(AVCodecContext *c, const enum AVPixelFormat *all) {
    bubble_view *v = c->opaque;
    v->hardware = 0;
    for (const enum AVPixelFormat *p = all; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_VAAPI && v->device) { v->hardware = 1; return *p; }
    for (const enum AVPixelFormat *p = all; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_YUV420P || *p == AV_PIX_FMT_YUVJ420P || *p == AV_PIX_FMT_NV12) return *p;
    return all[0];
}

bubble_view *bubble_view_open(int hevc, int software) {
    bubble_view *v = calloc(1, sizeof *v);
    const AVCodec *codec = avcodec_find_decoder(hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264);
    v->packet = av_packet_alloc(); v->frame = av_frame_alloc(); v->plain = av_frame_alloc();
    if (!software && av_hwdevice_ctx_create(&v->device, AV_HWDEVICE_TYPE_VAAPI, NULL, NULL, 0) < 0) v->device = NULL;
    v->decoder = avcodec_alloc_context3(codec);
    v->decoder->opaque = v;
    v->decoder->get_format = choose;
    v->decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    v->decoder->thread_type = FF_THREAD_SLICE; /* frame threads would hold pictures back */
    v->decoder->thread_count = 4;
    if (v->device) v->decoder->hw_device_ctx = av_buffer_ref(v->device);
    if (avcodec_open2(v->decoder, codec, NULL) < 0) { bubble_view_close(v); return NULL; }
    return v;
}

static int show(bubble_view *v, AVFrame *f, bubble_picture call, void *user) {
    if (f->width <= 0 || f->height <= 0) return 0;
    size_t stride = ((size_t)f->width * 4 + 63) & ~(size_t)63, size = stride * f->height;
    if (size > v->room) { free(v->pixels); v->pixels = aligned_alloc(64, size); v->room = v->pixels ? size : 0; }
    v->convert = sws_getCachedContext(v->convert, f->width, f->height, f->format, f->width, f->height, AV_PIX_FMT_BGR0, SWS_POINT, NULL, NULL, NULL);
    if (!v->pixels || !v->convert) return 0;
    int full = f->color_range == AVCOL_RANGE_JPEG;
    const int *matrix = sws_getCoefficients(f->colorspace == AVCOL_SPC_SMPTE170M || f->colorspace == AVCOL_SPC_BT470BG ? SWS_CS_ITU601 : SWS_CS_ITU709);
    sws_setColorspaceDetails(v->convert, matrix, full, sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
    uint8_t *out[] = {v->pixels, NULL, NULL, NULL};
    int strides[] = {(int)stride, 0, 0, 0};
    if (sws_scale(v->convert, (const uint8_t *const *)f->data, f->linesize, 0, f->height, out, strides) <= 0) return 0;
    call(user, v->pixels, stride, f->width, f->height);
    return 1;
}

int bubble_view_decode(bubble_view *v, const uint8_t *data, size_t size, bubble_picture call, void *user) {
    if (av_new_packet(v->packet, size) < 0) return 0;
    memcpy(v->packet->data, data, size);
    int good = avcodec_send_packet(v->decoder, v->packet) >= 0;
    av_packet_unref(v->packet);
    while (good && avcodec_receive_frame(v->decoder, v->frame) >= 0) {
        AVFrame *f = v->frame;
        if (f->flags & AV_FRAME_FLAG_CORRUPT || f->decode_error_flags) good = 0;
        else if (f->format == AV_PIX_FMT_VAAPI) {
            good = av_hwframe_transfer_data(v->plain, f, 0) >= 0;
            if (good) { v->plain->colorspace = f->colorspace; v->plain->color_range = f->color_range; v->plain->width = f->width; v->plain->height = f->height; good = show(v, v->plain, call, user); }
            av_frame_unref(v->plain);
        } else good = show(v, f, call, user);
        av_frame_unref(f);
    }
    return good;
}

int bubble_view_is_hardware(bubble_view *v) { return v->hardware; }

void bubble_view_close(bubble_view *v) {
    avcodec_free_context(&v->decoder);
    av_buffer_unref(&v->device);
    av_packet_free(&v->packet);
    av_frame_free(&v->frame);
    av_frame_free(&v->plain);
    sws_freeContext(v->convert);
    free(v->pixels);
    free(v);
}
