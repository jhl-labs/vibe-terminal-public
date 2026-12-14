import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/cli_transcript.dart';
import '../../ai/secret_masker.dart';
import '../../app/theme.dart';
import '../../session/session.dart';
import '../../session/session_attention.dart';
import '../../state/providers.dart';
import '../../terminal/tmux_viewport_padding.dart';
import 'agent_brand.dart';
import 'session_status_indicators.dart';

typedef _Entry = ({SessionInfo session, SessionAttention alert});

List<_Entry> _pending(
  List<SessionInfo> sessions,
  Map<String, SessionAttention> alerts,
) => [
  // Preserve rail order within each state, even when previews keep changing.
  for (final state in const [
    SessionAttentionState.blocked,
    SessionAttentionState.done,
  ])
    for (final session in sessions)
      if (session.status == SessionStatus.connected)
        if (alerts[session.id] case final alert? when alert.state == state)
          (session: session, alert: alert),
];

bool _sameConnection(SessionInfo a, SessionInfo b) =>
    a.authorizationId == b.authorizationId &&
    a.engine == b.engine &&
    a.connectedAt == b.connectedAt;

/// A single pending session still needs only one click. Picking a row navigates
/// to the terminal; the live prompt there owns any answer or approval.
Future<void> showSessionAttentionPicker(
  BuildContext context,
  WidgetRef ref, {
  required ValueChanged<SessionInfo> onSelected,
}) async {
  final pending = _pending(
    ref.read(sessionManagerProvider),
    ref.read(sessionAttentionProvider),
  );
  if (pending.isEmpty) return;
  if (pending.length == 1) {
    onSelected(pending.single.session);
    return;
  }

  // An old alert can briefly survive a reconnect under the same session id.
  final origins = {for (final item in pending) item.alert: item.session};
  final chosen = await showDialog<_Entry>(
    context: context,
    builder: (context) => Consumer(
      builder: (context, pickerRef, _) {
        final groups = {
          for (final group in pickerRef.watch(sessionGroupProvider).groups)
            group.id: group.name,
        };
        final entries =
            _pending(
              pickerRef.watch(sessionManagerProvider),
              pickerRef.watch(sessionAttentionProvider),
            ).where((item) {
              final origin = origins.putIfAbsent(
                item.alert,
                () => item.session,
              );
              return _sameConnection(origin, item.session);
            }).toList();
        return _AttentionDialog(entries: entries, groups: groups);
      },
    ),
  );

  if (chosen == null || !context.mounted) return;
  final session = chosen.session;
  final live = ref
      .read(sessionManagerProvider)
      .where((s) => s.id == session.id)
      .firstOrNull;
  if (live == null ||
      live.status != SessionStatus.connected ||
      !_sameConnection(session, live) ||
      ref.read(sessionAttentionProvider)[live.id] != chosen.alert) {
    return;
  }
  onSelected(live);
}

class _AttentionDialog extends StatelessWidget {
  const _AttentionDialog({required this.entries, required this.groups});

  final List<_Entry> entries;
  final Map<String, String> groups;

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(16),
    clipBehavior: Clip.antiAlias,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 500, maxHeight: 520),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(
              left: 16,
              right: 4,
              top: 4,
              bottom: 4,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '확인할 세션',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                const CloseButton(),
              ],
            ),
          ),
          const Divider(height: 1),
          if (entries.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text('확인할 세션이 없습니다.'),
            )
          else
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: entries.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final entry = entries[index];
                  final (:session, :alert) = entry;
                  final preview = maskTerminalSecrets(
                    CliTranscript.withoutCodexFooterHints(
                      TmuxViewportPadding.remove(alert.message),
                    ),
                  ).trim();
                  final brand = AgentBrand.forHint(alert.agentHint);
                  return InkWell(
                    key: ValueKey('attention-session-${session.id}'),
                    autofocus: index == 0,
                    onTap: () => Navigator.of(context).pop(entry),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            session.chatName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Icon(
                                alert.state.icon,
                                size: 14,
                                color: alert.state.color,
                              ),
                              const SizedBox(width: 5),
                              Expanded(
                                child: Text(
                                  [
                                    alert.state.label,
                                    groups[session.groupId] ?? session.groupId,
                                    if (brand != null) brand.label,
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                          if (preview.isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Text(
                              preview,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: VibeColors.onSurfaceMuted),
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    ),
  );
}
