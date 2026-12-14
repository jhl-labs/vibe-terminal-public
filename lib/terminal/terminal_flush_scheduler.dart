import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// 모아 둔 터미널 출력을 언제 반영할지 정한다.
///
/// 화면은 프레임(vsync)마다 한 번 그려지므로, 출력은 "다음 프레임 시작"에
/// 반영하는 것이 가장 빠르면서도 프레임당 write/notify를 한 번으로 묶는다.
/// 첫 청크부터 16ms 타이머를 기다리면 키 에코가 최대 16ms 늦게 반영되고, 그
/// 뒤 다시 다음 프레임을 기다려야 해 지연 연결에서 한 글자 에코가 한 프레임
/// 더 밀린다.
///
/// 프레임이 오지 않는 환경(창 최소화·가려짐, 바인딩 없는 순수 Dart 테스트)에서도
/// 출력이 멈추지 않도록 [fallback] 타이머를 함께 건다. 먼저 발동한 쪽이 flush하고
/// 다른 쪽은 취소된다.
///
/// 화면에 그려지지 않는 출력(보이는 뷰가 없는 세션)은 프레임을 강제로 요청하지
/// 않고 타이머 만료 후 공통 큐에서 순서대로 반영한다(`request(frame: false)`).
/// 여러 세션의 출력이 한꺼번에 도착해도 사이에 키 입력을 처리할 수 있다.
class TerminalFlushScheduler {
  TerminalFlushScheduler(
    this._flush, {
    this.fallback = const Duration(milliseconds: 16),
    SchedulerBinding? Function()? scheduler,
  }) : _scheduler = scheduler ?? _currentScheduler;

  final VoidCallback _flush;
  final Duration fallback;
  final SchedulerBinding? Function() _scheduler;

  static final _background = _BackgroundFlushQueue();
  Timer? _timer;
  bool _frameRequested = false;
  SchedulerBinding? _frameBinding;
  int? _frameCallbackId;

  /// 타이머가 만료되어 공통 큐에서 차례를 기다리는 경우도 예약 중이다.
  bool get isScheduled => _timer != null || _background.contains(this);

  /// 아직 예약되지 않았다면 [fallback] 뒤 flush를 예약한다. [frame]이면
  /// 다음 프레임 시작에 더 일찍 flush하도록 프레임도 요청한다. 타이머만 걸린
  /// 상태에서 [frame] 요청이 오면(뷰가 막 보이기 시작함) 프레임을 덧붙인다.
  void request({bool frame = true}) {
    if (!isScheduled) _timer = Timer(fallback, _onFallback);
    if (!frame || _frameCallbackId != null) return;
    _frameRequested = true;
    if (_background.remove(this)) {
      // 이미 fallback이 지났다. 다시 16ms를 기다리거나 build 중에 동기로
      // 쓰지 않고, 다음 이벤트와 프레임 중 먼저 오는 쪽에서 반영한다.
      _timer = Timer(Duration.zero, _run);
    }
    final binding = _scheduler();
    if (binding == null) return;
    _frameBinding = binding;
    _frameCallbackId = binding.scheduleFrameCallback((_) {
      _frameCallbackId = null;
      _run();
    });
    binding.scheduleFrame();
  }

  void _onFallback() {
    _timer = null;
    if (_frameRequested) {
      _run();
    } else {
      _background.add(this);
    }
  }

  /// 가득 찬 배경 버퍼는 타이머를 기다리지 않고 같은 FIFO에서 처리한다.
  /// 이미 줄을 선 세션의 순서는 바꾸지 않는다.
  void requestBackgroundNow() {
    if (_background.contains(this)) return;
    cancel();
    _background.add(this);
  }

  /// 예약을 취소한다. 이미 flush했거나 예약이 없으면 아무 일도 없다.
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _background.remove(this);
    _frameRequested = false;
    final id = _frameCallbackId;
    if (id != null) _frameBinding?.cancelFrameCallbackWithId(id);
    _frameCallbackId = null;
    _frameBinding = null;
  }

  void _run() {
    cancel();
    _flush();
  }

  static SchedulerBinding? _currentScheduler() {
    try {
      return SchedulerBinding.instance;
    } on FlutterError {
      // 바인딩 없이 엔진만 쓰는 순수 Dart 테스트. 타이머만으로 flush한다.
      return null;
    }
  }
}

/// 같은 시각에 만료된 일반 타이머는 Dart VM의 한 이벤트에서 연달아 실행된다.
/// 여기서는 타이머가 만료되면 등록만 하고, 쓰기·화면 분류는 별도 이벤트로 나눈다.
class _BackgroundFlushQueue {
  static const _budget = Duration(milliseconds: 2);
  // 같은 세션은 대기 중 한 자리만 차지하고 재예약하면 맨 뒤로 간다.
  final _ready = <TerminalFlushScheduler, VoidCallback>{};
  Timer? _nextTurn;

  bool contains(TerminalFlushScheduler target) => _ready.containsKey(target);

  void add(TerminalFlushScheduler target) {
    _ready[target] = Zone.current.bindCallbackGuarded(target._run);
    _nextTurn ??= Timer(Duration.zero, _drain);
  }

  bool remove(TerminalFlushScheduler target) {
    if (_ready.remove(target) == null) return false;
    if (_ready.isEmpty) {
      _nextTurn?.cancel();
      _nextTurn = null;
    }
    return true;
  }

  void _drain() {
    _nextTurn = null;
    final watch = clock.stopwatch()..start();
    try {
      while (_ready.isNotEmpty) {
        final run = _ready.remove(_ready.keys.first)!;
        run();
        // 한 세션의 write 도중에는 끊지 않는다. 다음 세션부터 양보한다.
        if (watch.elapsed >= _budget) break;
      }
    } finally {
      // 0ms 타이머는 새 이벤트다. microtask는 창 입력에 양보하지 않고,
      // 일반 타이머는 Windows에서 매번 추가 대기가 생길 수 있다.
      if (_ready.isNotEmpty) _nextTurn ??= Timer(Duration.zero, _drain);
    }
  }
}
