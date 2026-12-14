import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../agent/agent_models.dart';
import '../../agent/agent_session_link.dart';
import '../../app/theme.dart';
import '../../session/session.dart';
import '../../session/session_attention.dart';
import '../../state/providers.dart' show AiChatActivity;
import '../common/activity_clock.dart';

/// 세션 연결 상태 색. 세션 레일·접힌 패널·정보 툴팁이 같은 색을 쓴다.
Color sessionStatusColor(SessionStatus status) => switch (status) {
  SessionStatus.connecting => VibeColors.statusConnecting,
  SessionStatus.connected => VibeColors.statusConnected,
  SessionStatus.disconnected => VibeColors.statusDisconnected,
  SessionStatus.error => VibeColors.statusError,
};

String sessionStatusLabel(SessionStatus status) => switch (status) {
  SessionStatus.connecting => '연결 중',
  SessionStatus.connected => '연결됨',
  SessionStatus.disconnected => '연결 끊김',
  SessionStatus.error => '오류',
};

extension SessionAttentionStateStyle on SessionAttentionState {
  String get label => switch (this) {
    SessionAttentionState.idle => '대기',
    SessionAttentionState.working => '작업 중',
    SessionAttentionState.done => '완료 · 미확인',
    SessionAttentionState.blocked => '입력 필요',
  };

  IconData get icon => switch (this) {
    SessionAttentionState.idle => Icons.circle,
    SessionAttentionState.working => Icons.sync,
    SessionAttentionState.done => Icons.check_circle_outline,
    SessionAttentionState.blocked => Icons.error_outline,
  };

  Color get color => switch (this) {
    SessionAttentionState.idle => VibeColors.statusConnected,
    SessionAttentionState.working => VibeColors.accent,
    SessionAttentionState.done => VibeColors.accent,
    SessionAttentionState.blocked => VibeColors.statusError,
  };
}

/// 세션이 작업 중(busy)일 때 보여주는 작은 회전 인디케이터.
class SessionBusyIndicator extends StatelessWidget {
  const SessionBusyIndicator({super.key, this.size = 13, this.padding = 4});

  final double size;
  final double padding;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: padding),
      child: Tooltip(
        message: '작업 중',
        child: SizedBox(
          width: size,
          height: size,
          child: const ActivitySpinner(color: VibeColors.accent),
        ),
      ),
    );
  }
}

/// Agent 세션의 상태 표시: 대기(초록 점)·작업 중(스피너)·완료·입력 필요.
class AgentAttentionIndicator extends StatelessWidget {
  const AgentAttentionIndicator({
    super.key,
    required this.state,
    this.agentHint,
    this.size = 15,
    this.padding = 4,
  });

  final SessionAttentionState state;
  final String? agentHint;
  final double size;
  final double padding;

  @override
  Widget build(BuildContext context) {
    if (state == SessionAttentionState.working) {
      return SessionBusyIndicator(size: size - 2, padding: padding);
    }
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: padding),
      child: Tooltip(
        message: '${agentHint ?? 'SESSION'} · ${state.label}',
        child: Icon(state.icon, size: size, color: state.color),
      ),
    );
  }
}

/// AI Chat 진행 상태 표시: 생각 중(맥동하는 ✦)·새 답변·실패.
///
/// 패널은 지금 보고 있는 세션의 대화만 보여 주므로, 다른 세션에 보낸 질문의
/// 진행과 답변 도착은 레일에서 이 표시로 알린다. Agent 상태(청록)와 구분되게
/// 보조색(파랑)을 쓴다.
class AiChatActivityIndicator extends StatelessWidget {
  const AiChatActivityIndicator({
    super.key,
    required this.activity,
    this.size = 14,
    this.padding = 3,
  });

  final AiChatActivity activity;
  final double size;
  final double padding;

  static String labelOf(AiChatActivity activity) => switch (activity) {
    AiChatActivity.thinking => 'AI Chat · 답변 생각 중',
    AiChatActivity.replied => 'AI Chat · 새 답변 도착',
    AiChatActivity.failed => 'AI Chat · 요청 실패',
  };

  @override
  Widget build(BuildContext context) {
    final icon = switch (activity) {
      AiChatActivity.thinking => _ThinkingSparkle(size: size),
      AiChatActivity.replied => Icon(
        Icons.mark_chat_unread_outlined,
        size: size,
        color: VibeColors.secondary,
      ),
      AiChatActivity.failed => Icon(
        Icons.sms_failed_outlined,
        size: size,
        color: VibeColors.statusError,
      ),
    };
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: padding),
      child: Tooltip(
        message: labelOf(activity),
        child: Semantics(label: labelOf(activity), child: icon),
      ),
    );
  }
}

/// [activityClock]에 맞춰 밝기가 오르내리는 ✦. 60fps 티커를 쓰지 않는다.
class _ThinkingSparkle extends StatelessWidget {
  const _ThinkingSparkle({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    final icon = Icon(
      Icons.auto_awesome,
      size: size,
      color: VibeColors.secondary,
    );
    if (!activityAnimationsEnabled(context)) return icon;
    return RepaintBoundary(
      child: ValueListenableBuilder<double>(
        valueListenable: activityClock,
        child: icon,
        builder: (context, t, child) => Opacity(
          // 0.35 ↔ 1.0 사이를 부드럽게 오간다.
          opacity: 0.35 + 0.65 * (0.5 - 0.5 * math.cos(t * 2 * math.pi)),
          child: child,
        ),
      ),
    );
  }
}

/// Agent Chat이 이 세션을 맡고 있음을 알리는 표시. 누르면 Agent Chat을 연다.
class AgentChatLinkIndicator extends StatelessWidget {
  const AgentChatLinkIndicator({
    super.key,
    required this.link,
    this.onTap,
    this.size = 14,
    this.padding = 4,
  });

  final AgentSessionLink link;
  final VoidCallback? onTap;
  final double size;
  final double padding;

  Color get _color {
    if (link.needsApproval) return VibeColors.warning;
    return switch (link.phase) {
      SessionTaskPhase.error => VibeColors.statusError,
      SessionTaskPhase.waitingInput => VibeColors.warning,
      SessionTaskPhase.done => VibeColors.statusConnected,
      SessionTaskPhase.idle => VibeColors.onSurfaceDim,
      SessionTaskPhase.dispatched ||
      SessionTaskPhase.working => VibeColors.accent,
    };
  }

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: link.tooltip,
      child: InkResponse(
        onTap: onTap,
        radius: 14,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: padding),
          child: Icon(Icons.hub_outlined, size: size, color: _color),
        ),
      ),
    );
  }
}
