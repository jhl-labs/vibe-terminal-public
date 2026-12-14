import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/terminal_conversation.dart';
import '../../agent/terminal_progress_summaries.dart';
import '../../app/theme.dart';
import '../../session/session.dart';
import '../../session/session_persona.dart';
import '../../state/providers.dart';
import 'ai_data_consent.dart';
import 'cli_conversation_pane.dart';
import 'conversation_turn_menu.dart';
import 'conversation_workspace.dart';
import 'team_recipient_picker.dart';
import 'terminal_follow_up_bar.dart';

/// 터미널 대화 타임라인에 시간순으로 끼워 넣는 다른 종류의 항목(예: AI
/// 도우미와 주고받은 메시지).
class ConversationExtra {
  const ConversationExtra({
    required this.at,
    required this.builder,
    this.searchText = '',
  });

  final DateTime at;
  final WidgetBuilder builder;

  /// 대화 검색이 이 항목을 찾을 때 비교하는 글.
  final String searchText;
}

class TerminalConversationView extends ConsumerStatefulWidget {
  const TerminalConversationView({
    super.key,
    this.single,
    this.initialDraft,
    this.onDraft,
    this.document = false,
    this.onShowConversation,
    this.extras = const [],
    this.showComposer = true,
    this.emptyState,
    this.recipientLabel,
    this.onQuote,
    this.composerHeader,
  });

  /// 입력창 바로 위에 늘 보이는 줄(받는 대상 선택 등).
  final Widget? composerHeader;

  /// 터미널 대화 사이에 시간순으로 함께 보일 항목.
  final List<ConversationExtra> extras;

  /// false면 입력창과 후속 제안을 그리지 않는다. 같은 타임라인 아래에 다른
  /// 대상(AI 도우미)의 입력창을 둘 때 쓴다.
  final bool showComposer;

  /// 대화가 하나도 없을 때 기본 안내 대신 보일 위젯.
  final Widget? emptyState;

  /// 타임라인 위의 "누구에게 보내는지" 안내를 바꾼다.
  final String? recipientLabel;

  /// 인용을 이 뷰의 입력창 대신 다른 입력창으로 보낸다.
  final void Function(String source, String text)? onQuote;
  final TextEditingValue? initialDraft;
  final ValueChanged<TextEditingValue>? onDraft;
  final SessionInfo? single;
  final bool document;
  final VoidCallback? onShowConversation;

  @override
  ConsumerState<TerminalConversationView> createState() =>
      _TerminalConversationViewState();
}

class _TerminalConversationViewState
    extends ConsumerState<TerminalConversationView> {
  late final Set<String> _selected;
  bool _searching = false;
  String _query = '';
  final _searchText = TextEditingController();
  final _searchFocus = FocusNode();
  ConversationTarget? _waiting;
  final _input = TextEditingController();
  final _focus = FocusNode();
  bool _sending = false;
  List<SessionInfo> _recipients = const [];
  late final _progress = ref.read(terminalProgressSummariesProvider.notifier);
  late final _progressConsent = AiDataConsent(
    store: ref.read(aiConsentStoreProvider),
  );
  ConversationTarget? _observedProgress;

  bool get _foreground {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  bool get _composing =>
      _input.value.composing.isValid && !_input.value.composing.isCollapsed;

  @override
  void initState() {
    super.initState();
    final team = widget.single == null
        ? ref
              .read(conversationWorkspaceProvider)
              .teams
              .putIfAbsent(
                ref.read(sessionGroupProvider).activeGroupId,
                TeamDraft.new,
              )
        : null;
    _selected = team?.selected ?? <String>{};
    _input.value = widget.initialDraft ?? team?.draft ?? TextEditingValue.empty;
    _input.addListener(() {
      final draft = _input.value.copyWith(composing: TextRange.empty);
      team?.draft = draft;
      widget.onDraft?.call(draft);
    });
    _searchFocus.onKeyEvent = (_, event) {
      if (event.logicalKey != LogicalKeyboardKey.escape) {
        return KeyEventResult.ignored;
      }
      if (event is KeyDownEvent) _closeSearch();
      return KeyEventResult.handled;
    };
    _focus.onKeyEvent = (_, event) {
      if (event.logicalKey != LogicalKeyboardKey.enter &&
          event.logicalKey != LogicalKeyboardKey.numpadEnter) {
        return KeyEventResult.ignored;
      }
      if (event is! KeyDownEvent) return KeyEventResult.handled;
      if (HardwareKeyboard.instance.isShiftPressed) {
        final value = _input.value;
        final range = value.selection.isValid
            ? value.selection
            : TextSelection.collapsed(offset: value.text.length);
        _input.value = TextEditingValue(
          text: value.text.replaceRange(range.start, range.end, '\n'),
          selection: TextSelection.collapsed(offset: range.start + 1),
        );
      } else {
        unawaited(_send(_recipients));
      }
      return KeyEventResult.handled;
    };
  }

  @override
  void dispose() {
    if (_observedProgress case final target?) _progress.stop(target);
    _searchText.dispose();
    _searchFocus.dispose();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _multiline =>
      widget.single?.engine.terminal.bracketedPasteMode ??
      _recipients.every((s) => s.engine.terminal.bracketedPasteMode);

  void _useDraft(TextEditingValue value) {
    if (!mounted || _sending) return;
    _input.value = value;
    if (widget.document) widget.onShowConversation?.call();
    _focus.requestFocus();
  }

  void _reuse(String text) =>
      _useDraft(appendChatDraft(_input.text, text, multiline: _multiline));

  void _quote(String source, String text) {
    final redirect = widget.onQuote;
    if (redirect != null) {
      redirect(source, text);
      return;
    }
    _quoteHere(source, text);
  }

  void _quoteHere(String source, String text) => _useDraft(
    quoteChatDraft(_input.text, source, text, multiline: _multiline),
  );

  Future<void> _mention() async {
    await pickConversationDestination(
      context,
      ref,
      hint: '받는 사람 추가 · 세션이나 페르소나 검색',
      except: _selected,
      onPick: (session) {
        if (!mounted) return;
        setState(() => _selected.add(session.authorizationId));
        if (_input.text == '@') _input.clear();
      },
    );
    if (mounted) _focus.requestFocus();
  }

  void _showSearch() {
    if (widget.document) return;
    setState(() => _searching = true);
    _searchFocus.requestFocus();
    _searchText.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _searchText.text.length,
    );
  }

  void _closeSearch() {
    _searchText.clear();
    setState(() {
      _searching = false;
      _query = '';
    });
    _focus.requestFocus();
  }

  void _queue(ConversationTarget waiting, String message) {
    final error = ref
        .read(terminalConversationProvider.notifier)
        .queueAfter(waiting, message);
    if (error == null) {
      _input.clear();
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error)));
    }
    _focus.requestFocus();
  }

  Future<void> _send(List<SessionInfo> sessions) async {
    final message = _input.text.trim();
    if (_sending || message.isEmpty || sessions.isEmpty) {
      return;
    }
    // 하드웨어 Enter와 모바일 전송 액션이 연이어 와도 현재 조합까지 한 번만 보낸다.
    setState(() => _sending = true);
    try {
      if (_composing) _input.clearComposing();
      if (_waiting case final target?) {
        _queue(target, message);
        return;
      }
      final batch = Object();
      final targets = [
        for (final s in sessions)
          ConversationTarget.detect(s, message, batch: batch),
      ];
      final risks = [for (final target in targets) target.risk];
      final risky = risks.any((risk) => risk.destructive);
      if (widget.single == null || risky) {
        final confirm = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: Text(risky ? '위험 입력 확인' : '${targets.length}개 세션에 보내기'),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (i, target) in targets.indexed) ...[
                  Text(
                    '${target.session.persona?.avatar ?? '▸'} ${target.session.displayName} · ${target.session.host.alias}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  if (risks[i].reason case final reason?)
                    Text(
                      reason,
                      style: const TextStyle(color: VibeColors.warning),
                    ),
                  SelectableText(target.prompt),
                  const SizedBox(height: 12),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('취소'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('전송'),
              ),
            ],
          ),
        );
        if (confirm != true || !mounted) return;
      }
      final service = ref.read(terminalConversationProvider.notifier);
      final results = await Future.wait([
        for (final (i, target) in targets.indexed)
          service.send(target, riskApproved: risks[i].destructive),
      ]);
      if (!mounted) return;
      final failures = [
        for (final (i, result) in results.indexed)
          if (result != null) '${sessions[i].displayName} · $result',
      ];
      if (failures.isEmpty) {
        _input.clear();
      } else {
        // 일부만 실패하면 초안과 실패한 대상만 유지해 중복 전송을 피한다.
        for (final (i, result) in results.indexed) {
          if (result == null) _selected.remove(sessions[i].authorizationId);
        }
      }
      if (failures.isNotEmpty) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text(failures.join('\n'))));
      }
      _focus.requestFocus();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final single = widget.single;
    final group = ref.watch(
      sessionGroupProvider.select((g) => g.activeGroupId),
    );
    final sessions = single == null
        ? ref
              .watch(sessionManagerProvider)
              .where((s) => s.groupId == group && s.appId == null)
              .toList()
        : [single];
    final ids = sessions.map((s) => s.authorizationId).toSet();
    final recipients = sessions
        .where((s) => single != null || _selected.contains(s.authorizationId))
        .toList();
    _recipients = recipients;
    final turns = ref
        .watch(terminalConversationProvider)
        .where((turn) => ids.contains(turn.target.session.authorizationId))
        .toList()
        .reversed
        .toList();
    final chat = ref.read(terminalConversationProvider.notifier);
    final settings = ref.watch(appSettingsProvider).ai;
    final latest = turns.firstOrNull;
    _waiting = single != null && latest?.status == TerminalTurn.waiting
        ? latest!.target
        : null;
    final detail =
        single?.persona?.progressDetail ?? TerminalProgressDetail.brief;
    final canSummarize =
        single != null &&
        single.status == SessionStatus.connected &&
        settings.isConfigured &&
        detail != TerminalProgressDetail.off &&
        latest != null &&
        latest.recovered != true &&
        latest.sections.progress.isNotEmpty;
    final destination = AiDataConsent.destinationKey(settings);
    final consent = canSummarize
        ? ref.watch(terminalProgressConsentProvider(destination))
        : null;
    final active =
        canSummarize &&
        consent?.asData?.value == true &&
        TickerMode.valuesOf(context).enabled;
    final summaries = single == null
        ? const <ConversationTarget, TerminalProgressSummary>{}
        : ref.watch(terminalProgressSummariesProvider);
    if (active || _observedProgress != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final target = active ? latest.target : null;
        if (_observedProgress case final old? when old != target) {
          _progress.stop(old);
        }
        _observedProgress = target;
        if (target != null) {
          _progress.observe(
            latest!,
            single!,
            settings,
            isVisible: () =>
                mounted &&
                _foreground &&
                _observedProgress == target &&
                TickerMode.valuesOf(context).enabled,
          );
        }
      });
    }
    final visible = _query.isEmpty
        ? turns
        : turns
              .where(
                (turn) =>
                    turn.label.toLowerCase().contains(_query) ||
                    turn.target.message.toLowerCase().contains(_query) ||
                    turn.output.toLowerCase().contains(_query) ||
                    (summaries[turn.target]?.text.toLowerCase().contains(
                          _query,
                        ) ??
                        false),
              )
              .toList();
    // 터미널 대화와 끼워 넣을 항목을 최신순 한 줄로 합친다. 같은 시각이면
    // 넘겨받은 순서를 지킨다.
    final extras = _query.isEmpty
        ? widget.extras
        : [
            for (final extra in widget.extras)
              if (extra.searchText.toLowerCase().contains(_query)) extra,
          ];
    final entries =
        <({DateTime at, int order, int? turn, ConversationExtra? extra})>[
          for (var i = 0; i < visible.length; i++)
            (at: visible[i].target.at, order: -i, turn: i, extra: null),
          for (var i = 0; i < extras.length; i++)
            (at: extras[i].at, order: i, turn: null, extra: extras[i]),
        ]..sort((a, b) {
          final byTime = b.at.compareTo(a.at);
          return byTime != 0 ? byTime : b.order.compareTo(a.order);
        });
    final timeline = _query.isNotEmpty && entries.isEmpty
        ? const Center(child: Text('일치하는 대화가 없습니다.'))
        : turns.isEmpty && widget.extras.isEmpty
        ? widget.emptyState ??
              Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        single?.persona?.avatar ??
                            (single == null ? '💬' : '⌨️'),
                        style: const TextStyle(fontSize: 36),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        single == null
                            ? '팀 대화'
                            : '${single.persona?.name ?? single.displayName} · 터미널 대화',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        sessions.isEmpty
                            ? '먼저 터미널 세션을 여세요.'
                            : single == null
                            ? '세션을 하나 이상 선택하고 메시지를 보내세요. 각 세션의 터미널 출력이 여기에 모입니다.'
                            : '에이전트의 빈 입력창이나 셸의 빈 프롬프트에 보낼 수 있습니다. Shift+Enter로 줄을 바꾸고, /로 시작하는 CLI 명령은 그대로 보냅니다.',
                        style: const TextStyle(
                          color: VibeColors.onSurfaceMuted,
                          height: 1.5,
                          fontSize: 13,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),
              )
        : ListView.separated(
            reverse: true,
            padding: const EdgeInsets.all(12),
            itemCount: entries.length,
            separatorBuilder: (_, _) => const SizedBox(height: 16),
            itemBuilder: (context, entryIndex) {
              final entry = entries[entryIndex];
              if (entry.extra case final extra?) return extra.builder(context);
              final i = entry.turn!;
              final turn = visible[i];
              final target = turn.target;
              final (:progress, :answer) = turn.sections;
              final showProgress = progress.isNotEmpty;
              final cachedSummary = summaries[target];
              final summary =
                  cachedSummary?.detail == detail &&
                      cachedSummary?.persona ==
                          (single?.persona?.description ?? '')
                  ? cachedSummary?.text
                  : null;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (i == visible.length - 1 ||
                      visible[i + 1].target.batch != target.batch) ...[
                    Align(
                      alignment: Alignment.centerRight,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: VibeColors.accentSoft,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(10),
                          child: SelectableText(
                            target.message,
                            style: TextStyle(fontSize: settings.chatFontSize),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          turn.label,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            color: VibeColors.accent,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      if (single == null)
                        IconButton(
                          tooltip: '세션 열기',
                          onPressed: () {
                            final current = sessions
                                .where(
                                  (s) =>
                                      s.authorizationId ==
                                      target.session.authorizationId,
                                )
                                .firstOrNull;
                            if (current != null) {
                              openSessionConversation(ref, current);
                            }
                          },
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.open_in_new, size: 16),
                        ),
                      if (turn.observing)
                        IconButton(
                          tooltip: '출력 관찰 중지 · 실행은 계속됩니다',
                          onPressed: () => chat.stopObserving(target),
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.visibility_off_outlined,
                            size: 16,
                          ),
                        ),
                      if (!_sending)
                        ConversationTurnMenu(
                          turn: turn,
                          onQuote: (text) => _quote(turn.label, text),
                          onReuse: _reuse,
                        ),
                    ],
                  ),
                  if (showProgress)
                    _TurnProgress(
                      key: ObjectKey(target),
                      showMatch:
                          _query.isNotEmpty &&
                          progress.toLowerCase().contains(_query),
                      excerpt: progress,
                      summary: summary,
                      onEnable:
                          canSummarize &&
                              latest.target == target &&
                              consent?.asData?.value == false
                          ? () async {
                              if (await _progressConsent.request(
                                    context,
                                    settings,
                                  ) &&
                                  mounted) {
                                ref.invalidate(
                                  terminalProgressConsentProvider(destination),
                                );
                              }
                            }
                          : null,
                    ),
                  if (answer.isNotEmpty)
                    SelectableText(
                      answer,
                      style: TextStyle(
                        fontFamily: settings.chatFontFamily,
                        fontFamilyFallback: settings.fontFallback,
                        fontSize: settings.chatFontSize,
                        height: 1.45,
                      ),
                    ),
                  if (turn.status case final status?)
                    Text(
                      status,
                      style: const TextStyle(
                        fontSize: 12,
                        color: VibeColors.onSurfaceMuted,
                      ),
                    ),
                ],
              );
            },
          );
    return CallbackShortcuts(
      bindings: {
        if (!widget.document) ...{
          const SingleActivator(LogicalKeyboardKey.keyF, control: true):
              _showSearch,
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
              _showSearch,
        },
      },
      child: Column(
        children: [
          if (single == null && sessions.isNotEmpty)
            TeamRecipientPicker(
              sessions: sessions,
              selected: _selected,
              onToggle: (session) => setState(() {
                final key = session.authorizationId;
                if (!_selected.remove(key)) _selected.add(key);
              }),
              onOpen: (session) => openSessionConversation(ref, session),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    single == null
                        ? recipients.isEmpty
                              ? '대화할 세션을 선택하세요.'
                              : '받는 사람 ${recipients.length}명 · ${recipients.map((s) => s.persona?.name ?? s.displayName).join(', ')}'
                        : widget.recipientLabel ??
                              '${single.persona?.name ?? single.displayName} · CLI에 직접 전송',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: VibeColors.onSurfaceMuted,
                      fontSize: 12,
                    ),
                  ),
                ),
                if (!widget.document && turns.isNotEmpty && !_searching)
                  IconButton(
                    tooltip: '대화 검색',
                    onPressed: _showSearch,
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.search, size: 17),
                  ),
                if (turns.isNotEmpty && !_searching)
                  IconButton(
                    tooltip: '표시된 대화 기록 지우기',
                    visualDensity: VisualDensity.compact,
                    onPressed: () async {
                      final clear = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const Text('대화 기록 지우기'),
                          content: const Text(
                            '두 패널에서 표시된 세션의 CLI 대화 기록과 대기 중인 메시지를 지웁니다. 터미널 작업은 계속됩니다.',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('취소'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: const Text('지우기'),
                            ),
                          ],
                        ),
                      );
                      if (mounted && clear == true) chat.clear(ids);
                    },
                    icon: const Icon(Icons.delete_outline, size: 17),
                  ),
              ],
            ),
          ),
          const Divider(height: 1, color: VibeColors.border),
          if (_searching && !widget.document)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: TextField(
                controller: _searchText,
                focusNode: _searchFocus,
                onChanged: (value) =>
                    setState(() => _query = value.trim().toLowerCase()),
                decoration: InputDecoration(
                  hintText: '질문·답변·작업 로그 검색',
                  prefixIcon: const Icon(Icons.search, size: 17),
                  suffixText: '${visible.length}건',
                  suffixIcon: IconButton(
                    onPressed: _closeSearch,
                    tooltip: '검색 닫기',
                    icon: const Icon(Icons.close, size: 16),
                  ),
                ),
              ),
            ),
          Expanded(
            child: single == null
                ? timeline
                : CliConversationPane(
                    session: single,
                    timeline: timeline,
                    input: _input,
                    focus: _focus,
                    sending: _sending,
                    document: widget.document,
                    onQuote: _sending
                        ? null
                        : (text) => _quote(single.chatName, text),
                  ),
          ),
          ?widget.composerHeader,
          if (single != null && widget.showComposer)
            TerminalFollowUpBar(
              authorizationId: single.authorizationId,
              onEdit: _sending ? null : _reuse,
            ),
          if (widget.showComposer)
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: TextField(
                  controller: _input,
                  focusNode: _focus,
                  minLines: 1,
                  maxLines: 4,
                  keyboardType: TextInputType.multiline,
                  onEditingComplete: () {},
                  readOnly: _sending,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _send(recipients),
                  onChanged: single == null
                      ? (value) {
                          if (value == '@' && !_composing) {
                            unawaited(_mention());
                          }
                        }
                      : null,
                  decoration: InputDecoration(
                    hintText: _waiting == null
                        ? '에이전트에게 메시지 보내기'
                        : '응답 뒤 보낼 메시지',
                    prefixIcon: single == null
                        ? IconButton(
                            tooltip: '받는 사람 추가',
                            icon: const Icon(Icons.alternate_email, size: 18),
                            onPressed: _sending ? null : _mention,
                          )
                        : null,
                    suffixIcon: IconButton(
                      tooltip: _waiting == null ? '메시지 보내기' : '응답 뒤 보내기',
                      onPressed: _sending || recipients.isEmpty
                          ? null
                          : () => _send(recipients),
                      icon: Icon(
                        _waiting == null
                            ? Icons.send_rounded
                            : Icons.schedule_send_outlined,
                        size: 18,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TurnProgress extends StatelessWidget {
  const _TurnProgress({
    super.key,
    required this.excerpt,
    required this.showMatch,
    this.summary,
    this.onEnable,
  });

  final String excerpt;
  final bool showMatch;
  final String? summary;
  final VoidCallback? onEnable;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(
      context,
    ).textTheme.bodySmall?.copyWith(color: VibeColors.onSurfaceMuted);
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (summary case final text?) ...[
            const SizedBox(height: 4),
            Text('AI 진행 요약', style: muted),
            SelectableText(text),
          ],
          ExpansionTile(
            key: ValueKey(showMatch),
            initiallyExpanded: showMatch,
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 8),
            expandedAlignment: Alignment.centerLeft,
            shape: const Border(),
            collapsedShape: const Border(),
            visualDensity: VisualDensity.compact,
            minTileHeight: 34,
            title: Text('작업 로그 원문', style: muted),
            children: [
              SelectableText(
                excerpt,
                style: const TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: 12,
                  color: VibeColors.onSurfaceMuted,
                ),
              ),
            ],
          ),
          if (onEnable != null)
            TextButton(onPressed: onEnable, child: const Text('AI 진행 요약 켜기')),
        ],
      ),
    );
  }
}
