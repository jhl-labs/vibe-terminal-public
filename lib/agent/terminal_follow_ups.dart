import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';

/// Pending messages only live for the lifetime of the authorized session.
final terminalFollowUpsProvider =
    NotifierProvider<TerminalFollowUps, Map<String, FollowUpQueue>>(
      TerminalFollowUps.new,
    );

class FollowUpQueue {
  const FollowUpQueue(this.messages, {this.hold, this.sending = false});

  final List<String> messages;
  final String? hold;
  final bool sending;
}

class TerminalFollowUps extends Notifier<Map<String, FollowUpQueue>> {
  @override
  Map<String, FollowUpQueue> build() {
    ref.listen(sessionManagerProvider, (_, sessions) {
      final open = sessions.map((session) => session.authorizationId).toSet();
      if (state.keys.any((id) => !open.contains(id))) {
        state = Map.of(state)..removeWhere((id, _) => !open.contains(id));
      }
    });
    return const {};
  }

  String? enqueue(String id, String message) {
    final previous = state[id];
    if (previous?.hold != null) return '보류된 메시지를 먼저 확인하세요.';
    if (previous?.sending == true) return '대기 중인 메시지를 전송하고 있습니다.';
    final queue = FollowUpQueue([...?previous?.messages, message]);
    state = {...state, id: queue};
    return null;
  }

  void hold(String id, String reason) {
    final queue = state[id];
    if (queue == null || queue.hold != null || queue.sending) return;
    state = {...state, id: FollowUpQueue(queue.messages, hold: reason)};
  }

  /// Reserve the head synchronously. A late completion cannot modify another
  /// queue created after a user cleared the original conversation.
  Future<void> deliverNext(
    String id,
    Future<String?> Function(String text) send,
  ) async {
    final queue = state[id];
    if (queue == null || queue.hold != null || queue.sending) return;
    final reserved = FollowUpQueue(queue.messages, sending: true);
    state = {...state, id: reserved};
    String? problem;
    try {
      problem = await send(queue.messages.first);
    } catch (_) {
      problem = '전송 상태를 확인할 수 없습니다. 터미널을 확인하세요.';
    }
    if (!ref.mounted || state[id] != reserved) return;
    if (problem != null) {
      state = {...state, id: FollowUpQueue(queue.messages, hold: problem)};
    } else {
      _setRemaining(id, queue.messages.skip(1).toList());
    }
  }

  String? take(String id, FollowUpQueue expected, int index) {
    if (state[id] != expected || expected.sending) return null;
    final remaining = List.of(expected.messages);
    final text = remaining.removeAt(index);
    _setRemaining(id, remaining, hold: expected.hold);
    return text;
  }

  void _setRemaining(String id, List<String> remaining, {String? hold}) {
    state = remaining.isEmpty
        ? (Map.of(state)..remove(id))
        : {...state, id: FollowUpQueue(remaining, hold: hold)};
  }

  void clear(Set<String> ids) {
    if (state.keys.any(ids.contains)) {
      state = Map.of(state)..removeWhere((id, _) => ids.contains(id));
    }
  }
}
