import 'dart:io';

enum AppPlatform { android, windows, macos, linux, ios, web, unknown }

AppPlatform currentPlatform() {
  if (Platform.isAndroid) return AppPlatform.android;
  if (Platform.isWindows) return AppPlatform.windows;
  if (Platform.isMacOS) return AppPlatform.macos;
  if (Platform.isLinux) return AppPlatform.linux;
  if (Platform.isIOS) return AppPlatform.ios;
  return AppPlatform.unknown;
}

AppPlatform appPlatformFrom(String? value) {
  return AppPlatform.values.firstWhere(
    (item) => item.name == value,
    orElse: () => AppPlatform.unknown,
  );
}

String platformLabel(AppPlatform platform) {
  return switch (platform) {
    AppPlatform.android => 'Android',
    AppPlatform.windows => 'Windows',
    AppPlatform.macos => 'macOS',
    AppPlatform.linux => 'Linux',
    AppPlatform.ios => 'iPhone / iPad',
    AppPlatform.web => '浏览器',
    AppPlatform.unknown => '未知设备',
  };
}

class DeviceIdentity {
  const DeviceIdentity({
    required this.id,
    required this.name,
    required this.platform,
    required this.publicKey,
  });

  final String id;
  final String name;
  final AppPlatform platform;
  final String publicKey;

  DeviceIdentity copyWith({String? name, String? publicKey}) {
    return DeviceIdentity(
      id: id,
      name: name ?? this.name,
      platform: platform,
      publicKey: publicKey ?? this.publicKey,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'platform': platform.name,
    'publicKey': publicKey,
  };

  factory DeviceIdentity.fromJson(Map<String, dynamic> json) {
    return DeviceIdentity(
      id: json['id'] as String,
      name: json['name'] as String,
      platform: appPlatformFrom(json['platform'] as String?),
      publicKey: json['publicKey'] as String? ?? '',
    );
  }
}

class DiscoveredDevice {
  const DiscoveredDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.address,
    required this.port,
    required this.lastSeen,
    this.pairingSession,
    this.pairingPublicKey,
    this.pairingExpiresAt,
  });

  final String id;
  final String name;
  final AppPlatform platform;
  final String address;
  final int port;
  final DateTime lastSeen;
  final String? pairingSession;
  final String? pairingPublicKey;
  final int? pairingExpiresAt;

  bool get pairingOpen {
    final expiry = pairingExpiresAt;
    return pairingSession != null &&
        pairingPublicKey != null &&
        expiry != null &&
        expiry > DateTime.now().millisecondsSinceEpoch;
  }
}

class TrustedPeer {
  const TrustedPeer({
    required this.id,
    required this.name,
    required this.platform,
    required this.address,
    required this.port,
    required this.token,
    required this.publicKey,
    required this.lastSeen,
  });

  final String id;
  final String name;
  final AppPlatform platform;
  final String address;
  final int port;
  final String token;
  final String publicKey;
  final DateTime lastSeen;

  TrustedPeer copyWith({
    String? name,
    String? address,
    int? port,
    DateTime? lastSeen,
    String? publicKey,
  }) {
    return TrustedPeer(
      id: id,
      name: name ?? this.name,
      platform: platform,
      address: address ?? this.address,
      port: port ?? this.port,
      token: token,
      publicKey: publicKey ?? this.publicKey,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'platform': platform.name,
    'address': address,
    'port': port,
    'token': token,
    'publicKey': publicKey,
    'lastSeen': lastSeen.millisecondsSinceEpoch,
  };

  factory TrustedPeer.fromJson(Map<String, dynamic> json) {
    return TrustedPeer(
      id: json['id'] as String,
      name: json['name'] as String? ?? '已配对设备',
      platform: appPlatformFrom(json['platform'] as String?),
      address: json['address'] as String? ?? '',
      port: json['port'] as int? ?? 0,
      token: json['token'] as String,
      publicKey: json['publicKey'] as String? ?? '',
      lastSeen: DateTime.fromMillisecondsSinceEpoch(
        json['lastSeen'] as int? ?? 0,
      ),
    );
  }
}

enum TransferDirection { sent, received }

enum TransferKind { text, image, video, file }

enum TransferStatus {
  queued,
  preparing,
  sending,
  paused,
  receiving,
  completing,
  completed,
  failed,
  cancelled,
}

class TransferRecord {
  const TransferRecord({
    required this.id,
    required this.direction,
    required this.peerId,
    required this.peerName,
    required this.kind,
    required this.status,
    required this.createdAt,
    this.text,
    this.fileName,
    this.filePath,
    this.mimeType,
    this.size = 0,
    this.transferred = 0,
    this.error,
    this.completedAt,
    this.inPool = false,
    this.poolAddedAt,
    this.poolPinned = false,
    this.partialId,
    this.sourceModified,
    this.batchId,
  });

  final String id;
  final TransferDirection direction;
  final String peerId;
  final String peerName;
  final TransferKind kind;
  final TransferStatus status;
  final DateTime createdAt;
  final String? text;
  final String? fileName;
  final String? filePath;
  final String? mimeType;
  final int size;
  final int transferred;
  final String? error;
  final DateTime? completedAt;
  final bool inPool;
  final DateTime? poolAddedAt;
  final bool poolPinned;
  final String? partialId;
  final int? sourceModified;
  final String? batchId;

  bool get hasCompletedFile =>
      status == TransferStatus.completed &&
      kind != TransferKind.text &&
      filePath?.isNotEmpty == true;

  bool get isTerminal =>
      status == TransferStatus.completed ||
      status == TransferStatus.failed ||
      status == TransferStatus.cancelled;

  bool get isActive =>
      status == TransferStatus.preparing ||
      status == TransferStatus.sending ||
      status == TransferStatus.receiving ||
      status == TransferStatus.completing ||
      status == TransferStatus.paused;

  double get progress {
    if (kind == TransferKind.text) {
      return status == TransferStatus.completed ? 1 : 0;
    }
    if (size <= 0) return status == TransferStatus.completed ? 1 : 0;
    return (transferred / size).clamp(0.0, 1.0);
  }

  TransferRecord copyWith({
    TransferStatus? status,
    int? transferred,
    String? filePath,
    String? error,
    bool clearError = false,
    DateTime? completedAt,
    bool? inPool,
    DateTime? poolAddedAt,
    bool? poolPinned,
    bool clearPoolAddedAt = false,
    bool clearFilePath = false,
  }) {
    return TransferRecord(
      id: id,
      direction: direction,
      peerId: peerId,
      peerName: peerName,
      kind: kind,
      status: status ?? this.status,
      createdAt: createdAt,
      text: text,
      fileName: fileName,
      filePath: clearFilePath ? null : filePath ?? this.filePath,
      mimeType: mimeType,
      size: size,
      transferred: transferred ?? this.transferred,
      error: clearError ? null : error ?? this.error,
      completedAt: completedAt ?? this.completedAt,
      inPool: inPool ?? this.inPool,
      poolAddedAt: clearPoolAddedAt ? null : poolAddedAt ?? this.poolAddedAt,
      poolPinned: poolPinned ?? this.poolPinned,
      partialId:
          status == TransferStatus.completed ||
              status == TransferStatus.cancelled
          ? null
          : partialId,
      sourceModified: sourceModified,
      batchId: batchId,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'direction': direction.name,
    'peerId': peerId,
    'peerName': peerName,
    'kind': kind.name,
    'status': status.name,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'text': text,
    'fileName': fileName,
    'filePath': filePath,
    'mimeType': mimeType,
    'size': size,
    'transferred': transferred,
    'error': error,
    'completedAt': completedAt?.millisecondsSinceEpoch,
    'inPool': inPool,
    'poolAddedAt': poolAddedAt?.millisecondsSinceEpoch,
    'poolPinned': poolPinned,
    if (partialId != null) 'partialId': partialId,
    'sourceModified': sourceModified,
    'batchId': batchId,
  };

  factory TransferRecord.fromJson(Map<String, dynamic> json) {
    return TransferRecord(
      id: json['id'] as String,
      direction: TransferDirection.values.firstWhere(
        (item) => item.name == json['direction'],
      ),
      peerId: json['peerId'] as String? ?? '',
      peerName: json['peerName'] as String? ?? '未知设备',
      kind: TransferKind.values.firstWhere((item) => item.name == json['kind']),
      status: TransferStatus.values.firstWhere(
        (item) => item.name == json['status'],
      ),
      createdAt: DateTime.fromMillisecondsSinceEpoch(json['createdAt'] as int),
      text: json['text'] as String?,
      fileName: json['fileName'] as String?,
      filePath: json['filePath'] as String?,
      mimeType: json['mimeType'] as String?,
      size: json['size'] as int? ?? 0,
      transferred: json['transferred'] as int? ?? 0,
      error: json['error'] as String?,
      completedAt: json['completedAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(json['completedAt'] as int),
      inPool: json['inPool'] as bool? ?? false,
      poolAddedAt: json['poolAddedAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(json['poolAddedAt'] as int),
      poolPinned: json['poolPinned'] as bool? ?? false,
      partialId: json['partialId'] as String?,
      sourceModified: json['sourceModified'] as int?,
      batchId: json['batchId'] as String?,
    );
  }
}
