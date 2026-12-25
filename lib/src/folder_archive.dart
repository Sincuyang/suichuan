import 'dart:io';

import 'package:archive/archive_io.dart';

class FolderArchive {
  static Future<File> create({
    required Directory source,
    required File destination,
    void Function(double progress)? onProgress,
  }) async {
    final encoder = ZipFileEncoder();
    encoder.create(destination.path, level: ZipFileEncoder.gzip);
    try {
      await encoder.addDirectory(
        source,
        includeDirName: true,
        followLinks: false,
        onProgress: onProgress,
      );
      await encoder.close();
      return destination;
    } catch (_) {
      try {
        await encoder.close();
      } catch (_) {}
      try {
        if (await destination.exists()) await destination.delete();
      } catch (_) {}
      rethrow;
    }
  }
}
