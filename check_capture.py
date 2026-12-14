"""Loopback recording check. Default: compile Media.c. --cli: FFmpeg baseline only."""
import argparse
import concurrent.futures
import ctypes as ct
import json
from pathlib import Path
import socket
import subprocess
import uuid
import threading


def command(*args):
    return subprocess.check_output(args, timeout=45)


def fixture(container):
    return command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=192x108:rate=15',
                   '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '8', '-c:v', 'libx264',
                   '-threads', '1', '-bf', '0', '-g', '30', '-c:a', 'aac', '-f', container, '-')


def native_library(folder):
    target = folder / 'capture.so'
    source = Path(__file__).parent / 'Sources' / 'Media.c'
    command('cc', '-std=c11', '-shared', '-fPIC', str(source), '-lavformat', '-lavcodec',
            '-lavutil', '-o', str(target))
    lib = ct.CDLL(str(target))
    lib.capture_create.restype = ct.c_void_p
    lib.capture_destroy.argtypes = [ct.c_void_p]
    lib.capture_destroy.restype = None
    lib.capture_run.argtypes = [ct.c_void_p, ct.c_char_p, ct.c_char_p, ct.c_int64, ct.c_double, ct.c_int]
    return lib


def record(lib, url, path, container):
    if lib is None:
        filters = ['-bsf:a', 'aac_adtstoasc'] if container == 'mpegts' else []
        command('ffmpeg', '-v', 'error', '-rw_timeout', '5000000', '-i', url, '-c', 'copy',
                *filters, '-movflags', 'frag_keyframe+empty_moov+default_base_moof+delay_moov',
                '-frag_duration', '4000000', str(path))
        return
    capture = lib.capture_create()
    if not capture:
        raise MemoryError('capture_create')
    try:
        result = lib.capture_run(capture, url.encode(), bytes(path), 1_000_000_000, 20, 0)
        if result != 2:
            raise RuntimeError(f'{path.name}: expected EOF, got {result}')
    finally:
        lib.capture_destroy(capture)


def verify(path, interrupted, segmented=False):
    info = json.loads(command('ffprobe', '-v', 'error', '-count_frames', '-show_entries',
                              'stream=codec_type,nb_read_frames,duration', '-of', 'json', str(path)))
    tracks = {stream['codec_type']: stream for stream in info['streams']}
    frames = int(tracks['video']['nb_read_frames'])
    if not (frames > 0 if segmented else (30 <= frames < 120 if interrupted else frames == 120)):
        raise AssertionError((path.name, tracks))
    if int(tracks['audio']['nb_read_frames']) < 1:
        raise AssertionError('empty audio')
    skew = abs(float(tracks['video']['duration']) - float(tracks['audio']['duration']))
    if skew > 0.25:
        raise AssertionError((path.name, skew))
    command('ffmpeg', '-v', 'error', '-xerror', '-i', str(path), '-f', 'null', '-')
    return frames, round(skew, 3)


def check_segments(folder, lib):
    def hashes(path):
        output = command('ffmpeg', '-v', 'error', '-i', str(path), '-map', '0:v',
                         '-fps_mode', 'passthrough', '-f', 'framemd5', '-')
        return [row.split(b',')[-1].strip() for row in output.splitlines() if not row.startswith(b'#')]

    sample = folder / 'source.ts'
    sample.write_bytes(fixture('mpegts'))
    try:
        expected = hashes(sample)
        if lib is None:
            command('ffmpeg', '-v', 'error', '-i', str(sample), '-c', 'copy', '-bsf:a', 'aac_adtstoasc',
                    '-f', 'segment', '-segment_time', '2', '-reset_timestamps', '1', str(folder / 'part%02d.mp4'))
        else:
            capture = lib.capture_create()
            if not capture:
                raise MemoryError('capture_create')
            try:
                with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(1) as worker:
                    server.bind(('127.0.0.1', 0))
                    server.listen(1)
                    server.settimeout(12)
                    address = f'tcp://127.0.0.1:{server.getsockname()[1]}'.encode()

                    def send_sample():
                        peer, _ = server.accept()
                        with peer:
                            peer.settimeout(12)
                            peer.sendall(sample.read_bytes())

                    sender = worker.submit(send_sample)
                    for index in range(8):
                        path = folder / f'part{index:02d}.mp4'
                        result = lib.capture_run(capture, address, bytes(path), 1024, 20, 0)
                        if result == 2:
                            break
                        if result != 1:
                            raise RuntimeError(f'split failed: {result}')
                    else:
                        raise RuntimeError('split did not finish')
                    sender.result()
            finally:
                lib.capture_destroy(capture)
        parts = sorted(folder.glob('part*.mp4'))
        counts = [verify(part, False, segmented=True) for part in parts]
        actual = [digest for part in parts for digest in hashes(part)]
        if len(parts) < 2 or len(expected) != 120 or actual != expected:
            raise AssertionError((len(expected), len(actual), counts))
        print('Ordered video frame hashes match:', len(actual), counts)
    finally:
        sample.unlink()


def run(folder, lib, count):
    samples = {kind: fixture(kind) for kind in ['mpegts', 'flv']}
    barrier = threading.Barrier(count, timeout=20)

    def lane(index):
        kind = 'mpegts' if index % 2 else 'flv'
        data = samples[kind]
        results = []
        with socket.socket() as server:
            server.bind(('127.0.0.1', 0))
            server.listen(1)
            server.settimeout(12)
            url = f'tcp://127.0.0.1:{server.getsockname()[1]}'
            for attempt in range(2 if index == 0 else 1):
                interrupted = index == 0 and attempt == 0
                path = folder / f'{count}-{index}-{attempt}.mp4'
                with concurrent.futures.ThreadPoolExecutor(1) as worker:
                    job = worker.submit(record, lib, url, path, kind)
                    peer, _ = server.accept()
                    with peer:
                        peer.settimeout(12)
                        if not attempt:
                            barrier.wait()
                        if interrupted:
                            offset = 13
                            while offset < len(data) // 2:
                                offset += 15 + int.from_bytes(data[offset+1:offset+4], 'big')
                            peer.sendall(data[:offset])
                        else:
                            peer.sendall(data)
                    job.result()
                results.append(verify(path, interrupted))
        return kind, results

    with concurrent.futures.ThreadPoolExecutor(count) as pool:
        print(count, list(pool.map(lane, range(count))), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli', action='store_true')
    options = parser.parse_args()
    root = Path(__file__).parent / ('capture-check-' + uuid.uuid4().hex)
    root.mkdir()
    try:
        engine = None if options.cli else native_library(root)
        print('FFmpeg CLI baseline' if options.cli else 'Media.c native')
        for concurrency in (1, 3, 5):
            run(root, engine, concurrency)
        check_segments(root, engine)
    finally:
        for output in root.glob('*.mp4'):
            output.unlink()
        (root / 'capture.so').unlink(missing_ok=True)
        root.rmdir()
