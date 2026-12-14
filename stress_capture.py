"""Offline FFmpeg baseline, not an iOS endurance measurement."""
import json
from pathlib import Path
import shutil
import subprocess
import time
import uuid
from check_capture import run


def probe(path):
    result = subprocess.check_output(['ffprobe', '-v', 'error', '-count_packets', '-show_entries',
                                      'stream=codec_type,duration,nb_read_packets', '-of', 'json', path], timeout=180)
    return {track['codec_type']: track for track in json.loads(result)['streams']}


def long_run(folder):
    if shutil.disk_usage(folder).free < 3_000_000_000:
        raise RuntimeError('Not enough test scratch space')
    seed = folder / 'seed.mp4'
    subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=128x72:rate=15',
                    '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=32000', '-t', '8', '-c:v', 'libx264',
                    '-g', '30', '-bf', '0', '-crf', '36', '-c:a', 'aac', '-b:a', '24k', seed], check=True)
    video = folder / 'video.mp4'
    audio = folder / 'audio.aac'
    subprocess.run(['ffmpeg', '-v', 'error', '-i', seed, '-an', '-c:v', 'copy', video,
                    '-vn', '-c:a', 'copy', audio], check=True)
    for hours in (1, 3, 6):
        seconds = hours * 3600
        output = folder / 'long.mp4'
        start = time.monotonic()
        process = subprocess.run(['ffmpeg', '-benchmark', '-nostats', '-stream_loop', '-1', '-i', video,
                                  '-stream_loop', '-1', '-i', audio, '-bsf:a', 'aac_adtstoasc',
                                  '-t', str(seconds), '-c', 'copy', '-movflags',
                                  'frag_keyframe+empty_moov+default_base_moof+delay_moov',
                                  '-frag_duration', '4000000', output], capture_output=True, timeout=180)
        elapsed = time.monotonic() - start
        if process.returncode:
            raise RuntimeError(process.stderr[-500:])
        tracks = probe(output)
        print(hours, 'hours', round(elapsed, 2), 's', output.stat().st_size, tracks,
              [row for row in process.stderr.decode(errors='replace').splitlines() if 'bench:' in row], flush=True)
        if int(tracks['video']['nb_read_packets']) != seconds * 15 or any(
                abs(float(tracks[kind]['duration']) - seconds) > .1 for kind in ('audio', 'video')):
            raise AssertionError(tracks)
        output.unlink()


def crash_check(folder):
    output = folder / 'crash.mp4'
    process = subprocess.Popen(['ffmpeg', '-v', 'error', '-readrate', '5', '-stream_loop', '-1', '-i',
                                folder / 'seed.mp4', '-c', 'copy', '-movflags',
                                'frag_keyframe+empty_moov+default_base_moof+delay_moov', '-frag_duration', '4000000',
                                '-flush_packets', '1', output])
    try:
        deadline = time.monotonic() + 15
        while not output.exists() or output.stat().st_size < 100000:
            if time.monotonic() >= deadline or process.poll() is not None:
                raise RuntimeError('No fragments written')
            time.sleep(.05)
    finally:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=10)
    print('interrupted', probe(output), flush=True)
    subprocess.run(['ffmpeg', '-v', 'error', '-xerror', '-i', output, '-map', '0:v', '-map', '0:a',
                    '-f', 'null', '-'], check=True, timeout=30)


if __name__ == '__main__':
    root = Path(__file__).parent / ('stress-' + uuid.uuid4().hex)
    root.mkdir()
    try:
        long_run(root)
        crash_check(root)
        for cycle in range(20):
            concurrency = (1, 3, 5)[cycle % 3]
            run(root, None, concurrency)
            for path in root.glob(f'{concurrency}-*-*.mp4'):
                path.unlink()
    finally:
        (root / 'audio.aac').unlink(missing_ok=True)
        for path in root.glob('*.mp4'):
            path.unlink()
        root.rmdir()
