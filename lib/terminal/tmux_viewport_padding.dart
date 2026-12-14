/// tmux draws unused rows below a smaller shared window as DEC ACS dots
/// (U+00B7 after xterm interprets them). These are outside the pane.
class TmuxViewportPadding {
  const TmuxViewportPadding._();

  static final _dots = RegExp(r'^·{12,}$');
  static final _border = RegExp(r'^─{12,}(?:┘(·+))?$');

  // Recognize a rectangular suffix of equal-width rows, not individual dots.
  static int _paddingStart(List<String> rows) {
    var end = rows.length;
    while (end > 0 && rows[end - 1].trimRight().isEmpty) {
      end--;
    }
    if (end < 3) return rows.length;
    final bottom = rows[end - 1].trimRight();
    if (!_dots.hasMatch(bottom)) return rows.length;

    var start = end - 1;
    while (start > 0 && rows[start - 1].trimRight() == bottom) {
      start--;
    }
    if (end - start < 3) return rows.length;
    return start;
  }

  static List<String> contentRows(List<String> rows) {
    var end = _paddingStart(rows);
    if (end == rows.length) return rows;
    final border = end > 0
        ? _border.firstMatch(rows[end - 1].trimRight())
        : null;
    if (border != null) end--;
    final rightDots = border?[1];
    if (rightDots == null) return rows.sublist(0, end);
    // A bottom-right corner identifies the exact width of the right gutter.
    final rightGutter = '│$rightDots';
    return [
      for (final row in rows.take(end))
        if (row.trimRight().endsWith(rightGutter))
          row
              .trimRight()
              .substring(0, row.trimRight().length - rightGutter.length)
              .trimRight()
        else
          row,
    ];
  }

  static String remove(String screen) {
    if (!screen.trimRight().endsWith('·')) return screen;
    final rows = screen.split('\n');
    final pane = contentRows(rows);
    return identical(pane, rows) ? screen : pane.join('\n').trimRight();
  }
}
