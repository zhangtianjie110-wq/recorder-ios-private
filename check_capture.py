"""Loopback recording check. Default: compile Media.c. --cli: FFmpeg baseline only."""
import argparse
import concurrent.futures
import ctypes as ct
import difflib
import json
from pathlib import Path
import socket
import subprocess
import uuid
import threading
import time


def command(*args):
    return subprocess.check_output(args, timeout=45)


def fixture(container, aligned=False):
    return command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=192x108:rate=15',
                   '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '8', '-c:v', 'libx264',
                   *(['-af', 'asetpts=PTS+1024'] if aligned else []),
                   '-threads', '1', '-bf', '0', '-g', '30', '-c:a', 'aac', '-f', container, '-')


def native_library(folder):
    target = folder / 'capture.so'
    source = Path(__file__).parent / 'Sources' / 'Media.c'
    command('cc', '-std=c11', '-shared', '-fPIC', str(source), '-lavformat', '-lavcodec',
            '-lavutil', '-o', str(target))
    return load_library(target)


def load_library(target):
    lib = ct.CDLL(str(target.resolve()))
    lib.capture_create.restype = ct.c_void_p
    lib.capture_destroy.argtypes = [ct.c_void_p]
    lib.capture_destroy.restype = None
    lib.capture_stop.argtypes = [ct.c_void_p]
    lib.capture_stop.restype = None
    lib.capture_seconds.argtypes = [ct.c_void_p]
    lib.capture_seconds.restype = ct.c_double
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


def check_failures(folder, lib):
    for data, output, expected in [(b'invalid', folder / 'invalid.mp4', -1),
                                   (fixture('flv'), folder / 'missing' / 'output.mp4', -2)]:
        with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(1) as worker:
            server.bind(('127.0.0.1', 0))
            server.listen(1)
            server.settimeout(5)
            address = f'tcp://127.0.0.1:{server.getsockname()[1]}'.encode()
            capture = lib.capture_create()
            if not capture:
                raise MemoryError('capture_create')
            try:
                job = worker.submit(lib.capture_run, capture, address, bytes(output), 1000000, 5, 0)
                try:
                    peer, _ = server.accept()
                    with peer:
                        peer.sendall(data)
                finally:
                    result = job.result()
                if result != expected or output.exists():
                    raise AssertionError(f'{output.name}: expected {expected} and no file, got {result}')
            finally:
                lib.capture_destroy(capture)
    print('Invalid input and missing output directory: passed')


def check_stop(folder, lib):
    data = fixture('flv')
    path = folder / 'stopped.mp4'
    if lib is None:
        source = folder / 'stop.flv'
        source.write_bytes(data)
        try:
            with subprocess.Popen(['ffmpeg', '-v', 'error', '-readrate', '2', '-i', str(source),
                                   '-c', 'copy', '-movflags', 'frag_keyframe+empty_moov+default_base_moof+delay_moov',
                                   '-flush_packets', '1', str(path)], stdin=subprocess.PIPE) as process:
                try:
                    deadline = time.monotonic() + 10
                    while not path.exists() or path.stat().st_size < 4096:
                        if process.poll() is not None or time.monotonic() >= deadline:
                            raise AssertionError('no saved fragment before stop')
                        time.sleep(.05)
                    process.communicate(b'q', timeout=5)
                    if process.returncode != 0:
                        raise AssertionError('FFmpeg stop failed')
                finally:
                    if process.poll() is None:
                        process.kill()
        finally:
            source.unlink()
    else:
        capture = lib.capture_create()
        if not capture:
            raise MemoryError('capture_create')
        try:
            with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(1) as worker:
                server.bind(('127.0.0.1', 0))
                server.listen(1)
                server.settimeout(8)
                address = f'tcp://127.0.0.1:{server.getsockname()[1]}'.encode()
                job = worker.submit(lib.capture_run, capture, address, bytes(path), 1000000000, 20, 0)
                peer, _ = server.accept()
                with peer:
                    peer.settimeout(8)
                    peer.sendall(data[:len(data) * 7 // 8])
                    deadline = time.monotonic() + 8
                    while lib.capture_seconds(capture) < 4:
                        if job.done() or time.monotonic() >= deadline:
                            raise AssertionError('native recording did not reach four seconds')
                        time.sleep(.05)
                    lib.capture_stop(capture)
                    if job.result(timeout=5) != 0:
                        raise AssertionError('manual stop was not acknowledged')
        finally:
            lib.capture_destroy(capture)
    print('Manual stop: playable partial file', verify(path, True), flush=True)


def check_segments(folder, lib, kind, preview=False, aligned=False):
    def audio_hashes(path):
        output = command('ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_packets',
                         '-show_entries', 'packet=data_hash', '-show_data_hash', 'sha256', '-of', 'json', str(path))
        return [packet['data_hash'] for packet in json.loads(output)['packets']]

    def hashes(path):
        output = command('ffmpeg', '-v', 'error', '-i', str(path), '-map', '0:v',
                         '-fps_mode', 'passthrough', '-f', 'framemd5', '-')
        return [row.split(b',')[-1].strip() for row in output.splitlines() if not row.startswith(b'#')]

    print('Preview continuity:' if preview else 'Segment continuity:', kind, flush=True)
    sample = folder / ('source.ts' if kind == 'mpegts' else 'source.flv')
    sample.write_bytes(fixture(kind, aligned))
    filters = ['-bsf:a', 'aac_adtstoasc'] if kind == 'mpegts' else []
    try:
        expected = hashes(sample)
        reference = folder / 'reference.mp4'
        command('ffmpeg', '-v', 'error', '-i', str(sample), '-c', 'copy', *filters, str(reference))
        expected_audio = audio_hashes(reference)
        skip = 0
        if lib is not None:
            streams = json.loads(command('ffprobe', '-v', 'error', '-show_entries',
                                         'stream=codec_type,start_time', '-of', 'json', str(sample)))['streams']
            starts = {stream['codec_type']: float(stream['start_time']) for stream in streams}
            lead = starts['video'] - starts['audio']
            if abs(lead - (0 if aligned else 1024 / 44100)) > .001:
                raise AssertionError(('unexpected fixture timing', starts))
            skip = int(lead > .001)
        if lib is None:
            command('ffmpeg', '-v', 'error', '-i', str(sample), '-c', 'copy', *filters,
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
                        result = lib.capture_run(capture, address, bytes(path), 12_000_000 if preview else 1024, 20, int(preview))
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
        if preview and [frames for frames, skew in counts] != [30, 30, 30, 30]:
            raise AssertionError(('unexpected preview boundaries', counts))
        actual = [digest for part in parts for digest in hashes(part)]
        if len(parts) < 2 or len(expected) != 120 or actual != expected:
            raise AssertionError((len(expected), len(actual), counts))
        print('Ordered video frame hashes match:', len(actual), counts)
        audio = [digest for part in parts for digest in audio_hashes(part)]
        if not audio or audio != expected_audio[skip:]:
            print('AAC differences:', [op for op in difflib.SequenceMatcher(None, expected_audio, audio, autojunk=False).get_opcodes() if op[0] != 'equal'][:12])
            print('AAC packets per part:', [len(audio_hashes(part)) for part in parts])
            raise AssertionError(('audio discontinuity', len(expected_audio), len(audio)))
        print('Ordered AAC packet hashes match:', len(audio), 'leading packets skipped:', len(expected_audio) - len(audio))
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
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--cli', action='store_true')
    mode.add_argument('--library', type=Path, help='Test a locally compiled Media.c shared library')
    options = parser.parse_args()
    root = Path(__file__).parent / ('capture-check-' + uuid.uuid4().hex)
    root.mkdir()
    try:
        engine = None
        if not options.cli:
            engine = load_library(options.library) if options.library else native_library(root)
        print('FFmpeg CLI baseline' if options.cli else 'Media.c native')
        if engine is not None:
            check_failures(root, engine)
        check_stop(root, engine)
        for concurrency in (1, 3, 5):
            run(root, engine, concurrency)
        for kind, preview, aligned in [('mpegts', False, False), ('flv', False, False),
                                       ('flv', True, False), ('flv', False, True)]:
            check_segments(root, engine, kind, preview, aligned)
            for output in root.glob('part*.mp4'):
                output.unlink()
            (root / 'reference.mp4').unlink()
    finally:
        for output in root.glob('*.mp4'):
            output.unlink()
        (root / 'capture.so').unlink(missing_ok=True)
        root.rmdir()
