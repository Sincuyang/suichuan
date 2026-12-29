import 'package:material_ui/material_ui.dart';

import 'app_controller.dart';
import 'ui_helpers.dart';

Future<void> showManualConnection(
  BuildContext context,
  AppController controller,
) async {
  var input = '';
  var busy = false;
  String? error;
  final connected = await showDialog<bool>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, update) {
        Future<void> connect() async {
          if (busy) return;
          update(() {
            busy = true;
            error = null;
          });
          final result = await controller.connectManualAddress(input);
          if (!dialog.mounted || ModalRoute.of(dialog)?.isCurrent != true) {
            return;
          }
          if (result == null) {
            Navigator.pop(dialog, true);
          } else {
            update(() {
              busy = false;
              error = result;
            });
          }
        }

        return AlertDialog(
          title: const Text('手动连接'),
          scrollable: true,
          content: SizedBox(
            width: 410,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (controller.localAddresses.isNotEmpty &&
                    controller.serverPort != 0) ...[
                  const Text('本机地址，可在另一台设备上输入', style: TextStyle(color: muted)),
                  const SizedBox(height: 6),
                  SelectableText(
                    controller.localAddresses
                        .map((ip) => '$ip:${controller.serverPort}')
                        .join('\n'),
                    style: const TextStyle(
                      color: teal,
                      fontWeight: FontWeight.w600,
                      fontSize: 18,
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                const Text('请填写对方「配对与单独发送」顶部的地址。连上后，随传会自动发送已排队的文件。'),
                const SizedBox(height: 16),
                TextField(
                  onChanged: (value) => input = value,
                  autofocus: true,
                  enabled: !busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: '对方的 IP:端口',
                    hintText: '192.168.1.2:62089',
                    errorText: error,
                    errorMaxLines: 3,
                    prefixIcon: const Icon(Icons.lan_outlined),
                  ),
                  onSubmitted: (_) => connect(),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(dialog),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy ? null : connect,
              child: Text(busy ? '连接中…' : '连接'),
            ),
          ],
        );
      },
    ),
  );
  if (connected == true && context.mounted) {
    showMessage(context, '已找到设备。已配对的设备无需重新配对。');
  }
}
