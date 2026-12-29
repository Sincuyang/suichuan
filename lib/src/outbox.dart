part of 'app_controller.dart';

/// Persist one delivery per recipient. Discovery wakes this queue locally;
/// neither an empty queue nor an offline peer causes HTTP polling.
extension SharedInbox on AppController {
  Future<String?> enqueueInbox() async {
    final members = store.peers
        .where((peer) => store.members.contains(peer.id))
        .toList();
    if (members.isEmpty) return '请先选择共享设备';
    final text = composerText.trim();
    final files = draftFiles;
    if (text.isEmpty && files.isEmpty) return '请输入文字或添加文件';
    final pending = <TransferRecord>[];
    for (final file in <DraftFile?>[if (text.isNotEmpty) null, ...files]) {
      final batch = crypto.randomHex(16);
      final stat = file == null ? null : await FileStat.stat(file.path);
      if (file != null &&
          (stat!.type != FileSystemEntityType.file || stat.size != file.size)) {
        return '文件已变动，请重新选择 ${file.name}';
      }
      for (final peer in members) {
        pending.add(
          TransferRecord(
            id: crypto.randomHex(16),
            batchId: batch,
            peerId: peer.id,
            peerName: peer.name,
            createdAt: DateTime.now(),
            direction: TransferDirection.sent,
            kind: file?.kind ?? TransferKind.text,
            status: TransferStatus.queued,
            fileName: file?.name,
            filePath: file?.path,
            size: file?.size ?? 0,
            sourceModified: stat?.modified.microsecondsSinceEpoch,
            text: file == null ? text : null,
          ),
        );
      }
    }
    if (_disposed || members.any((peer) => !store.members.contains(peer.id))) {
      return '共享设备已变更，请重新发送';
    }
    await store.addPending(pending);
    if (composerText.trim() == text) setComposerText('');
    _draftFiles.removeWhere(files.contains);
    if (!_disposed) {
      _storeChanged();
      unawaited(drainOutbox());
    }
    return null;
  }

  bool _expired(TransferRecord r) {
    final days = store.poolRetentionDays;
    return days > 0 &&
        DateTime.now().difference(r.createdAt) >= Duration(days: days);
  }

  bool _canDeliver(TransferRecord r) =>
      r.status == TransferStatus.queued &&
      store.members.contains(r.peerId) &&
      store.peerById(r.peerId) != null &&
      !_expired(r) &&
      isOnline(r.peerId);

  Future<void> drainOutbox() async {
    if (_draining || _disposed || !_initialized) return;
    _draining = true;
    try {
      while (!_disposed) {
        final r = store.history.reversed.where(_canDeliver).firstOrNull;
        if (r == null) break;
        if (r.kind == TransferKind.text) {
          await sendTextTo(r.peerId, r.text!, pending: r);
        } else {
          final path = r.filePath!;
          final stat = await FileStat.stat(path);
          if (_disposed) break;
          if (store.recordById(r.id) != r || !_canDeliver(r)) continue;
          if (stat.type != FileSystemEntityType.file ||
              stat.size != r.size ||
              stat.modified.microsecondsSinceEpoch != r.sourceModified) {
            store.upsertRecord(
              r.copyWith(
                status: TransferStatus.failed,
                error: '源文件已移动或修改，请重新选择',
              ),
            );
            continue;
          }
          await sendFileTo(
            r.peerId,
            DraftFile(
              id: r.id,
              path: path,
              name: r.fileName!,
              size: r.size,
              kind: r.kind,
            ),
            keepDraft: true,
            pending: r,
          );
        }
      }
    } finally {
      _draining = false;
    }
  }

  void retryDelivery(TransferRecord r) {
    if (r.batchId == null ||
        !store.members.contains(r.peerId) ||
        _expired(r) ||
        store.recordById(r.id)?.status != TransferStatus.failed) {
      return;
    }
    store.upsertRecord(
      r.copyWith(status: TransferStatus.queued, clearError: true),
    );
    unawaited(drainOutbox());
  }

  static const _fileChannel = MethodChannel('suichuan/files');

  Future<String> copyFile(TransferRecord r) async {
    if (!r.hasCompletedFile) return '文件不可用';
    final source = File(r.filePath!);
    try {
      if (!await source.exists()) return '文件已被移动或清理';
      await _fileChannel.invokeMethod<void>('copyFile', source.absolute.path);
      return Platform.isAndroid ? '文件已复制，可粘贴到支持文件的应用' : '文件已复制';
    } on MissingPluginException {
      return '当前平台不支持复制文件';
    } on PlatformException {
      return '复制失败，请检查文件权限或稍后重试';
    } on FileSystemException {
      return '无法读取文件';
    }
  }

  Future<String?> saveCopy(
    TransferRecord r, {
    Future<Uri?> Function()? chooseDirectory,
  }) async {
    if (!r.hasCompletedFile) return '文件不可用';
    final source = File(r.filePath!);
    try {
      if (!await source.exists()) return '文件已被移动或清理';
      final Directory directory;
      if (chooseDirectory != null) {
        final uri = await chooseDirectory();
        if (uri == null) return null;
        if (uri.scheme != 'file') return '请选择本机文件夹';
        directory = Directory.fromUri(uri);
        if (!await source.exists()) return '文件已被移动或清理';
      } else {
        directory = Directory(
          p.join((await _ensurePoolDirectory()).parent.path, '已保存'),
        );
        await directory.create(recursive: true);
      }
      final dest = _uniqueFile(directory, p.basename(source.path));
      await dest.create(exclusive: true);
      try {
        await source.openRead().pipe(dest.openWrite());
      } catch (_) {
        if (await dest.exists()) await dest.delete();
        rethrow;
      }
      return '已保存至 ${dest.path}';
    } on FileSystemException {
      return '保存失败，请检查存储空间和目录权限';
    } on PlatformException {
      return '无法选择保存位置，请重试';
    } on MissingPluginException {
      return '当前平台不支持选择保存位置';
    }
  }
}
