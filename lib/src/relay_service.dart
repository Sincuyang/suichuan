import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'crypto_service.dart';
import 'models.dart';
import 'pairing.dart';
import 'persistent_store.dart';
import 'transfer_client.dart';
import 'transfer_server.dart';

part 'local_channel.dart';

enum RelayStatus { disabled, connecting, connected, reconnecting, error }

class RelayPresenceDevice {
  const RelayPresenceDevice({
    required this.id,
    required this.name,
    required this.platform,
    this.pairingSession,
    this.pairingPublicKey,
    this.pairingExpiresAt,
  });

  final String id;
  final String name;
  final AppPlatform platform;
  final String? pairingSession;
  final String? pairingPublicKey;
  final int? pairingExpiresAt;

  bool get pairingOpen {
    final expiry = pairingExpiresAt;
    return pairingSession != null &&
        pairingPublicKey != null &&
        expiry != null &&
        expiry > DateTime.now().millisecondsSinceEpoch;
  }
}

class RelayUnavailable implements Exception {
  const RelayUnavailable();
}

class _RelayRequestTimeout implements Exception {
  const _RelayRequestTimeout();
}

class _PendingRelayUpload {
  _PendingRelayUpload({
    required this.uploadId,
    required this.senderId,
    required this.transferId,
    required this.file,
    required this.fileKey,
    required this.noncePrefix,
    required this.totalSize,
    required this.tempPath,
    required this.finalPath,
  });

  final String uploadId;
  final String senderId;
  final String transferId;
  final RandomAccessFile file;
  final SecretKey fileKey;
  final Uint8List noncePrefix;
  final int totalSize;
  final String tempPath;
  final String finalPath;
  int writtenBytes = 0;
  int receivedChunks = 0;
  bool writing = false;
}

class _ChunkWaiter {
  _ChunkWaiter({
    required this.peer,
    required this.sessionKey,
    required this.uploadId,
    required this.index,
  });

  final TrustedPeer peer;
  final SecretKey sessionKey;
  final String uploadId;
  final int index;
  final Completer<Map<String, dynamic>> completer = Completer();
}

class RelayService extends ChangeNotifier {
  RelayService({
    required this.crypto,
    required this.store,
    required this.pairing,
    required this.receiveDirectory,
  });

  final CryptoService crypto;
  final PersistentStore store;
  final PairingSessionHolder pairing;
  final Future<Directory> Function() receiveDirectory;

  String _url = '';
  RelayStatus _status = RelayStatus.disabled;
  String? _lastError;
  WebSocket? _socket;
  TrustedPeer? _localPeer;
  StreamSubscription<dynamic>? _subscription;
  Completer<void>? _registered;
  Completer<void>? _socketDone;
  Timer? _reconnectTimer;
  int _generation = 0;
  bool _wanted = false;
  bool _disposed = false;
  final Map<String, RelayPresenceDevice> _presence = {};
  final Map<String, Completer<Map<String, dynamic>>> _pendingRequests = {};
  final Map<String, _ChunkWaiter> _chunkWaiters = {};
  final Map<String, _PendingRelayUpload> _uploads = {};
  final Map<String, String> _completedUploads = {};
  Future<void> _incomingQueue = Future.value();
  int _presenceRevision = 0;
  String _pairingSession = '';
  String _pairingPublicKey = '';
  int _pairingExpiresAt = 0;

  RelayStatus get status => _status;
  String? get lastError => _lastError;
  String get url => _url;
  bool get isConnected => _status == RelayStatus.connected;
  int get presenceRevision => _presenceRevision;
  List<RelayPresenceDevice> get devices =>
      _presence.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  RelayPresenceDevice? deviceById(String id) => _presence[id];

  Future<void> configure(String rawUrl) async {
    var normalized = rawUrl.trim();
    if (normalized.isNotEmpty) {
      final parsed = Uri.tryParse(normalized);
      if (parsed != null &&
          (parsed.scheme == 'ws' || parsed.scheme == 'wss') &&
          parsed.host.isNotEmpty &&
          (parsed.path.isEmpty || parsed.path == '/')) {
        normalized = parsed.replace(path: '/ws').toString();
      }
    }
    if (normalized == _url &&
        (_status != RelayStatus.disabled ||
            normalized.isEmpty ||
            _status == RelayStatus.disabled)) {
      if (normalized.isEmpty) return;
      if (_status == RelayStatus.connected ||
          _status == RelayStatus.connecting ||
          _status == RelayStatus.reconnecting) {
        return;
      }
    }
    _generation++;
    final generation = _generation;
    _wanted = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _subscription?.cancel();
    _subscription = null;
    final oldSocket = _socket;
    _socket = null;
    _failPending(const RelayUnavailable());
    if (oldSocket != null) {
      try {
        await oldSocket.close();
      } catch (_) {}
    }
    _url = normalized;
    _presence.clear();
    _presenceRevision++;
    _lastError = null;
    if (!_isValidRelayUrl(normalized)) {
      _status = normalized.isEmpty ? RelayStatus.disabled : RelayStatus.error;
      if (normalized.isNotEmpty) {
        _lastError = '中转地址必须使用 wss:// 或 ws://';
      }
      _notify();
      return;
    }
    _wanted = true;
    _status = RelayStatus.connecting;
    _notify();
    unawaited(_connectionLoop(generation));
  }

  bool _isValidRelayUrl(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
        (uri.scheme == 'wss' || uri.scheme == 'ws') &&
        uri.host.isNotEmpty;
  }

  Future<void> _connectionLoop(int generation) async {
    var delay = const Duration(milliseconds: 600);
    while (_wanted && !_disposed && generation == _generation) {
      WebSocket? socket;
      try {
        socket = await WebSocket.connect(_url)
            .timeout(const Duration(seconds: 12));
        if (!_wanted || generation != _generation) {
          await socket.close();
          return;
        }
        socket.pingInterval = const Duration(seconds: 20);
        _socket = socket;
        _registered = Completer<void>();
        _socketDone = Completer<void>();
        _subscription = socket.listen(
          (data) => _enqueueFrame(generation, data),
          onError: (_) => _onSocketClosed(socket!),
          onDone: () => _onSocketClosed(socket!),
          cancelOnError: false,
        );
        socket.add(
          jsonEncode({
            'type': 'register',
            'deviceId': store.identity.id,
            'authKey': store.relayAuthKey,
            'name': store.identity.name,
            'platform': store.identity.platform.name,
          }),
        );
        await _registered!.future.timeout(const Duration(seconds: 8));
        if (!_wanted || generation != _generation) return;
        _status = RelayStatus.connected;
        _lastError = null;
        _sendPairingPresence();
        _notify();
        delay = const Duration(milliseconds: 600);
        await _socketDone!.future;
      } on Object catch (error) {
        if (generation != _generation || !_wanted) return;
        _lastError = _friendlyConnectionError(error);
      } finally {
        if (generation == _generation) {
          _socket = null;
          _subscription = null;
          _registered = null;
          _socketDone = null;
          _failPending(const RelayUnavailable());
        }
        if (socket != null && generation == _generation) {
          try {
            await socket.close();
          } catch (_) {}
        }
      }
      if (!_wanted || _disposed || generation != _generation) return;
      _status = RelayStatus.reconnecting;
      _lastError ??= '与公网中转的连接已断开';
      _notify();
      await Future<void>.delayed(delay);
      delay = Duration(
        milliseconds: min(8000, (delay.inMilliseconds * 1.7).round()),
      );
    }
  }

  String _friendlyConnectionError(Object error) {
    if (error is TimeoutException) return '连接公网中转超时';
    if (error is WebSocketException) return '无法连接公网中转，请检查地址和网络';
    if (error is SocketException) return '无法连接公网中转，请检查网络';
    return '公网中转连接失败';
  }

  void _onSocketClosed(WebSocket socket) {
    if (!identical(_socket, socket)) return;
    final registration = _registered;
    if (registration != null && !registration.isCompleted) {
      registration.completeError(const RelayUnavailable());
    }
    final done = _socketDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  void _enqueueFrame(int generation, dynamic data) {
    _incomingQueue = _incomingQueue
        .then((_) => _processFrame(generation, data))
        .catchError((_) {});
  }

  Future<void> _processFrame(int generation, dynamic data) async {
    if (generation != _generation || _disposed) return;
    if (data is List<int>) {
      await _receiveBinary(Uint8List.fromList(data));
      return;
    }
    if (data is! String) return;
    Map<String, dynamic> message;
    try {
      final decoded = jsonDecode(data);
      if (decoded is! Map) return;
      message = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    switch (message['type']) {
      case 'registered':
        final waiter = _registered;
        if (waiter != null && !waiter.isCompleted) waiter.complete();
      case 'error':
        final waiter = _registered;
        final reason = message['reason'] as String? ?? '公网中转拒绝连接';
        _lastError = reason;
        if (waiter != null && !waiter.isCompleted) {
          waiter.completeError(ProtocolException(reason));
        }
      case 'presence':
        _applyPresence(message['devices']);
      case 'relay':
        await _handleRelayedMessage(message);
    }
  }

  void _applyPresence(Object? rawDevices) {
    if (rawDevices is! List) return;
    final next = <String, RelayPresenceDevice>{};
    for (final raw in rawDevices) {
      if (raw is! Map) continue;
      final value = Map<String, dynamic>.from(raw);
      final id = value['id'];
      if (id is! String || id == store.identity.id) continue;
      next[id] = RelayPresenceDevice(
        id: id,
        name: (value['name'] as String?)?.trim().isNotEmpty == true
            ? (value['name'] as String).trim()
            : '未命名设备',
        platform: appPlatformFrom(value['platform'] as String?),
        pairingSession: value['pairingSession'] as String?,
        pairingPublicKey: value['pairingPublicKey'] as String?,
        pairingExpiresAt: value['pairingExpiresAt'] as int?,
      );
    }
    _presence
      ..clear()
      ..addAll(next);
    _presenceRevision++;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void publishPairing(PairingSession? session) {
    _pairingSession = session?.id ?? '';
    _pairingPublicKey = session == null
        ? ''
        : base64.encode(session.publicKey.bytes);
    _pairingExpiresAt = session?.expiresAt.millisecondsSinceEpoch ?? 0;
    _sendPairingPresence();
  }

  void _sendPairingPresence() {
    if (_status != RelayStatus.connected) return;
    try {
      _sendJson({
        'type': 'presence_update',
        'name': store.identity.name,
        'platform': store.identity.platform.name,
        'pairingSession': _pairingSession,
        'pairingPublicKey': _pairingPublicKey,
        'pairingExpiresAt': _pairingExpiresAt,
      });
    } catch (_) {}
  }

  Future<void> updateIdentity() async {
    _sendPairingPresence();
  }

  Future<PairedDevice> pair({
    required DiscoveredDevice target,
    required String pairingCode,
  }) async {
    final sessionId = target.pairingSession;
    final publicKey = target.pairingPublicKey;
    if (sessionId == null || publicKey == null) {
      throw const ProtocolException('对方当前没有开启配对窗口');
    }
    await _ensureConnected();
    final remotePublicKey = crypto.publicKeyFromBytes(base64.decode(publicKey));
    final localKeyPair = await crypto.newEphemeralKeyPair();
    final localPublicKey = await crypto.publicKeyOf(localKeyPair);
    final pairingKey = await crypto.derivePairingKey(
      localKeyPair: localKeyPair,
      remotePublicKey: remotePublicKey,
      sessionId: sessionId,
      pairingCode: pairingCode,
    );
    final envelope = await crypto.encryptJson(
      value: {
        'senderId': store.identity.id,
        'senderName': store.identity.name,
        'senderPlatform': store.identity.platform.name,
        'senderPort': 0,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: pairingKey,
      aad: 'suichuan-pair-v1:$sessionId',
    );
    final requestId = crypto.randomHex(16);
    final waiter = Completer<Map<String, dynamic>>();
    _pendingRequests[requestId] = waiter;
    try {
      _sendRelay(target.id, {
        'm': 'pair_request',
        'id': requestId,
        'sessionId': sessionId,
        'ephemeralPublicKey': base64.encode(localPublicKey.bytes),
        'envelope': envelope,
      });
      final response = await waiter.future.timeout(const Duration(seconds: 18));
      final clearError = response['clearError'];
      if (clearError is String) throw ProtocolException(clearError);
      final replyEnvelope = response['envelope'];
      if (replyEnvelope is! Map) {
        throw const ProtocolException('对方返回的配对信息无效');
      }
      final payload = await crypto.decryptJson(
        envelope: Map<String, dynamic>.from(replyEnvelope),
        secretKey: pairingKey,
        aad: 'suichuan-pair-response-v1:$sessionId',
      );
      if (payload['ok'] == false) {
        throw ProtocolException(payload['error'] as String? ?? '配对码不正确');
      }
      return PairedDevice(
        id: payload['id'] as String,
        name: payload['name'] as String,
        platform: appPlatformFrom(payload['platform'] as String?),
        address: 'relay',
        port: 0,
        token: payload['token'] as String,
        publicKey: payload['publicKey'] as String,
      );
    } on TimeoutException {
      throw const ProtocolException('配对方没有响应，请确认设备在线');
    } on SecretBoxAuthenticationError {
      throw const ProtocolException('配对码不正确，请核对后重试');
    } finally {
      _pendingRequests.remove(requestId);
    }
  }

  Future<void> _handleRelayedMessage(Map<String, dynamic> outer) async {
    final from = outer['from'];
    final raw = outer['message'];
    if (from is! String || raw is! Map) return;
    final message = Map<String, dynamic>.from(raw);
    switch (message['m']) {
      case 'pair_request':
        await _handlePairRequest(from, message);
      case 'pair_response':
      case 'response':
        final id = message['id'];
        if (id is! String) return;
        final waiter = _pendingRequests.remove(id);
        if (waiter != null && !waiter.isCompleted) {
          waiter.complete(message);
        }
      case 'chunk_ack':
        await _handleChunkAck(message);
      case 'request':
        await _handleIncomingRequest(from, message);
    }
  }

  Future<void> _handlePairRequest(
    String from,
    Map<String, dynamic> message,
  ) async {
    final requestId = message['id'] as String?;
    final sessionId = message['sessionId'] as String?;
    if (requestId == null || sessionId == null) return;
    final session = pairing.validSession();
    if (session == null || session.id != sessionId) {
      _sendRelay(from, {
        'm': 'pair_response',
        'id': requestId,
        'clearError': '配对窗口已关闭或配对码已过期',
      });
      return;
    }
    try {
      final remotePublicKey = crypto.publicKeyFromBytes(
        base64.decode(message['ephemeralPublicKey'] as String),
      );
      final pairingKey = await crypto.derivePairingKey(
        localKeyPair: session.keyPair,
        remotePublicKey: remotePublicKey,
        sessionId: session.id,
        pairingCode: session.code,
      );
      Map<String, dynamic> payload;
      try {
        payload = await crypto.decryptJson(
          envelope: Map<String, dynamic>.from(message['envelope'] as Map),
          secretKey: pairingKey,
          aad: 'suichuan-pair-v1:${session.id}',
        );
      } catch (_) {
        final failed = session.withFailedAttempt();
        pairing.current = failed.failedAttempts >= 3 ? null : failed;
        final reply = await crypto.encryptJson(
          value: {'ok': false, 'error': '配对码不正确'},
          secretKey: pairingKey,
          aad: 'suichuan-pair-response-v1:${session.id}',
        );
        _sendRelay(from, {
          'm': 'pair_response',
          'id': requestId,
          'envelope': reply,
        });
        return;
      }
      _validateRelayTimestamp(payload);
      final senderId = payload['senderId'] as String;
      if (senderId != from) {
        throw const ProtocolException('配对设备身份不一致');
      }
      final token = base64.encode(crypto.randomBytes(32));
      final peer = TrustedPeer(
        id: senderId,
        name: (payload['senderName'] as String? ?? '已配对设备').trim(),
        platform: appPlatformFrom(payload['senderPlatform'] as String?),
        address: 'relay',
        port: 0,
        token: token,
        publicKey: base64.encode(remotePublicKey.bytes),
        lastSeen: DateTime.now(),
      );
      pairing.current = null;
      publishPairing(null);
      await store.upsertPeer(peer);
      final reply = await crypto.encryptJson(
        value: {
          'ok': true,
          'id': store.identity.id,
          'name': store.identity.name,
          'platform': store.identity.platform.name,
          'publicKey': base64.encode(session.publicKey.bytes),
          'token': token,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        secretKey: pairingKey,
        aad: 'suichuan-pair-response-v1:${session.id}',
      );
      _sendRelay(from, {
        'm': 'pair_response',
        'id': requestId,
        'envelope': reply,
      });
    } catch (_) {
      _sendRelay(from, {
        'm': 'pair_response',
        'id': requestId,
        'clearError': '配对处理失败，请重新生成配对码',
      });
    }
  }

  Future<SecretKey> _sessionKey(TrustedPeer peer) {
    return crypto.deriveSessionKey(
      sharedToken: peer.token,
      firstDeviceId: store.identity.id,
      secondDeviceId: peer.id,
    );
  }

  Future<void> sendText({
    required TrustedPeer peer,
    required String transferId,
    required String text,
  }) async {
    await _requestWithRetry(peer, 'text', {
      'kind': 'text',
      'transferId': transferId,
      'text': text,
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> _handleIncomingRequest(
    String from,
    Map<String, dynamic> message,
  ) async {
    final requestId = message['id'] as String?;
    final kind = message['kind'] as String?;
    if (requestId == null || kind == null) return;
    final peer = store.peerById(from);
    if (peer == null) return;
    final sessionKey = await _sessionKey(peer);
    try {
      final payload = await crypto.decryptJson(
        envelope: Map<String, dynamic>.from(message['envelope'] as Map),
        secretKey: sessionKey,
        aad: 'suichuan-relay-request-v1:$kind',
      );
      final response = switch (kind) {
        'text' => await _receiveRelayText(peer, payload),
        'file_init' => await _receiveRelayFileInit(peer, payload),
        'file_status' => _relayFileStatus(peer, payload),
        'file_complete' => await _completeRelayFile(peer, payload),
        'file_cancel' => await _cancelRelayFile(peer, payload),
        _ => throw const ProtocolException('不支持的中转请求'),
      };
      final envelope = await crypto.encryptJson(
        value: response,
        secretKey: sessionKey,
        aad: 'suichuan-relay-response-v1:$requestId',
      );
      _sendRelay(from, {
        'm': 'response',
        'id': requestId,
        'envelope': envelope,
      });
    } on Object catch (error) {
      final reason = error is ProtocolException ? error.message : '处理中转请求失败';
      final envelope = await crypto.encryptJson(
        value: {
          'ok': false,
          'code': error is ProtocolException && error.message.contains('上传任务')
              ? 'upload_missing'
              : 'request_failed',
          'error': reason,
        },
        secretKey: sessionKey,
        aad: 'suichuan-relay-response-v1:$requestId',
      );
      _sendRelay(from, {
        'm': 'response',
        'id': requestId,
        'envelope': envelope,
      });
    }
  }

  Future<Map<String, dynamic>> _receiveRelayText(
    TrustedPeer peer,
    Map<String, dynamic> payload,
  ) async {
    _validateRelayTimestamp(payload);
    final transferId = payload['transferId'] as String;
    final text = payload['text'] as String;
    if (text.isEmpty || utf8.encode(text).length > 256 * 1024) {
      throw const ProtocolException('文字内容为空或超过 256 KiB');
    }
    final existing = store.recordById(transferId);
    if (existing == null || existing.status != TransferStatus.completed) {
      final now = DateTime.now();
      store.upsertRecord(
        TransferRecord(
          id: transferId,
          direction: TransferDirection.received,
          peerId: peer.id,
          peerName: peer.name,
          kind: TransferKind.text,
          status: TransferStatus.completed,
          createdAt: now,
          completedAt: now,
          text: text,
        ),
      );
    }
    return {'ok': true, 'transferId': transferId};
  }

  Future<Map<String, dynamic>> _receiveRelayFileInit(
    TrustedPeer peer,
    Map<String, dynamic> payload,
  ) async {
    _validateRelayTimestamp(payload);
    final transferId = payload['transferId'] as String;
    final size = payload['size'] as int;
    Map<String, dynamic> ack(String uploadId, bool completed) => {
      'ok': true,
      'uploadId': uploadId,
      'chunkSize': fileChunkSize,
      'alreadyCompleted': completed,
    };
    if (store.recordById(transferId)?.status == TransferStatus.completed) {
      return ack('', true);
    }
    final fileName = _safeFileName(payload['fileName'] as String);
    final mimeType =
        (payload['mimeType'] as String?) ?? 'application/octet-stream';
    final kind = _kindFromName(fileName, mimeType);
    final fileKeyBytes = base64.decode(payload['fileKey'] as String);
    final prefix = Uint8List.fromList(
      base64.decode(payload['noncePrefix'] as String),
    );
    if (fileKeyBytes.length != 32 || prefix.length != 12) {
      throw const ProtocolException('文件加密参数无效');
    }
    for (final pending in _uploads.values) {
      if (pending.senderId != peer.id || pending.transferId != transferId) {
        continue;
      }
      final matches =
          pending.totalSize == size &&
          listEquals(pending.noncePrefix, prefix) &&
          listEquals(await pending.fileKey.extractBytes(), fileKeyBytes);
      if (_uploads[pending.uploadId] != pending || pending.writing) {
        throw const ProtocolException('接收端正忙，请稍后重试');
      }
      if (matches) return ack(pending.uploadId, false);
      _uploads.remove(pending.uploadId);
      await pending.file.close();
      await _deleteIfExists(pending.tempPath);
      break;
    }
    final directory = await receiveDirectory();
    await directory.create(recursive: true);
    final finalFile = _uniqueDestination(directory, fileName);
    final uploadId = crypto.randomHex(16);
    final tempPath = '${finalFile.path}.$uploadId.part';
    final file = await File(tempPath).open(mode: FileMode.write);
    _uploads[uploadId] = _PendingRelayUpload(
      uploadId: uploadId,
      senderId: peer.id,
      transferId: transferId,
      file: file,
      fileKey: SecretKey(fileKeyBytes),
      noncePrefix: prefix,
      totalSize: size,
      tempPath: tempPath,
      finalPath: finalFile.path,
    );
    final now = DateTime.now();
    store.upsertRecord(
      TransferRecord(
        id: transferId,
        direction: TransferDirection.received,
        peerId: peer.id,
        peerName: peer.name,
        kind: kind,
        status: size == 0
            ? TransferStatus.completing
            : TransferStatus.receiving,
        createdAt: now,
        fileName: fileName,
        filePath: finalFile.path,
        partialId: uploadId,
        mimeType: mimeType,
        size: size,
      ),
      persist: false,
    );
    await store.persistHistory();
    return ack(uploadId, false);
  }

  Map<String, dynamic> _relayFileStatus(
    TrustedPeer peer,
    Map<String, dynamic> payload,
  ) {
    final uploadId = payload['uploadId'] as String;
    final pending = _uploads[uploadId];
    if (pending == null || pending.senderId != peer.id) {
      throw const ProtocolException('上传任务不存在或已结束');
    }
    return {
      'ok': true,
      'receivedChunks': pending.receivedChunks,
      'writtenBytes': pending.writtenBytes,
    };
  }

  Future<Map<String, dynamic>> _completeRelayFile(
    TrustedPeer peer,
    Map<String, dynamic> payload,
  ) async {
    _validateRelayTimestamp(payload);
    final uploadId = payload['uploadId'] as String;
    final pending = _uploads[uploadId];
    if (pending == null) {
      final transferId = _completedUploads[uploadId];
      if (transferId != null) {
        return {'ok': true, 'transferId': transferId};
      }
      throw const ProtocolException('上传任务不存在或已结束');
    }
    if (pending.senderId != peer.id) {
      throw const ProtocolException('上传任务不属于当前设备');
    }
    final expectedChunks = pending.totalSize == 0
        ? 0
        : (pending.totalSize / fileChunkSize).ceil();
    if (pending.writtenBytes != pending.totalSize ||
        pending.receivedChunks != expectedChunks) {
      throw const ProtocolException('文件尚未完整接收，不能完成');
    }
    if (pending.writing) throw const ProtocolException('正在写入文件');
    pending.writing = true;

    try {
      await finishIncomingFile(
        store: store,
        transferId: pending.transferId,
        uploadId: uploadId,
        handle: pending.file,
        tempPath: pending.tempPath,
        finalPath: pending.finalPath,
      );
    } finally {
      _uploads.remove(uploadId);
      pending.writing = false;
    }
    _completedUploads[uploadId] = pending.transferId;
    if (_completedUploads.length > 100) {
      _completedUploads.remove(_completedUploads.keys.first);
    }
    return {'ok': true, 'transferId': pending.transferId};
  }

  Future<Map<String, dynamic>> _cancelRelayFile(
    TrustedPeer peer,
    Map<String, dynamic> payload,
  ) async {
    final uploadId = payload['uploadId'] as String;
    final pending = _uploads[uploadId];
    if (pending != null && pending.senderId == peer.id && !pending.writing) {
      _uploads.remove(uploadId);
      try {
        await pending.file.close();
      } catch (_) {}
      await _deleteIfExists(pending.tempPath);
      final record = store.recordById(pending.transferId);
      if (record != null &&
          record.partialId == uploadId &&
          !record.isTerminal) {
        store.upsertRecord(
          record.copyWith(status: TransferStatus.cancelled, error: '发送方已取消'),
        );
      }
    }
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _requestWithRetry(
    TrustedPeer peer,
    String kind,
    Map<String, dynamic> payload, {
    TransferJob? job,
    Duration patience = const Duration(seconds: 90),
  }) async {
    final deadline = DateTime.now().add(patience);
    Object? lastError;
    while (DateTime.now().isBefore(deadline)) {
      if (job != null) await job.checkpoint();
      try {
        await _ensureConnected();
        return await _requestOnce(peer, kind, payload);
      } on RelayUnavailable catch (error) {
        if (_localPeer != null) throw const ProtocolException('局域网连接中断，请重新连接');
        lastError = error;
      } on _RelayRequestTimeout catch (error) {
        if (_localPeer != null) throw const ProtocolException('局域网连接超时，请重新连接');
        lastError = error;
      }
      if (job != null) await job.checkpoint();
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (lastError is RelayUnavailable || _status != RelayStatus.connected) {
      throw const ProtocolException('公网中转未连接，请检查网络和中转地址');
    }
    throw const ProtocolException('公网中转响应超时，请稍后重试');
  }

  Future<Map<String, dynamic>> _requestOnce(
    TrustedPeer peer,
    String kind,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 18),
  }) async {
    final sessionKey = await _sessionKey(peer);
    final envelope = await crypto.encryptJson(
      value: payload,
      secretKey: sessionKey,
      aad: 'suichuan-relay-request-v1:$kind',
    );
    final requestId = crypto.randomHex(16);
    final waiter = Completer<Map<String, dynamic>>();
    _pendingRequests[requestId] = waiter;
    try {
      _sendRelay(peer.id, {
        'm': 'request',
        'id': requestId,
        'kind': kind,
        'envelope': envelope,
      });
      final response = await waiter.future.timeout(timeout);
      final rawEnvelope = response['envelope'];
      if (rawEnvelope is! Map) {
        throw const ProtocolException('中转响应格式不正确');
      }
      final clear = await crypto.decryptJson(
        envelope: Map<String, dynamic>.from(rawEnvelope),
        secretKey: sessionKey,
        aad: 'suichuan-relay-response-v1:$requestId',
      );
      if (clear['ok'] != true) {
        final message = clear['error'] as String? ?? '对方处理请求失败';
        if (clear['code'] == 'upload_missing') {
          throw ProtocolException('\u0000$message');
        }
        throw ProtocolException(message);
      }
      return clear;
    } on TimeoutException {
      throw const _RelayRequestTimeout();
    } on SecretBoxAuthenticationError {
      throw const ProtocolException('中转响应无法验证');
    } finally {
      _pendingRequests.remove(requestId);
    }
  }

  Future<void> sendFile({
    required TrustedPeer peer,
    required String transferId,
    required String filePath,
    required TransferKind kind,
    required TransferJob job,
    required void Function(int transferredBytes) onProgress,
  }) async {
    final source = File(filePath);
    final size = await source.length();
    final fileName = p.basename(filePath);
    final mimeType = _mimeType(fileName);
    final sessionKey = await _sessionKey(peer);
    final fileKey = SecretKey(crypto.randomBytes(32));
    final fileKeyBytes = await fileKey.extractBytes();
    final noncePrefix = crypto.fileNoncePrefix();
    final init = await _requestWithRetry(peer, 'file_init', {
      'kind': 'file',
      'transferId': transferId,
      'fileName': fileName,
      'size': size,
      'fileKind': kind.name,
      'mimeType': mimeType,
      'fileKey': base64.encode(fileKeyBytes),
      'noncePrefix': base64.encode(noncePrefix),
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    }, job: job);
    if (init['alreadyCompleted'] == true) {
      onProgress(size);
      return;
    }
    final uploadId = init['uploadId'] as String;
    final chunkSize = init['chunkSize'] as int;
    var transmitted = 0;
    var uploadIdValue = uploadId;
    try {
      final status = await _requestWithRetry(peer, 'file_status', {
        'uploadId': uploadIdValue,
      }, job: job);
      transmitted = status['writtenBytes'] as int;
      onProgress(transmitted);
      final input = await source.open();
      try {
        var stalled = 0;
        outer:
        while (transmitted < size) {
          await job.checkpoint();
          final index = transmitted ~/ chunkSize;
          final length = min(chunkSize, size - transmitted);
          await input.setPosition(transmitted);
          final clear = await input.read(length);
          if (clear.length != length) {
            throw const ProtocolException('发送期间源文件发生变化');
          }
          final nonce = crypto.chunkNonce(noncePrefix, index);
          final box = await crypto.encryptBytes(
            clearBytes: clear,
            secretKey: fileKey,
            nonce: nonce,
            aad: fileChunkAad(uploadIdValue, index),
          );
          while (true) {
            await job.checkpoint();
            try {
              final ack = await _sendEncryptedChunkAndWait(
                peer: peer,
                sessionKey: sessionKey,
                uploadId: uploadIdValue,
                index: index,
                box: box,
              );
              if (ack['ok'] == true) {
                stalled = 0;
                transmitted += clear.length;
                onProgress(transmitted);
                break;
              }
              final received = ack['receivedChunks'] as int?;
              if (received == null ||
                  received < 0 ||
                  received > (size + chunkSize - 1) ~/ chunkSize) {
                throw const ProtocolException('接收进度无效');
              }
              if (++stalled > 4) {
                throw const ProtocolException('接收端多次写入失败，请检查存储空间后重试');
              }
              await Future<void>.delayed(Duration(milliseconds: 500 * stalled));
              transmitted = min(received * chunkSize, size);
              onProgress(transmitted);
              continue outer;
            } on RelayUnavailable {
              stalled++;
            } on TimeoutException {
              stalled++;
            }
            if (stalled > 6) {
              throw const ProtocolException('网络多次中断，文件未能完整发送');
            }
            await _waitConnected(job);
            try {
              final confirmed = await _requestWithRetry(
                peer,
                'file_status',
                {'uploadId': uploadIdValue},
                job: job,
                patience: const Duration(seconds: 45),
              );
              if ((confirmed['writtenBytes'] as int) > transmitted) stalled = 0;
              transmitted = confirmed['writtenBytes'] as int;
              onProgress(min(transmitted, size));
              continue outer;
            } on ProtocolException catch (error) {
              if (error.message.startsWith('\u0000')) {
                throw const ProtocolException('接收端已重启，请重新发送文件');
              }
              rethrow;
            }
          }
        }
      } finally {
        await input.close();
      }
      final complete = await _requestWithRetry(peer, 'file_complete', {
        'uploadId': uploadIdValue,
        'transferId': transferId,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      }, job: job);
      if (complete['transferId'] != transferId) {
        throw const ProtocolException('文件完成确认不匹配');
      }
      onProgress(size);
    } on TransferCancelled {
      unawaited(_cancelRemote(peer, uploadIdValue));
      rethrow;
    } on ProtocolException {
      unawaited(_cancelRemote(peer, uploadIdValue));
      rethrow;
    } catch (_) {
      unawaited(_cancelRemote(peer, uploadIdValue));
      throw const ProtocolException('公网中转发送文件失败');
    }
  }

  Future<Map<String, dynamic>> _sendEncryptedChunkAndWait({
    required TrustedPeer peer,
    required SecretKey sessionKey,
    required String uploadId,
    required int index,
    required SecretBox box,
  }) async {
    final ackId = crypto.randomHex(16);
    final waiter = _ChunkWaiter(
      peer: peer,
      sessionKey: sessionKey,
      uploadId: uploadId,
      index: index,
    );
    _chunkWaiters[ackId] = waiter;
    final frame = Uint8List(85 + box.cipherText.length);
    frame[0] = 1;
    frame.setRange(1, 17, _hexBytes(store.identity.id));
    frame.setRange(17, 33, _hexBytes(peer.id));
    frame.setRange(33, 49, _hexBytes(uploadId));
    frame.setRange(49, 65, _hexBytes(ackId));
    ByteData.sublistView(frame).setUint32(65, index, Endian.big);
    frame.setRange(69, 85, box.mac.bytes);
    frame.setRange(85, frame.length, box.cipherText);
    try {
      _sendBinary(frame);
      return await waiter.completer.future.timeout(const Duration(seconds: 25));
    } finally {
      _chunkWaiters.remove(ackId);
    }
  }

  Uint8List _hexBytes(String value) {
    final output = Uint8List(value.length ~/ 2);
    for (var index = 0; index < output.length; index++) {
      output[index] = int.parse(
        value.substring(index * 2, index * 2 + 2),
        radix: 16,
      );
    }
    return output;
  }

  Future<void> _handleChunkAck(Map<String, dynamic> message) async {
    final id = message['id'] as String?;
    if (id == null) return;
    final waiter = _chunkWaiters[id];
    if (waiter == null || waiter.completer.isCompleted) return;
    try {
      final clear = await crypto.decryptJson(
        envelope: Map<String, dynamic>.from(message['envelope'] as Map),
        secretKey: waiter.sessionKey,
        aad: 'suichuan-relay-chunk-ack-v1:${waiter.uploadId}:${waiter.index}',
      );
      waiter.completer.complete(clear);
    } catch (_) {
      waiter.completer.completeError(const RelayUnavailable());
    }
  }

  Future<void> _receiveBinary(Uint8List frame) async {
    if (frame.length < 85 || frame[0] != 1) return;
    final senderId = _bytesHex(frame.sublist(1, 17));
    final recipientId = _bytesHex(frame.sublist(17, 33));
    if (recipientId != store.identity.id) return;
    final uploadId = _bytesHex(frame.sublist(33, 49));
    final ackId = _bytesHex(frame.sublist(49, 65));
    final index = ByteData.sublistView(frame).getUint32(65, Endian.big);
    final pending = _uploads[uploadId];
    if (pending == null || pending.senderId != senderId) return;
    if (pending.writing) return;
    pending.writing = true;
    Map<String, dynamic> acknowledgement;
    try {
      if (index < pending.receivedChunks) {
        acknowledgement = {'ok': true, 'index': index};
      } else if (index != pending.receivedChunks) {
        acknowledgement = {
          'ok': false,
          'receivedChunks': pending.receivedChunks,
        };
      } else {
        final clear = await crypto.decryptBytes(
          cipherText: Uint8List.sublistView(frame, 85),
          nonce: crypto.chunkNonce(pending.noncePrefix, index),
          macBytes: Uint8List.sublistView(frame, 69, 85),
          secretKey: pending.fileKey,
          aad: fileChunkAad(uploadId, index),
        );
        if (clear.isEmpty ||
            clear.length !=
                min(fileChunkSize, pending.totalSize - pending.writtenBytes)) {
          throw const ProtocolException('分块大小无效');
        }
        await pending.file.setPosition(pending.writtenBytes);
        await pending.file.writeFrom(clear);
        pending.writtenBytes += clear.length;
        pending.receivedChunks++;
        acknowledgement = {'ok': true, 'index': index};
        store.updateProgress(pending.transferId, pending.writtenBytes);
      }
    } catch (_) {
      acknowledgement = {'ok': false, 'receivedChunks': pending.receivedChunks};
    } finally {
      pending.writing = false;
    }
    final peer = store.peerById(senderId);
    if (peer == null) return;
    final sessionKey = await _sessionKey(peer);
    final envelope = await crypto.encryptJson(
      value: acknowledgement,
      secretKey: sessionKey,
      aad: 'suichuan-relay-chunk-ack-v1:$uploadId:$index',
    );
    _sendRelay(senderId, {'m': 'chunk_ack', 'id': ackId, 'envelope': envelope});
  }

  String _bytesHex(List<int> bytes) {
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<void> _cancelRemote(TrustedPeer peer, String uploadId) async {
    try {
      await _requestOnce(peer, 'file_cancel', {'uploadId': uploadId});
    } catch (_) {}
  }

  Future<void> _ensureConnected() async {
    if (isConnected) return;
    throw const RelayUnavailable();
  }

  Future<void> _waitConnected(TransferJob job) async {
    if (_localPeer != null && !isConnected) throw const RelayUnavailable();
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!isConnected && DateTime.now().isBefore(deadline)) {
      await job.checkpoint();
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    if (!isConnected) throw const RelayUnavailable();
  }

  void _sendRelay(String to, Map<String, dynamic> message) {
    if (_localPeer != null && to != _localPeer!.id) {
      throw const RelayUnavailable();
    }
    _sendJson({'type': 'relay', 'to': to, 'message': message});
  }

  void _sendJson(Map<String, dynamic> value) {
    final socket = _socket;
    if (socket == null || _status != RelayStatus.connected) {
      throw const RelayUnavailable();
    }
    socket.add(jsonEncode(value));
  }

  void _sendBinary(Uint8List value) {
    final socket = _socket;
    if (socket == null || _status != RelayStatus.connected) {
      throw const RelayUnavailable();
    }
    socket.add(value);
  }

  void _failPending(Object error) {
    for (final waiter in _pendingRequests.values) {
      if (!waiter.isCompleted) waiter.completeError(error);
    }
    _pendingRequests.clear();
    for (final waiter in _chunkWaiters.values) {
      if (!waiter.completer.isCompleted) {
        waiter.completer.completeError(error);
      }
    }
    _chunkWaiters.clear();
  }

  void _validateRelayTimestamp(Map<String, dynamic> payload) {
    final timestamp = payload['timestamp'];
    if (timestamp is! int ||
        (DateTime.now().millisecondsSinceEpoch - timestamp).abs() >
            const Duration(minutes: 10).inMilliseconds) {
      throw const ProtocolException('消息已过期，请校准设备时间后重试');
    }
  }

  TransferKind _kindFromName(String name, String mimeType) {
    if (mimeType.startsWith('image/')) return TransferKind.image;
    if (mimeType.startsWith('video/')) return TransferKind.video;
    return TransferKind.file;
  }

  String _safeFileName(String input) {
    var name = input.replaceAll('\\', '/').split('/').last.trim();
    name = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    name = name.replaceAll(RegExp(r'[. ]+$'), '');
    if (name.isEmpty) name = '未命名文件';
    if (name.length > 120) name = name.substring(0, 120);
    return name;
  }

  File _uniqueDestination(Directory directory, String fileName) {
    var candidate = File(p.join(directory.path, fileName));
    if (!candidate.existsSync()) return candidate;
    final extension = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    var counter = 1;
    while (candidate.existsSync()) {
      candidate = File(p.join(directory.path, '$stem ($counter)$extension'));
      counter++;
    }
    return candidate;
  }

  String _mimeType(String fileName) {
    final extension = p.extension(fileName).toLowerCase();
    return switch (extension) {
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.png' => 'image/png',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      '.mp4' => 'video/mp4',
      '.mov' => 'video/quicktime',
      '.pdf' => 'application/pdf',
      _ => 'application/octet-stream',
    };
  }

  Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _status = RelayStatus.disabled;
    _wanted = false;
    _generation++;
    _reconnectTimer?.cancel();
    _failPending(const RelayUnavailable());
    unawaited(_subscription?.cancel() ?? Future.value());
    unawaited(_socket?.close() ?? Future.value());
    for (final pending in _uploads.values) {
      if (_localPeer != null && !pending.writing) {
        unawaited(_endLocalUpload(pending));
      } else {
        unawaited(pending.file.close().catchError((_) {}));
      }
    }
    _uploads.clear();
    super.dispose();
  }
}
