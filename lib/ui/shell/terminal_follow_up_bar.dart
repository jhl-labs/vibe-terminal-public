import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/terminal_follow_ups.dart';
import '../../app/theme.dart';

/// Editing takes an item out of the queue before returning it to the composer.
class TerminalFollowUpBar extends ConsumerWidget {
  const TerminalFollowUpBar({
    super.key,
    required this.authorizationId,
    required this.onEdit,
  });

  final String authorizationId;
  final ValueChanged<String>? onEdit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(
      terminalFollowUpsProvider.select((m) => m[authorizationId]),
    );
    if (queue == null) return const SizedBox.shrink();
    final held = queue.hold != null;
    final title = held
        ? '전송 보류'
        : queue.sending
        ? '전송 중'
        : '응답 뒤 전송';
    final count = queue.messages.length;
    return Material(
      color: VibeColors.surfaceHigh,
      child: InkWell(
        onTap: onEdit == null
            ? null
            : () async {
                final text = await showDialog<String>(
                  context: context,
                  builder: (_) => _QueueDialog(authorizationId),
                );
                if (context.mounted && text != null) onEdit?.call(text);
              },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            children: [
              Icon(
                held ? Icons.pause_circle_outline : Icons.schedule,
                size: 16,
                color: held ? VibeColors.warning : VibeColors.accent,
              ),
              const SizedBox(width: 6),
              Text('$title · $count', style: const TextStyle(fontSize: 12)),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  queue.messages.first,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: VibeColors.onSurfaceMuted,
                  ),
                ),
              ),
              const Icon(Icons.expand_less, size: 16),
            ],
          ),
        ),
      ),
    );
  }
}

class _QueueDialog extends ConsumerWidget {
  const _QueueDialog(this.id);
  final String id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(terminalFollowUpsProvider.select((m) => m[id]));
    final service = ref.read(terminalFollowUpsProvider.notifier);
    return AlertDialog(
      title: const Text('후속 메시지'),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (queue == null)
              const Text('대기 중인 메시지가 없습니다.')
            else ...[
              Text(
                queue.hold ??
                    '답변이 끝날 때마다 한 건씩 보냅니다. 수정하면 대기열에서 빠지고 입력창으로 이동합니다.',
                style: TextStyle(
                  fontSize: 13,
                  color: queue.hold == null
                      ? VibeColors.onSurfaceMuted
                      : VibeColors.warning,
                ),
              ),
              for (final (index, message) in queue.messages.indexed)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        message,
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: '입력창에서 수정',
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      onPressed: queue.sending
                          ? null
                          : () {
                              final text = service.take(id, queue, index);
                              if (text != null) Navigator.pop(context, text);
                            },
                    ),
                    IconButton(
                      tooltip: '대기열에서 삭제',
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: queue.sending
                          ? null
                          : () => service.take(id, queue, index),
                    ),
                  ],
                ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('닫기'),
        ),
      ],
    );
  }
}
