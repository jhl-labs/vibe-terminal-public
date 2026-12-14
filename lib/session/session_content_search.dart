import '../data/models/session_text_query.dart';
import '../data/repositories/session_log_repository.dart';
import '../terminal/tmux_viewport_padding.dart';
import 'session.dart';

typedef SessionContentMatches = ({
  Map<String, String> previews,
  bool incomplete,
});

/// Searches the current buffer first, then retained logs of the same open tab.
/// Only one preview per session is retained.
Future<SessionContentMatches> searchSessionContents(
  List<SessionInfo> sessions,
  SessionLogRepository Function() loadRepository,
  String text, {
  required bool Function() isCanceled,
}) async {
  final query = SessionTextQuery(text);
  final previews = <String, String>{};
  final missing = <String, String>{};
  if (query.isEmpty) return (previews: previews, incomplete: false);

  for (final session in sessions) {
    // Large workspaces can have many populated scrollbacks. Yield between
    // tabs so cancellation, typing and terminal rendering can run.
    await Future<void>.delayed(Duration.zero);
    if (isCanceled()) return (previews: previews, incomplete: false);

    final engine = session.engine;
    final buffer = TmuxViewportPadding.remove(
      engine.recentPlainText(maxLines: engine.terminal.buffer.height),
    );
    for (final line in buffer.split('\n').reversed) {
      final preview = query.previewOf(line);
      if (preview == null) continue;
      previews[session.id] = '터미널 · $preview';
      break;
    }
    if (!previews.containsKey(session.id)) {
      missing[session.id] = session.host.id;
    }
  }

  if (missing.isEmpty || isCanceled()) {
    return (previews: previews, incomplete: false);
  }
  try {
    final retained = await loadRepository().findSessionText(
      missing,
      query,
      isCanceled: isCanceled,
    );
    return (
      previews: {
        ...previews,
        for (final entry in retained.previews.entries)
          entry.key: '저장된 로그 · ${entry.value}',
      },
      incomplete: retained.incomplete,
    );
  } catch (_) {
    return (previews: previews, incomplete: true);
  }
}
