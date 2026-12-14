import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models/host.dart';

/// 셸 종류. Windows가 아니면 로컬 셸도 POSIX 셸(zsh·bash)이다.
enum RecoveryShell { posix, powershell, cmd }

/// 재부팅 등으로 데몬의 셸이 사라져 새 셸로 다시 연 로컬 세션을, 지난 세션
/// 로그만으로(AI 없이) 정리한 복구 계획.
@immutable
class SessionRecoveryPlan {
  const SessionRecoveryPlan({
    this.workingDirectory,
    this.environmentCommands = const [],
    this.recentCommands = const [],
    this.lastCommand,
    this.errors = const [],
  });

  /// 마지막 작업 폴더.
  final String? workingDirectory;

  /// 다시 켤 개발 환경(conda·venv·nvm 등). 입력한 순서대로다.
  final List<String> environmentCommands;

  /// 최근에 입력한 명령(오래된 것부터).
  final List<String> recentCommands;

  /// 마지막으로 실행한 의미 있는 명령. 다시 실행 버튼에 쓴다.
  final String? lastCommand;

  /// 로그 끝 쪽의 오류 줄.
  final List<String> errors;

  bool get isEmpty =>
      workingDirectory == null &&
      environmentCommands.isEmpty &&
      recentCommands.isEmpty &&
      errors.isEmpty;

  static const _marker = '[input] ';
  static const maxRecent = 6;
  static const maxErrors = 3;

  /// 사람이 직접 친 그대로라고 믿을 수 있는 명령만 쓴다. 방향키·탭 완성·
  /// 제어 키가 섞인 입력은 실제로 실행된 명령과 다를 수 있다.
  static bool _isClean(String input) =>
      input.isNotEmpty &&
      !input.contains('<Esc>') &&
      !input.contains('<Ctrl-') &&
      !input.contains('\t') &&
      input != '<redacted>' &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(input);

  static final _safeArg = RegExp(r'''^[\w./~@:+%=,-]+$''');
  static final _condaActivate = RegExp(r'^conda\s+activate\s+(\S+)$');
  static final _venvActivate = RegExp(r'^(?:source|\.)\s+(\S*bin/activate)$');
  static final _nvmUse = RegExp(r'^nvm\s+use\s+(\S+)$');
  static final _pyenvShell = RegExp(r'^pyenv\s+shell\s+(\S+)$');
  static final _workon = RegExp(r'^workon\s+(\S+)$');
  static final _cd = RegExp(r'^cd(?:\s+(\S+))?$');
  static final _error = RegExp(
    r'(error\b|\bfailed\b|traceback|exception|command not found|'
    r'no such file|permission denied|segmentation fault|오류|실패)',
    caseSensitive: false,
  );

  /// 다시 실행할 가치가 없는 명령.
  static final _trivial = RegExp(
    r'^(?:clear|cls|exit|logout|ls|ll|la|pwd|history|cd|whoami|date)(?:\s|$)',
  );

  /// [log]는 세션 로그의 평문 tail이다. 출력 줄과 `[input] ` 줄이 섞여 있다.
  /// [workingDirectory]는 셸 통합·입력 추적으로 저장해 둔 마지막 위치다.
  factory SessionRecoveryPlan.fromLog(String log, {String? workingDirectory}) {
    final inputs = <String>[];
    final errors = <String>[];
    for (final raw in const LineSplitter().convert(log)) {
      final index = raw.indexOf(_marker);
      if (index >= 0) {
        final input = raw.substring(index + _marker.length).trim();
        if (_isClean(input)) inputs.add(input);
        continue;
      }
      final line = raw.trim();
      if (line.isNotEmpty && _error.hasMatch(line)) {
        errors.add(line.length > 160 ? '${line.substring(0, 160)}…' : line);
      }
    }

    String? conda, venv, node, pyenv, workon;
    for (final input in inputs) {
      if (input == 'conda deactivate') conda = null;
      if (input == 'deactivate') venv = workon = null;
      if (_condaActivate.firstMatch(input) case final m?
          when _safeArg.hasMatch(m[1]!)) {
        conda = input;
      } else if (_venvActivate.firstMatch(input) case final m?
          when _safeArg.hasMatch(m[1]!)) {
        venv = input;
      } else if (_nvmUse.firstMatch(input) case final m?
          when _safeArg.hasMatch(m[1]!)) {
        node = input;
      } else if (_pyenvShell.firstMatch(input) case final m?
          when _safeArg.hasMatch(m[1]!)) {
        pyenv = input;
      } else if (_workon.firstMatch(input) case final m?
          when _safeArg.hasMatch(m[1]!)) {
        workon = input;
      }
    }

    // 저장된 위치가 없으면 마지막 절대 경로 cd를 쓴다.
    var directory = workingDirectory?.trim();
    if (directory == null || directory.isEmpty) {
      directory = null;
      for (final input in inputs.reversed) {
        final target = _cd.firstMatch(input)?[1];
        if (target != null &&
            (target.startsWith('/') || target.startsWith('~')) &&
            _safeArg.hasMatch(target)) {
          directory = target;
          break;
        }
      }
    }

    final meaningful = [
      for (final input in inputs)
        if (!_trivial.hasMatch(input)) input,
    ];
    return SessionRecoveryPlan(
      workingDirectory: directory,
      environmentCommands: [?conda, ?pyenv, ?venv, ?workon, ?node],
      recentCommands: inputs.length <= maxRecent
          ? inputs
          : inputs.sublist(inputs.length - maxRecent),
      lastCommand: meaningful.isEmpty ? null : meaningful.last,
      errors: errors.length <= maxErrors
          ? errors
          : errors.sublist(errors.length - maxErrors),
    );
  }

  /// 새 셸에서 자동으로 실행할 한 줄. 폴더가 없으면 환경만, 둘 다 없으면 null.
  /// 폴더 이동이 실패하면 상대 경로 환경을 엉뚱한 곳에서 켜지 않도록 `&&`로
  /// 잇는다. 환경 재활성화는 POSIX 셸에서만 한다.
  String? autoCommand(RecoveryShell shell) {
    final dir = workingDirectory;
    final cd = dir == null ? null : changeDirectoryCommand(shell, dir);
    final env = shell == RecoveryShell.posix ? environmentCommands : const [];
    final parts = [?cd, ...env];
    if (parts.isEmpty) return null;
    return switch (shell) {
      RecoveryShell.posix => parts.join(' && '),
      // PowerShell·cmd는 폴더 이동만 한다.
      _ => cd,
    };
  }

  static String changeDirectoryCommand(RecoveryShell shell, String path) =>
      switch (shell) {
        RecoveryShell.posix =>
          path == '~' || path.startsWith('~/')
              ? 'cd ~${_posixQuoteRest(path.substring(1))}'
              : 'cd ${_posixQuote(path)}',
        RecoveryShell.powershell =>
          "Set-Location -LiteralPath '${path.replaceAll("'", "''")}'",
        RecoveryShell.cmd => 'cd /d "${path.replaceAll('"', '')}"',
      };

  static String _posixQuote(String value) =>
      "'${value.replaceAll("'", "'\"'\"'")}'";

  static String _posixQuoteRest(String rest) =>
      rest.isEmpty ? '' : '/${_posixQuote(rest.substring(1))}';

  static RecoveryShell shellFor(Host host, {required bool windows}) {
    if (!windows) return RecoveryShell.posix;
    return switch (host.localShellType) {
      LocalShellType.powershell => RecoveryShell.powershell,
      LocalShellType.cmd => RecoveryShell.cmd,
      LocalShellType.wsl => RecoveryShell.posix,
    };
  }
}

/// 재부팅 뒤 새 셸로 다시 연 로컬 세션 하나의 복구 기록.
@immutable
class SessionRecovery {
  const SessionRecovery({
    required this.plan,
    this.ranCommand,
    this.logId,
    this.lastActivityAt,
  });

  final SessionRecoveryPlan plan;

  /// 자동으로 실행한 명령. 없으면 null.
  final String? ranCommand;

  /// 지난 세션 로그. AI 요약에 쓴다.
  final String? logId;

  /// 지난 세션 화면을 마지막으로 저장한 무렵.
  final DateTime? lastActivityAt;
}

/// 세션 id → 복구 기록. 사용자가 닫으면 지운다(앱을 다시 켜면 남지 않는다).
class SessionRecoveries extends Notifier<Map<String, SessionRecovery>> {
  @override
  Map<String, SessionRecovery> build() => const {};

  void put(String sessionId, SessionRecovery recovery) =>
      state = {...state, sessionId: recovery};

  void dismiss(String sessionId) {
    if (!state.containsKey(sessionId)) return;
    state = {...state}..remove(sessionId);
  }
}

final sessionRecoveriesProvider =
    NotifierProvider<SessionRecoveries, Map<String, SessionRecovery>>(
      SessionRecoveries.new,
    );

/// AI Chat에 지난 작업 요약을 요청한다(세션 id). 패널이 받아 처리하고 지운다.
class RestoreSummaryRequest extends Notifier<String?> {
  @override
  String? build() => null;

  void request(String sessionId) => state = sessionId;

  void clear() => state = null;
}

final restoreSummaryRequestProvider =
    NotifierProvider<RestoreSummaryRequest, String?>(RestoreSummaryRequest.new);
