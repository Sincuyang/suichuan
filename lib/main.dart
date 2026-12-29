import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'src/app_controller.dart';
import 'src/app_shell.dart';
import 'src/crypto_service.dart';
import 'src/persistent_store.dart';
import 'src/share_bridge.dart';
import 'src/ui_helpers.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final crypto = CryptoService();
  final store = PersistentStore(crypto);
  final controller = AppController(crypto, store);
  runApp(SuichuanApp(controller: controller));
  unawaited(_bootstrap(controller));
}

Future<void> _bootstrap(AppController controller) async {
  await controller.initialize();
  if (!controller.initialized) return;
  await ShareBridge.initialize(
    (text, files) => controller.acceptSharedPayload(text: text, files: files),
  );
}

class SuichuanApp extends StatelessWidget {
  const SuichuanApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '随传',
      debugShowCheckedModeBanner: false,
      theme: _theme(),
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        physics: const BouncingScrollPhysics(),
        overscroll: false,
      ),
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => controller.store.loaded
            ? AppShell(controller: controller)
            : _LaunchScreen(
                error: controller.initializationError,
                retry: () => unawaited(_bootstrap(controller)),
              ),
      ),
    );
  }
}

ThemeData _theme() {
  final colors = ColorScheme.fromSeed(
    seedColor: teal,
    brightness: Brightness.light,
    primary: teal,
    secondary: const Color(0xFFE39A35),
    surface: paper,
  );
  // Local typefaces keep the first frame independent of network and font downloads.
  final family = Platform.isWindows ? 'Segoe UI Variable Text' : 'sans-serif';
  final fallbacks = Platform.isWindows
      ? const ['Segoe UI', 'Noto Sans SC', 'Microsoft YaHei UI']
      : const [
          'PingFang SC',
          'vivo Sans',
          'MiSans',
          'Noto Sans CJK SC',
          'Noto Sans SC',
          'Roboto',
        ];
  final buttonLabel = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallbacks,
    fontSize: 14,
    height: 1.35,
    fontWeight: FontWeight.w600,
  );
  return ThemeData(
    useMaterial3: true,
    fontFamily: family,
    fontFamilyFallback: fallbacks,
    colorScheme: colors,
    scaffoldBackgroundColor: cream,
    splashFactory: InkSparkle.splashFactory,
    textTheme: const TextTheme(
      bodyMedium: TextStyle(color: ink, height: 1.42, letterSpacing: 0.1),
      bodySmall: TextStyle(color: muted, height: 1.38, letterSpacing: 0.15),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      hintStyle: const TextStyle(color: Color(0xFF8A9996), fontSize: 13),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(15),
        borderSide: BorderSide(color: ink.withValues(alpha: 0.1)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(15),
        borderSide: const BorderSide(color: teal, width: 1.6),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(15),
        borderSide: const BorderSide(color: Color(0xFFB63E36)),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(15),
        borderSide: const BorderSide(color: Color(0xFFB63E36), width: 1.6),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: teal,
        foregroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: buttonLabel,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: ink,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        side: BorderSide(color: ink.withValues(alpha: 0.14)),
        textStyle: buttonLabel,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: teal,
        textStyle: buttonLabel,
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: paper,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: ink,
      contentTextStyle: const TextStyle(
        color: Colors.white,
        fontWeight: FontWeight.w600,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: paper,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
    ),
  );
}

class _LaunchScreen extends StatelessWidget {
  const _LaunchScreen({required this.retry, this.error});

  final String? error;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: cream,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 68,
                height: 68,
                decoration: BoxDecoration(
                  color: teal,
                  borderRadius: BorderRadius.circular(22),
                ),
                child: const Icon(
                  Icons.swap_horiz_rounded,
                  color: Colors.white,
                  size: 42,
                ),
              ),
              const SizedBox(height: 18),
              const Text(
                '随传',
                style: TextStyle(
                  color: ink,
                  fontSize: 28,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -1,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                error ?? '正在打开收件箱…',
                textAlign: TextAlign.center,
                style: const TextStyle(color: muted),
              ),
              if (error == null) ...[
                const SizedBox(height: 22),
                const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
              ] else ...[
                const SizedBox(height: 20),
                FilledButton(onPressed: retry, child: const Text('重新尝试')),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
