import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/pairing.dart';
import 'package:suichuan/src/persistent_store.dart';
import 'package:suichuan/src/transfer_client.dart';
import 'package:suichuan/src/transfer_server.dart';

// Emulate v1 metadata on the wire, including the extra status lookup.
class _LegacyEnvelope extends CryptoService {
  @override
  Future<Map<String, String>> encryptJson({
    required Map<String, dynamic> value,
    required SecretKey secretKey,
    required String aad,
  }) {
    final legacy = Map<String, dynamic>.of(value);
    if (aad == 'suichuan-file-init-v1') legacy.remove('maxChunkSize');
    return super.encryptJson(value: legacy, secretKey: secretKey, aad: aad);
  }

  @override
  Future<Map<String, dynamic>> decryptJson({
    required Map<String, dynamic> envelope,
    required SecretKey secretKey,
    required String aad,
  }) async {
    final data = await super.decryptJson(
      envelope: envelope,
      secretKey: secretKey,
      aad: aad,
    );
    if (aad == 'suichuan-init-ack-v1') data.remove('writtenBytes');
    return data;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('接收端无法保存时清理碎片，保留失败状态', () async {
    SharedPreferences.setMockInitialValues({});
    final store = PersistentStore(CryptoService(), keyPrefix: 'save-failure');
    await store.load();
    final root = await Directory.systemTemp.createTemp('suichuan-incomplete-');
    addTearDown(() => root.delete(recursive: true));
    final temp = File('${root.path}/incoming.part');
    final handle = await temp.open(mode: FileMode.write);
    await handle.writeString('abc');
    store.upsertRecord(
      TransferRecord(
        id: 'incoming',
        partialId: 'upload',
        direction: TransferDirection.received,
        peerId: 'phone',
        peerName: 'phone',
        kind: TransferKind.file,
        status: TransferStatus.receiving,
        size: 3,
        createdAt: DateTime.now(),
      ),
    );
    await expectLater(
      finishIncomingFile(
        store: store,
        transferId: 'incoming',
        uploadId: 'upload',
        handle: handle,
        tempPath: temp.path,
        finalPath: '${root.path}/missing/target.txt',
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(store.history.single.status, TransferStatus.failed);
    expect(store.history.single.inPool, isFalse);
    expect(await temp.exists(), isFalse);
  });

  test('同名文件同时落盘互不覆盖', () async {
    final root = await Directory.systemTemp.createTemp('suichuan-duplicate-');
    addTearDown(() => root.delete(recursive: true));
    final target = File('${root.path}/临时.bin');
    final first = await File('${root.path}/a.part').writeAsString('a');
    final second = await File('${root.path}/b.part').writeAsString('b');
    final saved = await Future.wait([
      commitIncomingFile(first, target),
      commitIncomingFile(second, target),
    ]);
    expect(saved[0].path, isNot(saved[1].path));
    expect(await saved[0].readAsString(), 'a');
    expect(await saved[1].readAsString(), 'b');
  });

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
    final receiveDirectory = Directory(
      '${temp.path}${Platform.pathSeparator}pool',
    );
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
      final info = jsonDecode(
        await infoResponse.transform(utf8.decoder).join(),
      ) as Map<String, dynamic>;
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

      final sourceFile = File('${temp.path}${Platform.pathSeparator}大文件.bin');
      final bytes = Uint8List.fromList(
        List<int>.generate(
          2 * lanChunkSize + 137,
          (index) => (index * 31) % 256,
        ),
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
      expect(progress.where((n) => n > 0).first, lanChunkSize);
      // Drop the first successful chunk ACK after the receiver has committed
      // the bytes. The sender must query the offset and skip that chunk.
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final upstream = HttpClient();
      var dropped = false;
      var firstChunks = 0;
      var queried = false;
      proxy.listen((request) async {
        final uri = request.uri;
        final forward = await upstream.openUrl(
          request.method,
          uri.replace(scheme: 'http', host: target.address, port: target.port),
        );
        forward.headers.set('x-device-id', senderStore.identity.id);
        await forward.addStream(request);
        final ack = await forward.close();
        if (uri.path.endsWith('/status')) queried = true;
        if (uri.path.endsWith('/chunk') &&
            uri.queryParameters['index'] == '0') {
          firstChunks++;
          if (!dropped && ack.statusCode == 200) {
            dropped = true;
            await ack.drain<void>();
            (await request.response.detachSocket(writeHeaders: false))
                .destroy();
            return;
          }
        }
        request.response.statusCode = ack.statusCode;
        await ack.pipe(request.response);
      });
      try {
        final interruptedId = crypto.randomHex(16);
        await client.sendFile(
          peer: senderViewOfReceiver,
          address: target.address,
          port: proxy.port,
          transferId: interruptedId,
          filePath: sourceFile.path,
          kind: TransferKind.file,
          job: TransferJob(),
          onProgress: (_) {},
        );
        expect(dropped, isTrue);
        expect(queried, isTrue);
        expect(firstChunks, 1);
        final received = receiverStore.recordById(interruptedId)!;
        expect(received.status, TransferStatus.completed);
        expect(
          await File(received.filePath!).readAsBytes(),
          orderedEquals(bytes),
        );
      } finally {
        await proxy.close(force: true);
        upstream.close(force: true);
      }
      final legacy = TransferClient(
        crypto: _LegacyEnvelope(),
        localDeviceId: senderStore.identity.id,
      );
      try {
        final oldProgress = <int>[];
        final oldId = crypto.randomHex(16);
        await legacy.sendFile(
          peer: senderViewOfReceiver,
          address: target.address,
          port: target.port,
          transferId: oldId,
          filePath: sourceFile.path,
          kind: TransferKind.file,
          job: TransferJob(),
          onProgress: oldProgress.add,
        );
        expect(oldProgress.where((n) => n > 0).first, fileChunkSize);
        expect(
          await File(receiverStore.recordById(oldId)!.filePath!).readAsBytes(),
          orderedEquals(bytes),
        );
      } finally {
        legacy.dispose();
      }
      await senderStore.upsertPeer(senderViewOfReceiver);
      await senderStore.setMembers({paired.id});
      final queued = AppController(crypto, senderStore);
      queued.setComposerText('queued offline');
      await queued.addDraftFile(
        path: sourceFile.path,
        name: '大文件.bin',
        size: bytes.length,
      );
      expect(await queued.enqueueInbox(), isNull);
      expect(
        senderStore.history.every((r) => r.status == TransferStatus.queued),
        isTrue,
      );
      // Simulate a process kill with an in-flight inbox file on disk.
      final previous = senderStore.history.singleWhere(
        (r) => r.kind == TransferKind.file,
      );
      senderStore.upsertRecord(
        previous.copyWith(status: TransferStatus.sending, transferred: 123),
      );
      await senderStore.persistHistory();
      queued.dispose();
      final restored = PersistentStore(crypto, keyPrefix: 'sender-test');
      final restarted = AppController(crypto, restored);
      try {
        await restarted.initialize(
          receiveDirectory: Directory('${temp.path}/sender'),
          discover: false,
        );
        expect(restored.history.length, 2);
        expect(restored.recordById(previous.id)!.status, TransferStatus.queued);
        expect(restored.recordById(previous.id)!.transferred, 0);
        expect(
          await restarted.connectManualAddress(
            '${target.address}:${target.port}',
          ),
          isNull,
        );
        for (
          var i = 0;
          i < 250 && restored.history.any((r) => !r.isTerminal);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
        for (final r in restored.history) {
          expect(r.status, TransferStatus.completed, reason: r.error);
          final incoming = receiverStore.recordById(r.id)!;
          if (r.kind == TransferKind.text) {
            expect(incoming.text, 'queued offline');
          } else {
            expect(
              await File(incoming.filePath!).readAsBytes(),
              orderedEquals(bytes),
            );
          }
        }
        await restarted.addDraftFile(
          path: sourceFile.path,
          name: '手动草稿.bin',
          size: bytes.length,
        );
        String? cancelled;
        void cancelOnFinalBlock() {
          final file = restored.history.first;
          if (cancelled == null &&
              file.status == TransferStatus.sending &&
              file.transferred == bytes.length) {
            cancelled = file.id;
            restarted.cancelTransfer(file.id);
          }
        }

        restarted.addListener(cancelOnFinalBlock);
        expect(await restarted.sendDraftFilesTo(paired.id), '已取消发送');
        restarted.removeListener(cancelOnFinalBlock);
        expect(cancelled, isNotNull);
        expect(
          restored.recordById(cancelled!)!.status,
          TransferStatus.cancelled,
        );
        expect(
          receiverStore.recordById(cancelled!)!.status,
          TransferStatus.cancelled,
        );
        expect(restarted.draftFiles.single.path, sourceFile.path);
        await restored.setDefaultPeer(paired.id);
        await restored.setAutoSendDefault(true);
        final shared = File('${temp.path}/share.txt');
        await shared.writeAsString('shared file');
        final before = receiverStore.history.length;
        await restarted.acceptSharedPayload(
          files: [
            {'path': shared.path, 'name': 'share.txt'},
          ],
        );
        expect(receiverStore.history.length, before + 1);
        expect(receiverStore.history.first.fileName, 'share.txt');
        final stat = await shared.stat();
        final stale = TransferRecord(
          id: crypto.randomHex(16),
          batchId: 'stale',
          peerId: paired.id,
          peerName: paired.name,
          direction: TransferDirection.sent,
          kind: TransferKind.file,
          status: TransferStatus.queued,
          createdAt: DateTime.now(),
          filePath: shared.path,
          fileName: 'share.txt',
          size: stat.size,
          sourceModified: stat.modified.microsecondsSinceEpoch,
        );
        await restored.addPending([stale]);
        await shared.writeAsString('CHANGED');
        await restarted.drainOutbox();
        expect(restored.recordById(stale.id)!.status, TransferStatus.failed);
        expect(receiverStore.recordById(stale.id), isNull);
        expect(restarted.draftFiles.single.path, sourceFile.path);
      } finally {
        restarted.dispose();
      }
      expect(progress.last, bytes.length);
      expect(progress.any((value) => value > fileChunkSize), isTrue);
    } finally {
      client.dispose();
      await server.close();
      await temp.delete(recursive: true);
    }
  });
}
