import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:xterm/xterm.dart';

import 'terminal_flush_scheduler.dart';
import 'terminal_session_handle.dart';
import 'terminal_output_scheduler.dart';
import 'terminal_resize_dispatcher.dart';
import 'terminal_sideband.dart';

/// xterm [Terminal]을 SSH/로컬 PTY 세션 핸들에 연결하는 엔진.
///
/// - `handle.output` (UTF-8 bytes) → `terminal.write` (String)
/// - `terminal.onOutput` (String) → `handle.write` (UTF-8 bytes)
/// - `terminal.onResize` (w, h, pw, ph) → `handle.resize` (cols, rows)
class TerminalEngine {
  /// [outputFlushScheduler]는 테스트에서 flush 시점을 고정할 때만 넘긴다.
  /// 기본값은 다음 프레임 정렬 + 16ms 대체 타이머다.
  TerminalEngine({
    int maxLines = 5000,
    TerminalFlushScheduler Function(VoidCallback flush)? outputFlushScheduler,
  }) : terminal = Terminal(maxLines: maxLines) {
    _outputFlush = (outputFlushScheduler ?? TerminalFlushScheduler.new)(
      _flushPendingOutput,
    );
    terminal.onTitleChange = (title) {
      _title = title;
      onTitleChange?.call(title);
    };
  }

  static const _clearSessionScreen = '\x1b[?1049l\x1b[2J\x1b[3J\x1b[H';

  final Terminal terminal;

  /// 서버 출력이 도착할 때마다 호출된다(busy/idle 활동 추적용).
  VoidCallback? onOutputActivity;

  /// 화면에 그리지 않는 OSC sideband 메시지를 수신한다.
  ValueChanged<TerminalSidebandMessage>? onSidebandMessage;

  /// 프로그램이 OSC 0/2로 터미널 제목을 바꿀 때 호출된다(Agent 판별용).
  ValueChanged<String>? onTitleChange;

  String? _title;

  /// 마지막으로 보고된 터미널 제목. 리스너를 나중에 붙인 쪽(세션 선택 UI 등)도
  /// 지금 떠 있는 프로그램을 알 수 있게 보관한다.
  String? get title => _title;

  /// 셸 통합이 OSC 7로 현재 작업 디렉터리를 보고할 때 호출된다(절대 경로).
  ValueChanged<String>? onWorkingDirectoryChange;

  /// 터미널에서 세션 핸들로 전송되는 입력.
  ValueChanged<String>? onInput;

  // 터미널/GUI/패널의 제출을 같은 경계에서 관찰한다. 장치 응답과 재생은 제외한다.
  final _userInput = StreamController<String>.broadcast(sync: true);
  Stream<String> get userInput => _userInput.stream;

  StreamSubscription<dynamic>? _outputSub;
  StreamSubscription<dynamic>? _pausedForFlush;
  bool _replaying = false;
  bool _applyingOutput = false;
  bool _remoteQueries = false;
  TerminalSessionHandle? _handle;
  TerminalResizeDispatcher? _resizeDispatcher;

  // 출력 코얼레싱 버퍼.
  //
  // 매 PTY/SSH 청크마다 `terminal.write`를 호출하면 write가 곧바로
  // `notifyListeners()`를 부른다(vendor xterm terminal.dart). 세션이 20개 넘게
  // 붙어 claude/codex가 동시에 화면을 재그리면, 이 notify 폭주가 메인
  // 아이솔레이트를 포화시켜 키 입력 이벤트 처리가 밀린다(빠른 타이핑 누락).
  //
  // 청크를 모아 다음 프레임 시작(vsync)에 한 번에 write해 write/notify 횟수를
  // 프레임당 1회로 제한한다. 프레임이 오지 않으면 16ms 타이머가 대신 flush한다
  // ([TerminalFlushScheduler]). 파서는 스트리밍이라
  // `write(a); write(b)` == `write(a + b)`이므로 화면 결과는 동일하고,
  // swarm은 버퍼를 온디맨드로 읽고(quiescence 안정 창은 초 단위) idle 판정은
  // 1500ms라 프레임 단위 배칭은 영향이 없다.
  static const _largeOutputFlushCharacters = 32 * 1024;
  final List<String> _pendingOutput = [];
  int _pendingOutputCharacters = 0;
  late final TerminalFlushScheduler _outputFlush;
  final TerminalSidebandDecoder _sidebandDecoder = TerminalSidebandDecoder();
  final TerminalWorkingDirectoryDecoder _cwdDecoder =
      TerminalWorkingDirectoryDecoder();

  // 이 터미널을 지금 화면에 그리는 뷰. 비어 있으면 출력이 프레임을 요청하지
  // 않는다([TerminalFlushScheduler.request]).
  final Set<Object> _visibleViews = {};

  /// 이 터미널을 보이게 그리는 뷰가 있는지.
  bool get hasVisibleView => _visibleViews.isNotEmpty;

  /// [view]가 이 터미널을 화면에 보이게 그리는지 알린다. 뷰는 붙을 때와
  /// 가시성(TickerMode)이 바뀔 때 부르고, 떨어질 때 false로 부른다.
  void setViewVisible(Object view, bool visible) {
    if (visible) {
      _visibleViews.add(view);
      // 숨어 있는 동안 타이머로만 예약된 출력도 다음 프레임에 바로 보인다.
      if (_outputFlush.isScheduled) _outputFlush.request();
    } else {
      _visibleViews.remove(view);
    }
  }

  /// [handle]을 터미널에 연결한다. 출력·입력·리사이즈를 양방향 연결한다.
  /// [onClosed]는 출력 스트림이 종료(연결 끊김)되면 호출된다.
  void attach(TerminalSessionHandle handle, {VoidCallback? onClosed}) {
    // 재attach 방어: 기존 구독 정리.
    final isReattach = _handle != null;
    _resizeDispatcher?.dispose();
    _outputSub?.cancel();
    _pausedForFlush = null;
    // 이전 세션의 미flush 청크는 아래에서 화면을 지우므로 버린다.
    _outputFlush.cancel();
    _pendingOutput.clear();
    _pendingOutputCharacters = 0;
    _sidebandDecoder.reset();
    _cwdDecoder.reset();
    _handle = handle;
    final resizer = _resizeDispatcher = TerminalResizeDispatcher(handle.resize);
    _replaying = false;
    _remoteQueries =
        handle is TerminalReplaySessionHandle && handle.handlesTerminalQueries;
    if (isReattach) {
      _title = null;
      terminal.setReportFocusMode(false);
      // SSH 자동 재연결처럼 새 PTY가 같은 TerminalEngine에 붙을 때, 이전
      // 커서 위치와 스크롤백이 남으면 새 로그인 출력이 과거 화면 위에 덮인다.
      terminal.write(_clearSessionScreen);
    }

    // 서버 → 터미널. SSH/PTY 청크는 UTF-8 문자 경계와 무관하게 나뉠 수 있으므로
    // 상태를 유지하는 스트림 디코더를 사용한다. 청크마다 utf8.decode를 호출하면
    // 경계에 걸친 한글·박스 문자·emoji가 대체 문자로 바뀌고, TUI가 계산한 셀 폭과
    // 로컬 버퍼의 셀 폭이 달라져 커서와 레이아웃이 무너질 수 있다.
    void consume(String data) {
      if (!_replaying) {
        for (final message in _sidebandDecoder.add(data)) {
          onSidebandMessage?.call(message);
        }
      }
      // 재생 중이라도 마지막 cwd 보고는 현재 위치를 뜻하므로 그대로 반영한다.
      for (final path in _cwdDecoder.add(data)) {
        onWorkingDirectoryChange?.call(path);
      }
      _pendingOutput.add(data);
      _pendingOutputCharacters += data.length;
      // 여러 세션이 한꺼번에 큰 청크를 받더라도 이벤트 하나에서 전부 파싱하지
      // 않는다. 자기 차례가 올 때까지 이 스트림만 멈춰 버퍼 크기와 순서를 지킨다.
      if (_pendingOutputCharacters >= _largeOutputFlushCharacters) {
        final subscription = _outputSub;
        if (hasVisibleView || subscription == null) {
          _flushPendingOutput();
        } else if (_pausedForFlush == null) {
          _pausedForFlush = subscription;
          subscription.pause();
          _outputFlush.requestBackgroundNow();
        }
        return;
      }
      _outputFlush.request(frame: hasVisibleView);
    }

    var ended = false;
    void done() {
      if (ended || !identical(_handle, handle)) return;
      ended = true;
      resizer.dispose();
      _flushPendingOutput();
      onClosed?.call();
    }

    if (handle is TerminalReplaySessionHandle) {
      final width = terminal.viewWidth, height = terminal.viewHeight;
      final decoder = const Utf8Decoder(allowMalformed: true)
          .startChunkedConversion(
            StringConversionSink.from(_TerminalTextSink(consume)),
          );
      _outputSub = paceTerminalFrames(handle.frames).listen(
        (frame) {
          switch (frame.type) {
            case 'replayStart':
              resizer.reset();
              _replaying = true;
              _flushPendingOutput();
              terminal.write('\x1bc');
            case 'semantic':
              for (final message in _sidebandDecoder.add(
                utf8.decode(frame.data, allowMalformed: true),
              )) {
                onSidebandMessage?.call(message);
              }
            case 'output':
              decoder.add(frame.data);
            case 'resize':
              _flushPendingOutput();
              final wasReplaying = _replaying;
              _replaying = true;
              try {
                terminal.resize(frame.cols!, frame.rows!);
              } finally {
                _replaying = wasReplaying;
              }
            case 'ready':
              _flushPendingOutput();
              terminal.resize(width, height);
              _replaying = false;
              handle.resize(width, height);
              resizer.reset(last: (width, height));
            case 'notice':
              consume('\r\n[${frame.message}]\r\n');
          }
        },
        onDone: () {
          decoder.close();
          done();
        },
        onError: (Object error) {
          consume('\r\n[터미널 연결 오류: $error]\r\n');
          done();
        },
      );
    } else {
      _replaying = false;
      _outputSub =
          paceTerminalFrames(
                handle.output.map(
                  (data) => TerminalReplayFrame('output', data: data),
                ),
              )
              .map((frame) => frame.data)
              .transform(const Utf8Decoder(allowMalformed: true))
              .listen(
                consume,
                onDone: done,
                onError: (Object error) {
                  consume('\r\n[터미널 연결 오류: $error]\r\n');
                  done();
                },
                cancelOnError: true,
              );
    }

    // 터미널 입력 → 서버 (UTF-8 인코드). 단, xterm 4.0.0의 커서 위치 보고(CPR)
    // off-by-one을 1-based로 보정한다(아래 _correctCursorReport 참고).
    terminal.onOutput = (String data) {
      if (_replaying || (_remoteQueries && _applyingOutput)) return;
      final corrected = _correctCursorReport(data);
      handle.write(utf8.encode(corrected));
      // 부가 상태 추적이 늦거나 예외를 내더라도 이미 확정한 입력은 전송한다.
      onInput?.call(corrected);
      if (!_applyingOutput && !_userInput.isClosed && _userInput.hasListener) {
        _userInput.add(corrected);
      }
    };

    // 터미널 리사이즈 → 서버 (pixelWidth/pixelHeight 무시)
    terminal.onResize = (int w, int h, int pw, int ph) {
      if (!_replaying) resizer.resize(w, h);
    };
    handle.resize(terminal.viewWidth, terminal.viewHeight);
    resizer.reset(last: (terminal.viewWidth, terminal.viewHeight));
  }

  // CPR(Cursor Position Report) 응답: `ESC [ row ; col R`.
  static final _cprPattern = RegExp(r'\x1b\[(\d+);(\d+)R');

  /// xterm 4.0.0은 커서 위치 보고를 0-based로 내보낸다(`ESC[0;0R`). DSR-CPR
  /// 스펙은 1-based(`ESC[1;1R`)이며, codex 등 인라인 모드 TUI는 이 값으로
  /// 커서/레이아웃을 계산하므로 0-based면 응답 표시 후 멈출 수 있다.
  /// 서버로 보내기 직전에 행·열을 +1 보정한다.
  static String _correctCursorReport(String data) {
    if (!data.contains('R')) return data; // 대부분의 입력은 빠르게 통과.
    return data.replaceAllMapped(_cprPattern, (m) {
      final row = int.parse(m[1]!) + 1;
      final col = int.parse(m[2]!) + 1;
      return '\x1b[$row;${col}R';
    });
  }

  /// 모아 둔 출력 청크를 한 번에 터미널에 반영한다(코얼레싱 flush).
  void _flushPendingOutput() {
    _outputFlush.cancel();
    if (_pendingOutput.isEmpty) return;
    final data = _pendingOutput.join();
    _pendingOutput.clear();
    _pendingOutputCharacters = 0;
    final paused = _pausedForFlush;
    _pausedForFlush = null;
    _applyingOutput = true;
    try {
      terminal.write(data);
    } finally {
      _applyingOutput = false;
      if (paused != null && identical(paused, _outputSub)) paused.resume();
    }
    onOutputActivity?.call();
  }

  /// 스트림 구독을 취소하고 SSH 세션을 닫는다.
  void dispose() {
    _resizeDispatcher?.dispose();
    _outputFlush.cancel();
    _outputSub?.cancel();
    _pausedForFlush = null;
    _handle?.close();
    unawaited(_userInput.close());
  }

  /// AI 패널에 넘길 최근 터미널 텍스트.
  ///
  /// xterm 버퍼의 마지막 줄이 현재 프롬프트/에러 상태일 가능성이 가장 높으므로,
  /// 호출자는 이 문자열의 마지막 줄을 우선 컨텍스트로 취급한다.
  String recentPlainText({int maxLines = 500}) {
    // 복원 스냅샷이나 AI 관찰이 코얼레싱 창 안에 실행되더라도 방금 도착한
    // 출력까지 포함해야 한다. 출력 버퍼의 소유자인 엔진에서 먼저 flush해
    // 호출자가 배칭 구현을 알 필요가 없게 한다.
    //
    // 단, 위젯 build/layout/paint(persistentCallbacks) 도중에는 flush하면
    // terminal.write→notifyListeners가 아직 레이아웃되지 않은 RenderTerminal의
    // size를 읽어 assert가 터진다(AiChatPanel.build가 recentPlainText를 호출하는
    // 경로). 그 단계에서는 flush를 건너뛰고, 최신 출력은 다음 정상 flush에
    // 맡긴다 — AI 컨텍스트·복원 스냅샷엔 그 정도 지연이 무의미하다.
    if (SchedulerBinding.instance.schedulerPhase !=
        SchedulerPhase.persistentCallbacks) {
      _flushPendingOutput();
    }
    final safeLines = maxLines.clamp(1, terminal.buffer.height).toInt();
    final startLine = terminal.buffer.height - safeLines;
    final range = BufferRangeLine(
      CellOffset(0, startLine),
      CellOffset(terminal.buffer.viewWidth - 1, terminal.buffer.height - 1),
    );
    return terminal.buffer.getText(range).trimRight();
  }

  /// 복원 스냅샷에 저장해 둔 최근 평문 화면을 터미널 버퍼에 되살린다.
  ///
  /// 실제 셸 프로세스에는 입력하지 않고 화면 버퍼에만 기록한다.
  void restorePlainText(String? text) {
    final cleaned = text?.trimRight();
    if (cleaned == null || cleaned.isEmpty) return;
    final normalized = cleaned
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll('\n', '\r\n');
    terminal.write('$normalized\r\n');
  }
}

class _TerminalTextSink implements Sink<String> {
  _TerminalTextSink(this.consume);
  final void Function(String) consume;
  @override
  void add(String data) => consume(data);
  @override
  void close() {}
}
