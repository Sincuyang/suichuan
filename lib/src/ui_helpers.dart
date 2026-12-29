import 'package:material_ui/material_ui.dart';

import 'models.dart';

const Color ink = Color(0xFF1C1C1E);
const Color teal = Color(0xFF0066D9);
const Color mint = Color(0xFFE8F2FF);
const Color cream = Color(0xFFF3F4F8);
const Color paper = Color(0xFFFFFFFF);
const Color amber = Color(0xFFE9A23B);
const Color muted = Color(0xFF646872);

String formatBytes(int value) {
  if (value < 1024) return '$value B';
  if (value < 1024 * 1024) return '${(value / 1024).toStringAsFixed(1)} KB';
  if (value < 1024 * 1024 * 1024) {
    return '${(value / (1024 * 1024)).toStringAsFixed(value >= 100 * 1024 * 1024 ? 0 : 1)} MB';
  }
  return '${(value / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatTime(DateTime value) {
  final now = DateTime.now();
  final time =
      '${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';
  if (now.year == value.year &&
      now.month == value.month &&
      now.day == value.day) {
    return '今天 $time';
  }
  final date =
      '${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';
  if (now.year == value.year) return '$date $time';
  return '${value.year}-$date $time';
}

IconData platformIcon(AppPlatform platform) {
  return switch (platform) {
    AppPlatform.android => Icons.android_rounded,
    AppPlatform.windows => Icons.computer_rounded,
    AppPlatform.macos => Icons.laptop_mac_rounded,
    AppPlatform.linux => Icons.terminal_rounded,
    AppPlatform.ios => Icons.phone_iphone_rounded,
    AppPlatform.web => Icons.language_rounded,
    AppPlatform.unknown => Icons.devices_other_rounded,
  };
}

IconData kindIcon(TransferKind kind) {
  return switch (kind) {
    TransferKind.text => Icons.notes_rounded,
    TransferKind.image => Icons.image_outlined,
    TransferKind.video => Icons.video_library_outlined,
    TransferKind.file => Icons.insert_drive_file_outlined,
  };
}

String kindLabel(TransferKind kind) {
  return switch (kind) {
    TransferKind.text => '文字',
    TransferKind.image => '图片',
    TransferKind.video => '视频',
    TransferKind.file => '文件',
  };
}

String statusLabel(TransferStatus status) {
  return switch (status) {
    TransferStatus.queued => '等待连接',
    TransferStatus.preparing => '准备中',
    TransferStatus.sending => '正在发送',
    TransferStatus.paused => '已暂停',
    TransferStatus.receiving => '正在接收',
    TransferStatus.completing => '正在保存',
    TransferStatus.completed => '已完成',
    TransferStatus.failed => '失败',
    TransferStatus.cancelled => '已取消',
  };
}

Color statusColor(TransferStatus status) {
  return switch (status) {
    TransferStatus.completed => teal,
    TransferStatus.failed => const Color(0xFFB63E36),
    TransferStatus.cancelled => muted,
    TransferStatus.paused => amber,
    _ => const Color(0xFF2176A5),
  };
}

class SurfaceCard extends StatelessWidget {
  const SurfaceCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(22),
    this.color = paper,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: ink.withValues(alpha: 0.07)),
        boxShadow: [
          BoxShadow(
            color: ink.withValues(alpha: 0.045),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: child,
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  color: ink,
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.3,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(
                  subtitle!,
                  style: const TextStyle(
                    color: muted,
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
              ],
            ],
          ),
        ),
        ?trailing,
      ],
    );
  }
}

void showMessage(BuildContext context, String? message) {
  if (message == null || message.isEmpty) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        backgroundColor: ink,
      ),
    );
}
