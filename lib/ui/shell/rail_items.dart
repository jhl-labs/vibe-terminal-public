import 'package:flutter/widgets.dart';

import '../../session/session.dart';

/// 세션 목록에서 세션처럼 순서를 바꾸는, 세션이 아닌 항목. 행 모양은
/// [builder]가 그리고, 순서·드롭은 목록을 만든 쪽이 처리한다.
class RailExtraItem {
  const RailExtraItem({
    required this.id,
    required this.label,
    required this.builder,
    this.onShowMenu,
  });

  final String id;

  /// 끄는 동안 포인터 옆에 보이는 이름.
  final String label;
  final WidgetBuilder builder;

  /// 터치에서 길게 누른 뒤 움직이지 않고 떼면 행 가운데([globalPosition])에
  /// 여는 메뉴. 우클릭 메뉴는 [builder]의 행이 직접 연다.
  final void Function(Offset globalPosition)? onShowMenu;
}

/// 세션 목록의 한 항목: 세션 또는 [RailExtraItem].
class RailItem {
  const RailItem.session(SessionInfo this.session) : extra = null;
  const RailItem.extra(RailExtraItem this.extra) : session = null;

  final SessionInfo? session;
  final RailExtraItem? extra;

  String get id => session?.id ?? extra!.id;

  String get label => session?.displayName ?? extra!.label;
}

/// 세션이 아닌 행을 끌 때의 데이터. 터미널 칸은 받지 않는다.
class RailItemDrag {
  const RailItemDrag(this.itemId, this.groupId);

  final String itemId;
  final String groupId;
}
