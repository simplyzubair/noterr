import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/note.dart';
import 'vault_crypto.dart';

class LocalVaultSnapshot {
  const LocalVaultSnapshot({
    required this.notes,
    required this.lastPulledAt,
  });

  final List<Note> notes;
  final DateTime? lastPulledAt;
}

class LocalVault {
  LocalVault({
    FlutterSecureStorage? secureStorage,
    String profile = '',
  })  : _secureStorage = secureStorage ??
            const FlutterSecureStorage(
              mOptions: MacOsOptions(usesDataProtectionKeychain: false),
            ),
        _profile = _cleanProfile(profile);

  static const _deviceIdKey = 'noterr_device_id';
  static const _saltKey = 'noterr_local_salt';
  static const _cachedVaultSaltKey = 'noterr_cached_vault_salt';
  static const _savedPassphraseKey = 'noterr_saved_passphrase';
  static const _fileName = 'noterr_vault.json';
  static const _uuid = Uuid();

  final FlutterSecureStorage _secureStorage;
  final String _profile;

  static String _cleanProfile(String profile) {
    final cleaned = profile.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return cleaned.isEmpty ? '' : cleaned;
  }

  String get _keySuffix => _profile.isEmpty ? '' : '_$_profile';

  Future<String> getOrCreateDeviceId() async {
    final existing = await _secureStorage.read(key: '$_deviceIdKey$_keySuffix');
    if (existing != null && existing.isNotEmpty) return existing;
    final next = _uuid.v4();
    await _secureStorage.write(key: '$_deviceIdKey$_keySuffix', value: next);
    return next;
  }

  Future<String> getOrCreateLocalSalt() async {
    final existing = await _secureStorage.read(key: '$_saltKey$_keySuffix');
    if (existing != null && existing.isNotEmpty) return existing;
    final next = VaultCrypto.randomSalt();
    await _secureStorage.write(key: '$_saltKey$_keySuffix', value: next);
    return next;
  }

  Future<String?> readCachedVaultSalt() {
    return _secureStorage.read(key: '$_cachedVaultSaltKey$_keySuffix');
  }

  Future<void> saveCachedVaultSalt(String salt) {
    return _secureStorage.write(
      key: '$_cachedVaultSaltKey$_keySuffix',
      value: salt,
    );
  }

  Future<String?> readSavedPassphrase() {
    return _secureStorage.read(key: '$_savedPassphraseKey$_keySuffix');
  }

  Future<bool> hasSavedPassphrase() async {
    final v = await _secureStorage.read(key: '$_savedPassphraseKey$_keySuffix');
    return v != null && v.trim().isNotEmpty;
  }

  Future<void> savePassphrase(String passphrase) {
    return _secureStorage.write(
      key: '$_savedPassphraseKey$_keySuffix',
      value: passphrase,
    );
  }

  Future<void> clearSavedPassphrase() {
    return _secureStorage.delete(key: '$_savedPassphraseKey$_keySuffix');
  }

  Future<File> _vaultFile() async {
    final dir = await getApplicationSupportDirectory();
    final name = _profile.isEmpty ? _fileName : 'noterr_vault_$_profile.json';
    return File('${dir.path}${Platform.pathSeparator}$name');
  }

  Future<void> backUpVault({String suffix = 'backup'}) async {
    final file = await _vaultFile();
    if (!await file.exists()) return;
    final backup = File('${file.path}.$suffix');
    if (await backup.exists()) return;
    await file.copy(backup.path);
  }

  /// Whether this device already has a saved (non-empty) vault.
  Future<bool> hasVault() async {
    final file = await _vaultFile();
    return await file.exists() && (await file.length()) > 0;
  }

  Future<LocalVaultSnapshot> load(SecretKey key) async {
    final file = await _vaultFile();
    if (!await file.exists()) {
      return const LocalVaultSnapshot(notes: [], lastPulledAt: null);
    }

    final encoded = await file.readAsString();
    if (encoded.trim().isEmpty) {
      return const LocalVaultSnapshot(notes: [], lastPulledAt: null);
    }

    final raw = jsonDecode(encoded) as Map<String, dynamic>;
    final payload = EncryptedPayload.fromJson(
      Map<String, dynamic>.from(raw['payload'] as Map),
    );
    final json = await VaultCrypto.decryptJson(payload, key);
    final notes = ((json['notes'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => Note.fromJson(Map<String, dynamic>.from(item)))
        .toList();
    final lastPulledAt = json['lastPulledAt'] == null
        ? null
        : DateTime.tryParse(json['lastPulledAt'] as String)?.toUtc();

    return LocalVaultSnapshot(notes: notes, lastPulledAt: lastPulledAt);
  }

  Future<void> _lastSave = Future.value();

  /// Saves run one after another, in the order they were asked for. Two
  /// writing the file at once could mix their contents.
  Future<void> save(
    List<Note> notes,
    SecretKey key, {
    DateTime? lastPulledAt,
  }) {
    // Taken now: the caller's list may change (or be emptied by a lock)
    // before this save gets its turn.
    final content = {
      'notes': notes.map((note) => note.toJson()).toList(),
      'lastPulledAt': lastPulledAt?.toIso8601String(),
    };
    return _lastSave =
        _lastSave.catchError((Object _) {}).then((_) => _write(content, key));
  }

  Future<void> _write(Map<String, dynamic> content, SecretKey key) async {
    final file = await _vaultFile();
    await file.parent.create(recursive: true);
    final payload = await VaultCrypto.encryptJson(content, key);
    await file.writeAsString(jsonEncode({'payload': payload.toJson()}),
        flush: true);
  }
}
