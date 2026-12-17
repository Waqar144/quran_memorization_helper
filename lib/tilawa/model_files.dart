import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

const String kModelAsset = 'assets/tilawa/model.onnx';
const int kModelBytes = 24869045;

const String kVerifierAsset = 'assets/tilawa/word-microscope.onnx';
const int kVerifierBytes = 2293351;
const String kVerifierId = 'tilawa-v5-word-microscope-int8-1';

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

Future<File> optimizedModelFile() async =>
    File('${(await tilawaDir()).path}/model.ort');

Future<File> verifierModelFile() async =>
    File('${(await tilawaDir()).path}/word-microscope.onnx');

Future<File> optimizedVerifierFile() async =>
    File('${(await tilawaDir()).path}/word-microscope.ort');

String _expectedStamp(String? manifestId) => '${manifestId ?? ''}:$kModelBytes';
String _expectedVerifierStamp() => '$kVerifierId:$kVerifierBytes';

/// Ensures the bundled ONNX model is extracted to disk so ONNX Runtime can load
/// it by path. Copies atomically once on first use (or if size / manifest id
/// mismatches).
Future<File> ensureModelFile({String? manifestId}) async {
  final f = await modelFile();
  final stampFile = File('${f.path}.stamp');
  final expectedStamp = _expectedStamp(manifestId);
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

/// Resolves whether to load a previously device-optimized `model.ort` cache or
/// extract `model.onnx` and generate `model.ort` on first launch.
Future<({String loadPath, String? saveOrtPath, File? cleanupOnnxFile})>
resolveModelLoadPlan({required String manifestId}) async {
  final dir = await tilawaDir();
  final ortFile = File('${dir.path}/model.ort');
  final ortStamp = File('${ortFile.path}.stamp');
  final expected = _expectedStamp(manifestId);

  if (ortFile.existsSync() &&
      ortFile.lengthSync() > 0 &&
      ortStamp.existsSync() &&
      ortStamp.readAsStringSync() == expected) {
    return (loadPath: ortFile.path, saveOrtPath: null, cleanupOnnxFile: null);
  }

  final onnxFile = await ensureModelFile(manifestId: manifestId);
  // Don't delete a shared Linux dev model in ~/.local/share/tilawa-spike.
  final home = Platform.environment['HOME'];
  final isLinuxDevShared =
      Platform.isLinux &&
      home != null &&
      dir.path == '$home/.local/share/tilawa-spike';
  return (
    loadPath: onnxFile.path,
    saveOrtPath: ortFile.path,
    cleanupOnnxFile: isLinuxDevShared ? null : onnxFile,
  );
}

/// Writes the `.ort` validity stamp after ORT successfully saves `model.ort`,
/// and removes the temporary extracted `model.onnx` so only one copy remains.
Future<void> markOptimizedModelReady({
  required String manifestId,
  File? cleanupOnnxFile,
}) async {
  final ortFile = await optimizedModelFile();
  if (!ortFile.existsSync() || ortFile.lengthSync() == 0) return;
  final ortStamp = File('${ortFile.path}.stamp');
  await ortStamp.writeAsString(_expectedStamp(manifestId), flush: true);
  if (cleanupOnnxFile != null) {
    try {
      if (cleanupOnnxFile.existsSync()) await cleanupOnnxFile.delete();
      final onnxStamp = File('${cleanupOnnxFile.path}.stamp');
      if (onnxStamp.existsSync()) await onnxStamp.delete();
    } catch (_) {
      // Best-effort cleanup; ignore filesystem races.
    }
  }
}

/// Removes a cached `model.ort` (e.g. if an ORT upgrade makes it incompatible).
Future<void> clearOptimizedModelCache() async {
  final ortFile = await optimizedModelFile();
  for (final f in [
    ortFile,
    File('${ortFile.path}.stamp'),
    File('${ortFile.path}.part'),
  ]) {
    try {
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  }
}

/// Ensures the bundled word-microscope ONNX model is extracted to disk.
Future<File> ensureVerifierFile() async {
  final f = await verifierModelFile();
  final stampFile = File('${f.path}.stamp');
  final expectedStamp = _expectedVerifierStamp();
  if (f.existsSync() &&
      f.lengthSync() == kVerifierBytes &&
      stampFile.existsSync() &&
      stampFile.readAsStringSync() == expectedStamp) {
    return f;
  }
  final data = await rootBundle.load(kVerifierAsset);
  final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  final tmp = File('${f.path}.part');
  await tmp.writeAsBytes(bytes, flush: true);
  await tmp.rename(f.path);
  await stampFile.writeAsString(expectedStamp, flush: true);
  return f;
}

/// Resolves whether to load a cached device-optimized `word-microscope.ort`
/// or extract `word-microscope.onnx` and optimize it on first use.
Future<({String loadPath, String? saveOrtPath, File? cleanupOnnxFile})>
resolveVerifierLoadPlan() async {
  final dir = await tilawaDir();
  final ortFile = File('${dir.path}/word-microscope.ort');
  final ortStamp = File('${ortFile.path}.stamp');
  final expected = _expectedVerifierStamp();

  if (ortFile.existsSync() &&
      ortFile.lengthSync() > 0 &&
      ortStamp.existsSync() &&
      ortStamp.readAsStringSync() == expected) {
    return (loadPath: ortFile.path, saveOrtPath: null, cleanupOnnxFile: null);
  }

  final onnxFile = await ensureVerifierFile();
  final home = Platform.environment['HOME'];
  final isLinuxDevShared =
      Platform.isLinux &&
      home != null &&
      dir.path == '$home/.local/share/tilawa-spike';
  return (
    loadPath: onnxFile.path,
    saveOrtPath: ortFile.path,
    cleanupOnnxFile: isLinuxDevShared ? null : onnxFile,
  );
}

/// Writes the `.ort` validity stamp after ORT saves `word-microscope.ort`.
Future<void> markOptimizedVerifierReady({File? cleanupOnnxFile}) async {
  final ortFile = await optimizedVerifierFile();
  if (!ortFile.existsSync() || ortFile.lengthSync() == 0) return;
  final ortStamp = File('${ortFile.path}.stamp');
  await ortStamp.writeAsString(_expectedVerifierStamp(), flush: true);
  if (cleanupOnnxFile != null) {
    try {
      if (cleanupOnnxFile.existsSync()) await cleanupOnnxFile.delete();
      final onnxStamp = File('${cleanupOnnxFile.path}.stamp');
      if (onnxStamp.existsSync()) await onnxStamp.delete();
    } catch (_) {}
  }
}

/// Removes cached `word-microscope.ort` if a load from cache fails.
Future<void> clearOptimizedVerifierCache() async {
  final ortFile = await optimizedVerifierFile();
  for (final f in [
    ortFile,
    File('${ortFile.path}.stamp'),
    File('${ortFile.path}.part'),
  ]) {
    try {
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  }
}
