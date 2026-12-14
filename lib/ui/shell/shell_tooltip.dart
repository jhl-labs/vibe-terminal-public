import 'package:flutter/material.dart';

/// 툴팁이 열릴 때 OverlayPortal이 접근성 트리에서 부모를 잃지 않게 한다.
/// 한 행의 여러 앵커를 병합하면 Windows가 이후의 트리 갱신도 거부할 수 있다.
class ShellTooltip extends StatelessWidget {
  const ShellTooltip({
    super.key,
    required this.message,
    required this.child,
    this.excludeFromSemantics,
  });

  final String message;
  final Widget child;
  final bool? excludeFromSemantics;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Tooltip(
        message: message,
        excludeFromSemantics: excludeFromSemantics,
        child: child,
      ),
    );
  }
}
