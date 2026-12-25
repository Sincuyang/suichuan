import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

class DiscoveryService {
  DiscoveryService({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.onDevice,
  });

  static const int discoveryPort = 47420;
  static const String multicastAddress = '239.255.42.99';

  final String deviceId;
  final AppPlatform platform;
  final void Function(DiscoveredDevice device) onDevice;
  String name;
  int _transferPort = 0;
  RawDatagramSocket? _socket;
  Timer? _broadcastTimer;
  String? _pairingSession;
  String? _pairingPublicKey;
  int? _pairingExpiresAt;
  bool _started = false;

  bool get isRunning => _socket != null;
  int get transferPort => _transferPort;

  Future<void> start({required int transferPort}) async {
    if (_started) return;
    _started = true;
    _transferPort = transferPort;
    try {
      _socket = await _bindSocket();
    } catch (_) {
      _started = false;
      rethrow;
    }
    final socket = _socket!;
    socket.broadcastEnabled = true;
    try {
      socket.joinMulticast(InternetAddress(multicastAddress));
    } catch (_) {
      // Some routers and VPN adapters reject multicast. Broadcast still works.
    }
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = socket.receive()) != null) {
        _onDatagram(datagram!);
      }
    });
    _announce();
    _broadcastTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _announce(),
    );
  }

  Future<RawDatagramSocket> _bindSocket() async {
    try {
      return await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
        reusePort: true,
      );
    } on Object {
      return RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
    }
  }

  void updateName(String name) {
    this.name = name;
    _announce();
  }

  void setPairingOffer({
    required String sessionId,
    required String publicKey,
    required DateTime expiresAt,
  }) {
    _pairingSession = sessionId;
    _pairingPublicKey = publicKey;
    _pairingExpiresAt = expiresAt.millisecondsSinceEpoch;
    _announce();
  }

  void clearPairingOffer() {
    _pairingSession = null;
    _pairingPublicKey = null;
    _pairingExpiresAt = null;
    _announce();
  }

  void _announce() {
    final socket = _socket;
    if (socket == null || _transferPort == 0) return;
    final message = utf8.encode(
      jsonEncode({
        'app': 'suichuan',
        'version': 1,
        'type': 'hello',
        'deviceId': deviceId,
        'name': name,
        'platform': platform.name,
        'port': _transferPort,
        'pairingSession': _pairingSession,
        'pairingPublicKey': _pairingPublicKey,
        'pairingExpiresAt': _pairingExpiresAt,
      }),
    );
    try {
      socket.send(message, InternetAddress('255.255.255.255'), discoveryPort);
    } catch (_) {}
    try {
      socket.send(
        message,
        InternetAddress(multicastAddress),
        discoveryPort,
      );
    } catch (_) {}
  }

  void _onDatagram(Datagram datagram) {
    if (datagram.data.length > 2048) return;
    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['app'] != 'suichuan' || decoded['version'] != 1) return;
      if (decoded['type'] != 'hello') return;
      final id = decoded['deviceId'];
      final port = decoded['port'];
      if (id is! String || id == deviceId || port is! int) return;
      if (port <= 0 || port > 65535) return;
      onDevice(
        DiscoveredDevice(
          id: id,
          name: (decoded['name'] as String?)?.trim().isNotEmpty == true
              ? (decoded['name'] as String).trim()
              : '未命名设备',
          platform: appPlatformFrom(decoded['platform'] as String?),
          address: datagram.address.address,
          port: port,
          lastSeen: DateTime.now(),
          pairingSession: decoded['pairingSession'] as String?,
          pairingPublicKey: decoded['pairingPublicKey'] as String?,
          pairingExpiresAt: decoded['pairingExpiresAt'] as int?,
        ),
      );
    } catch (_) {
      // Ignore malformed or unrelated UDP packets.
    }
  }

  Future<void> stop() async {
    _broadcastTimer?.cancel();
    _broadcastTimer = null;
    _socket?.close();
    _socket = null;
    _started = false;
  }
}

Future<List<String>> localIpv4Addresses() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final addresses = <String>[];
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        if (!address.isLoopback && !address.isLinkLocal) {
          addresses.add(address.address);
        }
      }
    }
    addresses.sort((a, b) {
      final aPrivate = a.startsWith('192.168.') || a.startsWith('10.');
      final bPrivate = b.startsWith('192.168.') || b.startsWith('10.');
      if (aPrivate == bPrivate) return a.compareTo(b);
      return aPrivate ? -1 : 1;
    });
    return addresses;
  } catch (_) {
    return [];
  }
}
