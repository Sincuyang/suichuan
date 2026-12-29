import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:suichuan/src/discovery_service.dart';
import 'package:suichuan/src/models.dart';

class _Address extends Fake implements InterfaceAddress {
  _Address(this.address);
  @override
  final String address;
  @override
  int get prefixLength => 24;
  @override
  InternetAddress? get broadcast =>
      InternetAddress('${address.substring(0, address.lastIndexOf("."))}.255');
  @override
  InternetAddressType get type => InternetAddressType.IPv4;
  @override
  bool get isLoopback => false;
  @override
  bool get isLinkLocal => address.startsWith('169.254.');
}

class _Interface extends Fake implements NetworkInterface {
  _Interface(this.index, this.name, String ip) : addresses = [_Address(ip)];
  @override
  final int index;
  @override
  final String name;
  @override
  final List<InterfaceAddress> addresses;
}

// No real socket or network traffic. Tests drive the same callbacks used by
// RawDatagramSocket when Windows detaches or restores an adapter.
class _Socket extends Fake implements RawDatagramSocket {
  final events = StreamController<RawSocketEvent>();
  final sent = <String>[];
  final targets = <String>[];
  final joined = <String?>[];
  bool closed = false;
  bool stalled = false;
  @override
  bool broadcastEnabled = false;
  @override
  void joinMulticast(InternetAddress group, [NetworkInterface? interface]) {
    joined.add(interface?.name);
  }

  @override
  void setRawOption(RawSocketOption option) {}
  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    if (port != DiscoveryService.discoveryPort) throw StateError('wrong port');
    if (stalled) return 0;
    sent.add(utf8.decode(buffer));
    targets.add(address.address);
    return buffer.length;
  }

  @override
  void close() {
    closed = true;
    unawaited(events.close());
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

void main() {
  test('无线网与虚拟网卡并存时选择无线网，过滤链路本地地址', () {
    final wlan = _Interface(3, 'WLAN', '10.0.0.10');
    final vm = _Interface(1, 'VMware Network Adapter VMnet2', '192.168.150.1');
    final link = _Interface(2, 'VMnet1', '169.254.1.2');
    expect(preferredInterfaces([vm, link, wlan]), [wlan]);
    expect(preferredInterfaces([vm, link]), [vm]);
  });

  testWidgets('监听首次失败、关闭和报错后会自动恢复，停止后不再重启', (tester) async {
    final sockets = <_Socket>[];
    var attempts = 0;
    final ready = <bool>[];
    final service = DiscoveryService(
      deviceId: 'desktop',
      name: '电脑',
      platform: AppPlatform.windows,
      onDevice: (_) {},
      interfaces: () async => [_Interface(3, 'WLAN', '10.0.0.10')],
      bindSocket: () async {
        if (++attempts == 1) {
          throw const SocketException('temporary bind error');
        }
        final s = _Socket();
        sockets.add(s);
        return s;
      },
      onNetworkChanged: (_, ok) => ready.add(ok),
    );
    await service.start(transferPort: 45678);
    expect(service.isRunning, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(service.isRunning, isTrue);
    expect(sockets.single.joined, ['WLAN']);
    expect(sockets.single.targets, contains('10.0.0.255'));
    sockets.single.events.add(RawSocketEvent.closed);
    await tester.pump();
    expect(service.isRunning, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(sockets, hasLength(2));
    sockets.last.events.addError(const SocketException('adapter removed'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(ready, [false, true, false, true, false, true]);
    expect(jsonDecode(sockets.last.sent.first)['port'], 45678);
    sockets.last.stalled = true;
    await tester.pump(const Duration(seconds: 2));
    expect(sockets.last.closed, isTrue);
    expect(service.isRunning, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(service.isRunning, isTrue);
    await service.stop();
    await tester.pump(const Duration(seconds: 12));
    expect(service.isRunning, isFalse);
    expect(sockets, hasLength(4));
    expect(sockets.every((s) => s.closed), isTrue);
  });

  testWidgets('切换热点后更新地址，手动刷新不丢失配对窗口', (tester) async {
    var ip = '10.0.0.10';
    final sockets = <_Socket>[];
    final addresses = <String>[];
    final service = DiscoveryService(
      deviceId: 'desktop',
      name: '电脑',
      platform: AppPlatform.windows,
      onDevice: (_) {},
      interfaces: () async => [_Interface(3, 'WLAN', ip)],
      bindSocket: () async {
        sockets.add(_Socket());
        return sockets.last;
      },
      onNetworkChanged: (list, ready) {
        if (ready) addresses.add(list.single);
      },
    );
    await service.start(transferPort: 45678);
    service.setPairingOffer(
      sessionId: 'session',
      publicKey: 'offer',
      expiresAt: DateTime.now(),
    );
    ip = '192.168.43.8';
    await tester.pump(const Duration(seconds: 12));
    expect(addresses, ['10.0.0.10', ip]);
    expect(sockets.first.closed, isTrue);
    await service.refresh(force: true);
    await tester.pump();
    expect(sockets, hasLength(3));
    expect(service.isRunning, isTrue);
    expect(jsonDecode(sockets.last.sent.first)['pairingSession'], 'session');
    await service.stop();
  });
}
