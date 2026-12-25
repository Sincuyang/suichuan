import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:suichuan/src/folder_archive.dart';

void main() {
  test('文件夹被打包为保留目录结构的 ZIP', () async {
    final temp = await Directory.systemTemp.createTemp('suichuan-folder-');
    try {
      final root = Directory('${temp.path}${Platform.pathSeparator}旅行照片');
      final nested = Directory(
        '${root.path}${Platform.pathSeparator}第一天',
      );
      await nested.create(recursive: true);
      await File(
        '${root.path}${Platform.pathSeparator}说明.txt',
      ).writeAsString('随传文件夹测试');
      final binary = Uint8List.fromList(
        List<int>.generate(20000, (index) => index % 251),
      );
      await File(
        '${nested.path}${Platform.pathSeparator}sample.bin',
      ).writeAsBytes(binary, flush: true);
      final destination = File(
        '${temp.path}${Platform.pathSeparator}output.zip',
      );
      var sawProgress = false;
      await FolderArchive.create(
        source: root,
        destination: destination,
        onProgress: (_) => sawProgress = true,
      );

      final archive = ZipDecoder().decodeBytes(
        await destination.readAsBytes(),
      );
      final names = archive.files.map((file) => file.name).toList();
      expect(names, contains('旅行照片/说明.txt'));
      expect(names, contains('旅行照片/第一天/sample.bin'));
      final archivedBinary = archive.findFile(
        '旅行照片/第一天/sample.bin',
      )!;
      expect(archivedBinary.readBytes(), orderedEquals(binary));
      expect(sawProgress, isTrue);
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
