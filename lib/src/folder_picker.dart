import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

class StagedFolder {
  const StagedFolder({
    required this.directory,
    required this.name,
    this.cleanupPath,
  });

  final Directory directory;
  final String name;
  final String? cleanupPath;
}

class FolderPickerBridge {
  static const MethodChannel _channel = MethodChannel('suichuan/folder');

  static Future<StagedFolder?> pick() async {
    final uri = await FilePicker.pickDirectory(
      dialogTitle: '选择要打包发送的文件夹',
    );
    if (uri == null) return null;
    if (Platform.isAndroid && uri.scheme == 'content') {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'stageDirectory',
        {'uri': uri.toString()},
      );
      final path = result?['path'] as String?;
      if (path == null || path.isEmpty) {
        throw const FileSystemException('无法读取所选文件夹');
      }
      return StagedFolder(
        directory: Directory(path),
        name: result?['name'] as String? ?? p.basename(path),
        cleanupPath: p.dirname(path),
      );
    }
    final directory = uri.scheme == 'file'
        ? Directory(uri.toFilePath())
        : Directory(uri.path);
    return StagedFolder(
      directory: directory,
      name: p.basename(directory.path),
    );
  }
}
