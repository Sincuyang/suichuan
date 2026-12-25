import 'dart:io';

import 'package:flutter/services.dart';

typedef ShareHandler =
    Future<void> Function(String? text, List<Map<String, dynamic>> files);

class ShareBridge {
  static const MethodChannel _channel = MethodChannel('suichuan/share');

  static Future<void> initialize(ShareHandler handler) async {
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onShared' && call.arguments is Map) {
        await _dispatch(
          Map<Object?, Object?>.from(call.arguments as Map),
          handler,
        );
      }
    });
    try {
      final initial = await _channel.invokeMethod<Object?>(
        'getInitialShared',
      );
      if (initial is Map) {
        await _dispatch(Map<Object?, Object?>.from(initial), handler);
      }
    } on MissingPluginException {
      // Desktop and tests do not install the Android share bridge.
    }
  }

  static Future<void> _dispatch(
    Map<Object?, Object?> payload,
    ShareHandler handler,
  ) async {
    final text = payload['text'] as String?;
    final files = <Map<String, dynamic>>[];
    final rawFiles = payload['files'];
    if (rawFiles is List) {
      for (final raw in rawFiles) {
        if (raw is Map) {
          files.add(Map<String, dynamic>.from(raw));
        }
      }
    }
    await handler(text, files);
  }
}
