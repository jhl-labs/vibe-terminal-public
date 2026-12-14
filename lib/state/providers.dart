import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ai/ai_chat_service.dart';
import '../ai/ai_consent_store.dart';
import '../app/background_keep_alive.dart';
import '../app/build_features.dart';
import '../app/error_reporter.dart';
import '../app/keepalive_pulse.dart';
import '../app/update_checker.dart';
import '../app/telemetry_notice.dart';
import '../app/update_preferences.dart';
import '../community/github_community_service.dart';
import '../data/db/app_database.dart';
import '../data/models/host.dart';
import '../data/models/identity.dart';
import '../data/models/session_log.dart';
import '../data/models/snippet.dart';
import '../data/models/ssh_key.dart';
import '../data/repositories/host_repository.dart';
import '../data/repositories/identity_repository.dart';
import '../data/repositories/memo_repository.dart';
import '../data/repositories/session_log_repository.dart';
import '../data/repositories/ssh_key_repository.dart';
import '../data/repositories/snippet_repository.dart';
import '../local/local_terminal_service.dart';
import '../local/default_local_hosts.dart';
import '../kubernetes/kubernetes_exec_relay.dart';
import '../notifications/notification_service.dart';
import '../security/host_key_store.dart';
import '../security/secure_store.dart';
import '../security/shared_secret_store.dart';
import '../session/session.dart';
import '../snippets/gist_sync_service.dart';
import '../session/session_diagnostics.dart';
import '../session/session_group.dart';
import '../session/remote_session_identity_store.dart';
import '../session/remote_session_cleanup_store.dart';
import '../session/session_manager.dart';
import '../session/session_restore_store.dart';
import '../ai/custom_headers.dart';
import '../agent/agent_worktree_store.dart';
import '../settings/app_settings.dart';
import '../settings/app_settings_store.dart';
import '../ssh/public_key_installer.dart';
import '../ssh/ssh_service.dart';
import '../ssh/remote_session_catalog.dart';
import '../sync/github_sync_remote.dart';
import '../sync/github_sync_service.dart';
import '../sync/sync_snapshot.dart';
import '../sync/synced_settings.dart';
import '../telemetry/telemetry.dart';
import '../telemetry/telemetry_factory.dart';

final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

final secureStoreProvider = Provider<SecureStore>(
  (ref) => FlutterSecureStoreImpl(),
);

final sharedSecretStoreProvider = Provider<SecureStore>(
  (ref) => SharedSecretStore(ref.watch(secureStoreProvider)),
);

final remoteSessionIdentityStoreProvider = Provider<RemoteSessionIdentityStore>(
  (ref) => RemoteSessionIdentityStore(),
);

final remoteSessionCleanupStoreProvider = Provider<RemoteSessionCleanupStore>(
  (ref) => RemoteSessionCleanupStore(),
);

final agentWorktreeStoreProvider = Provider<AgentWorktreeStore>(
  (ref) => AgentWorktreeStore(),
);

final remoteSessionCatalogProvider = Provider<RemoteSessionCatalog>(
  (ref) => const TmuxRemoteSessionCatalog(),
);

final hostKeyStoreProvider = Provider<HostKeyStore>(
  (ref) => HostKeyStore(ref.watch(appDatabaseProvider)),
);

final knownHostListProvider = FutureProvider<List<HostKeyRow>>(
  (ref) => ref.watch(hostKeyStoreProvider).listAll(),
);

final sshKeyRepositoryProvider = Provider<SshKeyRepository>(
  (ref) => SshKeyRepository(
    ref.watch(appDatabaseProvider),
    ref.watch(sharedSecretStoreProvider),
  ),
);

final identityRepositoryProvider = Provider<IdentityRepository>(
  (ref) => IdentityRepository(
    ref.watch(appDatabaseProvider),
    ref.watch(sharedSecretStoreProvider),
  ),
);

final hostRepositoryProvider = Provider<HostRepository>(
  (ref) => HostRepository(
    ref.watch(appDatabaseProvider),
    secureStore: ref.watch(sharedSecretStoreProvider),
  ),
);

final sshKeyListProvider = FutureProvider<List<SshKey>>(
  (ref) => ref.watch(sshKeyRepositoryProvider).getAll(),
);

final identityListProvider = FutureProvider<List<Identity>>(
  (ref) => ref.watch(identityRepositoryProvider).getAll(),
);

final sshServiceProvider = Provider<SshService>(
  (ref) => SshService(
    secureStore: ref.watch(sharedSecretStoreProvider),
    hostKeyStore: ref.watch(hostKeyStoreProvider),
  ),
);

/// 키체인 공개키를 서버 authorized_keys에 등록하는 ssh-copy-id 상당 흐름.
final publicKeyInstallerProvider = Provider<PublicKeyInstaller>(
  (ref) => PublicKeyInstaller(
    sshService: ref.watch(sshServiceProvider),
    hostRepository: ref.watch(hostRepositoryProvider),
    identityRepository: ref.watch(identityRepositoryProvider),
    sshKeyRepository: ref.watch(sshKeyRepositoryProvider),
  ),
);

final localTerminalServiceProvider = Provider<LocalTerminalService>(
  (ref) => LocalTerminalService(),
);

final kubernetesRelayServiceProvider = Provider<KubernetesRelayService>(
  (ref) => ProcessKubernetesRelayService(),
);

final aiChatServiceProvider = Provider<AiChatService>(
  (ref) => AiChatService(
    hasDataConsent: (settings) => ref
        .read(aiConsentStoreProvider)
        .isApproved(AiConsentStore.destinationKey(settings)),
  ),
);

final buildFeaturesProvider = Provider<BuildFeatures>(
  (ref) => BuildFeatures.current,
);

final telemetryProvider = Provider<Telemetry>(
  (ref) => createTelemetry(ref.read(buildFeaturesProvider)),
);

final gitHubSyncServiceProvider = Provider<GitHubSyncService>(
  (ref) => GitHubSyncService(),
);

/// GitHub App token 갱신. 동시에 두 번 갱신하지 않도록 앱 전체가 함께 쓴다.
final gitHubTokenRefresherProvider = Provider<GitHubTokenRefresher>(
  (ref) => GitHubTokenRefresher(
    service: ref.watch(gitHubSyncServiceProvider),
    save: (authorization) {
      ref
          .read(appSettingsProvider.notifier)
          .setGitHubSyncAuthorization(authorization);
    },
    isCurrent: (settings) =>
        ref.mounted &&
        ref
            .read(appSettingsProvider)
            .cloudSync
            .github
            .sameAuthorization(settings),
  ),
);

final gitHubCommunityServiceProvider = Provider<GitHubCommunityService>(
  (ref) => GitHubCommunityService(),
);

final gistSyncServiceProvider = Provider<GistSyncService>(
  (ref) => GistSyncService(),
);

typedef ExternalUrlLauncher = Future<bool> Function(Uri uri);

final externalUrlLauncherProvider = Provider<ExternalUrlLauncher>(
  (ref) =>
      (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
);

/// AI 채팅 대화 히스토리. 세션별로 분리하되 패널(우측 drawer/스트립) 위젯의
/// 수명과는 분리해 보관하므로, 패널을 닫았다 다시 열어도 해당 세션의 대화
/// 맥락이 유지된다.
class AiChatNotifier extends Notifier<List<AiChatMessage>> {
  AiChatNotifier(String sessionId);

  @override
  List<AiChatMessage> build() => const [];

  void add(AiChatMessage message) => state = [...state, message];

  void clear() => state = const [];

  /// 보관해 둔 대화를 다시 열 때 지금 대화를 통째로 바꾼다.
  void replace(List<AiChatMessage> messages) => state = [...messages];
}

/// '새 대화'로 접어 둔 AI 대화 하나. 세션마다 여러 개를 두고 다시 열 수 있다.
class AiChatThread {
  AiChatThread({required this.id, required this.messages});

  final int id;
  final List<AiChatMessage> messages;

  /// 목록에 보일 이름: 첫 질문의 앞부분.
  String get title {
    final first = messages
        .where((m) => m.role == AiChatRole.user)
        .map((m) => m.content.trim().replaceAll(RegExp(r'\s+'), ' '))
        .where((text) => text.isNotEmpty)
        .firstOrNull;
    if (first == null) return '대화';
    return first.length > 24 ? '${first.substring(0, 24)}…' : first;
  }
}

/// 세션별로 접어 둔 AI 대화 목록. [aiChatMessagesProvider]는 언제나 지금
/// 열려 있는 대화이고, 예약 루틴·세션 목록 표시도 그 대화를 따른다.
class AiChatThreads extends Notifier<List<AiChatThread>> {
  AiChatThreads(this.sessionId);

  final String sessionId;
  static const maxThreads = 8;
  int _nextId = 0;

  @override
  List<AiChatThread> build() => const [];

  /// 지금 대화를 접어 두고 빈 대화로 시작한다. 가장 오래된 것부터 밀려난다.
  void startNew() => _swap(const []);

  /// 접어 둔 대화를 열고, 보던 대화는 접어 둔다.
  void open(int id) {
    final thread = state.where((t) => t.id == id).firstOrNull;
    if (thread == null) return;
    state = [
      for (final t in state)
        if (t.id != id) t,
    ];
    _swap(thread.messages);
  }

  void remove(int id) => state = [
    for (final t in state)
      if (t.id != id) t,
  ];

  void _swap(List<AiChatMessage> next) {
    final current = ref.read(aiChatMessagesProvider(sessionId));
    if (current.isNotEmpty) {
      final threads = [
        ...state,
        AiChatThread(id: _nextId++, messages: current),
      ];
      state = threads.length > maxThreads
          ? threads.sublist(threads.length - maxThreads)
          : threads;
    }
    ref.read(aiChatMessagesProvider(sessionId).notifier).replace(next);
  }
}

final aiChatThreadsProvider =
    NotifierProvider.family<AiChatThreads, List<AiChatThread>, String>(
      AiChatThreads.new,
    );

final aiChatMessagesProvider =
    NotifierProvider.family<AiChatNotifier, List<AiChatMessage>, String>(
      AiChatNotifier.new,
    );

/// 세션 레일에 보여 줄 AI Chat 진행 상태.
enum AiChatActivity {
  /// 요청을 보내고 답변을 기다리는 중.
  thinking,

  /// 사용자가 보지 않는 동안 도착한 답변.
  replied,

  /// 사용자가 보지 않는 동안 실패로 끝난 요청.
  failed,
}

/// 세션별 AI Chat 진행 상태. 패널은 열린 세션 하나만 보여 주므로, 다른 세션의
/// 답변이 도착했는지·생각 중인지는 레일에서 알려 준다. 사용자가 그 세션의
/// AI Chat을 보면 [markSeen]으로 지운다.
class AiChatActivityNotifier extends Notifier<Map<String, AiChatActivity>> {
  @override
  Map<String, AiChatActivity> build() {
    // 닫힌 세션의 표시가 남지 않게 정리한다.
    ref.listen(sessionManagerProvider, (_, sessions) {
      retain({for (final session in sessions) session.id});
    });
    return const {};
  }

  void start(String sessionId) => _set(sessionId, AiChatActivity.thinking);

  /// 전송이 끝났을 때 부른다. [seen]이면 사용자가 이미 보고 있으므로 지운다.
  void finish(String sessionId, {required bool seen, bool failed = false}) {
    if (seen) {
      remove(sessionId);
      return;
    }
    _set(sessionId, failed ? AiChatActivity.failed : AiChatActivity.replied);
  }

  /// 확인하지 않은 답변 표시만 지운다. 생각 중 표시는 유지한다.
  void markSeen(String sessionId) {
    final current = state[sessionId];
    if (current == null || current == AiChatActivity.thinking) return;
    remove(sessionId);
  }

  void remove(String sessionId) {
    if (!state.containsKey(sessionId)) return;
    state = {...state}..remove(sessionId);
  }

  /// 닫힌 세션의 표시를 정리한다.
  void retain(Set<String> sessionIds) {
    if (state.keys.every(sessionIds.contains)) return;
    state = {
      for (final entry in state.entries)
        if (sessionIds.contains(entry.key)) entry.key: entry.value,
    };
  }

  void _set(String sessionId, AiChatActivity activity) {
    if (state[sessionId] == activity) return;
    state = {...state, sessionId: activity};
  }
}

final aiChatActivityProvider =
    NotifierProvider<AiChatActivityNotifier, Map<String, AiChatActivity>>(
      AiChatActivityNotifier.new,
    );

final hostListProvider = FutureProvider<List<Host>>(
  (ref) => ref.watch(hostRepositoryProvider).getAll(),
);

final backgroundKeepAliveProvider = Provider<BackgroundKeepAlive>(
  (ref) => PlatformBackgroundKeepAlive(
    // 포그라운드 서비스 상태를 오류 보고의 커스텀 키로 남긴다.
    onStateChanged: (active) =>
        ref.read(telemetryProvider).setKey('platform_keepalive', active),
  ),
);

/// keepalive 박자 공급원(플랫폼별). 테스트에서 Fake로 치환한다.
final keepalivePulseProvider = Provider<KeepalivePulse>(
  (ref) => createPlatformKeepalivePulse(),
);

final notificationServiceProvider = Provider<NotificationService>(
  (ref) => NotificationService(),
);

final updateCheckerProvider = Provider<UpdateChecker>(
  (ref) => const UpdateChecker(),
);

/// 첫 실행에 플랫폼별 기본 로컬 셸 호스트(PowerShell/WSL/로컬 셸)를 만든다.
final defaultLocalHostSeederProvider = Provider<DefaultLocalHostSeeder>(
  (ref) => DefaultLocalHostSeeder(
    ref.watch(hostRepositoryProvider),
    candidates: defaultLocalHostCandidatesForThisDevice(),
  ),
);

/// 텔레메트리 첫 실행 안내를 이미 보여 줬는지 기억한다.
final telemetryNoticeFlagProvider = Provider<TelemetryNoticeFlag>(
  (ref) => TelemetryNoticeFlag(),
);

/// 건너뛴 버전과 마지막 조회 시각을 기억한다.
final updatePreferencesProvider = Provider<UpdatePreferences>(
  (ref) => UpdatePreferences(),
);

/// 앱이 포그라운드에 보이는지 여부. 작업 완료 알림 조건에 쓰인다(앱이
/// 백그라운드면 활성 세션이라도 알림을 보낸다).
class AppForegroundNotifier extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool foreground) => state = foreground;
}

final appForegroundProvider = NotifierProvider<AppForegroundNotifier, bool>(
  AppForegroundNotifier.new,
);

final sessionManagerProvider =
    NotifierProvider<SessionManager, List<SessionInfo>>(SessionManager.new);

/// 세션별 연결 진단 이벤트(keepalive/끊김/재연결) 로그.
final sessionDiagnosticsProvider =
    NotifierProvider<SessionDiagnostics, Map<String, List<SessionEvent>>>(
      SessionDiagnostics.new,
    );

final sessionRestoreStoreProvider = Provider<SessionRestoreStore>(
  (ref) => SessionRestoreStore(),
);

class SessionGroupController extends Notifier<SessionGroupState> {
  int _counter = 1;

  @override
  SessionGroupState build() => SessionGroupState.initial;

  String createGroup(String name) {
    final fallbackName = '그룹 ${state.groups.length}';
    final id = _nextGroupId();
    state = state.copyWith(
      groups: [
        ...state.groups,
        SessionGroup(id: id, name: SessionGroup.cleanName(name, fallbackName)),
      ],
      activeGroupId: id,
    );
    _persist();
    return id;
  }

  /// [groupId] 그룹의 이름을 바꾼다. 고정 그룹(default/apps)과 없는 그룹은
  /// 무시한다. 빈 이름은 기존 이름을 유지한다.
  void renameGroup(String groupId, String name) {
    final index = state.groups.indexWhere((g) => g.id == groupId);
    if (index < 0) return;
    final group = state.groups[index];
    if (group.isFixed) return;
    final renamed = SessionGroup(
      id: group.id,
      name: SessionGroup.cleanName(name, group.name),
    );
    if (renamed == group) return;
    state = state.copyWith(groups: [...state.groups]..[index] = renamed);
    _persist();
  }

  /// [groupId] 그룹을 삭제한다. 고정 그룹(default/apps)은 삭제하지 않는다.
  /// 소속 세션은 모두 기본 그룹으로 옮긴 뒤 그룹 목록에서 제거한다.
  void deleteGroup(String groupId) {
    SessionGroup? group;
    for (final g in state.groups) {
      if (g.id == groupId) {
        group = g;
        break;
      }
    }
    if (group == null || group.isFixed) return;

    final sessions = ref.read(sessionManagerProvider);
    final sessionManager = ref.read(sessionManagerProvider.notifier);
    for (final session in sessions) {
      if (session.groupId == groupId) {
        sessionManager.moveSessionToGroup(session.id, defaultSessionGroupId);
      }
    }

    state = state.copyWith(
      groups: [
        for (final g in state.groups)
          if (g.id != groupId) g,
      ],
      activeGroupId: state.activeGroupId == groupId
          ? defaultSessionGroupId
          : state.activeGroupId,
    );
    _persist();
  }

  void setActive(String groupId) {
    if (!state.contains(groupId)) return;
    if (state.activeGroupId == groupId) return;
    state = state.copyWith(activeGroupId: groupId);
    _persist();
  }

  void ensureGroup(String groupId, {String? name}) {
    final id = groupId.trim();
    if (id.isEmpty) return;
    if (state.contains(id)) return;
    state = state.copyWith(
      groups: [
        ...state.groups,
        SessionGroup(
          id: id,
          name: SessionGroup.cleanName(name, '그룹 ${state.groups.length}'),
        ),
      ],
    );
    _reserveCounterFor(id);
    _persist();
  }

  void restoreFromSnapshot(SessionRestoreSnapshot snapshot) {
    final groups = normalizeSessionGroups(
      snapshot.groups,
      requiredIds: snapshot.sessions.map((session) => session.groupId),
    );
    for (final group in groups) {
      _reserveCounterFor(group.id);
    }
    state = SessionGroupState(
      groups: groups,
      activeGroupId: groups.any((group) => group.id == snapshot.activeGroupId)
          ? snapshot.activeGroupId
          : defaultSessionGroupId,
    );
  }

  String _nextGroupId() {
    while (state.contains('g$_counter')) {
      _counter++;
    }
    return 'g${_counter++}';
  }

  static final _generatedIdPattern = RegExp(r'^g(\d+)$');

  void _reserveCounterFor(String id) {
    final match = _generatedIdPattern.firstMatch(id);
    if (match == null) return;
    final index = int.tryParse(match.group(1)!);
    if (index == null) return;
    if (_counter <= index) _counter = index + 1;
  }

  void _persist() {
    unawaited(
      ref
          .read(sessionRestoreStoreProvider)
          .saveGroupState(state.groups, state.activeGroupId),
    );
  }
}

final sessionGroupProvider =
    NotifierProvider<SessionGroupController, SessionGroupState>(
      SessionGroupController.new,
    );

class _ActiveSessionIdNotifier extends Notifier<String?> {
  String? _previousId;

  @override
  String? build() => null;

  void set(String? id) {
    if (id != state) {
      _previousId = state;
    }
    state = id;
    unawaited(ref.read(sessionRestoreStoreProvider).saveActiveId(id));
  }

  void switchToPrevious(List<SessionInfo> sessions) {
    if (sessions.length < 2) return;

    final currentId = state;
    final previousId = _previousId;
    if (previousId != null &&
        previousId != currentId &&
        sessions.any((session) => session.id == previousId)) {
      set(previousId);
      return;
    }

    final current = sessions.indexWhere((session) => session.id == currentId);
    final base = current < 0 ? 0 : current;
    final next = (base - 1) % sessions.length;
    final wrapped = next < 0 ? next + sessions.length : next;
    set(sessions[wrapped].id);
  }
}

final activeSessionIdProvider =
    NotifierProvider<_ActiveSessionIdNotifier, String?>(
      _ActiveSessionIdNotifier.new,
    );

/// 활성 세션을 [delta]칸 순환 이동한다. 세션이 2개 미만이면 무시하고,
/// 양 끝에서는 순환한다. 상단 헤더·스와이프 등 여러 진입점이 공유한다.
void cycleActiveSession(WidgetRef ref, int delta) {
  final activeGroupId = ref.read(sessionGroupProvider).activeGroupId;
  final sessions = [
    for (final session in ref.read(sessionManagerProvider))
      if (session.groupId == activeGroupId) session,
  ];
  if (sessions.length < 2) return;
  final activeId = ref.read(activeSessionIdProvider);
  final current = sessions.indexWhere((s) => s.id == activeId);
  final base = current < 0 ? 0 : current;
  final next = (base + delta) % sessions.length;
  final wrapped = next < 0 ? next + sessions.length : next;
  ref.read(activeSessionIdProvider.notifier).set(sessions[wrapped].id);
}

/// 직전에 활성화했던 세션으로 전환한다. 직전 세션이 없거나 닫혔으면
/// 좌측 목록 기준 이전 세션으로 폴백한다.
void switchToPreviousActiveSession(WidgetRef ref) {
  final activeGroupId = ref.read(sessionGroupProvider).activeGroupId;
  final sessions = [
    for (final session in ref.read(sessionManagerProvider))
      if (session.groupId == activeGroupId) session,
  ];
  if (sessions.length < 2) return;
  ref.read(activeSessionIdProvider.notifier).switchToPrevious(sessions);
}

/// 보조 키바 등 터미널 외부에서 활성 터미널에 소프트키보드 포커스를 요청하는
/// 신호. 값이 증가할 때마다 활성 SessionTerminalView가 포커스를 다시 요청한다.
class KeyboardFocusRequestNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void request() => state = state + 1;
}

final keyboardFocusRequestProvider =
    NotifierProvider<KeyboardFocusRequestNotifier, int>(
      KeyboardFocusRequestNotifier.new,
    );

/// 터미널 폰트 크기(줌). 전역 단일 값. 범위 [8, 32], 기본 14, 단계 2.
class FontSizeController extends Notifier<double> {
  static const double minSize = 8.0;
  static const double maxSize = 32.0;
  static const double defaultSize = 14.0;
  static const double step = 2.0;

  @override
  double build() => defaultSize;

  void setSize(double v) => state = v.clamp(minSize, maxSize);
  void zoomIn() => setSize(state + step);
  void zoomOut() => setSize(state - step);
  void reset() => state = defaultSize;
}

final fontSizeProvider = NotifierProvider<FontSizeController, double>(
  FontSizeController.new,
);

/// 모바일 보조 키바(ExtraKeysBar)의 Ctrl sticky 모디파이어.
/// 바의 토글/표시와 터미널 IME 입력 경로(시스템 키보드로 친 문자에 Ctrl 적용)가
/// 같은 상태를 공유하도록 전역으로 둔다. 한 문자에 적용되면 자동 해제된다.
class CtrlStickyController extends Notifier<bool> {
  @override
  bool build() => false;
  void toggle() => state = !state;
  void clear() => state = false;
}

final ctrlStickyProvider = NotifierProvider<CtrlStickyController, bool>(
  CtrlStickyController.new,
);

final appSettingsStoreProvider = Provider<AppSettingsStore>(
  (ref) => AppSettingsStore(),
);

/// 결정되지 않은 텔레메트리 설정을 [locale] 기준 기본값으로 채우고 configured 로
/// 표시한다. 이미 결정된 설정은 그대로 돌려준다.
AppSettings applyTelemetryDefaults(AppSettings settings, Locale? locale) {
  if (settings.telemetry.configured) return settings;
  return settings.copyWith(
    telemetry: TelemetrySettings.defaultsFor(locale).copyWith(configured: true),
  );
}

class AppSettingsController extends Notifier<AppSettings> {
  Future<void>? _loading;

  /// 저장된 설정을 다 읽으면 끝난다(실패해도 끝난다). 그 전의 상태는 기본값이다.
  Future<void> get loaded =>
      _loading?.then((_) {}, onError: (_) {}) ?? Future.value();

  @override
  AppSettings build() {
    _loading ??= _load();
    return AppSettings.defaultSettings;
  }

  Future<void> _load() async {
    // 비동기 대기 사이에 컨테이너가 dispose될 수 있다(앱 종료, 테스트 정리).
    // 그 뒤 ref를 만지면 riverpod이 예외를 던지므로 각 대기 후 확인한다.
    final settingsStore = ref.read(appSettingsStoreProvider);
    final store = ref.read(secureStoreProvider);
    var loaded = await settingsStore.load();
    if (!ref.mounted) return;
    // 손상돼 읽지 못한 파일은 기본값으로 덮어쓰지 않는다(진단 증거 보존).
    final canPersistDefaults = loaded != null || !await settingsStore.exists();
    if (!ref.mounted) return;
    // 비밀값은 키마다 따로 읽는다. 한 키의 읽기 실패가 나머지(예: GitHub
    // 로그인 token)까지 버리게 하면 "매번 다시 로그인" 증상이 되고, 원인도
    // 남지 않는다.
    final token = await _readSecret(store, AiSettings.apiTokenSecretRef);
    final customHeaders = await _readSecret(
      store,
      AiSettings.customHeadersSecretRef,
    );
    final githubCredential = await _readSecret(
      store,
      CloudSyncSettings.githubCredentialSecretRef,
    );
    final githubBase = (loaded ?? AppSettings.defaultSettings).cloudSync.github;
    var github = githubBase.copyWith(
      token: '',
      refreshToken: '',
      tokenExpiresAt: null,
      refreshTokenExpiresAt: null,
    );
    if (githubCredential != null) {
      try {
        final credential = jsonDecode(githubCredential);
        if (credential is Map &&
            credential['issuer'] == githubBase.authorizationKey &&
            credential['token'] is String &&
            credential['refreshToken'] is String) {
          github = githubBase.copyWith(
            token: credential['token'] as String,
            refreshToken: credential['refreshToken'] as String,
            tokenExpiresAt: DateTime.tryParse(
              credential['tokenExpiresAt']?.toString() ?? '',
            ),
            refreshTokenExpiresAt: DateTime.tryParse(
              credential['refreshTokenExpiresAt']?.toString() ?? '',
            ),
          );
        }
      } on FormatException {
        // Unbound legacy tokens and invalid receipts require fresh login.
      }
    }
    final syncEncryptionKey = await _readSecret(
      store,
      CloudSyncSettings.encryptionKeySecretRef,
    );
    if (!ref.mounted) return;
    await _deleteLegacyGitHubSecrets(store);
    if (!ref.mounted) return;
    if (loaded != null ||
        token != null ||
        customHeaders != null ||
        githubCredential != null ||
        syncEncryptionKey != null) {
      final base = loaded ?? AppSettings.defaultSettings;
      loaded = base.copyWith(
        ai: base.ai.copyWith(
          apiToken: token ?? base.ai.apiToken,
          customHeaders: customHeaders ?? base.ai.customHeaders,
        ),
        cloudSync: base.cloudSync.copyWith(
          encryptionKey: syncEncryptionKey ?? base.cloudSync.encryptionKey,
          github: github,
        ),
      );
    }
    if (!ref.mounted) return;
    // 텔레메트리 설정이 아직 결정되지 않았으면(첫 실행, 또는 이 키가 없던
    // 버전에서 올라온 설치) 기기 로케일 기준 기본값(EEA 는 사용 통계 끔)을
    // 한 번 정해 저장한다. 다음 실행부터 main.dart 의 부트스트랩이 같은 값을 읽는다.
    final base = loaded ?? state;
    if (!base.telemetry.configured) {
      loaded = applyTelemetryDefaults(base, PlatformDispatcher.instance.locale);
      if (canPersistDefaults) unawaited(settingsStore.save(loaded));
    }
    if (loaded != null) state = loaded;
    _persistedGitHubIssuer = state.cloudSync.github.authorizationKey;
    _secretsLoaded = true;
  }

  /// issuer에 묶이지 않은 예전 GitHub 토큰은 더 이상 읽지 않으므로 지운다.
  /// 남겨 두면 쓰이지 않는 자격 증명이 보안 저장소에 계속 남는다.
  Future<void> _deleteLegacyGitHubSecrets(SecureStore store) async {
    for (final secretRef in const [
      CloudSyncSettings.githubTokenSecretRef,
      CloudSyncSettings.githubRefreshTokenSecretRef,
    ]) {
      try {
        await store.deleteSecret(secretRef);
      } catch (error, stackTrace) {
        appErrorReporter.report(
          error,
          stackTrace,
          source: 'secure-store',
          context: '예전 비밀값 삭제 실패: $secretRef',
        );
      }
    }
  }

  /// 비밀값 하나를 읽는다. 없거나 비어 있으면 null. 보안 저장소 오류는
  /// 설정을 계속 쓸 수 있게 삼키되 crash.log에 남긴다.
  Future<String?> _readSecret(SecureStore store, String secretRef) async {
    try {
      final value = await store.readSecret(secretRef);
      return value == null || value.isEmpty ? null : value;
    } catch (error, stackTrace) {
      appErrorReporter.report(
        error,
        stackTrace,
        source: 'secure-store',
        context: '비밀값 읽기 실패: $secretRef',
      );
      return null;
    }
  }

  void update(AppSettings settings) {
    _commit(_stampSyncedChange(state, settings));
  }

  /// 동기화 대상 설정이 바뀌면 변경 시각을 남긴다. 기기 사이에서 어느 쪽
  /// 설정이 최신인지 이 값으로 정한다.
  AppSettings _stampSyncedChange(AppSettings previous, AppSettings next) {
    final changed =
        canonicalJson(SyncedSettings.extract(previous)) !=
        canonicalJson(SyncedSettings.extract(next));
    if (!changed) return next;
    return next.copyWith(
      cloudSync: next.cloudSync.copyWith(
        settingsUpdatedAt: DateTime.now().toUtc(),
      ),
    );
  }

  /// 다른 기기에서 받은 설정을 적용한다. 받은 변경 시각을 그대로 둬야
  /// 이 기기가 그 값을 새 변경으로 다시 올리지 않는다.
  void applySyncedSettings(SyncSettingsBlock block) {
    final next = SyncedSettings.applyTo(state, block.values);
    _commit(
      next.copyWith(
        cloudSync: next.cloudSync.copyWith(settingsUpdatedAt: block.updatedAt),
      ),
    );
  }

  void recordSyncCompleted({required String target, required DateTime at}) {
    _commit(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          lastSyncedTarget: target,
          lastSyncedAt: at.toUtc(),
        ),
      ),
    );
  }

  String? _persistedGitHubIssuer;

  /// 저장된 비밀값을 다 읽기 전에는 GitHub 자격 증명을 저장하지 않는다.
  /// 기본값(빈 토큰)이 저장된 로그인 정보를 덮어쓰지 않게 한다.
  bool _secretsLoaded = false;

  void _commit(AppSettings settings) {
    final previousToken = state.ai.apiToken;
    final previousCustomHeaders = state.ai.customHeaders;
    final previousGithubToken = state.cloudSync.github.token;
    final previousGithubRefreshToken = state.cloudSync.github.refreshToken;
    final previousGithubExpiry = state.cloudSync.github.tokenExpiresAt;
    final previousGithubRefreshExpiry =
        state.cloudSync.github.refreshTokenExpiresAt;
    final previousSyncEncryptionKey = state.cloudSync.encryptionKey;
    final previousTelemetry = state.telemetry;
    state = settings;
    unawaited(ref.read(appSettingsStoreProvider).save(settings));
    if (settings.ai.apiToken != previousToken) {
      unawaited(
        _saveSecret(AiSettings.apiTokenSecretRef, settings.ai.apiToken),
      );
    }
    if (settings.ai.customHeaders != previousCustomHeaders) {
      unawaited(
        _saveSecret(
          AiSettings.customHeadersSecretRef,
          settings.ai.customHeaders,
        ),
      );
    }
    if (_secretsLoaded &&
        (settings.cloudSync.github.token != previousGithubToken ||
            settings.cloudSync.github.refreshToken !=
                previousGithubRefreshToken ||
            settings.cloudSync.github.tokenExpiresAt != previousGithubExpiry ||
            settings.cloudSync.github.refreshTokenExpiresAt !=
                previousGithubRefreshExpiry ||
            settings.cloudSync.github.authorizationKey !=
                _persistedGitHubIssuer)) {
      final github = settings.cloudSync.github;
      _persistedGitHubIssuer = github.authorizationKey;
      unawaited(
        _saveSecret(
          CloudSyncSettings.githubCredentialSecretRef,
          jsonEncode({
            'issuer': github.authorizationKey,
            'token': github.token,
            'refreshToken': github.refreshToken,
            'tokenExpiresAt': github.tokenExpiresAt?.toIso8601String(),
            'refreshTokenExpiresAt': github.refreshTokenExpiresAt
                ?.toIso8601String(),
          }),
        ),
      );
    }
    if (settings.cloudSync.encryptionKey != previousSyncEncryptionKey) {
      unawaited(
        _saveSecret(
          CloudSyncSettings.encryptionKeySecretRef,
          settings.cloudSync.encryptionKey,
        ),
      );
    }
    if (settings.telemetry != previousTelemetry) {
      unawaited(ref.read(telemetryProvider).applySettings(settings.telemetry));
    }
  }

  Future<void> _saveSecret(String secretRef, String value) async {
    try {
      final store = ref.read(secureStoreProvider);
      if (value.trim().isEmpty) {
        await store.deleteSecret(secretRef);
      } else {
        await store.writeSecret(secretRef, value);
      }
    } catch (error, stackTrace) {
      // 저장 실패는 런타임 설정에 영향이 없지만, 다음 실행에서 값이 사라지는
      // 원인이므로 기록은 남긴다.
      appErrorReporter.report(
        error,
        stackTrace,
        source: 'secure-store',
        context: '비밀값 저장 실패: $secretRef',
      );
    }
  }

  void reset() => update(AppSettings.defaultSettings);

  void setTerminalTheme(TerminalThemePreset theme) {
    update(state.copyWith(terminalTheme: theme));
  }

  void setTerminalFontFamily(String fontFamily) {
    update(state.copyWith(terminalFontFamily: fontFamily));
  }

  void setTerminalFontSize(double fontSize) {
    update(state.copyWith(terminalFontSize: fontSize));
  }

  void setTerminalLineHeight(double lineHeight) {
    update(state.copyWith(terminalLineHeight: lineHeight));
  }

  void setTerminalScrollbackLines(int lines) {
    update(state.copyWith(terminalScrollbackLines: lines));
  }

  void setCopyOnSelection(bool enabled) {
    update(state.copyWith(copyOnSelection: enabled));
  }

  void setRightClickPaste(bool enabled) {
    update(state.copyWith(rightClickPaste: enabled));
  }

  void setConfirmMultilinePaste(bool enabled) {
    update(state.copyWith(confirmMultilinePaste: enabled));
  }

  void setCtrlCBehavior(CtrlCBehavior behavior) {
    update(state.copyWith(ctrlCBehavior: behavior));
  }

  void setExtraKeysBarItems(List<String> items) {
    update(state.copyWith(extraKeysBarItems: List.unmodifiable(items)));
  }

  void setTerminalHeaderItems(List<String> items) {
    update(state.copyWith(terminalHeaderItems: List.unmodifiable(items)));
  }

  void setTerminalInputBindings(TerminalInputBindings bindings) {
    update(state.copyWith(inputBindings: bindings));
  }

  void setShortcutBinding(String action, List<String> bindings) {
    final next = <String, List<String>>{
      ...state.shortcutBindings,
      action: List<String>.unmodifiable(bindings),
    };
    update(
      state.copyWith(
        shortcutBindings: Map<String, List<String>>.unmodifiable(next),
      ),
    );
  }

  void setNotificationsEnabled(bool enabled) {
    update(
      state.copyWith(
        notifications: state.notifications.copyWith(enabled: enabled),
      ),
    );
  }

  void setTaskCompleteNotificationsEnabled(bool enabled) {
    update(
      state.copyWith(
        notifications: state.notifications.copyWith(
          taskCompleteEnabled: enabled,
        ),
      ),
    );
  }

  void setAgentAttentionNotificationsEnabled(bool enabled) {
    update(
      state.copyWith(
        notifications: state.notifications.copyWith(
          agentAttentionEnabled: enabled,
        ),
      ),
    );
  }

  void setLeftPanelWidth(double width) {
    update(state.copyWith(leftPanelWidth: width));
  }

  void setRightPanelWidth(double width) {
    update(state.copyWith(rightPanelWidth: width));
  }

  void setRightPanelToolHidden(RightPanelTool tool, bool hidden) {
    final next = {...state.hiddenRightPanelTools};
    if (hidden) {
      next.add(tool.name);
    } else {
      next.remove(tool.name);
    }
    update(state.copyWith(hiddenRightPanelTools: next));
  }

  void setSnippetGistId(String gistId) {
    update(state.copyWith(snippetGistId: gistId));
  }

  void setRightPanelToolOrder(List<String> order) {
    update(state.copyWith(rightPanelToolOrder: List.unmodifiable(order)));
  }

  void rememberAgentLaunch({
    required String cliName,
    required List<String> arguments,
    required bool isolateByDefault,
  }) {
    update(
      state.copyWith(
        agentLaunch: state.agentLaunch
            .withArguments(cliName, arguments)
            .copyWith(isolateByDefault: isolateByDefault),
      ),
    );
  }

  void rememberAgentLaunchModel(String model) {
    update(
      state.copyWith(agentLaunch: state.agentLaunch.withRecentModel(model)),
    );
  }

  void saveAgentLaunchProfile(AgentLaunchProfile profile) {
    update(state.copyWith(agentLaunch: state.agentLaunch.withProfile(profile)));
  }

  void removeAgentLaunchProfile(String id) {
    update(state.copyWith(agentLaunch: state.agentLaunch.withoutProfile(id)));
  }

  void saveAgentRunProfile(AgentRunProfile profile) {
    update(
      state.copyWith(agentLaunch: state.agentLaunch.withRunProfile(profile)),
    );
  }

  void removeAgentRunProfile(String id) {
    update(
      state.copyWith(agentLaunch: state.agentLaunch.withoutRunProfile(id)),
    );
  }

  void setXServerAutoStart(bool enabled) {
    update(state.copyWith(xServer: state.xServer.copyWith(autoStart: enabled)));
  }

  void setXServerExecutablePath(String path) {
    update(
      state.copyWith(xServer: state.xServer.copyWith(executablePath: path)),
    );
  }

  void setXServerDisplayNumber(int displayNumber) {
    update(
      state.copyWith(
        xServer: state.xServer.copyWith(displayNumber: displayNumber),
      ),
    );
  }

  void setXServerExtraArgs(String args) {
    update(state.copyWith(xServer: state.xServer.copyWith(extraArgs: args)));
  }

  void setCloudSyncProvider(CloudSyncProviderType provider) {
    update(
      state.copyWith(cloudSync: state.cloudSync.copyWith(provider: provider)),
    );
  }

  void setCloudSyncEnabled(bool enabled) {
    update(
      state.copyWith(cloudSync: state.cloudSync.copyWith(enabled: enabled)),
    );
  }

  void setCloudSyncEncryptionKey(String key) {
    update(
      state.copyWith(cloudSync: state.cloudSync.copyWith(encryptionKey: key)),
    );
  }

  void setGitHubSyncServerUrl(String serverUrl) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(serverUrl: serverUrl),
        ),
      ),
    );
  }

  void setGitHubSyncHostType(GitHubSyncHostType hostType) {
    final current = state.cloudSync.github;
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: current.copyWith(
            hostType: hostType,
            serverUrl: hostType == GitHubSyncHostType.githubDotCom
                ? GitHubSyncSettings.githubComServerUrl
                : current.serverUrl == GitHubSyncSettings.githubComServerUrl
                ? ''
                : current.serverUrl,
            appClientId: hostType == GitHubSyncHostType.githubDotCom
                ? ''
                : current.appClientId,
          ),
        ),
      ),
    );
  }

  void setGitHubSyncAppClientId(String appClientId) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(appClientId: appClientId),
        ),
      ),
    );
  }

  void setGitHubSyncOwner(String owner) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(owner: owner),
        ),
      ),
    );
  }

  void setGitHubSyncRepo(String repo) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(repo: repo),
        ),
      ),
    );
  }

  void setGitHubSyncBranch(String branch) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(branch: branch),
        ),
      ),
    );
  }

  void setGitHubSyncPath(String path) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(path: path),
        ),
      ),
    );
  }

  /// 직접 입력한 token. 로그인으로 받은 token이 아니므로 갱신 정보를 버린다.
  /// 남겨 두면 만료 시각에 갱신이 직접 입력한 token을 앱 token으로 덮어쓴다.
  void setGitHubSyncToken(String token) {
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(
            token: token,
            refreshToken: '',
            tokenExpiresAt: null,
            refreshTokenExpiresAt: null,
          ),
        ),
      ),
    );
  }

  bool setGitHubSyncAuthorization(
    GitHubAppAuthorization authorization, {
    GitHubSyncSettings? expected,
  }) {
    if (expected != null &&
        !state.cloudSync.github.sameAuthorization(expected)) {
      return false;
    }
    update(
      state.copyWith(
        cloudSync: state.cloudSync.copyWith(
          github: state.cloudSync.github.copyWith(
            token: authorization.accessToken,
            refreshToken: authorization.refreshToken ?? '',
            tokenExpiresAt: authorization.expiresAt,
            refreshTokenExpiresAt: authorization.refreshTokenExpiresAt,
          ),
        ),
      ),
    );
    return true;
  }

  void setAiProvider(AiProviderType provider) {
    update(state.copyWith(ai: state.ai.withProviderDefaults(provider)));
  }

  void setAiBaseUrl(String baseUrl) {
    update(state.copyWith(ai: state.ai.copyWith(baseUrl: baseUrl)));
  }

  void setAiModel(String model) {
    update(state.copyWith(ai: state.ai.copyWith(model: model)));
  }

  void setAiApiToken(String token) {
    update(state.copyWith(ai: state.ai.copyWith(apiToken: token)));
  }

  void setAiCustomHeaders(String headers) {
    update(
      state.copyWith(
        ai: state.ai.copyWith(
          customHeaders: normalizeCustomHeadersInput(headers),
        ),
      ),
    );
  }

  void setAiHttpProxy(String proxy) {
    update(state.copyWith(ai: state.ai.copyWith(httpProxy: proxy)));
  }

  void setAiHttpsProxy(String proxy) {
    update(state.copyWith(ai: state.ai.copyWith(httpsProxy: proxy)));
  }

  void setAiCustomPrompt(String prompt) {
    update(state.copyWith(ai: state.ai.copyWith(customPrompt: prompt)));
  }

  void setAiAutoReplySuggestions(bool enabled) {
    update(
      state.copyWith(ai: state.ai.copyWith(autoReplySuggestions: enabled)),
    );
  }

  void setAiMaxContextLines(int lines) {
    update(state.copyWith(ai: state.ai.copyWith(maxContextLines: lines)));
  }

  void setAiMaxLogContextLines(int lines) {
    update(state.copyWith(ai: state.ai.copyWith(maxLogContextLines: lines)));
  }

  void setAiChatFontFamily(String fontFamily) {
    update(state.copyWith(ai: state.ai.copyWith(chatFontFamily: fontFamily)));
  }

  void setAiChatFontSize(double fontSize) {
    update(state.copyWith(ai: state.ai.copyWith(chatFontSize: fontSize)));
  }
}

final appSettingsProvider =
    NotifierProvider<AppSettingsController, AppSettings>(
      AppSettingsController.new,
    );

enum RightPanelTool {
  paneLayout,
  snippets,
  sessionInfo,
  aiChat,
  agentChat,
  memo,
  claudeSettings,
  codexSettings,
  opencodeSettings,
  community,
  logs,
}

/// [RightPanelState.copyWith]에서 "값을 바꾸지 않음"과 "null로 지움"을
/// 구분하기 위한 센티널.
const Object _unchangedRightPanel = Object();

class RightPanelState {
  const RightPanelState({
    required this.open,
    required this.tool,
    this.customAppId,
    this.customAppEditing = false,
  });

  final bool open;
  final RightPanelTool tool;

  /// 우측 패널이 항목 하나를 지목할 때 쓰는 대상 id. null이면 도구의 기본
  /// 화면을 뜻한다.
  final String? customAppId;

  /// 대상 id를 편집 모드로 열었는지 여부.
  final bool customAppEditing;

  static const closed = RightPanelState(
    open: false,
    tool: RightPanelTool.aiChat,
  );

  RightPanelState copyWith({
    bool? open,
    RightPanelTool? tool,
    Object? customAppId = _unchangedRightPanel,
    bool? customAppEditing,
  }) => RightPanelState(
    open: open ?? this.open,
    tool: tool ?? this.tool,
    customAppId: identical(customAppId, _unchangedRightPanel)
        ? this.customAppId
        : customAppId as String?,
    customAppEditing: customAppEditing ?? this.customAppEditing,
  );
}

/// 우측 패널 열림 상태. 데스크톱은 도구 스트립, 모바일은 endDrawer에서 같은 모드를 쓴다.
class RightPanelController extends Notifier<RightPanelState> {
  @override
  RightPanelState build() => RightPanelState.closed;

  void toggle(RightPanelTool tool) {
    if (state.open &&
        state.tool == tool &&
        state.customAppId == null &&
        !state.customAppEditing) {
      state = state.copyWith(open: false);
      return;
    }
    state = RightPanelState(open: true, tool: tool);
  }

  void open(RightPanelTool tool) {
    state = RightPanelState(open: true, tool: tool);
  }

  void close() => state = state.copyWith(open: false);
}

final rightPanelProvider =
    NotifierProvider<RightPanelController, RightPanelState>(
      RightPanelController.new,
    );

/// 데스크톱 우측 패널을 최대화했는지. 패널을 닫으면 이전 크기로 돌아간다.
class RightPanelMaximizedController extends Notifier<bool> {
  @override
  bool build() {
    ref.listen(rightPanelProvider.select((panel) => panel.open), (_, open) {
      if (!open) state = false;
    });
    return false;
  }

  void toggle() => state ? restore() : state = true;

  /// 이전 크기로 돌아가면 가려져 있던 터미널에 키보드 초점을 돌려준다.
  void restore() {
    if (!state) return;
    state = false;
    ref.read(keyboardFocusRequestProvider.notifier).request();
  }
}

final rightPanelMaximizedProvider =
    NotifierProvider<RightPanelMaximizedController, bool>(
      RightPanelMaximizedController.new,
    );

class LeftPanelController extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;
  void expand() => state = false;
  void collapse() => state = true;
}

final leftPanelCollapsedProvider = NotifierProvider<LeftPanelController, bool>(
  LeftPanelController.new,
);

final snippetRepositoryProvider = Provider<SnippetRepository>(
  (ref) => SnippetRepository(ref.watch(appDatabaseProvider)),
);

final memoRepositoryProvider = Provider<MemoRepository>(
  (ref) => MemoRepository(ref.watch(appDatabaseProvider)),
);

final sessionLogRepositoryProvider = Provider<SessionLogRepository>(
  (ref) => SessionLogRepository(ref.watch(appDatabaseProvider)),
);

final sessionLogListProvider = FutureProvider<List<SessionLog>>(
  (ref) => ref.watch(sessionLogRepositoryProvider).getAll(),
);

final snippetListProvider = FutureProvider<List<Snippet>>(
  (ref) => ref.watch(snippetRepositoryProvider).getAll(),
);

final agentLabsEnabledProvider = Provider<bool>(
  (ref) => ref.watch(buildFeaturesProvider).aiChat,
);
