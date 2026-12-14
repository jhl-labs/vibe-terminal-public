import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/terminal_conversation.dart';
import '../../ai/secret_masker.dart';
import '../../state/providers.dart';
import 'conversation_workspace.dart';

enum _Action { quote, handoff, copy, reuse }

class ConversationTurnMenu extends ConsumerWidget {
  const ConversationTurnMenu({
    super.key,
    required this.turn,
    required this.onQuote,
    required this.onReuse,
  });

  final TerminalTurn turn;
  final ValueChanged<String> onQuote;
  final ValueChanged<String> onReuse;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final answer = turn.sections.answer.trim();
    final canForward =
        answer.isNotEmpty && ref.watch(buildFeaturesProvider).aiChat;
    return PopupMenuButton<_Action>(
      tooltip: '메시지 작업',
      icon: const Icon(Icons.more_horiz, size: 18),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 156),
      itemBuilder: (_) => [
        if (answer.isNotEmpty) ...[
          const PopupMenuItem(value: _Action.quote, child: Text('답변 인용')),
          if (canForward)
            const PopupMenuItem(
              value: _Action.handoff,
              child: Text('다른 세션에 전달'),
            ),
          const PopupMenuItem(value: _Action.copy, child: Text('답변 복사')),
        ],
        const PopupMenuItem(value: _Action.reuse, child: Text('질문 다시 쓰기')),
      ],
      onSelected: (action) async {
        if (!context.mounted) return;
        switch (action) {
          case _Action.quote:
            onQuote(answer);
          case _Action.reuse:
            onReuse(turn.target.message);
          case _Action.copy:
            await Clipboard.setData(
              ClipboardData(text: maskTerminalSecrets(answer)),
            );
          case _Action.handoff:
            await pickConversationDestination(
              context,
              ref,
              hint: '인용할 세션 선택 · 전송 전 편집',
              except: {turn.target.session.authorizationId},
              onPick: (session) => openSessionConversation(
                ref,
                session,
                quote: (source: turn.label, text: answer),
              ),
            );
        }
      },
    );
  }
}
