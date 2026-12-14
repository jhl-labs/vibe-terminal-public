import '../../ai/secret_masker.dart';

/// A literal, case-insensitive query with a bounded, masked preview.
class SessionTextQuery {
  SessionTextQuery(String query)
    : _pattern = RegExp(RegExp.escape(query.trim()), caseSensitive: false);

  static const _previewSize = 160;
  final RegExp _pattern;

  bool get isEmpty => _pattern.pattern.isEmpty;

  String? previewOf(String line) {
    if (isEmpty || !_pattern.hasMatch(line)) return null;
    final masked = maskTerminalSecrets(line.trim());
    final match = _pattern.firstMatch(masked);
    final matchStart = match?.start ?? 0;
    final start = (matchStart - 42).clamp(0, masked.length);
    final end = (start + _previewSize).clamp(0, masked.length);
    final text = masked.substring(
      _scalarBoundary(masked, start),
      _scalarBoundary(masked, end),
    );
    return '${start > 0 ? '…' : ''}$text${end < masked.length ? '…' : ''}';
  }

  static int _scalarBoundary(String text, int index) {
    if (index > 0 && index < text.length) {
      final unit = text.codeUnitAt(index);
      if (unit >= 0xDC00 && unit <= 0xDFFF) return index - 1;
    }
    return index;
  }
}
