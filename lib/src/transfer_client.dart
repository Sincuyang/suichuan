import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

import 'crypto_service.dart';
import 'models.dart';
import 'transfer_server.dart';

class TransferCancelled implements Exception {
  const TransferCancelled();
}

class TransferJob {
  bool _paused = false;
  bool _cancelled = false;

  bool get paused => _paused;
  bool get cancelled => _cancelled;

  void pause() {
    if (!_cancelled) _paused = true;
  }

  void resume() {
    _paused = false;
  }

  void cancel() {
    _cancelled = true;
    _paused = false;
  }

  Future<void> checkpoint() async {
    while (_paused && !_cancelled) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (_cancelled) throw const TransferCancelled();
  }
}

class PairedDevice {
  const PairedDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.address,
    required this.port,
    required this.token,
    required this.publicKey,
  });

  final String id;
  final String name;
  final AppPlatform platform;
  final String address;
  final int port;
  final String token;
  final String publicKey;
}

class _HttpResult {
  const _HttpResult(this.statusCode, this.bytes);
  final int statusCode;
  final List<int> bytes;

  String get text => utf8.decode(bytes, allowMalformed: true);
}

class TransferClient {
  TransferClient({required this.crypto, required this.localDeviceId});

  final CryptoService crypto;
  final String localDeviceId;
  int listeningPort = 0;
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 20)
    ..findProxy = (_) => 'DIRECT';

  Future<PairedDevice> pair({
    required DiscoveredDevice target,
    required String pairingCode,
  }) async {
    final sessionId = target.pairingSession;
    final publicKey = target.pairingPublicKey;
    if (sessionId == null || publicKey == null) {
      throw const ProtocolException('对方当前没有开启配对窗口');
    }
    final remotePublicKey = crypto.publicKeyFromBytes(base64.decode(publicKey));
    final localKeyPair = await crypto.newEphemeralKeyPair();
    final localPublicKey = await crypto.publicKeyOf(localKeyPair);
    final pairingKey = await crypto.derivePairingKey(
      localKeyPair: localKeyPair,
      remotePublicKey: remotePublicKey,
      sessionId: sessionId,
      pairingCode: pairingCode,
    );
    final encrypted = await crypto.encryptJson(
      value: {
        'senderId': localDeviceId,
        'senderName': _localName,
        'senderPlatform': currentPlatform().name,
        'senderPort': listeningPort,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: pairingKey,
      aad: 'suichuan-pair-v1:$sessionId',
    );
    final result = await _requestJson(
      method: 'POST',
      uri: _uri(target.address, target.port, '/api/v1/pair'),
      body: {
        'sessionId': sessionId,
        'ephemeralPublicKey': base64.encode(localPublicKey.bytes),
        'envelope': encrypted,
      },
    );
    if (result.statusCode != HttpStatus.ok) {
      throw ProtocolException(
        _errorFrom(result),
        statusCode: result.statusCode,
      );
    }
    try {
      final response = jsonDecode(result.text) as Map<String, dynamic>;
      final envelope = Map<String, dynamic>.from(response['envelope'] as Map);
      final payload = await crypto.decryptJson(
        envelope: envelope,
        secretKey: pairingKey,
        aad: 'suichuan-pair-response-v1:$sessionId',
      );
      return PairedDevice(
        id: payload['id'] as String,
        name: payload['name'] as String,
        platform: appPlatformFrom(payload['platform'] as String?),
        address: target.address,
        port: target.port,
        token: payload['token'] as String,
        publicKey: payload['publicKey'] as String,
      );
    } on ProtocolException {
      rethrow;
    } catch (_) {
      throw const ProtocolException('对方返回的配对信息无法验证');
    }
  }

  String _localName = '随传设备';

  set localName(String value) => _localName = value;

  // One-way UDP discovery is common on hotspots. Tell an already paired
  // receiver where it can reach us even if it missed our broadcasts.
  Future<bool> announceTo(TrustedPeer peer, DiscoveredDevice device) async {
    if (listeningPort == 0) return false;
    try {
      final envelope = await crypto.encryptJson(
        value: {
          'senderPort': listeningPort,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        },
        secretKey: await _sessionKey(peer),
        aad: 'suichuan-presence-v1:$localDeviceId:${peer.id}',
      );
      final response = await _requestJson(
        method: 'POST',
        uri: _uri(device.address, device.port, '/api/v1/presence'),
        headers: {'x-device-id': localDeviceId},
        body: envelope,
        timeout: const Duration(seconds: 3),
      );
      if (response.statusCode != HttpStatus.ok) return false;
      final reply = jsonDecode(response.text);
      return reply is Map && reply['duplex'] == true;
    } on Exception {
      // Older peers may not support this hint. Normal transfers still work.
      return false;
    }
  }

  Future<bool> canReach(String id, String address, int port) async {
    try {
      final result = await _requestJson(
        method: 'GET',
        uri: _uri(address, port, '/api/v1/ping'),
        timeout: const Duration(seconds: 3),
      );
      if (result.statusCode != HttpStatus.ok) return false;
      final reply = jsonDecode(result.text);
      return reply is Map &&
          reply['app'] == 'suichuan' &&
          reply['deviceId'] == id;
    } on Exception {
      return false;
    }
  }

  Future<void> sendText({
    required TrustedPeer peer,
    required String address,
    required int port,
    required String transferId,
    required String text,
  }) async {
    final sessionKey = await _sessionKey(peer);
    final envelope = await crypto.encryptJson(
      value: {
        'kind': 'text',
        'senderPort': listeningPort,
        'transferId': transferId,
        'text': text,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: sessionKey,
      aad: 'suichuan-text-v1',
    );
    final result = await _requestJson(
      method: 'POST',
      uri: _uri(address, port, '/api/v1/transfers/text'),
      headers: {'x-device-id': localDeviceId},
      body: envelope,
      timeout: const Duration(seconds: 20),
    );
    if (result.statusCode != HttpStatus.ok) {
      throw ProtocolException(
        _errorFrom(result),
        statusCode: result.statusCode,
      );
    }
    try {
      final ack = await crypto.decryptJson(
        envelope: jsonDecode(result.text) as Map<String, dynamic>,
        secretKey: sessionKey,
        aad: 'suichuan-text-ack-v1',
      );
      if (ack['ok'] != true || ack['transferId'] != transferId) {
        throw const ProtocolException('文字消息未被对方确认');
      }
    } on ProtocolException {
      rethrow;
    } catch (_) {
      throw const ProtocolException('对方的确认消息无法验证');
    }
  }

  Future<void> sendFile({
    required TrustedPeer peer,
    required String address,
    required int port,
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
    final noncePrefix = crypto.fileNoncePrefix();
    final fileKeyBytes = await fileKey.extractBytes();
    final initEnvelope = await crypto.encryptJson(
      value: {
        'kind': 'file',
        'senderPort': listeningPort,
        'maxChunkSize': lanChunkSize,
        'transferId': transferId,
        'fileName': fileName,
        'size': size,
        'fileKind': kind.name,
        'mimeType': mimeType,
        'fileKey': base64.encode(fileKeyBytes),
        'noncePrefix': base64.encode(noncePrefix),
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: sessionKey,
      aad: 'suichuan-file-init-v1',
    );
    final initResult = await _requestJson(
      method: 'POST',
      uri: _uri(address, port, '/api/v1/transfers/file/init'),
      headers: {'x-device-id': localDeviceId},
      body: initEnvelope,
      timeout: const Duration(seconds: 20),
    );
    if (initResult.statusCode != HttpStatus.ok) {
      throw ProtocolException(
        _errorFrom(initResult),
        statusCode: initResult.statusCode,
      );
    }
    Map<String, dynamic> initAck;
    try {
      initAck = await crypto.decryptJson(
        envelope: jsonDecode(initResult.text) as Map<String, dynamic>,
        secretKey: sessionKey,
        aad: 'suichuan-init-ack-v1',
      );
    } catch (_) {
      throw const ProtocolException('文件初始化确认无法验证');
    }
    if (initAck['ok'] != true) {
      throw const ProtocolException('对方拒绝接收文件');
    }
    if (initAck['alreadyCompleted'] == true) {
      onProgress(size);
      return;
    }
    final uploadId = initAck['uploadId'] as String;
    final chunkSize = initAck['chunkSize'] as int;
    if (chunkSize != fileChunkSize && chunkSize != lanChunkSize) {
      throw const ProtocolException('接收端分块大小不受支持');
    }

    try {
      await job.checkpoint();
      var transmitted =
          (initAck['writtenBytes'] as int?) ??
          await _queryReceived(
            peer: peer,
            sessionKey: sessionKey,
            address: address,
            port: port,
            uploadId: uploadId,
          );
      if (transmitted < 0 ||
          transmitted > size ||
          (transmitted != size && transmitted % chunkSize != 0)) {
        throw const ProtocolException('接收端续传位置无效');
      }
      onProgress(transmitted);
      var position = 0;
      final input = await source.open();
      try {
        while (transmitted < size) {
          await job.checkpoint();
          final index = transmitted ~/ chunkSize;
          final length = min(chunkSize, size - transmitted);
          if (position != transmitted) await input.setPosition(transmitted);
          final clear = await input.read(length);
          position = transmitted + clear.length;
          if (clear.length != length) {
            throw const ProtocolException('发送期间源文件发生变化');
          }
          final nonce = crypto.chunkNonce(noncePrefix, index);
          final box = await crypto.encryptBytes(
            clearBytes: clear,
            secretKey: fileKey,
            nonce: nonce,
            aad: fileChunkAad(uploadId, index),
          );
          final body = Uint8List(16 + box.cipherText.length);
          body.setRange(0, 16, box.mac.bytes);
          body.setRange(16, body.length, box.cipherText);
          final uri = _uri(
            address,
            port,
            '/api/v1/transfers/file/$uploadId/chunk?index=$index',
          );
          var retries = 0;
          while (true) {
            await job.checkpoint();
            try {
              _HttpResult result;
              try {
                result = await _requestBytes(
                  method: 'POST',
                  uri: uri,
                  headers: {'x-device-id': localDeviceId},
                  body: body,
                  timeout: const Duration(seconds: 40),
                );
              } on SocketException {
                throw const _RetryableTransferError();
              } on TimeoutException {
                throw const _RetryableTransferError();
              } on HttpException {
                throw const _RetryableTransferError();
              }
              if (result.statusCode >= 200 && result.statusCode < 300) {
                transmitted += clear.length;
                onProgress(transmitted);
                break;
              }
              if (result.statusCode == HttpStatus.conflict) {
                final before = transmitted;
                try {
                  transmitted = await _queryReceived(
                    peer: peer,
                    sessionKey: sessionKey,
                    address: address,
                    port: port,
                    uploadId: uploadId,
                  );
                } on SocketException {
                  throw const _RetryableTransferError();
                } on TimeoutException {
                  throw const _RetryableTransferError();
                }
                if (transmitted == before) {
                  throw const _RetryableTransferError();
                }
                onProgress(transmitted);
                break;
              }
              if (result.statusCode >= 500) {
                throw const _RetryableTransferError();
              }
              throw ProtocolException(
                _errorFrom(result),
                statusCode: result.statusCode,
              );
            } on _RetryableTransferError {
              retries++;
              if (retries > 6) rethrow;
              await _retryDelay(job, retries);
              try {
                final confirmed = await _queryReceived(
                  peer: peer,
                  sessionKey: sessionKey,
                  address: address,
                  port: port,
                  uploadId: uploadId,
                );
                if (confirmed > transmitted) {
                  transmitted = confirmed;
                  onProgress(transmitted);
                  break;
                }
              } catch (_) {
                if (job.cancelled) throw const TransferCancelled();
              }
            }
          }
        }
      } finally {
        await input.close();
      }
      await job.checkpoint();
      await _completeFile(
        peer: peer,
        sessionKey: sessionKey,
        address: address,
        port: port,
        uploadId: uploadId,
        transferId: transferId,
      );
      onProgress(size);
    } on TransferCancelled {
      await _cancelRemote(
        peer: peer,
        sessionKey: sessionKey,
        address: address,
        port: port,
        uploadId: uploadId,
      );
      rethrow;
    } on _RetryableTransferError {
      await _cancelRemote(
        peer: peer,
        sessionKey: sessionKey,
        address: address,
        port: port,
        uploadId: uploadId,
      );
      throw const ProtocolException('网络多次中断，文件未能完整发送');
    } on SocketException {
      await _cancelRemote(
        peer: peer,
        sessionKey: sessionKey,
        address: address,
        port: port,
        uploadId: uploadId,
      );
      throw const ProtocolException('无法连接接收设备，请确认双方仍在同一网络');
    } on TimeoutException {
      await _cancelRemote(
        peer: peer,
        sessionKey: sessionKey,
        address: address,
        port: port,
        uploadId: uploadId,
      );
      throw const ProtocolException('连接接收设备超时');
    } on ProtocolException {
      rethrow;
    } on HttpException catch (error) {
      throw ProtocolException('传输连接中断：${error.message}');
    } catch (_) {
      throw const ProtocolException('发送文件时发生错误');
    }
  }

  Future<int> _queryReceived({
    required TrustedPeer peer,
    required SecretKey sessionKey,
    required String address,
    required int port,
    required String uploadId,
  }) async {
    final envelope = await crypto.encryptJson(
      value: {'timestamp': DateTime.now().millisecondsSinceEpoch},
      secretKey: sessionKey,
      aad: 'suichuan-file-status-v1:$uploadId',
    );
    final result = await _requestJson(
      method: 'POST',
      uri: _uri(address, port, '/api/v1/transfers/file/$uploadId/status'),
      headers: {'x-device-id': localDeviceId},
      body: envelope,
    );
    if (result.statusCode != HttpStatus.ok) {
      if (result.statusCode >= 500) throw const _RetryableTransferError();
      throw ProtocolException(
        _errorFrom(result),
        statusCode: result.statusCode,
      );
    }
    final ack = await crypto.decryptJson(
      envelope: jsonDecode(result.text) as Map<String, dynamic>,
      secretKey: sessionKey,
      aad: 'suichuan-status-ack-v1:$uploadId',
    );
    final written = ack['writtenBytes'];
    if (written is! int || written < 0) {
      throw const ProtocolException('对方返回了无效的续传位置');
    }
    return written;
  }

  Future<void> _completeFile({
    required TrustedPeer peer,
    required SecretKey sessionKey,
    required String address,
    required int port,
    required String uploadId,
    required String transferId,
  }) async {
    final envelope = await crypto.encryptJson(
      value: {
        'transferId': transferId,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: sessionKey,
      aad: 'suichuan-file-complete-v1:$uploadId',
    );
    Object? lastError;
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        final result = await _requestJson(
          method: 'POST',
          uri: _uri(address, port, '/api/v1/transfers/file/$uploadId/complete'),
          headers: {'x-device-id': localDeviceId},
          body: envelope,
          timeout: const Duration(seconds: 30),
        );
        if (result.statusCode != HttpStatus.ok) {
          throw ProtocolException(
            _errorFrom(result),
            statusCode: result.statusCode,
          );
        }
        final ack = await crypto.decryptJson(
          envelope: jsonDecode(result.text) as Map<String, dynamic>,
          secretKey: sessionKey,
          aad: 'suichuan-complete-ack-v1:$uploadId',
        );
        if (ack['ok'] != true || ack['transferId'] != transferId) {
          throw const ProtocolException('文件完成确认不匹配');
        }
        return;
      } on SocketException catch (error) {
        lastError = error;
      } on TimeoutException catch (error) {
        lastError = error;
      } on HttpException catch (error) {
        lastError = error;
      }
      await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
    }
    throw ProtocolException('文件已发出，但未能确认对方保存结果：$lastError');
  }

  Future<void> _cancelRemote({
    required TrustedPeer peer,
    required SecretKey sessionKey,
    required String address,
    required int port,
    required String uploadId,
  }) async {
    try {
      final envelope = await crypto.encryptJson(
        value: {'timestamp': DateTime.now().millisecondsSinceEpoch},
        secretKey: sessionKey,
        aad: 'suichuan-file-cancel-v1:$uploadId',
      );
      await _requestJson(
        method: 'POST',
        uri: _uri(address, port, '/api/v1/transfers/file/$uploadId/cancel'),
        headers: {'x-device-id': localDeviceId},
        body: envelope,
        timeout: const Duration(seconds: 4),
      );
    } catch (_) {}
  }

  Future<SecretKey> _sessionKey(TrustedPeer peer) {
    return crypto.deriveSessionKey(
      sharedToken: peer.token,
      firstDeviceId: localDeviceId,
      secondDeviceId: peer.id,
    );
  }

  Future<_HttpResult> _requestJson({
    required String method,
    required Uri uri,
    Map<String, dynamic>? body,
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 15),
  }) {
    return _requestBytes(
      method: method,
      uri: uri,
      body: body == null ? null : utf8.encode(jsonEncode(body)),
      headers: {
        if (body != null) 'content-type': 'application/json',
        ...?headers,
      },
      timeout: timeout,
    );
  }

  Future<_HttpResult> _requestBytes({
    required String method,
    required Uri uri,
    List<int>? body,
    Map<String, String>? headers,
    required Duration timeout,
  }) async {
    try {
      final request = await _http.openUrl(method, uri);
      request.followRedirects = false;
      headers?.forEach(request.headers.set);
      if (body != null) {
        request.headers.contentType = ContentType.binary;
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close().timeout(
        timeout,
        onTimeout: () {
          request.abort();
          throw TimeoutException('设备响应超时', timeout);
        },
      );
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timeout)) {
        builder.add(chunk);
        if (builder.length > 1024 * 1024) {
          throw const ProtocolException('对方返回内容过大');
        }
      }
      return _HttpResult(response.statusCode, builder.takeBytes());
    } on SocketException {
      rethrow;
    } on TimeoutException {
      rethrow;
    } on HttpException {
      rethrow;
    }
  }

  Uri _uri(String address, int port, String path) {
    final parsed = Uri.parse(path);
    return Uri(
      scheme: 'http',
      host: address,
      port: port,
      path: parsed.path,
      query: parsed.hasQuery ? parsed.query : null,
    );
  }

  String _errorFrom(_HttpResult result) {
    try {
      final value = jsonDecode(result.text);
      if (value is Map && value['error'] is String) {
        return value['error'] as String;
      }
    } catch (_) {}
    return '对方返回错误 ${result.statusCode}';
  }

  Future<void> _retryDelay(TransferJob job, int attempt) async {
    final total = Duration(milliseconds: min(4000, 250 * (1 << attempt)));
    final slices = total.inMilliseconds ~/ 100;
    for (var index = 0; index < slices; index++) {
      if (job.cancelled) throw const TransferCancelled();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  String _mimeType(String fileName) {
    final extension = p.extension(fileName).toLowerCase();
    return switch (extension) {
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.png' => 'image/png',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      '.heic' || '.heif' => 'image/heic',
      '.mp4' => 'video/mp4',
      '.mov' => 'video/quicktime',
      '.mkv' => 'video/x-matroska',
      '.webm' => 'video/webm',
      '.pdf' => 'application/pdf',
      '.txt' => 'text/plain',
      '.zip' => 'application/zip',
      _ => 'application/octet-stream',
    };
  }

  void dispose() {
    _http.close(force: true);
  }
}

class _RetryableTransferError implements Exception {
  const _RetryableTransferError();
}
