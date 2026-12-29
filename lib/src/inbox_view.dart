import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:open_filex/open_filex.dart';

import 'app_controller.dart';
import 'file_actions.dart';
import 'manual_connection.dart';
import 'models.dart';
import 'ui_helpers.dart';

class InboxView extends StatefulWidget {
  const InboxView({
    super.key,
    required this.controller,
    required this.devices,
    required this.history,
    required this.files,
    required this.rename,
  });
  final AppController controller;
  final VoidCallback devices, history, files, rename;
  @override
  State<InboxView> createState() => _InboxState();
}

class _InboxState extends State<InboxView> {
  AppController get c => widget.controller;
  final _draft = TextEditingController();
  final _search = TextEditingController();
  final _scroll = ScrollController();
  TransferKind? _filter;
  bool _searching = false;
  bool _busy = false;
  @override
  void dispose() {
    _draft.dispose();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _receiveInBackground() {
    final guard = c.guard;
    if (guard == null) return;
    if (!guard.listening && c.store.peers.isEmpty) {
      showMessage(context, '请先配对一台设备');
      widget.devices();
      return;
    }
    guard.toggleListening();
  }

  Future<void> _members() async {
    final peers = c.store.peers;
    if (peers.isEmpty) {
      widget.devices();
      return;
    }
    final selection = c.store.members.toSet();
    final result = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('共享设备'),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '从本机发送的内容会投递给勾选的设备。移除设备会取消尚未开始的投递。',
                    style: TextStyle(color: muted, fontSize: 14),
                  ),
                  for (final peer in peers)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(peer.name),
                      subtitle: Text(c.isOnline(peer.id) ? '在线' : '离线 · 连接后投递'),
                      value: selection.contains(peer.id),
                      onChanged: (v) => update(() {
                        if (v == true) {
                          selection.add(peer.id);
                        } else {
                          selection.remove(peer.id);
                        }
                      }),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, 'pair'),
              child: const Text('配对设备'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, 'save'),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (result == 'pair') {
      widget.devices();
      return;
    }
    if (result == 'save') await c.store.setMembers(selection);
  }

  Future<void> _send() async {
    if (_busy) return;
    if (c.store.members.isEmpty) {
      await _members();
      return;
    }
    setState(() => _busy = true);
    try {
      final error = await c.enqueueInbox();
      if (!mounted) return;
      if (error != null) {
        showMessage(context, error);
        return;
      }
      _search.clear();
      _searching = false;
      _filter = null;
      if (_scroll.hasClients) _scroll.jumpTo(0);
    } catch (_) {
      if (mounted) showMessage(context, '无法加入待发队列，请检查文件和存储空间');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _retention(int days) async {
    final old = c.store.poolRetentionDays;
    if (days == old) return;
    if (days > 0 && (old == 0 || days < old)) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('缩短保留时间？'),
          content: Text('超过 $days 天的未置顶临时文件、新收件箱记录及待发任务会被清理。发送原件和另存的文件会保留。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认清理'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    await c.store.setPoolRetentionDays(days);
    await c.cleanupExpiredPool();
  }

  @override
  Widget build(BuildContext context) {
    if (c.composerText != _draft.text) {
      _draft.value = TextEditingValue(
        text: c.composerText,
        selection: TextSelection.collapsed(offset: c.composerText.length),
      );
    }
    final members = c.store.members;
    final online = members.where(c.isOnline).length;
    final waiting = c.store.history.any(
      (r) => r.status == TransferStatus.queued && !c.isOnline(r.peerId),
    );
    final days = c.store.poolRetentionDays;
    final query = _search.text.trim().toLowerCase();
    final groups = <String, List<TransferRecord>>{};
    final history = c.store.history.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    for (final r in history) {
      if (_filter != null && r.kind != _filter) continue;
      if (r.kind != TransferKind.text &&
          r.direction == TransferDirection.received &&
          r.isTerminal &&
          !r.inPool &&
          r.filePath == null) {
        continue;
      }
      (groups[r.batchId ?? r.id] ??= []).add(r);
    }
    final rows = groups.values
        .where(
          (g) =>
              query.isEmpty ||
              g.any(
                (r) => [
                  r.fileName,
                  r.text,
                  r.peerName,
                ].any((s) => s?.toLowerCase().contains(query) ?? false),
              ),
        )
        .toList();
    final wide = MediaQuery.sizeOf(context).width >= 740;
    final pad = wide ? 28.0 : 16.0;
    return Scaffold(
      backgroundColor: paper,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: Column(
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(pad, wide ? 24 : 8, 5, 2),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '随传',
                          style: TextStyle(
                            color: ink,
                            fontSize: 26,
                            letterSpacing: -0.45,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _members,
                        child: Text(
                          members.isEmpty
                              ? '关联设备'
                              : '$online/${members.length} 在线',
                        ),
                      ),
                      IconButton(
                        tooltip: '搜索',
                        onPressed: () => setState(() {
                          _searching = !_searching;
                          _search.clear();
                        }),
                        icon: Icon(_searching ? Icons.close : Icons.search),
                      ),
                      PopupMenuButton<VoidCallback>(
                        tooltip: '更多',
                        icon: const Icon(Icons.more_horiz_rounded),
                        onSelected: (action) => action(),
                        itemBuilder: (_) => [
                          if (c.guard != null) ...[
                            PopupMenuItem(
                              value: _receiveInBackground,
                              child: Text(
                                c.guard!.listening ? '关闭后台接收' : '后台接收 15 分钟',
                              ),
                            ),
                            PopupMenuItem(
                              value: () => c.guard!.notifications(),
                              child: const Text('允许显示传输通知'),
                            ),
                          ],
                          PopupMenuItem(
                            value: _members,
                            child: const Text('共享设备'),
                          ),
                          PopupMenuItem(
                            value: widget.devices,
                            child: const Text('配对与单独发送'),
                          ),
                          PopupMenuItem(
                            value: widget.files,
                            child: const Text('管理本机临时文件'),
                          ),
                          PopupMenuItem(
                            value: widget.history,
                            child: const Text('投递明细与批量删除'),
                          ),
                          PopupMenuItem(
                            value: widget.rename,
                            child: const Text('本机名称'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (_searching)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: pad, vertical: 6),
                    child: TextField(
                      autofocus: true,
                      controller: _search,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        hintText: '搜索文字、文件名或设备',
                        fillColor: cream,
                        prefixIcon: Icon(Icons.search),
                      ),
                    ),
                  ),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: pad, vertical: 7),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: cream,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Row(
                        children: [
                          for (final k in [
                            null,
                            TransferKind.file,
                            TransferKind.image,
                            TransferKind.video,
                            TransferKind.text,
                          ])
                            Expanded(
                              child: Semantics(
                                selected: k == _filter,
                                child: Material(
                                  color: k == _filter
                                      ? paper
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(9),
                                  elevation: k == _filter ? 1 : 0,
                                  shadowColor: Colors.black26,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(9),
                                    onTap: () => setState(() {
                                      _filter = k;
                                      if (_scroll.hasClients) _scroll.jumpTo(0);
                                    }),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 9,
                                      ),
                                      child: Text(
                                        k == null ? '全部' : kindLabel(k),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: k == _filter ? ink : muted,
                                          fontWeight: k == _filter
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: pad),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '收件箱 · ${rows.length}',
                          style: const TextStyle(color: muted, fontSize: 13),
                        ),
                      ),
                      PopupMenuButton<int>(
                        tooltip: '自动清理',
                        initialValue: days,
                        onSelected: _retention,
                        itemBuilder: (_) => [
                          for (final n in [1, 3, 7, 30, 0])
                            PopupMenuItem(
                              value: n,
                              child: Text(n == 0 ? '不自动清理' : '$n 天后清理'),
                            ),
                        ],
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.timer_outlined,
                                size: 16,
                                color: muted,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                days == 0 ? '不自动清理' : '$days 天后清理',
                                style: const TextStyle(
                                  color: muted,
                                  fontSize: 13,
                                ),
                              ),
                              const Icon(
                                Icons.expand_more,
                                size: 18,
                                color: muted,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (c.guard?.listening == true)
                  TextButton.icon(
                    onPressed: _receiveInBackground,
                    icon: const Icon(Icons.nights_stay_outlined, size: 17),
                    label: const Text('限时后台接收中 · 点按关闭'),
                  )
                else if (c.guard?.blocked == true)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 5),
                    child: Text(
                      '系统未允许后台传输，请保持随传在前台',
                      style: TextStyle(color: muted, fontSize: 13),
                    ),
                  ),
                if (waiting && c.serverPort > 0)
                  Container(
                    margin: EdgeInsets.symmetric(horizontal: pad, vertical: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: mint,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            c.initializationError == null
                                ? '正在等待设备上线'
                                : '正在恢复设备发现',
                            style: const TextStyle(color: ink, fontSize: 13),
                          ),
                        ),
                        IconButton(
                          tooltip: '重新发现设备',
                          onPressed: () async {
                            await c.restartDiscovery();
                            if (context.mounted) {
                              showMessage(
                                context,
                                c.initializationError ?? '已刷新，仍未上线可手动连接',
                              );
                            }
                          },
                          icon: const Icon(Icons.refresh, color: teal),
                        ),
                        TextButton(
                          onPressed: () => showManualConnection(context, c),
                          child: const Text('手动连接'),
                        ),
                      ],
                    ),
                  )
                else if (c.initializationError != null)
                  TextButton(
                    onPressed: widget.devices,
                    child: const Text('自动发现不可用，查看连接设置'),
                  ),
                Expanded(
                  child: rows.isEmpty
                      ? _empty(query.isNotEmpty || _filter != null)
                      : ListView.separated(
                          controller: _scroll,
                          physics: const AlwaysScrollableScrollPhysics(),
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: EdgeInsets.symmetric(horizontal: pad),
                          itemCount: rows.length,
                          separatorBuilder: (_, _) => const Divider(
                            height: 1,
                            color: Color(0xFFE8E9EE),
                          ),
                          itemBuilder: (_, i) => _row(rows[i]),
                        ),
                ),
                _composer(pad),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _empty(bool filtered) {
    final start = c.store.members.isEmpty;
    return Center(
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 68,
              height: 68,
              decoration: BoxDecoration(
                color: mint,
                borderRadius: BorderRadius.circular(21),
              ),
              child: Icon(
                filtered ? Icons.search : Icons.inbox_outlined,
                color: teal,
                size: 34,
              ),
            ),
            const SizedBox(height: 17),
            Text(
              filtered
                  ? '没有匹配的内容'
                  : start
                  ? '在自己的设备间传文件'
                  : '收件箱已清空',
              style: const TextStyle(
                color: ink,
                fontSize: 19,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 7),
            Text(
              filtered
                  ? '换个关键词或分类试试'
                  : start
                  ? '首次配对后，选择要共享的设备'
                  : Platform.isWindows
                  ? '将文件拖到窗口，或在下方输入文字'
                  : '粘贴文字或添加文件，即可发送',
              textAlign: TextAlign.center,
              style: const TextStyle(color: muted),
            ),
            if (start && !filtered)
              Padding(
                padding: const EdgeInsets.only(top: 20),
                child: FilledButton(
                  onPressed: _members,
                  child: Text(c.store.peers.isEmpty ? '配对设备' : '选择共享设备'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _row(List<TransferRecord> group) {
    final r = group.first;
    final file = group.where((e) => e.hasCompletedFile).firstOrNull;
    final text = r.kind == TransferKind.text;
    final incoming = r.direction == TransferDirection.received;
    final done = group
        .where((e) => e.status == TransferStatus.completed)
        .length;
    final active = group.where((e) => e.isActive).firstOrNull;
    final failed = group
        .where((e) => e.status == TransferStatus.failed)
        .firstOrNull;
    final waiting = group.any((e) => e.status == TransferStatus.queued);
    final state = active != null
        ? statusLabel(active.status)
        : failed != null
        ? (failed.error ?? '投递失败')
        : waiting
        ? '等待连接'
        : done == group.length
        ? (incoming ? '已接收' : '已送达')
        : '已取消';
    final label = incoming
        ? '来自 ${r.peerName}'
        : group.length == 1
        ? '发往 ${r.peerName}'
        : '已送达 $done/${group.length} 台';
    final color = switch (r.kind) {
      TransferKind.file => teal,
      TransferKind.image => const Color(0xFF168760),
      TransferKind.video => const Color(0xFF7553BC),
      TransferKind.text => muted,
    };
    return InkWell(
      onTap: () => _open(r),
      onLongPress: () => _details(group),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  incoming
                      ? Icons.south_west_rounded
                      : Icons.north_east_rounded,
                  size: 14,
                  color: muted,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    label,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: muted),
                  ),
                ),
                Text(
                  formatTime(r.createdAt),
                  style: const TextStyle(fontSize: 12, color: muted),
                ),
              ],
            ),
            const SizedBox(height: 7),
            Row(
              children: [
                if (!text) ...[
                  Container(
                    width: 43,
                    height: 48,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.09),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(kindIcon(r.kind), color: color),
                  ),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        r.text ?? r.fileName ?? '文件',
                        maxLines: text ? 5 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          color: ink,
                          fontWeight: text ? FontWeight.w400 : FontWeight.w500,
                          height: 1.4,
                          letterSpacing: 0.05,
                        ),
                      ),
                      if (!text ||
                          !incoming ||
                          r.status != TransferStatus.completed)
                        Text(
                          [
                            if (!text) formatBytes(r.size),
                            state,
                            if (r.poolPinned) '已置顶',
                          ].join(' · '),
                          style: TextStyle(
                            color: failed == null ? muted : Colors.red.shade700,
                            fontSize: 12,
                          ),
                        ),
                    ],
                  ),
                ),
                if (active != null && c.hasJob(active.id)) ...[
                  IconButton(
                    tooltip: active.status == TransferStatus.paused
                        ? '继续'
                        : '暂停',
                    onPressed: () => active.status == TransferStatus.paused
                        ? c.resumeTransfer(active.id)
                        : c.pauseTransfer(active.id),
                    icon: Icon(
                      active.status == TransferStatus.paused
                          ? Icons.play_arrow
                          : Icons.pause,
                    ),
                  ),
                  IconButton(
                    tooltip: '取消当前投递',
                    onPressed: () => c.cancelTransfer(active.id),
                    icon: const Icon(Icons.close),
                  ),
                ] else if (failed != null &&
                    failed.batchId != null &&
                    c.store.members.contains(failed.peerId))
                  IconButton(
                    tooltip: '重试失败的投递',
                    onPressed: () {
                      for (final e in group.where(
                        (e) => e.status == TransferStatus.failed,
                      )) {
                        c.retryDelivery(e);
                      }
                    },
                    icon: const Icon(Icons.refresh, color: teal),
                  )
                else if (text)
                  IconButton(
                    tooltip: '复制文字',
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: r.text ?? ''),
                      );
                      if (mounted) showMessage(context, '已复制');
                    },
                    icon: const Icon(Icons.copy_rounded, color: teal, size: 21),
                  )
                else if (file != null && !incoming)
                  IconButton(
                    tooltip: '复制文件',
                    onPressed: () =>
                        runFileAction(context, c, file, 'copyFile'),
                    icon: const Icon(Icons.copy_rounded, color: teal, size: 21),
                  )
                else if (file != null)
                  IconButton(
                    tooltip: '另存到本机',
                    onPressed: () =>
                        runFileAction(context, c, file, 'saveFile'),
                    icon: const Icon(Icons.download_rounded, color: teal),
                  ),
                if (active == null)
                  IconButton(
                    tooltip: '详情与删除',
                    onPressed: () => _details(group),
                    icon: const Icon(Icons.more_horiz, color: muted),
                  ),
              ],
            ),
            if (active != null && !text)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: LinearProgressIndicator(value: active.progress),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _open(TransferRecord r) async {
    if (r.kind == TransferKind.text) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          content: SelectableText(r.text ?? ''),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('完成'),
            ),
          ],
        ),
      );
      return;
    }
    final path = r.filePath;
    if (r.isActive && r.direction == TransferDirection.received) return;
    if (path == null || !await File(path).exists()) {
      if (mounted) showMessage(context, '文件已移动或清理');
      return;
    }
    final result = await OpenFilex.open(path);
    if (mounted && result.type != ResultType.done) {
      showMessage(context, '无法打开文件');
    }
  }

  Future<void> _details(List<TransferRecord> group) async {
    final file = group.where((e) => e.hasCompletedFile).firstOrNull;
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('投递详情'),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final e in group)
              Text('${e.peerName} · ${statusLabel(e.status)}'),
            if (file != null) ...[
              const Divider(),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.copy_rounded),
                title: const Text('复制文件'),
                onTap: () => Navigator.pop(context, 'copyFile'),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.download_rounded),
                title: const Text('另存到本机'),
                onTap: () => Navigator.pop(context, 'saveFile'),
              ),
            ],
            const SizedBox(height: 14),
            Text(
              group.first.inPool
                  ? '删除会同时移除本机临时文件。另存的副本不受影响。'
                  : '仅移除本机记录并取消待发任务。原件和其他设备已收到的内容会保留。',
              style: const TextStyle(color: muted, fontSize: 13),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          if (!group.any((r) => r.isActive))
            TextButton(
              onPressed: () => Navigator.pop(context, 'delete'),
              child: const Text('确认删除', style: TextStyle(color: Colors.red)),
            ),
        ],
      ),
    );
    if (action == null || !mounted) return;
    if (action != 'delete') {
      if (file != null) await runFileAction(context, c, file, action);
      return;
    }
    if (group.any((r) => c.store.recordById(r.id)?.isActive == true)) {
      showMessage(context, '正在投递，请先取消');
      return;
    }
    await c.deleteRecords(group.map((e) => e.id).toSet());
  }

  Widget _composer(double pad) {
    final drafts = c.draftFiles;
    return Container(
      padding: EdgeInsets.fromLTRB(pad, 10, pad, 12),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFFE7E8ED))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (drafts.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: drafts.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (_, i) => InputChip(
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 174),
                    child: Text(
                      drafts[i].name,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  onDeleted: _busy
                      ? null
                      : () => c.removeDraftFile(drafts[i].id),
                ),
              ),
            ),
          if (c.store.members.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '发往 ${c.store.peers.where((p) => c.store.members.contains(p.id)).map((p) => p.name).join('、')}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              IconButton(
                tooltip: '添加文件',
                onPressed: _busy
                    ? null
                    : () async {
                        final error = await c.pickFiles();
                        if (mounted) showMessage(context, error);
                      },
                icon: const Icon(
                  Icons.add_circle_outline_rounded,
                  color: teal,
                  size: 27,
                ),
              ),
              Expanded(
                child: TextField(
                  controller: _draft,
                  onChanged: c.setComposerText,
                  readOnly: _busy,
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: Platform.isWindows ? '输入文字或拖入文件' : '输入或粘贴文字',
                    fillColor: cream,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    enabledBorder: const OutlineInputBorder(
                      borderSide: BorderSide.none,
                      borderRadius: BorderRadius.all(Radius.circular(19)),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 9),
              IconButton.filled(
                tooltip: '发送',
                onPressed: _busy ? null : _send,
                style: IconButton.styleFrom(
                  backgroundColor: teal,
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.arrow_upward_rounded),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
