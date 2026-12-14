import '../ai/secret_masker.dart';
import '../session/session.dart';
import '../terminal/gui/terminal_gui_document.dart';
import '../terminal/gui/terminal_interaction.dart';
import '../terminal/tmux_viewport_padding.dart';
import 'agent_session_inspector.dart';
import 'cli_transcript.dart';

/// Only terminal text that belongs to a live CLI is a candidate for chat.
class CliConversationScreen {
  CliConversationScreen(String screen, String? title)
    : text = TmuxViewportPadding.remove(screen),
      _title = title;

  final String? _title;

  factory CliConversationScreen.read(SessionInfo session) {
    final terminal = session.engine.terminal;
    session.engine.recentPlainText(maxLines: 1);
    final screen = TerminalGuiDocument.capture(
      terminal,
      maxLines: terminal.viewHeight.clamp(1, 200),
      maxCharacters: 12000,
    );
    return CliConversationScreen(screen.text, session.engine.title);
  }

  final String text;
  late final inspection = AgentSessionInspector.inspect(
    text,
    title: _title,
    liveSession: true,
  );

  static final _sensitive = RegExp(
    r'(?:password(?: for \S+)?|passphrase|verification code|one.time (?:code|password)|enter (?:your )?(?:token|api key|pin)|비밀번호|암호|인증번호)\s*[:：?]?\s*$',
    caseSensitive: false,
  );
  static final _marker = RegExp(
    r'^[❯›>]|^(?:[│┃]\s*)?(?:Type your message or @path/to/file|Ask anything)',
    caseSensitive: false,
  );
  static final _empty = RegExp(
    r'^(?:[❯›>]|›\s+(?:Ask Codex to do anything|Implement \{feature\}|'
    r'Find and fix a bug in @filename|Explain this codebase|Write tests for @filename|'
    r'Improve documentation in @filename|Summarize recent commits|Run /review on my current changes)|'
    r'[❯>]\s+Try "[^"]+"|(?:[>│┃]\s*)?Type your message or @path/to/file(?:\s*[│┃])?|'
    r'(?:┃\s*)?Ask anything(?:\.\.\.|…)?(?:\s+["“].*["”])?(?:\s*[┃│])?)$',
    caseSensitive: false,
  );
  static final _menu = RegExp(r'^[❯›>]\s*\d+[.)]\s+');

  bool get unsafe =>
      AgentSessionInspector.hasShellPrompt(text) || sensitiveInput;

  /// 비밀번호·인증번호처럼 기록하거나 대신 입력하면 안 되는 질문이 떠 있는지.
  bool get sensitiveInput =>
      _sensitive.hasMatch(text.trimRight().split('\n').last);

  late final String? _lastLine = text
      .split('\n')
      .reversed
      .map((line) => line.trimRight())
      .where((line) => line.trim().isNotEmpty)
      .firstOrNull;

  static final _promptEnd = RegExp(r'[$#%>]$');
  static final _fancyPromptEnd = RegExp(r'[❯➜λ»]$');

  /// 일반 셸이 빈 프롬프트에서 명령을 기다리는지. 코딩 에이전트가 아닌 셸도
  /// 터미널 대화로 제어할 수 있게 한다. 입력 중인 명령이 남아 있으면 아니다.
  bool get shellReady {
    final last = _lastLine;
    if (last == null || sensitiveInput) return false;
    if (AgentSessionInspector.hasShellPrompt(last) &&
        _promptEnd.hasMatch(last)) {
      return true;
    }
    // starship·oh-my-zsh처럼 ❯·➜로 끝나는 프롬프트는 제목이 셸일 때만 믿는다.
    // Claude Code의 빈 입력창(❯)과 헷갈리지 않게 하기 위해서다.
    final title = _title;
    return title != null &&
        AgentSessionInspector.isShellTitle(title) &&
        _fancyPromptEnd.hasMatch(last);
  }

  /// 셸 프롬프트 줄에 방금 입력한 명령이 보이는지. 자동 제안이 뒤에 붙어도
  /// 받아들이도록 포함 여부로 본다.
  ///
  /// 터미널 폭을 넘는 명령은 여러 줄로 나뉘어 그려지므로, 마지막 몇 줄을 공백
  /// 없이 이어 붙여 비교한다.
  bool showsShellCommand(String command) {
    final wanted = _compact(command);
    if (wanted.isEmpty) return false;
    final rows = text.trimRight().split('\n');
    // 명령 길이만큼 줄을 넉넉히 본다(한 줄에 최소 20칸으로 가정).
    final take = (wanted.length ~/ 20 + 2).clamp(2, 40);
    final tail = rows.skip((rows.length - take).clamp(0, rows.length));
    return _compact(tail.join()).contains(wanted);
  }

  static String _compact(String value) => value.replaceAll(RegExp(r'\s'), '');

  /// 셸 명령 뒤에 새로 나온 출력. 명령 에코 줄과 다시 나타난 빈 프롬프트는 뺀다.
  static String shellOutput(String delta, String command, {String? title}) {
    final lines = delta.split('\n');
    // 여러 줄로 나뉜 명령도 에코로 보고 지운다.
    final wanted = _compact(command);
    var seen = '';
    var echo = -1;
    for (var i = 0; i < lines.length && wanted.isNotEmpty; i++) {
      seen += _compact(lines[i]);
      if (seen.contains(wanted)) {
        echo = i;
        break;
      }
    }
    if (echo >= 0) lines.removeRange(0, echo + 1);
    while (lines.isNotEmpty &&
        (lines.last.trim().isEmpty ||
            CliConversationScreen(lines.last, title).shellReady)) {
      lines.removeLast();
    }
    return maskTerminalSecrets(lines.join('\n').trimRight());
  }

  late final String? agent = _identify();

  String? _identify() {
    if (unsafe) return null;
    if (inspection.isConfirmedAgent && inspection.agentHint != 'vim') {
      return inspection.agentHint;
    }
    final footer = text
        .trimRight()
        .split('\n')
        .reversed
        .take(8)
        .join('\n')
        .toLowerCase();
    if (input?.startsWith('❯') == true &&
        (footer.contains('? for shortcuts') ||
            inspection.agentHint == 'claude')) {
      return 'claude';
    }
    if (input?.startsWith('›') == true &&
        (footer.contains('context left') ||
            footer.contains('? for shortcuts'))) {
      return 'codex';
    }
    if ((footer.contains('ctrl+p') || footer.contains('tab agents')) &&
        (footer.contains('ask anything') ||
            const CliTranscript('opencode').composer(text) != null)) {
      return 'opencode';
    }
    return null;
  }

  late final String? input = text
      .split('\n')
      .reversed
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .take(8)
      .where(_marker.hasMatch)
      .firstOrNull;
  late final _composer = CliTranscript(agent).composer(text);
  bool get ready =>
      _composer?.draft.isEmpty ?? (input != null && _empty.hasMatch(input!));

  // Codex wraps input at the pane width and indents continuation rows.
  // Only compare the current composer, never a similar request in history.
  static bool _matchesDraft(String? draft, String prompt) {
    if (draft == prompt) return true;
    if (draft == null || !draft.contains('\n')) return false;
    var remaining = prompt;
    for (final line in draft.split('\n')) {
      final part = line.trim();
      if (!remaining.startsWith(part)) return false;
      remaining = remaining.substring(part.length).trimLeft();
    }
    return remaining.isEmpty;
  }

  static final _pastedContent = RegExp(r'^\[Pasted Content (\d+) chars\]$');

  bool showsSubmittedText(
    String agent,
    String prompt, {
    bool bracketedPaste = false,
  }) {
    if (unsafe || prompt.isEmpty) return false;
    final draft = CliTranscript(agent).composer(text)?.draft;
    if (agent == 'codex' && draft != null) {
      if (_matchesDraft(draft, prompt)) return true;
      // 긴 붙여넣기는 Codex가 본문 대신 유니코드 문자 수만 표시한다.
      final count = _pastedContent.firstMatch(draft)?[1];
      return bracketedPaste &&
          count != null &&
          count == prompt.runes.length.toString();
    }
    if (draft == prompt) return true;
    final prefix = switch (agent) {
      'claude' => '❯',
      'codex' => '›',
      'opencode' => '┃',
      _ => null,
    };
    return prefix != null &&
        text.trimRight().split('\n').reversed.take(8).any((row) {
          final line = row.trim();
          return line.startsWith(prefix) && line.substring(1).trim() == prompt;
        });
  }

  String withoutCodexDraft(String? agent, String prompt) {
    if (agent != 'codex') return text;
    final box = const CliTranscript('codex').composer(text);
    if (box != null && _matchesDraft(box.draft, prompt)) {
      final rows = text.split('\n');
      // Keep approval requests and status lines outside the matched input.
      rows.replaceRange(box.start, box.start + box.draft.split('\n').length, [
        '›',
      ]);
      return rows.join('\n');
    }
    final draft = input;
    if (draft == null ||
        !draft.startsWith('›') ||
        draft.substring(1).trim() != prompt) {
      return text;
    }
    final rows = text.split('\n');
    final composer = rows.lastIndexWhere((row) => row.trim() == draft);
    rows[composer] = '›';
    return rows.join('\n');
  }

  String? get visibleDraft {
    final composer = _composer;
    if (composer != null) {
      return composer.draft.isEmpty ? null : composer.draft;
    }
    final line = input;
    if (line == null || ready || _menu.hasMatch(line)) return null;
    return line.replaceFirst(RegExp(r'^[❯›>]\s*'), '').trim();
  }

  List<({String message, String output})> recover(String buffer) =>
      CliTranscript(agent).recover(buffer.trimRight().split('\n'));
}

/// Reconstruct only submitted agent text. No per-key logs, no shell history.
/// For cursor edits/history recall use the CLI's rendered editor at submission.
class CliInputTracker {
  CliInputTracker(this.session, this.onSubmitted);
  SessionInfo session;
  final void Function(String message) onSubmitted;
  final _draft = StringBuffer();
  bool _edited = false;
  bool _ignored = false;
  String? _agent;
  static final _paste = RegExp(r'^\x1b\[200~([\s\S]*)\x1b\[201~$');
  static final _control = RegExp(r'[\x00-\x09\x0b-\x1f\x7f-\x9f]');

  void reset() {
    _draft.clear();
    _edited = false;
    _ignored = false;
    _agent = null;
  }

  void add(String data) {
    if (data.isEmpty || data == '\x1b[I' || data == '\x1b[O') return;
    if (data == '\x03' || data == '\x1b' || data == '\x15') {
      reset();
      return;
    }
    final paste = _paste.firstMatch(data)?[1];
    final submit =
        paste == null && (data.endsWith('\r') || data.endsWith('\n'));
    if (_ignored) {
      if (submit) reset();
      return;
    }
    if (paste == null && data.startsWith('\x1b')) {
      if (RegExp(r'^\x1b(?:\[|O)[ABCDHF]').hasMatch(data)) _edited = true;
      return;
    }
    final value = (paste ?? (submit ? data.trimRight() : data))
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    CliConversationScreen? live;
    if (_agent == null || submit) {
      live = CliConversationScreen.read(session);
      final prompt = TerminalInteraction.capture(
        session.engine.terminal,
        title: session.engine.title ?? '',
      );
      final known = _agent;
      final agent =
          prompt?.agent ??
          live.agent ??
          (known != null && live.showsSubmittedText(known, _draft.toString())
              ? known
              : null);
      if (live.unsafe ||
          !const {'claude', 'codex', 'opencode'}.contains(agent) ||
          (_agent != null && _agent != agent) ||
          (prompt == null && live.input == null && agent != 'opencode')) {
        reset();
        _ignored = !submit;
        return;
      }
      _agent = agent;
      if (prompt != null && !prompt.editing) {
        final index = submit
            ? prompt.selected
            : agent == 'opencode' && !prompt.horizontal
            ? (int.tryParse(data) ?? 0) - 1
            : -1;
        if (index >= 0 &&
            index < prompt.options.length &&
            !prompt.options[index].custom) {
          final choice = prompt.options[index].label;
          reset();
          onSubmitted(maskTerminalSecrets('선택 · $choice'));
        } else if (submit) {
          reset();
        }
        return;
      }
    }
    if (_control.hasMatch(value)) {
      _edited = true;
    } else if (_draft.length + value.length <= 16000) {
      _draft.write(value);
    } else {
      _edited = true;
    }
    if (!submit) return;
    final message =
        (_edited || _draft.isEmpty ? live?.visibleDraft : _draft.toString())
            ?.trim();
    reset();
    if (message != null && message.isNotEmpty) {
      onSubmitted(maskTerminalSecrets(message));
    }
  }
}
