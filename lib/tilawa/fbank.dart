// Port of tilawa `packages/tilawa-core/src/runtime/fbank.ts` (MIT, github.com/yazinsai/tilawa, @tilawa/core 2.0.1).
//
// Streaming 80-dim log-mel fbank at 16 kHz, identical to the model's training features:
// `torchaudio.compliance.kaldi.fbank(w, num_mel_bins=80, dither=0, energy_floor=1e-10, high_freq=-400)` on float
// samples in [-1, 1]: 25 ms povey window, 10 ms shift, snip_edges, per-frame DC removal, pre-emphasis 0.97.
import 'dart:math' as math;
import 'dart:typed_data';

const int kSampleRate = 16000;
const int _win = 400;
const int _hop = 160;
const int _nfft = 512;
const int kMels = 80;
const double _eps = 1.1920928955078125e-7;

double _mel(double hz) => 1127 * math.log(1 + hz / 700);

final Float64List _povey = Float64List.fromList(
  List.generate(
    _win,
    (i) =>
        math
            .pow(0.5 - 0.5 * math.cos((2 * math.pi * i) / (_win - 1)), 0.85)
            .toDouble(),
  ),
);

class _MelFilter {
  final int start;
  final Float64List weights;
  _MelFilter(this.start, this.weights);
}

List<_MelFilter> _makeMelBank(double highFrequency) {
  final lo = _mel(20);
  final hi = _mel(highFrequency);
  final step = (hi - lo) / (kMels + 1);
  return List.generate(kMels, (m) {
    final l = lo + m * step, c = lo + (m + 1) * step, r = lo + (m + 2) * step;
    final bins = <int>[];
    final weights = <double>[];
    for (int k = 0; k < _nfft / 2; k++) {
      final f = _mel((k * kSampleRate) / _nfft);
      final v = math.min((f - l) / (c - l), (r - f) / (r - c));
      if (v > 0) {
        bins.add(k);
        weights.add(v);
      }
    }
    return _MelFilter(
      bins.isEmpty ? 0 : bins[0],
      Float64List.fromList(weights),
    );
  });
}

final List<_MelFilter> _melBank = _makeMelBank(kSampleRate / 2 - 400);

final Float64List _cos = Float64List.fromList(
  List.generate(_nfft ~/ 2, (k) => math.cos((-2 * math.pi * k) / _nfft)),
);
final Float64List _sin = Float64List.fromList(
  List.generate(_nfft ~/ 2, (k) => math.sin((-2 * math.pi * k) / _nfft)),
);
final Uint16List _reversed = Uint16List.fromList(
  List.generate(_nfft, (i) {
    int r = 0;
    for (int b = 1, x = i; b < _nfft; b <<= 1, x >>= 1) {
      r = (r << 1) | (x & 1);
    }
    return r;
  }),
);

void _fft(Float64List re, Float64List im) {
  for (int i = 0; i < _nfft; i++) {
    final j = _reversed[i];
    if (i < j) {
      final tr = re[i];
      re[i] = re[j];
      re[j] = tr;
      final ti = im[i];
      im[i] = im[j];
      im[j] = ti;
    }
  }
  for (int len = 2; len <= _nfft; len <<= 1) {
    final half = len >> 1;
    final stride = _nfft ~/ len;
    for (int i = 0; i < _nfft; i += len) {
      for (int k = 0; k < half; k++) {
        final wr = _cos[k * stride];
        final wi = _sin[k * stride];
        final a = i + k;
        final b = a + half;
        final xr = re[b] * wr - im[b] * wi;
        final xi = re[b] * wi + im[b] * wr;
        re[b] = re[a] - xr;
        im[b] = im[a] - xi;
        re[a] += xr;
        im[a] += xi;
      }
    }
  }
}

class Fbank {
  Float32List _pending = Float32List(0);
  final Float64List _re = Float64List(_nfft);
  final Float64List _im = Float64List(_nfft);

  /// Accepts 16 kHz float samples in [-1, 1]; returns every newly complete frame.
  List<Float32List> push(Float32List samples) {
    final buf = Float32List(_pending.length + samples.length);
    buf.setAll(0, _pending);
    buf.setAll(_pending.length, samples);
    final re = _re, im = _im;
    final out = <Float32List>[];
    int off = 0;
    for (; off + _win <= buf.length; off += _hop) {
      re.fillRange(0, _nfft, 0);
      im.fillRange(0, _nfft, 0);
      double mean = 0;
      for (int i = 0; i < _win; i++) {
        mean += buf[off + i];
      }
      mean /= _win;
      for (int i = _win - 1; i >= 0; i--) {
        final x = buf[off + i] - mean;
        final prev = i > 0 ? buf[off + i - 1] - mean : x;
        re[i] = (x - 0.97 * prev) * _povey[i];
      }
      _fft(re, im);
      final frame = Float32List(kMels);
      for (int m = 0; m < kMels; m++) {
        final f = _melBank[m];
        double e = 0;
        for (int j = 0; j < f.weights.length; j++) {
          final k = f.start + j;
          e += f.weights[j] * (re[k] * re[k] + im[k] * im[k]);
        }
        frame[m] = math.log(math.max(e, _eps));
      }
      out.add(frame);
    }
    _pending = Float32List.sublistView(buf, off).sublist(0);
    return out;
  }
}
