import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Redirects `getApplicationDocumentsDirectory()` to an isolated temporary
/// directory so test files never collide on disk when run concurrently.
class TempPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  final Directory dir;

  TempPathProvider._(this.dir);

  factory TempPathProvider.install(String prefix) {
    final dir = Directory.systemTemp.createTempSync(prefix);
    final provider = TempPathProvider._(dir);
    PathProviderPlatform.instance = provider;
    return provider;
  }

  @override
  Future<String?> getApplicationDocumentsPath() async => dir.path;

  void dispose() {
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  }
}
