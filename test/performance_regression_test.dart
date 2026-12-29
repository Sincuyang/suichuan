import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:suichuan/main.dart';
import 'package:suichuan/src/app_controller.dart';
import 'package:suichuan/src/crypto_service.dart';
import 'package:suichuan/src/models.dart';
import 'package:suichuan/src/persistent_store.dart';
import 'package:suichuan/src/windows_gcm.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('系统 AES-GCM 与旧客户端双向兼容，验证失败时不返回数据', () async {
    final crypto = CryptoService();
    final legacy = AesGcm.with256bits();
    const aad = 'suichuan-chunk-v1|test|1';
    for (final length in [15, 16384, 262144, 1048576]) {
      final clear = Uint8List(length)..[length - 1] = 213;
      final key = await legacy.newSecretKey();
      final nonce = crypto.randomBytes(12);
      final old = await legacy.encrypt(
        clear,
        secretKey: key,
        nonce: nonce,
        aad: utf8.encode(aad),
      );
      if (Platform.isWindows) {
        final native = windowsGcm(
          await key.extractBytes(),
          nonce,
          utf8.encode(aad),
          clear,
          null,
        );
        expect(native, isNotNull);
        expect(native, orderedEquals([...old.cipherText, ...old.mac.bytes]));
      }
      final msg = await crypto.encryptBytes(
        clearBytes: clear,
        secretKey: key,
        nonce: nonce,
        aad: aad,
      );
      expect(
        await legacy.decrypt(msg, secretKey: key, aad: utf8.encode(aad)),
        orderedEquals(clear),
      );
      Future<List<int>> open(List<int> tag) => crypto.decryptBytes(
        cipherText: old.cipherText,
        nonce: nonce,
        macBytes: tag,
        secretKey: key,
        aad: aad,
      );
      expect(await open(old.mac.bytes), orderedEquals(clear));
      final wrong = Uint8List.fromList(old.mac.bytes);
      wrong[0] ^= 1;
      await expectLater(
        open(wrong),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    }
  });

  testWidgets('网络未就绪即可使用收件箱，列表惯性与边界回弹正常', (tester) async {
    tester.view.physicalSize = const Size(390, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final crypto = CryptoService();
    final store = PersistentStore(crypto);
    await store.load();
    final controller = AppController(crypto, store);
    addTearDown(controller.dispose);
    for (var i = 0; i < 50; i++) {
      store.upsertRecord(
        TransferRecord(
          id: '$i',
          direction: TransferDirection.received,
          peerId: 'peer',
          peerName: '电脑',
          kind: TransferKind.text,
          text: '文字 $i',
          status: TransferStatus.completed,
          createdAt: DateTime.now().subtract(Duration(minutes: i)),
        ),
        persist: false,
      );
    }
    await tester.pumpWidget(SuichuanApp(controller: controller));
    expect(controller.initialized, isFalse);
    expect(find.text('文字 0'), findsOneWidget);
    final list = find.byType(ListView);
    final pos = tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position;
    final drag = await tester.startGesture(tester.getCenter(list));
    await drag.moveBy(const Offset(0, 30));
    await drag.moveBy(const Offset(0, 80));
    await tester.pump();
    expect(pos.pixels, lessThan(0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(pos.pixels, closeTo(0, 0.1));
    await tester.fling(list, const Offset(0, -190), 1200);
    final afterRelease = pos.pixels;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(pos.pixels, greaterThan(afterRelease));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
