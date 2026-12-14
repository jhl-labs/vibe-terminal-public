import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_chat_draft_notifier.dart';
import 'agent_models.dart';

/// 세션 목록에서 보이는, 한 세션과 Agent Chat 실행의 연결 상태.
///
/// Agent Chat이 어느 세션을 맡아 무엇을 하고 있는지 패널을 열지 않고도
/// 세션 목록에서 알 수 있게 한다.
class AgentSessionLink {
  const AgentSessionLink({
    required this.phase,
    required this.needsApproval,
    this.roleLabel,
    this.lastInstruction,
  });

  final SessionTaskPhase phase;

  /// 이 세션에 보낼 입력이 사용자 승인을 기다리고 있다.
  final bool needsApproval;
  final String? roleLabel;
  final String? lastInstruction;

  String get phaseLabel {
    if (needsApproval) return '승인 대기';
    return switch (phase) {
      SessionTaskPhase.idle => '대기',
      SessionTaskPhase.dispatched => '지시 전달',
      SessionTaskPhase.working => '작업 중',
      SessionTaskPhase.done => '완료',
      SessionTaskPhase.error => '오류',
      SessionTaskPhase.waitingInput => '입력 대기',
    };
  }

  /// 사용자가 들여다봐야 하는 상태.
  bool get needsAttention =>
      needsApproval ||
      phase == SessionTaskPhase.error ||
      phase == SessionTaskPhase.waitingInput;

  String get tooltip {
    final role = roleLabel;
    final instruction = lastInstruction?.trim();
    return [
      'Agent Chat · ${role == null || role.isEmpty ? '' : '$role · '}$phaseLabel',
      if (instruction != null && instruction.isNotEmpty)
        instruction.length > 120
            ? '${instruction.substring(0, 120)}…'
            : instruction,
    ].join('\n');
  }

  @override
  bool operator ==(Object other) =>
      other is AgentSessionLink &&
      other.phase == phase &&
      other.needsApproval == needsApproval &&
      other.roleLabel == roleLabel &&
      other.lastInstruction == lastInstruction;

  @override
  int get hashCode =>
      Object.hash(phase, needsApproval, roleLabel, lastInstruction);
}

/// 진행 중인 Agent Chat 실행이 [sessionId]를 맡고 있으면 그 연결 상태를,
/// 아니면 null을 돌려준다. 끝난 실행은 목록에 남기지 않는다.
AgentSessionLink? agentSessionLinkFor(AgentLoopState loop, String sessionId) {
  if (!loop.isRunning || !loop.allowedSessionIds.contains(sessionId)) {
    return null;
  }
  final task = loop.sessionTasks[sessionId];
  return AgentSessionLink(
    phase: task?.phase ?? SessionTaskPhase.idle,
    needsApproval: loop.pendingApproval?.sessionId == sessionId,
    roleLabel: (task?.role ?? loop.sessionRoles[sessionId])?.label,
    lastInstruction: task?.lastInstruction,
  );
}

/// 다른 화면(세션 목록·AI Chat)이 Agent Chat에 넘긴, 다음 목표가 맡을 세션.
///
/// Agent Chat은 세션 범위를 고르는 창을 열 때 이 세션들을 미리 골라 두고
/// 값을 지운다.
class AgentScopeHint extends Notifier<List<String>?> {
  @override
  List<String>? build() => null;

  void set(List<String> sessionIds) =>
      state = sessionIds.isEmpty ? null : List.unmodifiable(sessionIds);

  /// 값을 꺼내고 지운다.
  List<String>? take() {
    final value = state;
    if (value != null) state = null;
    return value;
  }
}

final agentScopeHintProvider = NotifierProvider<AgentScopeHint, List<String>?>(
  AgentScopeHint.new,
);

/// Agent Chat에 목표 초안과 맡길 세션을 넘긴다. 패널을 여는 것은 호출자가
/// 한다.
void prepareAgentChatHandoff(
  WidgetRef ref, {
  String? goal,
  List<String> sessionIds = const [],
}) {
  final text = goal?.trim();
  if (text != null && text.isNotEmpty) {
    ref.read(agentChatDraftProvider.notifier).set(text);
  }
  ref.read(agentScopeHintProvider.notifier).set(sessionIds);
}
