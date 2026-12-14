import 'session_tab_layout.dart';

/// 세션 목록 정렬 기준. 컨텍스트 메뉴에 이 순서대로 나온다.
enum SessionSortOrder {
  recentlyUsed('최근 사용순'),
  newest('최근 연 순'),
  oldest('먼저 연 순'),
  name('이름순'),
  nameDescending('이름 역순'),
  longestConnected('연결 오래된 순');

  const SessionSortOrder(this.label);

  final String label;
}

/// 정렬에 필요한 세션 하나의 값.
class SessionSortKey {
  const SessionSortKey({
    required this.name,
    required this.openedAt,
    this.lastUsedAt,
    this.connectedAt,
  });

  final String name;
  final DateTime openedAt;
  final DateTime? lastUsedAt;

  /// 지금 연결이 시작된 시각. 연결돼 있지 않으면 null.
  final DateTime? connectedAt;
}

/// [order]에 따라 두 세션을 비교한다. 같으면 0이다.
int compareSessions(
  SessionSortOrder order,
  SessionSortKey a,
  SessionSortKey b,
) {
  switch (order) {
    case SessionSortOrder.recentlyUsed:
      return (b.lastUsedAt ?? b.openedAt).compareTo(a.lastUsedAt ?? a.openedAt);
    case SessionSortOrder.newest:
      return b.openedAt.compareTo(a.openedAt);
    case SessionSortOrder.oldest:
      return a.openedAt.compareTo(b.openedAt);
    case SessionSortOrder.name:
      return compareNatural(a.name, b.name);
    case SessionSortOrder.nameDescending:
      return compareNatural(b.name, a.name);
    case SessionSortOrder.longestConnected:
      // 연결되지 않은 세션은 뒤로 보낸다.
      final ac = a.connectedAt, bc = b.connectedAt;
      if (ac == null || bc == null) {
        return ac == null ? (bc == null ? 0 : 1) : -1;
      }
      return ac.compareTo(bc);
  }
}

final _chunk = RegExp(r'\d+|\D+');

/// 대소문자를 무시하고 숫자는 값으로 비교한다(`server2` < `server10`).
int compareNatural(String a, String b) {
  final left = _chunk.allMatches(a.toLowerCase()).map((m) => m[0]!).toList();
  final right = _chunk.allMatches(b.toLowerCase()).map((m) => m[0]!).toList();
  for (var i = 0; i < left.length && i < right.length; i++) {
    final x = left[i], y = right[i];
    final nx = int.tryParse(x), ny = int.tryParse(y);
    final c = nx != null && ny != null
        ? (nx != ny ? nx.compareTo(ny) : x.length.compareTo(y.length))
        : x.compareTo(y);
    if (c != 0) return c;
  }
  final byLength = left.length.compareTo(right.length);
  return byLength != 0 ? byLength : a.compareTo(b);
}

/// 작업공간 배치 [placements]를 [compare]로 정렬한 배치.
///
/// [tabGroupId]를 주면 그 탭 그룹 멤버만 그룹 안에서 정렬하고 나머지는 그대로
/// 둔다. 주지 않으면 탭 그룹마다 멤버를 정렬한 뒤, 그룹 없는 세션과 탭 그룹
/// 덩어리를 함께 정렬한다. 탭 그룹은 정렬된 첫 멤버를 기준으로 자리를 잡고
/// 멤버는 흩어지지 않는다. 같은 값은 원래 순서를 지킨다.
List<SessionPlacement> sortSessionPlacements(
  List<SessionPlacement> placements,
  int Function(String a, String b) compare, {
  String? tabGroupId,
}) {
  final position = {
    for (var i = 0; i < placements.length; i++) placements[i].id: i,
  };
  int stable(String a, String b) {
    final c = compare(a, b);
    return c != 0 ? c : position[a]!.compareTo(position[b]!);
  }

  List<SessionPlacement> sorted(Iterable<SessionPlacement> members) =>
      [...members]..sort((a, b) => stable(a.id, b.id));

  if (tabGroupId != null) {
    final members = sorted(placements.where((p) => p.tabGroupId == tabGroupId));
    var next = 0;
    return [
      for (final placement in placements)
        placement.tabGroupId == tabGroupId ? members[next++] : placement,
    ];
  }

  // 그룹 없는 세션은 한 칸, 탭 그룹은 멤버 묶음 한 칸.
  final units = <List<SessionPlacement>>[];
  final groupUnits = <String, List<SessionPlacement>>{};
  for (final placement in placements) {
    final group = placement.tabGroupId;
    if (group == null) {
      units.add([placement]);
    } else if (groupUnits[group] case final unit?) {
      unit.add(placement);
    } else {
      units.add(groupUnits[group] = [placement]);
    }
  }
  final sortedUnits = [
    for (final unit in units) unit.length == 1 ? unit : sorted(unit),
  ]..sort((a, b) => stable(a.first.id, b.first.id));
  return [for (final unit in sortedUnits) ...unit];
}
