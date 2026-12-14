import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';
import 'terminal_gui_document.dart';

class TerminalGuiController extends ChangeNotifier {
  TerminalGuiController(this.terminal)
    : document = TerminalGuiDocument.capture(terminal) {
    terminal.addListener(_changed);
  }

  final Terminal terminal;
  TerminalGuiDocument document;
  bool paused = false;
  bool pending = false;
  bool _enabled = true;
  bool _pointerActive = false;
  Timer? _timer;

  void _changed() {
    if (!_enabled) {
      pending = true;
      return;
    }
    if (paused) {
      if (!pending) {
        pending = true;
        notifyListeners();
      }
      return;
    }
    if (_pointerActive) {
      pending = true;
      return;
    }
    _scheduleRefresh();
  }

  void _scheduleRefresh() {
    _timer ??= Timer(const Duration(milliseconds: 180), refresh);
  }

  /// Keep the text under a pointer stable until Flutter decides whether the
  /// gesture selects text, taps a link, or scrolls. A tap can quietly catch up.
  void setPointerActive(bool value) {
    if (_pointerActive == value) return;
    _pointerActive = value;
    if (value) {
      if (_timer != null) pending = true;
      _timer?.cancel();
      _timer = null;
    } else if (_enabled && !paused && pending) {
      _scheduleRefresh();
    }
  }

  void setEnabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) {
      _timer?.cancel();
      _timer = null;
    } else if (!paused) {
      refresh();
    }
  }

  void pause() {
    if (paused) return;
    if (_timer != null) pending = true;
    _timer?.cancel();
    _timer = null;
    paused = true;
    notifyListeners();
  }

  void resume() {
    paused = false;
    refresh();
  }

  void refresh() {
    _timer?.cancel();
    _timer = null;
    if (_pointerActive) {
      pending = true;
      return;
    }
    final next = TerminalGuiDocument.capture(terminal);
    final changed = document != next || pending;
    document = next;
    pending = false;
    if (changed || !paused) notifyListeners();
  }

  @override
  void dispose() {
    terminal.removeListener(_changed);
    _timer?.cancel();
    super.dispose();
  }
}
