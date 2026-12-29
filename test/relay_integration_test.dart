import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/pairing.dart';
import 'package:suichuan/src/persistent_store.dart';
import 'package:suichuan/src/relay_service.dart';
import 'package:suichuan/src/transfer_client.dart';
import 'package:suichuan/src/transfer_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('公网中转完成跨网络配对、文字和分块文件传输', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final fakeRelay = await _FakeRelay.start();
    final crypto = CryptoService();
    final receiverStore = PersistentStore(crypto, keyPrefix: 'relay-receiver');
    final senderStore = PersistentStore(crypto, keyPrefix: 'relay-sender');
    await receiverStore.load();
    await senderStore.load();
    final temp = await Directory.systemTemp.createTemp('suichuan-relay-');
    final receiveDirectory = Directory(
      '${temp.path}${Platform.pathSeparator}pool',
    );
    final receiverPairing = PairingSessionHolder();
    final senderPairing = PairingSessionHolder();
    final receiver = RelayService(
      crypto: crypto,
      store: receiverStore,
      pairing: receiverPairing,
      receiveDirectory: () async => receiveDirectory,
    );
    final sender = RelayService(
      crypto: crypto,
      store: senderStore,
      pairing: senderPairing,
      receiveDirectory: () async => receiveDirectory,
    );
    try {
      await receiver.configure(fakeRelay.url);
      await sender.configure(fakeRelay.url);
      await _waitUntil(() => receiver.isConnected && sender.isConnected);

      final keyPair = await crypto.newEphemeralKeyPair();
      final publicKey = await crypto.publicKeyOf(keyPair);
      const code = 'RELAY234';
      final session = PairingSession(
        id: 'relay-pair-session',
        code: code,
        keyPair: keyPair,
        publicKey: publicKey,
        expiresAt: DateTime.now().add(const Duration(minutes: 2)),
      );
      receiverPairing.current = session;
      receiver.publishPairing(session);
      await _waitUntil(
        () => sender.deviceById(receiverStore.identity.id)?.pairingOpen == true,
      );

      final presence = sender.deviceById(receiverStore.identity.id)!;
      final target = DiscoveredDevice(
        id: presence.id,
        name: presence.name,
        platform: presence.platform,
        address: 'relay',
        port: 0,
        lastSeen: DateTime.now(),
        pairingSession: presence.pairingSession,
        pairingPublicKey: presence.pairingPublicKey,
        pairingExpiresAt: presence.pairingExpiresAt,
      );
      final paired = await sender.pair(target: target, pairingCode: code);
      expect(receiverStore.peerById(senderStore.identity.id), isNotNull);
      final peer = TrustedPeer(
        id: paired.id,
        name: paired.name,
        platform: paired.platform,
        address: 'relay',
        port: 0,
        token: paired.token,
        publicKey: paired.publicKey,
        lastSeen: DateTime.now(),
      );

      const text = '校园网隔离也能收到的加密文字';
      final textId = crypto.randomHex(16);
      await sender.sendText(peer: peer, transferId: textId, text: text);
      final receivedText = receiverStore.recordById(textId);
      expect(receivedText?.text, text);
      expect(receivedText?.status, TransferStatus.completed);

      final source = File('${temp.path}${Platform.pathSeparator}video.bin');
      final bytes = Uint8List.fromList(
        List<int>.generate(720 * 1024 + 91, (index) => (index * 17) % 256),
      );
      await source.writeAsBytes(bytes, flush: true);
      final fileId = crypto.randomHex(16);
      final job = TransferJob();
      final progress = <int>[];
      var pausedOnce = false;
      await sender.sendFile(
        peer: peer,
        transferId: fileId,
        filePath: source.path,
        kind: TransferKind.video,
        job: job,
        onProgress: (value) {
          progress.add(value);
          if (!pausedOnce && value >= fileChunkSize) {
            pausedOnce = true;
            job.pause();
            unawaited(fakeRelay.drop(senderStore.identity.id));
            Future<void>.delayed(
              const Duration(milliseconds: 1400),
              job.resume,
            );
          }
        },
      );

      final receivedFile = receiverStore.recordById(fileId);
      expect(receivedFile?.status, TransferStatus.completed);
      expect(receivedFile?.inPool, isTrue);
      expect(
        await File(receivedFile!.filePath!).readAsBytes(),
        orderedEquals(bytes),
      );
      expect(progress.last, bytes.length);
    } finally {
      receiver.dispose();
      sender.dispose();
      await fakeRelay.close();
      await temp.delete(recursive: true);
    }
  });
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition was not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

class _FakeRelay {
  _FakeRelay(this.http, this.sockets);

  final HttpServer http;
  final Map<String, WebSocket> sockets;
  final Map<String, Map<String, dynamic>> profiles = {};

  String get url => 'ws://${http.address.address}:${http.port}/ws';

  static Future<_FakeRelay> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <String, WebSocket>{};
    final relay = _FakeRelay(http, sockets);
    http.listen((request) async {
      if (request.uri.path != '/ws' ||
          !WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      String? deviceId;
      socket.listen((data) async {
        if (data is List<int>) {
          if (data.length < 33) return;
          final recipient = data
              .sublist(17, 33)
              .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
              .join();
          sockets[recipient]?.add(data);
          return;
        }
        final decoded = jsonDecode(data as String) as Map<String, dynamic>;
        if (decoded['type'] == 'register') {
          deviceId = decoded['deviceId'] as String;
          sockets[deviceId!] = socket;
          relay.profiles[deviceId!] = {
            'id': deviceId,
            'name': decoded['name'],
            'platform': decoded['platform'],
          };
          socket.add(jsonEncode({'type': 'registered', 'deviceId': deviceId}));
          relay.broadcastPresence();
        } else if (decoded['type'] == 'presence_update') {
          if (deviceId == null) return;
          relay.profiles[deviceId!]!.addAll({
            'pairingSession': decoded['pairingSession'] ?? '',
            'pairingPublicKey': decoded['pairingPublicKey'] ?? '',
            'pairingExpiresAt': decoded['pairingExpiresAt'] ?? 0,
          });
          relay.broadcastPresence();
        } else if (decoded['type'] == 'relay') {
          if (deviceId == null) return;
          sockets[decoded['to']]?.add(
            jsonEncode({
              'type': 'relay',
              'from': deviceId,
              'message': decoded['message'],
            }),
          );
        }
      }, onDone: () {
        if (deviceId != null && identical(sockets[deviceId], socket)) {
          sockets.remove(deviceId);
          relay.profiles.remove(deviceId);
          relay.broadcastPresence();
        }
      });
    });
    return relay;
  }

  void broadcastPresence() {
    final payload = jsonEncode({
      'type': 'presence',
      'devices': profiles.values.toList(),
    });
    for (final socket in sockets.values) {
      socket.add(payload);
    }
  }

  Future<void> close() async {
    // Disconnect callbacks must not broadcast to other closing sockets.
    final closing = sockets.values.toList();
    sockets.clear();
    for (final socket in closing) {
      await socket.close();
    }
    await http.close(force: true);
  }

  Future<void> drop(String deviceId) async {
    final socket = sockets.remove(deviceId);
    profiles.remove(deviceId);
    await socket?.close(WebSocketStatus.goingAway, 'simulate network switch');
    broadcastPresence();
  }
}
