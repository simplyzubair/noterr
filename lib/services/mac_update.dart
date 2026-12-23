import 'dart:io';
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class MacUpdate {
  static Future<File>? _download;
  static String? _digest;

  static Future<File> prepare(
      String version, String url, String? digest) async {
    if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version) ||
        url !=
            'https://github.com/simplyzubair/noterr/releases/download/v$version/Noterr-v$version.dmg' ||
        digest == null ||
        !RegExp(r'^sha256:[a-f0-9]{64}$').hasMatch(digest)) {
      throw const FormatException('Missing verified Mac release');
    }
    if (_digest != digest || _download == null) {
      _digest = digest;
      _download = _fetch(url, digest);
    }
    try {
      return await _download!;
    } catch (_) {
      if (_digest == digest) _download = null;
      rethrow;
    }
  }

  static Future<bool> _matches(File file, String digest) async {
    final hash = await Sha256().hash(await file.readAsBytes());
    final hex =
        hash.bytes.map((n) => n.toRadixString(16).padLeft(2, '0')).join();
    return 'sha256:$hex' == digest;
  }

  static Future<File> _fetch(String url, String digest) async {
    final cache = await getTemporaryDirectory();
    final file = File('${cache.path}/noterr-${digest.substring(7)}.dmg');
    if (await file.exists() && await _matches(file, digest)) return file;
    final response =
        await http.get(Uri.parse(url)).timeout(const Duration(minutes: 3));
    if (response.statusCode != 200)
      throw const HttpException('Update unavailable');
    await file.writeAsBytes(response.bodyBytes, flush: true);
    if (!await _matches(file, digest))
      throw const FormatException('Invalid update');
    return file;
  }

  static Future<String> _run(String command, List<String> arguments) async {
    final result = await Process.run(command, arguments);
    if (result.exitCode != 0) throw ProcessException(command, arguments);
    return result.stdout.toString().trim();
  }

  static Future<void> install(File image, String digest, String version) async {
    if (!await _matches(image, digest))
      throw const FormatException('Invalid update');
    final app = File(Platform.resolvedExecutable).parent.parent.parent;
    if (!app.path.endsWith('.app') || app.path.startsWith('/Volumes/'))
      throw const FileSystemException();
    final mount = await Directory.systemTemp.createTemp('noterr-mount-');
    final staging = await app.parent.createTemp('.noterr-stage-');
    final candidate = '${staging.path}/Noterr.app';
    await _run('/usr/bin/hdiutil', [
      'attach',
      '-readonly',
      '-nobrowse',
      '-mountpoint',
      mount.path,
      image.path
    ]);
    try {
      await _run('/usr/bin/ditto', ['${mount.path}/Noterr.app', candidate]);
    } finally {
      await _run('/usr/bin/hdiutil', ['detach', mount.path]);
    }
    await _run(
        '/usr/bin/codesign', ['--verify', '--deep', '--strict', candidate]);
    Future<String> field(String name) => _run('/usr/bin/plutil',
        ['-extract', name, 'raw', '${candidate}/Contents/Info.plist']);
    if (await field('CFBundleIdentifier') != 'com.example.noterr' ||
        await field('CFBundleShortVersionString') != version)
      throw const FormatException('Unexpected Mac app');
    final backup =
        '${app.path}.before-$version-${DateTime.now().millisecondsSinceEpoch}.app';
    await app.rename(backup);
    try {
      await Directory(candidate).rename(app.path);
      await Process.start(
          '/bin/sh',
          [
            '-c',
            r'''
        while kill -0 "$1" 2>/dev/null; do sleep 1; done
        /usr/bin/open "$2"
      ''',
            'noterr-update',
            '$pid',
            app.path
          ],
          mode: ProcessStartMode.detached);
    } catch (_) {
      if (await app.exists()) await app.rename(candidate);
      await Directory(backup).rename(app.path);
      rethrow;
    }
  }
}
