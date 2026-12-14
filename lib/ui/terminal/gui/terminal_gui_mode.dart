import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/theme.dart';
import '../../../state/providers.dart';
import '../../../terminal/gui/terminal_auto_reply.dart';

class TerminalGuiModes extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.listen(sessionManagerProvider, (_, sessions) {
      final ids = sessions.map((session) => session.id).toSet();
      if (state.any((id) => !ids.contains(id))) {
        state = state.intersection(ids);
      }
    });
    return const {};
  }

  void toggle(String sessionId) =>
      setEnabled(sessionId, !state.contains(sessionId));

  void setEnabled(String sessionId, bool enabled) {
    if (state.contains(sessionId) == enabled) return;
    state = enabled
        ? {...state, sessionId}
        : (Set<String>.of(state)..remove(sessionId));
  }
}

final terminalGuiModesProvider =
    NotifierProvider<TerminalGuiModes, Set<String>>(TerminalGuiModes.new);

final aiChatTerminalDocumentsProvider =
    NotifierProvider<TerminalGuiModes, Set<String>>(TerminalGuiModes.new);

final terminalDocumentReplyHistoryProvider = Provider.autoDispose
    .family<TerminalAutoReplyHistory, String>(
      (ref, authorizationId) => TerminalAutoReplyHistory(),
    );

void openTerminalDocument(WidgetRef ref, String sessionId) {
  if (ref.read(buildFeaturesProvider).aiChat) {
    ref
        .read(aiChatTerminalDocumentsProvider.notifier)
        .setEnabled(sessionId, true);
    ref.read(rightPanelProvider.notifier).open(RightPanelTool.aiChat);
  } else {
    ref.read(terminalGuiModesProvider.notifier).toggle(sessionId);
  }
}

class TerminalGuiModeButton extends ConsumerWidget {
  const TerminalGuiModeButton({
    super.key,
    required this.sessionId,
    this.onActivate,
    this.iconSize,
  });
  final String sessionId;
  final VoidCallback? onActivate;
  final double? iconSize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(
      terminalGuiModesProvider.select((ids) => ids.contains(sessionId)),
    );
    final inAiChat = ref.watch(buildFeaturesProvider).aiChat;
    final label = inAiChat
        ? 'AI Chat에서 터미널 문서 열기'
        : enabled
        ? '터미널 모드로 돌아가기'
        : 'GUI 문서 모드';
    return IconButton(
      key: ValueKey('terminal-gui-toggle-$sessionId'),
      tooltip: label,
      iconSize: iconSize,
      color: enabled ? VibeColors.accent : null,
      icon: Icon(enabled ? Icons.terminal : Icons.article_outlined),
      onPressed: () {
        onActivate?.call();
        openTerminalDocument(ref, sessionId);
      },
    );
  }
}
