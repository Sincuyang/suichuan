import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'crypto_service.dart';
import 'discovery_service.dart';
import 'folder_archive.dart';
import 'folder_picker.dart';
import 'models.dart';
import 'pairing.dart';
import 'persistent_store.dart';
import 'relay_service.dart';
import 'transfer_client.dart';
import 'transfer_guard.dart';
import 'transfer_server.dart';

part 'outbox.dart';

class DraftFile {
  const DraftFile({
    required this.id,
    required this.path,
    required this.name,
    required this.size,
    required this.kind,
    this.isFolderArchive = false,
    this.isTemporary = false,
  });

  final String id;
  final String path;
  final String name;
  final int size;
  final TransferKind kind;
  final bool isFolderArchive;
  final bool isTemporary;
}

class AppController extends ChangeNotifier {
  AppController(this.crypto, this.store);

  final CryptoService crypto;
  final PersistentStore store;
  TransferGuard? _guard;
  TransferGuard? get guard => _guard;
  PairingSessionHolder pairing = PairingSessionHolder();
  TransferServer? _server;
  DiscoveryService? _discovery;
  TransferClient? _client;
  RelayService? _relay;
  final _links = <String, RelayService>{};
  final _openingLinks = <String>{};
  final _dialed = <String>{};
  final _retryLinks = <String>{};
  Timer? _pruneTimer;
  Timer? _pairingTimer;
  Timer? _poolTimer;
  bool _draining = false;
  bool _initialized = false;
  bool _starting = false;
  bool _disposed = false;
  String? _initializationError;
  List<String> localAddresses = [];
  final Map<String, DiscoveredDevice> _discovered = {};
  final Map<String, DiscoveredDevice> _manualDevices = {};
  final Map<String, Object> _routeChecks = {};
  final Map<String, TransferJob> _jobs = {};
  final List<DraftFile> _draftFiles = [];
  String _composerText = '';
  final Set<String> _selectedPeerIds = {};
  Directory? _poolDirectory;
  int _attentionCounter = 0;
  bool _preparingFolder = false;
  double _folderProgress = 0;

  bool get initialized => _initialized;
  String? get initializationError => _initializationError;
  String get composerText => _composerText;
  String? get selectedPeerId =>
      _selectedPeerIds.length == 1 ? _selectedPeerIds.first : null;
  Set<String> get selectedPeerIds => Set.unmodifiable(_selectedPeerIds);
  bool get preparingFolder => _preparingFolder;
  double get folderProgress => _folderProgress;
  int get attentionCounter => _attentionCounter;
  List<DraftFile> get draftFiles => List.unmodifiable(_draftFiles);
  PairingSession? get currentPairing {
    final session = pairing.current;
    if (session == null) return null;
    if (session.expired || session.failedAttempts >= 3) return null;
    return session;
  }

  int get serverPort => _server?.port ?? 0;
  String get poolDirectoryPath => _poolDirectory?.path ?? '正在准备接收目录';
  RelayStatus get relayStatus => _relay?.status ?? RelayStatus.disabled;
  String? get relayError => _relay?.lastError;
  String get relayUrl => _relay?.url ?? store.relayUrl;
  bool get relayConnected => _relay?.isConnected ?? false;

  Future<void> initialize({
    Directory? receiveDirectory,
    bool discover = true,
  }) async {
    if (_initialized || _starting || _disposed) return;
    _starting = true;
    _initializationError = null;
    notifyListeners();
    try {
      await store.load();
    } catch (error) {
      _initializationError = switch (error) {
        TimeoutException() => '读取本机数据超时，请重试。无需清除应用数据。',
        MissingPluginException() || PlatformException(code: 'channel-error') =>
          '无法连接本机存储组件，请覆盖安装最新版随传。请勿卸载或清除数据。',
        FormatException() ||
        TypeError() ||
        StateError() => '无法读取已有的本机记录。请保留应用数据并反馈此问题。',
        _ => '本机数据暂时不可用，请检查剩余存储空间后重试。',
      };
      _starting = false;
      if (!_disposed) notifyListeners();
      return;
    }
    if (_disposed) return;
    if (Platform.isAndroid) {
      _guard = TransferGuard(store, _storeChanged)..attach();
    }
    store.addListener(_storeChanged);
    // Pairing creates its own short-lived key when explicitly started.
    // The inbox only needs local state, not a socket or a discovery round.
    notifyListeners();
    _client = TransferClient(crypto: crypto, localDeviceId: store.identity.id)
      ..localName = store.identity.name;
    _poolDirectory = receiveDirectory;
    // Only reclaim the specific incomplete uploads journaled by this install.
    // Never scan the user's downloads or infer ownership from a suffix alone.
    for (final r in store.history) {
      if (r.direction != TransferDirection.received ||
          r.status != TransferStatus.failed ||
          r.partialId == null ||
          r.filePath == null ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(r.partialId!)) {
        continue;
      }
      final pool = await _preparePool();
      if (p.equals(p.dirname(r.filePath!), pool.path)) {
        await _deleteFileQuietly('${r.filePath}.${r.partialId}.part');
      }
    }
    if (_disposed) return;
    final server = TransferServer(
      crypto: crypto,
      store: store,
      pairing: pairing,
      receiveDirectory: _ensurePoolDirectory,
      onPeerContact: _onPeerContact,
      onDuplex: (peer, socket) => unawaited(_attachLink(peer, socket, false)),
    );
    try {
      await server.start();
      _server = server;
      _client!.listeningPort = server.port;
    } on SocketException {
      _initializationError = '无法启动局域网接收，请检查网络权限后重启随传';
    }
    await _preparePool();
    if (_disposed) {
      await server.close();
      return;
    }
    if (discover && _server != null) {
      final discovery = DiscoveryService(
        deviceId: store.identity.id,
        name: store.identity.name,
        platform: currentPlatform(),
        onDevice: _onDeviceSeen,
        onNetworkChanged: (addresses, ready) {
          if (_disposed) return;
          localAddresses = addresses;
          final error = ready ? null : '设备发现暂时中断，正在自动重试。仍可使用地址直连。';
          if (_initializationError != error || ready) {
            _initializationError = error;
            notifyListeners();
          }
        },
      );
      _discovery = discovery;
      await discovery.start(transferPort: server.port);
      if (_disposed) {
        await discovery.stop();
        return;
      }
      final session = currentPairing;
      if (session != null) {
        discovery.setPairingOffer(
          sessionId: session.id,
          publicKey: base64.encode(session.publicKey.bytes),
          expiresAt: session.expiresAt,
        );
      }
    }
    final relay = RelayService(
      crypto: crypto,
      store: store,
      pairing: pairing,
      receiveDirectory: _ensurePoolDirectory,
    )..addListener(_relayChanged);
    _relay = relay;
    unawaited(relay.configure(store.relayUrl));
    if (currentPairing != null) relay.publishPairing(currentPairing);
    if (_selectedPeerIds.isEmpty && store.defaultPeerId != null) {
      _selectedPeerIds.add(store.defaultPeerId!);
    }
    _pruneTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _pruneDevices(),
    );
    _poolTimer = Timer.periodic(
      const Duration(minutes: 30),
      (_) => unawaited(cleanupExpiredPool()),
    );
    _initialized = true;
    _starting = false;
    if (!_disposed) notifyListeners();
    await cleanupExpiredPool(notify: false);
    unawaited(drainOutbox());
  }

  Future<Directory>? _poolPath;
  Future<Directory> _preparePool() async {
    return _poolDirectory ??= await (_poolPath ??= _resolvePoolDirectory());
  }

  Future<Directory> _resolvePoolDirectory() async {
    Directory? base;
    try {
      base = await getDownloadsDirectory();
    } catch (_) {}
    base ??= await getApplicationDocumentsDirectory();
    return Directory(p.join(base.path, '随传', '备传池'));
  }

  Future<Directory> _ensurePoolDirectory() async {
    final directory = await _preparePool();
    await directory.create(recursive: true);
    return directory;
  }

  void _storeChanged() {
    for (final entry in _links.entries.toList()) {
      if (!entry.value.matchesLocal(store.peerById(entry.key))) {
        _links.remove(entry.key)?.dispose();
        _dialed.remove(entry.key);
      }
    }
    if (!_disposed) notifyListeners();
  }

  void _relayChanged() {
    if (relayConnected) unawaited(drainOutbox());
    if (!_disposed) notifyListeners();
  }

  void _onDeviceSeen(DiscoveredDevice device) {
    final previous = _discovered[device.id];
    _discovered[device.id] = device;
    if (previous == null ||
        previous.address != device.address ||
        previous.port != device.port) {
      _announceToPairedDevice(device);
    }
    // Broadcast and multicast may report the same peer several times.
    // Update lastSeen for expiry without rebuilding the entire inbox.
    if (previous != null &&
        previous.address == device.address &&
        previous.port == device.port &&
        previous.name == device.name &&
        previous.platform == device.platform &&
        previous.pairingSession == device.pairingSession &&
        previous.pairingPublicKey == device.pairingPublicKey &&
        previous.pairingExpiresAt == device.pairingExpiresAt) {
      return;
    }
    if (_initialized && store.members.contains(device.id)) {
      unawaited(drainOutbox());
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> restartDiscovery() async {
    await _discovery?.refresh(force: true);
    if (!_disposed) await drainOutbox();
  }

  void _announceToPairedDevice(DiscoveredDevice device) {
    final peer = store.peerById(device.id);
    if (peer != null && !_disposed && _openingLinks.add(peer.id)) {
      unawaited(
        _openLink(
          peer,
          device,
        ).whenComplete(() => _openingLinks.remove(peer.id)),
      );
    }
  }

  Future<void> _openLink(TrustedPeer peer, DiscoveredDevice device) async {
    final id = peer.id;
    if (_links.containsKey(id) || _client == null) return;
    if (!await _client!.announceTo(peer, device) ||
        _disposed ||
        _links.containsKey(id) ||
        store.peerById(id)?.token != peer.token) {
      return;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..findProxy = (_) => 'DIRECT';
    try {
      final socket = await WebSocket.connect(
        Uri(
          scheme: 'ws',
          host: device.address,
          port: device.port,
          path: '/api/v1/duplex',
        ).toString(),
        customClient: client,
        headers: {'x-device-id': store.identity.id},
        compression: CompressionOptions.compressionOff,
      ).timeout(const Duration(seconds: 6));
      unawaited(_attachLink(peer, socket, true));
    } on Object {
      if (!_disposed) _retryLinks.add(id);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _attachLink(
    TrustedPeer peer,
    WebSocket socket,
    bool dialed,
  ) async {
    final id = peer.id;
    if (_disposed || store.peerById(id)?.token != peer.token) {
      await socket.close();
      return;
    }
    final link = RelayService(
      crypto: crypto,
      store: store,
      pairing: pairing,
      receiveDirectory: _ensurePoolDirectory,
    );
    try {
      await link.runLocal(
        peer: peer,
        socket: socket,
        onReady: () {
          // If both ends dial simultaneously, retain the same socket at both ends.
          final current = _links[id];
          final preferDialed = store.identity.id.compareTo(id) < 0;
          if (_disposed ||
              (current != null &&
                  (_dialed.contains(id) == preferDialed ||
                      dialed != preferDialed))) {
            link.dispose();
            return;
          }
          _links[id] = link;
          if (dialed) {
            _dialed.add(id);
          } else {
            _dialed.remove(id);
          }
          current?.dispose();
          _retryLinks.remove(id);
          notifyListeners();
          unawaited(drainOutbox());
        },
      );
    } finally {
      if (_links[id] == link) {
        _links.remove(id);
        _dialed.remove(id);
        if (!_disposed) notifyListeners();
      }
      if (!_disposed && dialed && !_links.containsKey(id)) _retryLinks.add(id);
    }
  }

  void _onPeerContact(TrustedPeer peer, String address, int port) {
    if (_disposed) return;
    final known = _discovered[peer.id] ?? _manualDevices[peer.id];
    if (known != null &&
        known.address == address &&
        known.port == port &&
        DateTime.now().difference(known.lastSeen) <
            const Duration(seconds: 5)) {
      return;
    }
    unawaited(_checkRoute(peer, address, port));
  }

  // Receipt proves the inbound path only. Confirm that the same device
  // answers in the opposite direction before waking queued deliveries.
  Future<void> _checkRoute(TrustedPeer peer, String address, int port) async {
    final client = _client;
    if (client == null || _disposed) return;
    final id = peer.id;
    final check = Object();
    _routeChecks[id] = check;
    final reachable = await client.canReach(id, address, port);
    if (_disposed || _routeChecks[id] != check) return;
    _routeChecks.remove(id);
    if (store.peerById(id)?.token != peer.token) return;
    final current = _manualDevices[id];
    if (!reachable) {
      if (current?.address == address && current?.port == port) {
        _manualDevices.remove(id);
        notifyListeners();
      }
      return;
    }
    final changed = current?.address != address || current?.port != port;
    _manualDevices[id] = DiscoveredDevice(
      id: id,
      name: peer.name,
      platform: peer.platform,
      address: address,
      port: port,
      lastSeen: DateTime.now(),
    );
    if (changed) {
      notifyListeners();
      unawaited(drainOutbox());
    }
  }

  void _pruneDevices() {
    for (final id in _retryLinks.toList()) {
      _retryLinks.remove(id);
      final device = _discovered[id] ?? _manualDevices[id];
      if (device != null && !_links.containsKey(id)) {
        _announceToPairedDevice(device);
      }
    }
    final threshold = DateTime.now().subtract(const Duration(seconds: 10));
    final before = _discovered.length;
    _discovered.removeWhere((id, device) {
      if (!device.lastSeen.isBefore(threshold)) return false;
      // A missed broadcast should not discard a working direct connection.
      final peer = store.peerById(id);
      if (peer != null && !_routeChecks.containsKey(id)) {
        unawaited(_checkRoute(peer, device.address, device.port));
      }
      return true;
    });
    // Manual and reverse routes have no UDP heartbeat. Check only active
    // fallback routes and stop checking as soon as a device goes away.
    for (final device in _manualDevices.values.toList()) {
      if (_discovered.containsKey(device.id) ||
          _routeChecks.containsKey(device.id) ||
          !device.lastSeen.isBefore(threshold)) {
        continue;
      }
      final peer = store.peerById(device.id);
      if (peer != null) {
        unawaited(_checkRoute(peer, device.address, device.port));
      }
    }
    if (before != _discovered.length && !_disposed) notifyListeners();
  }

  List<DiscoveredDevice> get discoveredDevices {
    final merged = <String, DiscoveredDevice>{..._discovered};
    for (final entry in _manualDevices.entries) {
      merged.putIfAbsent(entry.key, () => entry.value);
    }
    for (final id in _links.keys) {
      final linked = _linkedDevice(id);
      if (linked != null) merged.putIfAbsent(id, () => linked);
    }
    final relay = _relay;
    if (relay != null && relay.isConnected) {
      for (final device in relay.devices) {
        if (merged.containsKey(device.id)) continue;
        merged[device.id] = DiscoveredDevice(
          id: device.id,
          name: device.name,
          platform: device.platform,
          address: 'relay',
          port: 0,
          lastSeen: DateTime.now(),
          pairingSession: device.pairingSession,
          pairingPublicKey: device.pairingPublicKey,
          pairingExpiresAt: device.pairingExpiresAt,
        );
      }
    }
    return merged.values.toList()
      ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
  }

  DiscoveredDevice? _linkedDevice(String id) {
    final peer = store.peerById(id);
    if (peer == null || !_links.containsKey(id)) return null;
    return DiscoveredDevice(
      id: id,
      name: peer.name,
      platform: peer.platform,
      address: 'duplex',
      port: 0,
      lastSeen: DateTime.now(),
    );
  }

  DiscoveredDevice? discoveredById(String id) =>
      _discovered[id] ?? _manualDevices[id] ?? _linkedDevice(id);

  bool isOnline(String peerId) {
    return _links.containsKey(peerId) ||
        _discovered.containsKey(peerId) ||
        _manualDevices.containsKey(peerId) ||
        (_relay?.isConnected == true && _relay?.deviceById(peerId) != null);
  }

  bool isRelayOnly(String peerId) {
    return discoveredById(peerId) == null &&
        _relay?.isConnected == true &&
        _relay?.deviceById(peerId) != null;
  }

  TrustedPeer? onlinePeer(String peerId) {
    final peer = store.peerById(peerId);
    final discovered = discoveredById(peerId);
    if (peer == null) return null;
    if (discovered != null) {
      return peer.copyWith(
        name: discovered.name,
        address: discovered.address,
        port: discovered.port,
        lastSeen: discovered.lastSeen,
      );
    }
    final relayDevice = _relay?.isConnected == true
        ? _relay?.deviceById(peerId)
        : null;
    if (relayDevice == null) return null;
    return peer.copyWith(
      name: relayDevice.name,
      address: 'relay',
      port: 0,
      lastSeen: DateTime.now(),
    );
  }

  void selectPeer(String? id) {
    if (id == null) {
      _selectedPeerIds.clear();
    } else if (_selectedPeerIds.contains(id)) {
      _selectedPeerIds.remove(id);
    } else {
      _selectedPeerIds.add(id);
    }
    if (!_disposed) notifyListeners();
  }

  void selectOnlyPeer(String? id) {
    _selectedPeerIds.clear();
    if (id != null) _selectedPeerIds.add(id);
    if (!_disposed) notifyListeners();
  }

  void selectAllOnlinePaired() {
    final selectable = discoveredDevices
        .where((device) => store.peerById(device.id) != null)
        .map((device) => device.id);
    _selectedPeerIds
      ..clear()
      ..addAll(selectable);
    if (!_disposed) notifyListeners();
  }

  void setComposerText(String value) {
    if (_composerText == value) return;
    _composerText = value;
  }

  Future<void> renameSelf(String name) async {
    await store.renameSelf(name);
    _client?.localName = store.identity.name;
    _discovery?.updateName(store.identity.name);
    await _relay?.updateIdentity();
  }

  Future<String?> connectManualAddress(String input) async {
    var value = input.trim();
    if (value.isEmpty) return '请输入另一台设备显示的 IP:端口';
    if (!value.contains('://')) value = 'http://$value';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty || uri.port <= 0 || uri.port > 65535) {
      return '地址格式应为 192.168.1.2:端口';
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.getUrl(
        Uri(
          scheme: 'http',
          host: uri.host,
          port: uri.port,
          path: '/api/v1/info',
        ),
      );
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        builder.add(chunk);
        if (builder.length > 32 * 1024) return '对方返回的信息异常';
      }
      if (response.statusCode != HttpStatus.ok) {
        return '该地址不是可用的随传设备';
      }
      final data = jsonDecode(utf8.decode(builder.takeBytes()));
      if (data is! Map || data['app'] != 'suichuan') {
        return '该地址不是随传设备';
      }
      final device = DiscoveredDevice(
        id: data['deviceId'] as String,
        name: data['name'] as String,
        platform: appPlatformFrom(data['platform'] as String?),
        address: uri.host,
        port: uri.port,
        lastSeen: DateTime.now(),
        pairingSession: data['pairingSession'] as String?,
        pairingPublicKey: data['pairingPublicKey'] as String?,
        pairingExpiresAt: data['pairingExpiresAt'] as int?,
      );
      if (device.id == store.identity.id) return '这是本机地址，请输入另一台设备的地址';
      _routeChecks.remove(device.id);
      _manualDevices[device.id] = device;
      _announceToPairedDevice(device);
      unawaited(drainOutbox());
      if (!_disposed) notifyListeners();
      return null;
    } on Object {
      return '无法连接该地址，请确认对方 App 正打开、地址和端口正确，并允许防火墙访问';
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> configureRelay(String url) async {
    final value = url.trim();
    if (value.isNotEmpty) {
      final uri = Uri.tryParse(value);
      if (uri == null ||
          (uri.scheme != 'wss' && uri.scheme != 'ws') ||
          uri.host.isEmpty) {
        return '请输入完整的 wss:// 或 ws:// 中转地址';
      }
      if (uri.scheme == 'ws' &&
          uri.host != 'localhost' &&
          uri.host != '127.0.0.1' &&
          uri.host != '10.0.2.2') {
        return '公网中转必须使用 wss:// 加密连接';
      }
    }
    await store.setRelayUrl(value);
    await _relay?.configure(value);
    if (!_disposed) notifyListeners();
    return null;
  }

  Future<void> startPairing() async {
    final keyPair = await crypto.newEphemeralKeyPair();
    final publicKey = await crypto.publicKeyOf(keyPair);
    final session = PairingSession(
      id: crypto.randomHex(12),
      code: crypto.randomPairingCode(),
      keyPair: keyPair,
      publicKey: publicKey,
      expiresAt: DateTime.now().add(const Duration(minutes: 2)),
    );
    pairing.current = session;
    _discovery?.setPairingOffer(
      sessionId: session.id,
      publicKey: base64.encode(publicKey.bytes),
      expiresAt: session.expiresAt,
    );
    _relay?.publishPairing(session);
    _pairingTimer?.cancel();
    _pairingTimer = Timer(session.expiresAt.difference(DateTime.now()), () {
      if (pairing.current?.id == session.id) {
        pairing.clear();
        _discovery?.clearPairingOffer();
        _relay?.publishPairing(null);
        if (!_disposed) notifyListeners();
      }
    });
    if (!_disposed) notifyListeners();
  }

  void cancelPairing() {
    _pairingTimer?.cancel();
    pairing.clear();
    _discovery?.clearPairingOffer();
    _relay?.publishPairing(null);
    if (!_disposed) notifyListeners();
  }

  String? pairingInviteUri() {
    final session = currentPairing;
    if (session == null) return null;
    final useRelay = _relay?.isConnected ?? false;
    if (localAddresses.isEmpty && !useRelay) return null;
    return Uri(
      scheme: 'suichuan',
      host: 'pair',
      queryParameters: {
        'session': session.id,
        'code': session.code,
        'pub': base64.encode(session.publicKey.bytes),
        'host': useRelay ? 'relay' : localAddresses.first,
        'port': useRelay ? '0' : serverPort.toString(),
        'transport': useRelay ? 'relay' : 'lan',
        'id': store.identity.id,
        'name': store.identity.name,
        'platform': store.identity.platform.name,
      },
    ).toString();
  }

  DiscoveredDevice? deviceFromInvite(String raw) {
    try {
      final uri = Uri.parse(raw.trim());
      if (uri.scheme != 'suichuan' || uri.host != 'pair') return null;
      final query = uri.queryParameters;
      final port = int.tryParse(query['port'] ?? '');
      if (query['session'] == null ||
          query['code'] == null ||
          query['pub'] == null ||
          query['host'] == null ||
          query['id'] == null ||
          port == null) {
        return null;
      }
      final relay = query['transport'] == 'relay';
      return DiscoveredDevice(
        id: query['id']!,
        name: query['name'] ?? '待配对设备',
        platform: appPlatformFrom(query['platform']),
        address: relay ? 'relay' : query['host']!,
        port: relay ? 0 : port,
        lastSeen: DateTime.now(),
        pairingSession: query['session'],
        pairingPublicKey: query['pub'],
        pairingExpiresAt: DateTime.now()
            .add(const Duration(minutes: 2))
            .millisecondsSinceEpoch,
      );
    } catch (_) {
      return null;
    }
  }

  Future<String?> pairWithCode(DiscoveredDevice target, String code) async {
    final normalized = crypto.normalizePairingCode(code);
    if (normalized.length != 8) return '请输入接收端显示的 8 位配对码';
    try {
      late PairedDevice paired;
      if (target.address == 'relay') {
        paired = await _relay!.pair(target: target, pairingCode: normalized);
      } else {
        try {
          paired = await _client!.pair(target: target, pairingCode: normalized);
        } on Object {
          final relayTarget = _relayTarget(target.id);
          if (relayTarget == null || !relayTarget.pairingOpen) rethrow;
          paired = await _relay!.pair(
            target: relayTarget,
            pairingCode: normalized,
          );
        }
      }
      await store.upsertPeer(
        TrustedPeer(
          id: paired.id,
          name: paired.name,
          platform: paired.platform,
          address: paired.address,
          port: paired.port,
          token: paired.token,
          publicKey: paired.publicKey,
          lastSeen: DateTime.now(),
        ),
      );
      if (paired.address != 'relay') {
        _routeChecks.remove(paired.id);
        _manualDevices[paired.id] = DiscoveredDevice(
          id: paired.id,
          name: paired.name,
          platform: paired.platform,
          address: target.address,
          port: target.port,
          lastSeen: DateTime.now(),
        );
        _announceToPairedDevice(_manualDevices[paired.id]!);
      }
      selectOnlyPeer(paired.id);
      if (store.defaultPeerId == null) {
        await store.setDefaultPeer(paired.id);
      }
      return null;
    } on ProtocolException catch (error) {
      return error.message;
    } on SocketException {
      return target.address == 'relay'
          ? '公网中转未连接，请检查网络后再试'
          : '无法连接该设备，请确认双方在同一 Wi-Fi 且接收端保持打开';
    } catch (_) {
      return '配对失败，请刷新对方的配对码后重试';
    }
  }

  DiscoveredDevice? _relayTarget(String deviceId) {
    final relay = _relay;
    if (relay == null || !relay.isConnected) return null;
    final device = relay.deviceById(deviceId);
    if (device == null) return null;
    return DiscoveredDevice(
      id: device.id,
      name: device.name,
      platform: device.platform,
      address: 'relay',
      port: 0,
      lastSeen: DateTime.now(),
      pairingSession: device.pairingSession,
      pairingPublicKey: device.pairingPublicKey,
      pairingExpiresAt: device.pairingExpiresAt,
    );
  }

  TrustedPeer? _relayPeerView(TrustedPeer peer) {
    if (!(_relay?.isConnected ?? false) ||
        _relay?.deviceById(peer.id) == null) {
      return null;
    }
    return peer.copyWith(address: 'relay', port: 0);
  }

  Future<String?> pairWithInvite(String raw) async {
    final target = deviceFromInvite(raw);
    if (target == null) return '这不是有效的随传配对二维码';
    final uri = Uri.parse(raw.trim());
    return pairWithCode(target, uri.queryParameters['code'] ?? '');
  }

  Future<String?> pickFiles() async {
    try {
      final files = await FilePicker.pickFiles();
      for (final picked in files) {
        final path = picked.path;
        if (path == null) continue;
        final size = await picked.length() ?? await File(path).length();
        await addDraftFile(path: path, name: picked.name, size: size);
      }
      return null;
    } catch (_) {
      return '无法打开文件选择器';
    }
  }

  // Dropping files is like picking them, not an Android share intent: even
  // when auto-send is enabled, the user reviews this batch before sending.
  Future<String> addDroppedFiles(Iterable<String> paths) async {
    final pending = <DraftFile>[];
    final seen = <String>{};
    var duplicate = 0;
    var skipped = 0;
    for (final path in paths) {
      if (_disposed) return '';
      if (!p.isAbsolute(path) || path.contains('\u0000')) {
        skipped++;
        continue;
      }
      if (!seen.add(p.canonicalize(path))) {
        duplicate++;
        continue;
      }
      final stat = await FileStat.stat(path);
      if (stat.type != FileSystemEntityType.file) {
        skipped++;
        continue;
      }
      final name = p.basename(path);
      pending.add(
        DraftFile(
          id: crypto.randomHex(12),
          path: path,
          name: name,
          size: stat.size,
          kind: _kindFromName(name, mimeType: null),
        ),
      );
    }
    if (_disposed) return '';
    // Check again at commit time, in case another drop finished during stat.
    final existing = _draftFiles.map((d) => p.canonicalize(d.path)).toSet();
    final before = _draftFiles.length;
    _draftFiles.addAll(
      pending.where((d) => !existing.contains(p.canonicalize(d.path))),
    );
    final added = _draftFiles.length - before;
    duplicate += pending.length - added;
    if (added > 0) notifyListeners();
    if (added == 0 && duplicate == 0) return '请拖入可用的文件，文件夹请先打包';
    return [
      if (added > 0) '已添加 $added 个文件，确认后点发送',
      if (duplicate > 0) '已跳过 $duplicate 个重复文件',
      if (skipped > 0) '已跳过 $skipped 个文件夹或不可用项',
    ].join(' · ');
  }

  Future<String?> pickFolder() async {
    if (_preparingFolder) return null;
    StagedFolder? staged;
    try {
      staged = await FolderPickerBridge.pick();
      if (staged == null) return null;
      final folderName = staged.name.trim();
      if (folderName.isEmpty) return '无法识别所选文件夹';
      _preparingFolder = true;
      _folderProgress = 0;
      if (!_disposed) notifyListeners();
      final temp = await getTemporaryDirectory();
      final output = File(
        p.join(temp.path, 'suichuan_folder_${crypto.randomHex(8)}.zip'),
      );
      await FolderArchive.create(
        source: staged.directory,
        destination: output,
        onProgress: (value) {
          _folderProgress = value.clamp(0, 1);
          if (!_disposed) notifyListeners();
        },
      );
      final archiveName = folderName.toLowerCase().endsWith('.zip')
          ? folderName
          : '$folderName.zip';
      await addDraftFile(
        path: output.path,
        name: archiveName,
        size: await output.length(),
        isFolderArchive: true,
        isTemporary: true,
      );
      return null;
    } catch (_) {
      return '无法打包所选文件夹，请检查存储空间或文件夹权限';
    } finally {
      if (_preparingFolder) {
        _preparingFolder = false;
        _folderProgress = 0;
        if (!_disposed) notifyListeners();
      }
      if (staged?.cleanupPath != null) {
        try {
          final cleanup = Directory(staged!.cleanupPath!);
          if (await cleanup.exists()) await cleanup.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<void> addDraftFile({
    required String path,
    required String name,
    required int size,
    bool isFolderArchive = false,
    bool isTemporary = false,
  }) async {
    if (_draftFiles.any((item) => item.path == path)) return;
    _draftFiles.add(
      DraftFile(
        id: crypto.randomHex(12),
        path: path,
        name: name,
        size: size,
        kind: _kindFromName(name, mimeType: null),
        isFolderArchive: isFolderArchive,
        isTemporary: isTemporary,
      ),
    );
    if (!_disposed) notifyListeners();
  }

  void removeDraftFile(String id) {
    final matches = _draftFiles.where((item) => item.id == id).toList();
    _draftFiles.removeWhere((item) => item.id == id);
    for (final draft in matches) {
      if (draft.isTemporary) unawaited(_deleteFileQuietly(draft.path));
    }
    if (!_disposed) notifyListeners();
  }

  void clearDraftFiles() {
    for (final draft in _draftFiles) {
      if (draft.isTemporary) unawaited(_deleteFileQuietly(draft.path));
    }
    _draftFiles.clear();
    if (!_disposed) notifyListeners();
  }

  Future<void> _deleteFileQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> acceptSharedPayload({
    String? text,
    List<Map<String, dynamic>> files = const [],
  }) async {
    final sharedPaths = <String>{};
    final sharedText = text?.trim();
    if (sharedText != null && sharedText.isNotEmpty) {
      _composerText = sharedText;
    }
    for (final item in files) {
      final path = item['path'];
      final name = item['name'];
      final mimeType = item['mimeType'] as String?;
      if (path is! String || name is! String) continue;
      final file = File(path);
      if (!await file.exists()) continue;
      if (_draftFiles.any((d) => d.path == path)) continue;
      await addDraftFile(path: path, name: name, size: await file.length());
      sharedPaths.add(path);
      if (mimeType != null) {
        final index = _draftFiles.indexWhere((draft) => draft.path == path);
        if (index >= 0) {
          final item = _draftFiles[index];
          _draftFiles[index] = DraftFile(
            id: item.id,
            path: item.path,
            name: item.name,
            size: item.size,
            kind: _kindFromName(name, mimeType: mimeType),
          );
        }
      }
    }
    _attentionCounter++;
    notifyListeners();

    final defaultPeerId = store.defaultPeerId;
    if (!store.autoSendDefault ||
        defaultPeerId == null ||
        !isOnline(defaultPeerId)) {
      return;
    }
    if (sharedText != null && sharedText.isNotEmpty) {
      final error = await sendTextTo(defaultPeerId, sharedText);
      if (error == null && _composerText == sharedText) _composerText = '';
    }
    final drafts = _draftFiles
        .where((d) => sharedPaths.contains(d.path))
        .toList();
    for (final draft in drafts) {
      await sendFileTo(defaultPeerId, draft);
    }
    notifyListeners();
  }

  TransferKind _kindFromName(String name, {String? mimeType}) {
    final extension = p.extension(name).toLowerCase();
    if (mimeType?.startsWith('image/') == true ||
        const {
          '.jpg',
          '.jpeg',
          '.png',
          '.gif',
          '.webp',
          '.heic',
          '.bmp',
        }.contains(extension)) {
      return TransferKind.image;
    }
    if (mimeType?.startsWith('video/') == true ||
        const {
          '.mp4',
          '.mov',
          '.mkv',
          '.avi',
          '.webm',
          '.m4v',
        }.contains(extension)) {
      return TransferKind.video;
    }
    return TransferKind.file;
  }

  Future<String?> sendTextTo(
    String peerId,
    String text, {
    TransferRecord? pending,
  }) async {
    if (text.trim().isEmpty) return '请先输入要发送的文字';
    final peer = onlinePeer(peerId);
    if (peer == null) return '目标设备不在线';
    final id = pending?.id ?? crypto.randomHex(16);
    final now = DateTime.now();
    store.upsertRecord(
      TransferRecord(
        id: id,
        batchId: pending?.batchId,
        sourceModified: pending?.sourceModified,
        direction: TransferDirection.sent,
        peerId: peer.id,
        peerName: peer.name,
        kind: TransferKind.text,
        status: TransferStatus.sending,
        createdAt: pending?.createdAt ?? now,
        text: text,
      ),
      persist: false,
    );
    try {
      final channel = _channelFor(peer);
      if (channel != null) {
        await channel.sendText(peer: peer, transferId: id, text: text);
      } else {
        try {
          await _client!.sendText(
            peer: peer,
            address: peer.address,
            port: peer.port,
            transferId: id,
            text: text,
          );
        } on Object {
          final relayPeer = _relayPeerView(peer);
          if (relayPeer == null) rethrow;
          await _relay!.sendText(peer: relayPeer, transferId: id, text: text);
        }
      }
      final record = store.recordById(id)!;
      store.upsertRecord(
        record.copyWith(
          status: TransferStatus.completed,
          completedAt: DateTime.now(),
        ),
      );
      return null;
    } catch (error) {
      final record = store.recordById(id)!;
      store.upsertRecord(
        record.copyWith(
          status: TransferStatus.failed,
          error: _describeError(error),
        ),
      );
      return _describeError(error);
    }
  }

  Future<String?> sendTextToTargets(
    Iterable<String> peerIds,
    String text,
  ) async {
    final targets = peerIds.toSet().toList();
    if (targets.isEmpty) return '请先选择至少一台在线设备';
    String? firstError;
    for (final peerId in targets) {
      final error = await sendTextTo(peerId, text);
      firstError ??= error;
    }
    return firstError;
  }

  Future<String?> sendDraftFilesTo(String peerId) async {
    return sendDraftFilesToTargets({peerId});
  }

  Future<String?> sendDraftFilesToTargets(Iterable<String> peerIds) async {
    if (_draftFiles.isEmpty) return '请先选择文件';
    final targets = peerIds.toSet().toList();
    if (targets.isEmpty) return '请先选择至少一台在线设备';
    final files = List<DraftFile>.from(_draftFiles);
    String? firstError;
    for (final draft in files) {
      var allTargetsSucceeded = true;
      for (final peerId in targets) {
        final error = await sendFileTo(peerId, draft, keepDraft: true);
        if (error != null) {
          allTargetsSucceeded = false;
          firstError ??= error;
        }
      }
      if (allTargetsSucceeded) {
        _discardDraft(draft.id);
      }
    }
    return firstError;
  }

  Future<String?> sendFileTo(
    String peerId,
    DraftFile draft, {
    bool keepDraft = false,
    TransferRecord? pending,
  }) async {
    final peer = onlinePeer(peerId);
    if (peer == null) return '目标设备不在线';
    final id = pending?.id ?? crypto.randomHex(16);
    store.upsertRecord(
      TransferRecord(
        id: id,
        batchId: pending?.batchId,
        sourceModified: pending?.sourceModified,
        direction: TransferDirection.sent,
        peerId: peer.id,
        peerName: peer.name,
        kind: draft.kind,
        status: TransferStatus.sending,
        createdAt: pending?.createdAt ?? DateTime.now(),
        fileName: draft.name,
        filePath: draft.path,
        size: draft.size,
      ),
    );
    final job = TransferJob();
    _jobs[id] = job;
    try {
      void onProgress(int transferred) {
        store.updateProgress(id, transferred);
      }

      final channel = _channelFor(peer);
      if (channel != null) {
        await channel.sendFile(
          peer: peer,
          transferId: id,
          filePath: draft.path,
          kind: draft.kind,
          job: job,
          onProgress: onProgress,
        );
      } else {
        try {
          await _client!.sendFile(
            peer: peer,
            address: peer.address,
            port: peer.port,
            transferId: id,
            filePath: draft.path,
            kind: draft.kind,
            job: job,
            onProgress: onProgress,
          );
        } on TransferCancelled {
          rethrow;
        } on Object {
          await job.checkpoint();
          final relayPeer = _relayPeerView(peer);
          if (relayPeer == null) rethrow;
          await _relay!.sendFile(
            peer: relayPeer,
            transferId: id,
            filePath: draft.path,
            kind: draft.kind,
            job: job,
            onProgress: onProgress,
          );
        }
      }
      final record = store.recordById(id);
      if (record == null) return '记录已删除';
      store.upsertRecord(
        record.copyWith(
          status: TransferStatus.completed,
          transferred: draft.size,
          completedAt: DateTime.now(),
        ),
      );
      if (!keepDraft) _discardDraft(draft.id);
      return null;
    } on TransferCancelled {
      final record = store.recordById(id);
      if (record == null) return '记录已删除';
      store.upsertRecord(
        record.copyWith(status: TransferStatus.cancelled, error: '已取消'),
      );
      return '已取消发送';
    } catch (error) {
      final record = store.recordById(id);
      if (record == null) return '记录已删除';
      store.upsertRecord(
        record.copyWith(
          status: TransferStatus.failed,
          error: _describeError(error),
        ),
      );
      return _describeError(error);
    } finally {
      _jobs.remove(id);
    }
  }

  void _discardDraft(String id) {
    final matches = _draftFiles.where((item) => item.id == id).toList();
    _draftFiles.removeWhere((item) => item.id == id);
    for (final draft in matches) {
      if (draft.isTemporary) unawaited(_deleteFileQuietly(draft.path));
    }
    if (!_disposed) notifyListeners();
  }

  void pauseTransfer(String id) {
    final job = _jobs[id];
    final record = store.recordById(id);
    if (job == null || job.cancelled || record == null) return;
    job.pause();
    store.upsertRecord(record.copyWith(status: TransferStatus.paused));
  }

  void resumeTransfer(String id) {
    final job = _jobs[id];
    final record = store.recordById(id);
    if (job == null || job.cancelled || record == null) return;
    job.resume();
    store.upsertRecord(record.copyWith(status: TransferStatus.sending));
  }

  void cancelTransfer(String id) {
    final job = _jobs[id];
    if (job == null) return;
    job.cancel();
    final record = store.recordById(id);
    if (record != null && record.isActive) {
      store.upsertRecord(
        record.copyWith(status: TransferStatus.cancelled, error: '已取消'),
      );
    }
  }

  bool hasJob(String id) => _jobs.containsKey(id);

  RelayService? _channelFor(TrustedPeer peer) {
    if (peer.address == 'relay') return _relay;
    // A received UDP packet alone doesn't prove a TCP route back.
    final direct = _manualDevices[peer.id];
    if (direct?.address == peer.address && direct?.port == peer.port) {
      return null;
    }
    return _links[peer.id];
  }

  String _describeError(Object error) {
    if (error is ProtocolException) return error.message;
    return '传输失败，请检查网络后重试';
  }

  List<TransferRecord> get poolRecords {
    return store.history
        .where(
          (record) =>
              record.inPool &&
              record.kind != TransferKind.text &&
              record.filePath != null,
        )
        .toList();
  }

  Future<String?> addRecordToPool(String id) async {
    final record = store.recordById(id);
    final sourcePath = record?.filePath;
    if (record == null || sourcePath == null) return '该记录没有可用文件';
    final source = File(sourcePath);
    if (!await source.exists()) return '原文件已不存在';
    try {
      final directory = await _ensurePoolDirectory();
      final target = _uniqueFile(
        directory,
        record.fileName ?? p.basename(sourcePath),
      );
      await source.copy(target.path);
      store.upsertRecord(
        record.copyWith(
          filePath: target.path,
          inPool: true,
          poolAddedAt: DateTime.now(),
          poolPinned: false,
        ),
      );
      return null;
    } catch (_) {
      return '复制到备传池失败，请检查磁盘空间';
    }
  }

  Future<void> setPoolPinned(Set<String> ids, bool pinned) async {
    for (final id in ids) {
      final record = store.recordById(id);
      if (record != null) {
        store.upsertRecord(record.copyWith(poolPinned: pinned));
      }
    }
  }

  Future<void> removeFromPool(
    Set<String> ids, {
    required bool deleteRecords,
  }) async {
    final records = ids
        .map(store.recordById)
        .whereType<TransferRecord>()
        .toList();
    for (final record in records) {
      final path = record.filePath;
      if (path != null && _isManagedPath(path)) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
    if (deleteRecords) {
      await store.removeRecords(ids);
      return;
    }
    for (final record in records) {
      store.upsertRecord(
        record.copyWith(
          inPool: false,
          clearPoolAddedAt: true,
          clearFilePath: true,
          poolPinned: false,
        ),
      );
    }
  }

  Future<void> deleteRecords(Set<String> ids) async {
    final active = ids.where((id) => _jobs.containsKey(id)).toList();
    for (final id in active) {
      _jobs[id]?.cancel();
    }
    final withPool = ids
        .map(store.recordById)
        .whereType<TransferRecord>()
        .where((record) => record.inPool)
        .map((record) => record.id)
        .toSet();
    if (withPool.isNotEmpty) {
      await removeFromPool(withPool, deleteRecords: true);
    }
    final remaining = ids.difference(withPool);
    if (remaining.isNotEmpty) await store.removeRecords(remaining);
  }

  bool _isManagedPath(String path) {
    final root = _poolDirectory?.path;
    if (root == null) return false;
    final normalizedRoot = p.normalize(root).toLowerCase();
    final normalizedPath = p.normalize(path).toLowerCase();
    return normalizedPath == normalizedRoot ||
        normalizedPath.startsWith('$normalizedRoot${p.separator}');
  }

  File _uniqueFile(Directory directory, String fileName) {
    var candidate = File(p.join(directory.path, fileName));
    if (!candidate.existsSync()) return candidate;
    final extension = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    var counter = 1;
    while (candidate.existsSync()) {
      candidate = File(p.join(directory.path, '$stem ($counter)$extension'));
      counter++;
    }
    return candidate;
  }

  Future<void> cleanupExpiredPool({bool notify = true}) async {
    final days = store.poolRetentionDays;
    if (days == 0) return;
    final cutoff = DateTime.now().subtract(Duration(days: days));
    var changed = false;
    final remove = <String>{};
    for (final record in store.history) {
      if (record.isActive || record.poolPinned) continue;
      final addedAt =
          record.poolAddedAt ?? record.completedAt ?? record.createdAt;
      if (addedAt.isAfter(cutoff)) continue;
      final path = record.filePath;
      if (record.inPool && path != null && _isManagedPath(path)) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } on FileSystemException {
          continue;
        }
      }
      if (!record.createdAt.isBefore(store.inboxStarted)) {
        remove.add(record.id);
      } else if (record.inPool) {
        changed = true;
        store.upsertRecord(
          record.copyWith(
            inPool: false,
            clearPoolAddedAt: true,
            clearFilePath: true,
          ),
          persist: false,
        );
      }
    }
    if (remove.isNotEmpty) {
      await store.removeRecords(remove);
    } else if (changed) {
      await store.persistHistory();
    }
    if (notify && changed && !_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _guard?.dispose();
    store.removeListener(_storeChanged);
    _pruneTimer?.cancel();
    _pairingTimer?.cancel();
    _poolTimer?.cancel();
    _client?.dispose();
    for (final link in _links.values) {
      link.dispose();
    }
    _links.clear();
    _relay?.removeListener(_relayChanged);
    _relay?.dispose();
    unawaited(_discovery?.stop() ?? Future.value());
    unawaited(_server?.close() ?? Future.value());
    super.dispose();
  }
}
