import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/persistent_store.dart';
import 'package:suichuan/src/transfer_guard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('suichuan/transfer');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late PersistentStore store;
  late TransferGuard guard;
  final commands = <Map>[];
  var allowed = true;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = PersistentStore(CryptoService());
    await store.load();
    allowed = true;
    commands.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'protect') commands.add(call.arguments as Map);
      if (!allowed) throw PlatformException(code: 'denied');
      return true;
    });
    guard = TransferGuard(store, () {}, channel: channel)..attach();
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    store.dispose();
  });
  void put(String id, TransferStatus status, {bool text = false}) {
    store.upsertRecord(
      TransferRecord(
        id: id,
        peerId: 'pc',
        peerName: 'pc',
        createdAt: DateTime.now(),
        kind: text ? TransferKind.text : TransferKind.file,
        size: 100,
        direction: status == TransferStatus.receiving
            ? TransferDirection.received
            : TransferDirection.sent,
        status: status,
      ),
      persist: false,
    );
  }

  testWidgets('只保护文件，退到后台不停止，暂停释放，连续收发不反复启动', (tester) async {
    put('a', TransferStatus.queued);
    put('t', TransferStatus.sending, text: true);
    expect(commands, isEmpty);
    put('a', TransferStatus.sending);
    await tester.pump();
    expect(guard.running, isTrue);
    guard.didChangeAppLifecycleState(AppLifecycleState.paused);
    store.updateProgress('a', 12);
    put('a', TransferStatus.paused);
    await tester.pump(const Duration(seconds: 1));
    expect(commands.length, 1);
    put('b', TransferStatus.receiving);
    await tester.pump(const Duration(seconds: 3));
    expect(commands.last['files'], 1);
    put('a', TransferStatus.sending);
    expect(commands.last['files'], 2);
    put('b', TransferStatus.completed);
    put('a', TransferStatus.paused);
    await tester.pump(const Duration(seconds: 2));
    expect(commands.last['files'], 0);
    expect(guard.running, isFalse);
    for (final status in [
      TransferStatus.failed,
      TransferStatus.completed,
      TransferStatus.cancelled,
    ]) {
      put('a', TransferStatus.sending);
      await tester.pump();
      expect(guard.running, isTrue);
      put('a', status);
      await tester.pump(const Duration(seconds: 2));
      expect(guard.running, isFalse);
    }
    guard.dispose();
  });
  testWidgets('限时待收自动结束，不中止已开始的收件', (tester) async {
    guard.toggleListening();
    await tester.pump();
    expect(guard.listening, isTrue);
    expect(commands.last['listenMs'], inInclusiveRange(890000, 900000));
    await tester.pump(const Duration(minutes: 14));
    put('b', TransferStatus.receiving);
    await tester.pump(const Duration(minutes: 1));
    expect(guard.listening, isFalse);
    expect(guard.running, isTrue);
    expect(commands.last['listenMs'], 0);
    expect(commands.last['files'], 1);
    put('b', TransferStatus.completed);
    await tester.pump(const Duration(seconds: 2));
    guard.toggleListening();
    await tester.pump(TransferGuard.window);
    expect(guard.running, isFalse);
    expect(commands.last['listenMs'], 0);
    guard.dispose();
  });
  testWidgets('系统拒绝保护时不反复申请，回前台重新尝试，无进度超时退出', (tester) async {
    allowed = false;
    put('a', TransferStatus.receiving);
    await tester.pump();
    expect(guard.blocked, isTrue);
    store.updateProgress('a', 10);
    await tester.pump();
    expect(commands.length, 1);
    allowed = true;
    guard.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(guard.running, isTrue);
    expect(guard.blocked, isFalse);
    expect(commands.last['percent'], 10);
    await tester.pump(const Duration(minutes: 2));
    expect(guard.running, isFalse);
    guard.dispose();
    await tester.pump();
    expect(commands.last['files'], 0);
  });
}
