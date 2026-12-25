import 'package:material_ui/material_ui.dart';

import 'app_controller.dart';
import 'history_view.dart';
import 'pool_view.dart';
import 'transfer_view.dart';
import 'ui_helpers.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.controller});

  final AppController controller;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _index = 0;
  int _lastAttention = 0;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    if (_lastAttention != controller.attentionCounter) {
      _lastAttention = controller.attentionCounter;
      _index = 0;
    }
    final pages = [
      TransferView(controller: controller),
      PoolView(controller: controller),
      HistoryView(controller: controller),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 980;
        if (!wide) {
          return Scaffold(
            backgroundColor: cream,
            appBar: AppBar(
              backgroundColor: cream,
              surfaceTintColor: Colors.transparent,
              titleSpacing: 20,
              title: const _CompactBrand(),
              actions: [
                IconButton(
                  tooltip: '修改设备名称',
                  onPressed: () => _renameDevice(context),
                  icon: const Icon(Icons.tune_rounded),
                ),
                const SizedBox(width: 8),
              ],
            ),
            body: IndexedStack(index: _index, children: pages),
            bottomNavigationBar: NavigationBar(
              selectedIndex: _index,
              backgroundColor: paper,
              indicatorColor: mint,
              onDestinationSelected: (value) {
                setState(() => _index = value);
              },
              destinations: [
                const NavigationDestination(
                  icon: Icon(Icons.swap_horiz_rounded),
                  label: '传输',
                ),
                NavigationDestination(
                  icon: Badge(
                    isLabelVisible: controller.poolRecords.isNotEmpty,
                    label: Text('${controller.poolRecords.length}'),
                    child: const Icon(Icons.inventory_2_outlined),
                  ),
                  selectedIcon: const Icon(Icons.inventory_2_rounded),
                  label: '备传池',
                ),
                const NavigationDestination(
                  icon: Icon(Icons.history_rounded),
                  label: '记录',
                ),
              ],
            ),
          );
        }
        return Scaffold(
          backgroundColor: cream,
          body: Row(
            children: [
              _DesktopSidebar(
                index: _index,
                poolCount: controller.poolRecords.length,
                onSelected: (value) => setState(() => _index = value),
                onRename: () => _renameDevice(context),
              ),
              Expanded(
                child: ClipRRect(
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(34),
                    bottomLeft: Radius.circular(34),
                  ),
                  child: Container(
                    color: const Color(0xFFF9F7F1),
                    child: IndexedStack(index: _index, children: pages),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _renameDevice(BuildContext context) async {
    final text = TextEditingController(text: widget.controller.store.identity.name);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('这台设备叫什么？'),
        content: TextField(
          controller: text,
          autofocus: true,
          maxLength: 24,
          decoration: const InputDecoration(
            hintText: '例如：小林的 vivo 手机',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, text.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    text.dispose();
    if (result == null || result.trim().isEmpty || !mounted) return;
    await widget.controller.renameSelf(result);
    if (context.mounted) showMessage(context, '设备名称已更新');
  }
}

class _CompactBrand extends StatelessWidget {
  const _CompactBrand();

  @override
  Widget build(BuildContext context) {
    return const Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _BrandMark(size: 34),
        SizedBox(width: 10),
        Text(
          '随传',
          style: TextStyle(
            color: ink,
            fontSize: 21,
            fontWeight: FontWeight.w900,
            letterSpacing: -0.6,
          ),
        ),
      ],
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: teal,
        borderRadius: BorderRadius.circular(size * 0.32),
      ),
      child: Icon(
        Icons.swap_horiz_rounded,
        color: Colors.white,
        size: size * 0.64,
      ),
    );
  }
}

class _DesktopSidebar extends StatelessWidget {
  const _DesktopSidebar({
    required this.index,
    required this.poolCount,
    required this.onSelected,
    required this.onRename,
  });

  final int index;
  final int poolCount;
  final ValueChanged<int> onSelected;
  final VoidCallback onRename;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 224,
      padding: const EdgeInsets.fromLTRB(20, 30, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                _BrandMark(size: 40),
                SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '随传',
                      style: TextStyle(
                        color: ink,
                        fontSize: 23,
                        fontWeight: FontWeight.w900,
                        letterSpacing: -0.7,
                      ),
                    ),
                    Text(
                      'LOCAL TRANSFER',
                      style: TextStyle(
                        color: muted,
                        fontSize: 8,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.5,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 42),
          _NavButton(
            icon: Icons.swap_horiz_rounded,
            label: '传输',
            selected: index == 0,
            onTap: () => onSelected(0),
          ),
          const SizedBox(height: 8),
          _NavButton(
            icon: Icons.inventory_2_outlined,
            label: '备传池',
            badge: poolCount == 0 ? null : '$poolCount',
            selected: index == 1,
            onTap: () => onSelected(1),
          ),
          const SizedBox(height: 8),
          _NavButton(
            icon: Icons.history_rounded,
            label: '传输记录',
            selected: index == 2,
            onTap: () => onSelected(2),
          ),
          const Spacer(),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: mint.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(18),
            ),
            child: const Row(
              children: [
                Icon(Icons.lock_outline_rounded, color: teal, size: 19),
                SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '文件只在局域网内\n加密传输',
                    style: TextStyle(
                      color: ink,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          TextButton.icon(
            onPressed: onRename,
            icon: const Icon(Icons.edit_outlined, size: 18),
            label: const Text('修改本机名称'),
          ),
        ],
      ),
    );
  }
}

class _NavButton extends StatelessWidget {
  const _NavButton({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? ink : Colors.transparent,
      borderRadius: BorderRadius.circular(15),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(15),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              Icon(icon, size: 20, color: selected ? Colors.white : muted),
              const SizedBox(width: 11),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: selected ? Colors.white : ink,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (badge != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: selected
                        ? Colors.white.withValues(alpha: 0.16)
                        : mint,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    badge!,
                    style: TextStyle(
                      color: selected ? Colors.white : teal,
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
