import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/persistent_store.dart';
import 'package:suichuan/src/transfer_client.dart';

class _OneWayNetwork extends HttpOverrides {
  int blocked = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionFactory = (_, _, _) async {
      blocked++;
      throw const SocketException('No outbound route from PC');
    };
    return client;
  }
}

Future<void> _until(bool Function() ready, {int seconds = 5}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) fail('等待反向连接或投递超时');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late AppController desktop;
  late AppController phone;
  late String phoneId;
  late String desktopId;
  final running = <AppController>{};

  Future<AppController> start(String name) async {
    final crypto = CryptoService();
    final c = AppController(crypto, PersistentStore(crypto, keyPrefix: name));
    await c.initialize(
      receiveDirectory: Directory('${temp.path}/$name'),
      discover: false,
    );
    running.add(c);
    addTearDown(() {
      if (running.remove(c)) c.dispose();
    });
    return c;
  }

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('suichuan-return-');
    addTearDown(() => temp.delete(recursive: true));
    desktop = await start('computer');
    phone = await start('phone');
    desktopId = desktop.store.identity.id;
    phoneId = phone.store.identity.id;
  });

  Future<void> pair() async {
    await desktop.startPairing();
    expect(
      await phone.connectManualAddress('127.0.0.1:${desktop.serverPort}'),
      isNull,
    );
    final target = phone.discoveredById(desktopId)!;
    expect(
      await phone.pairWithCode(target, desktop.currentPairing!.code),
      isNull,
    );
    expect(desktop.store.peerById(phoneId)?.port, phone.serverPort);
    await _until(() => desktop.isOnline(phoneId));
  }

  Future<void> oldPairing() async {
    final token = desktop.crypto.randomHex(32);
    for (final (local, remote) in [(desktop, phone), (phone, desktop)]) {
      await local.store.upsertPeer(
        TrustedPeer(
          id: remote.store.identity.id,
          name: remote.store.identity.name,
          platform: remote.store.identity.platform,
          address: '127.0.0.1',
          port: 0,
          token: token,
          publicKey: '',
          lastSeen: DateTime.now(),
        ),
      );
    }
  }

  test('电脑无法主动连接手机时，手机单向连入即可接收原队列的多块文件与文字', () async {
    final network = _OneWayNetwork();
    desktop = await HttpOverrides.runWithHttpOverrides(
      () => start('blocked-desktop'),
      network,
    );
    desktopId = desktop.store.identity.id;
    await oldPairing();
    await desktop.store.setMembers({phoneId});
    final bytes = List<int>.generate(6100001, (i) => i % 239);
    final file = await File('${temp.path}/queued.bin').writeAsBytes(bytes);
    await desktop.addDraftFile(
      path: file.path,
      name: 'queued.bin',
      size: bytes.length,
    );
    desktop.setComposerText('沿手机连接回传');
    expect(await desktop.enqueueInbox(), isNull);
    expect(
      desktop.store.history.every((r) => r.status == TransferStatus.queued),
      isTrue,
    );
    expect(
      await phone.connectManualAddress('127.0.0.1:${desktop.serverPort}'),
      isNull,
    );
    await _until(() => desktop.isOnline(phoneId));
    expect(network.blocked, greaterThan(0));
    expect(desktop.onlinePeer(phoneId)?.address, 'duplex');
    expect(desktop.relayConnected, isFalse);
    await _until(
      () => desktop.store.history.every((r) => r.isTerminal),
      seconds: 20,
    );
    expect(
      desktop.store.history.every((r) => r.status == TransferStatus.completed),
      isTrue,
    );
    expect(phone.store.history, hasLength(2));
    expect(phone.store.history.any((r) => r.text == '沿手机连接回传'), isTrue);
    final received = phone.store.history.singleWhere((r) => r.filePath != null);
    final saved = await File(received.filePath!).readAsBytes();
    expect(saved.length, bytes.length);
    expect(saved.indexed.every((e) => e.$2 == bytes[e.$1]), isTrue);
    await phone.store.removePeer(desktopId);
    await _until(() => !desktop.isOnline(phoneId));
    expect(desktop.store.peerById(phoneId), isNotNull);
  });

  test('伪造配对设备 ID 的连接不能唤醒待发队列', () async {
    await oldPairing();
    await desktop.store.setMembers({phoneId});
    desktop.setComposerText('保留待发');
    expect(await desktop.enqueueInbox(), isNull);
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${desktop.serverPort}/api/v1/duplex',
      headers: {'x-device-id': phoneId},
    );
    socket.add(phone.crypto.randomHex(32));
    socket.add('{}');
    await socket.drain<void>().timeout(const Duration(seconds: 3));
    expect(desktop.isOnline(phoneId), isFalse);
    expect(desktop.store.history.single.status, TransferStatus.queued);
  });

  test('无 UDP 时手机主动配对，电脑可立刻向手机回传', () async {
    await pair();
    expect(desktop.onlinePeer(phoneId)?.port, phone.serverPort);
    expect(desktop.store.members, isEmpty);
    expect(await desktop.sendTextTo(phoneId, '电脑回传'), isNull);
    expect(phone.store.history.single.text, '电脑回传');
    final reply = await File('${temp.path}/reply.txt').writeAsString('电脑发回的文件');
    await desktop.addDraftFile(
      path: reply.path,
      name: 'reply.txt',
      size: await reply.length(),
    );
    expect(await desktop.sendDraftFilesTo(phoneId), isNull);
    final received = phone.store.history.singleWhere((r) => r.inPool);
    expect(await File(received.filePath!).readAsString(), '电脑发回的文件');
  });

  test('关闭手机端后，电脑清除失效的回传地址', () async {
    await pair();
    running.remove(phone);
    phone.dispose();
    await _until(() => !desktop.isOnline(phoneId), seconds: 24);
    expect(desktop.onlinePeer(phoneId), isNull);
    expect(desktop.store.peerById(phoneId), isNotNull);
  });

  test('旧配对收到未通过认证的上线通知时不建立回程', () async {
    await oldPairing();
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:${desktop.serverPort}/api/v1/presence'),
    );
    request.headers.set('x-device-id', phoneId);
    final wrongKey = await phone.crypto.deriveSessionKey(
      sharedToken: phone.crypto.randomHex(32),
      firstDeviceId: phoneId,
      secondDeviceId: desktopId,
    );
    final envelope = await phone.crypto.encryptJson(
      value: {
        'senderPort': phone.serverPort,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      secretKey: wrongKey,
      aad: 'suichuan-presence-v1:$phoneId:$desktopId',
    );
    request.write(jsonEncode(envelope));
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, HttpStatus.unauthorized);
    expect(desktop.isOnline(phoneId), isFalse);
    expect(desktop.store.history, isEmpty);
  });

  test('旧配对端口为零，一端手动连接后双方在线，无额外消息记录', () async {
    await oldPairing();
    expect(
      await phone.connectManualAddress('127.0.0.1:${desktop.serverPort}'),
      isNull,
    );
    await _until(() => desktop.isOnline(phoneId));
    expect(desktop.onlinePeer(phoneId)?.port, phone.serverPort);
    expect(desktop.store.history, isEmpty);
    expect(phone.store.history, isEmpty);
    expect(phone.isOnline(desktopId), isTrue);
  });

  test('收文件后恢复旧配对回程并唤醒电脑已排队的投递', () async {
    await oldPairing();
    await desktop.store.setMembers({phoneId});
    desktop.setComposerText('等手机上线');
    expect(await desktop.enqueueInbox(), isNull);
    expect(desktop.store.history.single.status, TransferStatus.queued);
    final file = await File('${temp.path}/phone.txt').writeAsString('来自手机');
    final sender = TransferClient(crypto: phone.crypto, localDeviceId: phoneId)
      ..listeningPort = phone.serverPort;
    addTearDown(sender.dispose);
    await sender.sendFile(
      peer: phone.store.peerById(desktopId)!,
      address: '127.0.0.1',
      port: desktop.serverPort,
      transferId: phone.crypto.randomHex(16),
      filePath: file.path,
      kind: TransferKind.file,
      job: TransferJob(),
      onProgress: (_) {},
    );
    await _until(() => phone.store.history.any((r) => r.text == '等手机上线'));
    expect(desktop.onlinePeer(phoneId)?.port, phone.serverPort);
    final saved = desktop.store.history.singleWhere((r) => r.inPool);
    expect(await File(saved.filePath!).readAsString(), '来自手机');
  });

  test('能发来文字但回程端口属于另一设备时仍显示离线', () async {
    await oldPairing();
    final sender = TransferClient(crypto: phone.crypto, localDeviceId: phoneId)
      ..listeningPort = desktop.serverPort;
    addTearDown(sender.dispose);
    final peer = phone.store.peerById(desktopId)!;
    Future<void> send() => sender.sendText(
      peer: peer,
      address: '127.0.0.1',
      port: desktop.serverPort,
      transferId: phone.crypto.randomHex(16),
      text: '手机来信',
    );
    await send();
    expect(
      await sender.canReach(phoneId, '127.0.0.1', desktop.serverPort),
      isFalse,
    );
    expect(desktop.isOnline(phoneId), isFalse);
    sender.listeningPort = phone.serverPort;
    await send();
    await _until(() => desktop.isOnline(phoneId));
    expect(desktop.onlinePeer(phoneId)?.port, phone.serverPort);
  });
}
