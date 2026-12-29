// Run with flutter test --no-pub tool/transfer_benchmark.dart -r expanded.
// This measures two endpoints sharing one Dart isolate, not Wi-Fi throughput.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/persistent_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('local startup and encrypted loopback', () async {
    HttpOverrides.global = null;
    // Standalone flutter test benchmark; never touch the user preference store.
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('suichuan-bench-');
    addTearDown(() => dir.delete(recursive: true));
    Future<AppController> endpoint(String name) async {
      final crypto = CryptoService();
      final controller = AppController(
        crypto,
        PersistentStore(crypto, keyPrefix: name),
      );
      await controller.initialize(
        receiveDirectory: Directory('${dir.path}/$name'),
        discover: false,
      );
      return controller;
    }

    final startup = <int>[];
    for (var n = 0; n < 12; n++) {
      final timer = Stopwatch()..start();
      final app = await endpoint('boot');
      if (n > 1) startup.add(timer.elapsedMicroseconds);
      app.dispose();
    }
    final src = await endpoint('src'), dst = await endpoint('dst');
    addTearDown(src.dispose);
    addTearDown(dst.dispose);
    final token = base64.encode(src.crypto.randomBytes(32));
    TrustedPeer peer(AppController device) => TrustedPeer(
      id: device.store.identity.id,
      name: 'device',
      platform: AppPlatform.windows,
      address: '127.0.0.1',
      port: device.serverPort,
      token: token,
      publicKey: '',
      lastSeen: DateTime.now(),
    );
    await src.store.upsertPeer(peer(dst));
    await dst.store.upsertPeer(peer(src));
    expect(
      await src.connectManualAddress('127.0.0.1:${dst.serverPort}'),
      isNull,
    );
    const mib = 8;
    final file = File('${dir.path}/demo.bin');
    final block = Uint8List(1024 * 1024);
    for (var i = 0; i < block.length; i++) {
      block[i] = (i * 71 + 13) & 255;
    }
    final output = file.openWrite();
    for (var i = 0; i < mib; i++) {
      output.add(block);
    }
    await output.close();
    final digest = await sha256.bind(file.openRead()).first;
    final draft = DraftFile(
      id: 'demo',
      path: file.path,
      name: 'demo.bin',
      size: await file.length(),
      kind: TransferKind.file,
    );
    final times = <int>[], notifications = <int>[];
    var count = 0;
    src.addListener(() => count++);
    dst.addListener(() => count++);
    for (var n = 0; n < 6; n++) {
      count = 0;
      final timer = Stopwatch()..start();
      final error = await src.sendFileTo(
        dst.store.identity.id,
        draft,
        keepDraft: true,
      );
      timer.stop();
      expect(error, isNull);
      if (n > 0) {
        times.add(timer.elapsedMicroseconds);
        notifications.add(count);
      }
      final received = File(dst.store.history.first.filePath!);
      expect(await sha256.bind(received.openRead()).first, digest);
      await received.delete();
    }
    times.sort();
    startup.sort();
    // ignore: avoid_print
    print(
      'Startup (us): $startup, 8 MiB (us): $times, median MiB/s: ${(mib * 1000000 / times[2]).toStringAsFixed(2)}, notifications: $notifications',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}
