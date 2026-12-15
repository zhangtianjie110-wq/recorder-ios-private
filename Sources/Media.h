#include <stdint.h>
typedef struct Capture Capture;
typedef struct { int width, height; double fps; int64_t bitrate; int known_promo; } CaptureQuality;
CaptureQuality capture_quality(const char *source);
void capture_verify_minute(Capture *capture);
typedef struct {
    int width, height, continuous, repeated, promo;
    double fps, video_seconds, audio_seconds, offset;
    const char *video_codec, *audio_codec;
} MinuteReport;
MinuteReport inspect_minute(const char *path);
enum { CAPTURE_PREVIEW_RESYNC = -4 };
Capture *capture_create(void);
void capture_minimum_edge(Capture *capture, int edge);
Capture *capture_preview(Capture *recording);
void capture_stop(Capture *capture);
void capture_destroy(Capture *capture);
int capture_run(Capture *capture, const char *source, const char *path, int64_t limit, double duration, int preview);
int64_t capture_size(Capture *capture);
double capture_seconds(Capture *capture);
int64_t capture_payload(Capture *capture);
