import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show listEquals;

import 'crypto_service.dart';
import 'models.dart';
import 'pairing.dart';
import 'persistent_store.dart';

const int fileChunkSize = 256 * 1024;
const int _maxEnvelopeBytes = 512 * 1024;
// Relay and v1 clients keep the original block size.
const int lanChunkSize = 1024 * 1024;

String fileChunkAad(String uploadId, int index) {
  return 'suichuan-chunk-v1|$uploadId|$index';
}

class ProtocolException implements Exception {
  const ProtocolException(this.message, {this.statusCode = 400});

  final String message;
  final int statusCode;

  @override
  String toString() => message;
}

/// Reserve at commit time because simultaneous transfers can have the same name.
Future<File> commitIncomingFile(File partial, File destination) async {
  final name = destination.uri.pathSegments.last;
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 0; ; i++) {
    final file = i == 0
        ? destination
        : File(
            '${destination.parent.path}${Platform.pathSeparator}$stem ($i)$ext',
          );
    try {
      await file.create(exclusive: true);
    } on PathExistsException {
      continue;
    }
    try {
      return await partial.rename(file.path);
    } catch (_) {
      if (await file.exists() && await file.length() == 0) await file.delete();
      rethrow;
    }
  }
}

/// Confirm delivery only after both the file and its inbox entry are saved.
Future<DateTime> finishIncomingFile({
  required PersistentStore store,
  required String transferId,
  required String uploadId,
  required RandomAccessFile handle,
  required String tempPath,
  required String finalPath,
}) async {
  final record = store.recordById(transferId);
  late final File saved;
  try {
    await handle.flush();
    await handle.close();
    if (record == null || record.partialId != uploadId || !record.isActive) {
      throw const ProtocolException('接收任务已结束');
    }
    saved = await commitIncomingFile(File(tempPath), File(finalPath));
  } catch (_) {
    try {
      await handle.close();
    } catch (_) {}
    try {
      await File(tempPath).delete();
    } catch (_) {}
    final current = store.recordById(transferId);
    if (current != null && current.partialId == uploadId && current.isActive) {
      store.upsertRecord(
        current.copyWith(
          status: TransferStatus.failed,
          error: '文件保存失败，请检查存储空间后重试',
        ),
      );
    }
    rethrow;
  }
  final completedAt = DateTime.now();
  store.upsertRecord(
    record.copyWith(
      status: TransferStatus.completed,
      transferred: record.size,
      filePath: saved.path,
      clearError: true,
      completedAt: completedAt,
      inPool: true,
      poolAddedAt: completedAt,
    ),
    persist: false,
  );
  await store.persistHistory();
  return completedAt;
}

class _PendingUpload {
  _PendingUpload({
    required this.uploadId,
    required this.senderId,
    required this.transferId,
    required this.file,
    required this.fileKey,
    required this.noncePrefix,
    required this.totalSize,
    required this.chunkSize,
    required this.tempPath,
    required this.finalPath,
    required this.fileName,
    required this.mimeType,
    required this.kind,
    required this.createdAt,
  });

  final String uploadId;
  final String senderId;
  final String transferId;
  final RandomAccessFile file;
  final SecretKey fileKey;
  final Uint8List noncePrefix;
  final int totalSize;
  final int chunkSize;
  bool writing = false;
  final String tempPath;
  final String finalPath;
  final String fileName;
  final String mimeType;
  final TransferKind kind;
  final DateTime createdAt;
  int writtenBytes = 0;
  int receivedChunks = 0;
}

class _CompletedUpload {
  const _CompletedUpload({
    required this.senderId,
    required this.transferId,
    required this.completedAt,
  });

  final String senderId;
  final String transferId;
  final DateTime completedAt;
}

typedef ReceiveDirectoryProvider = Future<Directory> Function();

class TransferServer {
  TransferServer({
    required this.crypto,
    required this.store,
    required this.pairing,
    required this.receiveDirectory,
    this.onPeerContact,
    this.onDuplex,
  });

  final CryptoService crypto;
  final PersistentStore store;
  final PairingSessionHolder pairing;
  final ReceiveDirectoryProvider receiveDirectory;
  final void Function(TrustedPeer peer, String address, int port)?
  onPeerContact;
  final void Function(TrustedPeer, WebSocket)? onDuplex;
  final Map<String, _PendingUpload> _uploads = {};
  final Map<String, _CompletedUpload> _completedUploads = {};
  HttpServer? _server;

  int get port => _server?.port ?? 0;

  Future<void> start({int requestedPort = 0}) async {
    _server = await HttpServer.bind(
      InternetAddress.anyIPv4,
      requestedPort,
      shared: false,
    );
    _server!.idleTimeout = const Duration(seconds: 45);
    _server!.listen((request) => unawaited(_handle(request)));
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
    final pending = _uploads.values.toList();
    _uploads.clear();
    for (final upload in pending) {
      try {
        await upload.file.close();
      } catch (_) {}
      await _deleteIfExists(upload.tempPath);
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method == 'GET' && request.uri.path == '/') {
        response.headers.contentType = ContentType.html;
        response.write('''
<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>随传</title>
<style>body{font-family:system-ui;background:#f4f1ea;color:#153d3a;padding:48px 24px}
main{max-width:520px;margin:auto;background:white;padding:32px;border-radius:24px}
code{background:#e7f3f1;padding:4px 8px;border-radius:8px}</style>
<main><h1>随传正在运行</h1><p>请在手机或电脑上打开随传客户端，与
<strong>${_escapeHtml(store.identity.name)}</strong> 配对后传输。</p>
<p>浏览器临时收件页将在下一阶段提供。</p></main></html>''');
        return;
      }

      if (request.method == 'GET' && request.uri.path == '/api/v1/ping') {
        _writeJson(response, HttpStatus.ok, {
          'app': 'suichuan',
          'version': 1,
          'deviceId': store.identity.id,
        });
        return;
      }

      if (request.method == 'GET' && request.uri.path == '/api/v1/info') {
        final session = pairing.validSession();
        _writeJson(response, HttpStatus.ok, {
          'app': 'suichuan',
          'version': 1,
          'deviceId': store.identity.id,
          'name': store.identity.name,
          'platform': store.identity.platform.name,
          'port': port,
          'pairingSession': session?.id,
          'pairingPublicKey': session == null
              ? null
              : base64.encode(session.publicKey.bytes),
          'pairingExpiresAt': session?.expiresAt.millisecondsSinceEpoch,
        });
        return;
      }

      if (request.method == 'POST' && request.uri.path == '/api/v1/pair') {
        await _handlePair(request);
        return;
      }

      if (request.uri.path == '/api/v1/duplex' &&
          onDuplex != null &&
          WebSocketTransformer.isUpgradeRequest(request)) {
        final peer = _authenticatedPeer(request);
        final socket = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        onDuplex!(peer, socket);
        return;
      }

      if (request.method == 'POST' && request.uri.path == '/api/v1/presence') {
        final peer = _authenticatedPeer(request);
        final data = await _readBody(request, limit: 4096);
        final payload = await crypto.decryptJson(
          envelope: _decodeMap(data),
          secretKey: await _sessionKeyFor(peer),
          aad: 'suichuan-presence-v1:${peer.id}:${store.identity.id}',
        );
        _validateTimestamp(payload);
        _peerContact(request, peer, payload);
        _writeJson(response, HttpStatus.ok, {
          'ok': true,
          'duplex': onDuplex != null,
        });
        return;
      }

      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/transfers/text') {
        await _handleText(request);
        return;
      }

      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/transfers/file/init') {
        await _handleFileInit(request);
        return;
      }

      final fileRoute = RegExp(
        r'^/api/v1/transfers/file/([a-f0-9]+)/(status|chunk|complete|cancel)$',
      ).firstMatch(request.uri.path);
      if (request.method == 'POST' && fileRoute != null) {
        await _handleFileOperation(
          request,
          uploadId: fileRoute.group(1)!,
          operation: fileRoute.group(2)!,
        );
        return;
      }

      throw const ProtocolException('接口不存在', statusCode: 404);
    } on ProtocolException catch (error) {
      _safeWriteError(response, error.statusCode, error.message);
    } on SecretBoxAuthenticationError {
      _safeWriteError(response, HttpStatus.unauthorized, '消息认证失败');
    } on FormatException {
      _safeWriteError(response, HttpStatus.badRequest, '消息格式不正确');
    } catch (_) {
      _safeWriteError(response, HttpStatus.internalServerError, '处理传输时发生错误');
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  // Only use the socket's actual remote address and a listening port from
  // validated metadata. The TCP source port is ephemeral and cannot receive.
  void _peerContact(
    HttpRequest request,
    TrustedPeer peer,
    Map<String, dynamic> payload,
  ) {
    final address = request.connectionInfo?.remoteAddress.address;
    final port = payload['senderPort'] ?? peer.port;
    if (address == null || port is! int || port < 1 || port > 65535) return;
    onPeerContact?.call(peer, address, port);
  }

  Future<void> _handlePair(HttpRequest request) async {
    final body = await _readBody(request, limit: 64 * 1024);
    final wrapper = _decodeMap(body);
    final sessionId = _requiredString(wrapper, 'sessionId');
    final session = pairing.validSession();
    if (session == null || session.id != sessionId) {
      throw const ProtocolException('配对窗口已关闭或配对码已过期', statusCode: 410);
    }

    final remotePublicKey = crypto.publicKeyFromBytes(
      base64.decode(_requiredString(wrapper, 'ephemeralPublicKey')),
    );
    final envelope = _requiredMap(wrapper, 'envelope');
    SecretKey pairingKey;
    Map<String, dynamic> payload;
    try {
      pairingKey = await crypto.derivePairingKey(
        localKeyPair: session.keyPair,
        remotePublicKey: remotePublicKey,
        sessionId: session.id,
        pairingCode: session.code,
      );
      payload = await crypto.decryptJson(
        envelope: envelope,
        secretKey: pairingKey,
        aad: 'suichuan-pair-v1:${session.id}',
      );
    } catch (_) {
      final failed = session.withFailedAttempt();
      pairing.current = failed.failedAttempts >= 3 ? null : failed;
      throw const ProtocolException('配对码不正确，请查看接收端当前显示的配对码', statusCode: 401);
    }

    _validateTimestamp(payload);
    final senderId = _requiredString(payload, 'senderId');
    final senderName = _requiredString(payload, 'senderName').trim();
    if (senderId == store.identity.id || senderName.isEmpty) {
      throw const ProtocolException('无效的发送设备');
    }
    final remoteAddress = request.connectionInfo?.remoteAddress.address ?? '';
    final token = base64.encode(crypto.randomBytes(32));
    final peer = TrustedPeer(
      id: senderId,
      name: senderName,
      platform: appPlatformFrom(payload['senderPlatform'] as String?),
      address: remoteAddress,
      port: (payload['senderPort'] as int?) ?? 0,
      token: token,
      publicKey: base64.encode(remotePublicKey.bytes),
      lastSeen: DateTime.now(),
    );
    pairing.current = null;
    await store.upsertPeer(peer);
    _peerContact(request, peer, payload);

    final sessionPublicKey = base64.encode(session.publicKey.bytes);
    final reply = await crypto.encryptJson(
      value: {
        'id': store.identity.id,
        'name': store.identity.name,
        'platform': store.identity.platform.name,
        'publicKey': sessionPublicKey,
        'token': token,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: pairingKey,
      aad: 'suichuan-pair-response-v1:${session.id}',
    );
    _writeJson(request.response, HttpStatus.ok, {'envelope': reply});
  }

  Future<void> _handleText(HttpRequest request) async {
    final body = await _readBody(request, limit: _maxEnvelopeBytes);
    final peer = _authenticatedPeer(request);
    final envelope = _decodeMap(body);
    final sessionKey = await _sessionKeyFor(peer);
    final payload = await crypto.decryptJson(
      envelope: envelope,
      secretKey: sessionKey,
      aad: 'suichuan-text-v1',
    );
    _validateTimestamp(payload);
    if (payload['kind'] != 'text') {
      throw const ProtocolException('不是文字消息');
    }
    final transferId = _requiredString(payload, 'transferId');
    final text = _requiredString(payload, 'text');
    if (text.isEmpty || utf8.encode(text).length > 256 * 1024) {
      throw const ProtocolException('文字内容为空或超过 256 KiB');
    }
    _peerContact(request, peer, payload);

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

    final ack = await crypto.encryptJson(
      value: {
        'ok': true,
        'transferId': transferId,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: sessionKey,
      aad: 'suichuan-text-ack-v1',
    );
    _writeJson(request.response, HttpStatus.ok, ack);
  }

  Future<void> _handleFileInit(HttpRequest request) async {
    final body = await _readBody(request, limit: _maxEnvelopeBytes);
    final peer = _authenticatedPeer(request);
    final envelope = _decodeMap(body);
    final sessionKey = await _sessionKeyFor(peer);
    final payload = await crypto.decryptJson(
      envelope: envelope,
      secretKey: sessionKey,
      aad: 'suichuan-file-init-v1',
    );
    _validateTimestamp(payload);
    if (payload['kind'] != 'file') {
      throw const ProtocolException('不是文件元数据');
    }
    final transferId = _requiredString(payload, 'transferId');
    final size = payload['size'] as int?;
    if (size == null || size < 0 || size > 1024 * 1024 * 1024 * 1024) {
      throw const ProtocolException('文件大小无效');
    }
    _peerContact(request, peer, payload);

    final chunkSize =
        size >= lanChunkSize && payload['maxChunkSize'] == lanChunkSize
        ? lanChunkSize
        : fileChunkSize;
    Map<String, dynamic> makeAck(String uploadId, bool alreadyCompleted) => {
      'ok': true,
      'uploadId': uploadId,
      'chunkSize': _uploads[uploadId]?.chunkSize ?? chunkSize,
      'writtenBytes': _uploads[uploadId]?.writtenBytes ?? 0,
      'alreadyCompleted': alreadyCompleted,
    };

    final existingRecord = store.recordById(transferId);
    if (existingRecord?.status == TransferStatus.completed) {
      final ack = await crypto.encryptJson(
        value: makeAck('', true),
        secretKey: sessionKey,
        aad: 'suichuan-init-ack-v1',
      );
      _writeJson(request.response, HttpStatus.ok, ack);
      return;
    }
    final fileKeyBytes = base64.decode(_requiredString(payload, 'fileKey'));
    final noncePrefix = Uint8List.fromList(
      base64.decode(_requiredString(payload, 'noncePrefix')),
    );
    if (fileKeyBytes.length != 32 || noncePrefix.length != 12) {
      throw const ProtocolException('文件加密参数无效');
    }

    for (final pending in _uploads.values) {
      if (pending.senderId == peer.id && pending.transferId == transferId) {
        // A manual retry can reuse the logical transfer ID with a new key.
        // Never append bytes from that new session to the previous partial file.
        if (!listEquals(pending.noncePrefix, noncePrefix) ||
            pending.totalSize != size ||
            pending.chunkSize != chunkSize ||
            !listEquals(await pending.fileKey.extractBytes(), fileKeyBytes)) {
          if (pending.writing || _uploads[pending.uploadId] != pending) {
            throw const ProtocolException('接收任务仍在处理，请稍后重试', statusCode: 409);
          }
          _uploads.remove(pending.uploadId);
          await pending.file.close();
          await _deleteIfExists(pending.tempPath);
          break;
        }
        final ack = await crypto.encryptJson(
          value: makeAck(pending.uploadId, false),
          secretKey: sessionKey,
          aad: 'suichuan-init-ack-v1',
        );
        _writeJson(request.response, HttpStatus.ok, ack);
        return;
      }
    }

    final rawFileName = _requiredString(payload, 'fileName');
    final fileName = _safeFileName(rawFileName);
    final mimeType = (payload['mimeType'] as String?)?.trim().isNotEmpty == true
        ? (payload['mimeType'] as String).trim()
        : 'application/octet-stream';
    final kind = _fileKind(payload['fileKind'] as String?, fileName, mimeType);
    final directory = await receiveDirectory();
    await directory.create(recursive: true);
    final finalFile = _uniqueDestination(directory, fileName);
    final uploadId = crypto.randomHex(16);
    final tempPath = '${finalFile.path}.$uploadId.part';
    final randomAccessFile = await File(tempPath).open(mode: FileMode.write);
    final pending = _PendingUpload(
      uploadId: uploadId,
      senderId: peer.id,
      transferId: transferId,
      file: randomAccessFile,
      fileKey: SecretKey(fileKeyBytes),
      noncePrefix: noncePrefix,
      totalSize: size,
      chunkSize: chunkSize,
      tempPath: tempPath,
      finalPath: finalFile.path,
      fileName: fileName,
      mimeType: mimeType,
      kind: kind,
      createdAt: DateTime.now(),
    );
    _uploads[uploadId] = pending;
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
    final ack = await crypto.encryptJson(
      value: makeAck(uploadId, false),
      secretKey: sessionKey,
      aad: 'suichuan-init-ack-v1',
    );
    _writeJson(request.response, HttpStatus.ok, ack);
  }

  Future<void> _handleFileOperation(
    HttpRequest request, {
    required String uploadId,
    required String operation,
  }) async {
    final peer = _authenticatedPeer(request);
    final pending = _uploads[uploadId];
    if (pending == null && operation == 'complete') {
      final completed = _completedUploads[uploadId];
      if (completed != null &&
          completed.senderId == peer.id &&
          DateTime.now().difference(completed.completedAt) <
              const Duration(minutes: 10)) {
        final completedKey = await _sessionKeyFor(peer);
        final ack = await crypto.encryptJson(
          value: {
            'ok': true,
            'transferId': completed.transferId,
            'timestamp': completed.completedAt.millisecondsSinceEpoch,
          },
          secretKey: completedKey,
          aad: 'suichuan-complete-ack-v1:$uploadId',
        );
        _writeJson(request.response, HttpStatus.ok, ack);
        return;
      }
    }
    if (pending == null || pending.senderId != peer.id) {
      throw const ProtocolException('上传任务不存在或已结束', statusCode: 404);
    }
    if (operation == 'chunk') {
      final indexText = request.uri.queryParameters['index'];
      final index = int.tryParse(indexText ?? '');
      if (index == null || index < 0) {
        throw const ProtocolException('分块序号无效');
      }
      if (index < pending.receivedChunks) {
        request.response.contentLength = 0;
        request.response.statusCode = HttpStatus.ok;
        return;
      }
      if (index != pending.receivedChunks) {
        throw const ProtocolException(
          '分块顺序不连续',
          statusCode: HttpStatus.conflict,
        );
      }
      if (pending.writing) {
        throw const ProtocolException('分块仍在写入', statusCode: 409);
      }
      pending.writing = true;
      try {
        final body = await _readBody(request, limit: pending.chunkSize + 16);
        if (body.length < 16) {
          throw const ProtocolException('分块密文不完整');
        }
        final clear = await crypto.decryptBytes(
          cipherText: Uint8List.sublistView(body, 16),
          nonce: crypto.chunkNonce(pending.noncePrefix, index),
          macBytes: Uint8List.sublistView(body, 0, 16),
          secretKey: pending.fileKey,
          aad: fileChunkAad(uploadId, index),
        );
        if (clear.isEmpty ||
            clear.length > pending.chunkSize ||
            (clear.length < pending.chunkSize &&
                pending.writtenBytes + clear.length != pending.totalSize) ||
            pending.writtenBytes + clear.length > pending.totalSize) {
          throw const ProtocolException('分块大小与文件声明不一致');
        }
        try {
          await pending.file.writeFrom(clear);
        } on FileSystemException {
          // A short disk write must not shift the next retry.
          await pending.file.setPosition(pending.writtenBytes);
          rethrow;
        }
        pending.writtenBytes += clear.length;
        pending.receivedChunks++;
        store.updateProgress(pending.transferId, pending.writtenBytes);
        request.response.statusCode = HttpStatus.ok;
        return;
      } finally {
        pending.writing = false;
      }
    }

    final sessionKey = await _sessionKeyFor(peer);
    final body = await _readBody(request, limit: 64 * 1024);
    final control = await crypto.decryptJson(
      envelope: _decodeMap(body),
      secretKey: sessionKey,
      aad: 'suichuan-file-$operation-v1:$uploadId',
    );
    _validateTimestamp(control);

    if (operation == 'status') {
      final ack = await crypto.encryptJson(
        value: {
          'ok': true,
          'receivedChunks': pending.receivedChunks,
          'writtenBytes': pending.writtenBytes,
        },
        secretKey: sessionKey,
        aad: 'suichuan-status-ack-v1:$uploadId',
      );
      _writeJson(request.response, HttpStatus.ok, ack);
      return;
    }

    if (pending.writing || _uploads[uploadId] != pending) {
      throw const ProtocolException(
        '接收端正忙，请稍后重试',
        statusCode: HttpStatus.conflict,
      );
    }
    if (operation == 'cancel') {
      _uploads.remove(uploadId);
      await pending.file.close();
      await _deleteIfExists(pending.tempPath);
      final record = store.recordById(pending.transferId);
      if (record != null &&
          record.partialId == uploadId &&
          !record.isTerminal) {
        store.upsertRecord(
          record.copyWith(status: TransferStatus.cancelled, error: '发送方已取消'),
        );
      }
      final ack = await crypto.encryptJson(
        value: {'ok': true},
        secretKey: sessionKey,
        aad: 'suichuan-cancel-ack-v1:$uploadId',
      );
      _writeJson(request.response, HttpStatus.ok, ack);
      return;
    }

    final expectedChunks = pending.totalSize == 0
        ? 0
        : (pending.totalSize / pending.chunkSize).ceil();
    if (pending.writtenBytes != pending.totalSize ||
        pending.receivedChunks != expectedChunks) {
      throw const ProtocolException(
        '文件尚未完整接收，不能完成',
        statusCode: HttpStatus.conflict,
      );
    }
    pending.writing = true;
    late final DateTime completedAt;
    try {
      completedAt = await finishIncomingFile(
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
    _completedUploads[uploadId] = _CompletedUpload(
      senderId: pending.senderId,
      transferId: pending.transferId,
      completedAt: completedAt,
    );
    _completedUploads.removeWhere(
      (_, value) =>
          DateTime.now().difference(value.completedAt) >
          const Duration(minutes: 10),
    );
    final ack = await crypto.encryptJson(
      value: {
        'ok': true,
        'transferId': pending.transferId,
        'timestamp': completedAt.millisecondsSinceEpoch,
      },
      secretKey: sessionKey,
      aad: 'suichuan-complete-ack-v1:$uploadId',
    );
    _writeJson(request.response, HttpStatus.ok, ack);
  }

  TrustedPeer _authenticatedPeer(HttpRequest request) {
    final deviceId = request.headers.value('x-device-id');
    if (deviceId == null) {
      throw const ProtocolException('缺少设备身份', statusCode: 401);
    }
    final peer = store.peerById(deviceId);
    if (peer == null) {
      throw const ProtocolException('设备尚未配对', statusCode: 403);
    }
    return peer;
  }

  Future<SecretKey> _sessionKeyFor(TrustedPeer peer) {
    return crypto.deriveSessionKey(
      sharedToken: peer.token,
      firstDeviceId: store.identity.id,
      secondDeviceId: peer.id,
    );
  }

  Future<Uint8List> _readBody(HttpRequest request, {required int limit}) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in request.timeout(const Duration(seconds: 45))) {
      total += chunk.length;
      if (total > limit) {
        throw const ProtocolException('请求内容过大', statusCode: 413);
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Map<String, dynamic> _decodeMap(List<int> bytes) {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('需要 JSON 对象');
    }
    return decoded;
  }

  Map<String, dynamic> _requiredMap(Map<String, dynamic> source, String key) {
    final value = source[key];
    if (value is! Map) throw FormatException('缺少 $key');
    return Map<String, dynamic>.from(value);
  }

  String _requiredString(Map<String, dynamic> source, String key) {
    final value = source[key];
    if (value is! String || value.isEmpty) {
      throw FormatException('缺少 $key');
    }
    return value;
  }

  void _validateTimestamp(Map<String, dynamic> payload) {
    final value = payload['timestamp'];
    if (value is! int ||
        (DateTime.now().millisecondsSinceEpoch - value).abs() >
            const Duration(minutes: 10).inMilliseconds) {
      throw const ProtocolException('消息已过期，请校准设备时间后重试');
    }
  }

  TransferKind _fileKind(String? declared, String name, String mimeType) {
    if (declared == TransferKind.image.name || mimeType.startsWith('image/')) {
      return TransferKind.image;
    }
    if (declared == TransferKind.video.name || mimeType.startsWith('video/')) {
      return TransferKind.video;
    }
    return TransferKind.file;
  }

  String _safeFileName(String input) {
    var name = input.replaceAll('\\', '/').split('/').last.trim();
    name = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    name = name.replaceAll(RegExp(r'[. ]+$'), '');
    if (name.isEmpty) name = '未命名文件';
    if (name.length > 120) {
      final dot = name.lastIndexOf('.');
      final extension = dot > 0 && name.length - dot <= 16
          ? name.substring(dot)
          : '';
      name = '${name.substring(0, 120 - extension.length)}$extension';
    }
    final stem = name.split('.').first.toUpperCase();
    const reserved = {
      'CON',
      'PRN',
      'AUX',
      'NUL',
      'COM1',
      'COM2',
      'COM3',
      'COM4',
      'LPT1',
      'LPT2',
      'LPT3',
    };
    if (reserved.contains(stem)) name = '_$name';
    return name;
  }

  File _uniqueDestination(Directory directory, String fileName) {
    final separator = Platform.pathSeparator;
    var candidate = File('${directory.path}$separator$fileName');
    if (!candidate.existsSync()) return candidate;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final extension = dot > 0 ? fileName.substring(dot) : '';
    var counter = 1;
    while (candidate.existsSync()) {
      candidate = File('${directory.path}$separator$stem ($counter)$extension');
      counter++;
    }
    return candidate;
  }

  Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  void _writeJson(
    HttpResponse response,
    int statusCode,
    Map<String, dynamic> body,
  ) {
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
  }

  void _safeWriteError(HttpResponse response, int statusCode, String message) {
    try {
      // A default Content-Type does not mean a response has been sent.
      _writeJson(response, statusCode, {'ok': false, 'error': message});
    } on StateError {
      // Headers were already sent, e.g. the client disconnected mid-response.
    } on IOException {
      // The connection was closed before the error could be delivered.
    }
  }

  String _escapeHtml(String value) {
    return const HtmlEscape().convert(value);
  }
}
