"""Exercise HLS demux and MP4 playback using a file-only test build of Media.c."""
import argparse
import ctypes
import json
from pathlib import Path
import tempfile

from check_capture import command, load_library, record, verify


class Quality(ctypes.Structure):
    _fields_ = [('width', ctypes.c_int), ('height', ctypes.c_int),
                ('fps', ctypes.c_double), ('bitrate', ctypes.c_int64), ('known_promo', ctypes.c_int)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--library', type=Path, help='Media.c compiled with CAPTURE_FILE_TEST')
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        target = options.library
        if target is None:
            target = root / 'capture.so'
            source = Path(__file__).parent / 'Sources' / 'Media.c'
            command('cc', '-DCAPTURE_FILE_TEST', '-std=c11', '-shared', '-fPIC', str(source),
                    '-lavformat', '-lavcodec', '-lavutil', '-o', str(target))
        lib = load_library(target)
        lib.capture_quality.argtypes = [ctypes.c_char_p]
        lib.capture_quality.restype = Quality
        for width, height, fps in [(640, 480, 30), (856, 480, 30), (1920, 1080, 60)]:
            source = root / f'quality-{height}.m3u8'
            command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'testsrc2=size={width}x{height}:rate={fps}',
                    '-t', '2', '-c:v', 'libx264', '-preset', 'ultrafast', '-g', str(fps), '-f', 'hls',
                    '-hls_time', '1', source.as_posix())
            quality = lib.capture_quality(source.as_posix().encode())
            measured = (quality.width, quality.height, quality.fps)
            print('probe', measured)
            if measured != (width, height, fps) or quality.known_promo:
                raise AssertionError(measured)
        lib.capture_minimum_edge.argtypes = [ctypes.c_void_p, ctypes.c_int]
        lib.capture_minimum_edge.restype = None
        hd = root / 'hd.m3u8'
        command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=30',
                '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '30',
                '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '60', '-c:a', 'aac',
                '-f', 'hls', '-hls_time', '2', '-hls_list_size', '0', hd.as_posix())
        movie = root / 'hd.mp4'
        record(lib, hd.as_posix(), movie, 'mpegts')
        streams = json.loads(command('ffprobe', '-v', 'error', '-count_frames', '-show_streams',
                                     '-of', 'json', str(movie)))['streams']
        tracks = {stream['codec_type']: stream for stream in streams}
        video, audio = tracks['video'], tracks['audio']
        measured = (video['width'], video['height'], video['avg_frame_rate'], video['nb_read_frames'])
        if measured != (1920, 1080, '30/1', '900'):
            raise AssertionError(measured)
        offset = float(video['start_time']) - float(audio['start_time'])
        end_offset = offset + float(video['duration']) - float(audio['duration'])
        print('1080p30, 900 frames; A/V offsets (seconds)', offset, end_offset)
        if max(abs(offset), abs(end_offset)) > 0.05:
            raise AssertionError((offset, end_offset))
        for kind, single in [('mpegts', False), ('fmp4', False), ('mpegts', True), ('fmp4', True)]:
            name = kind + ('-single' if single else '')
            playlist = root / (name + '.m3u8')
            command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=192x108:rate=15',
                    '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '8', '-c:v', 'libx264',
                    '-threads', '1', '-bf', '0', '-g', '30', '-c:a', 'aac', '-f', 'hls',
                    '-hls_time', '2', '-hls_list_size', '0', '-hls_segment_type', kind,
                    *(['-hls_flags', 'single_file'] if single else []), playlist.as_posix())
            if single and '#EXT-X-BYTERANGE:' not in playlist.read_text():
                raise AssertionError('Missing HLS byte ranges')
            if kind == 'fmp4' and not single and not (root / 'init.mp4').is_file():
                raise AssertionError('Missing HLS initialization segment')
            output = root / (name + '-output.mp4')
            record(lib, playlist.as_posix(), output, kind)
            print(name, verify(output, False))
            rejected = root / (kind + '-rejected.mp4')
            capture = lib.capture_create()
            if not capture:
                raise MemoryError('capture_create')
            try:
                lib.capture_minimum_edge(capture, 1080)
                code = lib.capture_run(capture, playlist.as_posix().encode(), bytes(rejected), 10_000_000, 10, 0)
                if code != -5 or rejected.exists():
                    raise AssertionError((kind, 'low resolution accepted', code))
            finally:
                lib.capture_destroy(capture)


if __name__ == '__main__':
    main()
