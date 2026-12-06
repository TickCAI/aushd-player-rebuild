import 'dart:async';

import '../log/app_log.dart';
import '../../playback/kept_display.dart';
import '../../playback/render_guard.dart';

/// Maximum time any single exit-time cleanup step may block before we give up
/// on it and move on.
///
/// Exit used to freeze forever: the engine waits for the app's
/// `onExitRequested` response, while that callback waits on a platform channel
/// (SharedPreferences or the HDR window toggle) that the engine can no longer
/// service during the exit handshake. Bounding each step turns that permanent
/// deadlock into, at worst, a short delay.
const exitCleanupStepTimeout = Duration(seconds: 2);

/// One bounded step of the exit cleanup.
typedef ExitCleanupStep = ({String name, Future<void> Function() run});

/// Runs [steps] one after another, never letting a single step block the exit.
///
/// Extracted from [performExitCleanup] so the timeout behaviour can be tested
/// without booting the whole app.
Future<void> runBoundedCleanup(
  Iterable<ExitCleanupStep> steps, {
  Duration stepTimeout = exitCleanupStepTimeout,
  void Function(String message)? report,
}) async {
  for (final step in steps) {
    try {
      await step.run().timeout(stepTimeout);
    } catch (e) {
      report?.call('[exit] ${step.name} cleanup skipped: $e');
    }
  }
}

/// Best-effort cleanup shared by the in-app exit button and the engine's
/// `onExitRequested` callback.
///
/// The in-app path runs this *before* asking the engine to exit, while the
/// engine is still fully alive and its channels work. The engine path runs it
/// bounded too, so a stuck channel can never prevent answering the exit
/// request.
Future<void> performExitCleanup() => runBoundedCleanup(
      [
        (name: 'display', run: KeptDisplay.restore),
        (name: 'render', run: RenderGuard.finishClean),
        (name: 'log', run: AppLog.flush),
      ],
      report: AppLog.write,
    );
