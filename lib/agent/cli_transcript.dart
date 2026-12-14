import '../ai/secret_masker.dart';
import '../terminal/tmux_viewport_padding.dart';
import 'agent_session_inspector.dart';
import 'terminal_screen_delta.dart';

typedef CliComposer = ({int start, int end, String draft});

/// Projects terminal UI onto conversation text while preserving answer lines.
class CliTranscript {
  const CliTranscript(this.agent);

  final String? agent;

  static final _fence = RegExp(
    r'^\s*[\u2022\u25cf⏺]?\s*(?:([\x60]{3,})|(~{3,}))',
  );
  static final _rule = RegExp(r'^(?:[─━]{3,}.*|[╭╰╮╯┌└┐┘│┃─━\s]+)$');
  static final _codexShortcutHint = RegExp(
    r'^(?:[←→][\uFE0E\uFE0F]?\s+for agents\b|\?\s+for shortcuts\b)',
    caseSensitive: false,
  );
  static final _keys = RegExp(
    r'^(?:(?:.*\s{2,})?(?:ctrl\+p|ctrl\+t) commands\s*$|'
    r'(?:⏵⏵|⏸)?\s*(?:bypass permissions|accept edits|plan mode|manual mode) on\b.*)$',
    caseSensitive: false,
  );
  static final _codexWarningCounter = RegExp(
    r'⚠[\uFE0E\uFE0F]?\s*\d+\s+warnings?\s*·\s*f2\s+to\s+view\s*$',
    caseSensitive: false,
  );
  // The default tmux status is a separate row below the Codex composer.
  static final _tmuxStatus = RegExp(r'^\[[^\]\r\n]+\]\s+\d+:[^\r\n]*\*');
  static final _codexWarningWrap = RegExp(
    r'^f2\s+to\s+view$',
    caseSensitive: false,
  );
  static final _codexStatus = RegExp(
    r'^(?:(?:gpt-|codex-|o\d)[\w.-]*(?:\s+(?:minimal|low|medium|high|xhigh|default))?'
    r'|[\w.-]+\s+default)'
    r'\s+·\s+(?:[~/]|\d+% context left\b|context\s+\d+%|[a-z]:\\)',
    caseSensitive: false,
  );
  static final _codexTimer = RegExp(
    r'^(?:[•◦]\s+[^()]+\((?:\d+h\s+)?(?:\d+m\s+)?\d+s\s+•\s*esc to interrupt\).*|'
    r'(?:─+\s*)?(?:Worked for (?:<1s|(?:\d+h\s+)?(?:\d+m\s+)?\d+s))'
    r'(?:\s*[·•]\s*(?:done\s+)?(?:.*\s)?\d{1,2}:\d{2}(?:\s+[AP]M)?)?(?:\s*─+)?|'
    r'done\s+\d{1,2}:\d{2}(?:\s+[AP]M)?)$',
    caseSensitive: false,
  );
  static final _claudeStatus = RegExp(
    r'^\[(?:Claude|Opus|Sonnet|Haiku|Fable)\b[^]]*\]\s+\S',
    caseSensitive: false,
  );
  static final _claudeTimer = RegExp(
    r'^[✻✶✳✽✢]\s+(?:\S+….*|\S+ for (?:\d+[hms]\s*)+|'
    r'Waiting for \d+ background agents? to finish)$',
    caseSensitive: false,
  );
  static final _opencodeStats = RegExp(
    r'^(?:▣\s+\S+\s+·\s+\S.*|\+ Thought\s+·\s+\d+(?:\.\d+)?m?s|'
    r'\w+\s+·\s+.+\s+·\s+\d+(?:\.\d+)?m?s(?:\s+·\s+\d+(?:\.\d+)? tok/s)?)$',
    caseSensitive: false,
  );
  static final _opencodeEdge = RegExp(r'^╹▀{3,}$');
  static final _opencodeModel = RegExp(r'^┃\s+\S+\s+·\s+\S');
  static final _shellPrefix = RegExp(
    r'^(?:\$\s|PS\s|[a-z]:\\|[^\s@]+@[^\s]+)',
    caseSensitive: false,
  );
  static final _liveActivity = RegExp(
    r'\(\S.*•\s*esc to interrupt\)|^[✻✶✳✽✢]\s+\S+…',
    caseSensitive: false,
  );
  static final _spacing = RegExp(r'\s+');

  RegExp? get _prompt => switch (agent) {
    'codex' => RegExp(r'^›\s*(.*)$'),
    'claude' => RegExp(r'^❯\s*(.*)$'),
    'opencode' => RegExp(r'^┃\s+(.*)$'),
    _ => null,
  };

  static final _choice = RegExp(r'^\d+[.)]\s+');
  static final _idle = RegExp(
    r'^(?:Ask Codex to do anything|Implement \{feature\}|'
    r'Find and fix a bug in @filename|Explain this codebase|Write tests for @filename|'
    r'Improve documentation in @filename|Summarize recent commits|Run /review on my current changes|'
    r'Try "[^"]+"|Ask anything(?:\.\.\.|…)?(?:\s+["“].*["”])?)$',
    caseSensitive: false,
  );

  static bool _isIdle(String draft) => draft.isEmpty || _idle.hasMatch(draft);

  static bool _isInterruptedStatus(String row) =>
      row == 'Esc to interrupt' || row == 'Esc to cancel';

  bool _isChrome(String row) =>
      _rule.hasMatch(row) ||
      _keys.hasMatch(row) ||
      _codexShortcutHint.hasMatch(row) ||
      _hasWarningCounter(row) ||
      _isInterruptedStatus(row) ||
      switch (agent) {
        'codex' => _codexStatus.hasMatch(row) || _codexTimer.hasMatch(row),
        'claude' => _claudeStatus.hasMatch(row) || _claudeTimer.hasMatch(row),
        'opencode' =>
          _opencodeEdge.hasMatch(row) || _opencodeStats.hasMatch(row),
        _ => false,
      };

  bool _isChromeAt(List<String> lines, int index) {
    final row = lines[index].trim();
    if (agent == 'codex' &&
        index == lines.length - 1 &&
        _tmuxStatus.hasMatch(row)) {
      return true;
    }
    if (_isChrome(row) || _wrappedWarningCounter(lines, index)) return true;
    // Codex can hard-wrap the final part of a long directory on narrow PTYs.
    if (agent != 'codex' || index == 0 || !lines[index].startsWith('  ')) {
      return false;
    }
    final before = lines[index - 1].trim();
    return _codexStatus.hasMatch(before) &&
        before.endsWith('-') &&
        RegExp(r'^[\w./\\-]{5,}$').hasMatch(row);
  }

  static bool _hasWarningCounter(String row) {
    final match = _codexWarningCounter.firstMatch(row);
    if (match == null) return false;
    return match.start == 0 || _codexShortcutHint.hasMatch(row);
  }

  /// Keep literal examples in code and text next to a right-aligned badge.
  static String withoutCodexFooterHints(String text) {
    if (!text.contains('⚠') &&
        !text.contains('←') &&
        !text.contains('→') &&
        !text.contains('?')) {
      return text;
    }
    final lines = text.split('\n');
    final code = _codeRows(lines);
    final result = <String>[];
    for (var i = 0; i < lines.length; i++) {
      final row = lines[i];
      if (!code[i]) {
        if (_codexShortcutHint.hasMatch(row.trim())) continue;
        final match = _codexWarningCounter.firstMatch(row);
        if (match != null) {
          final left = row.substring(0, match.start);
          if (left.trim().isEmpty) continue;
          if (left.endsWith('  ')) {
            result.add(left.trimRight());
            continue;
          }
        }
        if (_wrappedWarningCounter(lines, i)) continue;
      }
      result.add(row);
    }
    return result.join('\n');
  }

  static bool _wrappedWarningCounter(List<String> lines, int index) {
    final row = lines[index].trim();
    if (_codexWarningWrap.hasMatch(row) && index > 0) {
      return _hasWarningCounter('${lines[index - 1].trim()} $row');
    }
    if ((row.startsWith('⚠') || _codexShortcutHint.hasMatch(row)) &&
        index + 1 < lines.length) {
      return _hasWarningCounter('$row ${lines[index + 1].trim()}');
    }
    return false;
  }

  static bool _codexFooterAt(List<String> lines, int index) {
    final row = lines[index].trim();
    return _codexShortcutHint.hasMatch(row) ||
        _hasWarningCounter(row) ||
        _wrappedWarningCounter(lines, index);
  }

  static List<bool> _codeRows(List<String> lines) {
    String? open;
    final protected = <bool>[];
    for (final raw in lines) {
      final match = _fence.firstMatch(raw);
      final marker = match?[1] ?? match?[2];
      protected.add(open != null || marker != null);
      if (marker == null) continue;
      if (open == null) {
        open = marker;
      } else if (marker.startsWith(open) &&
          raw.substring(match!.end).trim().isEmpty) {
        open = null;
      }
    }
    return protected;
  }

  CliComposer? composer(String screen) =>
      _composer(screen.trimRight().split('\n'));

  CliComposer? _composer(List<String> lines) {
    final last = lines.length - 1;
    final code = _codeRows(lines);
    if (agent == 'codex' && code[last] && _codexFooterAt(lines, last)) {
      final live = _codexComposerAfterUnclosedFence(lines);
      if (live != null) return live;
    }
    if (agent == 'opencode') {
      for (var i = last; i >= 1 && last - i < 6; i--) {
        if (code[i] ||
            !_opencodeEdge.hasMatch(lines[i].trim()) ||
            !_opencodeModel.hasMatch(lines[i - 1].trim())) {
          continue;
        }
        var start = i - 1;
        while (start > 0 && lines[start - 1].trimLeft().startsWith('┃')) {
          start--;
        }
        final draft = lines
            .sublist(start, i - 1)
            .map((row) => row.trimLeft().substring(1).trimRight())
            .join('\n')
            .trim();
        return (
          start: start,
          end: last + 1,
          draft: _isIdle(draft) ? '' : draft,
        );
      }
    }

    final pattern = _prompt;
    if (pattern == null) return null;
    var end = last + 1;
    while (end > 0 &&
        !code[end - 1] &&
        (lines[end - 1].trim().isEmpty || _isChromeAt(lines, end - 1))) {
      end--;
    }
    if (end == 0) return null;
    if (agent == 'claude') {
      final status = lines.lastIndexWhere(
        (line) =>
            _claudeStatus.hasMatch(line.trim()) ||
            _keys.hasMatch(line.trim()) ||
            _codexShortcutHint.hasMatch(line.trim()),
      );
      final lowerRule = status > 0
          ? lines.lastIndexWhere(
              (line) => _rule.hasMatch(line.trim()),
              status - 1,
            )
          : -1;
      if (lowerRule >= 0) {
        final box = _claudeBox(lines, code, lowerRule, pattern);
        if (box != null) return box;
      }
    }
    if (agent == 'claude' && end <= last && _rule.hasMatch(lines[end].trim())) {
      final box = _claudeBox(lines, code, end, pattern);
      if (box != null) return box;
    }
    if (agent == 'codex') {
      final codex = _codexComposer(lines, code, end, pattern);
      if (codex != null) return codex;
    }
    final tail = lines[end - 1].trim();
    final draft = !code[end - 1] ? (pattern.firstMatch(tail)?[1]) : null;
    if (draft == null || _choice.hasMatch(draft)) return null;
    return (start: end - 1, end: last + 1, draft: _isIdle(draft) ? '' : draft);
  }

  CliComposer? _codexComposerAfterUnclosedFence(List<String> lines) {
    // The answer may contain an open Markdown fence while streaming. Require
    // a recognizable native prompt before treating the footer as UI.
    var sawStatus = false;
    for (var i = lines.length - 1; i >= 0; i--) {
      final row = lines[i].trim();
      sawStatus |= _codexStatus.hasMatch(row);
      if (row.isEmpty || _isChromeAt(lines, i)) continue;
      final input = _prompt?.firstMatch(row)?[1];
      if (input != null && _isIdle(input) && (input.isNotEmpty || sawStatus)) {
        return (start: i, end: lines.length, draft: '');
      }
      break;
    }
    return null;
  }

  CliComposer? _claudeBox(
    List<String> lines,
    List<bool> code,
    int end,
    RegExp pattern,
  ) {
    // The closing rule separates even wrapped drafts from Claude's status,
    // which may include a list of background agents below the model name.
    for (var i = end - 1; i > 0 && !code[i]; i--) {
      if (_rule.hasMatch(lines[i].trim())) break;
      final head = pattern.firstMatch(lines[i].trim());
      if (head != null && _rule.hasMatch(lines[i - 1].trim())) {
        final draft = [
          head[1]!,
          ...lines.sublist(i + 1, end),
        ].join('\n').trim();
        return (
          start: i,
          end: lines.length,
          draft: _isIdle(draft) ? '' : draft,
        );
      }
    }
    return null;
  }

  CliComposer? _codexComposer(
    List<String> lines,
    List<bool> code,
    int end,
    RegExp pattern,
  ) {
    // A status line provides the boundary for a composer with wrapped text.
    if (!lines
        .skip(end)
        .any(
          (row) =>
              _codexStatus.hasMatch(row.trim()) ||
              _codexShortcutHint.hasMatch(row.trim()) ||
              _hasWarningCounter(row.trim()),
        )) {
      return null;
    }
    for (var i = end - 1; i >= 0 && !code[i]; i--) {
      final raw = lines[i];
      final match = pattern.firstMatch(raw.trim());
      if (match != null && !_choice.hasMatch(match[1]!)) {
        final draft = [
          match[1]!,
          ...lines.sublist(i + 1, end),
        ].join('\n').trim();
        return (
          start: i,
          end: lines.length,
          draft: _isIdle(draft) ? '' : draft,
        );
      }
      if (!raw.startsWith('  ') ||
          raw.trim().isEmpty ||
          RegExp(r'^[●•◦⏺⎿]').hasMatch(raw.trimLeft())) {
        break;
      }
    }
    return null;
  }

  String _project(
    List<String> lines,
    List<bool> code, {
    int start = 0,
    required int end,
  }) {
    final content = <String>[
      for (var i = start; i < end; i++)
        if (code[i] || !_hideLine(lines, i)) lines[i].trimRight(),
    ];
    return content
        .skipWhile((row) => row.trim().isEmpty)
        .join('\n')
        .trimRight();
  }

  bool _hideLine(List<String> lines, int index) {
    final row = lines[index].trim();
    if (row.isEmpty) return false;
    if (_isChromeAt(lines, index)) return true;
    final marked = _prompt?.firstMatch(row)?[1];
    return marked != null &&
        (_isIdle(marked) ||
            RegExp(
              r'^\[Pasted (?:Content \d+ chars|~\d+ lines?)\]$',
              caseSensitive: false,
            ).hasMatch(marked));
  }

  List<int> _echoes(
    List<String> lines,
    List<bool> code,
    int end,
    String prompt,
  ) {
    final pattern = _prompt;
    final expected = _compact(prompt);
    if (pattern == null || expected.isEmpty) return const [];
    final matches = <int>[];
    for (var i = 0; i < end; i++) {
      if (code[i]) continue;
      final match = pattern.firstMatch(lines[i].trim());
      if (match == null) continue;
      final first = _compact(match[1]!);
      if (first.isEmpty || !expected.startsWith(first)) continue;
      var text = first;
      var next = i + 1;
      while (text != expected && next < end) {
        final row = lines[next].trim();
        final continuation = agent == 'opencode'
            ? (pattern.firstMatch(row)?[1])
            : row;
        if (continuation == null ||
            _isChrome(row) ||
            agent != 'opencode' && pattern.hasMatch(row)) {
          break;
        }
        text += _compact(continuation);
        if (!expected.startsWith(text)) break;
        next++;
      }
      if (text == expected) matches.add(next);
    }
    return matches;
  }

  static String _compact(String value) => value.replaceAll(_spacing, '');

  static final _codexTool = RegExp(r'^[•◦] (?:Ran|Explored|Searched|Called)\b');
  static final _toolHeader = RegExp(
    r'^(?:[●⏺] (?:Bash|Read|Edit|Write|Grep|Glob|Task|Agent|WebFetch|WebSearch|'
    r'Update|Search|List|Fetch|ApplyPatch|MultiEdit)\(|'
    r'[│┃] (?:Tool:|Bash:|Read:|Edit:|Grep:|Glob:|Search:|Apply patch:))',
  );
  static final _toolChild = RegExp(r'^(?:[└├⎿]\s|…\s|[+] \d+ lines?\b)');
  static final _toolIndent = RegExp(r'^\s{4,}\S');

  /// Split only identifiable tool logs. Keep unfamiliar output and fenced
  /// examples in the answer so a new CLI format cannot hide a conclusion.
  static ({String progress, String answer}) progressSections(String output) {
    final rows = withoutCodexFooterHints(output).split('\n');
    final code = _codeRows(rows);
    final progress = <String>[];
    final answer = <String>[];
    var inTool = false;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final trimmed = row.trimLeft();
      final nextIsToolOutput =
          i + 1 < rows.length && _toolChild.hasMatch(rows[i + 1].trimLeft());
      final header =
          !code[i] &&
          (_toolHeader.hasMatch(trimmed) ||
              nextIsToolOutput && _codexTool.hasMatch(trimmed));
      final child =
          !code[i] &&
          inTool &&
          (_toolChild.hasMatch(trimmed) || _toolIndent.hasMatch(row));
      if (header || child) {
        progress.add(row);
        inTool = true;
      } else {
        answer.add(row);
        inTool = false;
      }
    }
    return (
      progress: progress.join('\n').trimRight(),
      answer: answer
          .skipWhile((row) => row.trim().isEmpty)
          .join('\n')
          .trimRight(),
    );
  }

  /// If the CLI drew the submitted prompt, its end is the answer boundary.
  /// Comparing only changed lines can drop repetitions and matching fences.
  String reply(String before, String after, String prompt) {
    List<String> paneRows(String screen) =>
        TmuxViewportPadding.remove(screen).trimRight().split('\n');
    final previous = paneRows(before);
    final current = paneRows(after);
    final previousCode = _codeRows(previous);
    final currentCode = _codeRows(current);
    final previousEnd = _composer(previous)?.start ?? previous.length;
    final currentEnd = _composer(current)?.start ?? current.length;
    final beforeEcho = _echoes(previous, previousCode, previousEnd, prompt);
    final afterEcho = _echoes(current, currentCode, currentEnd, prompt);

    final previousText = _project(previous, previousCode, end: previousEnd);
    final currentText = _project(current, currentCode, end: currentEnd);
    String output;
    if (afterEcho.length > beforeEcho.length) {
      output = _project(
        current,
        currentCode,
        start: afterEcho.last,
        end: currentEnd,
      );
    } else {
      output = TerminalScreenDelta.compute(
        previousText,
        currentText,
        describeEmpty: false,
      );
    }
    return maskTerminalSecrets(output);
  }

  List<({String message, String output})> recover(List<String> screenRows) {
    final lines = TmuxViewportPadding.contentRows(screenRows);
    final pattern = _prompt;
    if (pattern == null) return const [];
    final code = _codeRows(lines);
    final composer = _composer(lines);
    final end = composer?.start ?? lines.length;
    var boundary = 0;
    for (var i = end - 1; i >= 0; i--) {
      if (!code[i] &&
          _shellPrefix.hasMatch(lines[i]) &&
          AgentSessionInspector.hasShellPrompt(lines[i])) {
        boundary = i + 1;
        break;
      }
    }
    final records = <({String message, String output})>[];
    String? message;
    var start = 0;
    void flush(int limit) {
      if (message == null) return;
      final output = _project(lines, code, start: start, end: limit);
      if (output.isNotEmpty) {
        records.add((
          message: maskTerminalSecrets(message),
          output: maskTerminalSecrets(output),
        ));
      }
    }

    for (var i = boundary; i < end; i++) {
      if (code[i]) continue;
      final row = lines[i].trim();
      final input = pattern.firstMatch(row)?[1];
      if (input == null || _choice.hasMatch(input)) continue;
      // OpenCode reuses the same gutter for user messages and tool output.
      if (agent == 'opencode' &&
          (i == 0 ||
              lines[i - 1].trim() != '┃' ||
              _opencodeModel.hasMatch(row) ||
              RegExp(r'^[⠀-⣿]').hasMatch(input))) {
        continue;
      }
      flush(i);
      if (_isIdle(input)) {
        message = null;
        continue;
      }
      final body = [input];
      while (i + 1 < end) {
        final next = lines[i + 1];
        // Claude/Codex use a two-column continuation gutter. OpenCode uses
        // the same border on each line of a submitted user bubble.
        final continuation = agent == 'opencode'
            ? (pattern.firstMatch(next.trim())?[1])
            : next.startsWith('  ') &&
                  i + 2 < end &&
                  !code[i + 1] &&
                  next.trim().isNotEmpty &&
                  !_isChrome(next.trim()) &&
                  !RegExp(r'^[●•⏺⎿›❯]').hasMatch(next.trimLeft()) &&
                  lines[i + 2].trim().isEmpty
            ? next.substring(2)
            : null;
        if (continuation == null) break;
        body.add(continuation);
        i++;
      }
      message = body.join('\n').trim();
      start = i + 1;
    }
    if (composer != null &&
        !lines
            .take(end)
            .toList()
            .reversed
            .where((row) => row.trim().isNotEmpty)
            .take(3)
            .any(_liveActivity.hasMatch)) {
      flush(end);
    }
    return records;
  }
}
