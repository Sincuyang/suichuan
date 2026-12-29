import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/main.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/persistent_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('插件不可用时停止转圈，点击重试只发起一次读取，超时后仍可重试', (tester) async {
    final crypto = CryptoService();
    final pending = Completer<SharedPreferences>();
    var reads = 0;
    final store = PersistentStore(
      crypto,
      openPreferences: () async {
        reads++;
        if (reads == 1) throw PlatformException(code: 'channel-error');
        return pending.future;
      },
    );
    final controller = AppController(crypto, store);
    addTearDown(controller.dispose);
    await tester.pumpWidget(SuichuanApp(controller: controller));
    await controller.initialize();
    await tester.pump();
    expect(find.textContaining('无法连接本机存储组件'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    final retry = find.text('重新尝试');
    await tester.tap(retry);
    await tester.tap(retry);
    await tester.pump();
    expect(reads, 2);
    expect(find.text('正在打开收件箱…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    await tester.pump();
    expect(find.textContaining('读取本机数据超时'), findsOneWidget);
    expect(retry, findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(controller.serverPort, 0);
    expect(store.loaded, isFalse);
    SharedPreferences.setMockInitialValues({});
    pending.complete(await SharedPreferences.getInstance());
    await tester.pump();
    expect(store.loaded, isFalse);
    expect(find.textContaining('读取本机数据超时'), findsOneWidget);
  });

  test('旧版升级时保留本机身份、配对、历史与保留天数，存储重试后可正常启动', () async {
    final crypto = CryptoService();
    final now = DateTime.now().millisecondsSinceEpoch;
    final me = crypto.randomHex(16);
    final peer = crypto.randomHex(16);
    final identity = jsonEncode({
      'id': me,
      'name': '我的手机',
      'platform': 'android',
      'publicKey': '',
    });
    final peers = jsonEncode([
      {
        'id': peer,
        'name': '电脑',
        'platform': 'windows',
        'address': '',
        'port': 0,
        'token': base64Encode(crypto.randomBytes(32)),
        'lastSeen': now,
        'publicKey': '',
      },
    ]);
    final history = jsonEncode([
      {
        'id': 'previous',
        'direction': 'received',
        'kind': 'text',
        'text': '旧版消息',
        'peerId': peer,
        'peerName': '电脑',
        'status': 'completed',
        'createdAt': now,
        'completedAt': now,
      },
    ]);
    SharedPreferences.setMockInitialValues({
      'suichuan.identity': identity,
      'suichuan.peers': peers,
      'suichuan.history': history,
      'suichuan.poolRetentionDays': 7,
      'suichuan.defaultPeer': peer,
    });
    var fail = true;
    final store = PersistentStore(
      crypto,
      openPreferences: () async {
        if (fail) throw MissingPluginException();
        return SharedPreferences.getInstance();
      },
    );
    final root = await Directory.systemTemp.createTemp('suichuan-upgrade-');
    final controller = AppController(crypto, store);
    try {
      await controller.initialize(receiveDirectory: root, discover: false);
      expect(controller.initializationError, contains('存储组件'));
      expect(store.loaded, isFalse);
      fail = false;
      await controller.initialize(receiveDirectory: root, discover: false);
      expect(controller.initializationError, isNull);
      expect(controller.initialized, isTrue);
      expect(store.identity.id, me);
      expect(store.defaultPeerId, peer);
      expect(store.peers.single.id, peer);
      expect(store.history.single.text, '旧版消息');
      expect(store.poolRetentionDays, 7);
      expect(store.members, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('suichuan.identity'), identity);
      expect(prefs.getString('suichuan.peers'), peers);
      expect(prefs.getString('suichuan.history'), history);
    } finally {
      controller.dispose();
      await root.delete(recursive: true);
    }
  });
}
