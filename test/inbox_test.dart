import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/app_shell.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/persistent_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late PersistentStore store;
  late AppController controller;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final crypto = CryptoService();
    store = PersistentStore(crypto);
    await store.load();
    controller = AppController(crypto, store);
    for (final id in ['phone', 'computer', 'visitor']) {
      await store.upsertPeer(
        TrustedPeer(
          id: id,
          name: id,
          platform: AppPlatform.android,
          address: '',
          port: 0,
          token: '',
          publicKey: '',
          lastSeen: DateTime.now(),
        ),
      );
    }
  });
  tearDown(() => controller.dispose());
  test('重启不自动发送暂停、取消、过期或非成员的文件，只清理本次中断的接收碎片', () async {
    await store.setMembers({'phone'});
    final root = await Directory.systemTemp.createTemp('suichuan-recovery-');
    addTearDown(() => root.delete(recursive: true));
    final target = await File('${root.path}/demo.txt')
        .writeAsString('original');
    final id = 'a' * 32;
    final partial = await File('${target.path}.$id.part')
        .writeAsString('partial');
    final unrelated = await File('${target.path}.${'b' * 32}.part')
        .writeAsString('unrelated');
    for (final key in [
      'paused',
      'cancelled',
      'expired',
      'foreign',
      'incoming',
      'manual',
      'text',
    ]) {
      store.upsertRecord(
        TransferRecord(
          id: key,
          direction: key == 'incoming'
              ? TransferDirection.received
              : TransferDirection.sent,
          peerId: key == 'foreign' ? 'visitor' : 'phone',
          peerName: 'device',
          filePath: target.path,
          fileName: 'demo.txt',
          partialId: key == 'incoming' ? id : null,
          batchId: key == 'manual' ? null : 'batch',
          sourceModified: 123,
          size: 8,
          createdAt: DateTime.now().subtract(
            Duration(days: key == 'expired' ? 4 : 0),
          ),
          kind: key == 'text' ? TransferKind.text : TransferKind.file,
          status: switch (key) {
            'paused' => TransferStatus.paused,
            'cancelled' => TransferStatus.cancelled,
            'incoming' => TransferStatus.receiving,
            _ => TransferStatus.sending,
          },
        ),
      );
    }
    await store.persistHistory();
    await controller.initialize(receiveDirectory: root, discover: false);
    expect(
      store.history.where((r) => r.status == TransferStatus.queued),
      isEmpty,
    );
    expect(store.recordById('cancelled')!.status, TransferStatus.cancelled);
    expect(store.recordById('paused')!.status, TransferStatus.failed);
    expect(await partial.exists(), isFalse);
    expect(await unrelated.readAsString(), 'unrelated');
    expect(await target.readAsString(), 'original');
  });

  test('到期只清理临时副本和新记录，保留原件、另存文件和置顶项', () async {
    final root = await Directory.systemTemp.createTemp('suichuan-retention-');
    addTearDown(() => root.delete(recursive: true));
    final pool = await Directory('${root.path}/pool').create();
    await controller.initialize(receiveDirectory: pool, discover: false);
    final old = DateTime.now().subtract(const Duration(days: 5));
    store.inboxStarted = old.subtract(const Duration(days: 1));
    for (final name in ['source', 'temp', 'pin']) {
      final incoming = name != 'source';
      final path = '${incoming ? pool.path : root.path}/$name.txt';
      await File(path).writeAsString(name);
      store.upsertRecord(
        TransferRecord(
          id: name,
          peerId: 'phone',
          peerName: 'phone',
          createdAt: old,
          direction: incoming
              ? TransferDirection.received
              : TransferDirection.sent,
          status: TransferStatus.completed,
          kind: TransferKind.file,
          filePath: path,
          inPool: incoming,
          poolPinned: name == 'pin',
        ),
      );
    }
    await controller.saveCopy(store.recordById('temp')!);
    await controller.cleanupExpiredPool();
    expect(store.history.single.id, 'pin');
    expect(await File('${root.path}/source.txt').readAsString(), 'source');
    expect(await File('${pool.path}/pin.txt').readAsString(), 'pin');
    expect(await File('${pool.path}/temp.txt').exists(), isFalse);
    expect(await File('${root.path}/已保存/temp.txt').readAsString(), 'temp');
  });
  test('仅向明确选择的设备排队，移出成员取消待发内容', () async {
    controller.setComposerText('hello');
    expect(await controller.enqueueInbox(), isNotNull);
    expect(store.poolRetentionDays, 3);
    await store.setMembers({'phone', 'computer'});
    expect(await controller.enqueueInbox(), isNull);
    expect(store.history.length, 2);
    expect(store.history.map((e) => e.batchId).toSet().length, 1);
    await store.setMembers({'phone'});
    expect(
      store.history.singleWhere((e) => e.peerId == 'computer').status,
      TransferStatus.cancelled,
    );
    expect(
      store.history.singleWhere((e) => e.peerId == 'phone').status,
      TransferStatus.queued,
    );
    for (var i = 0; i < 205; i++) {
      store.upsertRecord(
        TransferRecord(
          id: 'x$i',
          direction: TransferDirection.received,
          peerId: 'phone',
          peerName: 'phone',
          kind: TransferKind.file,
          status: TransferStatus.completed,
          createdAt: DateTime.now(),
          inPool: true,
        ),
      );
    }
    expect(store.history.length, 207);
  });

  testWidgets('窄屏发送、合并多设备投递、筛选与搜索', (tester) async {
    tester.view.physicalSize = const Size(320, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await store.setMembers({'phone', 'computer'});
    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: store,
          builder: (_, _) => AppShell(controller: controller),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(find.text('hello'), findsOneWidget);
    expect(find.text('等待连接'), findsOneWidget);
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    expect(find.text('hello'), findsNothing);
    await tester.tap(find.text('全部'));
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'missing');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的内容'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
