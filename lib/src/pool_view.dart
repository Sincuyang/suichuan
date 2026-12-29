import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:open_filex/open_filex.dart';

import 'app_controller.dart';
import 'file_actions.dart';
import 'models.dart';
import 'ui_helpers.dart';

class PoolView extends StatefulWidget {
  const PoolView({super.key, required this.controller});

  final AppController controller;

  @override
  State<PoolView> createState() => _PoolViewState();
}

class _PoolViewState extends State<PoolView> {
  final TextEditingController _search = TextEditingController();
  final Set<String> _selected = {};
  String _kind = 'all';
  String _time = 'all';
  DateTimeRange? _customRange;

  AppController get controller => widget.controller;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final all = controller.poolRecords;
    final records = _filter(all);
    final liveIds = all.map((record) => record.id).toSet();
    _selected.removeWhere((id) => !liveIds.contains(id));
    final totalBytes = all.fold<int>(
      0,
      (sum, record) => sum + record.size,
    );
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
                '临时存放 · 随时管理',
                style: TextStyle(
                  color: teal,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '备传池',
                style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                  color: ink,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -1.5,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '接收成功的文件会自动进入这里。它可以暂时保管内容，也方便你之后再次发送。',
                style: TextStyle(color: muted, height: 1.5),
              ),
              const SizedBox(height: 22),
              _stats(all.length, totalBytes),
              const SizedBox(height: 18),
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

  Widget _stats(int count, int bytes) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final children = [
          _StatTile(
            icon: Icons.inventory_2_rounded,
            label: '池内文件',
            value: '$count 个',
          ),
          _StatTile(
            icon: Icons.data_usage_rounded,
            label: '占用空间',
            value: formatBytes(bytes),
          ),
          _StatTile(
            icon: Icons.folder_outlined,
            label: '保存位置',
            value: controller.poolDirectoryPath,
            compact: true,
          ),
        ];
        if (constraints.maxWidth < 720) {
          return Column(
            children: children
                .map(
                  (child) => Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: child,
                  ),
                )
                .toList(),
          );
        }
        return Row(
          children: [
            Expanded(child: children[0]),
            const SizedBox(width: 12),
            Expanded(child: children[1]),
            const SizedBox(width: 12),
            Expanded(flex: 2, child: children[2]),
          ],
        );
      },
    );
  }

  Widget _filters() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _search,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: '按文件名查找',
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
            ),
            const SizedBox(width: 12),
            PopupMenuButton<int>(
              tooltip: '自动清理规则',
              onSelected: (days) async {
                await controller.store.setPoolRetentionDays(days);
                await controller.cleanupExpiredPool();
                if (mounted) {
                  showMessage(
                    context,
                    days == 0 ? '已关闭自动清理' : '未置顶文件将在 $days 天后自动清理',
                  );
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 1, child: Text('1 天后清理')),
                PopupMenuItem(value: 3, child: Text('3 天后清理')),
                PopupMenuItem(value: 7, child: Text('7 天后清理')),
                PopupMenuItem(value: 30, child: Text('30 天后清理')),
                PopupMenuItem(value: 0, child: Text('不自动清理')),
              ],
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: mint,
                  borderRadius: BorderRadius.circular(15),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.schedule_rounded, color: teal, size: 19),
                    const SizedBox(width: 7),
                    Text(
                      controller.store.poolRetentionDays == 0
                          ? '不自动清理'
                          : '${controller.store.poolRetentionDays} 天后清理',
                      style: const TextStyle(
                        color: teal,
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 13),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _kindChip('all', '全部类型', Icons.apps_rounded),
            _kindChip('image', '图片', Icons.image_outlined),
            _kindChip('video', '视频', Icons.video_library_outlined),
            _kindChip('file', '文件', Icons.insert_drive_file_outlined),
            const SizedBox(width: 4),
            _timeDropdown(),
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

  Widget _timeDropdown() {
    return Container(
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
            DropdownMenuItem(value: 'custom', child: Text('自定义日期')),
          ],
          onChanged: (value) async {
            if (value == 'custom') {
              final now = DateTime.now();
              final range = await showDateRangePicker(
                context: context,
                firstDate: DateTime(now.year - 5),
                lastDate: now.add(const Duration(days: 1)),
                initialDateRange: _customRange,
                helpText: '选择备传池文件的存入日期',
              );
              if (range != null && mounted) {
                setState(() {
                  _customRange = range;
                  _time = 'custom';
                });
              }
              return;
            }
            if (value != null) setState(() => _time = value);
          },
        ),
      ),
    );
  }

  List<TransferRecord> _filter(List<TransferRecord> source) {
    final now = DateTime.now();
    final query = _search.text.trim().toLowerCase();
    return source.where((record) {
      if (_kind != 'all' && record.kind.name != _kind) return false;
      final name = (record.fileName ?? '').toLowerCase();
      if (query.isNotEmpty && !name.contains(query)) return false;
      final date = record.poolAddedAt ?? record.completedAt ?? record.createdAt;
      if (_time == 'today') {
        if (date.year != now.year ||
            date.month != now.month ||
            date.day != now.day) {
          return false;
        }
      } else if (_time == '7' || _time == '30') {
        final days = int.parse(_time);
        if (date.isBefore(now.subtract(Duration(days: days)))) return false;
      } else if (_time == 'custom' && _customRange != null) {
        final start = DateTime(
          _customRange!.start.year,
          _customRange!.start.month,
          _customRange!.start.day,
        );
        final end = DateTime(
          _customRange!.end.year,
          _customRange!.end.month,
          _customRange!.end.day + 1,
        );
        if (date.isBefore(start) || !date.isBefore(end)) return false;
      }
      return true;
    }).toList();
  }

  Widget _selectionHeader(List<TransferRecord> records) {
    final visibleIds = records.map((record) => record.id).toSet();
    final selectedVisible = visibleIds.intersection(_selected).length;
    return Row(
      children: [
        Checkbox(
          tristate: true,
          value: selectedVisible == 0
              ? false
              : selectedVisible == visibleIds.length
                  ? true
                  : null,
          onChanged: (_) {
            setState(() {
              if (selectedVisible == visibleIds.length) {
                _selected.removeAll(visibleIds);
              } else {
                _selected.addAll(visibleIds);
              }
            });
          },
        ),
        Text(
          '找到 ${records.length} 个文件',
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
    final selected = _selected.contains(record.id);
    final addedAt = record.poolAddedAt ?? record.completedAt ?? record.createdAt;
    return Material(
      color: selected ? mint.withValues(alpha: 0.55) : Colors.transparent,
      borderRadius: BorderRadius.circular(15),
      child: InkWell(
        borderRadius: BorderRadius.circular(15),
        onTap: () {
          setState(() {
            if (selected) {
              _selected.remove(record.id);
            } else {
              _selected.add(record.id);
            }
          });
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          child: Row(
            children: [
              Checkbox(
                value: selected,
                onChanged: (_) {
                  setState(() {
                    if (selected) {
                      _selected.remove(record.id);
                    } else {
                      _selected.add(record.id);
                    }
                  });
                },
              ),
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: _kindColor(record.kind).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(
                  kindIcon(record.kind),
                  color: _kindColor(record.kind),
                  size: 21,
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      record.fileName ?? '未命名文件',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ink,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${record.direction == TransferDirection.received ? '来自' : '发往'} ${record.peerName} · ${formatBytes(record.size)} · ${formatTime(addedAt)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: muted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (record.poolPinned)
                const Tooltip(
                  message: '已置顶，不受自动清理影响',
                  child: Padding(
                    padding: EdgeInsets.only(right: 4),
                    child: Icon(Icons.push_pin_rounded, color: amber, size: 18),
                  ),
                ),
              IconButton(
                tooltip: '打开文件',
                onPressed: () => _open(record),
                icon: const Icon(Icons.open_in_new_rounded, size: 19),
              ),
              PopupMenuButton<String>(
                tooltip: '更多操作',
                onSelected: (value) => _singleAction(record, value),
                itemBuilder: (_) => [
                  if (record.hasCompletedFile) ...fileMenuItems,
                  PopupMenuItem(
                    value: 'pin',
                    child: Text(record.poolPinned ? '取消置顶' : '置顶，防止自动清理'),
                  ),
                  const PopupMenuItem(
                    value: 'remove',
                    child: Text('移出备传池并删除临时文件'),
                  ),
                  const PopupMenuItem(
                    value: 'delete',
                    child: Text('删除记录和临时文件'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Color _kindColor(TransferKind kind) {
    return switch (kind) {
      TransferKind.image => const Color(0xFFB2691A),
      TransferKind.video => const Color(0xFF6B52B8),
      _ => teal,
    };
  }

  Future<void> _open(TransferRecord record) async {
    final path = record.filePath;
    if (path == null || !await File(path).exists()) {
      if (mounted) showMessage(context, '文件已被移动或清理');
      return;
    }
    final result = await OpenFilex.open(path);
    if (result.type != ResultType.done && mounted) {
      showMessage(context, '没有可用于打开此文件的应用');
    }
  }

  Future<void> _singleAction(TransferRecord record, String value) async {
    if (value == 'copyFile' || value == 'saveFile') {
      await runFileAction(context, controller, record, value);
    } else if (value == 'pin') {
      await controller.setPoolPinned({record.id}, !record.poolPinned);
    } else if (value == 'remove') {
      await controller.removeFromPool({record.id}, deleteRecords: false);
      if (mounted) showMessage(context, '已移出备传池，传输记录仍保留');
    } else if (value == 'delete') {
      await _confirmDelete({record.id});
    }
  }

  Widget _empty(bool poolEmpty) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 44),
      child: Column(
        children: [
          const Icon(Icons.inventory_2_outlined, size: 46, color: muted),
          const SizedBox(height: 12),
          Text(
            poolEmpty ? '备传池还是空的' : '没有符合当前条件的文件',
            style: const TextStyle(
              color: ink,
              fontSize: 16,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            poolEmpty ? '接收到的图片、视频和文件会自动暂存在这里' : '换一个类型、日期或关键词试试',
            style: const TextStyle(color: muted, fontSize: 13),
          ),
        ],
      ),
    );
  }

  Widget _bulkBar() {
    final ids = Set<String>.from(_selected);
    final allPinned = ids.every((id) => controller.store.recordById(id)?.poolPinned == true);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ink,
        borderRadius: BorderRadius.circular(17),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '已选 ${ids.length} 项',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: const Color(0xFF8CE3D5)),
            onPressed: () async {
              await controller.setPoolPinned(ids, !allPinned);
              if (mounted) showMessage(context, allPinned ? '已取消置顶' : '已置顶，自动清理会跳过这些文件');
            },
            icon: Icon(allPinned ? Icons.push_pin_outlined : Icons.push_pin_rounded, size: 18),
            label: Text(allPinned ? '取消置顶' : '置顶'),
          ),
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: Colors.white),
            onPressed: () async {
              await controller.removeFromPool(ids, deleteRecords: false);
              _selected.clear();
              if (mounted) showMessage(context, '已删除临时文件，传输记录仍保留');
            },
            icon: const Icon(Icons.output_rounded, size: 18),
            label: const Text('移出备传池'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFCE5B50),
              foregroundColor: Colors.white,
            ),
            onPressed: () => _confirmDelete(ids),
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: const Text('彻底删除'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(Set<String> ids) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(ids.length == 1 ? '删除这个文件？' : '删除选中的 ${ids.length} 个文件？'),
        content: const Text('临时文件和对应传输记录都会被删除，此操作无法撤销。'),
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
    if (mounted) showMessage(context, '已删除');
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({
    required this.icon,
    required this.label,
    required this.value,
    this.compact = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: paper,
        borderRadius: BorderRadius.circular(19),
        border: Border.all(color: ink.withValues(alpha: 0.06)),
      ),
      child: Row(
        children: [
          Container(
            width: 39,
            height: 39,
            decoration: BoxDecoration(
              color: mint,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, color: teal, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
                const SizedBox(height: 3),
                Text(
                  value,
                  maxLines: compact ? 1 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: ink,
                    fontSize: compact ? 12 : 17,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
