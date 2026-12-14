import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ai/secret_masker.dart';
import '../session/session.dart';
import '../session/session_activity.dart';
import '../session/session_attention.dart';
import '../state/providers.dart';
import '../terminal/gui/terminal_gui_document.dart';
import '../terminal/gui/terminal_interaction.dart';
import 'agent_attention.dart';
import 'agent_chat_notifier.dart';
import 'cli_conversation_screen.dart';
import 'cli_transcript.dart';
import 'quiescence_detector.dart';
import 'risk_classifier.dart';
import 'session_manager_port.dart';
import 'terminal_follow_ups.dart';
import 'terminal_screen_delta.dart';

/// 배너가 남은 셸이나 작성 중인 입력에 대화가 섞이지 않도록 현재 뷰포트만 검사한다.
class ConversationTarget {
  ConversationTarget(
    this.session,
    this.message, {
    Object? batch,
    bool direct = true,
    this.shell = false,
  }) : batch = batch ?? Object(),
       prompt = !direct || shell || message.startsWith('/')
           ? message
           : session.persona?.terminalPrompt(message) ?? message;

  /// 지금 화면을 보고 대상을 만든다. 에이전트가 없고 셸이 빈 프롬프트에서
  /// 기다리면 메시지를 셸 명령으로 그대로 보낸다.
  factory ConversationTarget.detect(
    SessionInfo session,
    String message, {
    Object? batch,
  }) => ConversationTarget(
    session,
    message,
    batch: batch,
    shell: isShellReady(session),
  );

  /// 코딩 에이전트가 아닌 일반 셸이 빈 프롬프트에서 명령을 기다리는지.
  static bool isShellReady(SessionInfo session) {
    if (session.status != SessionStatus.connected ||
        session.engine.terminal.isUsingAltBuffer) {
      return false;
    }
    final screen = CliConversationScreen.read(session);
    return screen.agent == null && screen.shellReady;
  }

  static const shellSubmitter = 'shell';

  final SessionInfo session;
  final String message;
  final String prompt;
  final Object batch;

  /// 메시지를 만든 시각. AI 도우미와의 대화와 한 타임라인에 시간순으로
  /// 섞어 보일 때 쓴다.
  final DateTime at = DateTime.now();

  /// 메시지를 셸 명령으로 보내는지.
  final bool shell;

  bool matches(SessionInfo live) =>
      live.id == session.id &&
      live.authorizationId == session.authorizationId &&
      live.groupId == session.groupId &&
      live.engine == session.engine &&
      live.connectedAt == session.connectedAt &&
      (shell || live.persona == session.persona);

  String get viewport => captureViewport(session);

  static String captureViewport(SessionInfo session) =>
      CliConversationScreen.read(session).text;

  String? checkScreen(String screen, {String? submittingTo}) {
    final submitting = submittingTo != null;
    if (session.status != SessionStatus.connected) return '연결이 끊겼습니다.';
    if (RegExp(r'[\x00-\x09\x0b-\x1f\x7f-\x9f]').hasMatch(prompt)) {
      return '제어 문자는 보낼 수 없습니다.';
    }
    if (prompt.contains('\n') && !session.engine.terminal.bracketedPasteMode) {
      return '이 CLI는 여러 줄 붙여넣기를 지원하지 않습니다. 한 줄씩 보내세요.';
    }
    final live = CliConversationScreen(screen, session.engine.title);
    if (shell) return _checkShell(live, submitting: submitting);
    // 입력 뒤 빈 입력창 안내가 사라졌다면 같은 CLI의 입력 에코를 확인한다.
    final echo =
        submittingTo != null &&
        live.agent == null &&
        live.showsSubmittedText(
          submittingTo,
          prompt,
          bracketedPaste: session.engine.terminal.bracketedPasteMode,
        );
    if (!echo &&
        (live.agent == null || submitting && live.agent != submittingTo)) {
      return '실행 중인 CLI 에이전트나 셸 프롬프트를 확인하세요.';
    }
    // The submitted text can itself mention an approval or interrupt key.
    final statusScreen = submitting
        ? live.withoutCodexDraft(submittingTo, prompt)
        : screen;
    if (QuiescenceDetector.hasWorkingIndicator(statusScreen)) {
      return '에이전트가 작업 중입니다.';
    }
    if (needsReply(statusScreen)) {
      return '현재 질문 또는 승인 요청에 먼저 답해 주세요.';
    }
    if (!submitting && !live.ready) {
      return '에이전트의 빈 입력창을 확인하세요.';
    }
    return null;
  }

  bool needsReply(String screen) =>
      TerminalInteraction.capture(
            session.engine.terminal,
            title: session.engine.title ?? '',
          ) !=
          null ||
      const AgentAttentionClassifier(requireAgent: false)
          .inspect(
            screen.split('\n').reversed.take(5).toList().reversed.join('\n'),
          )
          .needsInput;

  String? _checkShell(CliConversationScreen live, {required bool submitting}) {
    if (prompt.contains('\n')) return '셸에는 한 줄 명령만 보낼 수 있습니다.';
    if (session.engine.terminal.isUsingAltBuffer) {
      return '전체 화면 프로그램이 열려 있습니다. 터미널에서 확인하세요.';
    }
    if (live.sensitiveInput) return '비밀번호 같은 보안 입력은 터미널에서 직접 입력하세요.';
    if (submitting) {
      return live.showsShellCommand(prompt)
          ? null
          : '셸 프롬프트에서 입력한 명령을 확인하지 못했습니다.';
    }
    if (live.agent != null) return '코딩 에이전트가 실행 중입니다. 다시 보내 주세요.';
    if (!live.shellReady) return '셸의 빈 프롬프트를 확인하세요.';
    return null;
  }

  RiskVerdict get risk =>
      const RiskClassifier().classify(prompt, screenContext: viewport);
}

class TerminalTurn {
  static const waiting = '응답 대기 중';
  static const blocked = '입력 요청 확인 필요';
  TerminalTurn(
    this.target, {
    this.output = '',
    this.status = waiting,
    this.recovered,
  });
  final ConversationTarget target;
  final String output;
  final String? status;
  final bool? recovered;
  late final sections = CliTranscript.progressSections(output);

  String get label => target.session.chatName;
  bool get observing => status == waiting || status == blocked;
}

/// 두 패널이 공유하는 세션별 로컬 기록. AI 요청에는 필요한 최근 문맥만 전달한다.
final terminalConversationProvider =
    NotifierProvider<TerminalConversation, List<TerminalTurn>>(
      TerminalConversation.new,
    );

class TerminalConversation extends Notifier<List<TerminalTurn>> {
  final _active = <String, _TurnObserver>{};
  final _sending = <String, _PendingSubmission>{};
  final _inputs =
      <
        String,
        ({CliInputTracker tracker, StreamSubscription<String> subscription})
      >{};
  final _imported = <String>{};

  void _bind(List<SessionInfo> sessions) {
    final connected = {
      for (final s in sessions)
        if (s.status == SessionStatus.connected && s.appId == null) s.id: s,
    };
    for (final id in _inputs.keys.toList()) {
      final previous = _inputs[id]!.tracker.session;
      final next = connected[id];
      if (next == null ||
          previous.engine != next.engine ||
          previous.connectedAt != next.connectedAt ||
          previous.authorizationId != next.authorizationId) {
        unawaited(_inputs.remove(id)!.subscription.cancel());
      }
    }
    for (final session in connected.values) {
      final id = session.id;
      final binding = _inputs[id];
      if (binding != null) {
        binding.tracker.session = session;
        continue;
      }
      late final CliInputTracker tracker;
      tracker = CliInputTracker(session, (text) {
        final current = tracker.session;
        importVisible(current);
        final previous = _active[id]?.target;
        if (previous != null) {
          _active[id]?.refresh();
          _finish(previous, null);
        }
        _observe(
          ConversationTarget(current, text, direct: false),
          _snapshot(current),
          CliConversationScreen.read(current).agent,
        );
      });
      final subscription = session.engine.userInput.listen((data) {
        final submission = _sending[id];
        if (submission?.writing == true) {
          tracker.reset();
          return;
        }
        // A terminal keystroke between paste and Enter belongs to the user.
        if (submission != null && data != '\x1b[I' && data != '\x1b[O') {
          submission.interruption = '터미널에 직접 입력한 내용이 있습니다.';
        }
        tracker.add(data);
        final observer = _active[id];
        if (data == '\x03' && observer != null) {
          _finish(observer.target, '중단 요청을 보냈습니다.');
        }
      });
      _inputs[id] = (tracker: tracker, subscription: subscription);
    }
  }

  /// 이미 떠 있던 CLI의 스크롤백에서 끝난 대화만 한 번 가져온다.
  void importVisible(SessionInfo session) {
    if (session.status != SessionStatus.connected ||
        _imported.contains(session.authorizationId)) {
      return;
    }
    final live = CliConversationScreen.read(session);
    if (live.agent == null) return;
    _imported.add(session.authorizationId);
    if (state.any(
      (turn) => turn.target.session.authorizationId == session.authorizationId,
    )) {
      return;
    }
    final history = live.recover(
      TerminalGuiDocument.capture(
        session.engine.terminal,
        maxLines: 500,
        maxCharacters: 48000,
      ).text,
    );
    if (history.isEmpty) return;
    state = [
      for (final item in history.skip(
        (history.length - 100).clamp(0, history.length),
      ))
        TerminalTurn(
          ConversationTarget(session, item.message),
          output: item.output,
          status: null,
          recovered: true,
        ),
      ...state,
    ];
  }

  String contextFor(SessionInfo session) {
    final turns = state.reversed
        .where(
          (turn) =>
              turn.target.session.authorizationId == session.authorizationId &&
              turn.target.session.engine == session.engine &&
              turn.target.session.connectedAt == session.connectedAt,
        )
        .take(10)
        .toList();
    if (turns.isEmpty) return '';
    final lines = <String>[];
    var remaining = 12000;
    for (final turn in turns) {
      final message = maskTerminalSecrets(turn.target.message);
      final output = maskTerminalSecrets(turn.output);
      final text =
          '입력 · ${message.substring(0, message.length.clamp(0, 1500))}\n'
          '출력 · ${output.substring((output.length - 3000).clamp(0, output.length))}';
      if (text.length > remaining) break;
      lines.add(text);
      remaining -= text.length;
    }
    return lines.reversed.join('\n\n');
  }

  @override
  List<TerminalTurn> build() {
    _bind(ref.read(sessionManagerProvider));
    ref.onDispose(() {
      for (final binding in _inputs.values) {
        unawaited(binding.subscription.cancel());
      }
      _inputs.clear();
      for (final observer in _active.values) {
        observer.dispose();
      }
      _active.clear();
    });
    // 화면의 마지막 출력 이후에 busy → idle 또는 hook 완료가 올 수 있다.
    ref.listen(sessionAttentionProvider, (previous, next) {
      for (final entry in _active.entries) {
        if (previous?[entry.key]?.state != next[entry.key]?.state) {
          if (next[entry.key]?.state == SessionAttentionState.blocked) {
            _holdForQuestion(entry.value.target);
          }
          entry.value.schedule();
        }
      }
      for (final entry in _sending.entries) {
        if (next[entry.key]?.state == SessionAttentionState.blocked &&
            next[entry.key]?.source != SessionAttentionSource.screen &&
            previous?[entry.key]?.state != SessionAttentionState.blocked) {
          entry.value.interruption = '현재 질문 또는 승인 요청을 확인하세요.';
        }
      }
    });
    ref.listen(sessionManagerProvider, (_, sessions) {
      _bind(sessions);
      for (final entry in _active.entries.toList()) {
        if (!sessions.any(
          (s) =>
              entry.value.target.matches(s) &&
              s.status == SessionStatus.connected,
        )) {
          _finish(entry.value.target, '연결 또는 페르소나가 바뀌어 관찰을 종료했습니다.');
        }
      }
      final open = sessions.map((s) => s.authorizationId).toSet();
      _imported.retainAll(open);
      state = state
          .where((t) => open.contains(t.target.session.authorizationId))
          .toList();
    });
    return const [];
  }

  String? _check(ConversationTarget target, {String? submittingTo}) {
    final submitting = submittingTo != null;
    final id = target.session.id;
    final current = ref
        .read(sessionManagerProvider)
        .where(target.matches)
        .firstOrNull;
    if (current == null || current.status != SessionStatus.connected) {
      return '대상 세션이 변경되었습니다.';
    }
    if (ref.read(agentLabsEnabledProvider)) {
      final loop = ref.read(agentChatProvider);
      if (loop.isRunning && loop.allowedSessionIds.contains(id)) {
        return '목표 실행 중에는 세션 우편함을 사용하세요.';
      }
    }
    final screen = target.viewport;
    final issue = target.checkScreen(screen, submittingTo: submittingTo);
    if (issue != null) return issue;
    final attention = ref.read(sessionAttentionProvider)[id];
    if (attention?.state == SessionAttentionState.blocked &&
        attention?.source != SessionAttentionSource.screen) {
      return '터미널에서 입력 요청을 확인하세요.';
    }
    if (!submitting &&
        (_active.containsKey(id) ||
            _sending.containsKey(id) ||
            ref.read(sessionPortRegistryProvider).byId(id)?.isBusy != false)) {
      return '응답을 기다리고 있습니다.';
    }
    return null;
  }

  /// A follow-up is bound to a particular live turn, never to a timer or
  /// a generic idle shell. Slash commands and risky input need a direct send.
  String? queueAfter(ConversationTarget current, String message) {
    final session = current.session;
    final observer = _active[session.id];
    final turn = state.where((item) => item.target == current).firstOrNull;
    if (observer?.target != current ||
        !const {'codex', 'claude', 'opencode'}.contains(observer?.agent) ||
        turn?.status != TerminalTurn.waiting) {
      return '현재 작업 상태가 바뀌었습니다. 대화를 확인하세요.';
    }
    final text = message.trim();
    if (text.isEmpty) return '메시지를 입력하세요.';
    final screen = CliConversationScreen.read(session);
    if (screen.unsafe ||
        current.needsReply(screen.text) ||
        ref.read(sessionAttentionProvider)[session.id]?.state ==
            SessionAttentionState.blocked) {
      return '현재 터미널 입력 요청을 먼저 확인하세요.';
    }
    if (text.startsWith('/') ||
        RegExp(r'[\x00-\x09\x0b-\x1f\x7f-\x9f]').hasMatch(text) ||
        ConversationTarget(session, text).risk.destructive) {
      return '이 입력은 작업이 끝난 뒤 직접 확인하고 보내세요.';
    }
    if (text.contains('\n') && !session.engine.terminal.bracketedPasteMode) {
      return '이 CLI는 여러 줄 붙여넣기를 지원하지 않습니다.';
    }
    return ref
        .read(terminalFollowUpsProvider.notifier)
        .enqueue(session.authorizationId, text);
  }

  /// 승인 뒤 대상과 위험도를 다시 확인한다. 실패한 세션을 자동 재시도하지 않는다.
  Future<String?> send(
    ConversationTarget target, {
    required bool riskApproved,
  }) async {
    final id = target.session.id;
    if (target.message.trim().isEmpty) return '메시지를 입력하세요.';
    final problem = _check(target);
    if (problem != null) return problem;
    if (!riskApproved && target.risk.destructive) {
      return '위험 입력을 확인한 뒤 다시 보내세요.';
    }
    final port = ref.read(sessionPortRegistryProvider).byId(id)!;
    final agent = target.shell
        ? ConversationTarget.shellSubmitter
        : CliConversationScreen.read(target.session).agent;
    if (agent == null) return '실행 중인 CLI 에이전트나 셸 프롬프트를 확인하세요.';
    if (!target.shell) importVisible(target.session);
    final before = _snapshot(target.session);
    final submission = _PendingSubmission(target);
    _sending[id] = submission;
    try {
      final terminal = target.session.engine.terminal;
      final paste =
          target.prompt.contains('\n') ||
          (agent == 'codex' && terminal.bracketedPasteMode);
      submission.write(() {
        if (paste) {
          terminal.paste(target.prompt);
        } else {
          port.sendText(target.prompt);
        }
      });
      // Codex can interpret Enter as part of an unframed paste until its
      // input burst expires (120 ms from the final character it receives).
      final settle = agent == 'codex' && !paste ? 250 : 120;
      await Future<void>.delayed(Duration(milliseconds: settle));
      if (!ref.mounted) return '전송 중단';
      var issue =
          submission.interruption ?? _check(target, submittingTo: agent);
      // SSH 셸은 입력 에코가 늦게 올 수 있으므로 잠시 더 기다린다.
      for (
        var i = 0;
        target.shell && issue == '셸 프롬프트에서 입력한 명령을 확인하지 못했습니다.' && i < 15;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        if (!ref.mounted) return '전송 중단';
        issue = submission.interruption ?? _check(target, submittingTo: agent);
      }
      if (issue != null) return '$issue 본문 입력 후 Enter를 보내지 않았습니다. 터미널을 확인하세요.';
      submission.write(port.submit);
      ref.read(sessionActivityProvider.notifier).markTaskSubmitted(id);
      _observe(target, before, agent);
      return null;
    } catch (_) {
      return '전송을 확인할 수 없습니다. 다시 보내기 전에 터미널을 확인하세요.';
    } finally {
      _sending.remove(id);
    }
  }

  void _observe(ConversationTarget target, String before, String? agent) {
    final id = target.session.id;
    final observer = _TurnObserver(
      target,
      agent,
      () => _refresh(target, before),
      () => _finish(target, '관찰 시간이 끝났습니다. 터미널에서 확인하세요.'),
    );
    _active[id] = observer;
    final turns = [...state, TerminalTurn(target)];
    if (turns.where((t) => t.target.session.id == id).length > 100) {
      final index = turns.indexWhere(
        (t) => t.target.session.id == id && t.target != target,
      );
      if (index >= 0) turns.removeAt(index);
    }
    state = turns;
    observer.schedule();
  }

  String _snapshot(SessionInfo session) => TerminalGuiDocument.capture(
    session.engine.terminal,
    maxLines: 240,
    maxCharacters: 32000,
  ).text;

  void _refresh(ConversationTarget target, String before) {
    final observer = _active[target.session.id];
    if (observer == null || observer.target != target) return;
    if (target.shell) {
      _refreshShell(target, before, observer);
      return;
    }
    final viewport = target.viewport;
    final screen = CliConversationScreen(viewport, target.session.engine.title);
    if (screen.unsafe) {
      _finish(target, '셸 또는 보안 입력 화면에서 기록을 중지했습니다.');
      return;
    }
    final attention = ref.read(sessionAttentionProvider)[target.session.id];
    final blocked =
        target.needsReply(viewport) ||
        attention?.state == SessionAttentionState.blocked;
    final after = _snapshot(target.session);
    final previous = state.where((t) => t.target == target).firstOrNull;
    if (!blocked && (before == after || after.trim().isEmpty)) {
      observer.cancelSettle();
      if (previous?.status == TerminalTurn.blocked) {
        _replace(target, previous!.output, TerminalTurn.waiting);
      }
      return;
    }
    final transcript = CliTranscript(observer.agent ?? screen.agent);
    final output = observer.updateOutput(
      transcript.reply(before, after, target.prompt),
    );
    final working = QuiescenceDetector.hasWorkingIndicator(viewport);
    final status = blocked ? TerminalTurn.blocked : TerminalTurn.waiting;
    if (previous?.output != output || previous?.status != status) {
      observer.cancelSettle();
      _replace(target, output, status);
    }
    if (blocked) {
      observer.cancelSettle();
      _holdForQuestion(target);
    } else if (output.isNotEmpty &&
        !working &&
        (attention?.state != SessionAttentionState.working ||
            attention?.source == SessionAttentionSource.screen) &&
        (screen.ready || attention?.state == SessionAttentionState.done)) {
      // 같은 화면이 반복해서 그려져도 마지막 실제 응답을 기준으로 종료한다.
      observer.settle(() => _finish(target, null, completed: true));
    } else {
      observer.cancelSettle();
    }
  }

  void _holdForQuestion(ConversationTarget target) => ref
      .read(terminalFollowUpsProvider.notifier)
      .hold(target.session.authorizationId, '질문이나 승인 요청이 있어 자동 전송을 멈췄습니다.');

  /// 셸 명령은 프롬프트가 다시 나타나면 끝난 것으로 본다. 비밀번호 질문이나
  /// 전체 화면 프로그램이 뜨면 대신 입력하지 않도록 관찰을 멈춘다.
  void _refreshShell(
    ConversationTarget target,
    String before,
    _TurnObserver observer,
  ) {
    final session = target.session;
    final after = _snapshot(session);
    if (after == before) {
      observer.cancelSettle();
      return;
    }
    final title = session.engine.title;
    final delta = TerminalScreenDelta.compute(
      before,
      after,
      describeEmpty: false,
    );
    final output = observer.updateOutput(
      CliConversationScreen.shellOutput(delta, target.prompt, title: title),
    );
    final previous = state.where((t) => t.target == target).firstOrNull;
    if (previous?.output != output) {
      observer.cancelSettle();
      _replace(target, output, TerminalTurn.waiting);
    }
    if (session.engine.terminal.isUsingAltBuffer) {
      _finish(target, '전체 화면 프로그램이 열렸습니다. 터미널에서 확인하세요.');
      return;
    }
    final screen = CliConversationScreen(target.viewport, title);
    if (screen.sensitiveInput) {
      _finish(target, '보안 입력이 필요합니다. 터미널에서 직접 입력하세요.');
    } else if (screen.shellReady) {
      observer.settle(
        () => _finish(target, null),
        delay: const Duration(milliseconds: 500),
      );
    } else {
      observer.cancelSettle();
    }
  }

  void _replace(ConversationTarget target, String output, String? status) {
    state = [
      for (final turn in state)
        if (turn.target == target)
          TerminalTurn(target, output: output, status: status)
        else
          turn,
    ];
  }

  void _finish(
    ConversationTarget target,
    String? status, {
    bool completed = false,
  }) {
    final session = target.session;
    final observer = _active[session.id];
    if (observer == null || observer.target != target) return;
    _active.remove(session.id);
    observer.dispose();
    final last = state.where((t) => t.target == target).firstOrNull;
    if (last != null) _replace(target, last.output, status);
    final id = session.authorizationId;
    final followUps = ref.read(terminalFollowUpsProvider.notifier);
    if (!completed) {
      followUps.hold(id, status ?? '터미널에 다른 입력이 제출되었습니다.');
      return;
    }
    unawaited(
      followUps.deliverNext(id, (text) async {
        final screen = CliConversationScreen.read(session);
        if (screen.agent == null ||
            screen.agent != observer.agent ||
            !screen.ready) {
          return '같은 에이전트의 빈 입력창을 확인할 수 없습니다.';
        }
        return send(ConversationTarget(session, text), riskApproved: false);
      }),
    );
  }

  void stopObserving(ConversationTarget target) =>
      _finish(target, '출력 관찰을 중지했습니다.');

  void clear(Set<String> authorizations) {
    _imported.addAll(authorizations);
    ref.read(terminalFollowUpsProvider.notifier).clear(authorizations);
    for (final submission in _sending.values) {
      if (authorizations.contains(submission.target.session.authorizationId)) {
        submission.interruption = '대화 기록이 지워져 전송을 취소했습니다.';
      }
    }
    for (final turn in state) {
      if (authorizations.contains(turn.target.session.authorizationId)) {
        stopObserving(turn.target);
      }
    }
    state = state
        .where(
          (t) => !authorizations.contains(t.target.session.authorizationId),
        )
        .toList();
  }
}

class _PendingSubmission {
  _PendingSubmission(this.target);
  final ConversationTarget target;
  bool writing = false;
  String? interruption;

  void write(void Function() action) {
    writing = true;
    try {
      action();
    } finally {
      writing = false;
    }
  }
}

class _TurnObserver {
  _TurnObserver(
    this.target,
    this.agent,
    this.refresh,
    void Function() timeout,
  ) {
    target.session.engine.terminal.addListener(schedule);
    _deadline = Timer(const Duration(minutes: 10), timeout);
  }
  final ConversationTarget target;
  final String? agent;
  final void Function() refresh;
  late final Timer _deadline;
  Timer? _update;
  Timer? _settle;

  String _output = '';

  /// Alternate-buffer CLIs scroll earlier lines out of the viewport. Retain
  /// that prefix only when two complete lines anchor the new window.
  String updateOutput(String next) {
    if (next.isEmpty || next == _output) return _output;
    final rows = next.split('\n');
    if (rows.length >= 2 && rows.first.isNotEmpty && rows[1].isNotEmpty) {
      final first = rows.take(2).join('\n');
      final start = _output.lastIndexOf('\n$first');
      if (start >= 0 && !_output.startsWith(first)) {
        next = _output.substring(0, start + 1) + next;
      }
    }
    if (next.length > 48000) {
      final tail = next.substring(next.length - 47998);
      next = '…\n$tail';
    }
    _output = next;
    return _output;
  }

  void schedule() {
    _update ??= Timer(const Duration(milliseconds: 250), () {
      _update = null;
      refresh();
    });
  }

  void cancelSettle() {
    _settle?.cancel();
    _settle = null;
  }

  void settle(
    void Function() finish, {
    Duration delay = const Duration(seconds: 3),
  }) {
    _settle ??= Timer(delay, () {
      final scheduled = _settle;
      // 마지막 프레임의 변경이 아직 debounce 중일 수 있다.
      if (_update != null) {
        _update?.cancel();
        _update = null;
        refresh();
      }
      if (scheduled == _settle) finish();
    });
  }

  void dispose() {
    target.session.engine.terminal.removeListener(schedule);
    _deadline.cancel();
    _update?.cancel();
    cancelSettle();
  }
}
