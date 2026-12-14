import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/cli_transcript.dart';
import '../../ai/secret_masker.dart';
import '../../app/theme.dart';
import '../../session/session.dart';
import '../../session/session_attention.dart';
import 'session_persona_editor.dart';
import 'session_status_indicators.dart';

/// Sort by attention, preserving workspace order within each state. Selection
/// always follows the session's authorization identity, even when rows move.
class TeamRecipientPicker extends ConsumerWidget {
  const TeamRecipientPicker({
    super.key,
    required this.sessions,
    required this.selected,
    required this.onToggle,
    required this.onOpen,
  });

  final List<SessionInfo> sessions;
  final Set<String> selected;
  final ValueChanged<SessionInfo> onToggle;
  final ValueChanged<SessionInfo> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (sessions.isEmpty) return const SizedBox.shrink();
    final attention = ref.watch(sessionAttentionProvider);
    final groups = <SessionAttentionState?, List<SessionInfo>>{};
    for (final session in sessions) {
      final state = session.status == SessionStatus.connected
          ? attention[session.id]?.state ?? SessionAttentionState.idle
          : null;
      groups.putIfAbsent(state, () => []).add(session);
    }
    return _RecipientList(
      sessions: [
        ...?groups[SessionAttentionState.blocked],
        ...?groups[SessionAttentionState.done],
        ...?groups[SessionAttentionState.working],
        ...?groups[SessionAttentionState.idle],
        ...?groups[null],
      ],
      attention: attention,
      selected: selected,
      onToggle: onToggle,
      onOpen: onOpen,
      onEdit: (session) => editSessionPersona(context, ref, session),
    );
  }
}

class _RecipientList extends StatefulWidget {
  const _RecipientList({
    required this.sessions,
    required this.attention,
    required this.selected,
    required this.onToggle,
    required this.onOpen,
    required this.onEdit,
  });

  final List<SessionInfo> sessions;
  final Map<String, SessionAttention> attention;
  final Set<String> selected;
  final ValueChanged<SessionInfo> onToggle;
  final ValueChanged<SessionInfo> onOpen;
  final ValueChanged<SessionInfo> onEdit;

  @override
  State<_RecipientList> createState() => _RecipientListState();
}

class _RecipientListState extends State<_RecipientList> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  bool _onlySelected = false;

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filterChanged() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {});
  }

  bool _matches(SessionInfo session, String query) {
    if (_onlySelected && !widget.selected.contains(session.authorizationId)) {
      return false;
    }
    if (query.isEmpty) return true;
    return [
      session.displayName,
      session.host.alias,
      session.host.hostname,
      ?session.persona?.name,
      ?widget.attention[session.id]?.agentHint,
    ].any((text) => text.toLowerCase().contains(query));
  }

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final showFilters =
        widget.sessions.length >= 5 || _search.text.isNotEmpty || _onlySelected;
    final visible = widget.sessions.where((s) => _matches(s, query)).toList();
    final scaler = MediaQuery.textScalerOf(context);
    final rowHeight = math.max(52.0, scaler.scale(13) * 2.6 + 14);
    final available =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    final maxRows = available < 500 ? 1 : 2;
    final rows = visible.length.clamp(1, maxRows);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showFilters)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 3, 6, 3),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('team-recipient-search'),
                    controller: _search,
                    style: const TextStyle(fontSize: 12),
                    onChanged: (_) => _filterChanged(),
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: '세션·페르소나 검색',
                      prefixIcon: const Icon(Icons.search, size: 16),
                      prefixIconConstraints: const BoxConstraints(minWidth: 30),
                      contentPadding: const EdgeInsets.symmetric(vertical: 9),
                      suffixIconConstraints: const BoxConstraints(minWidth: 32),
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '검색어 지우기',
                              icon: const Icon(Icons.close, size: 15),
                              onPressed: () {
                                _search.clear();
                                _filterChanged();
                              },
                            ),
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('team-recipient-filter'),
                  tooltip: _onlySelected ? '모든 수신자 보기' : '선택한 수신자만 보기',
                  isSelected: _onlySelected,
                  icon: const Icon(Icons.playlist_add_check_rounded, size: 20),
                  onPressed: () {
                    _onlySelected = !_onlySelected;
                    _filterChanged();
                  },
                ),
              ],
            ),
          ),
        Flexible(
          child: SizedBox(
            height: rows * rowHeight,
            child: visible.isEmpty
                ? Center(
                    child: Text(
                      _onlySelected && query.isEmpty
                          ? '선택한 수신자가 없습니다.'
                          : '일치하는 수신자가 없습니다.',
                      style: const TextStyle(
                        fontSize: 12,
                        color: VibeColors.onSurfaceMuted,
                      ),
                    ),
                  )
                : Scrollbar(
                    controller: _scroll,
                    child: ListView.builder(
                      controller: _scroll,
                      primary: false,
                      padding: EdgeInsets.zero,
                      itemExtent: rowHeight,
                      itemCount: visible.length,
                      itemBuilder: (context, index) {
                        final session = visible[index];
                        final selected = widget.selected.contains(
                          session.authorizationId,
                        );
                        return _RecipientRow(
                          key: ValueKey(session.authorizationId),
                          session: session,
                          attention: widget.attention[session.id],
                          selected: selected,
                          onToggle: () => widget.onToggle(session),
                          onOpen: () => widget.onOpen(session),
                          onEdit: () => widget.onEdit(session),
                        );
                      },
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}

class _RecipientRow extends StatelessWidget {
  const _RecipientRow({
    super.key,
    required this.session,
    required this.attention,
    required this.selected,
    required this.onToggle,
    required this.onOpen,
    required this.onEdit,
  });

  final SessionInfo session;
  final SessionAttention? attention;
  final bool selected;
  final VoidCallback onToggle;
  final VoidCallback onOpen;
  final VoidCallback onEdit;

  String _preview(SessionAttention? current) {
    // The tracker already holds a bounded preview. Never scan every terminal
    // buffer while the recipient list is visible.
    if (current == null) return session.host.alias;
    final message = current.source == SessionAttentionSource.screen
        ? CliTranscript(current.agentHint).reply('', current.message, '')
        : maskTerminalSecrets(current.message);
    final line = message.split('\n').first.trim();
    if (line.isEmpty || line == '(화면 내용 없음)') {
      return current.agentHint ?? session.host.alias;
    }
    return line;
  }

  @override
  Widget build(BuildContext context) {
    final persona = session.persona;
    final connected = session.status == SessionStatus.connected;
    final current = connected ? attention : null;
    final state = current?.state;
    final label = state?.label ?? sessionStatusLabel(session.status);
    final color = state?.color ?? sessionStatusColor(session.status);
    final preview = _preview(current);
    final subtitle = persona != null && preview != session.displayName
        ? '${session.displayName} · $preview'
        : preview;
    return Material(
      color: selected ? VibeColors.accentSoft : Colors.transparent,
      child: Row(
        children: [
          IconButton(
            tooltip: '${session.displayName} 페르소나 설정',
            icon: Text(
              persona?.avatar ?? '💻',
              style: const TextStyle(fontSize: 20),
            ),
            onPressed: onEdit,
          ),
          Expanded(
            child: Semantics(
              selected: selected,
              button: true,
              child: InkWell(
                key: ValueKey('team-recipient-${session.id}'),
                onTap: connected || selected ? onToggle : null,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            "${selected ? '✓ ' : ''}${persona?.name ?? session.displayName}",
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: selected
                                  ? VibeColors.accent
                                  : VibeColors.onSurface,
                            ),
                          ),
                        ),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: color),
                          ),
                        ),
                      ],
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: VibeColors.onSurfaceMuted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            key: ValueKey('team-recipient-open-${session.id}'),
            tooltip: '${session.displayName} 대화 열기',
            icon: const Icon(Icons.chat_bubble_outline_rounded, size: 17),
            onPressed: connected ? onOpen : null,
          ),
        ],
      ),
    );
  }
}
