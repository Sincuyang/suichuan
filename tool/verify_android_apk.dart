import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

/// Check the packaged release, including plugin registration code retained by
/// R8. Mocked SharedPreferences tests cannot detect a missing platform binding.
void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('Usage: dart run tool/verify_android_apk.dart <apk>');
    exitCode = 64;
    return;
  }
  final apk = ZipDecoder().decodeBytes(File(args.single).readAsBytesSync());
  final markers = <String>{
    'Lio/flutter/plugins/GeneratedPluginRegistrant;',
    'FlutterSharedPreferences',
    for (final plugin in [
      'shared_preferences_android',
      'android_file_picker',
      'mobile_scanner',
      'open_filex',
      'jni',
      'jni_flutter',
    ])
      'Error registering plugin $plugin,',
  };
  for (final entry in apk) {
    if (!RegExp(r'^classes[0-9]*\.dex$').hasMatch(entry.name)) continue;
    final dex = latin1.decode(entry.content);
    markers.removeWhere(dex.contains);
  }
  if (markers.isNotEmpty) {
    stderr.writeln('Android APK missing plugin markers: ${markers.join(', ')}');
    exitCode = 1;
    return;
  }
  stdout.writeln(
    'Android APK contains the Flutter registrant, storage implementation and all six plugin registrations.',
  );
}
