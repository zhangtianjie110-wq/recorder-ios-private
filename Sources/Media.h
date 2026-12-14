#include <stdint.h>
typedef struct Capture Capture;
Capture *capture_create(void);
void capture_stop(Capture *capture);
void capture_destroy(Capture *capture);
int capture_run(Capture *capture, const char *source, const char *path, int64_t limit, double duration, int preview);
int64_t capture_size(Capture *capture);
double capture_seconds(Capture *capture);
int64_t capture_payload(Capture *capture);
