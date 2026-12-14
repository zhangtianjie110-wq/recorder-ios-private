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
    lib.capture_preview.argtypes = [ct.c_void_p]
    lib.capture_preview.restype = ct.c_void_p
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


def check_geometry(folder, lib):
    for kind, width, height, ratio in [('mpegts', 1920, 1080, '16:9'), ('flv', 1080, 1920, '9:16'),
                                       ('mpegts', 720, 960, '3:4'), ('flv', 1440, 1080, '4:3')]:
        size = f'{width}x{height}'
        sample = command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'testsrc2=size={size}:rate=8',
                         '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '2', '-c:v', 'libx264',
                         '-preset', 'ultrafast', '-threads', '1', '-g', '8', '-c:a', 'aac', '-f', kind, '-')
        path = folder / f'geometry-{size}.mp4'
        with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(1) as worker:
            server.bind(('127.0.0.1', 0))
            server.listen(1)
            server.settimeout(12)
            job = worker.submit(record, lib, f'tcp://127.0.0.1:{server.getsockname()[1]}', path, kind)
            peer, _ = server.accept()
            with peer:
                peer.settimeout(12)
                peer.sendall(sample)
            job.result()
        video = json.loads(command('ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries',
                                   'stream=width,height,display_aspect_ratio', '-of', 'json', str(path)))['streams'][0]
        if (video['width'], video['height'], video['display_aspect_ratio']) != (width, height, ratio):
            raise AssertionError((size, video))
        hash_args = ['-map', '0:v:0', '-fps_mode', 'passthrough', '-f', 'hash', '-hash', 'sha256', '-']
        original = subprocess.check_output(['ffmpeg', '-v', 'error', '-i', '-', *hash_args], input=sample, timeout=45)
        if command('ffmpeg', '-v', 'error', '-i', str(path), *hash_args) != original:
            raise AssertionError(f'{size}: decoded frames changed')
        print('Source dimensions and decoded frames match:', kind, size, ratio, flush=True)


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


def check_preview_timeout(folder, lib):
    sample = fixture('flv')
    capture = lib.capture_create()
    assert capture
    try:
        with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(1) as pool:
            server.bind(('127.0.0.1', 0))
            server.listen(1)
            server.settimeout(6)
            address = f'tcp://127.0.0.1:{server.getsockname()[1]}'.encode()
            def next_part(index):
                return pool.submit(lib.capture_run, capture, address, bytes(folder / f'timeout-{index}.mp4'), 12_000_000, 1.5, 1)
            worker = next_part(0)
            peer, _ = server.accept()
            with peer:
                peer.settimeout(6)
                peer.sendall(sample)
                for index in range(1, 4):
                    assert worker.result(timeout=6) == 1
                    worker = next_part(index)
                code = worker.result(timeout=6)
                assert code == -1 and lib.capture_seconds(capture) > 0, ('preview timeout', code)
        print('Open connection without frames: retry, not EOF', flush=True)
    finally:
        lib.capture_destroy(capture)


def check_slow_preview(folder, lib, already_playing=False, cancel=False):
    sample = command('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=192x108:rate=30',
                     '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '24', '-c:v', 'libx264',
                     '-threads', '1', '-bf', '0', '-g', '60', '-sc_threshold', '0', '-c:a', 'aac', '-f', 'flv', '-')
    def offset_at(milliseconds):
        offset = 13
        while int.from_bytes(sample[offset+4:offset+7], 'big') < milliseconds:
            offset += 15 + int.from_bytes(sample[offset+1:offset+4], 'big')
        return offset
    offset = offset_at(19_500)
    recording = lib.capture_create()
    preview = lib.capture_preview(recording)
    assert recording and preview
    output = folder / 'slow-preview-record.mp4'
    try:
        with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(2) as pool:
            server.bind(('127.0.0.1', 0))
            server.listen(1)
            server.settimeout(8)
            address = f'tcp://127.0.0.1:{server.getsockname()[1]}'.encode()
            worker = pool.submit(lib.capture_run, recording, address, bytes(output), 1_000_000_000, 12, 0)
            peer, _ = server.accept()
            with peer:
                peer.settimeout(8)
                start = 0
                if already_playing:
                    start = offset_at(6_500)
                    peer.sendall(sample[:start])
                    first = folder / 'before-overrun.mp4'
                    assert lib.capture_run(preview, b'', bytes(first), 12_000_000, 3, 1) == 1
                    assert verify(first, False, segmented=True)[0] == 60
                peer.sendall(sample[start:offset])
                deadline = time.monotonic() + 5
                while lib.capture_seconds(recording) < 18.5 and time.monotonic() < deadline:
                    time.sleep(0.01)
                assert lib.capture_seconds(recording) >= 18.5
                resumed = folder / 'resumed.mp4'
                code = lib.capture_run(preview, b'', bytes(resumed), 12_000_000, 3, 1)
                assert code == -4, ('full queue should request resync', code)
                if cancel:
                    waiting = pool.submit(lib.capture_run, preview, b'', bytes(resumed), 12_000_000, 3, 1)
                    time.sleep(0.1)
                    assert waiting.running()
                    lib.capture_stop(preview)
                    assert waiting.result(timeout=1) == -1
                    lib.capture_destroy(preview)
                    preview = None
                peer.sendall(sample[offset:])
            assert worker.result(timeout=14) == 2
        assert verify(output, False, segmented=True)[0] == 720
        if cancel:
            print('Preview cancelled during resync: all 720 frames recorded', flush=True)
            return
        assert lib.capture_run(preview, b'', bytes(resumed), 12_000_000, 3, 1) == 1
        assert verify(resumed, False, segmented=True)[0] == 60
        def video_hashes(path):
            data = command('ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_packets',
                           '-show_entries', 'packet=data_hash', '-show_data_hash', 'sha256', '-of', 'json', str(path))
            return [packet['data_hash'] for packet in json.loads(data)['packets']]
        assert video_hashes(resumed) == video_hashes(output)[600:660]
        print('Overflow during', 'playback' if already_playing else 'startup',
              ': 720 frames recorded; preview resumed at 20s keyframe', flush=True)
    finally:
        if preview:
            lib.capture_destroy(preview)
        lib.capture_destroy(recording)


def check_shared(folder, lib, kind, detach=False, split=False):
    sample = fixture(kind)
    recording = lib.capture_create()
    preview = lib.capture_preview(recording)
    assert recording and preview and not lib.capture_preview(recording)
    outputs = []
    parts = []
    def record_parts(address):
        for index in range(6):
            output = folder / f'shared-record-{index}.mp4'
            outputs.append(output)
            result = lib.capture_run(recording, address, bytes(output), 1024 if split else 1_000_000_000, 15, 0)
            if result != 1:
                return result
        raise AssertionError('recording failed to finish')

    try:
        with socket.socket() as server, concurrent.futures.ThreadPoolExecutor(2) as pool:
            server.bind(('127.0.0.1', 0))
            server.listen(1)
            server.settimeout(8)
            address = f'tcp://127.0.0.1:{server.getsockname()[1]}'.encode()
            worker = pool.submit(record_parts, address)
            peer, _ = server.accept()
            with peer:
                peer.settimeout(8)
                if detach:
                    peer.sendall(sample[:len(sample)//3])
                    lib.capture_stop(preview)
                    lib.capture_destroy(preview)
                    preview = None
                    peer.sendall(sample[len(sample)//3:])
                else:
                    first = pool.submit(lib.capture_run, preview, b'', bytes(folder / 'shared-0.mp4'), 12_000_000, 10, 1)
                    peer.sendall(sample)
            if preview:
                for index in range(6):
                    part = folder / f'shared-{index}.mp4'
                    code = first.result(timeout=12) if index == 0 else lib.capture_run(preview, b'', bytes(part), 12_000_000, 10, 1)
                    assert code in (1, 2), (kind, index, code)
                    parts.append(part)
                    if code == 2:
                        break
            assert worker.result(timeout=18) == 2
        assert len(outputs) == (4 if split else 1)
        assert sum(verify(output, False, segmented=split)[0] for output in outputs) == 120
        if not detach:
            assert [verify(part, False, segmented=True)[0] for part in parts] == [30] * 4
            def hashes(path, track):
                data = command('ffprobe', '-v', 'error', '-select_streams', track, '-show_packets',
                               '-show_entries', 'packet=data_hash', '-show_data_hash', 'sha256', '-of', 'json', str(path))
                return [packet['data_hash'] for packet in json.loads(data)['packets']]
            for track in ('v:0', 'a:0'):
                expected = [digest for output in outputs for digest in hashes(output, track)]
                assert expected == [digest for part in parts for digest in hashes(part, track)]
        print('Shared input:', kind, len(outputs), 'recording parts,', 'detached' if detach else 'video + audio match', flush=True)
    finally:
        if preview:
            lib.capture_destroy(preview)
        lib.capture_destroy(recording)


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
        check_geometry(root, engine)
        if engine is not None:
            check_failures(root, engine)
            check_preview_timeout(root, engine)
            check_slow_preview(root, engine)
            check_slow_preview(root, engine, already_playing=True)
            check_slow_preview(root, engine, already_playing=True, cancel=True)
            for container in ('flv', 'mpegts'):
                check_shared(root, engine, container)
                check_shared(root, engine, container, detach=True)
                check_shared(root, engine, container, split=True)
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
