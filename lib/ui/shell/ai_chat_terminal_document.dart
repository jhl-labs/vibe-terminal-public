import '../../agent/cli_transcript.dart';
import '../../ai/secret_masker.dart';
import '../../terminal/gui/terminal_gui_document.dart';
import '../../terminal/tmux_viewport_padding.dart';

/// AI Chat copies and renders the same redacted document. Preserve the styles
/// of the surrounding terminal output when the projection changes text.
TerminalGuiDocument projectAiChatTerminalDocument(
  TerminalGuiDocument document,
) {
  final raw = document.text;
  final safe = maskTerminalSecrets(
    CliTranscript.withoutCodexFooterHints(TmuxViewportPadding.remove(raw)),
  );
  if (raw == safe) return document;

  var leading = 0;
  while (leading < raw.length &&
      leading < safe.length &&
      raw.codeUnitAt(leading) == safe.codeUnitAt(leading)) {
    leading++;
  }
  var rawEnd = raw.length;
  var safeEnd = safe.length;
  while (rawEnd > leading &&
      safeEnd > leading &&
      raw.codeUnitAt(rawEnd - 1) == safe.codeUnitAt(safeEnd - 1)) {
    rawEnd--;
    safeEnd--;
  }
  return TerminalGuiDocument([
    ...document.range(0, leading),
    if (safeEnd > leading)
      TerminalGuiRun(safe.substring(leading, safeEnd), 0, 0, 0),
    ...document.range(rawEnd, raw.length),
  ], truncated: document.truncated);
}
