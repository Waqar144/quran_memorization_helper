import 'dart:io';

import 'package:flutter/services.dart' show ByteData, rootBundle;

import 'package:path_provider/path_provider.dart';

const String kModelUrl =
    'https://tilawa.dev/v2/models/tilawa-v2-lite-c16-l128-int8/1/model.onnx';
const int kModelBytes = 24684101;

/// Where the model lives. On Linux, `~/.local/share/tilawa-spike` is used when it exists, so files
/// fetched by hand are picked up; otherwise the app support directory.
Future<Directory> tilawaDir() async {
  final home = Platform.environment['HOME'];
  if (Platform.isLinux && home != null) {
    final d = Directory('$home/.local/share/tilawa-spike');
    if (d.existsSync()) return d;
  }
  final d = Directory(
    '${(await getApplicationSupportDirectory()).path}/tilawa',
  );
  await d.create(recursive: true);
  return d;
}

Future<File> modelFile() async =>
    File('${(await tilawaDir()).path}/model.onnx');

/// Whether the model is on disk. TEMP: if it isn't, it's copied from the bundled asset when the app has one.
Future<bool> modelPresentOnDisk() async {
  final f = await modelFile();
  if (f.existsSync()) return true;
  final ByteData data;
  try {
    data = await rootBundle.load('assets/tilawa/model.onnx');
  } catch (_) {
    return false; // not bundled
  }
  final tmp = File('${f.path}.part');
  await tmp.writeAsBytes(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    flush: true,
  );
  await tmp.rename(f.path);
  return true;
}

/// Downloads the model if missing. `onProgress` gets a fraction in [0, 1].
Future<void> downloadModelFile(void Function(double) onProgress) async {
  final client = HttpClient();
  try {
    final model = await modelFile();
    if (!model.existsSync()) {
      await _download(client, kModelUrl, model, onProgress);
      final size = model.lengthSync();
      if (size != kModelBytes) {
        model.deleteSync();
        throw 'Model download is $size bytes, expected $kModelBytes';
      }
    }
  } finally {
    client.close();
  }
}

Future<void> _download(
  HttpClient client,
  String url,
  File to,
  void Function(double)? onProgress,
) async {
  final req = await client.getUrl(Uri.parse(url));
  final res = await req.close();
  if (res.statusCode != 200) throw 'GET $url: HTTP ${res.statusCode}';
  final tmp = File('${to.path}.part');
  final sink = tmp.openWrite();
  int got = 0;
  await for (final chunk in res) {
    sink.add(chunk);
    got += chunk.length;
    if (onProgress != null && res.contentLength > 0) {
      onProgress(got / res.contentLength);
    }
  }
  await sink.close();
  await tmp.rename(to.path);
}
