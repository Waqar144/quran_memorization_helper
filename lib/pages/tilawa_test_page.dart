// Spike: debug view of the recitation session (see lib/tilawa/recitation.dart). Recite or play a WAV file and the
// current word is highlighted; shows the raw phonemes, speed and match cost.
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:quran_memorization_helper/models/settings.dart';
import 'package:quran_memorization_helper/quran_data/pages.dart';
import 'package:quran_memorization_helper/quran_data/quran_text.dart';
import 'package:quran_memorization_helper/quran_data/surahs.dart';
import 'package:quran_memorization_helper/tilawa/model_files.dart';
import 'package:quran_memorization_helper/tilawa/recitation.dart';
import 'package:quran_memorization_helper/utils/utils.dart';

class TilawaTestPage extends StatefulWidget {
  const TilawaTestPage({super.key});

  @override
  State<TilawaTestPage> createState() => _TilawaTestPageState();
}

class _TilawaTestPageState extends State<TilawaTestPage> {
  final Recitation _rec = Recitation.instance;
  bool? _modelPresent;
  String? _message;

  // Where the search prefers to find the reciter: starts at the page open in the reader.
  late int _surah;
  late int _ayah; // 0-based within the surah

  @override
  void initState() {
    super.initState();
    final a =
        firstAyahOfPage(
          Settings.instance.currentReadingPage,
          Settings.instance.mushaf,
        ) ??
        0;
    _surah = surahForAyah(a);
    _ayah = toSurahAyahOffset(_surah, a);
    _rec.addListener(_onChanged);
    _rec.modelPresent().then((v) => setState(() => _modelPresent = v));
  }

  @override
  void dispose() {
    _rec.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final e = _rec.error;
    if (e != null) _message = 'Error: $e';
    setState(() {});
  }

  int get _hintAyah => toAbsoluteAyahOffset(_surah, _ayah);

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _message = null);
    try {
      await f();
    } catch (e) {
      setState(() => _message = 'Error: $e');
    }
  }

  Future<void> _download() => _run(() async {
    await _rec.downloadModel();
    _modelPresent = await _rec.modelPresent();
  });

  Future<void> _playWav() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['wav'],
    );
    final path = res?.files.single.path;
    if (path == null) return;
    await _run(() async {
      final samples = readWav16k(File(path).readAsBytesSync());
      await _rec.startSamples(samples, hintAyah: _hintAyah);
    });
  }

  @override
  Widget build(BuildContext context) {
    final status = _rec.status;
    return Scaffold(
      appBar: AppBar(title: const Text('Tilawa test')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Text(
            'Status: ${status.name}'
            '${_rec.loadInfo != null ? ' (${_rec.loadInfo})' : ''}',
          ),
          if (_message != null)
            Text(_message!, style: const TextStyle(color: Colors.red)),
          if (_rec.downloadProgress != null)
            LinearProgressIndicator(value: _rec.downloadProgress),
          if (_modelPresent == false && status == RecitationStatus.idle)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _download,
                child: Text(
                  'Download model (${(kModelBytes / 1e6).toStringAsFixed(1)} MB)',
                ),
              ),
            ),
          if (_modelPresent == true) ..._controls(),
          if (_modelPresent == true) _debug(),
          if (_modelPresent == true) const Divider(),
          if (_modelPresent == true) ..._passage(),
        ],
      ),
    );
  }

  List<Widget> _controls() {
    final idle = _rec.status == RecitationStatus.idle;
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
              onPressed: () => _run(() => _rec.startMic(hintAyah: _hintAyah)),
              icon: const Icon(Icons.mic),
              label: const Text('Recite'),
            ),
          if (idle)
            OutlinedButton.icon(
              onPressed: _playWav,
              icon: const Icon(Icons.audio_file),
              label: const Text('WAV file'),
            ),
          if (_rec.active)
            FilledButton.icon(
              onPressed: _rec.stop,
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
            ),
        ],
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('Hide words (they appear as you recite)'),
        value: _rec.hideWords,
        onChanged: (v) => _rec.hideWords = v!,
      ),
    ];
  }

  Widget _debug() {
    return ValueListenableBuilder<int>(
      valueListenable: _rec.debugTick,
      builder: (context, _, _) {
        final l = _rec.listener;
        final rtf =
            l == null || l.audioMs == 0
                ? '-'
                : (l.inference.elapsedMilliseconds / l.audioMs).toStringAsFixed(
                  3,
                );
        final s = _rec.phonemes.toString();
        final tail = s.length > 80 ? s.substring(s.length - 80) : s;
        return DefaultTextStyle.merge(
          style: const TextStyle(fontSize: 12, color: Colors.grey),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'audio ${((l?.audioMs ?? 0) / 1000).toStringAsFixed(1)}s · '
                'inference RTF $rtf · '
                'match cost ${_rec.follower?.lastCost.toStringAsFixed(2) ?? '-'}',
              ),
              Directionality(
                textDirection: TextDirection.rtl,
                child: Text(tail, maxLines: 2),
              ),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _passage() {
    final pos = _rec.position;
    if (pos == null) {
      return [
        Text(
          _rec.active
              ? 'Searching the whole Quran… (ties go to the ayah nearest the selection above)'
              : 'Recite anywhere; the first match locks the position.',
        ),
      ];
    }
    final widgets = <Widget>[];
    if (pos.basmala) {
      final basmala = 'بِسْمِ ٱللَّهِ ٱلرَّحْمَٰنِ ٱلرَّحِيمِ'.split(' ');
      widgets.add(
        _ayahWords(
          basmala,
          'Basmala (surah ${surahForAyah(pos.ayah) + 1})',
          (i) => i == pos.word ? WordDisplay.current : WordDisplay.normal,
        ),
      );
    }
    for (int a = pos.ayah; a < pos.ayah + 3 && a < 6236; a++) {
      final s = surahForAyah(a);
      final words =
          QuranText.instance
              .ayahText(a)
              .split('‌')
              .where((w) => w.isNotEmpty)
              .toList();
      widgets.add(
        _ayahWords(
          words,
          '${s + 1}:${toSurahAyahOffset(s, a) + 1}',
          (i) =>
              words[i].contains('۝')
                  ? WordDisplay.normal
                  : _rec.wordDisplay(a, i),
        ),
      );
    }
    return widgets;
  }

  Widget _ayahWords(
    List<String> words,
    String label,
    WordDisplay Function(int) displayOf,
  ) {
    final theme = Theme.of(context);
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
                    TextSpan(
                      text: '${words[i]} ',
                      style: recitationWordStyle(displayOf(i), theme),
                    ),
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
