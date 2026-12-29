part of 'relay_service.dart';

// One private socket per paired device. Reuse only the encrypted transfer
// messages, never registration, pairing or presence from a public relay.
extension LocalChannel on RelayService {
  Future<void> _endLocalUpload(_PendingRelayUpload pending) async {
    try {
      await pending.file.close();
    } catch (_) {}
    await _deleteIfExists(pending.tempPath);
    final record = store.recordById(pending.transferId);
    if (record != null &&
        record.partialId == pending.uploadId &&
        record.isActive) {
      store.upsertRecord(
        record.copyWith(status: TransferStatus.failed, error: '局域网连接已断开'),
      );
    }
  }

  bool matchesLocal(TrustedPeer? peer) =>
      peer != null &&
      peer.id == _localPeer?.id &&
      peer.token == _localPeer?.token;

  Future<void> runLocal({
    required TrustedPeer peer,
    required WebSocket socket,
    required void Function() onReady,
  }) async {
    _localPeer = peer;
    _socket = socket;
    final frames = StreamIterator<dynamic>(socket);
    try {
      socket.pingInterval = const Duration(seconds: 8);
      final key = await _sessionKey(peer);
      final me = store.identity.id;
      final challenge = crypto.randomHex(32);
      socket.add(challenge);
      Future<String> readHandshake() async {
        if (!await frames.moveNext().timeout(const Duration(seconds: 5))) {
          throw const RelayUnavailable();
        }
        final value = frames.current;
        if (value is! String || value.length > 2048) {
          throw const RelayUnavailable();
        }
        return value;
      }

      final other = await readHandshake();
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(other)) return;
      socket.add(
        jsonEncode(
          await crypto.encryptJson(
            value: {'challenge': other},
            secretKey: key,
            aad: 'suichuan-duplex-v1:$me:${peer.id}',
          ),
        ),
      );
      final proof = await crypto.decryptJson(
        envelope: jsonDecode(await readHandshake()) as Map<String, dynamic>,
        secretKey: key,
        aad: 'suichuan-duplex-v1:${peer.id}:$me',
      );
      if (proof['challenge'] != challenge ||
          _disposed ||
          store.peerById(peer.id)?.token != peer.token) {
        return;
      }
      _status = RelayStatus.connected;
      onReady();
      while (!_disposed && await frames.moveNext()) {
        if (store.peerById(peer.id)?.token != peer.token) break;
        final data = frames.current;
        if (data is List<int>) {
          if (data.length < 85 ||
              data.length > fileChunkSize + 85 ||
              _bytesHex(data.sublist(1, 17)) != peer.id) {
            break;
          }
          await _receiveBinary(Uint8List.fromList(data));
        } else if (data is String && data.length <= 1024 * 1024) {
          final frame = jsonDecode(data);
          if (frame is! Map || frame['type'] != 'relay' || frame['to'] != me) {
            break;
          }
          final message = frame['message'];
          if (message is! Map ||
              !const {
                'request',
                'response',
                'chunk_ack',
              }.contains(message['m'])) {
            break;
          }
          await _handleRelayedMessage({'from': peer.id, 'message': message});
        } else {
          break;
        }
      }
    } on Object {
      // A failed proof or broken socket never creates a usable route.
    } finally {
      dispose();
      await frames.cancel();
    }
  }
}
