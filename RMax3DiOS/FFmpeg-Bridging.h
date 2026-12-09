// Zugang zu FFmpeg aus Swift. Makros und Zeiger-Arrays, die Swift nicht importieren kann,
// sind hier als kleine Inline-Funktionen verpackt.
#ifndef FFMPEG_BRIDGING_H
#define FFMPEG_BRIDGING_H

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/imgutils.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

static inline int rmx_error_eagain(void) { return AVERROR(EAGAIN); }
static inline int rmx_error_eof(void) { return AVERROR_EOF; }
static inline int64_t rmx_nopts(void) { return AV_NOPTS_VALUE; }

/// Rechnet ein dekodiertes Bild in BGRA um (Ziel: eine Ebene mit Zeilenlänge dstStride).
static inline int rmx_scale_to_bgra(struct SwsContext *sws, const AVFrame *frame, uint8_t *dst, int dstStride) {
    uint8_t *dsts[4] = { dst, NULL, NULL, NULL };
    int strides[4] = { dstStride, 0, 0, 0 };
    return sws_scale(sws, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height, dsts, strides);
}

/// Resampler: beliebiges Eingangsformat → Stereo, Float, getrennte Kanäle, Rate outRate.
static inline SwrContext *rmx_make_resampler(const AVCodecContext *ctx, int outRate) {
    AVChannelLayout out;
    av_channel_layout_default(&out, 2);
    AVChannelLayout in;
    if (ctx->ch_layout.nb_channels > 0 && av_channel_layout_check(&ctx->ch_layout)) {
        av_channel_layout_copy(&in, &ctx->ch_layout);
    } else {
        av_channel_layout_default(&in, ctx->ch_layout.nb_channels > 0 ? ctx->ch_layout.nb_channels : 2);
    }
    SwrContext *swr = NULL;
    int ret = swr_alloc_set_opts2(&swr, &out, AV_SAMPLE_FMT_FLTP, outRate,
                                  &in, ctx->sample_fmt, ctx->sample_rate, 0, NULL);
    av_channel_layout_uninit(&in);
    av_channel_layout_uninit(&out);
    if (ret < 0 || swr_init(swr) < 0) { swr_free(&swr); return NULL; }
    return swr;
}

/// Wandelt einen Audio-Frame in zwei Float-Kanäle um. Gibt die Zahl der Samples zurück.
static inline int rmx_resample(SwrContext *swr, const AVFrame *frame, float *left, float *right, int capacity) {
    uint8_t *outs[2] = { (uint8_t *)left, (uint8_t *)right };
    return swr_convert(swr, outs, capacity, (const uint8_t **)frame->extended_data, frame->nb_samples);
}

#endif
