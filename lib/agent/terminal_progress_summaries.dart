import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ai/ai_chat_service.dart';
import '../ai/ai_consent_store.dart';
import '../ai/terminal_progress_summary.dart';
import '../session/session.dart';
import '../session/session_persona.dart';
import '../settings/app_settings.dart';
import '../state/providers.dart';
import 'terminal_conversation.dart';

final terminalProgressConsentProvider = FutureProvider.autoDispose
    .family<bool, String>(
      (ref, destination) =>
          ref.watch(aiConsentStoreProvider).isApproved(destination),
    );

typedef TerminalProgressSummary = ({
  String persona,
  TerminalProgressDetail detail,
  String text,
});

final terminalProgressSummariesProvider =
    NotifierProvider<
      TerminalProgressSummaries,
      Map<ConversationTarget, TerminalProgressSummary>
    >(TerminalProgressSummaries.new);

typedef _ProgressStyle = ({String persona, TerminalProgressDetail detail});

/// Coalesces screen updates and keeps summaries in the same local lifetime
/// as their conversation turns. Summary results have no terminal input path.
class TerminalProgressSummaries
    extends Notifier<Map<ConversationTarget, TerminalProgressSummary>> {
  static const _maxAttempts = 3;
  final _attempts =
      <
        ConversationTarget,
        ({String excerpt, int count, _ProgressStyle style})
      >{};
  _ProgressObservation? _observation;
  Timer? _timer;
  AiCancelToken? _request;

  @override
  Map<ConversationTarget, TerminalProgressSummary> build() {
    ref.onDispose(() => stop());
    ref.listen(terminalConversationProvider, (_, turns) {
      final targets = turns.map((turn) => turn.target).toSet();
      _attempts.removeWhere((target, _) => !targets.contains(target));
      if (!targets.contains(_observation?.target)) stop();
      if (state.keys.any((target) => !targets.contains(target))) {
        state = Map.of(state)
          ..removeWhere((target, _) => !targets.contains(target));
      }
    });
    return const {};
  }

  void observe(
    TerminalTurn turn,
    SessionInfo session,
    AiSettings settings, {
    required bool Function() isVisible,
  }) {
    final target = turn.target;
    final persona = session.persona;
    final style = (
      persona: persona?.description ?? '',
      detail: persona?.progressDetail ?? TerminalProgressDetail.brief,
    );
    final progress = turn.sections.progress;
    if (!settings.isConfigured ||
        style.detail == TerminalProgressDetail.off ||
        progress.isEmpty ||
        turn.recovered == true) {
      stop(target);
      return;
    }
    var observation = _observation;
    if (observation == null ||
        observation.target != target ||
        observation.settings != settings ||
        observation.style != style) {
      stop();
      observation = _ProgressObservation(target, settings, style);
      _observation = observation;
    }
    observation.excerpt = TerminalProgressSummaryService.excerpt(progress);
    observation.isVisible = isVisible;
    _schedule(observation);
  }

  void stop([ConversationTarget? target]) {
    if (target != null && _observation?.target != target) return;
    _timer?.cancel();
    _timer = null;
    _request?.cancel();
    _request = null;
    _observation = null;
  }

  void _schedule(_ProgressObservation observation) {
    final previous = _attempts[observation.target];
    final attempt = previous?.style == observation.style ? previous : null;
    if (_timer != null ||
        _request != null ||
        !observation.isVisible() ||
        attempt?.excerpt == observation.excerpt ||
        (attempt?.count ?? 0) >= _maxAttempts) {
      return;
    }
    _timer = Timer(
      attempt == null ? const Duration(seconds: 1) : const Duration(seconds: 8),
      () {
        _timer = null;
        unawaited(_summarize(observation));
      },
    );
  }

  bool _isCurrent(_ProgressObservation observation) {
    if (_observation != observation ||
        !observation.isVisible() ||
        ref.read(appSettingsProvider).ai != observation.settings) {
      return false;
    }
    final old = observation.target.session;
    if (ref.read(activeSessionIdProvider) != old.id) return false;
    return ref
        .read(sessionManagerProvider)
        .any(
          (session) =>
              session.id == old.id &&
              session.authorizationId == old.authorizationId &&
              session.engine == old.engine &&
              session.connectedAt == old.connectedAt &&
              session.status == SessionStatus.connected &&
              (session.persona?.description ?? '') ==
                  observation.style.persona &&
              (session.persona?.progressDetail ??
                      TerminalProgressDetail.brief) ==
                  observation.style.detail,
        );
  }

  Future<void> _summarize(_ProgressObservation observation) async {
    if (!_isCurrent(observation)) return;
    final cancel = AiCancelToken();
    _request = cancel;
    final target = observation.target;
    var sent = false;
    try {
      final settings = observation.settings;
      final destination = AiConsentStore.destinationKey(settings);
      if (!await ref.read(aiConsentStoreProvider).isApproved(destination) ||
          cancel.isCancelled ||
          !_isCurrent(observation)) {
        return;
      }
      final source = observation.excerpt;
      final previous = _attempts[target];
      final sameStyle = previous?.style == observation.style;
      _attempts[target] = (
        excerpt: source,
        count: sameStyle ? previous!.count + 1 : 1,
        style: observation.style,
      );
      sent = true;
      final summary =
          await TerminalProgressSummaryService(
            ref.read(aiChatServiceProvider),
          ).summarize(
            settings: settings,
            request: target.message,
            progress: source,
            detail: observation.style.detail,
            persona: observation.style.persona,
            cancelToken: cancel,
          );
      if (!cancel.isCancelled &&
          _isCurrent(observation) &&
          summary.isNotEmpty) {
        state = {
          ...state,
          target: (
            persona: observation.style.persona,
            detail: observation.style.detail,
            text: summary,
          ),
        };
      }
    } on Exception {
      // The exact progress excerpt remains available even if the provider fails.
    } finally {
      if (identical(_request, cancel)) {
        _request = null;
        if (sent && _isCurrent(observation)) {
          _schedule(observation);
        }
      }
    }
  }
}

class _ProgressObservation {
  _ProgressObservation(this.target, this.settings, this.style);

  final ConversationTarget target;
  final AiSettings settings;
  final _ProgressStyle style;
  late bool Function() isVisible;
  late String excerpt;
}
