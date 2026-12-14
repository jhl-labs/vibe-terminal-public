import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../app/error_reporter.dart' show appErrorReporter;
import '../agent/agent_launcher.dart';
import '../agent/agent_semantic_event.dart';
import '../agent/autopilot/autopilot_controller.dart';
import '../agent/agent_native_session.dart';
import '../agent/workspace_operation_coordinator.dart';
import '../agent/agent_conflict.dart';
import '../agent/agent_delivery.dart';
import '../agent/agent_delivery_runtime.dart';
import '../agent/agent_integration.dart';
import '../agent/agent_workspace_files.dart';
import '../agent/agent_source_control.dart';
import '../agent/agent_workspace_test.dart';
import '../agent/agent_workspace_test_runtime.dart';
import '../agent/agent_workspace_test_store.dart';
import '../agent/agent_workspace_run.dart';
import '../agent/agent_workspace_run_runtime.dart';
import '../agent/agent_workspace_run_store.dart';
import '../agent/agent_worktree.dart';
import '../agent/agent_worktree_runtime.dart';
import '../core/result.dart';
import '../data/models/host.dart';
import '../data/repositories/session_log_repository.dart';
import '../local/local_shell_paths.dart';
import '../local/local_working_directory.dart';
import '../local/managed_process.dart';
import '../local/daemon/client.dart';
import '../local/daemon/autostart.dart';
import '../kubernetes/kubernetes_exec_relay.dart';
import '../security/host_key_store.dart';
import '../ssh/managed_ssh_command.dart';
import '../ssh/jump_chain.dart';
import '../ssh/ssh_service.dart';
import '../ssh/remote_session_identity.dart';
import '../ssh/remote_session_catalog.dart';
import '../ssh/remote_working_directory.dart';
import '../ssh/remote_terminal_launcher.dart';
import '../state/providers.dart';
import '../telemetry/telemetry.dart';
import '../terminal/logging_terminal_session_handle.dart';
import '../terminal/terminal_engine.dart';
import '../terminal/terminal_session_handle.dart';
import 'local_session_state_tracker.dart';
import 'remote_session_cleanup_store.dart';
import 'session_recovery.dart';
import 'session_times.dart';
import 'session.dart';
import '../settings/app_settings.dart';
import '../settings/terminal_preferences.dart';
import 'session_activity.dart';
import 'connection_guards.dart';
import 'session_attention.dart';
import 'session_diagnostics.dart';
import 'session_group.dart';
import 'session_persona.dart';
import 'session_restore_store.dart';
import 'session_tab_group_controller.dart';
import 'session_tab_layout.dart';
import '../ssh/remote_server_info.dart';

enum RemoteSessionActivationKind { switchedToExistingTab, openedNewTab }

/// 탭을 닫을 때 서버의 작업 이어가기(tmux) 세션을 어떻게 볼지.
enum SessionCloseIntent {
  /// 사용자가 "탭만 닫기"로 작업을 서버에 남기고 내려놓았다.
  detachRemoteWork,

  /// 사용자가 "작업 종료"로 서버 작업까지 끝냈다(끊긴 상태면 종료를 예약).
  terminateRemoteWork,

  /// 사용자의 선택이 아니다: 재시도로 곧 다시 열거나, 원격 프로세스가 스스로
  /// 끝났거나, 준비에 실패한 탭을 치운다. 아무것도 기록하지 않는다.
  discardTab,
}

/// "작업 종료"의 결과.
enum RemoteWorkTermination {
  /// 서버의 작업을 끝냈다.
  terminated,

  /// 다른 기기가 아직 이 작업을 보고 있어 서버의 작업은 남기고 탭만 닫았다.
  keptForOtherDevice,

  /// 지금은 끝내지 못해(끊김, 명령 실패) 다음 연결 때 정리하도록 예약했다.
  queued,

  /// 예약 저장까지 실패했다. 서버에 작업이 남으며 보관함에서 직접 끝내야 한다.
  failed,
}

class RemoteSessionActivation {
  const RemoteSessionActivation({required this.sessionId, required this.kind});

  final String sessionId;
  final RemoteSessionActivationKind kind;
}

/// 다중 SSH 세션 풀을 관리하는 Notifier.
class SessionManager extends Notifier<List<SessionInfo>> {
  final _workspaceOperations = WorkspaceOperationCoordinator();

  @override
  List<SessionInfo> build() {
    _agentWorktreeInitialization = ref
        .read(agentWorktreeStoreProvider)
        .markPreviousRunStranded();
    ref.listen(appSettingsProvider, (_, next) => _applyTerminalDefaults(next));
    ref.onDispose(() {
      _persistTimer?.cancel();
      for (final timer in _reconnectTimers.values) {
        timer.cancel();
      }
      for (final engine in _engines.values) {
        engine.dispose();
      }
      for (final run in _runningWorkspaceRuns.values) {
        run.stopRequested = true;
        run.persistTimer?.cancel();
        unawaited(run.handle.stop());
      }
      _runningWorkspaceRuns.clear();
      _engines.clear();
    });
    return const [];
  }

  int _counter = 0;
  String _genId() => 's${_counter++}';

  /// 세션 목록이 바뀔 때마다 멤버가 없어진 탭 그룹을 지운다. 세션을 닫거나
  /// 다른 작업공간·그룹 밖으로 옮기는 모든 경로가 이 setter를 거치므로, 목록을
  /// 그리는 위젯이 없어도 "빈 탭 그룹은 없다"는 불변식이 모델에서 지켜진다.
  ///
  /// 탭 그룹 컨트롤러가 이 provider를 구독하면 Riverpod 순환 의존이 되므로
  /// (docs/session-tab-groups.md) 세션 쪽에서 컨트롤러를 부른다.
  @override
  set state(List<SessionInfo> value) {
    super.state = value;
    _removeEmptyTabGroups();
  }

  /// 재시도처럼 세션을 닫았다가 곧 같은 그룹으로 다시 여는 동안 비어도
  /// 지우지 않을 탭 그룹 id와 그 예약 수.
  final Map<String, int> _reservedTabGroups = {};

  void _removeEmptyTabGroups() {
    if (!ref.mounted) return;
    ref
        .read(sessionTabGroupProvider.notifier)
        .removeEmptyGroups(state, keep: _reservedTabGroups.keys);
  }

  /// [tabGroupId]를 [action]이 끝날 때까지 빈 그룹 정리에서 제외한다.
  Future<T> _holdTabGroup<T>(
    String? tabGroupId,
    Future<T> Function() action,
  ) async {
    if (tabGroupId == null) return action();
    _reservedTabGroups.update(tabGroupId, (n) => n + 1, ifAbsent: () => 1);
    try {
      return await action();
    } finally {
      final left = _reservedTabGroups[tabGroupId]! - 1;
      if (left == 0) {
        _reservedTabGroups.remove(tabGroupId);
      } else {
        _reservedTabGroups[tabGroupId] = left;
      }
      _removeEmptyTabGroups();
    }
  }

  /// [tabGroupId]가 [workspaceGroupId] 작업공간에 지금 있는 탭 그룹이면
  /// 그대로, 아니면(그 사이 해제·삭제됨) null.
  String? _liveTabGroupId(String? tabGroupId, String workspaceGroupId) {
    if (tabGroupId == null) return null;
    final group = ref.read(sessionTabGroupProvider).byId(tabGroupId);
    return group?.workspaceGroupId == workspaceGroupId ? tabGroupId : null;
  }

  final Random _secureRandom = Random.secure();
  final Set<String> _newLocalSessions = {};
  final Map<String, String> _nativeSessionReferences = {};
  final Map<String, TerminalEngine> _engines = {};
  final Set<String> _runningWorkspaceTests = {};
  final Set<String> _runningWorkspaceDeliveries = {};
  final Map<String, _ManagedAgentWorkspaceRun> _runningWorkspaceRuns = {};

  String _randomHex(int byteCount) => List.generate(
    byteCount,
    (_) => _secureRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<String> _newRemoteSessionId() async {
    final ownerId = await ref
        .read(remoteSessionIdentityStoreProvider)
        .readOrCreate();
    return RemoteSessionIdentity.compose(
      ownerId: ownerId,
      sessionId: _randomHex(16),
    );
  }

  Future<void>? _restoreFuture;
  bool _restoreCompleted = false;

  /// 앱 시작 복원([restoreSavedSessions])으로 만든 세션 id. 복원되지 않은 이전
  /// 세션의 id를 새 세션이 다시 받을 수 있으므로, 세션별로 저장해 둔 부가 설정을
  /// 되살릴 때 "정말 복원된 세션인지" 확인하는 데 쓴다.
  final Set<String> _restoredSessionIds = {};

  /// 데몬에 다시 붙을 로컬 세션의 복원 항목. 첫 연결에서 데몬이 셸을 새로
  /// 만들었으면(재부팅 등) 이 항목으로 지난 작업을 되살린다.
  final Map<String, RestoredSessionEntry> _localRecoveryCandidates = {};

  bool wasRestoredSession(String id) => _restoredSessionIds.contains(id);
  Future<void>? _agentWorktreeInitialization;

  /// pingActiveSessions 재진입 방지 플래그.
  bool _pinging = false;

  /// keepalive 응답 대기 시간. 부하가 높은 서버는 수 초씩 늦게 답하기도 하므로
  /// 짧게 잡으면 살아 있는 연결을 끊고 재연결 폭주를 만든다.
  static const _pingTimeout = Duration(seconds: 15);

  /// 연속 무응답이 이 횟수에 이를 때만 끊김으로 본다.
  final _pingMisses = KeepaliveMissTracker(threshold: 2);

  /// 같은 호스트로 동시에 진행하는 자동 재연결 수 상한. 서버가 흔들릴 때 세션
  /// 수십 개가 한꺼번에 접속하면 sshd의 MaxStartups를 넘겨 서로를 막는다.
  static const _maxConcurrentReconnectsPerHost = 4;
  final Map<String, ConnectGate> _reconnectGates = {};

  /// 자동 재연결 백오프(초). 인덱스 = 시도 횟수. 마지막 값을 상한으로 사용.
  static const _reconnectBackoff = [1, 2, 4, 8, 16, 30];

  /// 자동 재연결 시도 상한. 이 횟수를 넘으면 포기하고, 사용자가 직접
  /// 재연결하도록 둔다. 상한이 없으면 살아나지 않는 호스트에 30초마다 영원히
  /// 접속을 시도해 모바일에서 배터리와 라디오를 계속 깨운다.
  static const _maxReconnectAttempts = 12;

  /// 세션별 예약된 재연결 타이머.
  final Map<String, Timer> _reconnectTimers = {};

  Timer? _persistTimer;

  /// 출력만 바뀐 경우 복원 스냅샷 저장을 이만큼 모아서 한다. 저장은 세션 화면을
  /// 읽어 직렬화하므로(세션 30개, CPU 1코어에서 약 50ms) 출력마다 곧바로
  /// 예약하면 세션이 많을 때 타이핑을 막는다. 화면 텍스트는 데몬 없이 연 로컬
  /// 셸의 복원에만 쓰이고, 앱이 내려갈 때는 즉시 저장하므로 늦어도 괜찮다.
  static const _outputPersistDelay = Duration(seconds: 15);

  /// 복원용 화면 텍스트 캐시. 마지막 저장 뒤 출력이 없던 세션은 화면을 다시
  /// 읽지 않는다.
  final Map<String, String?> _restoreTextCache = {};
  final Set<String> _restoreTextDirty = {};

  /// 세션별 연속 재연결 시도 횟수(성공 시 0으로 리셋).
  final Map<String, int> _reconnectAttempts = {};

  /// 명시적으로 닫힌 세션 id와 그 의도. 여기 있는 세션은 자동 재연결하지
  /// 않고, 연결 준비 중에 닫혔다면 의도에 따라 tmux 작업을 끝낼지 정한다.
  /// 세션 id는 uuid라 다시 쓰이지 않으므로 앱 실행 동안 지우지 않는다.
  final Map<String, SessionCloseIntent> _closedWith = {};

  /// 이번 실행에서 새 원격 작업 id를 만들었지만 아직 서버에 붙지 못한 세션 id.
  /// 재시도 때 "있어야 할 작업"인지 가른다. 첫 연결부터 실패한 새 탭은 서버에
  /// 작업이 없으므로 재시도가 재생성으로 표시되면 안 된다. 복원·보관함처럼 id를 받아 연 탭은 여기 없으므로 기본대로 "있어야 할
  /// 작업"이다(앱 재시작 뒤에도 그렇다).
  final Set<String> _freshRemoteWork = {};

  /// 세션별 SSH 핸들. SFTP 등 같은 연결 위의 추가 채널에 클라이언트를 제공한다.
  final Map<String, SshSessionHandle> _sshHandles = {};

  /// 세션이 이번 연결에서 이미 실행 중이던 원격 작업(tmux)에 다시 붙었는지.
  /// 커스텀 앱이 실행 명령을 중복 전송하지 않기 위해 본다.
  bool sessionResumedRemoteWork(String id) =>
      _sshHandles[id]?.resumedPersistentSession ?? false;

  /// 세션별 복원 메타데이터 추적기.
  final Map<String, LocalSessionStateTracker> _sessionStates = {};

  /// 로컬 셸 프로세스 ID. 복제처럼 정확한 현재 경로가 필요할 때 OS에 묻는다.
  final Map<String, int> _localShellPids = {};

  /// 세션별 현재 로그 id.
  final Map<String, String> _sessionLogIds = {};

  /// 활성 SFTP 등에서 쓸 수 있도록 세션의 SSHClient를 노출한다.
  /// 연결되어 있지 않거나 로컬 셸이면 null.
  SSHClient? sshClientFor(String id) => _sshHandles[id]?.client;

  final _agentHookDiagnostics = <String, String>{};
  String agentIntegrationDiagnostic(String workspaceId) {
    for (final session in state) {
      if (session.agentWorkspace?.workspaceId != workspaceId) continue;
      final received = _agentHookDiagnostics[session.id];
      if (received != null) return '실제 이벤트 수신: $received';
    }
    return '현재 앱 연결에서 수신한 이벤트가 없습니다. CLI를 다시 시작하고 /hooks 신뢰 또는 플러그인 로딩을 확인하세요.';
  }

  TerminalEngine _newEngine(String id, int scrollbackLines) {
    // 스크롤백은 터미널 생성 시점에 정해진다. 설정을 바꾸면 이후에 여는
    // 세션부터 적용된다(설정 화면에 그렇게 안내한다).
    final engine = TerminalEngine(maxLines: scrollbackLines);
    _engines[id] = engine;
    // 서버 출력 활동을 busy/idle 추적기로 전달한다.
    engine.onOutputActivity = () {
      ref
          .read(sessionActivityProvider.notifier)
          .markActivity(
            id,
            readScreen: () =>
                engine.recentPlainText(maxLines: engine.terminal.viewHeight),
          );
      _restoreTextDirty.add(id);
      _schedulePersistAfterOutput();
    };
    // Claude Code 등은 제목에 자기 이름·대화 요약을 쓴다. 화면 문구가 스크롤로
    // 사라져도 Agent 세션임을 알 수 있고, 셸이 제목을 되찾으면 종료로 본다.
    engine.onTitleChange = (title) {
      ref.read(sessionAttentionProvider.notifier).markTitle(id, title);
    };
    engine.onSidebandMessage = (message) {
      if (message.channel != AgentSemanticEvent.sidebandChannel) return;
      final event = AgentSemanticEvent.tryParseSideband(message.payload);
      if (event == null) return;
      final session = _sessionById(id);
      final expectedProvider = session?.agentWorkspace?.cli.name;
      // 일반 셸과 다른 Agent 종류가 만든 marker는 상태 신호로 받아들이지 않는다.
      if (expectedProvider == null || event.provider != expectedProvider) {
        return;
      }
      _agentHookDiagnostics[id] =
          '${DateTime.now().toIso8601String()} · ${event.provider} · ${event.name}';
      final workspaceId = session?.agentWorkspace?.workspaceId;
      final nativeId = event.providerSessionId;
      if (workspaceId != null &&
          nativeId != null &&
          isValidNativeAgentSessionId(nativeId) &&
          _nativeSessionReferences[id] != '${event.provider}:$nativeId') {
        unawaited(
          ref
              .read(agentWorktreeStoreProvider)
              .recordNativeSession(
                workspaceId,
                id,
                event.provider,
                nativeId,
                localSessionId: session?.localSessionId,
              )
              .then((_) {
                if (ref.mounted && _sessionById(id) != null) {
                  _nativeSessionReferences[id] = '${event.provider}:$nativeId';
                  ref
                      .read(sessionAttentionProvider.notifier)
                      .clearExternalBlock(id, 'native-session-storage');
                }
              })
              .catchError((Object error) {
                // 저장 실패는 세션의 화면 출력을 중단하지 않는다. 상태에서 재시도를 안내한다.
                if (ref.mounted) {
                  ref
                      .read(sessionAttentionProvider.notifier)
                      .markExternalBlocked(
                        id,
                        source: 'native-session-storage',
                        message: '대화 복구 정보 저장 실패: $error',
                        agentHint: event.provider,
                      );
                }
              }),
        );
      }
      final userIsWatching =
          ref.read(appForegroundProvider) &&
          ref.read(activeSessionIdProvider) == id;
      ref
          .read(sessionAttentionProvider.notifier)
          .applySemanticEvent(id, event, userIsWatching: userIsWatching);
    };
    return engine;
  }

  SessionInfo _newSessionInfo(
    String id,
    Host host, {
    String? title,
    SessionPersona? persona,
    String? authorizationId,
    RestoredSessionContext? restoredContext,
    String groupId = defaultSessionGroupId,
    String? tabGroupId,
    String? remoteSessionId,
    String? localSessionId,
    AgentWorkspaceContext? agentWorkspace,
    String? appId,
    TerminalPreferences? terminalPreferences,
    TerminalPreferences? terminalDefaults,
  }) {
    final global = ref.read(appSettingsProvider);
    final defaults = host.terminalPreferences.resolved(global);
    // 복원 세션은 저장 당시 기본값([terminalDefaults])을 함께 받는다. 그 뒤
    // 바뀐 전역·호스트 기본값을, 세션에서 따로 바꾸지 않은 항목에 반영한다.
    final saved = terminalDefaults?.resolved(global) ?? defaults;
    final preferences = (terminalPreferences ?? saved)
        .resolved(saved.applyTo(global))
        .rebase(from: saved, to: defaults);
    return SessionInfo(
      id: id,
      authorizationId: authorizationId,
      host: host,
      engine: _newEngine(id, preferences.scrollbackLines!),
      terminalPreferences: preferences,
      terminalDefaults: defaults,
      title: _cleanTitle(title),
      persona: persona,
      restoredContext: restoredContext,
      groupId: groupId,
      tabGroupId: tabGroupId,
      remoteSessionId: host.keepsRemoteSession ? remoteSessionId : null,
      localSessionId: localSessionId,
      agentWorkspace: agentWorkspace,
      appId: appId,
    );
  }

  /// 새 세션을 열고 연결을 시도한다. 생성한 sessionId를 반환한다.
  /// [insertionIndex]를 지정하면 연결 시작부터 해당 목록 위치에 표시한다.
  /// [insertAfterId]를 지정하면 그 세션 바로 다음에 표시한다. 그 세션이 없으면
  /// [insertAfterAnyOf] 중 아직 있는 마지막 세션 다음, 그것도 없으면
  /// [insertBeforeAnyOf] 중 아직 있는 첫 세션 앞, 모두 없으면 [insertionIndex]
  /// (없으면 맨 끝)에 표시한다.
  /// 위치는 추가하는 시점에 다시 찾으므로 그 사이 탭이 열리거나 닫혀도
  /// 어긋나지 않는다.
  /// [tabGroupId]를 지정하면 그 탭 그룹 멤버로 연다(그 사이 그룹이 없어졌으면
  /// 그룹 없음). 그 그룹이 접혀 있으면 펼친다. 어느 경우든 같은 탭 그룹
  /// 멤버는 목록에서 이어지게 정리한다.
  Future<String> openSession(
    Host host, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
    KeyboardInteractivePrompt? onKeyboardInteractive,
    ValueChanged<String>? onCreated,
    String? title,
    String groupId = defaultSessionGroupId,
    String? remoteSessionId,
    String? localSessionId,
    bool persistentLocal = true,
    AgentWorkspaceContext? agentWorkspace,
    String? appId,
    int? insertionIndex,
    String? insertAfterId,
    List<String> insertAfterAnyOf = const [],
    List<String> insertBeforeAnyOf = const [],
    String? tabGroupId,
    bool? expectRemoteSession,
  }) async {
    // 세션 복제처럼 이전 Host 객체를 재사용해도 최신 호스트 기본값을 적용한다.
    final storedHost = await ref.read(hostRepositoryProvider).getById(host.id);
    if (storedHost != null) {
      host = host.copyWith(terminalPreferences: storedHost.terminalPreferences);
    }
    // 사용자 정의 앱 세션은 앱이 수명을 관리한다. 호스트의 "tmux 이어가기"를
    // 따르면 앱을 멈춰도 원격 명령(watch 등)이 tmux 안에 살아남고, 다시 시작할
    // 때마다 새 tmux 세션이 쌓인다. 세션 정보에 이 호스트가 담기므로 재연결도
    // tmux 없이 이뤄진다.
    if (appId != null &&
        host.remoteSessionPersistence != RemoteSessionPersistence.none) {
      host = host.copyWith(
        remoteSessionPersistence: RemoteSessionPersistence.none,
      );
    }
    var resolvedLocalId = localSessionId;
    if (host.isLocalShell &&
        persistentLocal &&
        resolvedLocalId == null &&
        ref.read(localTerminalServiceProvider).persistentAvailable) {
      resolvedLocalId = 'local-${await _newRemoteSessionId()}';
      _newLocalSessions.add(resolvedLocalId);
    }
    final givenRemoteSessionId = remoteSessionId?.trim().isNotEmpty == true
        ? remoteSessionId!.trim()
        : null;
    final resolvedRemoteSessionId = host.keepsRemoteSession
        ? (givenRemoteSessionId ?? await _newRemoteSessionId())
        : null;
    final id = _genId();
    // 새 id를 만든 탭은 아직 서버에 작업이 없다. 재시도가 그 탭을 새 탭으로
    // 이어받을 때(expectRemoteSession: false)도 같은 상태를 승계해야 두 번째
    // 재시도가 "있어야 할 작업"으로 오분류되어 재생성 표식을 붙이지 않는다.
    if (resolvedRemoteSessionId != null &&
        (givenRemoteSessionId == null || expectRemoteSession == false)) {
      _freshRemoteWork.add(id);
    }
    final session = _newSessionInfo(
      id,
      host,
      title: title,
      groupId: groupId,
      tabGroupId: _liveTabGroupId(tabGroupId, groupId),
      remoteSessionId: resolvedRemoteSessionId,
      localSessionId: resolvedLocalId,
      agentWorkspace: agentWorkspace,
      appId: appId,
    );
    final engine = session.engine;
    _configureSessionTracking(id, host, engine);
    final next = [...state];
    int indexOf(String? id) =>
        id == null ? -1 : next.indexWhere((s) => s.id == id);
    final after = [
      indexOf(insertAfterId),
      ...insertAfterAnyOf.reversed.map(indexOf),
    ].firstWhere((i) => i >= 0, orElse: () => -1);
    final before = insertBeforeAnyOf
        .map(indexOf)
        .firstWhere((i) => i >= 0, orElse: () => -1);
    final index = after >= 0
        ? after + 1
        : before >= 0
        ? before
        : (insertionIndex ?? next.length);
    next.insert(index.clamp(0, next.length), session);
    state = _withContiguousTabGroups(next);
    // 새 세션(복제·재시도·Agent 등)이 접힌 탭 그룹에 들어가면 그룹을 펼친다.
    // 새 세션은 연결(호스트 키·키보드 대화형 확인)이 끝나야 활성이 되고, 제어
    // 서버로 띄운 Agent 세션은 활성이 되지 않는다. 그동안 활성 멤버만 보이는
    // 표시 규칙(SessionTabGroupBlock.visibleMembers)으로는 숨어 버린다.
    if (session.tabGroupId case final tabGroupId?) {
      ref
          .read(sessionTabGroupProvider.notifier)
          .setCollapsed(tabGroupId, false);
    }
    ref
        .read(telemetryProvider)
        .logEvent(TelemetryEvent.sessionOpen(host.connectionType));
    onCreated?.call(id);
    if (session.remoteSessionId != null) _persistOpenSessions();

    if (host.isLocalShell) {
      await _connectLocalSession(id, host, engine);
      return id;
    }

    final routeResult = await _openSshRoute(host);
    final _SshRoute route;
    switch (routeResult) {
      case Ok(:final value):
        route = value;
      case Err(:final failure):
        _markError(id, failure);
        _persistOpenSessions();
        return id;
    }
    if (_closedWith.containsKey(id) ||
        !state.any((session) => session.id == id)) {
      return id;
    }

    final ssh = ref.read(sshServiceProvider);
    final result = await ssh.connect(
      host: host,
      // 연결 준비 중 UI가 이미 레이아웃됐다면 실제 뷰 크기로 PTY를 시작한다.
      // 특히 실행 중인 tmux TUI 재접속에서 80x24로 축소했다가 즉시 다시 늘리는
      // 불필요한 중간 프레임과 화면 손상을 피한다.
      cols: engine.terminal.viewWidth,
      rows: engine.terminal.viewHeight,
      onHostKey: onHostKey,
      onKeyboardInteractive: onKeyboardInteractive,
      jumpHosts: route.jumpHosts,
      targetSocket: route.targetSocket,
      remoteSessionId: session.remoteSessionId,
      // 호출자가 id를 준 경우(복원·보관함)는 서버에 있어야 할
      // 작업이다. 없으면 재생성으로 표시된다. 재시도는 그 탭이 작업에 붙은
      // 적이 있는지로 직접 정한다.
      expectRemoteSession: expectRemoteSession ?? givenRemoteSessionId != null,
    );

    // 연결을 준비하는 사이 사용자가 탭을 닫거나 manager가 해제될 수 있다.
    // "작업 종료"였다면 그 사이 만들어진 tmux 작업도 끝내고, "탭만 닫기"나
    // 앱 수명 종료라면 전송만 닫아 서버 작업을 그대로 둔다(다른 기기가 쓰고
    // 있을 수 있다).
    if (_closedWith.containsKey(id) || !state.any((item) => item.id == id)) {
      if (result case Ok(:final value)) {
        await _discardHandleOfClosedTab(id, host.id, session, value);
      }
      return id;
    }

    switch (result) {
      case Ok(:final value):
        _sshHandles[id] = value;
        final handle = await _withSessionLogging(id, host, value);
        engine.attach(
          handle,
          onClosed: () => _handleSshSessionClosed(id, value),
        );
        _markStatus(
          id,
          SessionStatus.connected,
          fellBackToDirectSsh: value.fellBackToDirectSsh,
        );
        _recordRemoteSessionLaunch(id, value);
        unawaited(_markAgentWorktreeActiveIfResumed(session, value));
        _persistOpenSessions();
        unawaited(
          _reconcilePendingRemoteSessionTerminations(
            id,
            host,
            value,
            currentRemoteSessionId: session.remoteSessionId,
          ),
        );
        if (!value.resumedPersistentSession) _runStartupScript(host, engine);
      case Err(:final failure):
        _markError(id, failure);
        _persistOpenSessions();
    }
    return id;
  }

  /// 터미널 탭 없이 [host] 프로필로 인증된 SSH 연결을 연다.
  ///
  /// jump 체인과 Kubernetes 릴레이는 세션과 같은 규칙으로 해석하며, 릴레이
  /// 프로세스는 연결을 닫을 때 소켓과 함께 정리된다. Port Forward처럼 저장된
  /// 호스트를 골라 전용 연결을 여는 도구가 쓴다.
  Future<Result<SshClientConnection>> openSshClient(
    Host host, {
    required HostKeyApproval onHostKey,
    KeyboardInteractivePrompt? onKeyboardInteractive,
  }) async {
    if (host.isLocalShell) {
      return const Err(UnknownFailure('로컬 셸 호스트에는 SSH 연결을 열 수 없습니다.'));
    }
    final _SshRoute route;
    switch (await _openSshRoute(host)) {
      case Ok(:final value):
        route = value;
      case Err(:final failure):
        return Err(failure);
    }
    return ref
        .read(sshServiceProvider)
        .connectClient(
          host: host,
          onHostKey: onHostKey,
          onKeyboardInteractive: onKeyboardInteractive,
          jumpHosts: route.jumpHosts,
          targetSocket: route.targetSocket,
        );
  }

  Future<Result<_SshRoute>> _openSshRoute(Host host) async {
    if (!host.isKubernetesSsh) {
      if (host.jumpHostId == null) return const Ok(_SshRoute());
      final chain = await resolveJumpChain(
        host,
        ref.read(hostRepositoryProvider).getById,
      );
      return switch (chain) {
        Ok(:final value) => Ok(_SshRoute(jumpHosts: value)),
        Err(:final failure) => Err(failure),
      };
    }

    final spec = KubernetesRelaySpec(
      context: host.kubernetesContext,
      namespace: host.kubernetesNamespace?.trim() ?? '',
      resource: host.kubernetesResource?.trim() ?? '',
      container: host.kubernetesContainer,
      targetHost: host.hostname.trim(),
      targetPort: host.port,
    );
    final validation = spec.validate();
    if (validation != null) return Err(KubernetesFailure(validation));

    final relay = ref.read(kubernetesRelayServiceProvider);
    switch (host.kubernetesGateway) {
      case KubernetesGateway.local:
        return Ok(
          _SshRoute(
            targetSocket: (_) => relay.open(spec, const LocalKubectlGateway()),
          ),
        );
      case KubernetesGateway.wsl:
        return Ok(
          _SshRoute(
            targetSocket: (_) => relay.open(spec, const WslKubectlGateway()),
          ),
        );
      case KubernetesGateway.sshHost:
        break;
    }

    final gatewayId = host.kubernetesGatewayHostId;
    if (gatewayId == null || gatewayId.isEmpty) {
      return const Err(KubernetesFailure('kubectl을 실행할 SSH 호스트를 선택하세요.'));
    }
    final lookup = ref.read(hostRepositoryProvider).getById;
    final gateway = await lookup(gatewayId);
    if (gateway == null) {
      return Err(
        KubernetesFailure('kubectl을 실행할 SSH 호스트를 찾을 수 없습니다 (id: $gatewayId)'),
      );
    }
    if (gateway.connectionType != HostConnectionType.ssh) {
      return Err(
        KubernetesFailure(
          '${gateway.connectionType.label} 프로필은 kubectl 게이트웨이로 쓸 수 없습니다: '
          '${gateway.alias}',
        ),
      );
    }
    final List<Host> gatewayChain;
    switch (await resolveJumpChain(gateway, lookup)) {
      case Ok(:final value):
        gatewayChain = [...value, gateway];
      case Err(:final failure):
        return Err(failure);
    }
    return Ok(
      _SshRoute(
        jumpHosts: gatewayChain,
        targetSocket: (lastJump) => relay.open(
          spec,
          SshKubectlGateway(lastJump!, alias: gateway.alias),
        ),
      ),
    );
  }

  /// 실행 중인 세션의 현재 상태를 기준으로 새 세션을 만든다.
  /// 새 탭은 목록 끝이 아니라 원본 세션 바로 아래, 원본과 같은 탭 그룹에
  /// 놓는다(그룹 멤버가 목록에서 갈라지지 않게).
  ///
  /// 로컬 셸은 추적 중인 셸 종류와 작업 디렉터리를 시작 옵션으로 넘기고,
  /// SSH는 연결과 시작 스크립트 실행이 끝난 뒤 현재 원격 디렉터리로 이동한다.
  Future<String> duplicateSession(
    String id, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
    KeyboardInteractivePrompt? onKeyboardInteractive,
    AgentWorkspaceContext? agentWorkspace,
  }) async {
    SessionInfo? source;
    for (final session in state) {
      if (session.id == id) source = session;
    }
    if (source == null) return id;

    final tracker = _sessionStates[id];
    final workingDirectory = source.host.isLocalShell
        ? await _currentLocalWorkingDirectory(id, source)
        : await _currentRemoteWorkingDirectory(id, source);
    if (_sessionById(id) == null) return id;
    final storedHost =
        await ref.read(hostRepositoryProvider).getById(source.host.id) ??
        source.host;
    final host = source.host.isLocalShell
        ? source.host.copyWith(
            localShellType: tracker?.shellType ?? source.host.localShellType,
            workingDirectory: workingDirectory ?? source.host.workingDirectory,
          )
        : storedHost;

    final duplicateId = await openSession(
      host,
      onHostKey: onHostKey,
      onKeyboardInteractive: onKeyboardInteractive,
      title: source.title,
      groupId: source.groupId,
      tabGroupId: source.tabGroupId,
      agentWorkspace: agentWorkspace,
      insertAfterId: id,
    );

    if (!host.isLocalShell && workingDirectory != null) {
      final duplicate = _sessionById(duplicateId);
      if (duplicate?.status == SessionStatus.connected) {
        _changeRemoteWorkingDirectory(duplicate!.engine, workingDirectory);
      }
    }
    return duplicateId;
  }

  /// Agent의 TUI 입력 상태를 건드리지 않고 같은 작업 디렉터리에서 읽기 전용
  /// Git 상태·diff를 보여주는 별도 셸 세션을 연다.
  Future<String> openAgentReviewSession(
    String id, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
  }) async {
    final source = _sessionById(id);
    if (source == null) return id;
    final shell = _agentShellFlavor(source.host);
    final command = const AgentLaunchCommandBuilder().reviewCommand(shell);
    final reviewId = await duplicateSession(id, onHostKey: onHostKey);
    final review = _sessionById(reviewId);
    if (review?.status != SessionStatus.connected) return reviewId;

    renameSession(reviewId, '변경 검토 · ${source.displayName}');
    review!.engine.terminal.textInput(command);
    review.engine.terminal.keyInput(TerminalKey.enter);
    return reviewId;
  }

  Future<List<AgentWorktreeRecord>> agentWorktrees() async {
    await _agentWorktreeInitialization;
    return ref.read(agentWorktreeStoreProvider).all();
  }

  Future<List<Host>> localScheduleHosts() async =>
      (await ref.read(hostRepositoryProvider).getAll())
          .where((host) => host.isLocalShell)
          .toList();
  Future<Map<String, dynamic>> backgroundSchedules() async {
    final client = await ref.read(localTerminalServiceProvider).daemonClient();
    await client.ensureStarted();
    return Map<String, dynamic>.from(
      await client.call('schedules.list') as Map,
    );
  }

  Future<void> saveBackgroundSchedule(Map<String, dynamic> task) async {
    final service = ref.read(localTerminalServiceProvider);
    final host = await ref
        .read(hostRepositoryProvider)
        .getById(task['hostId'] as String);
    if (host == null || !host.isLocalShell) throw StateError('로컬 호스트를 선택하세요.');
    final cwd = task['workingDirectory'];
    final launch = service.backgroundCommand(
      cwd is String && cwd.isNotEmpty
          ? host.copyWith(workingDirectory: cwd)
          : host,
      task['commandText'] as String,
    );
    final client = await service.daemonClient();
    await client.ensureStarted();
    await client.call('schedules.set', {
      'task': {...task, 'launch': launch},
    });
  }

  Future<void> removeBackgroundSchedule(String id) async =>
      (await ref.read(localTerminalServiceProvider).daemonClient()).call(
        'schedules.remove',
        {'id': id},
      );
  Future<DaemonAutostart> _daemonAutostart() async {
    final service = ref.read(localTerminalServiceProvider);
    final client = await service.daemonClient();
    return DaemonAutostart(
      executable: service.daemonExecutable,
      directory: client.directory.path,
    );
  }

  Future<bool> backgroundAutostartEnabled() async =>
      (await _daemonAutostart()).enabled();
  Future<void> setBackgroundAutostart(bool enabled) async =>
      (await _daemonAutostart()).setEnabled(enabled);

  Future<List<Map<String, dynamic>>> localBackgroundSessions() async {
    final client = await ref.read(localTerminalServiceProvider).daemonClient();
    try {
      return (await client.call('list') as List)
          .map((row) => Map<String, dynamic>.from(row as Map))
          .toList();
    } on FileSystemException {
      return [];
    } on SocketException {
      await client.ensureStarted();
      return (await client.call('list') as List)
          .map((row) => Map<String, dynamic>.from(row as Map))
          .toList();
    }
  }

  Future<String> attachLocalBackgroundSession(
    Map<String, dynamic> entry, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
  }) async {
    final localId = entry['id'] as String;
    for (final session in state) {
      if (session.localSessionId == localId &&
          session.status == SessionStatus.connected) {
        return session.id;
      }
    }
    final host = await ref
        .read(hostRepositoryProvider)
        .getById(entry['hostId'] as String);
    if (host == null || !host.isLocalShell) {
      throw StateError('원래 로컬 호스트 설정을 찾을 수 없습니다.');
    }
    return openSession(host, onHostKey: onHostKey, localSessionId: localId);
  }

  /// 응답하지 않는 로컬 daemon을 강제로 재시작한다.
  ///
  /// daemon이 맡던 셸은 모두 종료되므로, 열려 있던 로컬 작업 탭은 다시 시도할 때
  /// 같은 ID로 새 셸을 만들도록 표시한다.
  Future<void> restartLocalDaemon() async {
    final client = await ref.read(localTerminalServiceProvider).daemonClient();
    await client.restartUnresponsive();
    for (final session in state) {
      final localId = session.localSessionId;
      if (localId != null) _newLocalSessions.add(localId);
    }
  }

  Future<void> terminateLocalBackgroundSession(String localId) async {
    final client = await ref.read(localTerminalServiceProvider).daemonClient();
    await client.call('terminate', {'id': localId});
    for (final session in state.toList()) {
      if (session.localSessionId == localId) closeSession(session.id);
    }
  }

  Future<Host> agentWorkspaceHost(String workspaceId) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    return _hostForWorktree(entry);
  }

  Future<Object?> _agentFiles(
    String workspaceId,
    Map<String, Object?> request,
  ) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    return _worktreeRuntime.workspaceFiles(
      entry: entry,
      host: await _hostForWorktree(entry),
      request: request,
    );
  }

  Future<List<AgentWorkspaceFileEntry>> agentWorkspaceFiles(
    String workspaceId,
    String directory,
  ) async {
    final rows =
        await _agentFiles(workspaceId, {'action': 'list', 'path': directory})
            as List;
    return [
      for (final row in rows)
        AgentWorkspaceFileEntry(
          path: row['path'] as String,
          name: row['name'] as String,
          kind: row['kind'] as String,
          size: row['size'] as int,
        ),
    ];
  }

  Future<AgentWorkspaceFileContent> readAgentWorkspaceFile(
    String workspaceId,
    String path,
  ) async => _fileContent(
    await _agentFiles(workspaceId, {'action': 'read', 'path': path}) as Map,
  );

  Future<AgentWorkspaceFileContent> writeAgentWorkspaceFile(
    String workspaceId,
    String path,
    String text,
    String? revision,
  ) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '파일 저장',
    () async => _fileContent(
      await _agentFiles(workspaceId, {
            'action': 'write',
            'path': path,
            'contentBase64': base64Encode(utf8.encode(text)),
            'revision': revision,
          })
          as Map,
    ),
  );

  AgentWorkspaceFileContent _fileContent(Map row) => AgentWorkspaceFileContent(
    path: row['path'] as String,
    text: row['text'] as String,
    revision: row['revision'] as String,
    editable: row['editable'] == true,
    imageBase64: row['imageBase64'] as String?,
    truncated: row['truncated'] == true,
  );

  Future<AgentIntegrationPlan> agentIntegration(
    String workspaceId, {
    bool remove = false,
    AgentIntegrationPlan? approved,
  }) =>
      _workspaceOperations.run('workspace:$workspaceId', 'CLI 연동 설정', () async {
        await _agentWorktreeInitialization;
        final entry = await ref
            .read(agentWorktreeStoreProvider)
            .find(workspaceId);
        if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
        if (approved != null && approved.remove != remove) {
          throw StateError('검토한 작업과 일치하지 않습니다.');
        }
        return _worktreeRuntime.configureIntegration(
          entry: entry,
          host: await _hostForWorktree(entry),
          remove: remove,
          expectedRevision: approved?.revision,
        );
      });

  Future<AgentSourceControlSnapshot> agentSourceControl(
    String workspaceId,
  ) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    if (entry.lifecycle == AgentWorktreeLifecycle.missing) {
      throw StateError('worktree 경로가 더 이상 존재하지 않습니다.');
    }
    final host = await _hostForWorktree(entry);
    final snapshot = await _worktreeRuntime.sourceControlSnapshot(
      entry: entry,
      host: host,
      captureReview: true,
    );
    _syncWorkspaceConflictAttention(
      entry,
      source: 'git-unresolved:${entry.id}',
      paths: snapshot.files
          .where((file) => file.isConflicted)
          .map((file) => file.path)
          .toList(),
      label: '해결되지 않은 Git 충돌',
    );
    return snapshot;
  }

  Future<AgentConflictSnapshot> agentConflictSnapshot(
    String workspaceId,
  ) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    if (entry.lifecycle == AgentWorktreeLifecycle.missing) {
      throw StateError('worktree 경로가 더 이상 존재하지 않습니다.');
    }
    final host = await _hostForWorktree(entry);
    final results = await Future.wait<Object>([
      _worktreeRuntime.unresolvedConflicts(entry: entry, host: host),
      _deliveryRuntime.predictedConflictPaths(entry: entry, host: host),
    ]);
    final unresolved = results[0] as List<AgentConflictFile>;
    final predicted = results[1] as List<String>;
    _syncWorkspaceConflictAttention(
      entry,
      source: 'git-unresolved:${entry.id}',
      paths: unresolved.map((file) => file.path).toList(),
      label: '해결되지 않은 Git 충돌',
    );
    _syncWorkspaceConflictAttention(
      entry,
      source: 'git-predicted:${entry.id}',
      paths: predicted,
      label: '병합 시 예상되는 Git 충돌',
    );
    return AgentConflictSnapshot(
      unresolvedFiles: List.unmodifiable(unresolved),
      predictedPaths: List.unmodifiable(predicted),
    );
  }

  Future<AgentFileDiff> agentFileDiff(
    String workspaceId,
    AgentFileChange change, {
    AgentSourceControlSnapshot? reviewedSnapshot,
  }) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    final host = await _hostForWorktree(entry);
    return _worktreeRuntime.fileDiff(
      entry: entry,
      host: host,
      change: change,
      reviewedSnapshot: reviewedSnapshot,
    );
  }

  Future<AgentCommitResult> commitAgentChanges(
    String workspaceId, {
    required Set<String> selectedPaths,
    required String message,
    AgentSourceControlSnapshot? reviewedSnapshot,
  }) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '커밋',
    () => _commitAgentChanges(
      workspaceId,
      selectedPaths: selectedPaths,
      message: message,
      reviewedSnapshot: reviewedSnapshot,
    ),
  );

  Future<AgentCommitResult> _commitAgentChanges(
    String workspaceId, {
    required Set<String> selectedPaths,
    required String message,
    AgentSourceControlSnapshot? reviewedSnapshot,
  }) async {
    await _agentWorktreeInitialization;
    if (_runningWorkspaceTests.contains(workspaceId)) {
      throw StateError('테스트가 끝난 뒤 커밋해 주세요.');
    }
    if (_runningWorkspaceDeliveries.contains(workspaceId)) {
      throw StateError('전달 작업이 끝난 뒤 커밋해 주세요.');
    }
    final store = ref.read(agentWorktreeStoreProvider);
    final entry = await store.find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    final host = await _hostForWorktree(entry);
    final result = await _worktreeRuntime.commitSelected(
      entry: entry,
      host: host,
      selectedPaths: selectedPaths,
      message: message,
      reviewedSnapshot: reviewedSnapshot,
    );
    await inspectAgentWorktree(workspaceId);
    return result;
  }

  Future<AgentWorkspaceTestState> agentWorkspaceTestState(
    String workspaceId,
  ) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    final host = await _hostForWorktree(entry);
    final context = await _worktreeRuntime.workspaceTestContext(
      entry: entry,
      host: host,
    );
    final lastResult = await ref
        .read(agentWorkspaceTestStoreProvider)
        .latest(workspaceId);
    return AgentWorkspaceTestState(
      suggestedCommand: lastResult?.command ?? context.suggestedCommand,
      currentFingerprint: context.workspaceFingerprint,
      lastResult: lastResult,
      running: _runningWorkspaceTests.contains(workspaceId),
    );
  }

  Future<AgentWorkspaceTestResult> runAgentWorkspaceTest(
    String workspaceId,
    String command,
  ) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '테스트',
    () => _runAgentWorkspaceTest(workspaceId, command),
  );

  Future<AgentWorkspaceTestResult> _runAgentWorkspaceTest(
    String workspaceId,
    String command,
  ) async {
    await _agentWorktreeInitialization;
    final normalizedCommand = command.trim();
    if (normalizedCommand.isEmpty) {
      throw StateError('테스트 명령을 입력해 주세요.');
    }
    if (normalizedCommand.contains('\u0000')) {
      throw StateError('테스트 명령에 NUL 문자를 사용할 수 없습니다.');
    }
    if (normalizedCommand.length > 4000) {
      throw StateError('테스트 명령은 4,000자 이하여야 합니다.');
    }
    if (_runningWorkspaceDeliveries.contains(workspaceId)) {
      throw StateError('전달 작업이 끝난 뒤 테스트해 주세요.');
    }
    if (!_runningWorkspaceTests.add(workspaceId)) {
      throw StateError('이 작업공간에서 테스트가 이미 실행 중입니다.');
    }

    AgentWorktreeRecord? entry;
    AgentWorkspaceTestContext? testContext;
    final startedAt = DateTime.now();
    try {
      entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
      if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
      final host = await _hostForWorktree(entry);
      testContext = await _worktreeRuntime.workspaceTestContext(
        entry: entry,
        host: host,
      );
      final process = await AgentWorkspaceTestRuntime(_runRemoteAgentTest).run(
        host: host,
        preferredSessionId: entry.sessionId,
        command: normalizedCommand,
        workingDirectory: entry.worktreePath,
      );
      final outcome = process.timedOut
          ? AgentWorkspaceTestOutcome.timedOut
          : process.exitCode == 0
          ? AgentWorkspaceTestOutcome.passed
          : AgentWorkspaceTestOutcome.failed;
      final output = _formatAgentTestOutput(process);
      final result = AgentWorkspaceTestResult(
        workspaceId: workspaceId,
        command: normalizedCommand,
        outcome: outcome,
        exitCode: process.exitCode,
        output: output,
        outputTruncated: process.outputTruncated,
        startedAt: startedAt,
        finishedAt: DateTime.now(),
        headSha: testContext.headSha,
        workspaceFingerprint: testContext.workspaceFingerprint,
      );
      await ref.read(agentWorkspaceTestStoreProvider).save(result);
      return result;
    } catch (error) {
      final context = testContext;
      if (entry != null && context != null) {
        final result = AgentWorkspaceTestResult(
          workspaceId: workspaceId,
          command: normalizedCommand,
          outcome: AgentWorkspaceTestOutcome.error,
          exitCode: null,
          output: '$error'.replaceFirst('Bad state: ', ''),
          outputTruncated: false,
          startedAt: startedAt,
          finishedAt: DateTime.now(),
          headSha: context.headSha,
          workspaceFingerprint: context.workspaceFingerprint,
        );
        try {
          await ref.read(agentWorkspaceTestStoreProvider).save(result);
        } catch (_) {
          // 원래 실행 오류를 저장소 오류로 가리지 않는다.
        }
      }
      rethrow;
    } finally {
      _runningWorkspaceTests.remove(workspaceId);
    }
  }

  Future<AgentWorkspaceRunState> agentWorkspaceRunState(
    String workspaceId,
  ) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    final active = _runningWorkspaceRuns[workspaceId];
    if (active != null) {
      return AgentWorkspaceRunState(
        suggestedCommand: active.record.command,
        currentFingerprint: active.record.workspaceFingerprint,
        lastRun: active.record,
      );
    }
    final host = await _hostForWorktree(entry);
    final context = await _worktreeRuntime.workspaceRunContext(
      entry: entry,
      host: host,
    );
    var latest = await ref
        .read(agentWorkspaceRunStoreProvider)
        .latest(workspaceId);
    if (latest?.running == true) {
      latest = latest!.copyWith(
        outcome: AgentWorkspaceRunOutcome.stopped,
        output: '${latest.output.trimRight()}\n\n[앱 종료로 실행 연결이 끝났습니다.]',
        finishedAt: DateTime.now(),
      );
      await ref.read(agentWorkspaceRunStoreProvider).save(latest);
    }
    return AgentWorkspaceRunState(
      suggestedCommand: latest?.command ?? context.suggestedCommand,
      currentFingerprint: context.workspaceFingerprint,
      lastRun: latest,
    );
  }

  Future<AgentWorkspaceRunRecord> startAgentWorkspaceRun(
    String workspaceId,
    String command,
  ) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '실행',
    () => _startAgentWorkspaceRun(workspaceId, command),
  );

  Future<AgentWorkspaceRunRecord> _startAgentWorkspaceRun(
    String workspaceId,
    String command,
  ) async {
    await _agentWorktreeInitialization;
    final normalizedCommand = command.trim();
    if (normalizedCommand.isEmpty) {
      throw StateError('실행 명령을 입력해 주세요.');
    }
    if (normalizedCommand.contains('\u0000')) {
      throw StateError('실행 명령에 NUL 문자를 사용할 수 없습니다.');
    }
    if (normalizedCommand.length > 4000) {
      throw StateError('실행 명령은 4,000자 이하여야 합니다.');
    }
    if (_runningWorkspaceDeliveries.contains(workspaceId)) {
      throw StateError('전달 작업이 끝난 뒤 실행해 주세요.');
    }
    if (_runningWorkspaceRuns.containsKey(workspaceId)) {
      throw StateError('이 작업공간의 개발 서버가 이미 실행 중입니다.');
    }
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    final host = await _hostForWorktree(entry);
    final context = await _worktreeRuntime.workspaceRunContext(
      entry: entry,
      host: host,
    );
    final startedAt = DateTime.now();
    AgentWorkspaceRunHandle? handle;
    try {
      handle = await AgentWorkspaceRunRuntime(_startRemoteAgentWorkspaceRun)
          .start(
            host: host,
            preferredSessionId: entry.sessionId,
            command: normalizedCommand,
            workingDirectory: entry.worktreePath,
          );
      final record = AgentWorkspaceRunRecord(
        workspaceId: workspaceId,
        command: normalizedCommand,
        outcome: AgentWorkspaceRunOutcome.running,
        output: '',
        outputTruncated: false,
        urls: const [],
        startedAt: startedAt,
        headSha: context.headSha,
        workspaceFingerprint: context.workspaceFingerprint,
      );
      final runStore = ref.read(agentWorkspaceRunStoreProvider);
      final managed = _ManagedAgentWorkspaceRun(
        handle: handle,
        record: record,
        store: runStore,
      );
      _runningWorkspaceRuns[workspaceId] = managed;
      managed.stdoutSubscription = const Utf8Decoder(allowMalformed: true)
          .bind(handle.stdout)
          .listen((chunk) => _appendAgentRunOutput(workspaceId, chunk));
      managed.stdoutDone = managed.stdoutSubscription!.asFuture<void>();
      managed.stderrSubscription = const Utf8Decoder(allowMalformed: true)
          .bind(handle.stderr)
          .listen((chunk) => _appendAgentRunOutput(workspaceId, chunk));
      managed.stderrDone = managed.stderrSubscription!.asFuture<void>();
      await runStore.save(record);
      unawaited(_watchAgentWorkspaceRun(workspaceId, managed));
      return record;
    } catch (error) {
      await handle?.stop();
      final failed = AgentWorkspaceRunRecord(
        workspaceId: workspaceId,
        command: normalizedCommand,
        outcome: AgentWorkspaceRunOutcome.failed,
        output: '$error'.replaceFirst('Bad state: ', ''),
        outputTruncated: false,
        urls: const [],
        startedAt: startedAt,
        finishedAt: DateTime.now(),
        headSha: context.headSha,
        workspaceFingerprint: context.workspaceFingerprint,
      );
      await ref.read(agentWorkspaceRunStoreProvider).save(failed);
      rethrow;
    }
  }

  Future<AgentWorkspaceRunRecord> restartAgentWorkspaceRun(
    String workspaceId,
    String command,
  ) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '재시작',
    () => _restartAgentWorkspaceRun(workspaceId, command),
  );

  Future<AgentWorkspaceRunRecord> _restartAgentWorkspaceRun(
    String workspaceId,
    String command,
  ) async {
    if (_runningWorkspaceRuns.containsKey(workspaceId)) {
      await _stopAgentWorkspaceRun(workspaceId);
    }
    return _startAgentWorkspaceRun(workspaceId, command);
  }

  Future<void> stopAgentWorkspaceRun(String workspaceId) =>
      _workspaceOperations.run(
        'workspace:$workspaceId',
        '중지',
        () => _stopAgentWorkspaceRun(workspaceId),
      );

  Future<void> _stopAgentWorkspaceRun(String workspaceId) async {
    final managed = _runningWorkspaceRuns[workspaceId];
    if (managed == null) return;
    managed.stopRequested = true;
    await managed.handle.stop();
    await managed.completed.future;
  }

  void _appendAgentRunOutput(String workspaceId, String chunk) {
    final managed = _runningWorkspaceRuns[workspaceId];
    if (managed == null || chunk.isEmpty) return;
    final clean = chunk.replaceAll(RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]'), '');
    var output = '${managed.record.output}$clean';
    var truncated = managed.record.outputTruncated;
    if (output.length > _ManagedAgentWorkspaceRun.maximumOutputCharacters) {
      output = output.substring(
        output.length - _ManagedAgentWorkspaceRun.maximumOutputCharacters,
      );
      truncated = true;
    }
    final urls = <Uri>{
      ...managed.record.urls,
      ...extractAgentWorkspaceRunUrls('${managed.urlTail}$clean'),
    }.toList();
    managed.urlTail = '${managed.urlTail}$clean';
    if (managed.urlTail.length > 2048) {
      managed.urlTail = managed.urlTail.substring(
        managed.urlTail.length - 2048,
      );
    }
    managed.record = managed.record.copyWith(
      output: output,
      outputTruncated: truncated,
      urls: urls,
    );
    managed.persistTimer?.cancel();
    managed.persistTimer = Timer(const Duration(milliseconds: 250), () {
      unawaited(managed.store.save(managed.record));
    });
  }

  Future<void> _watchAgentWorkspaceRun(
    String workspaceId,
    _ManagedAgentWorkspaceRun managed,
  ) async {
    int? exitCode;
    try {
      exitCode = await managed.handle.done;
      await Future.wait([
        if (managed.stdoutDone != null) managed.stdoutDone!,
        if (managed.stderrDone != null) managed.stderrDone!,
      ]).timeout(const Duration(seconds: 2));
    } catch (error) {
      _appendAgentRunOutput(workspaceId, '\n[실행 스트림 오류: $error]\n');
    } finally {
      managed.persistTimer?.cancel();
      managed.record = managed.record.copyWith(
        outcome: managed.stopRequested
            ? AgentWorkspaceRunOutcome.stopped
            : exitCode == 0
            ? AgentWorkspaceRunOutcome.exited
            : AgentWorkspaceRunOutcome.failed,
        finishedAt: DateTime.now(),
        exitCode: exitCode,
      );
      await managed.store.save(managed.record);
      if (identical(_runningWorkspaceRuns[workspaceId], managed)) {
        _runningWorkspaceRuns.remove(workspaceId);
      }
      if (!managed.completed.isCompleted) managed.completed.complete();
    }
  }

  Future<AgentDeliveryPreview> agentDeliveryPreview(String workspaceId) async {
    await _agentWorktreeInitialization;
    final entry = await ref.read(agentWorktreeStoreProvider).find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
    if (entry.lifecycle == AgentWorktreeLifecycle.missing) {
      throw StateError('worktree 경로가 더 이상 존재하지 않습니다.');
    }
    final host = await _hostForWorktree(entry);
    final preview = await _deliveryRuntime.preview(entry: entry, host: host);
    _syncWorkspaceConflictAttention(
      entry,
      source: 'git-predicted:${entry.id}',
      paths: preview.conflictPaths,
      label: '병합 시 예상되는 Git 충돌',
    );
    return preview;
  }

  void _syncWorkspaceConflictAttention(
    AgentWorktreeRecord entry, {
    required String source,
    required List<String> paths,
    required String label,
  }) {
    final tracker = ref.read(sessionAttentionProvider.notifier);
    for (final session in state.where(
      (candidate) =>
          candidate.status == SessionStatus.connected &&
          candidate.agentWorkspace?.workspaceId == entry.id,
    )) {
      if (paths.isEmpty) {
        tracker.clearExternalBlock(session.id, source);
      } else {
        tracker.markExternalBlocked(
          session.id,
          source: source,
          message: '$label ${paths.length}개 · Agent 입력 필요',
          agentHint: entry.cli.name,
        );
      }
    }
  }

  Future<AgentDeliveryResult> mergeAgentWorkspace(
    String workspaceId, {
    AgentDeliveryPreview? expected,
  }) => _runAgentDelivery(
    workspaceId,
    (entry, host) => _deliveryRuntime.mergeFastForward(
      entry: entry,
      host: host,
      expected: expected,
    ),
    inspectAfter: true,
  );

  Future<AgentDeliveryResult> pushAgentWorkspace(
    String workspaceId, {
    AgentDeliveryPreview? expected,
  }) => _runAgentDelivery(
    workspaceId,
    (entry, host) => _deliveryRuntime.pushBranch(
      entry: entry,
      host: host,
      expected: expected,
    ),
  );

  Future<AgentDeliveryResult> createAgentPullRequest(
    String workspaceId,
    AgentPullRequestDraft draft, {
    AgentDeliveryPreview? expected,
  }) => _runAgentDelivery(
    workspaceId,
    (entry, host) => _deliveryRuntime.createPullRequest(
      entry: entry,
      host: host,
      draft: draft,
      expected: expected,
    ),
  );

  Future<T> _runAgentDelivery<T>(
    String workspaceId,
    Future<T> Function(AgentWorktreeRecord entry, Host host) action, {
    bool inspectAfter = false,
  }) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '전달',
    () => _runAgentDeliveryLocked(
      workspaceId,
      action,
      inspectAfter: inspectAfter,
    ),
  );

  Future<T> _runAgentDeliveryLocked<T>(
    String workspaceId,
    Future<T> Function(AgentWorktreeRecord entry, Host host) action, {
    bool inspectAfter = false,
  }) async {
    await _agentWorktreeInitialization;
    if (_runningWorkspaceTests.contains(workspaceId)) {
      throw StateError('테스트가 끝난 뒤 전달해 주세요.');
    }
    if (!_runningWorkspaceDeliveries.add(workspaceId)) {
      throw StateError('이 작업공간에서 전달 작업이 이미 실행 중입니다.');
    }
    try {
      final testState = await agentWorkspaceTestState(workspaceId);
      final test = testState.lastResult;
      if (test == null) {
        throw StateError('전달 전에 workspace 검증을 실행해 주세요.');
      }
      if (testState.isStale) {
        throw StateError('변경된 workspace를 다시 검증한 뒤 전달해 주세요.');
      }
      if (!test.passed) {
        throw StateError('통과한 workspace 검증이 필요합니다.');
      }
      final entry = await ref
          .read(agentWorktreeStoreProvider)
          .find(workspaceId);
      if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');
      final host = await _hostForWorktree(entry);
      final result = await _workspaceOperations.run(
        'repository:${entry.hostId}:${entry.repositoryRoot}',
        '저장소 전달',
        () => action(entry, host),
      );
      if (inspectAfter) await inspectAgentWorktree(workspaceId);
      return result;
    } finally {
      _runningWorkspaceDeliveries.remove(workspaceId);
    }
  }

  /// 저장된 worktree의 실제 Git 상태를 로컬 프로세스 또는 현재 SSH 연결로
  /// 확인한다. 화면 텍스트가 아니라 Git exit code를 사용한다.
  Future<AgentWorktreeRecord> inspectAgentWorktree(String workspaceId) async {
    await _agentWorktreeInitialization;
    final store = ref.read(agentWorktreeStoreProvider);
    final entry = await store.find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');

    try {
      final host = await _hostForWorktree(entry);
      final result = await _worktreeRuntime.inspect(entry: entry, host: host);
      if (!result.exists) {
        final missing = entry.copyWith(
          lifecycle: AgentWorktreeLifecycle.missing,
          gitState: AgentWorktreeGitState.unknown,
          sessionId: null,
          lastInspectedAt: DateTime.now(),
          lastError: null,
        );
        await store.upsert(missing);
        return missing;
      }

      final activeSession = state.any(
        (session) =>
            entry.sessionId != null &&
            session.id == entry.sessionId &&
            session.status == SessionStatus.connected &&
            session.agentWorkspace?.workspaceId == entry.id,
      );
      final inspected = entry.copyWith(
        lifecycle: activeSession
            ? AgentWorktreeLifecycle.active
            : AgentWorktreeLifecycle.stranded,
        gitState: result.gitState,
        sessionId: activeSession ? entry.sessionId : null,
        lastInspectedAt: DateTime.now(),
        lastError: null,
      );
      await store.upsert(inspected);
      return inspected;
    } catch (error) {
      final failed = entry.copyWith(
        lastInspectedAt: DateTime.now(),
        lastError: '$error'.replaceFirst('Bad state: ', ''),
      );
      await store.upsert(failed);
      rethrow;
    }
  }

  /// 중단된 worktree에서 원래 Agent CLI를 다시 실행한다. 기존 브랜치나
  /// worktree를 새로 만들지 않는다.
  Future<String> resumeAgentWorktree(
    String workspaceId, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
    bool allowNewConversation = false,
  }) => _workspaceOperations.run(
    'workspace:$workspaceId',
    '재개',
    () => _resumeAgentWorktree(
      workspaceId,
      onHostKey: onHostKey,
      allowNewConversation: allowNewConversation,
    ),
  );

  Future<String> _resumeAgentWorktree(
    String workspaceId, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
    bool allowNewConversation = false,
  }) async {
    await _agentWorktreeInitialization;
    final store = ref.read(agentWorktreeStoreProvider);
    var entry = await store.find(workspaceId);
    if (entry == null) throw StateError('Agent 작업공간 기록을 찾을 수 없습니다.');

    SessionInfo? reusableShell;
    for (final session in state) {
      if (entry.sessionId != null &&
          session.id == entry.sessionId &&
          session.status == SessionStatus.connected &&
          session.agentWorkspace?.workspaceId == workspaceId) {
        return session.id;
      }
      if (session.status == SessionStatus.connected &&
          session.agentWorkspace?.workspaceId == workspaceId) {
        reusableShell ??= session;
      }
    }

    if (entry.localSessionId != null) {
      final background = await localBackgroundSessions();
      final alive = background.any(
        (row) => row['id'] == entry!.localSessionId && row['exitCode'] == null,
      );
      if (!alive) {
        if (entry.nativeSessionId == null && !allowNewConversation) {
          throw StateError('이전 로컬 프로세스가 종료되었고 대화 ID가 없습니다. 새 대화로 열기를 선택하세요.');
        }
        entry = entry.copyWith(localSessionId: null);
        await store.upsert(entry);
      }
    }
    final restoringLocalProcess = entry.localSessionId != null;
    final host = await _hostForWorktree(entry);
    ref
        .read(sessionGroupProvider.notifier)
        .ensureGroup(entry.groupId, name: 'Agent 작업');
    final launchHost = host.isLocalShell
        ? host.copyWith(workingDirectory: entry.worktreePath)
        : host;
    final String sessionId;
    final SessionInfo session;
    if (reusableShell != null) {
      sessionId = reusableShell.id;
      session = reusableShell;
      renameSession(sessionId, '${entry.cli.label} · ${entry.branchName}');
    } else {
      sessionId = await openSession(
        launchHost,
        onHostKey: onHostKey,
        title: '${entry.cli.label} · ${entry.branchName}',
        groupId: entry.groupId,
        localSessionId: entry.localSessionId,
        agentWorkspace: entry.toWorkspaceContext(),
      );
      final opened = _sessionById(sessionId);
      if (opened?.status != SessionStatus.connected) {
        throw StateError(opened?.error ?? 'Agent 작업공간에 연결하지 못했습니다.');
      }
      session = opened!;
    }

    entry = await store.find(workspaceId) ?? entry;
    entry = entry.copyWith(
      lifecycle: AgentWorktreeLifecycle.active,
      sessionId: sessionId,
      localSessionId: session.localSessionId,
      lastError: null,
    );
    await store.upsert(entry);
    // 준비에 실패하면 탭을 닫는다. 이번에 새로 만든 서버 작업이면 같이 끝내
    // 이름만 붙은 빈 셸이 보관함에 남지 않게 한다.
    final createdRemoteWork =
        reusableShell == null &&
        _sshHandles[sessionId]?.isPersistent == true &&
        _sshHandles[sessionId]?.resumedPersistentSession == false;
    Future<void> abandon() => createdRemoteWork
        ? terminateAndCloseSession(sessionId)
        : Future.sync(() => closeSession(sessionId));
    try {
      entry = await inspectAgentWorktree(workspaceId);
    } catch (_) {
      await abandon();
      rethrow;
    }
    if (entry.lifecycle == AgentWorktreeLifecycle.missing) {
      await abandon();
      throw StateError('worktree 경로가 더 이상 존재하지 않습니다.');
    }

    if (restoringLocalProcess && session.localSessionId != null) {
      // 재연결한 daemon PTY에는 이미 CLI가 실행 중이다.
      final rows = await localBackgroundSessions();
      if (rows.any(
        (row) => row['id'] == session.localSessionId && row['exitCode'] == null,
      )) {
        return sessionId;
      }
    }
    // tmux가 복원한 원격 세션에는 기존 Agent 프로세스가 이미 살아 있다.
    // 같은 CLI를 중복 실행하지 않고 해당 탭을 활성화하는 것으로 재개한다.
    if (!session.host.isLocalShell &&
        _sshHandles[sessionId]?.resumedPersistentSession == true) {
      return sessionId;
    }

    if (entry.nativeSessionId == null && !allowNewConversation) {
      await abandon();
      throw StateError('저장된 대화 ID가 없습니다. 새 대화로 작업공간을 여는 동작을 선택해 주세요.');
    }
    final shell = _agentShellFlavor(session.host);
    final invocation = const AgentLaunchCommandBuilder().invocation(
      AgentLaunchSpec(
        cli: entry.cli,
        executable: entry.executable,
        model: entry.model,
        arguments: entry.nativeSessionId == null
            ? entry.arguments
            : nativeAgentResumeArguments(
                entry.cli,
                entry.nativeSessionId!,
                entry.arguments,
              ),
      ),
      shell,
    );
    if (!session.host.isLocalShell) {
      session.engine.terminal.textInput(
        'cd ${_posixWorkingDirectoryArgument(entry.worktreePath)} && $invocation',
      );
    } else {
      session.engine.terminal.textInput(invocation);
    }
    session.engine.terminal.keyInput(TerminalKey.enter);
    return sessionId;
  }

  /// clean + merged인 중단 worktree만 제거한다. 브랜치는 보존한다.
  Future<String> agentWorkspaceMergeFingerprint(String id) async {
    final entry = await ref.read(agentWorktreeStoreProvider).find(id);
    if (entry == null) throw StateError('Workspace not found');
    return (await _worktreeRuntime.workspaceTestContext(
      entry: entry,
      host: await _hostForWorktree(entry),
    )).workspaceFingerprint;
  }

  Future<void> abortAgentWorkspaceMerge(
    String id,
    String expectedFingerprint,
  ) => _workspaceOperations.run('workspace:$id', 'Merge abort', () async {
    final entry = await ref.read(agentWorktreeStoreProvider).find(id);
    if (entry == null) throw StateError('Workspace not found');
    await _worktreeRuntime.abortMerge(
      entry: entry,
      host: await _hostForWorktree(entry),
      expectedFingerprint: expectedFingerprint,
    );
  });

  Future<List<Map<String, dynamic>>> agentWorkspaceIssues(String id) async {
    final entry = await ref.read(agentWorktreeStoreProvider).find(id);
    if (entry == null) throw StateError('작업공간을 찾을 수 없습니다.');
    return _deliveryRuntime.issues(
      entry: entry,
      host: await _hostForWorktree(entry),
    );
  }

  Future<AgentDeliveryResult> integrateAgentWorkspaceBase(
    String id,
    AgentDeliveryPreview expected,
  ) => _workspaceOperations.run('workspace:$id', '기준 브랜치 병합', () async {
    final entry = await ref.read(agentWorktreeStoreProvider).find(id);
    if (entry == null) throw StateError('작업공간을 찾을 수 없습니다.');
    return _deliveryRuntime.integrateBase(
      entry: entry,
      host: await _hostForWorktree(entry),
      expected: expected,
    );
  });

  Future<void> markAgentWorkspaceFileDeleted(
    String id,
    AgentWorkspaceFileContent file,
  ) => _workspaceOperations.run('workspace:$id', 'Resolve deletion', () async {
    await _agentFiles(id, {
      'action': 'resolveDelete',
      'path': file.path,
      'revision': file.revision,
    });
  });
  Future<void> markAgentWorkspaceMissingResolved(
    String id,
    String path,
    List<List<Object>> stages,
  ) => _workspaceOperations.run(
    'workspace:$id',
    'Resolve missing file',
    () async {
      await _agentFiles(id, {
        'action': 'resolveMissing',
        'path': path,
        'stages': stages,
      });
    },
  );

  Future<void> markAgentWorkspaceFileResolved(
    String id,
    AgentWorkspaceFileContent file,
  ) => _workspaceOperations.run('workspace:$id', '충돌 해결 표시', () async {
    await _agentFiles(id, {
      'action': 'resolve',
      'path': file.path,
      'revision': file.revision,
    });
  });

  Future<void> cleanupAgentWorktree(String workspaceId) =>
      _workspaceOperations.run(
        'workspace:$workspaceId',
        '정리',
        () => _cleanupAgentWorktree(workspaceId),
      );

  Future<void> _cleanupAgentWorktree(String workspaceId) async {
    if (_runningWorkspaceTests.contains(workspaceId)) {
      throw StateError('테스트가 끝난 뒤 worktree를 정리해 주세요.');
    }
    if (_runningWorkspaceDeliveries.contains(workspaceId)) {
      throw StateError('전달 작업이 끝난 뒤 worktree를 정리해 주세요.');
    }
    if (_runningWorkspaceRuns.containsKey(workspaceId)) {
      throw StateError('개발 서버를 중지한 뒤 worktree를 정리해 주세요.');
    }
    final store = ref.read(agentWorktreeStoreProvider);
    final attachedSession = state.any(
      (session) =>
          session.status == SessionStatus.connected &&
          session.agentWorkspace?.workspaceId == workspaceId,
    );
    if (attachedSession) {
      throw StateError('이 worktree를 사용하는 세션을 먼저 닫아 주세요.');
    }
    final inspected = await inspectAgentWorktree(workspaceId);
    if (inspected.localSessionId != null) {
      final background = await localBackgroundSessions();
      if (background.any(
        (row) =>
            row['id'] == inspected.localSessionId && row['exitCode'] == null,
      )) {
        throw StateError('로컬 백그라운드 작업을 먼저 종료한 뒤 worktree를 정리해 주세요.');
      }
    }
    if (inspected.lifecycle == AgentWorktreeLifecycle.active) {
      throw StateError('실행 중인 Agent 세션을 먼저 닫아 주세요.');
    }
    if (inspected.lifecycle == AgentWorktreeLifecycle.missing) {
      await store.remove(workspaceId);
      await ref.read(agentWorkspaceTestStoreProvider).remove(workspaceId);
      await ref.read(agentWorkspaceRunStoreProvider).remove(workspaceId);
      return;
    }
    if (inspected.gitState == AgentWorktreeGitState.dirty) {
      throw StateError('커밋하지 않은 변경이 있어 worktree를 정리할 수 없습니다.');
    }
    if (inspected.gitState != AgentWorktreeGitState.merged) {
      throw StateError('기준 브랜치에 병합되지 않은 commit이 있어 정리할 수 없습니다.');
    }

    final host = await _hostForWorktree(inspected);
    await _worktreeRuntime.remove(entry: inspected, host: host);
    await store.remove(workspaceId);
    await ref.read(agentWorkspaceTestStoreProvider).remove(workspaceId);
    await ref.read(agentWorkspaceRunStoreProvider).remove(workspaceId);
  }

  AgentWorktreeRuntime get _worktreeRuntime =>
      AgentWorktreeRuntime(_runRemoteGit);

  AgentDeliveryRuntime get _deliveryRuntime =>
      AgentDeliveryRuntime(_runRemoteAgentDelivery);

  Future<AgentTestProcessResult> _runRemoteAgentTest({
    required Host host,
    required String? preferredSessionId,
    required String command,
    required String workingDirectory,
    required Duration timeout,
  }) async {
    SshSessionHandle? handle;
    if (preferredSessionId != null) handle = _sshHandles[preferredSessionId];
    if (handle == null) {
      for (final session in state) {
        if (session.host.id == host.id &&
            session.status == SessionStatus.connected &&
            _sshHandles[session.id] != null) {
          handle = _sshHandles[session.id];
          break;
        }
      }
    }
    if (handle == null) {
      throw StateError('${host.alias}에 연결된 세션이 필요합니다.');
    }

    final remoteCommand = managedPosixCommand(
      command,
      directory: workingDirectory,
    );
    final remoteSession = await handle.client.execute(remoteCommand);
    final stdout = AgentBoundedOutputCollector(
      AgentWorkspaceTestRuntime.maximumOutputCharacters ~/ 2,
    )..listen(remoteSession.stdout);
    final stderr = AgentBoundedOutputCollector(
      AgentWorkspaceTestRuntime.maximumOutputCharacters ~/ 2,
    )..listen(remoteSession.stderr);
    var timedOut = false;
    try {
      await Future.wait([
        remoteSession.done,
        stdout.done,
        stderr.done,
      ]).timeout(timeout);
    } on TimeoutException {
      timedOut = true;
      remoteSession.kill(SSHSignal.TERM);
      try {
        await remoteSession.done.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        remoteSession.kill(SSHSignal.KILL);
      }
      remoteSession.close();
      await stdout.cancel();
      await stderr.cancel();
    }
    return AgentTestProcessResult(
      exitCode: remoteSession.exitCode,
      stdout: stdout.text,
      stderr: stderr.text,
      timedOut: timedOut,
      outputTruncated: stdout.truncated || stderr.truncated,
    );
  }

  Future<AgentWorkspaceRunHandle> _startRemoteAgentWorkspaceRun({
    required Host host,
    required String? preferredSessionId,
    required String command,
    required String workingDirectory,
  }) async {
    SshSessionHandle? handle;
    if (preferredSessionId != null) handle = _sshHandles[preferredSessionId];
    if (handle == null) {
      for (final session in state) {
        if (session.host.id == host.id &&
            session.status == SessionStatus.connected &&
            _sshHandles[session.id] != null) {
          handle = _sshHandles[session.id];
          break;
        }
      }
    }
    if (handle == null) {
      throw StateError('${host.alias}에 연결된 세션이 필요합니다.');
    }
    final remoteCommand = managedPosixCommand(
      command,
      directory: workingDirectory,
    );
    final session = await handle.client.execute(remoteCommand);
    return _RemoteAgentWorkspaceRunHandle(session);
  }

  String _formatAgentTestOutput(AgentTestProcessResult process) {
    final parts = <String>[];
    if (process.timedOut) {
      parts.add('[15분 제한을 넘어 테스트를 종료했습니다.]');
    }
    if (process.stdout.trim().isNotEmpty) parts.add(process.stdout.trimRight());
    if (process.stderr.trim().isNotEmpty) {
      parts.add('[stderr]\n${process.stderr.trimRight()}');
    }
    if (parts.isEmpty) return '(출력 없음)';
    final output = parts.join('\n\n');
    return process.outputTruncated
        ? '[출력이 커서 마지막 일부만 보존했습니다.]\n\n$output'
        : output;
  }

  Future<AgentGitResult> _runRemoteGit({
    required Host host,
    required String? preferredSessionId,
    required List<String> arguments,
    required String? workingDirectory,
  }) async {
    final directory = workingDirectory?.trim();
    SshSessionHandle? handle;
    if (preferredSessionId != null) handle = _sshHandles[preferredSessionId];
    if (handle == null) {
      for (final session in state) {
        if (session.host.id == host.id &&
            session.status == SessionStatus.connected &&
            _sshHandles[session.id] != null) {
          handle = _sshHandles[session.id];
          break;
        }
      }
    }
    if (handle == null) {
      throw StateError('${host.alias}에 연결된 세션이 필요합니다.');
    }
    final command = [
      'git',
      if (directory != null && directory.isNotEmpty) ...[
        '-C',
        _posixWorkingDirectoryArgument(directory),
      ],
      for (final argument in arguments) _quotePosixShellWord(argument),
    ].join(' ');
    final result = await runManagedSshCommand(
      handle.client,
      command,
      timeout: const Duration(seconds: 45),
    );
    return AgentGitResult(
      exitCode: result.exitCode,
      stdout: result.stdout as String,
      stderr: result.stderr as String,
    );
  }

  Future<AgentDeliveryProcessResult> _runRemoteAgentDelivery({
    required Host host,
    required String? preferredSessionId,
    required String executable,
    required List<String> arguments,
    required String? workingDirectory,
    required Duration timeout,
  }) async {
    SshSessionHandle? handle;
    if (preferredSessionId != null) handle = _sshHandles[preferredSessionId];
    if (handle == null) {
      for (final session in state) {
        if (session.host.id == host.id &&
            session.status == SessionStatus.connected &&
            _sshHandles[session.id] != null) {
          handle = _sshHandles[session.id];
          break;
        }
      }
    }
    if (handle == null) {
      throw StateError('${host.alias}에 연결된 세션이 필요합니다.');
    }
    final directory = workingDirectory?.trim();
    final invocation = [
      executable,
      for (final argument in arguments) _quotePosixShellWord(argument),
    ].join(' ');
    final command = directory == null || directory.isEmpty
        ? invocation
        : 'cd ${_posixWorkingDirectoryArgument(directory)} && $invocation';
    final result = await runManagedSshCommand(
      handle.client,
      command,
      timeout: timeout,
    );
    return AgentDeliveryProcessResult(
      exitCode: result.exitCode,
      stdout: result.stdout as String,
      stderr: result.stderr as String,
    );
  }

  Future<Host> _hostForWorktree(AgentWorktreeRecord entry) async {
    for (final session in state) {
      if (session.host.id == entry.hostId) return session.host;
    }
    final host = await ref.read(hostRepositoryProvider).getById(entry.hostId);
    if (host == null) throw StateError('${entry.hostAlias} 호스트 설정을 찾을 수 없습니다.');
    return host;
  }

  /// Agent 세션 실행 직후 worktree가 실제로 만들어졌는지 확인해 기록을 갱신한다.
  ///
  /// worktree는 새 셸이 뜬 뒤 타이핑한 명령이 만들므로 셸 시작·`git worktree
  /// add`·SSH 왕복만큼 늦게 생긴다. 그 전에 [inspectAgentWorktree]를 부르면
  /// 기록이 missing으로 저장되면서 세션 연결(sessionId)까지 지워져, 실행 중인
  /// Agent가 "중단됨"으로 보인다. 그래서 생길 때까지는 존재만 확인하고 기록을
  /// 건드리지 않는다.
  Future<void> _markAgentWorktreeActiveIfResumed(
    SessionInfo session,
    SshSessionHandle handle,
  ) async {
    final workspaceId = session.agentWorkspace?.workspaceId;
    if (workspaceId == null || !handle.resumedPersistentSession) return;
    final store = ref.read(agentWorktreeStoreProvider);
    final entry = await store.find(workspaceId);
    if (entry == null) return;
    await store.upsert(
      entry.copyWith(
        lifecycle: AgentWorktreeLifecycle.active,
        sessionId: session.id,
        lastError: null,
      ),
    );
  }

  Future<void> _markAgentWorktreeStranded(
    String workspaceId,
    String closingSessionId,
  ) async {
    await _agentWorktreeInitialization;
    final stillActive = state.any(
      (session) =>
          session.id != closingSessionId &&
          session.status == SessionStatus.connected &&
          session.agentWorkspace?.workspaceId == workspaceId,
    );
    if (stillActive) return;
    final store = ref.read(agentWorktreeStoreProvider);
    final entry = await store.find(workspaceId);
    if (entry == null) return;
    await store.upsert(
      entry.copyWith(
        lifecycle: AgentWorktreeLifecycle.stranded,
        sessionId: null,
      ),
    );
  }

  AgentShellFlavor _agentShellFlavor(Host host) {
    if (!host.isLocalShell || !Platform.isWindows) {
      return AgentShellFlavor.posix;
    }
    return switch (host.localShellType) {
      LocalShellType.powershell => AgentShellFlavor.powershell,
      LocalShellType.cmd => AgentShellFlavor.cmd,
      LocalShellType.wsl => AgentShellFlavor.posix,
    };
  }

  SessionInfo? _sessionById(String id) {
    for (final session in state) {
      if (session.id == id) return session;
    }
    return null;
  }

  void _changeRemoteWorkingDirectory(
    TerminalEngine engine,
    String workingDirectory,
  ) {
    engine.terminal.textInput(
      'cd ${_posixWorkingDirectoryArgument(workingDirectory)}',
    );
    engine.terminal.keyInput(TerminalKey.enter);
  }

  String _posixWorkingDirectoryArgument(String workingDirectory) {
    if (workingDirectory == '~') return '~';
    if (workingDirectory.startsWith('~/')) {
      return '~/${_quotePosixShellWord(workingDirectory.substring(2))}';
    }
    return _quotePosixShellWord(workingDirectory);
  }

  String _quotePosixShellWord(String value) =>
      "'${value.replaceAll("'", "'\"'\"'")}'";

  String? _cleanWorkingDirectory(String? value) {
    final cleaned = value?.trim();
    return cleaned == null || cleaned.isEmpty ? null : cleaned;
  }

  /// 세션의 현재 작업 디렉터리. 로컬 셸은 OS에서, 원격은 tmux pane 경로나
  /// 셸 통합(OSC 7)·키 입력 추적으로 파악한 값이며 모르면 호스트 설정 폴더로
  /// 돌아간다. 원격 추적값 `~`는 위치를 따라가지 못한 경우가 많으므로 호출자가
  /// 실제 위치로 믿기 전에 확인해야 한다.
  Future<String?> currentWorkingDirectoryOf(String sessionId) async {
    final source = _sessionById(sessionId);
    if (source == null) return null;
    if (source.host.isLocalShell) {
      return await _currentLocalWorkingDirectory(sessionId, source) ??
          _cleanWorkingDirectory(source.host.workingDirectory);
    }
    return await _currentRemoteWorkingDirectory(sessionId, source) ??
        _cleanWorkingDirectory(source.host.workingDirectory);
  }

  /// 원격 셸의 현재 작업 디렉터리를 결정한다.
  ///
  /// 작업 이어가기(tmux) 세션은 별도 exec 채널로 활성 pane의 실제 경로를 읽고
  /// 추적기도 그 값으로 맞춘다. 그 밖의 SSH 세션은 셸 프로세스를 직접 볼 수
  /// 없어 셸 통합(OSC 7)이나 키 입력 추적값을 쓴다(자동완성·히스토리로 `cd`하면
  /// 모름).
  Future<String?> _currentRemoteWorkingDirectory(
    String id,
    SessionInfo source,
  ) async {
    final tracker = _sessionStates[id];
    final sshHandle = _sshHandles[id];
    final persistentName = sshHandle?.persistentSessionName;
    if (sshHandle != null && persistentName != null) {
      final actual = await readRemoteWorkingDirectory(
        persistentName,
        (command) => runManagedSshCommand(
          sshHandle.client,
          command,
          timeout: const Duration(seconds: 3),
        ),
      );
      if (actual != null) {
        tracker?.syncWorkingDirectory(actual);
        return actual;
      }
    }
    return _cleanWorkingDirectory(
      tracker != null
          ? tracker.workingDirectory
          : source.restoredContext?.workingDirectory,
    );
  }

  /// 로컬 셸의 현재 작업 디렉터리를 결정한다.
  ///
  /// 키 입력 추적기는 자동완성·히스토리 뒤에 경로를 잃으므로, 살아 있는
  /// 프로세스가 있으면 OS에서 읽은 값을 우선하고 추적기도 그 값으로 맞춘다.
  /// OS 조회가 불가능하면(Windows, 프로세스 종료) 추적기 값으로 돌아간다.
  Future<String?> _currentLocalWorkingDirectory(
    String id,
    SessionInfo source,
  ) async {
    final tracker = _sessionStates[id];
    final pid = _localShellPids[id];
    if (pid != null) {
      final actual = await readLocalWorkingDirectory(pid);
      if (actual != null) {
        tracker?.syncWorkingDirectory(actual);
        return actual;
      }
    }
    return _cleanWorkingDirectory(
      tracker != null
          ? tracker.workingDirectory
          : source.restoredContext?.workingDirectory,
    );
  }

  /// Android가 Activity/Flutter 상태를 재생성하면 인메모리 세션 목록과 SSH
  /// 소켓은 사라진다. 마지막으로 연결됐던 원격 세션 탭을 복원하고, 이미 핀된
  /// 호스트키가 일치하는 경우에만 자동 재연결한다.
  Future<void> restoreSavedSessions() {
    final restoreFuture = _restoreFuture;
    if (restoreFuture != null) return restoreFuture;
    if (state.isNotEmpty) {
      _restoreCompleted = true;
      return Future<void>.value();
    }
    return _restoreFuture = _restoreSavedSessions().then((_) {
      _restoreCompleted = true;
    });
  }

  Future<void> _restoreSavedSessions() async {
    await _agentWorktreeInitialization;

    // 저장된 세션 값은 저장 당시 기본값 기준이다. 설정을 읽기 전에 만들면
    // 기본값 차이를 세션에서 바꾼 값으로 잘못 판단한다([_newSessionInfo]).
    await ref.read(appSettingsProvider.notifier).loaded;
    final snapshot = await ref.read(sessionRestoreStoreProvider).load();
    if (snapshot == null || state.isNotEmpty) return;
    ref.read(sessionGroupProvider.notifier).restoreFromSnapshot(snapshot);
    ref.read(sessionTabGroupProvider.notifier).restoreFromSnapshot(snapshot);
    if (snapshot.sessions.isEmpty) return;

    final restored = <SessionInfo>[];
    final restoredTimes = <(String, DateTime?, DateTime?)>[];
    final usedIds = <String>{};
    for (final entry in snapshot.sessions) {
      final host = await ref.read(hostRepositoryProvider).getById(entry.hostId);
      if (host == null) continue;
      var id = entry.id;
      if (usedIds.contains(id)) id = _genId();
      usedIds.add(id);
      restoredTimes.add((id, entry.openedAt, entry.lastUsedAt));
      _reserveCounterFor(id);
      final restoredHost = host.isLocalShell
          ? _hostForRestoredLocalSession(host, entry)
          : host;
      // 호스트 설정을 나중에 켰다는 이유만으로 기존 복원 탭 전체를 tmux
      // 세션으로 소급 전환하지 않는다. 저장 당시 이미 원격 세션 ID가 있던
      // 탭만 이어가고, 새 설정은 이후 새 연결/명시적 재시도부터 적용한다.
      final sessionHost =
          !restoredHost.isLocalShell &&
              restoredHost.keepsRemoteSession &&
              entry.remoteSessionId == null
          ? restoredHost.copyWith(
              remoteSessionPersistence: RemoteSessionPersistence.none,
            )
          : restoredHost;
      if (!sessionHost.keepsRemoteSession && entry.remoteSessionId != null) {
        await _queueRemoteSessionTermination(
          sessionHost.id,
          entry.remoteSessionId!,
        );
      }
      final restoredContext = _restoredContextFor(entry, sessionHost);
      final session = _newSessionInfo(
        id,
        sessionHost,
        title: entry.title,
        persona: entry.persona,
        authorizationId: entry.authorizationId,
        terminalPreferences: entry.terminalPreferences,
        terminalDefaults: entry.terminalDefaults,
        restoredContext: restoredContext,
        groupId: entry.groupId,
        tabGroupId: entry.tabGroupId,
        localSessionId: entry.localSessionId,
        remoteSessionId: sessionHost.keepsRemoteSession
            ? entry.remoteSessionId
            : null,
        agentWorkspace: entry.agentWorkspace,
      );
      if (!sessionHost.keepsRemoteSession && entry.localSessionId == null) {
        session.engine.restorePlainText(entry.terminalText);
      }
      _configureSessionTracking(
        id,
        sessionHost,
        session.engine,
        restoredEntry: entry,
      );
      if (sessionHost.isLocalShell && entry.localSessionId != null) {
        _localRecoveryCandidates[id] = entry;
      }
      // 원격 탭은 사용자가 "연결 재개"를 고를 때까지 기다린다
      // ([resumeRestoredSession]). 복원 직후 모든 탭을 동시에 연결하면 tmux
      // 재접속과 화면 복원이 겹쳐 기기가 버벅인다.
      restored.add(
        session.host.isLocalShell
            ? session
            : session.copyWith(
                status: SessionStatus.disconnected,
                resumePending: true,
              ),
      );
    }
    if (restored.isEmpty || state.isNotEmpty) return;

    _restoredSessionIds.addAll(restored.map((s) => s.id));
    // 목록에 넣기 전에 저장된 시각을 넣어야 지금 연 것으로 덮이지 않는다.
    final restoredIds = restored.map((s) => s.id).toSet();
    ref.read(sessionTimesProvider.notifier).restore([
      for (final times in restoredTimes)
        if (restoredIds.contains(times.$1)) times,
    ]);
    state = restored;
    final activeId = snapshot.activeId;
    ref
        .read(activeSessionIdProvider.notifier)
        .set(
          restored.any((s) => s.id == activeId)
              ? activeId
              : _firstSessionIdInGroup(restored, snapshot.activeGroupId) ??
                    restored.first.id,
        );
    _persistOpenSessions();

    for (final session in restored) {
      if (session.host.isLocalShell) {
        unawaited(
          _connectLocalSession(
            session.id,
            session.host,
            session.engine,
            runStartupScript: false,
          ),
        );
      } else {
        if (!session.resumePending) unawaited(_reconnect(session.id));
      }
    }
  }

  /// 실패한 세션을 닫고 같은 호스트로 다시 연결한다. 목록 자리와 탭 그룹
  /// 소속은 그대로 이어받는다. 연결 실패 후 사용자가
  /// 호스트 정보를 수정했을 수 있으므로, 세션 생성 시점에 캡처한 스냅샷이
  /// 아니라 DB에서 최신 호스트를 다시 읽어 연결한다. 호스트가 삭제됐으면
  /// 기존 세션의 호스트로 폴백한다. 생성한 새 sessionId를 반환한다.
  /// 복원 뒤 연결 대기 중인 원격 탭 하나를 사용자가 고른 시점에 연결한다.
  void resumeRestoredSession(String id) {
    final session = _sessionById(id);
    if (session == null || !session.resumePending) return;
    _setResumePending(id, false);
    unawaited(_reconnect(id));
  }

  /// 연결 대기 중인 원격 탭을 모두 연결한다. 한 번에 몇 개씩만 진행해
  /// 복원 직후의 동시 접속 부하를 피한다. 호스트별 동시 제한은 별도로 둔다.
  Future<void> resumeAllRestoredSessions() async {
    final pending = [
      for (final s in state)
        if (s.resumePending) s.id,
    ];
    for (final id in pending) {
      _setResumePending(id, false);
    }
    final gate = ConnectGate(3);
    await Future.wait([
      for (final id in pending)
        () async {
          await gate.acquire();
          try {
            await _reconnect(id);
          } finally {
            gate.release();
          }
        }(),
    ]);
  }

  void _setResumePending(String id, bool pending) {
    state = [
      for (final s in state)
        if (s.id == id) s.copyWith(resumePending: pending) else s,
    ];
  }

  Future<String> retrySession(
    String id, {
    required Future<bool> Function(String, String, String, HostKeyVerdict)
    onHostKey,
    KeyboardInteractivePrompt? onKeyboardInteractive,
  }) async {
    SessionInfo? session;
    for (final s in state) {
      if (s.id == id) session = s;
    }
    if (session == null) return id;

    final latest = await ref
        .read(hostRepositoryProvider)
        .getById(session.host.id);
    final host = latest ?? session.host;

    // 호스트 조회 중 사용자가 정렬·이름 변경·그룹 이동을 하거나 닫았을 수
    // 있으므로 현재 위치와 현재 세션 정보(작업공간·탭 그룹 소속 포함)를 쓴다.
    final index = state.indexWhere((s) => s.id == id);
    if (index < 0) return id;
    final retrying = state[index];
    // 다시 여는 동안에도 탭이 열리고 닫힐 수 있으므로 위치는 인덱스가 아니라
    // 앞쪽·뒤쪽 세션 id 전체로 넘겨 추가하는 시점에 다시 찾게 한다. 아직 있는
    // 마지막 앞쪽 세션 뒤, 없으면 아직 있는 첫 뒤쪽 세션 앞, 모두 없으면 맨
    // 끝이다. 목록 전체 순서로 찾으므로 전역 자리도 지키고, 작업공간 안 순서도
    // 지킨다(다른 작업공간 정렬은 그 작업공간 자리끼리만 바꾼다).
    // 알려진 한계: 그 사이 이웃을 드래그로 옮기면 옮긴 이웃을 따라간다.
    final earlierIds = [for (final s in state.take(index)) s.id];
    final laterIds = [for (final s in state.skip(index + 1)) s.id];
    final title = retrying.title;
    final remoteSessionId = retrying.remoteSessionId;
    // 닫으면 기록이 지워지므로 먼저 본다.
    final fresh = _freshRemoteWork.contains(id);
    // 닫은 뒤 다시 열 때까지 그룹이 비어도(혼자인 멤버) 지우지 않는다.
    final retriedId = await _holdTabGroup(retrying.tabGroupId, () {
      closeSession(id);
      return openSession(
        host,
        onHostKey: onHostKey,
        onKeyboardInteractive: onKeyboardInteractive,
        expectRemoteSession: !fresh,
        title: title,
        groupId: retrying.groupId,
        tabGroupId: retrying.tabGroupId,
        remoteSessionId: remoteSessionId,
        localSessionId: retrying.localSessionId,
        persistentLocal: retrying.localSessionId != null,
        agentWorkspace: retrying.agentWorkspace,
        insertAfterAnyOf: earlierIds,
        insertBeforeAnyOf: laterIds,
      );
    });
    final workspaceId = retrying.agentWorkspace?.workspaceId;
    if (workspaceId != null) {
      final store = ref.read(agentWorktreeStoreProvider);
      final entry = await store.find(workspaceId);
      if (entry != null) {
        await store.upsert(
          entry.copyWith(
            sessionId: retriedId,
            localSessionId: _sessionById(retriedId)?.localSessionId,
            lifecycle:
                _sessionById(retriedId)?.status == SessionStatus.connected
                ? AgentWorktreeLifecycle.active
                : AgentWorktreeLifecycle.stranded,
          ),
        );
      }
    }
    return retriedId;
  }

  /// 호스트에 등록된 시작 스크립트가 있으면 세션 연결 직후 한 번 실행한다.
  /// 자동 재연결 시에는 다시 실행하지 않는다("세션 시작" 시점에만). 여러 줄은
  /// 각 줄을 입력 후 Enter로 순차 실행한다.
  void _runStartupScript(Host host, TerminalEngine engine) {
    final script = host.startupScript?.trim();
    if (script == null || script.isEmpty) return;
    for (final line in script.split(RegExp(r'\r\n|\r|\n'))) {
      engine.terminal.textInput(line);
      engine.terminal.keyInput(TerminalKey.enter);
    }
  }

  void _configureSessionTracking(
    String id,
    Host host,
    TerminalEngine engine, {
    RestoredSessionEntry? restoredEntry,
  }) {
    final tracker = LocalSessionStateTracker(
      host,
      restoredShellType: restoredEntry?.localShellType,
      restoredWorkingDirectory: restoredEntry?.currentWorkingDirectory,
    );
    _sessionStates[id] = tracker;
    engine.onInput = (data) {
      final submitted = data.contains('\r') || data.contains('\n');
      if (submitted) {
        ref.read(sessionActivityProvider.notifier).markTaskSubmitted(id);
      }
      ref
          .read(agentAutopilotProvider.notifier)
          .noteUserInput(id, submitted: submitted);
      final current = _sessionStates[id];
      if (current == null) return;
      if (current.handleInput(data)) {
        _schedulePersistOpenSessions();
      }
    };
    // 셸 통합(OSC 7)이 있으면 키 입력 추측 대신 셸이 보고한 실제 cwd를 쓴다.
    // 자동완성·cd -·tmux 재접속처럼 추적기가 놓치는 이동을 모두 바로잡는다.
    engine.onWorkingDirectoryChange = (path) {
      final current = _sessionStates[id];
      if (current == null || current.workingDirectory == path) return;
      current.syncWorkingDirectory(path);
      _schedulePersistOpenSessions();
    };
  }

  Future<void> _connectLocalSession(
    String id,
    Host host,
    TerminalEngine engine, {
    bool runStartupScript = true,
  }) async {
    final local = ref.read(localTerminalServiceProvider);
    final localId = _sessionById(id)?.localSessionId;
    final result = localId == null
        ? await local.start(
            host: host,
            cols: engine.terminal.viewWidth,
            rows: engine.terminal.viewHeight,
          )
        : await local.startPersistent(
            host: host,
            cols: engine.terminal.viewWidth,
            rows: engine.terminal.viewHeight,
            id: localId,
            create: _newLocalSessions.contains(localId),
          );
    // 연결하는 사이 관리자가 해제될 수 있다(앱 종료, 복원 직후 정리). 그때는
    // 붙일 세션 목록이 없으므로 상태를 건드리지 않는다.
    if (!ref.mounted) {
      if (result case Ok(:final value)) {
        await _releaseOrphanedLocal(value, localId);
      }
      return;
    }
    switch (result) {
      case Ok(:final value):
        if (localId != null) _newLocalSessions.remove(localId);
        final pid = value is LocalProcessSessionHandle ? value.pid : null;
        if (pid != null) {
          _localShellPids[id] = pid;
        } else {
          _localShellPids.remove(id);
        }
        final handle = await _withSessionLogging(id, host, value);
        if (!ref.mounted) {
          await _releaseOrphanedLocal(handle, localId);
          return;
        }
        engine.attach(
          handle,
          onClosed: () => _handleLocalSessionClosed(id, localId, value),
        );
        if (value is DaemonTerminalHandle) {
          try {
            await value.ready.timeout(const Duration(seconds: 30));
          } catch (error) {
            if (ref.mounted) {
              _markError(id, UnknownFailure('로컬 화면 복구 실패: $error'));
            }
            return;
          }
          if (!ref.mounted) return;
        }
        _markStatus(id, SessionStatus.connected);
        _persistOpenSessions();
        final resumed = value is DaemonTerminalHandle && value.resumed;
        if (runStartupScript && !resumed) {
          _runStartupScript(host, engine);
        }
        // 복원한 탭의 셸이 사라져 새로 열렸다(재부팅 등): 지난 작업을 잇는다.
        final recovery = _localRecoveryCandidates.remove(id);
        if (recovery != null && !resumed) {
          unawaited(_recoverLostLocalSession(id, host, engine, recovery));
        }
      case Err(:final failure):
        _markError(id, failure);
        _persistOpenSessions();
    }
  }

  /// 붙이지 못한 로컬 핸들을 정리한다. 이 세션만 소유한 셸은 닫고, 앱과 별도
  /// 수명인 데몬 세션은 다음 복원이 다시 붙도록 로그 기록만 끝낸다.
  Future<void> _releaseOrphanedLocal(
    TerminalSessionHandle handle,
    String? localId,
  ) async {
    if (localId == null) {
      await handle.close();
    } else if (handle is LoggingTerminalSessionHandle) {
      await handle.writer.finish('disconnected');
    }
  }

  void _handleLocalSessionClosed(
    String id,
    String? localId,
    TerminalSessionHandle handle,
  ) {
    if (_closedWith.containsKey(id)) return;
    // 종료된 pid는 다른 프로세스가 재사용할 수 있으므로 더는 묻지 않는다.
    _localShellPids.remove(id);
    if (handle is PersistentLocalProcessSessionHandle &&
        !handle.processExited) {
      // 데몬 연결만 끊겼으면 PTY는 살아 있으므로 재연결할 수 있게 보존한다.
      _markStatus(id, SessionStatus.disconnected);
      _persistOpenSessions();
      return;
    }
    unawaited(_cleanupExitedLocalSession(id, localId));
  }

  Future<void> _cleanupExitedLocalSession(String id, String? localId) async {
    if (localId != null) {
      try {
        await terminateLocalBackgroundSession(localId);
        return;
      } catch (_) {
        // 데몬이 먼저 정리됐거나 앱 로컬 세션이면 탭 정리는 계속한다.
      }
    }
    closeSession(id);
  }

  Future<TerminalSessionHandle> _withSessionLogging(
    String sessionId,
    Host host,
    TerminalSessionHandle handle,
  ) async {
    SessionLogWriter? writer;
    try {
      writer = await ref
          .read(sessionLogRepositoryProvider)
          .start(sessionId: sessionId, host: host);
      _sessionLogIds[sessionId] = writer.id;
      _schedulePersistOpenSessions();
      return LoggingTerminalSessionHandle(inner: handle, writer: writer);
    } catch (e) {
      if (writer != null) {
        unawaited(writer.finish('error'));
      }
      debugPrint('[session-log] 로그 기록을 시작하지 못했습니다: $e');
      return handle;
    }
  }

  /// SSH 출력 스트림이 끊겼을 때 호출. 사용자가 닫은 세션이 아니면
  /// 끊김 상태로 표시하고 자동 재연결을 예약한다.
  ///
  /// 실제 소켓 종료(onDone)로만 도달하는 경로라 테스트에서 이 이벤트를
  /// 시뮬레이션할 수 있도록 노출한다.
  @visibleForTesting
  void handleSessionDropped(String id, {String? reason}) {
    if (_closedWith.containsKey(id)) return;
    SessionInfo? session;
    for (final s in state) {
      if (s.id == id) session = s;
    }
    if (session == null) return;
    // onClosed 콜백과 ping 실패가 레이스할 수 있다. 이미 끊김/재연결
    // 처리 중인 세션이면 중복 drop(타이머 취소, 백오프 재시도 횟수 이중
    // 증가, 이벤트 중복 기록)을 막기 위해 조용히 무시한다.
    if (session.status == SessionStatus.disconnected ||
        session.status == SessionStatus.connecting) {
      return;
    }
    ref
        .read(sessionDiagnosticsProvider.notifier)
        .record(id, SessionEventType.dropped, detail: reason);
    debugPrint('[session] $id 연결 끊김${reason == null ? '' : ': $reason'}');
    _pingMisses.forget(id);
    final staleHandle = _sshHandles.remove(id);
    if (staleHandle != null) unawaited(staleHandle.close());
    _markStatus(id, SessionStatus.disconnected);
    _scheduleReconnect(id);
  }

  void _handleSshSessionClosed(String id, SshSessionHandle handle) {
    if (_closedWith.containsKey(id) || !identical(_sshHandles[id], handle)) {
      return;
    }
    ref
        .read(sessionDiagnosticsProvider.notifier)
        .record(
          id,
          SessionEventType.remoteChannelClosed,
          detail: handle.endDescription,
        );
    if (handle.attachmentFailed) {
      _reconnectTimers.remove(id)?.cancel();
      _sshHandles.remove(id);
      unawaited(handle.close());
      _markError(
        id,
        RemoteSessionFailure(
          'tmux 접속 프로세스가 비정상 종료되었습니다. '
          '원격 작업 종료 여부는 확인되지 않았습니다. '
          '다시 연결로 같은 작업에 재접속할 수 있습니다. '
          '(${handle.endDescription})'
          '${handle.attachmentErrorOutput.isEmpty ? "" : "\n${handle.attachmentErrorOutput}"}',
        ),
      );
      _persistOpenSessions();
      return;
    }
    if (handle.remoteProcessExited) {
      closeSession(id);
      return;
    }
    handleSessionDropped(id, reason: '원격 채널 종료: ${handle.endDescription}');
  }

  void _recordRemoteSessionLaunch(String id, SshSessionHandle handle) {
    if (!handle.isPersistent) return;
    // 서버에 붙었으니 이제부터는 "있어야 할 작업"이다.
    _freshRemoteWork.remove(id);
    ref
        .read(sessionDiagnosticsProvider.notifier)
        .record(
          id,
          handle.resumedPersistentSession
              ? SessionEventType.remoteSessionResumed
              : SessionEventType.remoteSessionCreated,
        );
  }

  /// 앱이 포그라운드로 복귀했을 때 호출. 백그라운드 동안 끊긴 원격 세션은
  /// 백오프 타이머가 Doze로 지연·병합돼 복귀 후에도 한참 끊긴 채로 보일 수
  /// 있다. 그래서 대기 중인 예약을 무시하고 즉시 재연결을 시도한다.
  ///
  /// 이미 연결됐거나 재연결 중인 세션, 사용자가 닫은 세션, 재연결 대상이
  /// 아닌 로컬 셸은 건드리지 않는다. 인증에 한 번 성공했던(=끊김 상태) 세션만
  /// 대상으로 삼아, 초기 인증 실패(error)를 복귀마다 재시도해 계정이 잠기는
  /// 상황을 피한다.
  void reconnectDisconnectedNow() {
    for (final session in state) {
      final id = session.id;
      if (_closedWith.containsKey(id)) continue;
      if (session.host.isLocalShell) continue;
      if (session.status != SessionStatus.disconnected) continue;
      _reconnectTimers.remove(id)?.cancel();
      _reconnectAttempts[id] = 0;
      unawaited(_reconnect(id));
    }
  }

  /// keepalive 박자([KeepalivePulse])가 울릴 때 호출. 연결된 원격 세션마다
  /// SSH keepalive ping을 보내 NAT/서버 유휴 타임아웃을 막는다.
  ///
  /// ping 시간 초과가 연속 두 번이면 끊김 처리한다. 전송 종료 등의 오류는
  /// 즉시 끊김 처리한다. dartssh2 내장 keepalive
  /// (15초)는 별도로 도는데, 백그라운드에서 Dart 타이머가 굶겨질 수 있어
  /// 이 박자가 보증 레이어 역할을 한다.
  Future<void> pingActiveSessions() async {
    // 이전 박자의 ping이 아직 응답을 기다리는 중이면 겹쳐 보내지 않는다.
    if (_pinging) return;
    _pinging = true;
    try {
      final diag = ref.read(sessionDiagnosticsProvider.notifier);
      final targets = <(String, SSHClient)>[];
      for (final session in state) {
        final id = session.id;
        if (_closedWith.containsKey(id)) continue;
        if (session.host.isLocalShell) continue;
        if (session.status != SessionStatus.connected) continue;
        final client = _sshHandles[id]?.client;
        if (client == null) continue;
        targets.add((id, client));
      }
      // 세션마다 순서대로 기다리면 한 연결의 지연이 나머지의 판정까지 미룬다.
      await Future.wait([
        for (final (id, client) in targets) _pingSession(id, client, diag),
      ]);
    } finally {
      _pinging = false;
    }
  }

  Future<void> _pingSession(
    String id,
    SSHClient client,
    SessionDiagnostics diag,
  ) async {
    // A transport can be replaced while its ping is pending. Its late result
    // must not change the new connection's status, miss count or diagnostics.
    bool isCurrentConnection() =>
        ref.mounted &&
        !_closedWith.containsKey(id) &&
        identical(_sshHandles[id]?.client, client);

    try {
      await client.ping().timeout(_pingTimeout);
      if (!isCurrentConnection()) return;
      _pingMisses.recordSuccess(id);
      diag.record(id, SessionEventType.pingSent);
    } on TimeoutException catch (e) {
      if (!isCurrentConnection()) return;
      final dropped = _pingMisses.recordMiss(id);
      final count = dropped ? _pingMisses.threshold : _pingMisses.missesFor(id);
      final progress = '$count/${_pingMisses.threshold}';
      diag.record(id, SessionEventType.pingFailed, detail: '$e ($progress)');
      debugPrint('[keepalive] $id 응답 없음 ($progress)');
      if (dropped) handleSessionDropped(id, reason: 'keepalive 응답 없음');
    } catch (e) {
      if (!isCurrentConnection()) return;
      // 전송이 이미 닫혔다는 오류는 기다릴 필요 없이 끊긴 것이다.
      _pingMisses.forget(id);
      diag.record(id, SessionEventType.pingFailed, detail: '$e');
      handleSessionDropped(id, reason: 'keepalive 실패: $e');
    }
  }

  /// 지수 백오프로 다음 재연결을 예약한다. [_maxReconnectAttempts]를 넘기면
  /// 더 예약하지 않고 멈춘다.
  void _scheduleReconnect(String id) {
    if (_closedWith.containsKey(id)) return;
    final attempt = _reconnectAttempts[id] ?? 0;
    if (attempt >= _maxReconnectAttempts) {
      _reconnectTimers.remove(id)?.cancel();
      ref
          .read(sessionDiagnosticsProvider.notifier)
          .record(
            id,
            SessionEventType.reconnectGaveUp,
            detail: '$_maxReconnectAttempts회 실패 후 자동 재연결 중단',
          );
      return;
    }
    final seconds =
        _reconnectBackoff[attempt.clamp(0, _reconnectBackoff.length - 1)];
    _reconnectAttempts[id] = attempt + 1;
    _reconnectTimers[id]?.cancel();
    _reconnectTimers[id] = Timer(
      Duration(seconds: seconds),
      () => unawaited(_reconnect(id)),
    );
    ref
        .read(sessionDiagnosticsProvider.notifier)
        .record(id, SessionEventType.reconnectScheduled, detail: '${seconds}s');
  }

  /// 끊긴 SSH 세션을 같은 호스트로 다시 연결한다. 호스트키는 이미 핀된
  /// 키(trustedKnown)와 일치할 때만 자동 승인하고, 그 외엔 거부한다.
  Future<void> _reconnect(String id) async {
    _reconnectTimers.remove(id);
    if (_closedWith.containsKey(id)) return;

    SessionInfo? session;
    for (final s in state) {
      if (s.id == id) session = s;
    }
    if (session == null) return;

    if (session.host.authType == HostAuthType.keyboardInteractive) {
      _markError(id, const AuthFailure('추가 인증 응답이 필요합니다. 수동으로 재시도하세요.'));
      _persistOpenSessions();
      return;
    }

    _markStatus(id, SessionStatus.connecting);
    ref
        .read(sessionDiagnosticsProvider.notifier)
        .record(id, SessionEventType.reconnectAttempt);

    final gate = _reconnectGates.putIfAbsent(
      '${session.host.hostname}:${session.host.port}',
      () => ConnectGate(_maxConcurrentReconnectsPerHost),
    );
    await gate.acquire();
    final Result<SshSessionHandle> result;
    try {
      if (_closedWith.containsKey(id) || !state.any((item) => item.id == id)) {
        return;
      }
      final routeResult = await _openSshRoute(session.host);
      final _SshRoute route;
      switch (routeResult) {
        case Ok(:final value):
          route = value;
        case Err(:final failure):
          _recordReconnectFailure(id, 'SSH 경로 준비 실패: ${failure.message}');
          _markStatus(id, SessionStatus.disconnected);
          _scheduleReconnect(id);
          return;
      }
      if (_closedWith.containsKey(id) || !state.any((item) => item.id == id)) {
        return;
      }

      result = await _connectForReconnect(id, session, route);
    } finally {
      gate.release();
    }

    // 재연결 도중 사용자가 닫았거나 세션이 사라졌으면 정리하고 중단.
    if (_closedWith.containsKey(id) || !state.any((s) => s.id == id)) {
      if (result case Ok(:final value)) {
        await _discardHandleOfClosedTab(id, session.host.id, session, value);
      }
      return;
    }
    await _applyReconnectResult(id, session, result);
  }

  /// 연결이 끝났을 때 탭이 이미 닫혀 있던 경우의 뒷정리. "작업 종료"였다면
  /// 그 사이 만들어지거나 다시 붙은 tmux 작업도 끝내고, 그 밖의 의도라면
  /// 전송만 닫아 서버 작업을 그대로 둔다(다른 기기가 쓰고 있을 수 있다).
  /// 더 시도할 필요가 없는 종료 결과. 다른 기기가 보고 있으면 끝내지 않은
  /// 것도 결정된 결과다(나중에 다시 끝내면 그 기기의 화면이 닫힌다).
  static RemoteWorkTermination? _settledTermination(
    RemoteSessionTerminationOutcome outcome,
  ) => switch (outcome) {
    RemoteSessionTerminationOutcome.terminated ||
    RemoteSessionTerminationOutcome.alreadyAbsent =>
      RemoteWorkTermination.terminated,
    RemoteSessionTerminationOutcome.attachedElsewhere =>
      RemoteWorkTermination.keptForOtherDevice,
    RemoteSessionTerminationOutcome.notManaged ||
    RemoteSessionTerminationOutcome.identityMismatch ||
    RemoteSessionTerminationOutcome.failed => null,
  };

  Future<void> _discardHandleOfClosedTab(
    String id,
    String hostId,
    SessionInfo session,
    SshSessionHandle handle,
  ) async {
    final remoteSessionId = session.remoteSessionId;
    if (_closedWith[id] == SessionCloseIntent.terminateRemoteWork &&
        remoteSessionId != null) {
      // 다이얼로그 시점에 이미 예약돼 있다. 여기서 끝냈으면 예약을 지워
      // 다음 연결 때 헛된 kill을 보내지 않는다. 실패는 예약이 처리한다.
      final outcome = await handle.terminatePersistentSession();
      if (_settledTermination(outcome) != null) {
        await _removeQueuedRemoteSessionTermination(hostId, remoteSessionId);
      }
    }
    try {
      await handle.close();
    } catch (_) {
      // 전송이 이미 끊겼을 수 있다. 탭은 이미 닫혔다.
    }
  }

  void _recordReconnectFailure(String id, String message) {
    ref
        .read(sessionDiagnosticsProvider.notifier)
        .record(id, SessionEventType.reconnectFailed, detail: message);
    debugPrint('[reconnect] $id $message');
  }

  Future<Result<SshSessionHandle>> _connectForReconnect(
    String id,
    SessionInfo session,
    _SshRoute route,
  ) {
    final ssh = ref.read(sshServiceProvider);
    return ssh.connect(
      host: session.host,
      cols: session.engine.terminal.viewWidth,
      rows: session.engine.terminal.viewHeight,
      // 자동 재연결은 사용자 개입 없이 일어나므로 이미 핀된 키만 신뢰한다.
      // 콜백은 미지의 키일 때만(trustedNew) 호출되므로 항상 false → 새 키 거부.
      onHostKey: (_, _, _, verdict) async =>
          verdict == HostKeyVerdict.trustedKnown,
      jumpHosts: route.jumpHosts,
      targetSocket: route.targetSocket,
      remoteSessionId: session.remoteSessionId,
      expectRemoteSession: true,
    );
  }

  Future<void> _applyReconnectResult(
    String id,
    SessionInfo session,
    Result<SshSessionHandle> result,
  ) async {
    switch (result) {
      case Ok(:final value):
        _sshHandles[id] = value;
        final handle = await _withSessionLogging(id, session.host, value);
        session.engine.attach(
          handle,
          onClosed: () => _handleSshSessionClosed(id, value),
        );
        _markStatus(
          id,
          SessionStatus.connected,
          fellBackToDirectSsh: value.fellBackToDirectSsh,
        );
        _reconnectAttempts[id] = 0;
        _recordRemoteSessionLaunch(id, value);
        unawaited(_markAgentWorktreeActiveIfResumed(session, value));
        ref
            .read(sessionDiagnosticsProvider.notifier)
            .record(id, SessionEventType.reconnected);
        _persistOpenSessions();
        unawaited(
          _reconcilePendingRemoteSessionTerminations(
            id,
            session.host,
            value,
            currentRemoteSessionId: session.remoteSessionId,
          ),
        );
        if (value.isPersistent && !value.resumedPersistentSession) {
          _runStartupScript(session.host, session.engine);
        }
      case Err(:final failure):
        // 다시 끊김 상태로 두고 백오프 재시도.
        _recordReconnectFailure(id, failure.message);
        _markStatus(id, SessionStatus.disconnected);
        _scheduleReconnect(id);
    }
  }

  String? _cleanTitle(String? title) {
    final cleaned = title?.trim();
    if (cleaned == null || cleaned.isEmpty) return null;
    return cleaned;
  }

  void _markStatus(
    String id,
    SessionStatus status, {
    bool? fellBackToDirectSsh,
  }) {
    // connected 진입 시 연결 시각을 기록(재연결마다 갱신), 그 외엔 비운다.
    final connectedAt = status == SessionStatus.connected
        ? DateTime.now()
        : null;
    state = [
      for (final s in state)
        if (s.id == id)
          s.copyWith(
            status: status,
            connectedAt: connectedAt,
            fellBackToDirectSsh: fellBackToDirectSsh,
          )
        else
          s,
    ];
  }

  void _markError(String id, Failure failure) {
    state = [
      for (final s in state)
        if (s.id == id)
          s.copyWith(
            status: SessionStatus.error,
            error: failure.message,
            failure: failure,
          )
        else
          s,
    ];
  }

  /// 세션을 연 뒤 저장된 호스트 기본값. 세션의 [SessionInfo.host]는 열 때의
  /// 사본이라 이후 바뀐 호스트 기본값을 담고 있지 않다.
  final Map<String, TerminalPreferences> _hostTerminalPreferences = {};

  /// 호스트 기본값이 바뀌었다. 이 호스트의 열린 세션에서 기본값을 따르던
  /// 항목을 새 값으로 바꾼다.
  void updateHostTerminalPreferences(
    String hostId,
    TerminalPreferences preferences,
  ) {
    _hostTerminalPreferences[hostId] = preferences;
    _applyTerminalDefaults(ref.read(appSettingsProvider));
  }

  /// 전역·호스트 기본값을 열린 세션에 반영한다([TerminalPreferences.rebase]).
  void _applyTerminalDefaults(AppSettings global) {
    final next = [
      for (final session in state) _withTerminalDefaults(session, global),
    ];
    var changed = false;
    for (var i = 0; i < next.length; i++) {
      if (!identical(next[i], state[i])) changed = true;
    }
    if (!changed) return;
    state = next;
    _schedulePersistOpenSessions();
  }

  /// 기본값이 그대로면 [session]을 그대로 돌려준다.
  SessionInfo _withTerminalDefaults(SessionInfo session, AppSettings global) {
    final defaults =
        (_hostTerminalPreferences[session.host.id] ??
                session.host.terminalPreferences)
            .resolved(global);
    if (defaults == session.terminalDefaults) return session;
    return session.copyWith(
      terminalPreferences: session.terminalPreferences.rebase(
        from: session.terminalDefaults,
        to: defaults,
      ),
      terminalDefaults: defaults,
    );
  }

  void setTerminalPreferences(
    String id,
    TerminalPreferences preferences, {
    bool persist = true,
  }) {
    state = [
      for (final session in state)
        if (session.id == id)
          session.copyWith(
            terminalPreferences: preferences
                .resolved(
                  session.terminalPreferences.applyTo(
                    ref.read(appSettingsProvider),
                  ),
                )
                .copyWith(scrollbackLines: session.engine.terminal.maxLines),
          )
        else
          session,
    ];
    if (persist) _persistOpenSessions();
  }

  void setPersona(String id, SessionPersona? persona) {
    state = [
      for (final session in state)
        if (session.id == id) session.copyWith(persona: persona) else session,
    ];
    _persistOpenSessions();
  }

  void renameSession(String id, String title) {
    state = [
      for (final s in state)
        if (s.id == id) s.copyWith(title: _cleanTitle(title)) else s,
    ];
    _persistOpenSessions();
  }

  /// 같은 탭 그룹 멤버가 목록에서 이어지도록 첫 멤버 자리에 모은다
  /// ([normalizeSessionPlacements]). 그룹 없는 세션의 상대 순서는 그대로다.
  /// 탭 그룹은 한 작업공간 안에만 있으므로 작업공간별 순서도 유지된다.
  static List<SessionInfo> _withContiguousTabGroups(
    List<SessionInfo> sessions,
  ) {
    if (sessions.every((session) => session.tabGroupId == null)) {
      return sessions;
    }
    final byId = {for (final session in sessions) session.id: session};
    return [
      for (final placement in normalizeSessionPlacements([
        for (final session in sessions)
          SessionPlacement(session.id, session.tabGroupId),
      ]))
        byId[placement.id]!,
    ];
  }

  /// [groupId] 작업공간 세션의 순서와 탭 그룹 소속을 [placements]대로 바꾼다.
  /// [placements]는 그 작업공간의 세션을 빠짐없이 한 번씩 담아야 하며,
  /// 그렇지 않으면(그 사이 세션이 열리거나 닫힌 경우) 무시하고 false를 돌려준다.
  bool arrangeSessionsInGroup(
    String groupId,
    List<SessionPlacement> placements,
  ) {
    final groupSessions = {
      for (final session in state)
        if (session.groupId == groupId) session.id: session,
    };
    final placedIds = placements.map((p) => p.id).toSet();
    if (placedIds.length != placements.length ||
        placedIds.length != groupSessions.length ||
        !placedIds.containsAll(groupSessions.keys)) {
      return false;
    }
    SessionInfo placed(SessionPlacement placement) {
      final session = groupSessions[placement.id]!;
      return session.tabGroupId == placement.tabGroupId
          ? session
          : session.copyWith(tabGroupId: placement.tabGroupId);
    }

    final arranged = placements.map(placed).toList();
    var nextGroupIndex = 0;
    final next = [
      for (final session in state)
        if (session.groupId == groupId) arranged[nextGroupIndex++] else session,
    ];
    var changed = false;
    for (var i = 0; i < next.length && !changed; i++) {
      changed = !identical(next[i], state[i]);
    }
    if (!changed) return true;
    state = next;
    _persistOpenSessions();
    return true;
  }

  /// 세션 목록 밖의 배치 정보(탭 그룹 이름·색·접힘)가 바뀌었을 때 복원
  /// 스냅샷을 곧 다시 저장한다.
  void persistLayoutSoon() => _schedulePersistOpenSessions();

  void moveSessionToGroup(String id, String groupId) {
    if (!ref.read(sessionGroupProvider).contains(groupId)) return;
    final next = <SessionInfo>[];
    var moved = false;
    for (final session in state) {
      if (session.id != id) {
        next.add(session);
        continue;
      }
      if (session.groupId == groupId) return;
      // 탭 그룹은 작업공간 안의 하위 그룹이라 다른 작업공간으로 따라가지 않는다.
      next.add(session.copyWith(groupId: groupId, tabGroupId: null));
      moved = true;
    }
    if (!moved) return;
    state = next;

    final activeGroupId = ref.read(sessionGroupProvider).activeGroupId;
    if (ref.read(activeSessionIdProvider) == id && groupId != activeGroupId) {
      ref
          .read(activeSessionIdProvider.notifier)
          .set(_firstSessionIdInGroup(state, activeGroupId));
    }
    _persistOpenSessions();
  }

  /// 세션을 닫고 자원을 정리한다. active 세션이 닫히면 active-id를 수정한다.
  ///
  /// [intent]는 서버의 작업 이어가기 세션을 어떻게 볼지다. 사용자가 고른
  /// "탭만 닫기"는 [SessionCloseIntent.detachRemoteWork], "작업 종료"는
  /// [terminateAndCloseSession]을 쓴다. 기본값은 아무것도 기록하지 않는
  /// [SessionCloseIntent.discardTab]이라, 내부 정리 경로(재시도, 원격
  /// 프로세스 종료, 작업공간 준비 실패)가 실수로 "사용자가 내려놓음"을
  /// 남기지 않는다.
  void closeSession(
    String id, {
    SessionCloseIntent intent = SessionCloseIntent.discardTab,
  }) {
    _nativeSessionReferences.remove(id);
    final closing = _sessionById(id);
    final workspaceId = closing?.agentWorkspace?.workspaceId;
    if (workspaceId != null) {
      unawaited(_markAgentWorktreeStranded(workspaceId, id));
    }
    // 종료는 terminatePersistentSession이 먼저 기록했을 수 있다. 더 강한
    // 의도를 덮어쓰지 않는다.
    final recorded = _closedWith[id];
    final effective = recorded == SessionCloseIntent.terminateRemoteWork
        ? recorded!
        : intent;
    _closedWith[id] = effective;
    _freshRemoteWork.remove(id);
    _reconnectTimers.remove(id)?.cancel();
    _reconnectAttempts.remove(id);
    _sshHandles.remove(id);
    _sessionStates.remove(id);
    _restoreTextCache.remove(id);
    _restoreTextDirty.remove(id);
    _localShellPids.remove(id);
    _sessionLogIds.remove(id);
    ref.read(sessionActivityProvider.notifier).remove(id);
    ref.read(sessionDiagnosticsProvider.notifier).remove(id);
    _engines.remove(id)?.dispose();
    state = [
      for (final s in state)
        if (s.id != id) s,
    ];
    final activeId = ref.read(activeSessionIdProvider);
    if (activeId == id) {
      final activeGroupId = ref.read(sessionGroupProvider).activeGroupId;
      ref
          .read(activeSessionIdProvider.notifier)
          .set(
            _firstSessionIdInGroup(state, activeGroupId) ??
                (state.isEmpty ? null : state.first.id),
          );
    }
    _persistOpenSessions();
  }

  /// "작업 종료": 서버의 원격 작업을 끝내고 탭을 닫는다. 결과는
  /// [RemoteWorkTermination]으로 돌려주며, 호출자는 예약·실패를 사용자에게
  /// 다르게 알려야 한다.
  Future<RemoteWorkTermination> terminateAndCloseSession(String id) async {
    final outcome = await terminatePersistentSession(id);
    closeSession(id, intent: SessionCloseIntent.terminateRemoteWork);
    return outcome;
  }

  /// 현재 SSH 연결을 사용해 앱 전용 원격 작업을 종료한다.
  ///
  /// 연결이 끊겼거나 종료 명령이 실패하면 다음 연결 때 정리하도록 예약한다
  /// ([RemoteWorkTermination.queued]). 예약 저장까지 실패하면
  /// [RemoteWorkTermination.failed]다. 탭까지 닫으려면
  /// [terminateAndCloseSession]을 쓴다.
  Future<RemoteWorkTermination> terminatePersistentSession(String id) async {
    final session = _sessionById(id);
    if (session == null || !session.host.keepsRemoteSession) {
      return RemoteWorkTermination.terminated;
    }

    // 종료 명령을 보내는 사이 자동 재연결이 끼어들지 않게 먼저 기록한다.
    _closedWith[id] = SessionCloseIntent.terminateRemoteWork;
    _reconnectTimers.remove(id)?.cancel();
    _reconnectAttempts.remove(id);
    final remoteSessionId = session.remoteSessionId;
    // 작업 이어가기 호스트는 항상 id를 받으므로 도달하지 않는다. 끝낼 원격
    // 작업이 없으니 종료된 것과 같다.
    if (remoteSessionId == null) return RemoteWorkTermination.terminated;
    final handle = _sshHandles[id];
    if (handle != null && session.status == SessionStatus.connected) {
      final outcome = await handle.terminatePersistentSession();
      final settled = _settledTermination(outcome);
      if (settled != null) {
        await _removeQueuedRemoteSessionTermination(
          session.host.id,
          remoteSessionId,
        );
        return settled;
      }
      ref
          .read(sessionDiagnosticsProvider.notifier)
          .record(
            id,
            SessionEventType.remoteChannelClosed,
            detail: '연결 중 종료 명령 실패, 다음 연결 때 다시 시도',
          );
    }
    final queued = await _queueRemoteSessionTermination(
      session.host.id,
      remoteSessionId,
    );
    return queued ? RemoteWorkTermination.queued : RemoteWorkTermination.failed;
  }

  Future<Result<List<RemotePersistentSession>>> listRemotePersistentSessions(
    String id,
  ) async {
    final session = _sessionById(id);
    final handle = _sshHandles[id];
    if (session == null ||
        !session.host.keepsRemoteSession ||
        handle == null ||
        session.status != SessionStatus.connected) {
      return const Err(RemoteSessionFailure('연결된 작업 이어가기 세션에서만 볼 수 있습니다.'));
    }
    return ref.read(remoteSessionCatalogProvider).list(handle.client);
  }

  Future<RemoteServerInfo?> remoteServerInfo(String id) async {
    final handle = _sshHandles[id];
    if (handle == null || _sessionById(id)?.status != SessionStatus.connected) {
      return null;
    }
    try {
      final result = await handle.client
          .runWithResult(RemoteServerInfo.command)
          .timeout(const Duration(seconds: 5));
      if (result.exitCode != 0) return null;
      return RemoteServerInfo.parse(
        utf8.decode(result.stdout, allowMalformed: true),
      );
    } catch (_) {
      return null;
    }
  }

  String? currentPersistentSessionName(String id) =>
      _sshHandles[id]?.persistentSessionName;

  Future<String> currentRemoteSessionOwnerId() =>
      ref.read(remoteSessionIdentityStoreProvider).readOrCreate();

  Future<RemoteSessionTerminationOutcome> terminateListedRemoteSession(
    String connectionSessionId,
    RemotePersistentSession remoteSession,
  ) async {
    final connection = _sessionById(connectionSessionId);
    final handle = _sshHandles[connectionSessionId];
    if (connection == null ||
        handle == null ||
        connection.status != SessionStatus.connected ||
        handle.persistentSessionName == remoteSession.name) {
      return RemoteSessionTerminationOutcome.failed;
    }

    final outcome = await ref
        .read(remoteSessionCatalogProvider)
        .terminate(handle.client, persistentSessionName: remoteSession.name);
    if (_settledTermination(outcome) != null) {
      await _removeQueuedRemoteSessionTermination(
        connection.host.id,
        remoteSession.remoteSessionId,
      );
    }
    return outcome;
  }

  /// 보관함의 원격 작업을 앱의 터미널 탭으로 활성화한다.
  ///
  /// 같은 호스트와 원격 작업 ID를 가진 탭이 이미 있으면 해당 그룹과 탭으로
  /// 이동하고, 없을 때만 정확히 그 tmux 작업을 가리키는 새 탭을 연다.
  Future<Result<RemoteSessionActivation>> activateListedRemoteSession(
    String connectionSessionId,
    RemotePersistentSession remoteSession, {
    KeyboardInteractivePrompt? onKeyboardInteractive,
  }) async {
    final connection = _sessionById(connectionSessionId);
    if (connection == null ||
        !connection.host.keepsRemoteSession ||
        connection.status != SessionStatus.connected) {
      return const Err(RemoteSessionFailure('연결된 작업 이어가기 세션이 필요합니다.'));
    }

    final existing = localSessionForRemoteSession(
      connection.host.id,
      remoteSession.remoteSessionId,
    );
    if (existing != null) {
      _activateSession(existing);
      return Ok(
        RemoteSessionActivation(
          sessionId: existing.id,
          kind: RemoteSessionActivationKind.switchedToExistingTab,
        ),
      );
    }

    final sessionId = await openSession(
      connection.host,
      groupId: connection.groupId,
      remoteSessionId: remoteSession.remoteSessionId,
      title: _remoteSessionTitle(connection.host.alias, remoteSession),
      // 보관함을 불러온 연결과 같은 호스트이므로 키가 이미 핀되어 있어야 한다.
      // 그 사이 키가 사라지거나 바뀌었다면 모달 밖에서 암묵적으로 승인하지
      // 않고 새 탭의 연결 오류로 안전하게 노출한다.
      onHostKey: (_, _, _, _) async => false,
      onKeyboardInteractive: onKeyboardInteractive,
    );
    final opened = _sessionById(sessionId);
    if (opened == null) {
      return const Err(RemoteSessionFailure('서버 작업 탭을 만들지 못했습니다.'));
    }
    _activateSession(opened);
    if (opened.status != SessionStatus.connected) {
      return Err(
        opened.failure ??
            RemoteSessionFailure(opened.error ?? '서버 작업에 연결하지 못했습니다.'),
      );
    }
    return Ok(
      RemoteSessionActivation(
        sessionId: sessionId,
        kind: RemoteSessionActivationKind.openedNewTab,
      ),
    );
  }

  SessionInfo? localSessionForRemoteSession(
    String hostId,
    String remoteSessionId,
  ) {
    for (final session in state) {
      if (session.host.id == hostId &&
          session.remoteSessionId == remoteSessionId) {
        return session;
      }
    }
    return null;
  }

  void _activateSession(SessionInfo session) {
    ref.read(sessionGroupProvider.notifier).setActive(session.groupId);
    ref.read(activeSessionIdProvider.notifier).set(session.id);
  }

  static String _remoteSessionTitle(
    String hostAlias,
    RemotePersistentSession remoteSession,
  ) {
    return remoteSession.title ?? '$hostAlias · ${remoteSession.displayName}';
  }

  Future<bool> _queueRemoteSessionTermination(
    String hostId,
    String remoteSessionId,
  ) async {
    try {
      await ref
          .read(remoteSessionCleanupStoreProvider)
          .enqueue(
            PendingRemoteSessionTermination(
              hostId: hostId,
              remoteSessionId: remoteSessionId,
              queuedAt: DateTime.now(),
            ),
          );
      return true;
    } catch (error, stackTrace) {
      // 탭을 닫는 흐름은 막지 않지만, 서버에 작업이 남는다는 사실은 호출자가
      // 사용자에게 알려야 하므로 실패를 돌려주고 기록한다.
      appErrorReporter.report(
        error,
        stackTrace,
        source: 'remote-session-cleanup',
        context: '종료 요청 저장 실패, 서버 작업이 남을 수 있음',
      );
      return false;
    }
  }

  Future<void> _removeQueuedRemoteSessionTermination(
    String hostId,
    String remoteSessionId,
  ) async {
    try {
      await ref
          .read(remoteSessionCleanupStoreProvider)
          .remove(hostId: hostId, remoteSessionId: remoteSessionId);
    } catch (error, stackTrace) {
      // 다음 연결 때 헛된 kill 한 번으로 끝나지만, 왜 남았는지는 기록한다.
      appErrorReporter.report(
        error,
        stackTrace,
        source: 'remote-session-cleanup',
        context: '처리한 종료 요청 삭제 실패',
      );
    }
  }

  Future<void> _reconcilePendingRemoteSessionTerminations(
    String connectionSessionId,
    Host host,
    SshSessionHandle handle, {
    required String? currentRemoteSessionId,
  }) async {
    final store = ref.read(remoteSessionCleanupStoreProvider);
    final catalog = ref.read(remoteSessionCatalogProvider);
    for (final entry in await store.forHost(host.id)) {
      if (entry.remoteSessionId == currentRemoteSessionId) continue;
      String persistentSessionName;
      try {
        persistentSessionName = TmuxRemoteTerminalLauncher.sessionNameFor(
          entry.remoteSessionId,
        );
      } on ArgumentError {
        await store.remove(
          hostId: entry.hostId,
          remoteSessionId: entry.remoteSessionId,
        );
        continue;
      }

      final outcome = await catalog.terminate(
        handle.client,
        persistentSessionName: persistentSessionName,
      );
      switch (outcome) {
        case RemoteSessionTerminationOutcome.terminated:
        case RemoteSessionTerminationOutcome.alreadyAbsent:
          await store.remove(
            hostId: entry.hostId,
            remoteSessionId: entry.remoteSessionId,
          );
        case RemoteSessionTerminationOutcome.notManaged:
        case RemoteSessionTerminationOutcome.identityMismatch:
          // 같은 이름의 비관리 세션으로 바뀌었다면 절대 종료하지 않고 대기
          // 항목만 버린다. 반복 시도보다 타인의 작업을 건드리지 않는 것이 우선이다.
          debugPrint(
            '[remote-session-cleanup] $connectionSessionId 소유권 확인 실패: '
            '${entry.remoteSessionId}',
          );
          await store.remove(
            hostId: entry.hostId,
            remoteSessionId: entry.remoteSessionId,
          );
        case RemoteSessionTerminationOutcome.attachedElsewhere:
          // 그사이 다른 기기가 이 작업을 열었다. 나중에 끝내면 그 기기의
          // 화면이 닫히므로 예약을 버린다.
          debugPrint(
            '[remote-session-cleanup] $connectionSessionId 다른 기기가 사용 중이라 '
            '종료하지 않음: ${entry.remoteSessionId}',
          );
          await store.remove(
            hostId: entry.hostId,
            remoteSessionId: entry.remoteSessionId,
          );
        case RemoteSessionTerminationOutcome.failed:
          // 일시 실패는 다음 연결에서 다시 시도한다.
          break;
      }
    }
  }

  static final _generatedIdPattern = RegExp(r'^s(\d+)$');

  void _reserveCounterFor(String id) {
    final match = _generatedIdPattern.firstMatch(id);
    if (match == null) return;
    final index = int.tryParse(match.group(1)!);
    if (index == null) return;
    if (_counter <= index) _counter = index + 1;
  }

  Future<void> persistOpenSessionsForRestore() {
    _persistTimer?.cancel();
    _persistTimer = null;
    // 앱이 내려가거나 끝날 때는 출력 알림을 거치지 않은 쓰기까지 담도록 모든
    // 화면을 다시 읽는다.
    _restoreTextCache.clear();
    return _saveOpenSessionsSnapshot();
  }

  void _schedulePersistOpenSessions() {
    _persistTimer?.cancel();
    _persistTimer = Timer(
      const Duration(milliseconds: 500),
      _persistOpenSessions,
    );
  }

  /// 출력으로 화면만 바뀐 경우. 이미 예약된 저장이 있으면 그대로 두고(더 이른
  /// 구조 변경 저장 포함), 없으면 [_outputPersistDelay] 뒤에 한 번 저장한다.
  /// 디바운스가 아니라서 출력이 쉬지 않고 이어져도 저장이 밀리지 않는다.
  void _schedulePersistAfterOutput() {
    _persistTimer ??= Timer(_outputPersistDelay, _persistOpenSessions);
  }

  void _persistOpenSessions() {
    _persistTimer?.cancel();
    _persistTimer = null;
    unawaited(_saveOpenSessionsSnapshot());
  }

  Future<void> _saveOpenSessionsSnapshot() {
    // 시작 직후 lifecycle 이벤트가 복원보다 먼저 오면 빈 목록으로 기존
    // 스냅샷을 덮어쓸 수 있다. 복원 전에는 빈 상태를 저장하지 않는다.
    if (!_restoreCompleted && state.isEmpty) return Future<void>.value();
    ref
        .read(sessionTimesProvider.notifier)
        .sync(state.map((session) => session.id));
    final times = ref.read(sessionTimesProvider);
    final snapshot = SessionRestoreSnapshot(
      activeId: ref.read(activeSessionIdProvider),
      groups: ref.read(sessionGroupProvider).groups,
      activeGroupId: ref.read(sessionGroupProvider).activeGroupId,
      tabGroups: ref.read(sessionTabGroupProvider).groups,
      sessions: [
        for (final session in state)
          if (!_closedWith.containsKey(session.id) &&
              session.status != SessionStatus.error &&
              session.appId == null)
            RestoredSessionEntry(
              authorizationId: session.authorizationId,
              id: session.id,
              hostId: session.host.id,
              title: session.title,
              persona: session.persona,
              terminalPreferences: session.terminalPreferences,
              terminalDefaults: session.terminalDefaults,
              groupId: session.groupId,
              tabGroupId: session.tabGroupId,
              remoteSessionId: session.remoteSessionId,
              localSessionId: session.localSessionId,
              agentWorkspace: session.agentWorkspace,
              terminalText: _terminalTextForRestore(session),
              currentWorkingDirectory:
                  _sessionStates[session.id]?.workingDirectory ??
                  session.restoredContext?.workingDirectory,
              localShellType: session.host.isLocalShell
                  ? _sessionStates[session.id]?.shellType
                  : null,
              sessionLogId: _logIdForRestore(session),
              historyPromptDismissed: _historyPromptDismissedForRestore(
                session,
              ),
              historyPromptCompleted: _historyPromptCompletedForRestore(
                session,
              ),
              pathPromptDismissed: _pathPromptDismissedForRestore(session),
              pathPromptCompleted: _pathPromptCompletedForRestore(session),
              openedAt: times[session.id]?.openedAt,
              lastUsedAt: times[session.id]?.lastUsedAt,
            ),
      ],
    );
    return ref.read(sessionRestoreStoreProvider).save(snapshot);
  }

  String? _firstSessionIdInGroup(List<SessionInfo> sessions, String groupId) {
    for (final session in sessions) {
      if (session.groupId == groupId) return session.id;
    }
    return null;
  }

  /// 세션이 지금 기록 중인 로그 id. 복원된 세션이라 아직 새 로그가 없으면
  /// 이전 로그 id로 대신한다. AI Chat이 스크롤 밖 출력을 읽을 때 쓴다.
  String? logIdOf(String sessionId) {
    final live = _sessionLogIds[sessionId];
    if (live != null) return live;
    for (final session in state) {
      if (session.id == sessionId) return session.restoredContext?.logId;
    }
    return null;
  }

  String? _logIdForRestore(SessionInfo session) {
    final context = session.restoredContext;
    if (context != null &&
        (context.shouldOfferSummary || context.shouldOfferPathRestore)) {
      return context.logId;
    }
    return _sessionLogIds[session.id] ?? session.restoredContext?.logId;
  }

  bool _historyPromptDismissedForRestore(SessionInfo session) {
    final context = session.restoredContext;
    if (context == null || !context.summaryPromptDismissed) return false;
    return _logIdForRestore(session) == context.logId;
  }

  bool _historyPromptCompletedForRestore(SessionInfo session) {
    final context = session.restoredContext;
    if (context == null || !context.summaryPromptCompleted) return false;
    return _logIdForRestore(session) == context.logId;
  }

  bool _pathPromptDismissedForRestore(SessionInfo session) {
    final context = session.restoredContext;
    if (context == null || !context.pathPromptDismissed) return false;
    return _logIdForRestore(session) == context.logId;
  }

  bool _pathPromptCompletedForRestore(SessionInfo session) {
    final context = session.restoredContext;
    if (context == null || !context.pathPromptCompleted) return false;
    return _logIdForRestore(session) == context.logId;
  }

  RestoredSessionContext? _restoredContextFor(
    RestoredSessionEntry entry,
    Host restoredHost,
  ) {
    // tmux가 실제 화면과 작업 디렉터리를 복원하므로 과거 평문 화면이나 AI
    // 복원 제안을 겹쳐 보여 주지 않는다.
    if (restoredHost.keepsRemoteSession) return null;
    final logId = entry.sessionLogId?.trim();
    final workingDirectory = restoredHost.isLocalShell
        ? _validRestoredWorkingDirectory(
            restoredHost.localShellType,
            entry.currentWorkingDirectory,
          )
        : entry.currentWorkingDirectory?.trim();
    if ((logId == null || logId.isEmpty) &&
        (workingDirectory == null || workingDirectory.isEmpty)) {
      return null;
    }
    return RestoredSessionContext(
      logId: logId == null || logId.isEmpty ? null : logId,
      workingDirectory: workingDirectory == null || workingDirectory.isEmpty
          ? null
          : workingDirectory,
      summaryPromptDismissed: entry.historyPromptDismissed,
      summaryPromptCompleted: entry.historyPromptCompleted,
      pathPromptDismissed: entry.pathPromptDismissed,
      pathPromptCompleted: entry.pathPromptCompleted,
    );
  }

  void markRestoreSummaryDismissed(String id) {
    final currentLogId = _sessionLogIds[id];
    _updateRestoredContext(
      id,
      (context) => context.copyWith(
        logId: currentLogId ?? context.logId,
        summaryPromptDismissed: true,
      ),
    );
  }

  void markRestoreSummaryCompleted(String id) {
    _updateRestoredContext(id, (context) {
      final next = context.copyWith(summaryPromptCompleted: true);
      return next.hasWorkingDirectory ? next : null;
    });
  }

  void markRestorePathDismissed(String id) {
    _updateRestoredContext(id, (_) => null);
  }

  void markRestorePathCompleted(String id) {
    _updateRestoredContext(id, (_) => null);
  }

  void _updateRestoredContext(
    String id,
    RestoredSessionContext? Function(RestoredSessionContext context) update,
  ) {
    state = [
      for (final s in state)
        if (s.id == id && s.restoredContext != null)
          s.copyWith(restoredContext: update(s.restoredContext!))
        else
          s,
    ];
    _persistOpenSessions();
  }

  String? _terminalTextForRestore(SessionInfo session) {
    if (session.host.keepsRemoteSession) return null;
    final id = session.id;
    if (!_restoreTextDirty.remove(id) && _restoreTextCache.containsKey(id)) {
      return _restoreTextCache[id];
    }
    return _restoreTextCache[id] = _readTerminalTextForRestore(session);
  }

  String? _readTerminalTextForRestore(SessionInfo session) {
    const maxLines = 300;
    const maxChars = 20000;
    final text = session.engine.recentPlainText(maxLines: maxLines).trimRight();
    if (text.isEmpty) return null;
    if (text.length <= maxChars) return text;
    final start = text.length - maxChars;
    final lineStart = text.indexOf('\n', start);
    if (lineStart < 0 || lineStart + 1 >= text.length) {
      return text.substring(start);
    }
    return text.substring(lineStart + 1);
  }

  Host _hostForRestoredLocalSession(Host host, RestoredSessionEntry entry) {
    final shellType = entry.localShellType ?? host.localShellType;
    final workingDirectory =
        _validRestoredWorkingDirectory(
          shellType,
          entry.currentWorkingDirectory,
        ) ??
        _validRestoredWorkingDirectory(shellType, host.workingDirectory);
    return host.copyWith(
      localShellType: shellType,
      workingDirectory: workingDirectory,
    );
  }

  /// 재부팅 등으로 데몬의 셸이 사라져 새 셸로 연 로컬 세션을 잇는다.
  ///
  /// 지난 화면을 흐리게 다시 보여 주고 구분선을 그은 뒤, 세션 로그로 만든
  /// 규칙 기반 계획([SessionRecoveryPlan])대로 작업 폴더로 이동하고 개발
  /// 환경(conda·venv·nvm 등)을 다시 켠다. 요약은 터미널 위 카드로 보여 준다.
  Future<void> _recoverLostLocalSession(
    String id,
    Host host,
    TerminalEngine engine,
    RestoredSessionEntry entry,
  ) async {
    final previousScreen = entry.terminalText?.trimRight();
    final notice = StringBuffer();
    final terminal = engine.terminal;
    if (terminal.buffer.cursorX != 0) notice.write('\r\n');
    if (previousScreen != null && previousScreen.isNotEmpty) {
      final normalized = previousScreen
          .replaceAll('\r\n', '\n')
          .replaceAll('\r', '\n')
          .replaceAll('\n', '\r\n');
      notice.write('\x1b[2m$normalized\x1b[0m\r\n');
    }
    notice.write('\x1b[2m── 이전 셸이 종료되어(재부팅 등) 새 셸에서 이어 갑니다 ──\x1b[0m\r\n');
    terminal.write(notice.toString());

    var log = '';
    final logId = entry.sessionLogId?.trim();
    if (logId != null && logId.isNotEmpty) {
      try {
        log = await ref
            .read(sessionLogRepositoryProvider)
            .readPlainTextTailById(logId, maxLines: 3000);
      } catch (_) {
        // 로그를 못 읽어도 저장된 작업 폴더로는 잇는다.
      }
    }
    if (!ref.mounted || _sessionById(id) == null) return;
    final directory = _validRestoredWorkingDirectory(
      host.localShellType,
      entry.currentWorkingDirectory,
    );
    final plan = SessionRecoveryPlan.fromLog(log, workingDirectory: directory);
    final command = plan.autoCommand(
      SessionRecoveryPlan.shellFor(host, windows: Platform.isWindows),
    );
    if (command != null) {
      // 셸이 프롬프트를 띄운 뒤에 친다. 시작 스크립트가 느린 셸(conda init
      // 등)에서 미리 친 입력이 버려지거나 섞이지 않게 한다.
      await _waitForQuietPrompt(engine);
      if (!ref.mounted || _sessionById(id)?.status != SessionStatus.connected) {
        return;
      }
      terminal.textInput('$command\r');
    }
    if (plan.isEmpty && command == null) return;
    ref
        .read(sessionRecoveriesProvider.notifier)
        .put(
          id,
          SessionRecovery(
            plan: plan,
            ranCommand: command,
            logId: logId == null || logId.isEmpty ? null : logId,
          ),
        );
    // 폴더는 이미 옮겼으므로 AI Chat의 폴더 복원 제안은 다시 하지 않는다.
    if (command != null) {
      _updateRestoredContext(
        id,
        (context) => context.copyWith(pathPromptCompleted: true),
      );
    }
  }

  /// 출력이 잠시 멈출 때까지(최대 6초) 기다린다. 새 셸이 프롬프트를 그렸다는
  /// 근사치다.
  static Future<void> _waitForQuietPrompt(TerminalEngine engine) async {
    final terminal = engine.terminal;
    var changed = DateTime.now();
    void touch() => changed = DateTime.now();
    terminal.addListener(touch);
    try {
      final deadline = DateTime.now().add(const Duration(seconds: 6));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (DateTime.now().difference(changed) >=
            const Duration(milliseconds: 600)) {
          return;
        }
      }
    } finally {
      terminal.removeListener(touch);
    }
  }

  String? _validRestoredWorkingDirectory(
    LocalShellType shellType,
    String? value,
  ) {
    final cleaned = value?.trim();
    if (cleaned == null || cleaned.isEmpty) return null;
    if (Platform.isWindows && shellType == LocalShellType.wsl) {
      return LocalShellPaths.wslWorkingDirectoryForState(cleaned);
    }
    return Directory(cleaned).existsSync() ? cleaned : null;
  }
}

class _ManagedAgentWorkspaceRun {
  _ManagedAgentWorkspaceRun({
    required this.handle,
    required this.record,
    required this.store,
  });

  static const int maximumOutputCharacters = 240000;

  final AgentWorkspaceRunHandle handle;
  final AgentWorkspaceRunStore store;
  AgentWorkspaceRunRecord record;
  StreamSubscription<String>? stdoutSubscription;
  StreamSubscription<String>? stderrSubscription;
  Future<void>? stdoutDone;
  Future<void>? stderrDone;
  Timer? persistTimer;
  String urlTail = '';
  bool stopRequested = false;
  final Completer<void> completed = Completer<void>();
}

class _RemoteAgentWorkspaceRunHandle implements AgentWorkspaceRunHandle {
  _RemoteAgentWorkspaceRunHandle(this._session);

  final SSHSession _session;
  bool _stopping = false;

  @override
  Stream<List<int>> get stdout => _session.stdout;

  @override
  Stream<List<int>> get stderr => _session.stderr;

  @override
  Future<int?> get done async {
    await _session.done;
    return _session.exitCode;
  }

  @override
  Future<void> stop() async {
    if (_stopping) return;
    _stopping = true;
    _session.kill(SSHSignal.TERM);
    try {
      await _session.done.timeout(const Duration(seconds: 3));
    } catch (_) {
      _session.close();
    }
  }
}

class _SshRoute {
  const _SshRoute({this.jumpHosts = const [], this.targetSocket});

  final List<Host> jumpHosts;

  /// Kubernetes 릴레이처럼 마지막 홉의 스트림을 대신 여는 전송. null이면 기본.
  final SshTargetSocketOpener? targetSocket;
}
