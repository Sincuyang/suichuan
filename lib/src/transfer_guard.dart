import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'models.dart';
import 'persistent_store.dart';

/// Only file activity or an explicit time-limited receive window can start
/// Android protection. Device beacons and queued messages never renew it.
class TransferGuard with WidgetsBindingObserver {
  TransferGuard(this.store, this.changed, {MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('suichuan/transfer');

  final PersistentStore store;
  final VoidCallback changed;
  final MethodChannel _channel;
  static const window = Duration(minutes: 15);
  Timer? _stop, _window, _stalled;
  DateTime? _until;
  int _sequence = 0;
  int _lastCount = 0;
  int _lastBytes = 0;
  String _lastIds = '';
  final _elapsed = Stopwatch()..start();
  int _sentAt = -3000;
  bool _requested = false;
  bool _blocked = false;
  bool _disposed = false;
  bool _running = false;
  bool get running => _running || _starting;
  bool _starting = false;
  bool get blocked => _blocked;
  bool get listening => (_until?.isAfter(DateTime.now()) ?? false);

  void attach() {
    WidgetsBinding.instance.addObserver(this);
    store.addListener(_sync);
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _sync(force: true);
    }
  }

  Future<void> notifications() async {
    try {
      await _channel.invokeMethod<void>('notifications');
    } on Exception {
      // Notifications may be disabled independently of foreground service access.
    }
  }

  Future<void> minimize() async {
    try {
      await _channel.invokeMethod<bool>('minimize');
    } on Exception {
      // Don't terminate a live transfer when the platform can't move the task.
    }
  }

  void toggleListening() {
    _window?.cancel();
    _until = listening ? null : DateTime.now().add(window);
    if (_until != null) {
      _window = Timer(window, () {
        _until = null;
        _sync(force: true);
        changed();
      });
    }
    _sync(force: true);
    changed();
  }

  void _sync({bool force = false}) {
    if (_disposed) return;
    final active = store.history
        .where(
          (r) =>
              r.isActive &&
              r.kind != TransferKind.text &&
              r.status != TransferStatus.paused,
        )
        .toList();
    if (active.isEmpty && !listening) {
      _stalled?.cancel();
      _lastCount = 0;
      _lastIds = '';
      _lastBytes = 0;
      if (_requested) {
        // Cover the gap between files in a batch, even after the app was hidden.
        if (force) {
          _stop?.cancel();
          _stop = null;
          unawaited(_send(0, 0));
        } else {
          _stop ??= Timer(const Duration(seconds: 2), () {
            _stop = null;
            unawaited(_send(0, 0));
          });
        }
      }
      return;
    }

    _stop?.cancel();
    _stop = null;
    var bytes = 0, total = 0;
    for (final file in active) {
      bytes += file.transferred;
      total += file.size;
    }
    final ids = active.map((r) => r.id).join(',');
    final now = _elapsed.elapsedMilliseconds;
    final different = ids != _lastIds || active.length != _lastCount;
    if (!force && !different && (_requested || _blocked)) {
      if (_blocked || bytes == _lastBytes || now - _sentAt < 2000) return;
    }
    _lastCount = active.length;
    _lastBytes = bytes;
    _lastIds = ids;
    _sentAt = now;
    _stalled?.cancel();
    if (active.isNotEmpty) {
      _stalled = Timer(const Duration(minutes: 2), () {
        if (!listening && !_disposed) {
          _running = false;
          // A fresh chunk may restart the service when Android permits it.
          changed();
        }
      });
    }
    unawaited(
      _send(
        active.length,
        total == 0 ? 0 : (bytes * 100 ~/ total).clamp(0, 100),
      ),
    );
  }

  Future<void> _send(int count, int percent) async {
    final seq = ++_sequence;
    final remaining = _until?.difference(DateTime.now()).inMilliseconds ?? 0;
    final wanted = count > 0 || remaining > 0;
    _requested = wanted;
    _starting = wanted && !_running;
    var ok = false;
    try {
      ok =
          await _channel
              .invokeMethod<bool>('protect', {
                'files': count,
                'percent': percent,
                'listenMs': remaining.clamp(0, window.inMilliseconds),
              })
              .timeout(const Duration(seconds: 6)) ??
          false;
    } on Exception {
      // A failed foreground promotion must never cancel the transfer itself.
    }
    if (_disposed || seq != _sequence) return;
    _starting = false;
    final previous = (_running, _blocked);
    _running = wanted && ok;
    _blocked = wanted && !ok;
    if (_blocked && listening) {
      _until = null;
      _window?.cancel();
    }
    if (previous != (_running, _blocked)) changed();
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    store.removeListener(_sync);
    _window?.cancel();
    _stop?.cancel();
    _stalled?.cancel();
    _until = null;
    if (_requested) unawaited(_send(0, 0));
    _elapsed.stop();
  }
}
