import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../agent/agent_chat_notifier.dart';
import '../../agent/cli_conversation_screen.dart';
import '../../agent/quiescence_detector.dart';
import '../../agent/terminal_conversation.dart';
import '../../ai/secret_masker.dart';
import '../../ai/terminal_reply_suggestions.dart';
import '../../app/theme.dart';
import '../../session/session.dart';
import '../../state/providers.dart';
import '../../terminal/gui/terminal_interaction_controller.dart';
import '../../terminal/gui/terminal_auto_reply.dart';
import '../terminal/gui/terminal_gui_mode.dart';
import '../terminal/gui/terminal_gui_document_view.dart';
import 'ai_chat_terminal_document.dart';
import '../../terminal/gui/terminal_reply_suggestion_controller.dart';
import '../terminal/gui/terminal_interaction_card.dart';
import '../terminal/gui/terminal_reply_suggestion_panel.dart';
import 'ai_data_consent.dart';

/// 채팅 기록, 실시간 TUI, 질문 카드는 같은 연결의 터미널을 사용한다.
class CliConversationPane extends ConsumerStatefulWidget {
  const CliConversationPane({
    super.key,
    required this.session,
    required this.timeline,
    required this.input,
    required this.focus,
    required this.sending,
    required this.document,
    this.onQuote,
  });
  final SessionInfo session;
  final Widget timeline;
  final TextEditingController input;
  final FocusNode focus;
  final bool sending;
  final bool document;
  final ValueChanged<String>? onQuote;

  @override
  ConsumerState<CliConversationPane> createState() =>
      _CliConversationPaneState();
}

class _CliConversationPaneState extends ConsumerState<CliConversationPane>
    with WidgetsBindingObserver {
  final _answer = TextEditingController();
  late final _terminal = widget.session.engine.terminal;
  late final _interaction = TerminalInteractionController(
    _terminal,
    title: () => widget.session.engine.title ?? '',
    canSend: _canControl,
  );
  late final _suggestions = TerminalReplySuggestionController(
    _terminal,
    _interaction,
    draft: () =>
        _interaction.prompt?.editing == true ? _answer.text : widget.input.text,
    conversationContext: () {
      final history = ref
          .read(terminalConversationProvider.notifier)
          .contextFor(widget.session);
      return [
        if (widget.session.persona case final persona?)
          '상대 에이전트 · ${persona.description}',
        if (history.isNotEmpty) '과거 CLI 대화 (참고용)\n$history',
        '현재 터미널',
      ].join('\n');
    },
  );
  late final _consent = AiDataConsent(store: ref.read(aiConsentStoreProvider));
  late final TerminalAutoReply _automatic;
  var _foreground = true;
  late CliConversationScreen _screen;
  Timer? _timer;
  bool _visitedDocument = false;
  String? _question;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _automatic = TerminalAutoReply(
      _terminal,
      title: () => widget.session.engine.title ?? '',
      history: ref.read(
        terminalDocumentReplyHistoryProvider(widget.session.authorizationId),
      ),
      canSuggest: () =>
          _canControl() &&
          !_suggestions.hasContent &&
          widget.input.text.isEmpty &&
          _answer.text.isEmpty,
      onReady: (isCurrent) async {
        final ai = ref.read(appSettingsProvider).ai;
        final store = ref.read(aiConsentStoreProvider);
        if (!await store.isApproved(AiDataConsent.destinationKey(ai)) ||
            !isCurrent() ||
            !_canControl()) {
          return;
        }
        await _suggestions.request(
          (settings) =>
              store.isApproved(AiDataConsent.destinationKey(settings)),
          isCurrent: () => isCurrent() && _canControl(),
        );
      },
    );
    _screen = CliConversationScreen.read(widget.session);
    _question = _interaction.prompt?.identity;
    _interaction.addListener(_changed);
    _terminal.addListener(_schedule);
    widget.input.addListener(_draftChanged);
    _answer.addListener(_draftChanged);
  }

  void _draftChanged() {
    _automatic.userInput();
    _suggestions.checkCurrent();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (foreground == _foreground) return;
    if (!foreground) {
      _automatic.setEnabled(false);
      _suggestions.clear();
    }
    setState(() => _foreground = foreground);
  }

  void _schedule() {
    _timer ??= Timer(const Duration(milliseconds: 180), () {
      _timer = null;
      final next = CliConversationScreen.read(widget.session);
      if (next.text != _screen.text || next.agent != _screen.agent) {
        setState(() => _screen = next);
      }
    });
  }

  void _changed() {
    final id = _interaction.prompt?.identity;
    if (_question != id) {
      _answer.clear();
      _question = id;
    }
    setState(() {});
  }

  bool _canControl() {
    if (!mounted || !_foreground || widget.sending) return false;
    final session = widget.session;
    if (ref.read(activeSessionIdProvider) != session.id ||
        !ref
            .read(sessionManagerProvider)
            .any(
              (s) =>
                  s.id == session.id &&
                  s.authorizationId == session.authorizationId &&
                  s.engine == session.engine &&
                  s.connectedAt == session.connectedAt &&
                  s.status == SessionStatus.connected,
            )) {
      return false;
    }
    if (ref.read(agentLabsEnabledProvider)) {
      final loop = ref.read(agentChatProvider);
      if (loop.isRunning && loop.allowedSessionIds.contains(session.id)) {
        return false;
      }
    }
    final current = CliConversationScreen.read(session);
    return !current.unsafe &&
        (current.agent != null || _interaction.captureCurrent() != null);
  }

  void _notify(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _key(
    TerminalKey key, {
    bool ctrl = false,
    bool shift = false,
  }) async {
    if (!_canControl() || _interaction.busy) {
      _notify('연결과 에이전트 상태를 확인하세요.');
      return;
    }
    final session = widget.session;
    final screen = CliConversationScreen.read(session).text;
    if (key == TerminalKey.enter || (ctrl && key == TerminalKey.keyC)) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(ctrl ? '실행 중단 · Ctrl+C' : '현재 선택 또는 입력 제출'),
          content: SelectableText(
            '${session.chatName}\n\n${maskTerminalSecrets(screen)}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(ctrl ? '중단' : 'Enter 전송'),
            ),
          ],
        ),
      );
      if (ok != true || !_canControl()) return;
      if (key == TerminalKey.enter &&
          CliConversationScreen.read(session).text != screen) {
        _notify('화면이 변경되어 제출하지 않았습니다.');
        return;
      }
    }
    if (key == TerminalKey.space) {
      _terminal.textInput(' ');
    } else if (!_terminal.keyInput(key, ctrl: ctrl, shift: shift)) {
      _notify('이 터미널에서 지원하지 않는 키입니다.');
    }
  }

  void _paste() {
    if (!_canControl() || _interaction.busy) return;
    final text = widget.input.text;
    if (text.isEmpty ||
        RegExp(r'[\x00-\x09\x0b-\x1f\x7f-\x9f]').hasMatch(text) ||
        text.contains('\n') && !_terminal.bracketedPasteMode) {
      _notify('현재 입력란에 붙여넣을 수 있는 텍스트를 확인하세요.');
      return;
    }
    _terminal.paste(text);
    widget.input.clear();
  }

  Future<void> _suggest() async {
    if (_suggestions.busy) {
      _automatic.dismiss();
      _suggestions.clear();
      return;
    }
    if (!_canControl()) {
      _notify('대화할 CLI 에이전트를 확인하세요.');
      return;
    }
    if (!_suggestions.configured) {
      _notify('답변 제안을 사용하려면 AI 연결을 먼저 설정하세요.');
      return;
    }
    await _suggestions.request((settings) async {
      if (!await _consent.request(context, settings) || !mounted) return false;
      return _canControl() &&
          AiDataConsent.destinationKey(settings) ==
              AiDataConsent.destinationKey(ref.read(appSettingsProvider).ai);
    }, isCurrent: _canControl);
  }

  Future<void> _pick(TerminalReplySuggestion item) async {
    if (!_canControl()) return;
    if (item.optionNumber == null) {
      final snapshot = _suggestions.take(item);
      if (snapshot == null) return;
      final input = snapshot.prompt == null ? widget.input : _answer;
      input.value = TextEditingValue(
        text: item.text,
        selection: TextSelection.collapsed(offset: item.text.length),
      );
      if (input == widget.input) widget.focus.requestFocus();
      return;
    }
    // 모델이 선택/승인할 수 없다. 실제 질문과 선택지를 사용자가 다시 확인한다.
    final question = _interaction.prompt;
    if (question == null) return;
    final index = question.options.indexWhere(
      (o) => o.number == item.optionNumber,
    );
    if (index < 0) return;
    final option = question.options[index];
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('CLI 답변 확인'),
        content: Text(
          '${question.question}\n\n${option.label}${option.custom ? '\n${item.text}' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('선택'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _suggestions.apply(
      item,
      canSend: _canControl,
      sendConversation: (_) {},
      sendEditing: (_, text) async {
        _answer.text = text;
        return true;
      },
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _automatic.dispose();
    _timer?.cancel();
    _terminal.removeListener(_schedule);
    widget.input.removeListener(_draftChanged);
    _answer.removeListener(_draftChanged);
    _interaction.removeListener(_changed);
    _suggestions.dispose();
    _interaction.dispose();
    _answer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final connected = session.status == SessionStatus.connected;
    final prompt = _interaction.prompt;
    final agent = prompt?.agent ?? _screen.agent;
    final available = connected && !_screen.unsafe && agent != null;
    final live = widget.document;
    _visitedDocument |= live;
    final working = QuiescenceDetector.hasWorkingIndicator(_screen.text);
    final label = !connected
        ? session.status.label
        : prompt != null
        ? '응답 대기'
        : !available
        ? 'CLI 확인 필요'
        : working
        ? '작업 중'
        : _screen.ready
        ? '입력 가능'
        : '화면 확인';
    final settings = ref.watch(appSettingsProvider);
    ref.watch(terminalDocumentReplyHistoryProvider(session.authorizationId));
    final reserved =
        ref.watch(agentLabsEnabledProvider) &&
        ref.watch(
          agentChatProvider.select(
            (state) =>
                state.isRunning && state.allowedSessionIds.contains(session.id),
          ),
        );
    final canUseControls =
        available && _foreground && !reserved && !widget.sending;
    final canSuggest = canUseControls && TickerMode.valuesOf(context).enabled;
    _suggestions.configure(
      settings.ai,
      ref.watch(aiChatServiceProvider),
      enabled: canSuggest,
    );
    _automatic.setEnabled(
      canSuggest && _suggestions.configured && settings.ai.autoReplySuggestions,
    );
    return ListenableBuilder(
      listenable: _suggestions,
      builder: (context, _) => LayoutBuilder(
        builder: (context, bounds) {
          final small = bounds.maxHeight < 210;
          return Column(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Offstage(
                                  offstage: live,
                                  child: widget.timeline,
                                ),
                                if (_visitedDocument)
                                  Offstage(
                                    offstage: !live,
                                    child: ExcludeFocus(
                                      excluding: !live,
                                      child: TickerMode(
                                        enabled: live,
                                        child: TerminalGuiDocumentView(
                                          onQuote: widget.onQuote,
                                          terminal: _terminal,
                                          theme: session.terminalPreferences
                                              .applyTo(settings)
                                              .resolvedTerminalTheme,
                                          fontSize: settings.ai.chatFontSize,
                                          active: live,
                                          compact: true,
                                          projection:
                                              projectAiChatTerminalDocument,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (available && prompt != null)
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxHeight:
                                    (bounds.maxHeight - 44).clamp(
                                      0.0,
                                      bounds.maxHeight,
                                    ) *
                                    (small ? .9 : .72),
                              ),
                              child: TerminalInteractionCard(
                                key: ValueKey(prompt.identity),
                                controller: _interaction,
                                prompt: prompt,
                                input: _answer,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (_suggestions.hasContent)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: Material(
                          color: VibeColors.surfaceHigh,
                          child: TerminalReplySuggestionPanel(
                            controller: _suggestions,
                            onSelected: _pick,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (live && bounds.maxHeight > 90)
                SizedBox(
                  height: 36,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        PopupMenuButton<TerminalKey>(
                          tooltip: 'CLI 단축키',
                          enabled: canUseControls,
                          icon: const Icon(Icons.keyboard_outlined, size: 18),
                          onSelected: (key) => _key(
                            key,
                            ctrl:
                                key != TerminalKey.tab &&
                                key != TerminalKey.space,
                            shift: key == TerminalKey.tab,
                          ),
                          itemBuilder: (_) => [
                            for (final (label, key) in const [
                              ('Shift+Tab', TerminalKey.tab),
                              ('Space', TerminalKey.space),
                              ('Ctrl+P', TerminalKey.keyP),
                              ('Ctrl+O', TerminalKey.keyO),
                              ('Ctrl+R', TerminalKey.keyR),
                              ('Ctrl+T', TerminalKey.keyT),
                              ('Ctrl+U', TerminalKey.keyU),
                            ])
                              PopupMenuItem(value: key, child: Text(label)),
                          ],
                        ),
                        for (final (name, key) in const [
                          ('↑', TerminalKey.arrowUp),
                          ('↓', TerminalKey.arrowDown),
                          ('←', TerminalKey.arrowLeft),
                          ('→', TerminalKey.arrowRight),
                          ('Tab', TerminalKey.tab),
                          ('⌫', TerminalKey.backspace),
                          ('Enter', TerminalKey.enter),
                        ])
                          TextButton(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(36, 32),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                            ),
                            onPressed: canUseControls ? () => _key(key) : null,
                            child: Text(name),
                          ),
                        TextButton(
                          onPressed: canUseControls ? _paste : null,
                          child: const Text('입력만'),
                        ),
                      ],
                    ),
                  ),
                ),
              if (bounds.maxHeight > 44)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          [?agent, label].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: prompt == null
                                ? VibeColors.onSurfaceMuted
                                : VibeColors.warning,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '최근 대화로 답변 제안',
                        visualDensity: VisualDensity.compact,
                        onPressed:
                            canUseControls &&
                                (_suggestions.busy || _suggestions.canRequest)
                            ? _suggest
                            : null,
                        icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(36, 32),
                          padding: EdgeInsets.zero,
                        ),
                        onPressed: canUseControls
                            ? () => _key(TerminalKey.escape)
                            : null,
                        child: const Text('Esc'),
                      ),
                      IconButton(
                        tooltip: '실행 중단 (Ctrl+C 전송)',
                        visualDensity: VisualDensity.compact,
                        onPressed: canUseControls
                            ? () => _key(TerminalKey.keyC, ctrl: true)
                            : null,
                        icon: const Icon(Icons.stop_circle_outlined, size: 19),
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
