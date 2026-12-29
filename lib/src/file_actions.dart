import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'app_controller.dart';
import 'models.dart';
import 'ui_helpers.dart';

const fileMenuItems = [
  PopupMenuItem(value: 'copyFile', child: Text('复制文件')),
  PopupMenuItem(value: 'saveFile', child: Text('另存到本机')),
];

Future<void> runFileAction(
  BuildContext context,
  AppController controller,
  TransferRecord record,
  String action,
) async {
  final String? message;
  switch (action) {
    case 'copyFile':
      message = await controller.copyFile(record);
    case 'saveFile':
      message = await controller.saveCopy(
        record,
        chooseDirectory: Platform.isWindows
            ? () => FilePicker.pickDirectory(dialogTitle: '选择保存位置')
            : null,
      );
    default:
      throw ArgumentError.value(action);
  }
  if (context.mounted) showMessage(context, message);
}
