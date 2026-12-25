import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/pairing.dart';
import 'package:suichuan/src/persistent_store.dart';
import 'package:suichuan/src/transfer_client.dart';
import 'package:suichuan/src/transfer_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('两台设备完成加密配对、文字发送和分块续传', () async {
    // flutter_test 默认拦截 HTTP；这是本机真实回环集成测试，需要恢复网络实现。
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final crypto = CryptoService();
    final receiverStore = PersistentStore(crypto, keyPrefix: 'receiver-test');
    final senderStore = PersistentStore(crypto, keyPrefix: 'sender-test');
    await receiverStore.load();
    await senderStore.load();

    final temp = await Directory.systemTemp.createTemp('suichuan-test-');
    final receiveDirectory = Directory('${temp.path}${Platform.pathSeparator}pool');
    final pairing = PairingSessionHolder();
    final receiverKeyPair = await crypto.newEphemeralKeyPair();
    final receiverPublicKey = await crypto.publicKeyOf(receiverKeyPair);
    const code = 'ABCD2345';
    pairing.current = PairingSession(
      id: 'pair-session-test',
      code: code,
      keyPair: receiverKeyPair,
      publicKey: receiverPublicKey,
      expiresAt: DateTime.now().add(const Duration(minutes: 2)),
    );
    final server = TransferServer(
      crypto: crypto,
      store: receiverStore,
      pairing: pairing,
      receiveDirectory: () async => receiveDirectory,
    );
    await server.start();
    final client = TransferClient(
      crypto: crypto,
      localDeviceId: senderStore.identity.id,
    )..localName = '测试手机';

    try {
      final infoClient = HttpClient();
      final infoRequest = await infoClient.getUrl(
        Uri(
          scheme: 'http',
          host: InternetAddress.loopbackIPv4.address,
          port: server.port,
          path: '/api/v1/info',
        ),
      );
      final infoResponse = await infoRequest.close();
      final info = jsonDecode(await infoResponse.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      infoClient.close(force: true);
      expect(info['deviceId'], receiverStore.identity.id);
      expect(info['pairingSession'], pairing.current!.id);
      expect(info['pairingPublicKey'], base64.encode(receiverPublicKey.bytes));

      final target = DiscoveredDevice(
        id: receiverStore.identity.id,
        name: receiverStore.identity.name,
        platform: receiverStore.identity.platform,
        address: InternetAddress.loopbackIPv4.address,
        port: server.port,
        lastSeen: DateTime.now(),
        pairingSession: pairing.current!.id,
        pairingPublicKey: base64.encode(receiverPublicKey.bytes),
        pairingExpiresAt: pairing.current!.expiresAt.millisecondsSinceEpoch,
      );
      final paired = await client.pair(target: target, pairingCode: code);
      expect(pairing.current, isNull);
      expect(receiverStore.peerById(senderStore.identity.id), isNotNull);
      expect(paired.id, receiverStore.identity.id);

      final senderViewOfReceiver = TrustedPeer(
        id: paired.id,
        name: paired.name,
        platform: paired.platform,
        address: target.address,
        port: target.port,
        token: paired.token,
        publicKey: paired.publicKey,
        lastSeen: DateTime.now(),
      );

      const text = '这是一条经过端到端加密的测试文字\n第二行';
      final textId = crypto.randomHex(16);
      await client.sendText(
        peer: senderViewOfReceiver,
        address: target.address,
        port: target.port,
        transferId: textId,
        text: text,
      );
      final receivedText = receiverStore.recordById(textId);
      expect(receivedText, isNotNull);
      expect(receivedText!.text, text);
      expect(receivedText.status, TransferStatus.completed);

      final sourceFile = File(
        '${temp.path}${Platform.pathSeparator}大文件.bin',
      );
      final bytes = Uint8List.fromList(
        List<int>.generate(700 * 1024 + 137, (index) => (index * 31) % 256),
      );
      await sourceFile.writeAsBytes(bytes, flush: true);
      final fileId = crypto.randomHex(16);
      final job = TransferJob();
      final progress = <int>[];
      var pausedOnce = false;
      await client.sendFile(
        peer: senderViewOfReceiver,
        address: target.address,
        port: target.port,
        transferId: fileId,
        filePath: sourceFile.path,
        kind: TransferKind.file,
        job: job,
        onProgress: (transferred) {
          progress.add(transferred);
          if (!pausedOnce && transferred >= fileChunkSize) {
            pausedOnce = true;
            job.pause();
            Future<void>.delayed(const Duration(milliseconds: 180), job.resume);
          }
        },
      );

      final receivedFileRecord = receiverStore.recordById(fileId);
      expect(receivedFileRecord, isNotNull);
      expect(receivedFileRecord!.status, TransferStatus.completed);
      expect(receivedFileRecord.inPool, isTrue);
      expect(receivedFileRecord.transferred, bytes.length);
      final savedFile = File(receivedFileRecord.filePath!);
      expect(await savedFile.exists(), isTrue);
      expect(await savedFile.readAsBytes(), orderedEquals(bytes));
      expect(progress.last, bytes.length);
      expect(progress.any((value) => value > fileChunkSize), isTrue);
    } finally {
      client.dispose();
      await server.close();
      await temp.delete(recursive: true);
    }
  });
}
