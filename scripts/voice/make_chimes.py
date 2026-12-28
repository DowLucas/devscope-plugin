#!/usr/bin/env python3
"""Write the chimes in scripts/voice/chimes/ (/devscope:chime).

    python3 scripts/voice/make_chimes.py [OUT_DIR]

Only run to change them: the WAV files are committed. Each sound is a list of
notes (start s, frequency Hz, decay s, level, partials), summed and brought to
the same loudness, so no event is louder than another. 22 kHz, 16-bit, mono.
"""
import array
import math
import os
import sys
import wave

RATE = 22050
ATTACK = 0.004  # s; a harder start clicks
LOUDNESS = 0.16  # RMS of the loudest 50 ms
PEAK = 0.7

# Partials: (multiple of the note, level, decay relative to the note's).
SOFT = [(1, 1.0, 1.0), (2, 0.25, 0.5), (3, 0.08, 0.3)]
WOOD = [(1, 1.0, 1.0), (3.93, 0.35, 0.25), (9.2, 0.08, 0.1)]
BELL = [(0.5, 0.35, 1.3), (1, 1.0, 1.0), (1.19, 0.35, 0.8), (2.0, 0.4, 0.6), (2.74, 0.25, 0.4), (3.76, 0.12, 0.25)]
REED = [(1, 1.0, 1.0), (2, 0.45, 0.9), (3, 0.3, 0.8), (4, 0.12, 0.6)]

C4, E4, G4 = 261.63, 329.63, 392.00
C5, E5, G5, A5 = 523.25, 659.25, 783.99, 880.00
C6, D6 = 1046.50, 1174.66

SOUNDS = {
    # The defaults: told apart by shape (repeat, up, resolve, down), not only by pitch.
    "double": [(0.00, A5, 0.09, 1, SOFT), (0.15, A5, 0.14, 1, SOFT)],
    "rise": [(0.00, G5, 0.10, 0.9, SOFT), (0.13, D6, 0.20, 1, SOFT)],
    "resolve": [(0.00, C5, 0.16, 0.8, SOFT), (0.10, E5, 0.18, 0.9, SOFT), (0.20, G5, 0.20, 0.9, SOFT),
                (0.30, C6, 0.28, 1, SOFT)],
    "fall": [(0.00, G4, 0.14, 1, REED), (0.19, C4, 0.26, 1, REED)],
    # More to choose from.
    "ping": [(0.00, C6, 0.18, 1, SOFT)],
    "bell": [(0.00, E5, 0.38, 1, BELL)],
    "marimba": [(0.00, C5, 0.10, 1, WOOD), (0.11, G5, 0.10, 0.9, WOOD), (0.22, E5, 0.14, 1, WOOD)],
    "knock": [(0.00, 180, 0.035, 1, WOOD), (0.14, 180, 0.035, 1, WOOD), (0.28, 150, 0.05, 1, WOOD)],
}


def render(notes):
    # Five time constants of the longest partial (-43 dB); a short fade ends it.
    end = max(t + 5 * d * max(p[2] for p in partials) for t, _, d, _, partials in notes)
    out = [0.0] * int(min(end, 1.6) * RATE)
    for start, freq, decay, level, partials in notes:
        first = int(start * RATE)
        for mult, amp, rel in partials:
            step, tau = 2 * math.pi * freq * mult, decay * rel
            for i in range(first, len(out)):
                t = (i - first) / RATE
                if t > 5 * tau:
                    break
                out[i] += level * amp * min(1.0, t / ATTACK) * math.exp(-t / tau) * math.sin(step * t)
    fade = int(0.03 * RATE)
    for i in range(fade):
        out[-1 - i] *= i / fade
    return out


def level(samples):
    win = int(0.05 * RATE)
    loudest = max(sum(s * s for s in samples[i:i + win]) / win for i in range(0, max(1, len(samples) - win), win // 4))
    gain = min(LOUDNESS / math.sqrt(loudest), PEAK / max(abs(s) for s in samples))
    return array.array("h", (round(s * gain * 32767) for s in samples))


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "chimes")
    os.makedirs(out_dir, exist_ok=True)
    for name, notes in SOUNDS.items():
        pcm = level(render(notes))
        if sys.byteorder == "big":
            pcm.byteswap()
        with wave.open(os.path.join(out_dir, name + ".wav"), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(RATE)
            w.writeframes(pcm.tobytes())


if __name__ == "__main__":
    main()
