import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app_version.dart';
import 'error_reporter.dart';
import 'theme.dart';
import 'update_checker.dart';
import 'update_notifier.dart';
import '../state/providers.dart';
import '../sync/sync_coordinator.dart';
import '../ui/shell/app_shell.dart';

/// 일부 Flutter SDK에서는 hover 콜백이 예외를 던지면 MouseTracker의
/// 디버그 재진입 가드가 풀리지 않는다. 이후 모든 마우스 이벤트가 위젯에
/// 도달하기 전에 실패한다. 최초 오류는 기록하고 후속 assertion을 확인한
/// 경우에만 현재 이벤트 처리가 끝난 뒤 추적기를 한 번 교체한다.
@visibleForTesting
void recoverDebugMouseTracker(AppErrorRecord record) {
  if (!kDebugMode ||
      !record.error.contains('!_debugDuringDeviceUpdate') ||
      !(record.stackTrace?.contains('MouseTracker._deviceUpdatePhase') ??
          false)) {
    return;
  }
  final binding = RendererBinding.instance;
  final failed = binding.mouseTracker;
  scheduleMicrotask(() {
    if (!identical(binding.mouseTracker, failed)) return;
    // Flutter가 제공하는 추적기 재초기화 API는 테스트용으로 표시되어 있다.
    // ignore: invalid_use_of_visible_for_testing_member
    binding.initMouseTracker();
  });
}

class VibeTerminalApp extends StatelessWidget {
  const VibeTerminalApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Vibe Terminal $kAppVersion',
      debugShowCheckedModeBanner: false,
      theme: buildVibeTerminalTheme(),
      home: const _AppRoot(),
    );
  }
}

/// 앱 루트. 안드로이드에서 루트 화면의 뒤로가기는 앱을 종료하지 않고
/// 백그라운드로 보내, 열려 있는 SSH 세션을 유지한다(Termius와 유사).
/// 내부 화면(호스트 추가 등 push된 라우트)의 뒤로가기는 정상 동작한다.
///
/// 또한 앱 lifecycle을 관찰해 포그라운드 여부를 갱신한다(작업 완료 알림 조건).
class _AppRoot extends ConsumerStatefulWidget {
  const _AppRoot();

  @override
  ConsumerState<_AppRoot> createState() => _AppRootState();
}

class _AppRootState extends ConsumerState<_AppRoot>
    with WidgetsBindingObserver {
  bool _updateCheckStarted = false;
  VoidCallback? _removeMouseRecovery;

  @override
  void initState() {
    super.initState();
    if (kDebugMode) {
      _removeMouseRecovery = appErrorReporter.addSink(recoverDebugMouseTracker);
    }
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_restoreSessionsOnStartup());
      unawaited(_checkForUpdatesOnStartup());
      unawaited(ref.read(syncCoordinatorProvider.notifier).start());
    });
  }

  @override
  void dispose() {
    _removeMouseRecovery?.call();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 마지막 resumed 이후 hidden/paused를 거쳤는지. 데스크톱은 창 포커스만
  /// 바뀌어도 inactive ↔ resumed가 반복되므로 실제 백그라운드 복귀와 구분한다.
  /// 복귀 경로는 paused → hidden → inactive → resumed 순서라 직전 상태만으로는
  /// 알 수 없다.
  bool _wasBackgrounded = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _wasBackgrounded = true;
    }
    // 창 포커스만 바뀌는 inactive는 제외하고, 실제로 내려갈 때만 올린다.
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      ref.read(syncCoordinatorProvider.notifier).flushPending();
    }
    final resumed = state == AppLifecycleState.resumed;
    ref.read(appForegroundProvider.notifier).set(resumed);
    if (!resumed) {
      unawaited(
        ref
            .read(sessionManagerProvider.notifier)
            .persistOpenSessionsForRestore(),
      );
    }
    // 포그라운드 복귀 시, 백그라운드에서 끊긴 세션을 백오프(최대 30초, Doze로
    // 지연될 수 있음)를 기다리지 않고 즉시 재연결한다. 창 포커스 전환
    // (inactive → resumed)마다 하면 백오프가 계속 초기화돼, 서버가 흔들릴 때
    // 모든 세션이 동시에 재접속하는 폭주가 된다.
    if (resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      ref.read(sessionManagerProvider.notifier).reconnectDisconnectedNow();
      ref.read(syncCoordinatorProvider.notifier).onResumed();
    }
  }

  @override
  Widget build(BuildContext context) {
    return const AppShell();
  }

  Future<void> _restoreSessionsOnStartup() async {
    await _migrateHostIdentities();
    await _seedDefaultLocalHosts();
    await ref.read(sessionManagerProvider.notifier).restoreSavedSessions();
  }

  /// v15 이전 호스트가 직접 들고 있던 인증 정보를 Identity/키체인으로 옮긴다.
  Future<void> _migrateHostIdentities() async {
    try {
      final migrated = await ref
          .read(hostRepositoryProvider)
          .migrateLegacyIdentities();
      if (migrated > 0) ref.invalidate(hostListProvider);
    } catch (_) {
      // 마이그레이션 실패는 앱 시작을 막지 않는다. 호스트는 기존 필드로 계속 동작한다.
    }
  }

  /// 처음 쓰는 사람이 PowerShell/WSL/로컬 셸을 직접 등록하지 않아도 되게,
  /// 기기에 맞는 기본 로컬 호스트를 한 번만 만든다.
  Future<void> _seedDefaultLocalHosts() async {
    try {
      if (await ref.read(defaultLocalHostSeederProvider).seed()) {
        ref.invalidate(hostListProvider);
      }
    } catch (_) {
      // 기본 호스트는 편의 기능이다. 실패해도 앱 시작을 막지 않는다.
    }
  }

  Future<void> _checkForUpdatesOnStartup() async {
    if (_updateCheckStarted || kAppVersion.isEmpty) return;
    if (!ref.read(buildFeaturesProvider).updateCheck) return;
    _updateCheckStarted = true;

    final preferences = ref.read(updatePreferencesProvider);
    var state = await preferences.load();
    final now = DateTime.now().toUtc();

    if (state.shouldCheck(now)) {
      final result = await ref.read(updateCheckerProvider).check(kAppVersion);
      // 조회에 성공하든 실패하든 시각을 남긴다. GitHub가 죽어 있을 때 실행할
      // 때마다 재시도하지 않게 하기 위해서다.
      state = state.copyWith(
        lastCheckedAt: now,
        latestVersion: result?.latestRelease.version,
        latestUrl: result?.latestRelease.htmlUrl,
      );
      await preferences.save(state);
      if (!mounted) return;

      // 새로 알게 된 버전만 다이얼로그로 알린다. 하루 1회 제한에 걸린 실행은
      // 헤더 배지로만 조용히 알린다.
      final pending = state.pendingUpdate(kAppVersion);
      ref.read(pendingUpdateProvider.notifier).set(pending);
      if (result == null || !result.updateAvailable || pending == null) return;

      final skipped = await showVibeTerminalUpdateDialog(
        context: context,
        result: result,
        openUrl: ref.read(externalUrlLauncherProvider),
      );
      if (skipped) {
        state = state.copyWith(skippedVersion: pending.version);
        await preferences.save(state);
        if (mounted) ref.read(pendingUpdateProvider.notifier).set(null);
      }
      return;
    }

    if (!mounted) return;
    ref
        .read(pendingUpdateProvider.notifier)
        .set(state.pendingUpdate(kAppVersion));
  }
}

/// 업데이트 안내를 띄운다. 사용자가 "이 버전 건너뛰기"를 골랐으면 true.
Future<bool> showVibeTerminalUpdateDialog({
  required BuildContext context,
  required UpdateCheckResult result,
  required ExternalUrlLauncher openUrl,
}) async {
  final release = result.latestRelease;
  final skipped = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('업데이트가 있습니다'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '현재 v${result.currentVersion}에서 v${release.version}로 업데이트할 수 있습니다.',
          ),
          if (release.publishedAt != null) ...[
            const SizedBox(height: 8),
            Text(
              '릴리즈 날짜: ${release.publishedAt!.toLocal().toString().split('.').first}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('나중에'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('이 버전 건너뛰기'),
        ),
        FilledButton.icon(
          onPressed: () async {
            await openUrl(release.htmlUrl);
            if (context.mounted) Navigator.of(context).pop(false);
          },
          icon: const Icon(Icons.open_in_new),
          label: const Text('릴리즈 열기'),
        ),
      ],
    ),
  );
  return skipped ?? false;
}
