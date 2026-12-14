import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../session/session_recovery.dart';
import '../../state/providers.dart';

/// 재부팅 등으로 새 셸에서 다시 연 로컬 세션 위에 띄우는 복구 카드.
///
/// 자동으로 한 일(폴더 이동·환경 재활성화)과 지난 세션 로그로 만든 규칙
/// 요약(최근 명령·오류)을 보이고, 마지막 명령 다시 실행과 AI 요약을 제안한다.
class SessionRecoveryNotice extends ConsumerStatefulWidget {
  const SessionRecoveryNotice({
    super.key,
    required this.sessionId,
    required this.onRunCommand,
  });

  final String sessionId;

  /// 명령을 세션에 입력하고 실행한다.
  final ValueChanged<String> onRunCommand;

  @override
  ConsumerState<SessionRecoveryNotice> createState() =>
      _SessionRecoveryNoticeState();
}

class _SessionRecoveryNoticeState extends ConsumerState<SessionRecoveryNotice> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final recovery = ref.watch(
      sessionRecoveriesProvider.select((all) => all[widget.sessionId]),
    );
    if (recovery == null) return const SizedBox.shrink();
    final plan = recovery.plan;
    final aiReady = ref.watch(
      appSettingsProvider.select((s) => s.ai.isConfigured),
    );
    final last = plan.lastCommand;
    const muted = TextStyle(
      color: VibeColors.onSurfaceMuted,
      fontSize: 12,
      height: 1.35,
    );
    const mono = TextStyle(
      color: VibeColors.onSurface,
      fontSize: 12,
      height: 1.35,
      fontFamily: 'monospace',
    );
    final details = <Widget>[
      if (plan.recentCommands.isNotEmpty) ...[
        const Text('최근 명령', style: muted),
        for (final command in plan.recentCommands)
          Text(
            '\$ $command',
            style: mono,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
      ],
      if (plan.errors.isNotEmpty) ...[
        const SizedBox(height: 4),
        const Text('마지막 오류', style: muted),
        for (final error in plan.errors)
          Text(
            error,
            style: mono.copyWith(color: VibeColors.statusError),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
      ],
    ];
    return Container(
      key: const ValueKey('session-recovery-notice'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: VibeColors.accent.withValues(alpha: 0.10),
        border: const Border(bottom: BorderSide(color: VibeColors.accent)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(Icons.restore, size: 18, color: VibeColors.accent),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '이전 셸이 종료되어(재부팅 등) 새 셸에서 이어 갑니다.',
                      style: TextStyle(
                        color: VibeColors.onSurface,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      recovery.ranCommand == null
                          ? '자동으로 되살릴 폴더·환경이 없었습니다.'
                          : '자동 실행: ${recovery.ranCommand}',
                      key: const ValueKey('session-recovery-ran'),
                      style: muted,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (last != null)
                      Text(
                        '마지막 명령: $last',
                        style: muted,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    if (_expanded && details.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      ...details,
                    ],
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('session-recovery-dismiss'),
                tooltip: '닫기',
                onPressed: () => ref
                    .read(sessionRecoveriesProvider.notifier)
                    .dismiss(widget.sessionId),
                icon: const Icon(Icons.close, size: 16),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (last != null)
                FilledButton.tonalIcon(
                  key: const ValueKey('session-recovery-rerun'),
                  onPressed: () => widget.onRunCommand(last),
                  icon: const Icon(Icons.replay, size: 16),
                  label: const Text('마지막 명령 다시 실행'),
                ),
              if (aiReady && recovery.logId != null)
                OutlinedButton.icon(
                  key: const ValueKey('session-recovery-ai'),
                  onPressed: () {
                    ref
                        .read(activeSessionIdProvider.notifier)
                        .set(widget.sessionId);
                    ref
                        .read(rightPanelProvider.notifier)
                        .open(RightPanelTool.aiChat);
                    ref
                        .read(restoreSummaryRequestProvider.notifier)
                        .request(widget.sessionId);
                  },
                  icon: const Icon(Icons.auto_awesome, size: 16),
                  label: const Text('AI로 자세히 요약'),
                ),
              if (details.isNotEmpty)
                TextButton(
                  key: const ValueKey('session-recovery-expand'),
                  onPressed: () => setState(() => _expanded = !_expanded),
                  child: Text(_expanded ? '간단히' : '최근 명령·오류 보기'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
