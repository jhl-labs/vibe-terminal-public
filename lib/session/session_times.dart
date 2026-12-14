import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';

/// 세션 목록 정렬에 쓰는 시각. 연 시각과 마지막으로 사용(활성화)한 시각.
@immutable
class SessionTimes {
  const SessionTimes(this.openedAt, [this.lastUsedAt]);

  final DateTime openedAt;

  /// 마지막으로 활성 세션이 된 시각. 한 번도 쓰지 않았으면 null.
  final DateTime? lastUsedAt;

  /// 최근 사용 정렬 기준. 쓰지 않은 세션은 연 시각을 쓴다.
  DateTime get usedOrOpened => lastUsedAt ?? openedAt;

  SessionTimes used(DateTime at) => SessionTimes(openedAt, at);

  @override
  bool operator ==(Object other) =>
      other is SessionTimes &&
      other.openedAt == openedAt &&
      other.lastUsedAt == lastUsedAt;

  @override
  int get hashCode => Object.hash(openedAt, lastUsedAt);
}

/// 열린 세션마다 [SessionTimes]를 기억한다. 처음 보는 세션은 그때 연 것으로,
/// 활성 세션이 바뀌면 그 세션을 지금 사용한 것으로 기록한다. 복원 스냅샷에
/// 함께 저장해 앱을 다시 켜도 정렬 기준이 유지된다.
///
/// 세션 관리자가 저장할 때 이 값을 읽으므로 여기서는 세션 관리자를 구독하지
/// 않는다(순환 의존). 대신 저장·정렬 직전에 [sync]로 목록을 맞춘다.
class SessionTimesController extends Notifier<Map<String, SessionTimes>> {
  /// 테스트에서 시각을 고정한다.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  @override
  Map<String, SessionTimes> build() {
    ref.listen(activeSessionIdProvider, (_, id) {
      if (id != null) markUsed(id);
    });
    return const {};
  }

  /// 처음 보는 세션은 지금 연 것으로 두고, 닫힌 세션은 지운다.
  void sync(Iterable<String> ids) {
    final current = stateOrNull ?? const <String, SessionTimes>{};
    final at = now();
    final next = {for (final id in ids) id: current[id] ?? SessionTimes(at)};
    if (!mapEquals(next, current)) state = next;
  }

  /// 복원한 세션의 시각을 넣는다. 세션이 목록에 들어가기 전에 불러야 연
  /// 시각이 지금으로 덮이지 않는다. 시각이 없는 예전 스냅샷은 저장된 순서가
  /// 유지되도록 순서대로 조금씩 앞선 시각을 준다.
  void restore(List<(String, DateTime?, DateTime?)> entries) {
    if (entries.isEmpty) return;
    final at = now();
    final next = {...?stateOrNull};
    for (var i = 0; i < entries.length; i++) {
      final (id, opened, used) = entries[i];
      if (next.containsKey(id)) continue;
      next[id] = SessionTimes(
        opened ?? at.subtract(Duration(seconds: entries.length - i)),
        used,
      );
    }
    state = next;
  }

  /// [id]를 지금 사용한 것으로 기록한다. 처음 보는 세션이면 지금 연 것으로 둔다.
  void markUsed(String id) {
    final at = now();
    state = {...state, id: (state[id] ?? SessionTimes(at)).used(at)};
  }
}

final sessionTimesProvider =
    NotifierProvider<SessionTimesController, Map<String, SessionTimes>>(
      SessionTimesController.new,
    );
