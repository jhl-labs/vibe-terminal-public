import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../session/session.dart';
import '../../session/session_sort.dart';
import '../../session/session_tab_layout.dart';
import '../../session/session_times.dart';
import '../../state/providers.dart';

extension on SessionSortOrder {
  IconData get icon => switch (this) {
    SessionSortOrder.recentlyUsed => Icons.history,
    SessionSortOrder.newest => Icons.arrow_downward,
    SessionSortOrder.oldest => Icons.arrow_upward,
    SessionSortOrder.name => Icons.sort_by_alpha,
    SessionSortOrder.nameDescending => Icons.sort_by_alpha,
    SessionSortOrder.longestConnected => Icons.timer_outlined,
  };
}

/// 정렬 기준을 고르는 메뉴를 [position]에 연다.
Future<SessionSortOrder?> showSessionSortMenu(
  BuildContext context,
  RelativeRect position, {
  required String title,
}) => showMenu<SessionSortOrder>(
  context: context,
  position: position,
  color: VibeColors.surfaceHigh,
  items: [
    PopupMenuItem<SessionSortOrder>(
      enabled: false,
      height: 32,
      child: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          color: VibeColors.onSurfaceDim,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    for (final order in SessionSortOrder.values)
      PopupMenuItem(
        key: ValueKey('session-sort-${order.name}'),
        value: order,
        child: Row(
          children: [
            Icon(order.icon, size: 18, color: VibeColors.onSurfaceMuted),
            const SizedBox(width: 12),
            Flexible(child: Text(order.label, overflow: TextOverflow.ellipsis)),
          ],
        ),
      ),
  ],
);

/// [groupId] 작업공간의 세션을 [order]로 한 번 다시 배치한다. [tabGroupId]를
/// 주면 그 탭 그룹 안만 정렬한다. 이후 끌어서 옮기는 순서 바꾸기는 그대로 된다.
void sortWorkspaceSessions(
  WidgetRef ref,
  String groupId,
  SessionSortOrder order, {
  String? tabGroupId,
}) {
  final sessions = [
    for (final session in ref.read(sessionManagerProvider))
      if (session.groupId == groupId) session,
  ];
  if (sessions.length < 2) return;
  ref
      .read(sessionTimesProvider.notifier)
      .sync(ref.read(sessionManagerProvider).map((session) => session.id));
  final times = ref.read(sessionTimesProvider);
  final keys = {
    for (final session in sessions)
      session.id: SessionSortKey(
        name: session.displayName,
        openedAt:
            times[session.id]?.openedAt ??
            DateTime.fromMillisecondsSinceEpoch(0),
        lastUsedAt: times[session.id]?.lastUsedAt,
        connectedAt: session.status == SessionStatus.connected
            ? session.connectedAt
            : null,
      ),
  };
  final placements = sortSessionPlacements(
    [
      for (final session in sessions)
        SessionPlacement(session.id, session.tabGroupId),
    ],
    (a, b) => compareSessions(order, keys[a]!, keys[b]!),
    tabGroupId: tabGroupId,
  );
  ref
      .read(sessionManagerProvider.notifier)
      .arrangeSessionsInGroup(groupId, placements);
}
