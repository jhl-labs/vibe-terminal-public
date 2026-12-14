import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/secret_masker.dart';
import '../../session/server_work_tabs.dart';
import '../../session/session.dart';
import '../../state/providers.dart';
import '../terminal/gui/terminal_gui_mode.dart';
import 'command_palette.dart';

/// Drafts survive panel changes but are never persisted or sent as AI context.
final conversationWorkspaceProvider = Provider<ConversationWorkspace>((ref) {
  final workspace = ConversationWorkspace();
  ref.listen(sessionManagerProvider, (_, sessions) {
    final open = {for (final s in sessions) s.authorizationId: s.groupId};
    workspace.direct.removeWhere((key, _) => !open.containsKey(key));
    workspace.drafts.removeWhere((key, _) => !open.containsKey(key));
    for (final entry in workspace.teams.entries) {
      entry.value.selected.removeWhere((key) => open[key] != entry.key);
    }
  });
  ref.listen(sessionGroupProvider, (_, state) {
    final groups = state.groups.map((g) => g.id).toSet();
    workspace.teams.removeWhere((key, _) => !groups.contains(key));
  });
  return workspace;
});

class ConversationWorkspace {
  final direct = <String, bool>{};
  final drafts = <String, TextEditingValue>{};
  final teams = <String, TeamDraft>{};
  bool teamChat = false;
}

class TeamDraft {
  final selected = <String>{};
  TextEditingValue draft = TextEditingValue.empty;
}

TextEditingValue appendChatDraft(
  String current,
  String text, {
  bool multiline = true,
}) {
  final separator = current.isEmpty
      ? ''
      : multiline
      ? '\n'
      : ' ';
  final value = '$current$separator$text';
  return TextEditingValue(
    text: value,
    selection: TextSelection.collapsed(offset: value.length),
  );
}

TextEditingValue quoteChatDraft(
  String current,
  String source,
  String text, {
  bool multiline = true,
}) {
  final label = maskTerminalSecrets(source).replaceAll(RegExp(r'\s+'), ' ');
  final body = maskTerminalSecrets(
    text,
  ).trim().replaceAll('\r\n', '\n').replaceAll('\t', '  ');
  final bodyText = multiline
      ? body.replaceAll('\n', '\n> ')
      : body.replaceAll(RegExp(r'\s+'), ' ');
  final quote = multiline
      ? '[$label 인용]\n> $bodyText\n\n'
      : '[$label 인용] “$bodyText” ';
  return appendChatDraft(current, quote, multiline: multiline);
}

void focusConversationSession(WidgetRef ref, SessionInfo session) {
  ref.read(serverWorkTabsProvider.notifier).showTerminal();
  if (ref.read(sessionGroupProvider).activeGroupId != session.groupId) {
    ref.read(sessionGroupProvider.notifier).setActive(session.groupId);
  }
  ref.read(activeSessionIdProvider.notifier).set(session.id);
}

/// Resolve again after a palette closes. A tab can reconnect or be replaced
/// while a person is choosing a destination.
SessionInfo? liveChatDestination(WidgetRef ref, SessionInfo candidate) {
  final group = ref.read(sessionGroupProvider).activeGroupId;
  return ref
      .read(sessionManagerProvider)
      .where(
        (s) =>
            s.id == candidate.id &&
            s.authorizationId == candidate.authorizationId &&
            s.engine == candidate.engine &&
            s.connectedAt == candidate.connectedAt &&
            s.persona == candidate.persona &&
            s.groupId == group &&
            s.groupId == candidate.groupId &&
            s.appId == null &&
            s.status == SessionStatus.connected,
      )
      .firstOrNull;
}

void openSessionConversation(
  WidgetRef ref,
  SessionInfo session, {
  ({String source, String text})? quote,
}) {
  final live = liveChatDestination(ref, session);
  if (live == null) return;
  final available = ref.read(buildFeaturesProvider).aiChat;
  if (available) {
    final workspace = ref.read(conversationWorkspaceProvider);
    final key = live.authorizationId;
    if (quote != null) {
      workspace.drafts[key] = quoteChatDraft(
        workspace.drafts[key]?.text ?? '',
        quote.source,
        quote.text,
        multiline: live.engine.terminal.bracketedPasteMode,
      );
    }
    workspace.direct[key] = true;
    ref
        .read(aiChatTerminalDocumentsProvider.notifier)
        .setEnabled(live.id, false);
  }
  focusConversationSession(ref, live);
  if (available) {
    ref.read(rightPanelProvider.notifier).open(RightPanelTool.aiChat);
  }
}

Future<void> pickConversationDestination(
  BuildContext context,
  WidgetRef ref, {
  required String hint,
  required ValueChanged<SessionInfo> onPick,
  Set<String> except = const {},
}) {
  final group = ref.read(sessionGroupProvider).activeGroupId;
  return showVibeCommandPalette(
    context,
    [
      for (final session in ref.read(sessionManagerProvider))
        if (session.groupId == group &&
            session.appId == null &&
            session.status == SessionStatus.connected &&
            !except.contains(session.authorizationId))
          CommandPaletteEntry(
            id: session.authorizationId,
            icon: Icons.terminal,
            label: session.chatName,
            description: session.host.alias,
            keywords: [session.host.hostname],
            onSelected: () {
              if (!context.mounted) return;
              final live = liveChatDestination(ref, session);
              if (live != null) {
                onPick(live);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('선택한 세션이 변경되었습니다. 다시 선택하세요.')),
                );
              }
            },
          ),
    ],
    searchHint: hint,
    emptyMessage: '선택할 수 있는 연결된 세션이 없습니다.',
    shortcutHint: null,
  );
}
