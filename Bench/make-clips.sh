#!/bin/bash
set -euo pipefail
cd "$(/usr/bin/dirname "$0")/.."
/bin/mkdir -p build/bench-clips
/usr/bin/python3 - "$@" <<'PY'
import argparse, itertools, json, pathlib, shutil, subprocess, tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--force", action="store_true")
force = parser.parse_args().force
ffmpeg = shutil.which("ffmpeg")
ffprobe = shutil.which("ffprobe")
out = pathlib.Path("build/bench-clips").resolve()

def make(name, count, width=1024, gop=60, gaps=None, changes=None, rotated=False, audio=False):
    clip = out / name
    truth = out / (name + ".json")
    if clip.exists() and truth.exists() and not force:
        return
    if not ffmpeg or not ffprobe:
        parser.error("Install Homebrew ffmpeg first.")
    print("Making", name, flush=True)
    height = width * 9 // 16
    source = "testsrc2" if changes is None else "color=c=gray"
    source += (("=" if changes is None else ":") + f"size={width}x{height}:rate=30")
    # The first change in the static scene moves just one white square.
    picture = "n" if changes is None else "+".join(f"gte(n,{i})" for i in changes)
    side = width // 32
    filters = []
    for i in range(16):
        bit = f"mod(floor((({picture})+53248)/{2**i}),2)"
        x = width//2 + (i%4*2-4)*side
        y = height//2 + (i//4-2)*side
        filters.append(f"drawbox={x}:{y}:{2*side}:{side}:black:fill")
        for parity in (0, 1):
            filters.append(f"drawbox={x+parity*side}:{y}:{side}:{side}:white:fill:enable='eq({bit},{parity})'")
    args = [ffmpeg, "-v", "error", "-nostdin", "-f", "lavfi", "-i", source]
    if audio:
        args += ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-c:a", "aac", "-t", str(count//16 if gaps else count//30)]
    if gaps:
        offsets = list(itertools.accumulate(gaps, initial=0))[:-1]
        table = "+".join(f"{v}*eq(mod(N,{len(gaps)}),{i})" for i,v in enumerate(offsets))
        filters += ["settb=1/1000", f"setpts='floor(N/{len(gaps)})*1000+{table}'"]
        args += ["-enc_time_base:v", "1:1000"]
    args += ["-vf", ",".join(filters), "-frames:v", str(count), "-fps_mode", "passthrough",
             "-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-g", str(gop),
             "-x264-params", "scenecut=0:bframes=3:b-adapt=0:threads=6"]
    with tempfile.TemporaryDirectory(dir=out) as folder:
        dest = pathlib.Path(folder) / name
        raw = dest.with_name("raw.mov") if rotated else dest
        subprocess.run(args + [str(raw)], check=True)
        if rotated:
            subprocess.run([ffmpeg, "-v", "error", "-nostdin", "-display_rotation", "90",
                            "-i", str(raw), "-c", "copy", str(dest)], check=True)
        data = json.loads(subprocess.check_output([ffprobe, "-v", "error", "-select_streams", "v:0",
            "-show_entries", "frame=pts_time,key_frame,pict_type:stream_side_data=rotation", "-of", "json", str(dest)]))
        frames = data["frames"]
        times = [float(f["pts_time"]) for f in frames]
        rotation = next((x["rotation"] for x in data["streams"][0].get("side_data_list", []) if "rotation" in x), 0)
        assert len(times) == count and all(a < b for a,b in zip(times, times[1:]))
        assert rotation == (90 if rotated else 0) and any(f["pict_type"] == "B" for f in frames)
        if changes is None:
            changes = list(range(1, count))
            ids = list(range(count))
        else:
            ids = [sum(i >= c for c in changes) for i in range(count)]
        keys = [t for t,f in zip(times, frames) if f["key_frame"]]
        dest.replace(clip)
        truth.write_text(json.dumps(dict(count=count, times=times, ids=ids, changes=changes,
                                         keyframes=keys, rotation=rotation)) + "\n")

make("screen-vfr.mp4", 480, gaps=[8,16,24,32,40,48,56,64,8,16,24,32,40,44,48,500], audio=True)
make("repeats.mp4", 600, width=768, changes=[90, 230, 310, 490])
make("phone-rotated.mov", 480, rotated=True)
make("bframes.mkv", 480)
make("4k-long-gop.mp4", 1800, width=3840, gop=300, audio=True)
PY
