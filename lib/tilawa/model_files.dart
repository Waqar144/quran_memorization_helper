import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

const String kModelAsset = 'assets/tilawa/model.onnx';
const int kModelBytes = 24684101;

/// Where the extracted ONNX model lives on disk.
/// On Linux, `~/.local/share/tilawa-spike` is reused when present so dev runs
/// don't duplicate the file; otherwise the app support directory is used.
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

/// Ensures the bundled ONNX model is extracted to disk so ONNX Runtime can load
/// it by path. Copies atomically once on first use (or if size / manifest id
/// mismatches).
Future<File> ensureModelFile({String? manifestId}) async {
  final f = await modelFile();
  final stampFile = File('${f.path}.stamp');
  final expectedStamp = '${manifestId ?? ''}:$kModelBytes';
  if (f.existsSync() && f.lengthSync() == kModelBytes) {
    if (manifestId == null ||
        (stampFile.existsSync() &&
            stampFile.readAsStringSync() == expectedStamp)) {
      return f;
    }
  }
  final data = await rootBundle.load(kModelAsset);
  final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  final tmp = File('${f.path}.part');
  await tmp.writeAsBytes(bytes, flush: true);
  await tmp.rename(f.path);
  await stampFile.writeAsString(expectedStamp, flush: true);
  return f;
}
