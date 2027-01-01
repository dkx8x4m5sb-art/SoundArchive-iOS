"""Build Resources/KEMAR.bin from MIT diffuse.zip. Requires Python 3 and NumPy.
Usage: python3 Tools/build_hrtf.py /path/to/diffuse.zip

The bank is shared by the real-time player and the WAV exporter. Rebuilding
is unnecessary for normal iOS builds. No network access is used.
"""
import argparse
import io
from pathlib import Path
import re
import wave
import zipfile
import numpy as np

RATE = 44100
N = 2048
TAPS = 128
GRID = np.arange(0, 181, 5)
ELEVATIONS = np.arange(-40, 91, 10)
FREQ = np.fft.rfftfreq(N, 1 / RATE)
LOW = (FREQ >= 200) & (FREQ <= 1500)


def read(z):
    result = {}
    for name in z.namelist():
        match = re.search(r"/H(-?\d+)e(\d+)a\.wav$", name)
        if not match:
            continue
        el, az = map(int, match.groups())
        with wave.open(io.BytesIO(z.read(name))) as file:
            assert (file.getframerate(), file.getnchannels(), file.getsampwidth()) == (RATE, 2, 2)
            samples = np.frombuffer(file.readframes(file.getnframes()), "<i2").reshape(-1, 2).T
            assert samples.shape == (2, TAPS)
            result[el, az] = samples.astype(np.float64) / 32768
    assert len(result) == 368, len(result)
    return result


def min_phase(magnitude):
    """Real cepstrum and causal lifter. Input shape (..., frequency)."""
    c = np.fft.irfft(np.log(np.maximum(magnitude, 1e-4)), n=N)
    c[..., 1:N//2] *= 2
    c[..., N//2+1:] = 0
    return np.fft.irfft(np.exp(np.fft.rfft(c)), n=N)


def lag(h):
    """Least-squares low-band interaural phase delay, in 44.1 kHz samples."""
    phase = np.unwrap(np.angle(h[:, 0] * h[:, 1].conj()), axis=-1)
    w = 2 * np.pi * FREQ[LOW] / RATE
    return -(phase[:, LOW] * w).sum(axis=1) / (w @ w)


def build(original):
    # A common, limited bass correction retains each ear's relative gain.
    # The short diffuse-field responses fall off together below 250 Hz.
    ref = np.abs(np.fft.rfft(original[0, 0][0], N))
    blend = np.clip((320 - FREQ) / 100, 0, 1)
    compensation = np.clip(0.95 / np.maximum(ref, 1e-4), 1, 2.85) ** blend
    filters, delays = [], []
    for elevation in ELEVATIONS:
        angles = sorted(az for el, az in original if el == elevation)
        raw = np.array([original[elevation, az] for az in angles])
        spectrum = np.fft.rfft(raw, N)
        mag = np.abs(spectrum) * compensation
        # At +50 degrees the last measurement is 176 degrees. Mirror about
        # the median plane so flipping ears at 180 cannot cause a jump.
        if angles[-1] != 180:
            mag = np.concatenate((mag, mag[-1:].mean(axis=1, keepdims=True).repeat(2, axis=1)))
            itd = np.append(lag(spectrum), 0.0)
            angles = [*angles, 180]
        else:
            itd = lag(spectrum)
        # Interpolate the nonuniform MIT elevation rings in log magnitude.
        position = np.interp(GRID, angles, np.arange(len(angles)))
        lo = position.astype(int)
        hi = np.minimum(lo + 1, len(angles)-1)
        t = (position - lo)[:, None, None]
        log_mag = np.log(np.maximum(mag, 1e-4))
        target = np.exp(log_mag[lo] * (1-t) + log_mag[hi] * t)
        target[[0, -1]] = target[[0, -1]].mean(axis=1, keepdims=True)
        kernels = min_phase(target)[..., :TAPS-8].copy()
        kernels[..., -18:] *= np.cos(np.linspace(0, np.pi/2, 18)) ** 2
        # Leave room for sinc interpolation during sample-rate conversion.
        kernels = np.pad(kernels, ((0, 0), (0, 0), (8, 0)))
        remaining = np.interp(GRID, angles, itd) - lag(np.fft.rfft(kernels, N))
        remaining[[0, -1]] = 0
        filters.append(kernels)
        delays.append(remaining)
    filters = np.asarray(filters)
    delays = np.asarray(delays)
    assert np.max(np.abs(filters)) < 2
    assert np.max(np.abs(delays)) < 36
    assert np.min(delays) > -0.5
    assert np.max(np.abs(delays[-1])) < 0.001
    print("Kernel peak %.3f, interaural delay %.1f...%.1f samples" %
          (np.abs(filters).max(), delays.min(), delays.max()))
    return np.rint(filters * 16384).astype("<i2"), np.rint(delays * 256).astype("<i2")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[1] / "Resources/KEMAR.bin")
    args = parser.parse_args()
    with zipfile.ZipFile(args.source) as archive:
        ir, lag_table = build(read(archive))
    args.output.write_bytes(b"SAHRIR02" + ir.tobytes() + lag_table.tobytes())
