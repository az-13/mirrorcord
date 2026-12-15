"""Summarise a WT_TRACE file from wifi_stream.py: is the picture smooth, how late is it, and where do pauses
come from?   Usage: python3 trace_report.py <trace.csv>

Video is RTP payload type 100 (HEVC) or 123 (H.264, see wifi_stream.py's WT_CODEC). The phone also sends 16-byte PT 101 packets ~100 times a second on
a side stream; they are counted, not analysed. When the stream server restarts a stalled stream the phone starts a
new SSRC: each one is a "stretch", analysed on its own and then pooled.

- "capture gaps" come from the RTP timestamps: pauses the phone itself makes.
- "arrival gaps" are what the viewer gets.
- "stalls" are arrival gaps over 100 ms while the phone was capturing steadily: pauses the path made.
- "silences" are stretches over 1 s with no video at all (the phone stopped sending).
- "latency" puts each frame's capture time on the phone's clock with the RTCP sender reports, then compares it with
  the Mac's arrival time, after removing the clock difference (taken as the fastest sender report of the stretch,
  minus 1 ms). Over Wi-Fi that fastest report itself took a few ms, so Wi-Fi latency reads a few ms low.
  Latency here = capture -> encoded -> sent -> received by the Mac; decode (~6 ms) and display come on top.
"""
import sys
from collections import defaultdict

RATE = 24000  # RTP clock of the iOS 27 screen stream (checked against the sender reports)

rows = [line.strip().split(",") for line in open(sys.argv[1])]
rtp = [(float(r[0]), int(r[1]), int(r[2]), int(r[3]), int(r[4]), int(r[5]), int(r[6])) for r in rows if len(r) == 7]
srs = defaultdict(list)
for r in rows:
    if r[0] == "SR" and len(r) == 5:
        srs[int(r[4])].append((float(r[1]), float(r[2]), int(r[3])))
video = defaultdict(list)
side = 0
for a, ts, m, seq, n, pt, ssrc in rtp:
    if pt == 100 or (pt != 101 and n > 16):
        video[ssrc].append((a, ts, m, seq, n))
    else:
        side += 1
if not video:
    sys.exit("no video packets")


def q(xs, p):
    s = sorted(xs)
    return s[min(len(s) - 1, int((len(s) - 1) * p))] if s else float("nan")


cap_gaps, arr_gaps, lat, extra = [], [], [], []
stalls, moving, lost, frames_total, bytes_total = 0, 0.0, 0, 0, 0
stretches = []
for ssrc, pk in sorted(video.items(), key=lambda kv: kv[1][0][0]):
    frames = []
    base, prev = 0, None
    for a, ts, m, _, _ in pk:
        if prev is not None and ts - prev < -2**31:
            base += 2**32
        prev = ts
        if m:
            frames.append((a, (ts + base) / RATE))
    if len(frames) < 2:
        continue
    stretches.append((frames[0][0], frames[-1][0]))
    frames_total += len(frames)
    bytes_total += sum(p[4] for p in pk)
    seqs = [p[3] for p in pk]
    lost += sum(((b - a) & 0xFFFF) - 1 for a, b in zip(seqs, seqs[1:]) if 1 < ((b - a) & 0xFFFF) < 1000)
    for x, y in zip(frames, frames[1:]):
        cap_gaps.append((y[1] - x[1]) * 1000)
        arr_gaps.append((y[0] - x[0]) * 1000)
        if 0 <= y[1] - x[1] < 0.04:
            moving += min(y[0] - x[0], 1.0)
            stalls += y[0] - x[0] > 0.1
    transit = [(a - c) * 1000 for a, c in frames]
    extra += [t - min(transit) for t in transit]
    reports = srs.get(ssrc, [])
    if reports:
        offset = min((a - n) * 1000 for a, n, _ in reports) - 1.0
        for a, c in frames:
            sr = min(reports, key=lambda s: abs(s[0] - a))
            d = ((round(c * RATE) - sr[2] + 2**31) & 0xFFFFFFFF) - 2**31
            lat.append((a - (sr[1] + d / RATE)) * 1000 - offset)

first = min(p[0] for v in video.values() for p in v)
last = max(p[0] for v in video.values() for p in v)
span = last - first
stretches.sort()
covered = sum(e - s for s, e in stretches)
silences = [s2 - e1 for (_, e1), (s2, _) in zip(stretches, stretches[1:]) if s2 - e1 > 1]
print(f"{len(stretches)} video stretch(es), {frames_total} frames in {span:.1f} s; video flowing {covered / span * 100:.0f}%"
      f" of the time ({frames_total / max(covered, 0.1):.1f} fps while flowing)")
if silences:
    print(f"silences (no video for >1 s): {len(silences)}, total {sum(silences):.1f} s, longest {max(silences):.1f} s")
print(f"capture gaps:  p50 {q(cap_gaps, .5):.0f}  p95 {q(cap_gaps, .95):.0f}  max {max(cap_gaps):.0f} ms")
print(f"arrival gaps:  p50 {q(arr_gaps, .5):.0f}  p95 {q(arr_gaps, .95):.0f}  max {max(arr_gaps):.0f} ms")
print(f"stalls the path made (arrival gap >100 ms while the phone captured steadily): {stalls} in {moving:.0f} s"
      f" = {stalls / max(moving, 1):.2f}/s")
print(f"delay added on the way (vs the fastest frame of its stretch): p50 {q(extra, .5):.0f}  p95 {q(extra, .95):.0f}"
      f"  max {max(extra):.0f} ms")
print(f"video packets missing: {lost}; video {bytes_total * 8 / max(covered, 0.1) / 1e6:.2f} Mbit/s while flowing;"
      f" {side} side-stream packets")
if lat:
    print(f"LATENCY capture -> arrival at the Mac: p50 {q(lat, .5):.0f}  p90 {q(lat, .9):.0f}  p95 {q(lat, .95):.0f}"
          f"  p99 {q(lat, .99):.0f}  max {max(lat):.0f} ms")
else:
    print("no RTCP sender reports for the video: no latency figure")

# Codec check from the first bytes of the video payloads (NAL,<pt>,<byte0>,<byte1> lines): HEVC payload headers are
# two bytes with the type in bits 1-6 of byte 0 and byte 1 = 0x01 (layer 0, temporal id 1); H.264 has one byte with
# the type in bits 0-4 (FU-A = 28, STAP-A = 24).
nal = [(int(r[1]), int(r[2]), int(r[3])) for r in rows if r[0] == "NAL" and len(r) == 4]
if nal:
    hevc = sum(1 for _, b0, b1 in nal if b1 == 1 and not b0 & 0x80 and (b0 >> 1) & 0x3F in (1, 19, 20, 32, 33, 34, 39, 48, 49))
    avc = sum(1 for _, b0, _ in nal if not b0 & 0x80 and b0 & 0x1F in (1, 5, 6, 7, 8, 24, 28))
    pts = sorted({pt for pt, _, _ in nal})
    print(f"codec check on {len(nal)} payloads (PT {pts}): {hevc} look like HEVC, {avc} like H.264"
          f" -> {'HEVC' if hevc > avc else 'H.264' if avc > hevc else 'unclear'}")
