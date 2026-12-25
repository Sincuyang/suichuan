import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'app_controller.dart';
import 'models.dart';
import 'relay_service.dart';
import 'ui_helpers.dart';

class TransferView extends StatefulWidget {
  const TransferView({super.key, required this.controller});

  final AppController controller;

  @override
  State<TransferView> createState() => _TransferViewState();
}

class _TransferViewState extends State<TransferView> {
  final TextEditingController _text = TextEditingController();
  bool _sendingText = false;
  bool _sendingFiles = false;

  AppController get controller => widget.controller;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_text.text != controller.composerText) {
      _text.value = TextEditingValue(
        text: controller.composerText,
        selection: TextSelection.collapsed(
          offset: controller.composerText.length,
        ),
      );
    }
    final active = controller.store.history
        .where((record) => record.isActive)
        .toList();
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        MediaQuery.sizeOf(context).width < 600 ? 16 : 34,
        MediaQuery.sizeOf(context).width < 600 ? 10 : 32,
        MediaQuery.sizeOf(context).width < 600 ? 16 : 34,
        40,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1260),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(),
              if (controller.initializationError != null) ...[
                const SizedBox(height: 16),
                _warning(controller.initializationError!),
              ],
              const SizedBox(height: 24),
              LayoutBuilder(
                builder: (context, constraints) {
                  final twoColumn = constraints.maxWidth >= 850;
                  final devices = _buildDevices();
                  final sending = Column(
                    children: [
                      _buildComposer(),
                      if (active.isNotEmpty) ...[
                        const SizedBox(height: 18),
                        _buildActive(active),
                      ],
                    ],
                  );
                  if (!twoColumn) {
                    return Column(
                      children: [
                        devices,
                        const SizedBox(height: 18),
                        sending,
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 10, child: devices),
                      const SizedBox(width: 20),
                      Expanded(flex: 11, child: sending),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    final addresses = controller.localAddresses;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '局域网 · 端到端加密',
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
            color: teal,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '把内容轻松送到\n另一台设备',
          style: Theme.of(context).textTheme.headlineLarge?.copyWith(
            color: ink,
            fontWeight: FontWeight.w900,
            letterSpacing: -1.7,
            height: 1.08,
            fontSize: MediaQuery.sizeOf(context).width < 600 ? 31 : 39,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '当前：${controller.store.identity.name}',
              style: const TextStyle(
                color: muted,
                fontWeight: FontWeight.w600,
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              decoration: BoxDecoration(
                color: mint,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.wifi_rounded, size: 15, color: teal),
                  const SizedBox(width: 6),
                  Text(
                    addresses.isEmpty
                        ? '未检测到局域网地址'
                        : addresses.take(2).map((address) => '$address:${controller.serverPort}').join(' · '),
                    style: const TextStyle(
                      color: teal,
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
            ),
            ActionChip(
              avatar: Icon(
                controller.relayConnected
                    ? Icons.cloud_done_rounded
                    : Icons.cloud_outlined,
                size: 16,
                color: controller.relayConnected ? teal : muted,
              ),
              backgroundColor: controller.relayConnected
                  ? mint
                  : paper,
              side: BorderSide(color: ink.withValues(alpha: 0.09)),
              label: Text(
                _relayStatusLabel(),
                style: TextStyle(
                  color: controller.relayConnected ? teal : muted,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
              onPressed: _configureRelay,
            ),
          ],
        ),
      ],
    );
  }

  String _relayStatusLabel() {
    return switch (controller.relayStatus) {
      RelayStatus.disabled => '公网中转 · 点击配置',
      RelayStatus.connecting => '公网中转 · 连接中',
      RelayStatus.connected => '公网中转 · 已连接',
      RelayStatus.reconnecting => '公网中转 · 重连中',
      RelayStatus.error => '公网中转 · 地址有误',
    };
  }

  Future<void> _configureRelay() async {
    final urlController = TextEditingController(text: controller.relayUrl);
    var busy = false;
    String? error;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('公网加密中转'),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '校园网隔离设备、或者手机和电脑不在同一网络时，随传会通过这里转发端到端加密的文字和文件。',
                  style: TextStyle(color: muted, height: 1.5),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: urlController,
                  enabled: !busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: '中转服务地址',
                    hintText: 'wss://relay.example.com',
                    errorText: error,
                    prefixIcon: const Icon(Icons.link_rounded),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  controller.relayConnected
                      ? '当前已连接。清空地址并保存可以关闭公网中转。'
                      : '正式公网地址必须使用 wss://；ws:// 仅用于本机测试。',
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
                if (controller.relayError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    controller.relayError!,
                    style: const TextStyle(
                      color: Color(0xFFB63E36),
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton.icon(
              onPressed: busy
                  ? null
                  : () async {
                      setDialogState(() {
                        busy = true;
                        error = null;
                      });
                      final result = await controller.configureRelay(
                        urlController.text,
                      );
                      if (!dialogContext.mounted) return;
                      if (result == null) {
                        Navigator.pop(dialogContext);
                      } else {
                        setDialogState(() {
                          busy = false;
                          error = result;
                        });
                      }
                    },
              icon: busy
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_sync_rounded),
              label: const Text('保存并连接'),
            ),
          ],
        ),
      ),
    );
    urlController.dispose();
    if (mounted && controller.relayStatus != RelayStatus.error) {
      showMessage(
        context,
        controller.relayUrl.isEmpty
            ? '已关闭公网中转'
            : controller.relayConnected
                ? '公网中转已连接'
                : '已保存，正在连接公网中转',
      );
    }
  }

  Widget _warning(String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFE9DF),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline_rounded, color: Color(0xFFAA512C)),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(color: ink))),
        ],
      ),
    );
  }

  Widget _buildDevices() {
    final online = controller.discoveredDevices;
    final offlinePeers = controller.store.peers
        .where((peer) => !controller.isOnline(peer.id))
        .toList();
    return SurfaceCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionTitle(
            title: '附近设备',
            subtitle: online.isEmpty
                ? '让另一台设备打开随传，并连接同一个 Wi-Fi'
                : '点选已配对设备作为发送目标',
            trailing: IconButton.filledTonal(
              tooltip: '显示配对码',
              onPressed: _showPairingCode,
              icon: const Icon(Icons.qr_code_2_rounded),
            ),
          ),
          const SizedBox(height: 18),
          if (online.isEmpty)
            const _NoDevices()
          else
            ...online.map(
              (device) => Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _DeviceTile(
                  device: device,
                  paired: controller.store.peerById(device.id) != null,
                  relayOnly: controller.isRelayOnly(device.id),
                  selected: controller.selectedPeerIds.contains(device.id) &&
                      controller.store.peerById(device.id) != null,
                  isDefault: controller.store.defaultPeerId == device.id,
                  onTap: () => _deviceTap(device),
                  onPair: () => _pairDevice(device),
                  onDefault: () async {
                    if (controller.store.defaultPeerId == device.id) {
                      await controller.store.setDefaultPeer(null);
                    } else {
                      await controller.store.setDefaultPeer(device.id);
                      controller.selectOnlyPeer(device.id);
                    }
                  },
                ),
              ),
            ),
          if (offlinePeers.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Divider(height: 24),
            const Text(
              '已配对 · 当前离线',
              style: TextStyle(
                color: muted,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            ...offlinePeers.map(
              (peer) => _OfflineDevice(peer: peer),
            ),
          ],
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _manualConnect,
              icon: const Icon(Icons.dialpad_rounded),
              label: const Text('手动输入对方的 IP:端口'),
            ),
          ),
          if (Platform.isAndroid || Platform.isIOS) ...[
            const SizedBox(height: 7),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _scanPairingCode,
                icon: const Icon(Icons.qr_code_scanner_rounded),
                label: const Text('扫描对方屏幕上的配对码'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _manualConnect() async {
    final addressController = TextEditingController();
    var busy = false;
    var connected = false;
    String? error;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('手动连接另一台设备'),
          content: SizedBox(
            width: 410,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '在另一台随传顶部查看它的地址，然后按“IP:端口”填写。无需等待自动发现，适合手机热点或广播被拦截的网络。',
                  style: TextStyle(color: muted, height: 1.5),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: addressController,
                  autofocus: true,
                  enabled: !busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: InputDecoration(
                    hintText: '10.182.191.154:62089',
                    errorText: error,
                    prefixIcon: const Icon(Icons.lan_outlined),
                  ),
                  onSubmitted: (value) async {
                    if (busy) return;
                    setDialogState(() {
                      busy = true;
                      error = null;
                    });
                    final result = await controller.connectManualAddress(value);
                    if (!dialogContext.mounted) return;
                    if (result == null) {
                      connected = true;
                      Navigator.pop(dialogContext);
                    } else {
                      setDialogState(() {
                        busy = false;
                        error = result;
                      });
                    }
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton.icon(
              onPressed: busy
                  ? null
                  : () async {
                      setDialogState(() {
                        busy = true;
                        error = null;
                      });
                      final result = await controller.connectManualAddress(
                        addressController.text,
                      );
                      if (!dialogContext.mounted) return;
                      if (result == null) {
                        connected = true;
                        Navigator.pop(dialogContext);
                      } else {
                        setDialogState(() {
                          busy = false;
                          error = result;
                        });
                      }
                    },
              icon: busy
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.link_rounded),
              label: const Text('连接'),
            ),
          ],
        ),
      ),
    );
    addressController.dispose();
    if (mounted && connected) {
      showMessage(context, '已找到设备；若尚未配对，请点选设备并输入对方配对码');
    }
  }

  Future<void> _deviceTap(DiscoveredDevice device) async {
    if (controller.store.peerById(device.id) != null) {
      controller.selectPeer(device.id);
    } else {
      await _pairDevice(device);
    }
  }

  Future<void> _pairDevice(DiscoveredDevice device) async {
    if (!device.pairingOpen) {
      showMessage(context, '请先让对方点击右上角的配对码按钮');
      return;
    }
    final codeController = TextEditingController();
    var busy = false;
    String? error;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('连接 ${device.name}'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '输入对方屏幕上显示的 8 位配对码。',
                  style: TextStyle(color: muted),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: codeController,
                  autofocus: true,
                  enabled: !busy,
                  textCapitalization: TextCapitalization.characters,
                  maxLength: 8,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 3,
                  ),
                  decoration: InputDecoration(
                    hintText: 'ABCD2345',
                    errorText: error,
                    border: const OutlineInputBorder(),
                  ),
                  onSubmitted: (value) async {
                    if (busy) return;
                    setDialogState(() {
                      busy = true;
                      error = null;
                    });
                    final result = await controller.pairWithCode(device, value);
                    if (!context.mounted) return;
                    if (result == null) {
                      Navigator.pop(dialogContext);
                    } else {
                      setDialogState(() {
                        busy = false;
                        error = result;
                      });
                    }
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton.icon(
              onPressed: busy
                  ? null
                  : () async {
                      setDialogState(() {
                        busy = true;
                        error = null;
                      });
                      final result = await controller.pairWithCode(
                        device,
                        codeController.text,
                      );
                      if (!dialogContext.mounted) return;
                      if (result == null) {
                        Navigator.pop(dialogContext);
                      } else {
                        setDialogState(() {
                          busy = false;
                          error = result;
                        });
                      }
                    },
              icon: busy
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.link_rounded),
              label: const Text('建立信任'),
            ),
          ],
        ),
      ),
    );
    codeController.dispose();
    if (mounted && controller.store.peerById(device.id) != null) {
      showMessage(context, '已与 ${device.name} 配对');
    }
  }

  Future<void> _showPairingCode() async {
    await controller.startPairing();
    if (!mounted) return;
    final sessionId = controller.currentPairing?.id;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 430),
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) {
                final session = controller.currentPairing;
                if (session == null) {
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.check_circle_outline_rounded,
                        size: 52,
                        color: teal,
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '配对码已失效',
                        style: TextStyle(
                          color: ink,
                          fontSize: 21,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        '如果对方刚完成配对，直接关闭即可；否则请重新生成。',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: muted),
                      ),
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        child: const Text('关闭'),
                      ),
                    ],
                  );
                }
                final invite = controller.pairingInviteUri();
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      '让另一台设备连接我',
                      style: TextStyle(
                        color: ink,
                        fontSize: 21,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '在另一台设备的随传里输入配对码，或直接用随传扫码。',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: muted, fontSize: 13),
                    ),
                    const SizedBox(height: 20),
                    if (invite != null)
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: ink.withValues(alpha: 0.08)),
                        ),
                        child: QrImageView(
                          data: invite,
                          size: 190,
                          eyeStyle: const QrEyeStyle(
                            eyeShape: QrEyeShape.square,
                            color: ink,
                          ),
                          dataModuleStyle: const QrDataModuleStyle(
                            dataModuleShape: QrDataModuleShape.square,
                            color: ink,
                          ),
                        ),
                      ),
                    const SizedBox(height: 18),
                    const Text(
                      '配对码 · 2 分钟内有效',
                      style: TextStyle(
                        color: muted,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SelectableText(
                      session.code.split('').join('  '),
                      style: const TextStyle(
                        color: teal,
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 2,
                      ),
                    ),
                    const SizedBox(height: 20),
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext),
                      child: const Text('关闭并停止配对'),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    if (controller.currentPairing?.id == sessionId) {
      controller.cancelPairing();
    }
  }

  Future<void> _scanPairingCode() async {
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _ScanPairPage()),
    );
    if (raw == null || !mounted) return;
    final error = await controller.pairWithInvite(raw);
    if (!mounted) return;
    showMessage(context, error ?? '配对成功，可以开始发送了');
  }

  Widget _buildComposer() {
    final selectedTargets = controller.selectedPeerIds
        .map(controller.onlinePeer)
        .whereType<TrustedPeer>()
        .toList();
    final selected = selectedTargets.isEmpty ? null : selectedTargets.first;
    final defaultPeer = controller.store.defaultPeerId == null
        ? null
        : controller.store.peerById(controller.store.defaultPeerId!);
    return SurfaceCard(
      color: ink,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '发送内容',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              if (controller.discoveredDevices
                      .where(
                        (device) =>
                            controller.store.peerById(device.id) != null,
                      )
                      .length >
                  1)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFF8CE3D5),
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: controller.selectAllOnlinePaired,
                  child: const Text('全选在线'),
                ),
            ],
          ),
          const SizedBox(height: 12),
          InkWell(
            onTap: selectedTargets.isEmpty
                ? null
                : () => controller.selectOnlyPeer(null),
            borderRadius: BorderRadius.circular(14),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.09),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                children: [
                  Icon(
                    selectedTargets.isEmpty
                        ? Icons.touch_app_outlined
                        : selectedTargets.length > 1
                            ? Icons.devices_rounded
                            : platformIcon(selected!.platform),
                    color: selectedTargets.isEmpty
                        ? Colors.white70
                        : const Color(0xFF8CE3D5),
                    size: 19,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      selectedTargets.isEmpty
                          ? '先在左侧点选在线设备，可多选'
                          : selectedTargets.length == 1
                              ? '发送到 ${selected!.name}'
                              : '依次发送到 ${selectedTargets.map((item) => item.name).join('、')}',
                      style: TextStyle(
                        color: selectedTargets.isEmpty
                            ? Colors.white70
                            : Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (selectedTargets.isNotEmpty)
                    const Icon(Icons.close_rounded, color: Colors.white54, size: 18),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _text,
            minLines: 3,
            maxLines: 6,
            style: const TextStyle(color: Colors.white, fontSize: 15, height: 1.5),
            cursorColor: const Color(0xFF8CE3D5),
            decoration: InputDecoration(
              hintText: '输入或粘贴文字…',
              hintStyle: const TextStyle(color: Colors.white38),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.all(16),
            ),
            onChanged: controller.setComposerText,
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF8CE3D5),
                foregroundColor: ink,
                padding: const EdgeInsets.symmetric(vertical: 15),
              ),
              onPressed: selectedTargets.isEmpty || _sendingText
                  ? null
                  : _sendText,
              icon: _sendingText
                  ? const SizedBox.square(
                      dimension: 17,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send_rounded, size: 19),
              label: Text(
                _sendingText
                    ? '正在发送…'
                    : selectedTargets.length > 1
                        ? '发送到 ${selectedTargets.length} 台设备'
                        : '发送文字',
              ),
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 17),
            child: Row(
              children: [
                Expanded(child: Divider(color: Colors.white12)),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Text(
                    '或者发送文件',
                    style: TextStyle(color: Colors.white38, fontSize: 12),
                  ),
                ),
                Expanded(child: Divider(color: Colors.white12)),
              ],
            ),
          ),
          if (controller.draftFiles.isNotEmpty) ...[
            ...controller.draftFiles.map(
              (file) => _DraftRow(
                file: file,
                onRemove: () => controller.removeDraftFile(file.id),
              ),
            ),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: () async {
                    final error = await controller.pickFiles();
                    if (mounted) showMessage(context, error);
                  },
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('选择文件'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: controller.preparingFolder
                      ? null
                      : () async {
                          final error = await controller.pickFolder();
                          if (mounted) showMessage(context, error);
                        },
                  icon: controller.preparingFolder
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.folder_zip_outlined, size: 19),
                  label: Text(
                    controller.preparingFolder
                        ? '打包 ${(controller.folderProgress * 100).round()}%'
                        : '选择文件夹',
                  ),
                ),
              ),
            ],
          ),
          if (controller.draftFiles.isNotEmpty) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: ink,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: selectedTargets.isEmpty || _sendingFiles
                    ? null
                    : _sendFiles,
                icon: _sendingFiles
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.upload_file_rounded, size: 19),
                label: Text(
                  _sendingFiles
                      ? '正在发送…'
                      : selectedTargets.length > 1
                          ? '发送 ${controller.draftFiles.length} 项到 ${selectedTargets.length} 台设备'
                          : '发送 ${controller.draftFiles.length} 项',
                ),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.fromLTRB(13, 8, 8, 8),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(15),
            ),
            child: Row(
              children: [
                const Icon(Icons.bolt_rounded, color: Color(0xFFF7C66B), size: 20),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '从系统分享时自动发送',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        defaultPeer == null
                            ? '请先点选设备名称旁的星标，设为默认设备'
                            : '默认设备：${defaultPeer.name}',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: controller.store.autoSendDefault,
                  activeTrackColor: const Color(0xFF8CE3D5),
                  onChanged: defaultPeer == null
                      ? null
                      : controller.store.setAutoSendDefault,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _sendText() async {
    final targets = Set<String>.from(controller.selectedPeerIds);
    setState(() => _sendingText = true);
    final error = await controller.sendTextToTargets(targets, _text.text);
    if (!mounted) return;
    setState(() => _sendingText = false);
    if (error == null) {
      _text.clear();
      controller.setComposerText('');
      showMessage(
        context,
        targets.length > 1 ? '文字已依次发送到 ${targets.length} 台设备' : '文字已送达',
      );
    } else {
      showMessage(context, error);
    }
  }

  Future<void> _sendFiles() async {
    final targets = Set<String>.from(controller.selectedPeerIds);
    setState(() => _sendingFiles = true);
    final error = await controller.sendDraftFilesToTargets(targets);
    if (!mounted) return;
    setState(() => _sendingFiles = false);
    showMessage(
      context,
      error ??
          (targets.length > 1
              ? '已依次分发到 ${targets.length} 台设备'
              : '文件已发送'),
    );
  }

  Widget _buildActive(List<TransferRecord> active) {
    return SurfaceCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionTitle(
            title: '正在传输',
            subtitle: '关闭页面不会中断当前正在进行的任务',
          ),
          const SizedBox(height: 14),
          ...active.map((record) => _ActiveTransfer(
            record: record,
            canControl: controller.hasJob(record.id),
            onPause: () => controller.pauseTransfer(record.id),
            onResume: () => controller.resumeTransfer(record.id),
            onCancel: () => controller.cancelTransfer(record.id),
          )),
        ],
      ),
    );
  }
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({
    required this.device,
    required this.paired,
    required this.relayOnly,
    required this.selected,
    required this.isDefault,
    required this.onTap,
    required this.onPair,
    required this.onDefault,
  });

  final DiscoveredDevice device;
  final bool paired;
  final bool relayOnly;
  final bool selected;
  final bool isDefault;
  final VoidCallback onTap;
  final VoidCallback onPair;
  final VoidCallback onDefault;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? mint.withValues(alpha: 0.72) : const Color(0xFFF7F6F1),
      borderRadius: BorderRadius.circular(17),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(17),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 11, 9, 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(17),
            border: Border.all(
              color: selected ? teal : Colors.transparent,
              width: 1.3,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: selected ? teal : Colors.white,
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(
                  platformIcon(device.platform),
                  size: 21,
                  color: selected ? Colors.white : ink,
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      device.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ink,
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: const BoxDecoration(
                            color: Color(0xFF31A87A),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            '${platformLabel(device.platform)} · ${relayOnly ? '公网中转' : '局域网'} · ${paired ? '已配对' : device.pairingOpen ? '等待配对' : '在线'}',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: muted, fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (paired)
                IconButton(
                  tooltip: isDefault ? '取消默认设备' : '设为默认设备',
                  onPressed: onDefault,
                  icon: Icon(
                    isDefault ? Icons.star_rounded : Icons.star_border_rounded,
                    color: isDefault ? amber : muted,
                    size: 22,
                  ),
                )
              else if (device.pairingOpen)
                FilledButton.tonal(
                  onPressed: onPair,
                  child: const Text('配对'),
                )
              else
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    '等待配对码',
                    style: TextStyle(color: muted, fontSize: 11),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OfflineDevice extends StatelessWidget {
  const _OfflineDevice({required this.peer});

  final TrustedPeer peer;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          Icon(platformIcon(peer.platform), color: muted, size: 20),
          const SizedBox(width: 11),
          Expanded(
            child: Text(
              peer.name,
              style: const TextStyle(
                color: muted,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const Text('等待上线', style: TextStyle(color: muted, fontSize: 11)),
        ],
      ),
    );
  }
}

class _NoDevices extends StatelessWidget {
  const _NoDevices();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 30, horizontal: 18),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F6F1),
        borderRadius: BorderRadius.circular(18),
      ),
      child: const Column(
        children: [
          Icon(Icons.radar_rounded, size: 38, color: muted),
          SizedBox(height: 10),
          Text(
            '正在寻找附近设备',
            style: TextStyle(color: ink, fontWeight: FontWeight.w800),
          ),
          SizedBox(height: 5),
          Text(
            '两端都连接同一 Wi-Fi 后，通常几秒内出现',
            textAlign: TextAlign.center,
            style: TextStyle(color: muted, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _DraftRow extends StatelessWidget {
  const _DraftRow({required this.file, required this.onRemove});

  final DraftFile file;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.fromLTRB(11, 8, 5, 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Row(
        children: [
          Icon(
            file.isFolderArchive
                ? Icons.folder_zip_outlined
                : kindIcon(file.kind),
            size: 19,
            color: const Color(0xFF8CE3D5),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              file.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            formatBytes(file.size),
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: onRemove,
            icon: const Icon(Icons.close_rounded, color: Colors.white54, size: 18),
          ),
        ],
      ),
    );
  }
}

class _ActiveTransfer extends StatelessWidget {
  const _ActiveTransfer({
    required this.record,
    required this.canControl,
    required this.onPause,
    required this.onResume,
    required this.onCancel,
  });

  final TransferRecord record;
  final bool canControl;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final paused = record.status == TransferStatus.paused;
    return Container(
      margin: const EdgeInsets.only(bottom: 11),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F6F1),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(kindIcon(record.kind), color: teal, size: 21),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      record.kind == TransferKind.text
                          ? '文字发往 ${record.peerName}'
                          : '${record.fileName ?? '文件'} · ${record.peerName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ink,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      record.kind == TransferKind.text
                          ? statusLabel(record.status)
                          : '${statusLabel(record.status)} · ${formatBytes(record.transferred)} / ${formatBytes(record.size)}',
                      style: TextStyle(
                        color: statusColor(record.status),
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              if (canControl) ...[
                IconButton(
                  tooltip: paused ? '继续' : '暂停',
                  onPressed: paused ? onResume : onPause,
                  icon: Icon(
                    paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                    color: teal,
                  ),
                ),
                IconButton(
                  tooltip: '取消',
                  onPressed: onCancel,
                  icon: const Icon(Icons.close_rounded, color: muted),
                ),
              ],
            ],
          ),
          if (record.kind != TransferKind.text) ...[
            const SizedBox(height: 9),
            LinearProgressIndicator(
              value: record.progress == 0 ? null : record.progress,
              minHeight: 5,
              borderRadius: BorderRadius.circular(10),
              color: teal,
              backgroundColor: mint,
            ),
          ],
        ],
      ),
    );
  }
}

class _ScanPairPage extends StatefulWidget {
  const _ScanPairPage();

  @override
  State<_ScanPairPage> createState() => _ScanPairPageState();
}

class _ScanPairPageState extends State<_ScanPairPage> {
  final MobileScannerController _scanner = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
  );
  bool _handled = false;

  @override
  void dispose() {
    _scanner.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('扫描随传配对码'),
        actions: [
          IconButton(
            tooltip: '打开手电筒',
            onPressed: () => _scanner.toggleTorch(),
            icon: const Icon(Icons.flashlight_on_rounded),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _scanner,
            onDetect: (capture) {
              if (_handled) return;
              for (final barcode in capture.barcodes) {
                final raw = barcode.rawValue;
                if (raw != null && raw.startsWith('suichuan://pair')) {
                  _handled = true;
                  unawaited(HapticFeedback.lightImpact());
                  Navigator.pop(context, raw);
                  return;
                }
              }
            },
          ),
          Center(
            child: Container(
              width: 250,
              height: 250,
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFF8CE3D5), width: 3),
                borderRadius: BorderRadius.circular(28),
              ),
            ),
          ),
          const Positioned(
            left: 28,
            right: 28,
            bottom: 54,
            child: Text(
              '对准另一台设备上显示的二维码',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
