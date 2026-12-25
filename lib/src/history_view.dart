import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';

import 'app_controller.dart';
import 'models.dart';
import 'ui_helpers.dart';

class HistoryView extends StatefulWidget {
  const HistoryView({super.key, required this.controller});

  final AppController controller;

  @override
  State<HistoryView> createState() => _HistoryViewState();
}

class _HistoryViewState extends State<HistoryView> {
  final TextEditingController _search = TextEditingController();
  final Set<String> _selected = {};
  String _kind = 'all';
  String _time = 'all';

  AppController get controller => widget.controller;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final all = controller.store.history;
    final records = _filter(all);
    final liveIds = all.map((record) => record.id).toSet();
    _selected.removeWhere((id) => !liveIds.contains(id));
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        MediaQuery.sizeOf(context).width < 600 ? 16 : 34,
        MediaQuery.sizeOf(context).width < 600 ? 10 : 32,
        MediaQuery.sizeOf(context).width < 600 ? 16 : 34,
        40,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '发送与接收 · 一目了然',
                style: TextStyle(
                  color: teal,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '传输记录',
                style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                  color: ink,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -1.5,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '按照时间、类型或关键词查找；勾选多条记录后可以一次清理。',
                style: TextStyle(color: muted, height: 1.5),
              ),
              const SizedBox(height: 22),
              SurfaceCard(
                child: Column(
                  children: [
                    _filters(),
                    const SizedBox(height: 14),
                    if (records.isEmpty)
                      _empty(all.isEmpty)
                    else ...[
                      _selectionHeader(records),
                      const Divider(height: 24),
                      ...records.map(_recordRow),
                    ],
                    if (_selected.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      _bulkBar(),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _filters() {
    return Column(
      children: [
        TextField(
          controller: _search,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: '搜索文字、文件名或设备名称',
            prefixIcon: const Icon(Icons.search_rounded),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    onPressed: () {
                      _search.clear();
                      setState(() {});
                    },
                    icon: const Icon(Icons.close_rounded),
                  ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(15),
            ),
          ),
        ),
        const SizedBox(height: 13),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _kindChip('all', '全部', Icons.apps_rounded),
            _kindChip('text', '文字', Icons.notes_rounded),
            _kindChip('image', '图片', Icons.image_outlined),
            _kindChip('video', '视频', Icons.video_library_outlined),
            _kindChip('file', '文件', Icons.insert_drive_file_outlined),
            const SizedBox(width: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: paper,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: ink.withValues(alpha: 0.1)),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: _time,
                  isDense: true,
                  borderRadius: BorderRadius.circular(14),
                  items: const [
                    DropdownMenuItem(value: 'all', child: Text('全部时间')),
                    DropdownMenuItem(value: 'today', child: Text('今天')),
                    DropdownMenuItem(value: '7', child: Text('最近 7 天')),
                    DropdownMenuItem(value: '30', child: Text('最近 30 天')),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _time = value);
                  },
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _kindChip(String value, String label, IconData icon) {
    final selected = _kind == value;
    return FilterChip(
      selected: selected,
      onSelected: (_) => setState(() => _kind = value),
      avatar: Icon(icon, size: 17, color: selected ? teal : muted),
      label: Text(label),
      selectedColor: mint,
      checkmarkColor: teal,
      side: BorderSide(color: selected ? teal : ink.withValues(alpha: 0.1)),
      backgroundColor: paper,
    );
  }

  List<TransferRecord> _filter(List<TransferRecord> source) {
    final now = DateTime.now();
    final query = _search.text.trim().toLowerCase();
    return source.where((record) {
      if (_kind != 'all' && record.kind.name != _kind) return false;
      if (query.isNotEmpty) {
        final haystack = [
          record.fileName ?? '',
          record.text ?? '',
          record.peerName,
        ].join(' ').toLowerCase();
        if (!haystack.contains(query)) return false;
      }
      if (_time == 'today') {
        if (record.createdAt.year != now.year ||
            record.createdAt.month != now.month ||
            record.createdAt.day != now.day) {
          return false;
        }
      } else if (_time == '7' || _time == '30') {
        final days = int.parse(_time);
        if (record.createdAt.isBefore(now.subtract(Duration(days: days)))) {
          return false;
        }
      }
      return true;
    }).toList();
  }

  Widget _selectionHeader(List<TransferRecord> records) {
    final selectable = records.where((record) => !record.isActive).toList();
    final ids = selectable.map((record) => record.id).toSet();
    final selected = ids.intersection(_selected).length;
    return Row(
      children: [
        Checkbox(
          tristate: true,
          value: selectable.isEmpty
              ? false
              : selected == 0
                  ? false
                  : selected == ids.length
                      ? true
                      : null,
          onChanged: selectable.isEmpty
              ? null
              : (_) {
                  setState(() {
                    if (selected == ids.length) {
                      _selected.removeAll(ids);
                    } else {
                      _selected.addAll(ids);
                    }
                  });
                },
        ),
        Text(
          '共 ${records.length} 条记录',
          style: const TextStyle(
            color: ink,
            fontWeight: FontWeight.w700,
            fontSize: 13,
          ),
        ),
        const Spacer(),
        if (_selected.isNotEmpty)
          TextButton(
            onPressed: () => setState(_selected.clear),
            child: const Text('取消选择'),
          ),
      ],
    );
  }

  Widget _recordRow(TransferRecord record) {
    final selectable = !record.isActive;
    final selected = _selected.contains(record.id);
    return Material(
      color: selected ? mint.withValues(alpha: 0.55) : Colors.transparent,
      borderRadius: BorderRadius.circular(15),
      child: InkWell(
        borderRadius: BorderRadius.circular(15),
        onTap: selectable
            ? () {
                setState(() {
                  if (selected) {
                    _selected.remove(record.id);
                  } else {
                    _selected.add(record.id);
                  }
                });
              }
            : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Checkbox(
                  value: selected,
                  onChanged: selectable
                      ? (_) {
                          setState(() {
                            if (selected) {
                              _selected.remove(record.id);
                            } else {
                              _selected.add(record.id);
                            }
                          });
                        }
                      : null,
                ),
              ),
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: _kindColor(record.kind).withValues(alpha: 0.11),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  record.direction == TransferDirection.sent
                      ? Icons.north_east_rounded
                      : Icons.south_west_rounded,
                  color: _kindColor(record.kind),
                  size: 20,
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            record.kind == TransferKind.text
                                ? (record.text ?? '')
                                    .replaceAll(RegExp(r'\s+'), ' ')
                                : record.fileName ?? '未命名文件',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: ink,
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: statusColor(record.status)
                                .withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            statusLabel(record.status),
                            style: TextStyle(
                              color: statusColor(record.status),
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      '${record.direction == TransferDirection.sent ? '发给' : '来自'} ${record.peerName} · ${kindLabel(record.kind)}${record.kind == TransferKind.text ? '' : ' · ${formatBytes(record.size)}'} · ${formatTime(record.createdAt)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: muted, fontSize: 11),
                    ),
                    if (record.error != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        record.error!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFFB63E36),
                          fontSize: 11,
                        ),
                      ),
                    ],
                    if (record.kind == TransferKind.text && record.text != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF7F6F1),
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Text(
                          record.text!,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: ink,
                            fontSize: 12,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                    if (record.isActive && record.kind != TransferKind.text) ...[
                      const SizedBox(height: 8),
                      LinearProgressIndicator(
                        value: record.progress == 0 ? null : record.progress,
                        minHeight: 4,
                        borderRadius: BorderRadius.circular(10),
                        color: teal,
                        backgroundColor: mint,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 5),
              _actions(record),
            ],
          ),
        ),
      ),
    );
  }

  Color _kindColor(TransferKind kind) {
    return switch (kind) {
      TransferKind.text => const Color(0xFF2878A2),
      TransferKind.image => const Color(0xFFB2691A),
      TransferKind.video => const Color(0xFF6B52B8),
      TransferKind.file => teal,
    };
  }

  Widget _actions(TransferRecord record) {
    if (record.isActive) {
      if (record.direction == TransferDirection.sent && controller.hasJob(record.id)) {
        return IconButton(
          tooltip: '取消发送',
          onPressed: () => controller.cancelTransfer(record.id),
          icon: const Icon(Icons.close_rounded, color: muted),
        );
      }
      return const SizedBox(width: 42);
    }
    return PopupMenuButton<String>(
      tooltip: '记录操作',
      onSelected: (value) => _action(record, value),
      itemBuilder: (_) => [
        if (record.kind == TransferKind.text)
          const PopupMenuItem(value: 'copy', child: Text('复制文字')),
        if (record.kind != TransferKind.text &&
            record.status == TransferStatus.completed &&
            record.filePath != null)
          const PopupMenuItem(value: 'open', child: Text('打开文件')),
        if (record.kind != TransferKind.text &&
            record.status == TransferStatus.completed &&
            !record.inPool &&
            record.filePath != null)
          const PopupMenuItem(value: 'pool', child: Text('存入备传池')),
        const PopupMenuDivider(),
        const PopupMenuItem(value: 'delete', child: Text('删除这条记录')),
      ],
    );
  }

  Future<void> _action(TransferRecord record, String value) async {
    if (value == 'copy') {
      await Clipboard.setData(ClipboardData(text: record.text ?? ''));
      if (mounted) showMessage(context, '文字已复制');
    } else if (value == 'open') {
      final path = record.filePath;
      if (path == null || !await File(path).exists()) {
        if (mounted) showMessage(context, '文件已被移动或清理');
        return;
      }
      final result = await OpenFilex.open(path);
      if (result.type != ResultType.done && mounted) {
        showMessage(context, '没有可用于打开此文件的应用');
      }
    } else if (value == 'pool') {
      final error = await controller.addRecordToPool(record.id);
      if (mounted) showMessage(context, error ?? '已复制到备传池，可临时管理和再次发送');
    } else if (value == 'delete') {
      await _confirmDelete({record.id});
    }
  }

  Widget _empty(bool historyEmpty) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 44),
      child: Column(
        children: [
          const Icon(Icons.history_toggle_off_rounded, size: 46, color: muted),
          const SizedBox(height: 12),
          Text(
            historyEmpty ? '还没有传输记录' : '没有符合当前条件的记录',
            style: const TextStyle(
              color: ink,
              fontSize: 16,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            historyEmpty ? '完成一次发送或接收后会显示在这里' : '换一个类型、时间或关键词试试',
            style: const TextStyle(color: muted, fontSize: 13),
          ),
        ],
      ),
    );
  }

  Widget _bulkBar() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ink,
        borderRadius: BorderRadius.circular(17),
      ),
      child: Row(
        children: [
          const SizedBox(width: 6),
          Text(
            '已选 ${_selected.length} 条',
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w800,
            ),
          ),
          const Spacer(),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.white70),
            onPressed: () => setState(_selected.clear),
            child: const Text('取消'),
          ),
          const SizedBox(width: 5),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFCE5B50),
              foregroundColor: Colors.white,
            ),
            onPressed: () => _confirmDelete(Set<String>.from(_selected)),
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: const Text('批量删除'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(Set<String> ids) async {
    final hasPoolFiles = ids.any((id) => controller.store.recordById(id)?.inPool == true);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(ids.length == 1 ? '删除这条记录？' : '删除选中的 ${ids.length} 条记录？'),
        content: Text(
          hasPoolFiles
              ? '其中已进入备传池的临时文件也会一并删除，此操作无法撤销。'
              : '只删除传输记录；已发送的原始文件不会被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFCE5B50)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await controller.deleteRecords(ids);
    _selected.removeAll(ids);
    if (mounted) showMessage(context, '记录已删除');
  }
}
