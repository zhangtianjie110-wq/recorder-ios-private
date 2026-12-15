"""File-only regression; not evidence of an authorized live recording."""
import ctypes as ct
from pathlib import Path
import sys
import tempfile

from check_capture import command, load_library
from check_hls import Quality


class Report(ct.Structure):
    _fields_ = ([(name, ct.c_int) for name in ('width', 'height', 'continuous', 'repeated', 'promo')]
                + [(name, ct.c_double) for name in ('fps', 'video', 'audio', 'offset')]
                + [('video_codec', ct.c_char_p), ('audio_codec', ct.c_char_p)])


lib = load_library(Path(sys.argv[1]))
lib.capture_verify_minute.argtypes = [ct.c_void_p]
lib.capture_verify_minute.restype = None
lib.inspect_minute.argtypes = [ct.c_char_p]
lib.inspect_minute.restype = Report
lib.capture_quality.argtypes = [ct.c_char_p]
lib.capture_quality.restype = Quality
if len(sys.argv) > 2:
    sample = Path(sys.argv[2]).as_posix().encode()
    assert lib.capture_quality(sample).known_promo
    result = lib.inspect_minute(sample)
    assert result.repeated and result.promo
    print('promo and repeated keyframes detected')

with tempfile.TemporaryDirectory() as folder:
    source = Path(folder) / 'input.m3u8'
    movie = Path(folder) / 'output.mp4'
    for width, height, rate in [(640, 480, 25), (1280, 720, 30), (1920, 1080, 60)]:
        command('ffmpeg', '-y', '-v', 'error', '-f', 'lavfi', '-i',
                f'testsrc2=size={width}x{height}:rate={rate}', '-f', 'lavfi', '-i',
                'sine=frequency=440:sample_rate=48000', '-t', '62', '-c:v', 'libx264',
                '-preset', 'ultrafast', '-g', str(rate * 2), '-c:a', 'aac', '-f', 'hls',
                '-hls_time', '2', '-hls_list_size', '0', source.as_posix())
        capture = lib.capture_create()
        try:
            lib.capture_verify_minute(capture)
            code = lib.capture_run(capture, source.as_posix().encode(), movie.as_posix().encode(),
                                   500_000_000, 95, 0)
            assert code == 3, code
        finally:
            lib.capture_destroy(capture)
        result = lib.inspect_minute(movie.as_posix().encode())
        print(result.width, result.height, result.fps, result.video, result.audio, result.offset)
        assert (result.width, result.height) == (width, height) and abs(result.fps - rate) < 0.1
        assert result.continuous and not result.repeated and not result.promo
        assert (result.video_codec, result.audio_codec) == (b'h264', b'aac')
        assert max(abs(result.video - 60), abs(result.audio - 60), abs(result.offset)) < 0.15
