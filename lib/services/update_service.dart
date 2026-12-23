import 'dart:async';
import 'dart:convert';
import 'mac_update.dart';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

/// The installed app's version, read from the app itself (the build name:
/// CI passes --build-name, local builds use pubspec.yaml). A value passed at
/// build time used to default to 0.2.0 when it was missing, which made such
/// builds offer the same update forever.
Future<String> installedVersion() async {
  try {
    return (await PackageInfo.fromPlatform()).version;
  } catch (_) {
    return const String.fromEnvironment('NOTERR_APP_VERSION',
        defaultValue: '0.0.0');
  }
}

/// GitHub repository owner/name
const _repo = 'simplyzubair/noterr';

class UpdateInfo {
  const UpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.downloadUrl,
    required this.releaseUrl,
    this.digest,
  });

  final String? digest;
  final String currentVersion;
  final String latestVersion;
  final String downloadUrl; // direct asset URL
  final String releaseUrl; // GitHub release page

  bool get isNewerThan {
    try {
      final current = _parseVersion(currentVersion);
      final latest = _parseVersion(latestVersion);
      for (var i = 0; i < latest.length; i++) {
        final c = i < current.length ? current[i] : 0;
        if (latest[i] > c) return true;
        if (latest[i] < c) return false;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  static List<int> _parseVersion(String v) {
    // Drop a build suffix first: "0.4.78+178" must compare as 0.4.78, not
    // 0.4.78178.
    return v
        .split('+')
        .first
        .replaceAll(RegExp(r'[^0-9.]'), '')
        .split('.')
        .map((p) => int.tryParse(p) ?? 0)
        .toList();
  }
}

/// What happened when the user tapped "Update now".
enum UpdateOutcome {
  /// The installer is running (Windows) or showing its Install button
  /// (Android).
  started,

  /// Windows: the installer is running. It closes Noterr and starts the new
  /// version.
  installing,

  /// Android needs "Install unknown apps" switched on for Noterr first. The
  /// settings screen is open; tapping update again afterwards continues.
  needsPermission,

  /// Something failed; the release page was opened instead.
  openedInBrowser,
}

class UpdateService {
  UpdateService._();

  static const _installer = MethodChannel('noterr/updater');

  static const _apiUrl = 'https://api.github.com/repos/$_repo/releases/latest';

  /// Check for a newer version.  Returns null if up to date or on error.
  static Future<UpdateInfo?> checkForUpdate() async {
    try {
      final response = await http.get(
        Uri.parse(_apiUrl),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode != 200) return null;
      final data = jsonDecode(response.body) as Map<String, dynamic>;

      final tag = (data['tag_name'] as String? ?? '').replaceAll('v', '');
      if (tag.isEmpty) return null;

      final releaseUrl = data['html_url'] as String? ?? '';
      final assets = (data['assets'] as List? ?? const [])
          .whereType<Map>()
          .cast<Map<String, dynamic>>()
          .toList();

      final downloadUrl = _bestAssetUrl(assets) ?? releaseUrl;

      final info = UpdateInfo(
        digest: assets
            .where((asset) => asset['browser_download_url'] == downloadUrl)
            .firstOrNull?['digest'] as String?,
        currentVersion: await installedVersion(),
        latestVersion: tag,
        downloadUrl: downloadUrl,
        releaseUrl: releaseUrl,
      );

      if (!info.isNewerThan) return null;
      const localBuildTime = String.fromEnvironment('NOTERR_LOCAL_BUILD_UTC');
      if (localBuildTime.isNotEmpty) {
        final published =
            DateTime.tryParse(data['published_at'] as String? ?? '');
        if (published == null ||
            !published.isAfter(DateTime.parse(localBuildTime))) return null;
      }
      if (Platform.isMacOS) unawaited(_prefetch(info));
      return info;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _prefetch(UpdateInfo info) async {
    try {
      await MacUpdate.prepare(
          info.latestVersion, info.downloadUrl, info.digest);
    } catch (_) {
      // Retry on click when the device is online.
    }
  }

  /// Returns the best download URL for the current platform.
  static String? _bestAssetUrl(List<Map<String, dynamic>> assets) {
    if (Platform.isAndroid) {
      // Prefer arm64, fall back to universal
      final arm64 = assets.firstWhere(
        (a) => (a['name'] as String? ?? '').contains('arm64'),
        orElse: () => <String, dynamic>{},
      );
      if (arm64.isNotEmpty) {
        return arm64['browser_download_url'] as String?;
      }
      final apk = assets.firstWhere(
        (a) => (a['name'] as String? ?? '').endsWith('.apk'),
        orElse: () => <String, dynamic>{},
      );
      return apk['browser_download_url'] as String?;
    }

    if (Platform.isMacOS) {
      final dmg = assets.firstWhere(
        (a) => (a['name'] as String? ?? '').endsWith('.dmg'),
        orElse: () => <String, dynamic>{},
      );
      return dmg['browser_download_url'] as String?;
    }

    if (Platform.isWindows) {
      final exe = assets.firstWhere(
        (a) => (a['name'] as String? ?? '').endsWith('.exe'),
        orElse: () => <String, dynamic>{},
      );
      return exe['browser_download_url'] as String?;
    }

    return null;
  }

  /// Windows: downloads the installer and runs it silently. The installer
  /// closes Noterr itself before it replaces the files, and starts it again
  /// afterwards. Android: downloads the APK inside the app and
  /// hands it to the system installer, which shows a single Install button
  /// (Android never lets an app outside the Play Store update with no tap).
  static Future<UpdateOutcome> downloadAndInstallUpdate(UpdateInfo info) async {
    try {
      if (Platform.isMacOS) {
        final image = await MacUpdate.prepare(
            info.latestVersion, info.downloadUrl, info.digest);
        await MacUpdate.install(image, info.digest!, info.latestVersion);
        return UpdateOutcome.installing;
      }
      final response = await http.get(Uri.parse(info.downloadUrl));
      if (response.statusCode != 200) return await _openInBrowser(info);

      final tempDir = await getTemporaryDirectory();

      if (Platform.isWindows) {
        final filePath =
            '${tempDir.path}\\noterr_update_${info.latestVersion}.exe';
        final file = File(filePath);
        await file.writeAsBytes(response.bodyBytes);
        // No exit(0) here: ending the app from Dart while the sticky windows
        // still run crashed it ("The instruction at ... referenced memory at
        // 0x10"). Setup ends Noterr cleanly itself, and if Windows' "allow
        // changes" prompt is refused, Noterr simply keeps running.
        await Process.start(
          filePath,
          ['/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'],
          mode: ProcessStartMode.detached,
        );
        return UpdateOutcome.installing;
      }

      if (Platform.isAndroid) {
        // Must sit under cache/updates/, the folder shared in update_paths.xml.
        final dir = Directory('${tempDir.path}/updates');
        await dir.create(recursive: true);
        final file = File('${dir.path}/noterr-${info.latestVersion}.apk');
        await file.writeAsBytes(response.bodyBytes, flush: true);
        final result = await _installer.invokeMethod<String>(
          'installApk',
          {'path': file.path},
        );
        return result == 'needs_permission'
            ? UpdateOutcome.needsPermission
            : UpdateOutcome.started;
      }
    } catch (_) {
      // Fall through to the browser.
    }
    return _openInBrowser(info);
  }

  static Future<UpdateOutcome> _openInBrowser(UpdateInfo info) async {
    try {
      await launchUrl(
        Uri.parse(
            info.releaseUrl.isNotEmpty ? info.releaseUrl : info.downloadUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {}
    return UpdateOutcome.openedInBrowser;
  }
}
