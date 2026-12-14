import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../../app/theme.dart';
import '../../../ai/ai_chat_service.dart';
import '../../../ai/terminal_recap.dart';
import '../../../ai/terminal_reply_suggestions.dart';
import '../../../settings/app_settings.dart';
import '../../../state/providers.dart';
import '../../../session/session.dart';
import '../../../terminal/gui/terminal_gui_document.dart';
import '../../../terminal/gui/terminal_interaction_controller.dart';
import '../../../terminal/gui/terminal_interaction.dart';
import '../../../terminal/gui/terminal_auto_reply.dart';
import '../../../terminal/gui/terminal_reply_suggestion_controller.dart';
import '../../shell/ai_data_consent.dart';
import 'terminal_interaction_card.dart';
import 'terminal_gui_mode.dart';
import 'terminal_gui_document_view.dart';
import '../terminal_native_text_input.dart';
import 'terminal_gui_links.dart';
import 'terminal_reply_suggestion_panel.dart';
import 'terminal_reply_overlay.dart';

class TerminalGuiSurface extends ConsumerStatefulWidget {
  const TerminalGuiSurface({
    super.key,
    required this.session,
    required this.theme,
    required this.fontSize,
    required this.terminal,
    this.terminalInputActivity,
    this.onReplyOverlayOpened,
    this.onReplyOverlayClosed,
  });
  final SessionInfo session;
  final TerminalTheme theme;
  final double fontSize;
  final Widget terminal;
  final Listenable? terminalInputActivity;
  final VoidCallback? onReplyOverlayOpened;
  final VoidCallback? onReplyOverlayClosed;

  @override
  ConsumerState<TerminalGuiSurface> createState() => _TerminalGuiSurfaceState();
}

class _TerminalGuiSurfaceState extends ConsumerState<TerminalGuiSurface> {
  var _visited = false;

  /// 퍼피 ReCap에 보낼 사용자 입력. 새 키 기록기를 두지 않고 세션 로그의
  /// `[input]` 줄을 재사용해 비밀번호 프롬프트 가림 처리를 그대로 따른다.
  /// 로그가 없는 세션은 빈 목록을 돌려 화면 출력만 요약하게 한다.
  Future<List<String>> _recapInputs() async {
    final logId = ref
        .read(sessionManagerProvider.notifier)
        .logIdOf(widget.session.id);
    if (logId == null || logId.trim().isEmpty) return const [];
    final tail = await ref
        .read(sessionLogRepositoryProvider)
        .readPlainTextTailById(
          logId,
          maxLines: TerminalRecapService.inputLogLines,
        );
    return TerminalRecapService.inputsFromSessionLog(tail);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(
      terminalGuiModesProvider.select((ids) => ids.contains(widget.session.id)),
    );
    _visited |= enabled;
    final history = ref.watch(
      terminalDocumentReplyHistoryProvider(widget.session.authorizationId),
    );
    final panel = ref.watch(rightPanelProvider);
    final chatOwnsSuggestions =
        panel.open &&
        panel.tool == RightPanelTool.aiChat &&
        ref.watch(activeSessionIdProvider) == widget.session.id;
    return Stack(
      fit: StackFit.expand,
      children: [
        Offstage(
          offstage: enabled,
          child: ExcludeFocus(
            excluding: enabled,
            child: TerminalReplyOverlay(
              terminal: widget.session.engine.terminal,
              connected: widget.session.status == SessionStatus.connected,
              active: !enabled,
              automaticReplies: !chatOwnsSuggestions,
              agentTitle: () => widget.session.engine.title ?? '',
              aiSettings: ref.watch(appSettingsProvider.select((s) => s.ai)),
              aiService: ref.watch(aiChatServiceProvider),
              aiConsentStore: ref.watch(aiConsentStoreProvider),
              inputActivity: widget.terminalInputActivity,
              autoReplyHistory: history,
              recapInputs: _recapInputs,
              onOpened: widget.onReplyOverlayOpened,
              onClosed: widget.onReplyOverlayClosed,
              child: widget.terminal,
            ),
          ),
        ),
        if (_visited)
          Offstage(
            offstage: !enabled,
            child: ExcludeFocus(
              excluding: !enabled,
              child: TickerMode(
                enabled: enabled,
                child: TerminalGuiView(
                  autoReplyHistory: history,
                  active: enabled,
                  terminal: widget.session.engine.terminal,
                  connected: widget.session.status == SessionStatus.connected,
                  theme: widget.theme,
                  fontSize: widget.fontSize,
                  agentTitle: () => widget.session.engine.title ?? '',
                  aiSettings: ref.watch(
                    appSettingsProvider.select((s) => s.ai),
                  ),
                  aiService: ref.watch(aiChatServiceProvider),
                  aiConsentStore: ref.watch(aiConsentStoreProvider),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class TerminalGuiView extends StatefulWidget {
  const TerminalGuiView({
    super.key,
    required this.terminal,
    required this.connected,
    required this.theme,
    required this.fontSize,
    this.active = true,
    this.agentTitle,
    this.aiSettings,
    this.aiService,
    this.aiConsentStore,
    this.autoReplyHistory,
    this.canControl,
    this.initialDraft,
    this.onDraft,
    this.documentProjection,
    this.onQuote,
    this.compact = false,
  });

  final Terminal terminal;
  final bool connected;
  final TerminalTheme theme;
  final double fontSize;
  final bool active;
  final String Function()? agentTitle;
  final AiSettings? aiSettings;
  final AiChatService? aiService;
  final AiConsentStore? aiConsentStore;
  final TerminalAutoReplyHistory? autoReplyHistory;
  final bool Function()? canControl;
  final TextEditingValue? initialDraft;
  final ValueChanged<TextEditingValue>? onDraft;
  final ValueChanged<String>? onQuote;
  final TerminalGuiDocument Function(TerminalGuiDocument)? documentProjection;
  final bool compact;

  @override
  State<TerminalGuiView> createState() => _TerminalGuiViewState();
}

class _TerminalGuiViewState extends State<TerminalGuiView>
    with WidgetsBindingObserver {
  final _reader = GlobalKey<TerminalGuiDocumentViewState>();
  late TerminalInteractionController _interaction;
  late TerminalReplySuggestionController _suggestions;
  late AiDataConsent _aiConsent;
  late TerminalAutoReply _automatic;
  late AiConsentStore _consentStore;
  final _input = TextEditingController();
  final _replyInput = TextEditingController();
  String? _replyIdentity;
  final _inputFocus = FocusNode();
  var _visible = true;
  var _appActive = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _input.value = widget.initialDraft ?? TextEditingValue.empty;
    _attach();
    _input.addListener(_commandDraftChanged);
    _replyInput.addListener(_draftChanged);
    _consentStore = widget.aiConsentStore ?? AiConsentStore();
    _aiConsent = AiDataConsent(store: _consentStore);
    _inputFocus.onKeyEvent = _handleInputKey;
  }

  void _attach() {
    _replyInput.clear();
    _replyIdentity = null;
    _interaction = TerminalInteractionController(
      widget.terminal,
      title: () => widget.agentTitle?.call() ?? '',
      canSend: () => _canControl,
    )..addListener(_interactionChanged);
    _replyIdentity = _interaction.prompt?.identity;
    _interaction.setEnabled(
      _visible && _appActive && widget.active && widget.connected,
    );
    _suggestions = TerminalReplySuggestionController(
      widget.terminal,
      _interaction,
      draft: () => _interaction.captureCurrent()?.editing == true
          ? _replyInput.text
          : _input.text,
    )..addListener(_suggestionsChanged);
    _automatic = TerminalAutoReply(
      widget.terminal,
      history: widget.autoReplyHistory,
      title: () => widget.agentTitle?.call() ?? '',
      canSuggest: () =>
          _canControl &&
          !_suggestions.hasContent &&
          _input.text.isEmpty &&
          _replyInput.text.isEmpty &&
          !_composing,
      onReady: (current) async {
        final settings = widget.aiSettings;
        if (settings == null ||
            !await _consentStore.isApproved(
              AiConsentStore.destinationKey(settings),
            ) ||
            !current() ||
            !_canControl) {
          return;
        }
        await _suggestions.request(
          (settings) =>
              _consentStore.isApproved(AiConsentStore.destinationKey(settings)),
          isCurrent: () => current() && _canControl,
        );
      },
    );
    _configureSuggestions();
  }

  void _suggestionsChanged() {
    if (mounted) setState(() {});
  }

  void _commandDraftChanged() {
    widget.onDraft?.call(_input.value.copyWith(composing: TextRange.empty));
    _draftChanged();
  }

  void _draftChanged() {
    _automatic.userInput();
    _suggestions.checkCurrent();
  }

  void _dismissSuggestions() {
    _automatic.dismiss();
    _suggestions.clear();
  }

  void _configureSuggestions() {
    _suggestions.configure(
      widget.aiSettings,
      widget.aiService,
      enabled: _visible && _appActive && widget.active && widget.connected,
    );
    _automatic.setEnabled(
      _visible &&
          _appActive &&
          widget.active &&
          widget.connected &&
          _suggestions.configured &&
          widget.aiSettings?.autoReplySuggestions == true,
    );
  }

  Future<void> _requestSuggestions() async {
    if (_suggestions.busy) {
      _dismissSuggestions();
      return;
    }
    await _suggestions.request(
      (settings) => _aiConsent.request(context, settings),
      isCurrent: () => _canControl,
    );
  }

  Future<void> _applySuggestion(TerminalReplySuggestion suggestion) async {
    bool canSend() =>
        _canControl &&
        !_composing &&
        !(_replyInput.value.composing.isValid &&
            !_replyInput.value.composing.isCollapsed);
    await _suggestions.apply(
      suggestion,
      canSend: canSend,
      sendConversation: (text) {
        _input.text = text;
        _send();
      },
      sendEditing: (prompt, text) async {
        _replyInput.text = text;
        final sent = await _interaction.sendText(prompt, text);
        if (sent && mounted) _replyInput.clear();
        return sent;
      },
    );
  }

  @override
  void didUpdateWidget(covariant TerminalGuiView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.terminal != widget.terminal) {
      _automatic.dispose();
      _suggestions.dispose();
      _interaction.dispose();
      _attach();
    }
    if (oldWidget.aiConsentStore != widget.aiConsentStore) {
      _consentStore = widget.aiConsentStore ?? AiConsentStore();
      _aiConsent = AiDataConsent(store: _consentStore);
    }
    _configureSuggestions();
    _interaction.setEnabled(
      _visible && _appActive && widget.active && widget.connected,
    );
    if (oldWidget.terminal != widget.terminal ||
        (!oldWidget.active && widget.active) ||
        (!oldWidget.connected && widget.connected)) {
      _latest();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Hidden session tabs retain their reader/draft without projecting every frame.
    _visible = TickerMode.valuesOf(context).enabled;
    _configureSuggestions();
    _interaction.setEnabled(
      _visible && _appActive && widget.active && widget.connected,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    _configureSuggestions();
    if (state == AppLifecycleState.resumed && widget.active && _visible) {
      _interaction.setEnabled(widget.connected);
      _interaction.refresh();
    } else if (state != AppLifecycleState.resumed) {
      _interaction.setEnabled(false);
    }
  }

  void _interactionChanged() {
    final prompt = _interaction.prompt;
    if (prompt != null && _replyIdentity != prompt.identity) {
      _replyInput.clear();
      _replyIdentity = prompt.identity;
    }
    if (mounted) setState(() {});
  }

  void _latest() => _reader.currentState?.showLatest();

  bool get _canControl =>
      mounted &&
      widget.active &&
      widget.connected &&
      _visible &&
      _appActive &&
      (widget.canControl?.call() ?? true);

  bool get _composing =>
      _input.value.composing.isValid && !_input.value.composing.isCollapsed;

  KeyEventResult _handleInputKey(FocusNode node, KeyEvent event) {
    if ((event.logicalKey != LogicalKeyboardKey.enter &&
            event.logicalKey != LogicalKeyboardKey.numpadEnter) ||
        HardwareKeyboard.instance.isAltPressed) {
      // Keep unrelated keys and Alt combinations on the normal editor path.
      return KeyEventResult.ignored;
    }
    if (_composing) {
      // Consume the confirming hardware Enter, so Android cannot redispatch
      // that same key as an editor Send action. Keep all visible text local.
      if (event is KeyDownEvent) _input.clearComposing();
      return event is KeyUpEvent
          ? KeyEventResult.ignored
          : KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (widget.connected) {
      if (HardwareKeyboard.instance.isShiftPressed) {
        final value = _input.value;
        final selection = value.selection;
        final start = selection.isValid ? selection.start : value.text.length;
        final end = selection.isValid ? selection.end : value.text.length;
        _input.value = TextEditingValue(
          text: value.text.replaceRange(start, end, '\n'),
          selection: TextSelection.collapsed(offset: start + 1),
        );
      } else {
        _send();
      }
    }
    return KeyEventResult.handled;
  }

  void _send({bool commitComposition = false}) {
    _interaction.refresh();
    final value = _input.value;
    if (!_canControl ||
        _interaction.prompt != null ||
        value.text.trim().isEmpty ||
        (_composing && !commitComposition)) {
      return;
    }
    if (commitComposition && _composing) _input.clearComposing();
    widget.terminal.paste(value.text);
    widget.terminal.keyInput(TerminalKey.enter);
    _input.clear();
    _latest();
    _inputFocus.requestFocus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _automatic.dispose();
    _suggestions.dispose();
    _interaction.dispose();
    _input.dispose();
    _replyInput.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final canControl = _canControl;
    final canType = canControl && _interaction.prompt == null;
    return Material(
      key: const ValueKey('terminal-gui-view'),
      color: VibeColors.surface,
      child: LayoutBuilder(
        builder: (context, constraints) => Column(
          children: [
            Expanded(
              child: TerminalGuiDocumentView(
                key: _reader,
                terminal: widget.terminal,
                theme: widget.theme,
                fontSize: widget.fontSize,
                title: widget.compact ? null : 'GUI',
                compact: widget.compact,
                projection: widget.documentProjection,
                onQuote: widget.onQuote,
              ),
            ),
            if (_interaction.prompt != null || _suggestions.hasContent)
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * 0.48,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_interaction.prompt case final prompt?)
                      Flexible(
                        child: TerminalInteractionCard(
                          key: ValueKey(prompt.identity),
                          controller: _interaction,
                          prompt: prompt,
                          input: _replyInput,
                        ),
                      ),
                    if (_suggestions.hasContent)
                      Flexible(
                        child: TerminalReplySuggestionPanel(
                          controller: _suggestions,
                          onClose: _dismissSuggestions,
                          onSelected: (suggestion) =>
                              unawaited(_applySuggestion(suggestion)),
                        ),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TerminalNativeTextInput(
                      controller: _input,
                      focusNode: _inputFocus,
                      enabled: canType,
                      child: TextField(
                        key: const ValueKey('terminal-gui-command'),
                        controller: _input,
                        focusNode: _inputFocus,
                        enabled: canType,
                        minLines: 1,
                        maxLines: 4,
                        keyboardType: TextInputType.text,
                        textInputAction: TextInputAction.send,
                        // Explicit Send commits the visible preedit, while a
                        // hardware Enter confirming Hangul stays local.
                        onEditingComplete: () {},
                        onSubmitted: (_) => _send(commitComposition: true),
                        contextMenuBuilder: (context, state) =>
                            terminalGuiSelectionToolbar(
                              context,
                              state.contextMenuAnchors,
                              state.contextMenuButtonItems,
                              selectedText: state.widget.controller.selection
                                  .textInside(state.widget.controller.text),
                              hideToolbar: state.hideToolbar,
                            ),
                        decoration: InputDecoration(
                          hintText: !widget.connected
                              ? '연결이 끊겼습니다.'
                              : !widget.active
                              ? '다른 기능이 이 세션을 제어 중입니다.'
                              : _interaction.prompt != null
                              ? '위 질문에 답변해 주세요.'
                              : 'Enter로 전송 · Shift+Enter로 줄바꿈',
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    key: const ValueKey('terminal-gui-ai-suggest'),
                    tooltip: _suggestions.busy
                        ? '자동 응답 제안 · 생성 취소'
                        : !_suggestions.configured
                        ? '자동 응답 제안 · AI Chat 연결 설정이 필요합니다.'
                        : _interaction.prompt?.kind ==
                              TerminalInteractionKind.collapsed
                        ? '자동 응답 제안 · 먼저 선택지를 열어 주세요.'
                        : '자동 응답 제안',
                    onPressed:
                        canControl &&
                            (_suggestions.busy || _suggestions.canRequest)
                        ? () => unawaited(_requestSuggestions())
                        : null,
                    icon: const Icon(Icons.auto_awesome_outlined),
                  ),
                  IconButton(
                    key: const ValueKey('terminal-gui-interrupt'),
                    tooltip: '실행 중단 (Ctrl+C 전송)',
                    onPressed: canControl
                        ? () {
                            if (_canControl) {
                              widget.terminal.keyInput(
                                TerminalKey.keyC,
                                ctrl: true,
                              );
                            }
                          }
                        : null,
                    icon: const Icon(Icons.stop_circle_outlined),
                  ),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _input,
                    builder: (context, value, _) => IconButton(
                      key: const ValueKey('terminal-gui-send'),
                      tooltip: '보내기',
                      onPressed: canType && value.text.trim().isNotEmpty
                          ? () => _send(commitComposition: true)
                          : null,
                      icon: const Icon(
                        Icons.send_outlined,
                        color: VibeColors.accent,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
