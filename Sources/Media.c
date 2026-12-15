#include "Media.h"
#include <libavcodec/bsf.h>
#include <libavformat/avformat.h>
#include <libavutil/time.h>
#include <stdatomic.h>
#include <stdlib.h>

#define PREVIEW_PACKETS 1024
typedef struct {
    Capture *recording;
    AVFormatContext *format;
    AVPacket *packets[PREVIEW_PACKETS];
    atomic_uint read, written;
    atomic_int bytes, closed, overrun;
    int waitForKeyframe;
} PreviewFeed;

struct Capture {
    int minimum_edge;
    atomic_int cancelled;
    atomic_llong bytes, elapsed;
    int64_t deadline, activity, payload;
    AVFormatContext *input;
    AVPacket *next;
    AVPacket *ahead[32];
    unsigned head, count;
    atomic_int changingFeed;
    PreviewFeed *subscriber, *feed;
};
Capture *capture_create(void) { return calloc(1, sizeof(Capture)); }
void capture_minimum_edge(Capture *capture, int edge) { capture->minimum_edge = edge; }
static void lock_feed(Capture *recording) {
    while (atomic_exchange(&recording->changingFeed, 1)) av_usleep(1000);
}
Capture *capture_preview(Capture *recording) {
    if (!recording || recording->feed) return NULL;
    Capture *preview = capture_create();
    if (!preview) return NULL;
    PreviewFeed *feed = calloc(1, sizeof(PreviewFeed));
    if (!feed) { free(preview); return NULL; }
    feed->recording = recording;
    lock_feed(recording);
    if (recording->subscriber) {
        atomic_store(&recording->changingFeed, 0);
        free(feed); free(preview); return NULL;
    }
    recording->subscriber = preview->feed = feed;
    atomic_store(&recording->changingFeed, 0);
    return preview;
}

static void publish(Capture *recording, AVFormatContext *input, int video, int audio, AVPacket *packet) {
    if (atomic_exchange(&recording->changingFeed, 1)) return;
    PreviewFeed *feed = recording->subscriber;
    if (!feed || atomic_load(&feed->closed)) goto done;
    if (!packet) goto close_feed;
    if (atomic_load(&feed->overrun)) goto done;
    if ((!feed->format || feed->waitForKeyframe) &&
        (packet->stream_index != video || !(packet->flags & AV_PKT_FLAG_KEY))) goto done;
    unsigned written = atomic_load(&feed->written);
    if (written - atomic_load(&feed->read) >= PREVIEW_PACKETS ||
        packet->size > 8 * 1024 * 1024 - atomic_load(&feed->bytes)) {
        feed->waitForKeyframe = 1;
        atomic_store(&feed->overrun, 1);
        goto done;
    }
    feed->waitForKeyframe = 0;
    if (!feed->format) {
        feed->format = avformat_alloc_context();
        if (!feed->format) goto close_feed;
        for (int index = 0; index < 2; index++) {
            AVStream *source = input->streams[index ? audio : video];
            AVStream *dest = avformat_new_stream(feed->format, NULL);
            if (!dest || avcodec_parameters_copy(dest->codecpar, source->codecpar) < 0) goto close_feed;
            dest->time_base = source->time_base;
        }
    }
    AVPacket *copy = av_packet_clone(packet);
    if (!copy) goto close_feed;
    copy->stream_index = packet->stream_index == video ? 0 : 1;
    feed->packets[written % PREVIEW_PACKETS] = copy;
    atomic_fetch_add(&feed->bytes, copy->size);
    atomic_store(&feed->written, written + 1);
    goto done;
close_feed:
    atomic_store(&feed->closed, 1);
done:
    atomic_store(&recording->changingFeed, 0);
}

void capture_stop(Capture *capture) { atomic_store(&capture->cancelled, 1); }
void capture_destroy(Capture *capture) {
    if (capture->feed) {
        PreviewFeed *feed = capture->feed;
        lock_feed(feed->recording);
        feed->recording->subscriber = NULL;
        atomic_store(&feed->recording->changingFeed, 0);
        for (unsigned index = 0; index < PREVIEW_PACKETS; index++) av_packet_free(&feed->packets[index]);
        avformat_free_context(feed->format);
        free(feed);
        capture->input = NULL;
    }
    for (unsigned index = 0; index < 32; index++) av_packet_free(&capture->ahead[index]);
    av_packet_free(&capture->next);
    avformat_close_input(&capture->input);
    free(capture);
}
int64_t capture_size(Capture *capture) { return atomic_load(&capture->bytes); }
double capture_seconds(Capture *capture) { return atomic_load(&capture->elapsed) / 1000000.0; }
int64_t capture_payload(Capture *capture) { return capture->payload; }
static int interrupted(void *opaque) {
    Capture *capture = opaque;
    int64_t now = av_gettime_relative();
    return atomic_load(&capture->cancelled) || now >= capture->deadline || now - capture->activity > 45000000;
}

static int input_error(int status) {
    return status == AVERROR_HTTP_UNAUTHORIZED || status == AVERROR_HTTP_FORBIDDEN ? -3 : -1;
}

static int read_feed(Capture *capture, AVPacket *packet) {
    PreviewFeed *feed = capture->feed;
    unsigned read = atomic_load(&feed->read);
    while (read == atomic_load(&feed->written)) {
        if (atomic_load(&feed->overrun)) return AVERROR_EXIT;
        if (atomic_load(&feed->closed) && read == atomic_load(&feed->written)) return AVERROR_EOF;
        if (interrupted(capture)) return AVERROR_EXIT;
        av_usleep(10000);
    }
    AVPacket **next = &feed->packets[read % PREVIEW_PACKETS];
    av_packet_move_ref(packet, *next);
    av_packet_free(next);
    atomic_fetch_sub(&feed->bytes, packet->size);
    atomic_store(&feed->read, read + 1);
    return 0;
}

static void resync_preview(Capture *capture) {
    PreviewFeed *feed = capture->feed;
    for (unsigned index = 0; index < PREVIEW_PACKETS; index++) av_packet_free(&feed->packets[index]);
    for (unsigned index = 0; index < 32; index++) av_packet_free(&capture->ahead[index]);
    av_packet_free(&capture->next);
    capture->head = capture->count = 0;
    atomic_store(&feed->read, atomic_load(&feed->written));
    atomic_store(&feed->bytes, 0);
    atomic_store(&feed->overrun, 0);
}

static int open_source(AVFormatContext **input, const char *source) {
    AVDictionary *options = NULL;
    (*input)->flags |= AVFMT_FLAG_DISCARD_CORRUPT;
#ifdef CAPTURE_FILE_TEST
    av_dict_set(&options, "protocol_whitelist", "file", 0);
#else
    av_dict_set(&options, "protocol_whitelist", "https,tcp,tls,rtmp,rtmps", 0);
#endif
    av_dict_set(&options, "tls_verify", "1", 0);
    av_dict_set(&options, "rw_timeout", "15000000", 0);
    av_log_set_level(AV_LOG_QUIET);
    int status = avformat_open_input(input, source, NULL, &options);
    av_dict_free(&options);
    return status < 0 ? status : avformat_find_stream_info(*input, NULL);
}

CaptureQuality capture_quality(const char *source) {
    CaptureQuality result = {0};
    AVFormatContext *input = avformat_alloc_context();
    if (!input) return result;
    Capture timer = {0};
    timer.activity = av_gettime_relative();
    timer.deadline = timer.activity + 8000000;
    input->interrupt_callback = (AVIOInterruptCB){interrupted, &timer};
    if (open_source(&input, source) >= 0) {
        int index = av_find_best_stream(input, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
        if (index >= 0) {
            AVStream *stream = input->streams[index];
            AVRational rate = stream->avg_frame_rate.num > 0 ? stream->avg_frame_rate : stream->r_frame_rate;
            result.width = stream->codecpar->width;
            result.height = stream->codecpar->height;
            result.fps = rate.den > 0 ? av_q2d(rate) : 0;
            result.bitrate = stream->codecpar->bit_rate > 0 ? stream->codecpar->bit_rate : input->bit_rate;
        }
    }
    avformat_close_input(&input);
    return result;
}

int capture_run(Capture *capture, const char *source, const char *path, int64_t limit, double duration, int preview) {
    AVFormatContext *input = capture->input, *output = NULL;
    AVPacket *packet = capture->next ? capture->next : av_packet_alloc();
    int buffered = capture->next != NULL;
    capture->next = NULL;
    capture->input = NULL;
    if (!input && !capture->feed) input = avformat_alloc_context();
    atomic_store(&capture->elapsed, 0);
    atomic_store(&capture->bytes, 0);
    AVDictionary *options = NULL;
    AVBSFContext *aac = NULL;
    int result = -1, ready = 0, video = -1, audio = -1;
    int64_t origin = AV_NOPTS_VALUE;
    int64_t payload_bytes = 0;
    int64_t split_at = AV_NOPTS_VALUE, queued_bytes = 0;
    capture->payload = 0;
    if (!packet || atomic_load(&capture->cancelled)) goto cleanup;
    if (capture->feed && atomic_load(&capture->feed->overrun)) goto cleanup;
    capture->activity = av_gettime_relative();
    capture->deadline = capture->activity + (int64_t)(duration * 1000000);
    if (capture->feed && !buffered) {
        if (read_feed(capture, packet) < 0) goto cleanup;
        input = capture->feed->format;
        buffered = 1;
    }
    if (!input) goto cleanup;
    input->interrupt_callback = (AVIOInterruptCB){interrupted, capture};
    if (!buffered) {
        int status = open_source(&input, source);
        if (status < 0) { result = input_error(status); goto cleanup; }
    }
    video = capture->feed ? 0 : av_find_best_stream(input, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video >= 0 && capture->minimum_edge > 0) {
        const AVCodecParameters *codec = input->streams[video]->codecpar;
        if (codec->width < capture->minimum_edge || codec->height < capture->minimum_edge) {
            result = -5;
            goto cleanup;
        }
    }
    audio = capture->feed ? 1 : av_find_best_stream(input, AVMEDIA_TYPE_AUDIO, -1, video, NULL, 0);
    if (video < 0 || audio < 0 || avformat_alloc_output_context2(&output, NULL, "mp4", path) < 0) goto cleanup;
    output->max_interleave_delta = 2000000;
    for (int index = 0; index < 2; index++) {
        AVStream *track = input->streams[index ? audio : video];
        AVStream *dest = avformat_new_stream(output, NULL);
        if (!dest || avcodec_parameters_copy(dest->codecpar, track->codecpar) < 0) goto cleanup;
        dest->codecpar->codec_tag = 0;
        dest->time_base = track->time_base;
    }
    result = -2;
    if (avio_open(&output->pb, path, AVIO_FLAG_WRITE) < 0) goto cleanup;
    av_dict_set(&options, "movflags", "frag_keyframe+empty_moov+default_base_moof+delay_moov", 0);
    av_dict_set(&options, "frag_duration", "4000000", 0);
    if (avformat_write_header(output, &options) < 0) goto cleanup;
    av_dict_free(&options);
    ready = 1;
    for (;;) {
        int status = 0;
        if (!buffered) {
            av_packet_unref(packet);
            if (capture->count && split_at == AV_NOPTS_VALUE) {
                av_packet_move_ref(packet, capture->ahead[capture->head]);
                av_packet_free(&capture->ahead[capture->head]);
                capture->head = (capture->head + 1) % 32;
                capture->count--;
            } else {
                status = capture->feed ? read_feed(capture, packet) : av_read_frame(input, packet);
                if (status >= 0) capture->payload += packet->size;
            }
        }
        buffered = 0;
        if (interrupted(capture)) {
            result = (atomic_load(&capture->cancelled) || (!preview && av_gettime_relative() >= capture->deadline)) ? 0 : -1;
            break;
        }
        if (status < 0) {
            result = input_error(status);
            if (result != -3 && split_at != AV_NOPTS_VALUE) result = 1;
            else if (status == AVERROR_EOF) result = 2;
            break;
        }
        int track = packet->stream_index;
        if ((track != video && track != audio) || packet->dts == AV_NOPTS_VALUE) continue;
        AVRational base = input->streams[track]->time_base;
        int64_t stamp = av_rescale_q(packet->dts, base, AV_TIME_BASE_Q);
        if (track == audio) {
            int rate = input->streams[audio]->codecpar->sample_rate;
            int64_t boundary = split_at != AV_NOPTS_VALUE ? split_at : origin;
            if (rate > 0 && boundary != AV_NOPTS_VALUE && stamp < boundary && stamp >= boundary - AV_TIME_BASE / rate) {
                int64_t aligned = av_rescale_q(boundary, AV_TIME_BASE_Q, base);
                if (packet->pts != AV_NOPTS_VALUE) packet->pts += aligned - packet->dts;
                packet->dts = aligned;
                stamp = boundary;
            }
        }
        if (split_at != AV_NOPTS_VALUE && (track == video || stamp >= split_at)) {
            unsigned slot = (capture->head + capture->count) % 32;
            capture->ahead[slot] = av_packet_clone(packet);
            if (!capture->ahead[slot]) goto cleanup;
            capture->count++;
            queued_bytes += packet->size;
            if (track == audio || capture->count == 32 || queued_bytes >= 1048576 || stamp - split_at >= 500000) {
                result = 1;
                break;
            }
            continue;
        }
        if (origin == AV_NOPTS_VALUE) {
            if (track != video || !(packet->flags & AV_PKT_FLAG_KEY)) continue;
            origin = stamp;
        }
        if (stamp < origin) continue;
        if (track == audio && input->streams[audio]->codecpar->codec_id == AV_CODEC_ID_AAC &&
            packet->size >= 7 && packet->data[0] == 0xff && (packet->data[1] & 0xf6) == 0xf0) {
            if (!aac) {
                const AVBitStreamFilter *filter = av_bsf_get_by_name("aac_adtstoasc");
                if (!filter || av_bsf_alloc(filter, &aac) < 0) goto cleanup;
                if (avcodec_parameters_copy(aac->par_in, input->streams[audio]->codecpar) < 0) goto cleanup;
                aac->time_base_in = base;
                if (av_bsf_init(aac) < 0) goto cleanup;
            }
            if (av_bsf_send_packet(aac, packet) < 0 || av_bsf_receive_packet(aac, packet) < 0) goto cleanup;
        }
        if (track == video && (packet->flags & AV_PKT_FLAG_KEY) &&
            (payload_bytes >= limit || output->pb->bytes_written >= limit ||
             (preview && stamp - origin >= 2000000))) {
            if (!capture->count) {
                capture->next = av_packet_clone(packet);
                if (!capture->next) goto cleanup;
                split_at = stamp;
                continue;
            }
            result = 1;
            break;
        }
        int64_t shift = av_rescale_q(origin, AV_TIME_BASE_Q, base);
        if (!preview) publish(capture, input, video, audio, packet);
        packet->dts -= shift;
        if (packet->pts != AV_NOPTS_VALUE) packet->pts -= shift;
        packet->stream_index = track == video ? 0 : 1;
        av_packet_rescale_ts(packet, base, output->streams[packet->stream_index]->time_base);
        packet->pos = -1;
        int packet_size = packet->size;
        if (av_interleaved_write_frame(output, packet) < 0 || output->pb->error < 0) break;
        payload_bytes += packet_size;
        if (preview && output->pb->bytes_written > limit * 2) break;
        if (track == video) {
            capture->activity = av_gettime_relative();
            atomic_store(&capture->elapsed, stamp - origin);
            atomic_store(&capture->bytes, output->pb->bytes_written);
        }
    }
cleanup:
    av_bsf_free(&aac);
    if (ready && av_write_trailer(output) < 0) result = -2;
    if (output && output->pb && avio_closep(&output->pb) < 0) result = -2;
    if (!preview && result != 1) publish(capture, NULL, -1, -1, NULL);
    if (output) avformat_free_context(output);
    if (capture->feed && atomic_load(&capture->feed->overrun) && result != -2 && !atomic_load(&capture->cancelled)) {
        resync_preview(capture);
        result = CAPTURE_PREVIEW_RESYNC;
    }
    if (result == 1) {
        capture->input = input;
        if (capture->next) av_packet_free(&packet);
        else capture->next = packet;
        return result;
    }
    if (!capture->feed) avformat_close_input(&input);
    av_packet_free(&packet);
    av_dict_free(&options);
    return result;
}
