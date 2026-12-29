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
    this.onNetworkChanged,
    this.bindSocket,
    this.interfaces = lanInterfaces,
  });

  static const int discoveryPort = 47420;
  static const String multicastAddress = '239.255.42.99';

  final String deviceId;
  final AppPlatform platform;
  final void Function(DiscoveredDevice device) onDevice;
  final void Function(List<String> addresses, bool ready)? onNetworkChanged;
  final Future<RawDatagramSocket> Function()? bindSocket;
  final Future<List<NetworkInterface>> Function() interfaces;
  String name;
  int _transferPort = 0;
  RawDatagramSocket? _socket;
  Timer? _broadcastTimer;
  String? _pairingSession;
  String? _pairingPublicKey;
  int? _pairingExpiresAt;
  bool _started = false;
  bool _opening = false;
  List<String> _addresses = const [];
  Set<String> _broadcasts = const {};
  String? _network;

  bool get isRunning => _socket != null;
  int get transferPort => _transferPort;

  Future<void> start({required int transferPort}) async {
    if (_started) return;
    _started = true;
    _transferPort = transferPort;
    _broadcastTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (_socket == null || timer.tick % 6 == 0) {
        unawaited(refresh());
      } else {
        _announce();
      }
    });
    await refresh();
  }

  // Keep the timer independent of the UDP socket. Windows can close it when
  // an adapter disappears, even though the HTTP receiver is still running.
  Future<void> refresh({bool force = false}) async {
    if (!_started || _opening) return;
    _opening = true;
    try {
      final adapters = await interfaces();
      if (!_started) return;
      final network = adapters
          .map(
            (i) =>
                '${i.index}:${i.addresses.map((a) => "${a.address}/${a.prefixLength}").join(",")}',
          )
          .join(';');
      if (!force && _socket != null && _network == network) {
        _announce();
        return;
      }
      _network = network;
      _addresses = [
        for (final i in adapters)
          for (final a in i.addresses)
            if (_usable(a)) a.address,
      ];
      _broadcasts = {
        for (final i in adapters)
          for (final a in i.addresses)
            if (_usable(a) &&
                a.prefixLength > 0 &&
                a.prefixLength < 31 &&
                a.broadcast != null)
              a.broadcast!.address,
      };
      final old = _socket;
      _socket = null;
      old?.close();
      final socket = await (bindSocket ?? _bindSocket)();
      if (!_started) {
        socket.close();
        return;
      }
      _socket = socket;
      socket.broadcastEnabled = true;
      final group = InternetAddress(multicastAddress);
      var joined = false;
      for (final adapter in adapters) {
        try {
          socket.joinMulticast(group, adapter);
          joined = true;
        } on Object {
          // This adapter may not support multicast.
        }
      }
      if (!joined) {
        try {
          socket.joinMulticast(group);
        } on Object {
          // Broadcast still works.
        }
      }
      socket.listen(
        (event) {
          if (socket != _socket) return;
          if (event == RawSocketEvent.closed ||
              event == RawSocketEvent.readClosed) {
            _lost(socket);
          } else if (event == RawSocketEvent.read) {
            try {
              Datagram? datagram;
              while ((datagram = socket.receive()) != null) {
                _onDatagram(datagram!);
              }
            } on SocketException {
              _lost(socket);
            }
          }
        },
        onError: (Object _) => _lost(socket),
        onDone: () => _lost(socket),
      );
      onNetworkChanged?.call(_addresses, true);
      _announce();
    } on Object {
      final socket = _socket;
      _socket = null;
      socket?.close();
      if (_started) onNetworkChanged?.call(_addresses, false);
    } finally {
      _opening = false;
    }
  }

  void _lost(RawDatagramSocket socket) {
    if (!identical(socket, _socket)) return;
    _socket = null;
    socket.close();
    if (_started) onNetworkChanged?.call(_addresses, false);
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
    var sent = false;
    void send(String target) {
      try {
        if (socket.send(message, InternetAddress(target), discoveryPort) > 0) {
          sent = true;
        }
      } on Object {
        // Try the other interface before recycling a broken socket.
      }
    }

    for (final target in _broadcasts) {
      send(target);
    }
    if (!sent) send('255.255.255.255');
    var scoped = false;
    if (Platform.isWindows) {
      for (final address in _addresses) {
        try {
          // Winsock IP_MULTICAST_IF (ws2ipdef.h) takes a network-order IPv4 address.
          socket.setRawOption(
            RawSocketOption(
              RawSocketOption.levelIPv4,
              9,
              InternetAddress(address).rawAddress,
            ),
          );
          scoped = true;
          send(multicastAddress);
        } on Object {
          // An adapter may have disappeared since the last network refresh.
        }
      }
    }
    if (!scoped) send(multicastAddress);
    if (!sent) _lost(socket);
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
    _started = false;
    _broadcastTimer?.cancel();
    _broadcastTimer = null;
    _socket?.close();
    _socket = null;
  }
}

bool _usable(InternetAddress a) =>
    a.type == InternetAddressType.IPv4 && !a.isLoopback && !a.isLinkLocal;

int _priority(NetworkInterface adapter) {
  final name = adapter.name.toLowerCase();
  if (RegExp(r'vmware|vmnet|virtualbox|vethernet|hyper-v|loopback')
      .hasMatch(name)) {
    return 2;
  }
  if (RegExp(r'wi-?fi|wlan|无线|^en0').hasMatch(name)) return 0;
  return 1;
}

List<NetworkInterface> preferredInterfaces(List<NetworkInterface> interfaces) {
  final available = interfaces.where((i) => i.addresses.any(_usable)).toList();
  available.sort((a, b) {
    final priority = _priority(a).compareTo(_priority(b));
    return priority == 0 ? a.index.compareTo(b.index) : priority;
  });
  final physical = available.where((i) => _priority(i) != 2).toList();
  return physical.isEmpty ? available : physical;
}

Future<List<NetworkInterface>> lanInterfaces() async {
  try {
    return preferredInterfaces(
      await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      ),
    );
  } catch (_) {
    return [];
  }
}
