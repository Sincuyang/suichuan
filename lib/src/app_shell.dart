import 'package:material_ui/material_ui.dart';

import 'app_controller.dart';
import 'inbox_view.dart';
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
  int _lastAttention = 0;

  void _open(String title, Widget Function() page) {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          backgroundColor: cream,
          appBar: AppBar(
            title: Text(title),
            backgroundColor: paper,
            surfaceTintColor: Colors.transparent,
          ),
          body: SafeArea(
            child: ListenableBuilder(
              listenable: widget.controller,
              builder: (_, _) => page(),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    if (_lastAttention != c.attentionCounter) {
      _lastAttention = c.attentionCounter;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
      });
    }
    final inbox = InboxView(
      controller: c,
      devices: () => _open('配对与单独发送', () => TransferView(controller: c)),
      files: () => _open('本机临时文件', () => PoolView(controller: c)),
      history: () => _open('投递明细', () => HistoryView(controller: c)),
      rename: () => _renameDevice(context),
    );
    final guard = c.guard;
    if (guard == null) return inbox;
    return PopScope(
      canPop: !guard.running,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && guard.running) guard.minimize();
      },
      child: inbox,
    );
  }

  Future<void> _renameDevice(BuildContext context) async {
    final text = TextEditingController(
      text: widget.controller.store.identity.name,
    );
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
