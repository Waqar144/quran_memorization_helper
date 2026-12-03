// Spike: try the Tilawa model in the app. Recite (or play a WAV file) and the current word is highlighted.
// Word following only, no mistake detection.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/fifteen_line_uthmani_layout.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/sixteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/thirteen_line_indopak_layout.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/follower.dart';
import 'package:quran_memorization_helper/tilawa/listener.dart';
import 'package:quran_memorization_helper/tilawa/model_files.dart';
import 'package:quran_memorization_helper/utils/utils.dart';
import 'package:record/record.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

enum _Source { none, mic, wav }

class TilawaTestPage extends StatefulWidget {
  const TilawaTestPage({super.key});

  @override
  State<TilawaTestPage> createState() => _TilawaTestPageState();
}

class _TilawaTestPageState extends State<TilawaTestPage> {
  String _status = 'Checking files…';
  double? _downloadProgress;
  bool _ready = false;

  ModelManifest? _manifest;
  OrtSession? _session;
  Reference? _reference;

  // Where the search prefers to find the reciter: starts at the page open in the reader.
  late int _surah;
  late int _ayah; // 0-based within the surah

  _Source _source = _Source.none;
  PhonemeListener? _listener;
  WordFollower? _follower;
  WordPos? _pos;
  bool _hideWords = false;
  final StringBuffer _phonemes = StringBuffer();

  // Audio waiting to be processed. Processing runs one batch at a time.
  final List<Float32List> _pending = [];
  bool _busy = false;
  int _pendingSamples = 0;

  final AudioRecorder _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _micSub;
  int? _oddByte;
  Timer? _wavTimer;

  @override
  void initState() {
    super.initState();
    final a = _firstAyahOfVisiblePage();
    _surah = surahForAyah(a);
    _ayah = toSurahAyahOffset(_surah, a);
    _init();
  }

  /// First ayah of the page open in the reader.
  static int _firstAyahOfVisiblePage() {
    final pages = switch (Settings.instance.mushaf) {
      Mushaf.Indopak16Line => pages16Indopak,
      Mushaf.Uthmani15Line => pages15Uthmani,
      Mushaf.Indopak15Line => pages15Indopak,
      Mushaf.Indopak13Line => pages13Indopak,
    };
    final i = Settings.instance.currentReadingPage.clamp(0, pages.length - 1);
    for (final l in pages[i].lines) {
      if (l.ayahIdx >= 0) return l.ayahIdx;
    }
    return 0;
  }

  Future<void> _init() async {
    if (!await modelPresent()) {
      setState(() => _status = 'Model not downloaded yet.');
      return;
    }
    await _load();
  }

  Future<void> _download() async {
    setState(() {
      _status = 'Downloading…';
      _downloadProgress = 0;
    });
    try {
      await downloadModel((p) => setState(() => _downloadProgress = p));
    } catch (e) {
      setState(() {
        _status = 'Download failed: $e';
        _downloadProgress = null;
      });
      return;
    }
    setState(() => _downloadProgress = null);
    await _load();
  }

  Future<void> _load() async {
    try {
      setState(() => _status = 'Loading model…');
      final sw = Stopwatch()..start();
      _manifest = await ModelManifest.loadLite();
      _session = await OnnxRuntime().createSession(
        (await modelFile()).path,
        options: OrtSessionOptions(intraOpNumThreads: 2),
      );
      final modelMs = sw.elapsedMilliseconds;
      setState(() => _status = 'Loading reference…');
      _reference = await Reference.load(_manifest!.tokens, [
        for (int s = 0; s < 114; s++) toAbsoluteAyahOffset(s, 0),
      ]);
      setState(() {
        _ready = true;
        _status =
            'Ready (${_manifest!.id}; model ${modelMs}ms, total ${sw.elapsedMilliseconds}ms)';
      });
    } catch (e) {
      setState(() => _status = 'Load failed: $e');
    }
  }

  int get _startAyahAbs => toAbsoluteAyahOffset(_surah, _ayah);

  Future<void> _beginSession() async {
    await _listener?.dispose();
    _listener = await PhonemeListener.create(_manifest!, _session!);
    _follower = WordFollower(
      _reference!,
      _manifest!.tokens,
      hintAyah: _startAyahAbs,
    );
    _pos = null;
    _phonemes.clear();
    _pending.clear();
    _pendingSamples = 0;
    _oddByte = null;
    WakelockPlus.enable();
  }

  Future<void> _startMic() async {
    if (!await _recorder.hasPermission()) {
      setState(() => _status = 'No microphone permission');
      return;
    }
    await _beginSession();
    final stream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
      ),
    );
    _micSub = stream.listen(_onPcmBytes);
    setState(() => _source = _Source.mic);
  }

  void _onPcmBytes(Uint8List bytes) {
    // PCM16 little-endian; a chunk can end in the middle of a sample.
    final b = BytesBuilder(copy: false);
    if (_oddByte != null) b.addByte(_oddByte!);
    b.add(bytes);
    final all = b.takeBytes();
    final n = all.length ~/ 2;
    _oddByte = all.length.isOdd ? all.last : null;
    final data = ByteData.sublistView(all);
    final f = Float32List(n);
    for (int i = 0; i < n; i++) {
      f[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
    }
    _enqueue(f);
  }

  Future<void> _playWav() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['wav'],
    );
    final path = res?.files.single.path;
    if (path == null) return;
    final Float32List samples;
    try {
      samples = readWav16k(File(path).readAsBytesSync());
    } catch (e) {
      setState(() => _status = 'WAV: $e');
      return;
    }
    await _beginSession();
    setState(() => _source = _Source.wav);
    // Feed it in real time, 100 ms at a time, like a microphone.
    int off = 0;
    _wavTimer = Timer.periodic(const Duration(milliseconds: 100), (t) {
      final end = (off + 1600).clamp(0, samples.length);
      _enqueue(Float32List.sublistView(samples, off, end));
      off = end;
      if (off >= samples.length) {
        t.cancel();
        _wavTimer = null;
      }
    });
  }

  Future<void> _stop() async {
    _wavTimer?.cancel();
    _wavTimer = null;
    await _micSub?.cancel();
    _micSub = null;
    if (await _recorder.isRecording()) await _recorder.stop();
    WakelockPlus.disable();
    setState(() => _source = _Source.none);
  }

  void _enqueue(Float32List f) {
    _pending.add(f);
    _pendingSamples += f.length;
    _pump();
  }

  Future<void> _pump() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_pending.isNotEmpty && _listener != null) {
        final all = Float32List(_pendingSamples);
        int o = 0;
        for (final p in _pending) {
          all.setAll(o, p);
          o += p.length;
        }
        _pending.clear();
        _pendingSamples = 0;
        final ph = await _listener!.push(all);
        if (ph.isEmpty) continue;
        final tokens = _manifest!.tokens;
        for (final p in ph) {
          _phonemes.write(tokens[p.id - 1]);
        }
        // Word boundaries and `foreign` aren't in the expected phonemes.
        final ids = [
          for (final p in ph)
            if (tokens[p.id - 1] != '|' && tokens[p.id - 1] != '~') p.id,
        ];
        _follower!.push(ids);
        if (!mounted) return;
        setState(() => _pos = _follower!.current);
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Error: $e');
      await _stop();
    } finally {
      _busy = false;
    }
  }

  @override
  void dispose() {
    _wavTimer?.cancel();
    _micSub?.cancel();
    _recorder.dispose();
    _listener?.dispose();
    _session?.close();
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Tilawa test')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Text(_status),
          if (_downloadProgress != null)
            LinearProgressIndicator(value: _downloadProgress),
          if (!_ready && _downloadProgress == null && _manifest == null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _download,
                child: Text(
                  'Download model (${(kModelBytes / 1e6).toStringAsFixed(1)} MB)',
                ),
              ),
            ),
          if (_ready) ..._controls(),
          if (_ready) _debug(),
          if (_ready) const Divider(),
          if (_ready) ..._passage(),
        ],
      ),
    );
  }

  List<Widget> _controls() {
    final idle = _source == _Source.none;
    final ayahCount = surahDataForIdx(_surah).ayahCount;
    return [
      Row(
        children: [
          Expanded(
            child: DropdownButton<int>(
              isExpanded: true,
              value: _surah,
              onChanged:
                  idle ? (v) => setState(() => (_surah = v!, _ayah = 0)) : null,
              items: [
                for (int i = 0; i < 114; i++)
                  DropdownMenuItem(
                    value: i,
                    child: Text('${i + 1}. ${surahNameForIdx(i)}'),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          const Text('Near ayah'),
          const SizedBox(width: 8),
          DropdownButton<int>(
            value: _ayah,
            onChanged: idle ? (v) => setState(() => _ayah = v!) : null,
            items: [
              for (int i = 0; i < ayahCount; i++)
                DropdownMenuItem(value: i, child: Text('${i + 1}')),
            ],
          ),
        ],
      ),
      Wrap(
        spacing: 8,
        children: [
          if (idle)
            FilledButton.icon(
              onPressed: _startMic,
              icon: const Icon(Icons.mic),
              label: const Text('Recite'),
            ),
          if (idle)
            OutlinedButton.icon(
              onPressed: _playWav,
              icon: const Icon(Icons.audio_file),
              label: const Text('WAV file'),
            ),
          if (!idle)
            FilledButton.icon(
              onPressed: _stop,
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
            ),
        ],
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('Hide words (they appear as you recite)'),
        value: _hideWords,
        onChanged: (v) => setState(() => _hideWords = v!),
      ),
    ];
  }

  Widget _debug() {
    final l = _listener;
    final rtf =
        l == null || l.audioMs == 0
            ? '-'
            : (l.inference.elapsedMilliseconds / l.audioMs).toStringAsFixed(3);
    final s = _phonemes.toString();
    final tail = s.length > 80 ? s.substring(s.length - 80) : s;
    return DefaultTextStyle.merge(
      style: const TextStyle(fontSize: 12, color: Colors.grey),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'audio ${((l?.audioMs ?? 0) / 1000).toStringAsFixed(1)}s · '
            'inference RTF $rtf · '
            'match cost ${_follower?.lastCost.toStringAsFixed(2) ?? '-'}',
          ),
          Directionality(
            textDirection: TextDirection.rtl,
            child: Text(tail, maxLines: 2),
          ),
        ],
      ),
    );
  }

  List<Widget> _passage() {
    final pos = _pos;
    final widgets = <Widget>[];
    if (pos == null) {
      final searching = _source != _Source.none;
      widgets.add(
        Text(
          searching
              ? 'Searching the whole Quran… (ties go to the ayah nearest the selection above)'
              : 'Recite anywhere; the first match locks the position.',
        ),
      );
      return widgets;
    }
    final first = pos.ayah;
    if (pos.basmala) {
      final basmala = 'بِسْمِ ٱللَّهِ ٱلرَّحْمَٰنِ ٱلرَّحِيمِ'.split(' ');
      widgets.add(
        _ayahWords(
          basmala,
          'Basmala (surah ${surahForAyah(first) + 1})',
          (i) => i == pos.word ? _WordState.current : _WordState.recited,
        ),
      );
    }
    final f = _follower!;
    for (int a = first; a < first + 3 && a < 6236; a++) {
      final s = surahForAyah(a);
      final label = '${s + 1}:${toSurahAyahOffset(s, a) + 1}';
      final words =
          QuranText.instance
              .ayahText(a)
              .split('\u200c')
              .where((w) => w.isNotEmpty)
              .toList();
      widgets.add(
        _ayahWords(words, label, (i) {
          if (words[i].contains('\u06dd')) return _WordState.recited;
          final k = WordFollower.wordKey(a, i);
          if (!pos.basmala && pos.ayah == a && pos.word == i) {
            return f.hinted.contains(k)
                ? _WordState.hinted
                : _WordState.current;
          }
          if (f.hinted.contains(k)) return _WordState.hinted;
          if (f.revealed.contains(k)) return _WordState.recited;
          return _hideWords ? _WordState.hidden : _WordState.notYet;
        }),
      );
    }
    return widgets;
  }

  Widget _ayahWords(
    List<String> words,
    String label,
    _WordState Function(int) stateOf,
  ) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    TextStyle? styleFor(_WordState st) => switch (st) {
      _WordState.current => TextStyle(
        backgroundColor: theme.colorScheme.primaryContainer,
        color: theme.colorScheme.onPrimaryContainer,
      ),
      _WordState.hinted => TextStyle(
        color: Colors.red,
        backgroundColor: dark ? Colors.red.withAlpha(80) : Colors.red.shade100,
      ),
      // Transparent keeps the word's width, so the line doesn't reflow as words appear.
      _WordState.hidden => const TextStyle(color: Colors.transparent),
      _WordState.recited || _WordState.notYet => null,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.labelSmall),
          Directionality(
            textDirection: TextDirection.rtl,
            child: Text.rich(
              TextSpan(
                children: [
                  for (int i = 0; i < words.length; i++)
                    TextSpan(text: '${words[i]} ', style: styleFor(stateOf(i))),
                ],
              ),
              style: TextStyle(
                fontFamily: getQuranFont(),
                fontSize: 26,
                height: 1.8,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _WordState { notYet, hidden, recited, current, hinted }

/// Reads a PCM16 WAV file and returns its first channel at 16 kHz (linear resampling).
Float32List readWav16k(Uint8List bytes) {
  final d = ByteData.sublistView(bytes);
  String tag(int o) => String.fromCharCodes(bytes.sublist(o, o + 4));
  if (bytes.length < 12 || tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw 'not a WAV file';
  }
  int? channels, rate, bits, format;
  int o = 12;
  while (o + 8 <= bytes.length) {
    final id = tag(o);
    final size = d.getUint32(o + 4, Endian.little);
    final body = o + 8;
    if (id == 'fmt ') {
      format = d.getUint16(body, Endian.little);
      channels = d.getUint16(body + 2, Endian.little);
      rate = d.getUint32(body + 4, Endian.little);
      bits = d.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      if (format != 1 || bits != 16) {
        throw 'only PCM16 is supported (format $format, $bits bits)';
      }
      final frames = (size.clamp(0, bytes.length - body)) ~/ (2 * channels!);
      final x = Float32List(frames);
      for (int i = 0; i < frames; i++) {
        x[i] = d.getInt16(body + i * 2 * channels, Endian.little) / 32768.0;
      }
      if (rate == 16000) return x;
      final n = (frames * 16000 / rate!).floor();
      final y = Float32List(n);
      for (int i = 0; i < n; i++) {
        final t = i * rate / 16000;
        final k = t.floor();
        final f = t - k;
        y[i] = k + 1 < frames ? x[k] * (1 - f) + x[k + 1] * f : x[k];
      }
      return y;
    }
    o = body + size + (size & 1);
  }
  throw 'no data chunk';
}
