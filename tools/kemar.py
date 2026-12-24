#!/usr/bin/env python3
"""Makes src/sound/ears.bin, which s_headphones filters sounds with, from the
measurements of a dummy head's ears by Bill Gardner and Keith Martin of the MIT
Media Lab ("HRTF Measurements of a KEMAR Dummy-Head Microphone", 1994; free for
any use provided the authors are cited):

    https://sound.media.mit.edu/resources/KEMAR/diffuse.zip
    (sha256 a48e73137390626ef1e45d1de6a4d98530c6aa570e71b40f7c4442241ed5fa22)

    python3 tools/kemar.py <the unpacked zip> src/sound/ears.bin

The table: for each height from 40 degrees below to right above (every 10), each
direction from ahead over the right to behind (every 5), and the left and the
right ear: when the sound arrives (1/256 of a sample at 44.1 kHz, after the
earliest there is) and TAPS samples of what the ear hears from there on; 16 bits
each, little endian.  A sound from the left is one from the right with the ears
exchanged, as the measurements have it too.
"""
import glob, os, re, sys, wave
import numpy as np

TAPS, LEAD, FINE, SIZE = 64, 4, 16, 1024
HEIGHTS, SIDES = range(-40, 91, 10), range(0, 181, 5)


def arrival(h):
    """When the sound arrives, in samples: where it reaches a fifth of its peak"""
    fine = np.abs(np.fft.irfft(np.fft.rfft(h, SIZE), SIZE * FINE)) * FINE
    fine = fine[: len(h) * FINE]
    i = int(np.argmax(0.2 * fine.max() <= fine))
    return i / FINE


def moved(h, by):
    """h, later by this many samples"""
    f = np.fft.rfft(h, SIZE)
    return np.fft.irfft(f * np.exp(-2j * np.pi * np.arange(len(f)) * by / SIZE), SIZE)


def main(source, target):
    found = {}
    for path in glob.glob(os.path.join(source, "**", "H*.wav"), recursive=True):
        height, side = map(int, re.match(r"H(-?\d+)e(\d+)a", os.path.basename(path)).groups())
        with wave.open(path) as w:
            assert (w.getnchannels(), w.getsampwidth(), w.getframerate()) == (2, 2, 44100)
            both = np.frombuffer(w.readframes(w.getnframes()), "<i2").reshape(-1, 2) / 32768
        at = [arrival(both[:, e]) for e in (0, 1)]
        found.setdefault(height, {})[side] = (at, [moved(both[:, e], LEAD - at[e])[:TAPS] for e in (0, 1)])
    assert sorted(found) == list(HEIGHTS), "not the measurements"

    # every 5 degrees, between the two measured next to it
    times, heard = np.zeros((len(HEIGHTS), len(SIDES), 2)), np.zeros((len(HEIGHTS), len(SIDES), 2, TAPS))
    for i, height in enumerate(HEIGHTS):
        have = sorted(found[height])
        for j, side in enumerate(SIDES):
            below = max([a for a in have if a <= side], default=have[0])
            above = min([a for a in have if side <= a], default=have[-1])
            t = (side - below) / (above - below) if below < above else 0
            for a, part in ((below, 1 - t), (above, t)):
                times[i, j] += part * np.array(found[height][a][0])
                heard[i, j] += part * np.array(found[height][a][1])

    fade = np.ones(TAPS)
    fade[-16:] = 0.5 + 0.5 * np.cos(np.pi * (np.arange(16) + 0.5) / 16)
    heard *= fade
    # over all directions an ear hears a sound as loud as it is
    weight = np.cos(np.radians(np.array(HEIGHTS)))[:, None, None] + 1e-3
    heard /= np.sqrt(((heard**2).sum(-1) * weight).sum() / (weight * np.ones(times.shape)).sum())
    times -= times.min()
    scaled = np.round(heard * 8192)
    assert np.abs(scaled).max() < 32768
    with open(target, "wb") as out:
        for i in range(len(HEIGHTS)):
            for j in range(len(SIDES)):
                for e in (0, 1):
                    out.write(np.round(times[i, j, e] * 256).astype("<i2").tobytes() + scaled[i, j, e].astype("<i2").tobytes())


if __name__ == "__main__":
    main(*sys.argv[1:])
