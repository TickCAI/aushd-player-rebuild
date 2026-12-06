import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'app/app_services.dart';
import 'core/host.dart';
import 'core/log/app_log.dart';
import 'core/lifecycle/exit_cleanup.dart';
import 'core/log/perf_bench.dart';
import 'playback/display_guard.dart';
import 'playback/media3/media3_smoke.dart';
import 'playback/mpv/mpv_backend.dart';
import 'playback/player_settings.dart';
import 'playback/player_smoke.dart';
import 'playback/render_guard.dart';
import 'core/windows/fullscreen_controller.dart';
import 'window_soak.dart';
import 'l10n/l10n.dart';
import 'ui/core/gamepad.dart';
import 'ui/core/input_mode.dart';
import 'ui/core/navigation.dart';
import 'ui/core/system_keyboard.dart';
import 'ui/core/tv_scale.dart';
import 'ui/core/ui_sounds.dart';
import 'ui/focus/focus_zone.dart';
import 'ui/pages/onboarding_page.dart';
import 'ui/pages/sign_in_page.dart';
import 'ui/shell/shell.dart';
import 'ui/theme/tokens.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppLog.init();
  AppLog.watchFrames();
  // Undo display changes a crashed run left behind (Windows HDR persists
  // across reboots and makes the whole desktop look washed out).
  if (Host.isWindows) await DisplayGuard.recoverOnStartup();
  // Step the renderer down if the previous run died inside playback (the AMD
  // D3D11 driver crash leaves no Dart exception, only a surviving marker).
  if (Host.isWindows) await RenderGuard.recoverOnStartup();
  WidgetsBinding.instance.addPostFrameCallback((_) => AppLog.mark('first frame'));
  if (Host.isWindows) await _initWindow();
  // Window/fullscreen soak (CI gate). Runs before services so it needs no
  // network, no auth and no media: the window layer is the only subject.
  final soak = soakIterations();
  if (soak > 0) {
    debugPrint('[app] window soak mode iterations=$soak');
    runApp(buildWindowSoakApp(soak));
    return;
  }
  final services = await AppServices.create();
  // Adopt whatever state the window is really in before anything else asks:
  // the previous session may have left it fullscreen.
  await FullscreenController.instance.sync();
  if (Host.isDesktop && services.settings.startFullScreen) {
    debugPrint('[app] starting in full screen');
    await FullscreenController.instance.setFullScreen(true);
  }
  unawaited(UiSounds.load());
  Gamepad.start();
  SystemBack.install();
  SystemKeyboard.install();
  final tabArg = args.where((a) => a.startsWith('--tab=')).map((a) => a.substring(6)).firstOrNull;
  final initialTab = ShellTab.values.where((t) => t.name == tabArg).firstOrNull ?? ShellTab.home;
  AppLog.mark('services ready');
  runApp(AppServicesScope(
    services: services,
    child: ZerkApp(
      initialTab: initialTab,
      bench: args.contains('--bench'),
      playerSmoke: args.contains('--player-smoke'),
      trailerSmoke: args.contains('--trailer-smoke'),
    ),
  ));
}

Future<void> _initWindow() async {
  await windowManager.ensureInitialized();
  await windowManager.waitUntilReadyToShow(
    const WindowOptions(
      title: 'AusHD Player',
      size: Size(1600, 900),
      minimumSize: Size(960, 540),
      center: true,
      backgroundColor: Zc.background,
    ),
    () async {
      await windowManager.show();
      await windowManager.focus();
    },
  );
}

class ZerkApp extends StatefulWidget {
  const ZerkApp({
    super.key,
    this.initialTab = ShellTab.home,
    this.bench = false,
    this.playerSmoke = false,
    this.trailerSmoke = false,
  });

  final ShellTab initialTab;

  final bool bench;

  final bool playerSmoke;

  final bool trailerSmoke;

  @override
  State<ZerkApp> createState() => _ZerkAppState();
}

class _ZerkAppState extends State<ZerkApp> {
  final _navigator = GlobalKey<NavigatorState>();
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    DoubleBack.navigator = _navigator;
    _lifecycle = AppLifecycleListener(
      onStateChange: (s) => debugPrint('[app] lifecycle ${s.name}'),
      onResume: () {
        if (mounted) AppServicesScope.read(context).checkHub();
      },
      onExitRequested: () async {
        debugPrint('[app] exit requested (engine)');
        // Bounded cleanup: a stuck platform channel must never stop us from
        // answering the engine's exit request, otherwise the app hangs.
        await performExitCleanup();
        return AppExitResponse.exit;
      },
    );
    final route = WidgetsBinding.instance.platformDispatcher.defaultRouteName;
    if (Host.isAndroid && route.startsWith('/dev-player')) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => runMedia3Smoke(_navigator.currentState!, subtitleBackground: route == '/dev-player-box'),
      );
    }
    if (Host.isDesktop && widget.playerSmoke) {
      WidgetsBinding.instance.addPostFrameCallback((_) => runPlayerSmoke(MpvBackend(
            navigator: _navigator.currentState!,
            settings: const PlayerSettings(),
            l10n: lookupL10n(const Locale('en')),
          )));
    }
    if (widget.trailerSmoke) {
      WidgetsBinding.instance.addPostFrameCallback((_) => runTrailerSmoke(_navigator.currentState!));
    }
    if (widget.bench || route == '/dev-bench') unawaited(PerfBench.run(_navigator));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final services = AppServicesScope.of(context);
    final signedIn = services.isSignedIn;
    // Content-level translations (genres, track languages, cast roles) follow
    // the UI language chosen by the user.
    ContentZh.uiLanguage = services.settings.resolvedUiLanguage;
    return MaterialApp(
      title: 'AusHD Player',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      locale: Locale(services.settings.resolvedUiLanguage),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      navigatorKey: _navigator,
      navigatorObservers: [LogNavigatorObserver()],
      builder: (context, child) => InputModeDetector(
        child: TvScale(
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.f11): () =>
                  unawaited(FullscreenController.instance.toggleFullScreen()),
            },
            child: BackKeys(navigatorKey: _navigator, child: ZoneNavigation(child: child!)),
          ),
        ),
      ),
      home: !signedIn
          ? const SignInPage()
          : !services.settings.onboarded
              ? const OnboardingPage(key: ValueKey('onboarding'))
              : Shell(key: const ValueKey('shell'), initialTab: widget.initialTab),
    );
  }
}
