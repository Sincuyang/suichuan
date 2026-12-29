import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/app_shell.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/history_view.dart';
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

  testWidgets('有待发文件且对方离线时首页可以直连，取消保留原队列', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('suichuan-offline-');
      addTearDown(() => root.delete(recursive: true));
      await controller.initialize(receiveDirectory: root, discover: false);
      await store.setMembers({'phone'});
      final file = await File('${root.path}/pending.apk').writeAsString('test');
      await controller.addDraftFile(
        path: file.path,
        name: 'pending.apk',
        size: 4,
      );
      expect(await controller.enqueueInbox(), isNull);
    });
    controller.localAddresses = ['10.0.0.10'];
    await tester.pumpWidget(
      MaterialApp(home: AppShell(controller: controller)),
    );
    expect(find.text('0/1 在线'), findsOneWidget);
    expect(find.byTooltip('重新发现设备'), findsOneWidget);
    await tester.tap(find.text('手动连接'));
    await tester.pumpAndSettle();
    expect(find.text('10.0.0.10:${controller.serverPort}'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.history.single.status, TransferStatus.queued);
    expect(tester.takeException(), isNull);
  });

  test('拖入多个文件保留文字，跳过重复、目录和失效路径，确认后才排队', () async {
    final root = await Directory.systemTemp.createTemp('suichuan-drop-');
    addTearDown(() => root.delete(recursive: true));
    final a = await File('${root.path}/截图 你好.png').writeAsBytes([1, 2, 3]);
    final b = await File('${root.path}/报告.zip').create();
    await store.setMembers({'phone'});
    await store.setAutoSendDefault(true);
    controller.setComposerText('附上原件');
    final summary = await controller.addDroppedFiles([
      a.path,
      root.path,
      '${root.path}/missing.txt',
      a.path,
      b.path,
    ]);
    expect(summary, contains('已添加 2 个'));
    expect(summary, contains('1 个重复'));
    expect(summary, contains('2 个文件夹或不可用项'));
    expect(controller.draftFiles.first.kind, TransferKind.image);
    expect(controller.draftFiles.first.size, 3);
    expect(controller.draftFiles.last.size, 0);
    expect(controller.composerText, '附上原件');
    await controller.addDroppedFiles([a.path, b.path]);
    expect(controller.draftFiles, hasLength(2));
    expect(store.history, isEmpty);
    controller.removeDraftFile(controller.draftFiles.last.id);
    expect(await b.exists(), isTrue);
    expect(await controller.enqueueInbox(), isNull);
    expect(store.history, hasLength(2));
    expect(store.history.map((r) => r.filePath), contains(a.path));
    expect(
      store.history.every((r) => r.status == TransferStatus.queued),
      isTrue,
    );
    expect(controller.draftFiles, isEmpty);
    expect(await a.readAsBytes(), [1, 2, 3]);
  });

  testWidgets('Windows 拖入、离开和松开时更新提示与待发送列表', (tester) async {
    const codec = StandardMethodCodec();
    Future<void> send(String event, Object data) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'suichuan/drop',
        codec.encodeMethodCall(MethodCall(event, data)),
        null,
      );
    }

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => AppShell(controller: controller),
        ),
      ),
    );
    await send('hover', true);
    await tester.pump();
    expect(find.text('松开以添加文件'), findsOneWidget);
    await send('hover', false);
    await tester.pump();
    expect(find.text('松开以添加文件'), findsNothing);
    expect(controller.draftFiles, isEmpty);
    await send('hover', true);
    await tester.pump();
    await tester.runAsync(
      () => send('drop', [File('pubspec.yaml').absolute.path]),
    );
    await tester.pumpAndSettle();
    expect(find.text('松开以添加文件'), findsNothing);
    expect(find.text('pubspec.yaml'), findsOneWidget);
    expect(store.history, isEmpty);
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isWindows);

  TransferRecord sentFile(String path) => TransferRecord(
    id: 'sent',
    peerId: 'phone',
    peerName: 'phone',
    createdAt: DateTime.now(),
    direction: TransferDirection.sent,
    status: TransferStatus.completed,
    kind: TransferKind.file,
    filePath: path,
    fileName: '资料 1.zip',
  );

  test('复制已发送文件使用原生文件剪贴板，原件丢失或未送达时不写入', () async {
    final root = await Directory.systemTemp.createTemp('suichuan-clipboard-');
    addTearDown(() => root.delete(recursive: true));
    final source = await File('${root.path}/资料 1.zip').writeAsString('sent');
    final record = sentFile(source.path);
    const channel = MethodChannel('suichuan/files');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await controller.copyFile(record), startsWith('文件已复制'));
    expect(calls.single.method, 'copyFile');
    expect(calls.single.arguments, source.absolute.path);
    expect(
      await controller.copyFile(record.copyWith(status: TransferStatus.failed)),
      '文件不可用',
    );
    await source.delete();
    expect(await controller.copyFile(record), contains('移动'));
    expect(calls, hasLength(1));
  });

  test('选择另存目录，取消不落盘，同名自动编号且不改源文件', () async {
    final root = await Directory.systemTemp.createTemp('suichuan-save-');
    addTearDown(() => root.delete(recursive: true));
    final source = await File('${root.path}/资料 1.zip').writeAsString('sent');
    final dest = await Directory('${root.path}/保存 位置').create();
    final record = sentFile(source.path);
    expect(
      await controller.saveCopy(record, chooseDirectory: () async => null),
      isNull,
    );
    expect(await dest.list().isEmpty, isTrue);
    final existing = await File('${dest.path}/资料 1.zip').writeAsString('old');
    final result = await controller.saveCopy(
      record,
      chooseDirectory: () async => dest.uri,
    );
    expect(result, contains('资料 1 (1).zip'));
    expect(await File('${dest.path}/资料 1 (1).zip').readAsString(), 'sent');
    expect(await existing.readAsString(), 'old');
    expect(await source.readAsString(), 'sent');
    expect(
      await controller.saveCopy(
        record,
        chooseDirectory: () async {
          await source.delete();
          return dest.uri;
        },
      ),
      contains('移动'),
    );
    expect(await dest.list().length, 2);
  });

  testWidgets('已发送文件在窄屏首页、投递详情和历史记录提供文件操作', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    store.upsertRecord(sentFile('test.zip'));
    await tester.pumpWidget(
      MaterialApp(home: AppShell(controller: controller)),
    );
    expect(find.byTooltip('复制文件'), findsOneWidget);
    await tester.tap(find.byTooltip('详情与删除'));
    await tester.pumpAndSettle();
    expect(find.text('复制文件'), findsOneWidget);
    expect(find.text('另存到本机'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(store.history, hasLength(1));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: HistoryView(controller: controller)),
      ),
    );
    await tester.ensureVisible(find.byTooltip('记录操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('记录操作'));
    await tester.pumpAndSettle();
    expect(find.text('复制文件'), findsOneWidget);
    expect(find.text('另存到本机'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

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
