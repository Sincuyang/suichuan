import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'crypto_service.dart';
import 'models.dart';

class PersistentStore extends ChangeNotifier {
  PersistentStore(this.crypto, {this.keyPrefix = 'suichuan'});

  final CryptoService crypto;
  final String keyPrefix;

  late SharedPreferences _preferences;
  late DeviceIdentity identity;
  final List<TrustedPeer> _peers = [];
  final List<TransferRecord> _history = [];
  String? _defaultPeerId;
  bool _autoSendDefault = false;
  int _poolRetentionDays = 7;
  String _relayAuthKey = '';
  String _relayUrl = '';
  bool _loaded = false;

  bool get loaded => _loaded;
  List<TrustedPeer> get peers => List.unmodifiable(_peers);
  List<TransferRecord> get history => List.unmodifiable(_history);
  String? get defaultPeerId => _defaultPeerId;
  bool get autoSendDefault => _autoSendDefault;
  int get poolRetentionDays => _poolRetentionDays;
  String get relayAuthKey => _relayAuthKey;
  String get relayUrl => _relayUrl;

  String _key(String suffix) => '$keyPrefix.$suffix';

  Future<void> load() async {
    _preferences = await SharedPreferences.getInstance();
    final identityJson = _preferences.getString(_key('identity'));
    if (identityJson == null) {
      identity = DeviceIdentity(
        id: crypto.randomHex(16),
        name: _defaultDeviceName(),
        platform: currentPlatform(),
        publicKey: '',
      );
      await _persistIdentity();
    } else {
      identity = DeviceIdentity.fromJson(
        jsonDecode(identityJson) as Map<String, dynamic>,
      );
    }

    _peers
      ..clear()
      ..addAll(
        _decodeList(_preferences.getString(_key('peers')))
            .map(TrustedPeer.fromJson),
      );
    _history
      ..clear()
      ..addAll(
        _decodeList(_preferences.getString(_key('history')))
            .map(TransferRecord.fromJson),
      );

    var interrupted = false;
    for (var index = 0; index < _history.length; index++) {
      final item = _history[index];
      if (item.isActive) {
        _history[index] = item.copyWith(
          status: TransferStatus.failed,
          error: '应用已退出，传输中断',
        );
        interrupted = true;
      }
    }

    _defaultPeerId = _preferences.getString(_key('defaultPeer'));
    if (_defaultPeerId != null && peerById(_defaultPeerId!) == null) {
      _defaultPeerId = null;
    }
    _autoSendDefault =
        _preferences.getBool(_key('autoSendDefault')) ?? false;
    _poolRetentionDays =
        _preferences.getInt(_key('poolRetentionDays')) ?? 7;
    _relayAuthKey = _preferences.getString(_key('relayAuthKey')) ?? '';
    if (_relayAuthKey.isEmpty) {
      _relayAuthKey = base64.encode(crypto.randomBytes(32));
      await _preferences.setString(_key('relayAuthKey'), _relayAuthKey);
    }
    _relayUrl =
        _preferences.getString(_key('relayUrl')) ??
        const String.fromEnvironment(
          'SUICHUAN_RELAY_URL',
          defaultValue: '',
        );
    _loaded = true;
    if (interrupted) await _persistHistory();
    notifyListeners();
  }

  String _defaultDeviceName() {
    if (Platform.isAndroid) return 'Android 设备';
    if (Platform.isWindows) return 'Windows 电脑';
    if (Platform.isMacOS) return 'Mac';
    if (Platform.isLinux) return 'Linux 电脑';
    if (Platform.isIOS) return 'iPhone / iPad';
    return '随传设备';
  }

  List<Map<String, dynamic>> _decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final value = jsonDecode(raw);
      if (value is! List) return [];
      return value.whereType<Map>().map(Map<String, dynamic>.from).toList();
    } catch (_) {
      return [];
    }
  }

  TrustedPeer? peerById(String id) {
    for (final peer in _peers) {
      if (peer.id == id) return peer;
    }
    return null;
  }

  TransferRecord? recordById(String id) {
    for (final record in _history) {
      if (record.id == id) return record;
    }
    return null;
  }

  Future<void> renameSelf(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    identity = identity.copyWith(name: trimmed);
    await _persistIdentity();
    notifyListeners();
  }

  Future<void> saveIdentityPublicKey(String publicKey) async {
    identity = identity.copyWith(publicKey: publicKey);
    await _persistIdentity();
    notifyListeners();
  }

  Future<void> upsertPeer(TrustedPeer peer, {bool persist = true}) async {
    final index = _peers.indexWhere((item) => item.id == peer.id);
    if (index >= 0) {
      _peers[index] = peer;
    } else {
      _peers.insert(0, peer);
    }
    if (persist) await _persistPeers();
    notifyListeners();
  }

  Future<void> removePeer(String id) async {
    _peers.removeWhere((peer) => peer.id == id);
    if (_defaultPeerId == id) {
      _defaultPeerId = null;
      await _preferences.remove(_key('defaultPeer'));
    }
    await _persistPeers();
    notifyListeners();
  }

  Future<void> setDefaultPeer(String? id) async {
    if (id != null && peerById(id) == null) return;
    _defaultPeerId = id;
    if (id == null) {
      await _preferences.remove(_key('defaultPeer'));
    } else {
      await _preferences.setString(_key('defaultPeer'), id);
    }
    notifyListeners();
  }

  Future<void> setAutoSendDefault(bool value) async {
    _autoSendDefault = value;
    await _preferences.setBool(_key('autoSendDefault'), value);
    notifyListeners();
  }

  Future<void> setPoolRetentionDays(int value) async {
    if (value != 0 && value != 1 && value != 7 && value != 30) return;
    _poolRetentionDays = value;
    await _preferences.setInt(_key('poolRetentionDays'), value);
    notifyListeners();
  }

  Future<void> setRelayUrl(String value) async {
    _relayUrl = value.trim();
    await _preferences.setString(_key('relayUrl'), _relayUrl);
    notifyListeners();
  }

  void upsertRecord(TransferRecord record, {bool persist = true}) {
    final index = _history.indexWhere((item) => item.id == record.id);
    if (index >= 0) {
      _history[index] = record;
      final moved = _history.removeAt(index);
      _history.insert(0, moved);
    } else {
      _history.insert(0, record);
    }
    if (_history.length > 200) {
      _history.removeRange(200, _history.length);
    }
    if (persist) unawaited(_persistHistory());
    notifyListeners();
  }

  Future<void> clearHistory() async {
    _history.clear();
    await _persistHistory();
    notifyListeners();
  }

  Future<void> removeRecords(Set<String> ids) async {
    _history.removeWhere((record) => ids.contains(record.id));
    await _persistHistory();
    notifyListeners();
  }

  Future<void> persistHistory() => _persistHistory();

  Future<void> _persistIdentity() {
    return _preferences.setString(
      _key('identity'),
      jsonEncode(identity.toJson()),
    );
  }

  Future<void> _persistPeers() {
    return _preferences.setString(
      _key('peers'),
      jsonEncode(_peers.map((peer) => peer.toJson()).toList()),
    );
  }

  Future<void> _persistHistory() {
    return _preferences.setString(
      _key('history'),
      jsonEncode(_history.map((record) => record.toJson()).toList()),
    );
  }
}
