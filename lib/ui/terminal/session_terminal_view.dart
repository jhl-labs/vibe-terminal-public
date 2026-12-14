import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart'
    show DragStartDetails, PointerDeviceKind, kPrimaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerSignalEvent;
import 'package:flutter/rendering.dart' show BoxHitTestResult;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../app/theme.dart';
import '../../clipboard/clipboard_image.dart';
import '../../clipboard/image_paste.dart';
import '../../core/result.dart';
import '../../session/session.dart';
import '../../session/terminal_zoom.dart';
import '../../settings/app_settings.dart';
import '../../settings/shortcut_bindings.dart';
import '../../state/providers.dart';
import 'session_recovery_notice.dart';
import '../../terminal/pending_echo_tracker.dart';
import '../../terminal/smart_word_selection.dart';
import '../adaptive/breakpoints.dart';
import 'action_bar_catalog.dart';
import 'gui/terminal_gui_mode.dart';
import 'gui/terminal_gui_view.dart';
import 'terminal_ime_overlay.dart';
import 'terminal_native_ime.dart';
import 'terminal_native_text_input.dart';
import 'terminal_selection_overlay.dart';
import 'terminal_touch_mode.dart';
import 'terminal_physical_keys.dart';
import '../../terminal/terminal_mapped_key.dart';

/// 세션 하나의 터미널 화면. 줌(핀치/단축키)과 keep-alive를 담당한다.
class SessionTerminalView extends ConsumerStatefulWidget {
  const SessionTerminalView({
    super.key,
    required this.session,
    this.onRetry,
    this.onEditHost,
    this.onFallbackToCmd,
    this.isPowershellFallbackAvailable = false,
    this.paneHeaderBuilder,
    this.paneShortcuts = const {},
  });

  final Widget Function(Map<String, VoidCallback>)? paneHeaderBuilder;
  final Map<String, VoidCallback> paneShortcuts;
  final SessionInfo session;
  final VoidCallback? onRetry;
  final VoidCallback? onEditHost;
  final VoidCallback? onFallbackToCmd;
  final bool isPowershellFallbackAvailable;

  @override
  ConsumerState<SessionTerminalView> createState() =>
      _SessionTerminalViewState();
}

class _SessionTerminalViewState extends ConsumerState<SessionTerminalView>
    with AutomaticKeepAliveClientMixin
    implements TerminalNativeImeClient {
  // Android/iOS IME 중 일부는 연결된 편집값을 완전히 비우면 한글 조합 세션까지
  // 초기화해 영문 자판으로 돌아간다. 터미널의 논리 입력 버퍼가 비어 있을 때도
  // 플랫폼 편집값은 보이지 않는 anchor 한 글자를 유지한다. 아래의
  // [_logicalInputValue]가 이 글자를 제거하므로 터미널로 전송되지는 않는다.
  static const _imeBufferAnchor = '\u200B';
  // Windows는 clear 전후 편집값을 같은 채널로 비동기 전달한다. 두 anchor를
  // 교대로 쓰면 도착한 문자가 어느 편집 문서에 속했는지 알 수 있다.
  static const _alternateWindowsAnchor = '\u2060';
  String _editorAnchor = _imeBufferAnchor;
  bool _waitingForOrderedClear = false;
  static const _emptyImeEditingValue = TextEditingValue(
    text: _imeBufferAnchor,
    selection: TextSelection.collapsed(offset: 1),
  );

  final _inputFocusNode = FocusNode(
    debugLabel: 'terminal-ime-input',
    skipTraversal: true,
  );
  late final AppLifecycleListener _appLifecycle;

  /// 원격 프로그램에 마지막으로 알린 포커스 상태. 같은 상태를 두 번 보내지 않는다.
  bool _reportedFocus = false;
  final _inputController = TextEditingController.fromValue(
    _emptyImeEditingValue,
  );
  final _mappedInputActivity = ValueNotifier<int>(0);
  late final _replyInputActivity = Listenable.merge([
    _inputController,
    _mappedInputActivity,
  ]);
  final _editableTextKey = GlobalKey<EditableTextState>();
  // 더블클릭·롱프레스는 URL·파일 경로를 통째로 고른다.
  final _terminalController = TerminalController()
    ..wordSelector = selectSmartWord;
  final _terminalScrollController = ScrollController();
  final _terminalViewKey = GlobalKey<TerminalViewState>();
  late final _TerminalShortcutManager _terminalShortcutManager;
  bool get _guiEnabled =>
      ref.read(terminalGuiModesProvider).contains(widget.session.id);
  bool get _touchControlEnabled =>
      !_guiEnabled &&
      ref.read(terminalTouchModesProvider).contains(widget.session.id);

  bool _clearingInput = false;
  // 조합(composing) 중이라 아직 서버로 보내지 않은 한글 꼬리.
  // xterm처럼 터미널 커서 위치에 로컬로 표시해 "입력이 안 보이는" 문제를 없앤다.
  //
  // setState가 아니라 ValueNotifier로 둔다. 자모 하나마다 도착하는 조합 갱신이
  // 세션 뷰 전체(TerminalView 포함)를 리빌드하면 세션 다수·저사양 PC에서
  // 글자가 밀린다. 오버레이만 ValueListenableBuilder로 갈아끼운다.
  final _composing = ValueNotifier<String?>(null);
  // Windows 네이티브 IME 브리지([TerminalNativeIme])가 알려 준 조합 문자열.
  // 브리지가 켜져 있으면 한글 조합은 EditableText를 거치지 않으므로 기존
  // [_composing] 경로와 분리해 둔다.
  final _nativeComposing = ValueNotifier<String?>(null);
  // 폴백이 실행되기 전에 시작하고 끝난 조합도 해당 키를 소비한 것이다.
  int _nativeHangulRevision = 0;
  // 조합 꼬리가 화면에 있는 동안 출력이 커서를 옮기면(늦게 도착한 에코 등)
  // 다음 키 입력을 기다리지 않고 오버레이를 다시 배치하라는 신호.
  final _imeOverlayRefresh = _ChangeBridge();
  late final Listenable _imeOverlayListenable = Listenable.merge([
    _composing,
    _nativeComposing,
    _imeOverlayRefresh,
    _terminalScrollController,
  ]);
  bool _nativeImeCaretUpdateScheduled = false;
  // 원격으로 보냈지만 아직 에코되지 않은 입력(표시 전용). 지연이 큰 연결에서
  // 확정된 한글을 그 자리에 미리 보여 주고 조합 오버레이를 그 뒤에 그린다.
  // 전송 바이트와 터미널 버퍼에는 관여하지 않는다(docs/terminal-hangul-pending-echo.md).
  final _pendingEcho = PendingEchoTracker();
  Timer? _pendingEchoExpiryTimer;
  // 셀 크기 측정(TextPainter) 캐시. 글꼴 설정이 같으면 재측정하지 않는다.
  Size? _cellSizeCache;
  Object? _cellSizeCacheKey;
  String _recentHardwareText = '';
  DateTime? _recentHardwareTextAt;
  String _unconfirmedHardwareText = '';
  DateTime? _unconfirmedHardwareTextAt;
  String _recentCommittedText = '';
  DateTime? _recentCommittedTextAt;
  String _lastCommittedText = '';
  DateTime? _lastCommittedTextAt;
  String _lastClearedImeText = '';
  DateTime? _lastClearedImeTextAt;
  String _sentTextInputPrefix = '';
  // 네이티브 확정 문자나 Enter보다 앞선 편집기 텍스트의 길이.
  // 이후 편집기 변경분은 이 경계 뒤의 문자만 원격에서 지울 수 있다.
  int _prefixBeforeNativeCommit = 0;
  // Enter 뒤 편집기가 이전 줄을 유지하거나 새 줄에서 다시 시작할 수 있다.
  bool _awaitingEditAfterSubmit = false;
  // 직전 편집값에서 조합 중인 꼬리가 시작된 위치. 유휴 전송으로 원격에
  // 보낸 꼬리와 실제로 입력기가 확정한 앞부분을 구분한다.
  int? _imeTailStart;
  // 플랫폼이 표시한 조합 범위가 사라지는 순간과 그 다음 편집 문맥을 추적한다.
  TextEditingValue? _lastMarkedHangul;
  String? _finishedHangulContext;
  // 즉시 clear 플랫폼(macOS 등)에서 마지막 clear 직전 버퍼에 있던(=이미 보낸)
  // 텍스트. clear가 플랫폼에 닿기 전에 다음 insertText가 그 뒤에 붙어 오면
  // 이 prefix를 복원해 같은 글자를 다시 보내지 않는다.
  String _unlandedClearText = '';
  DateTime? _unlandedClearAt;
  // 그 clear 직전 버퍼가 조합(marked text) 상태였는지, 그때까지 받은 키 수.
  bool _unlandedClearWasComposing = false;
  int _unlandedClearKeyDownCount = 0;
  int _keyDownCount = 0;
  // Android에서 한글 뒤의 '/' 등 확정 경계는 전송만 한다. 편집값까지
  // 초기화하면 이어지는 한글 입력의 IME 문맥이 끊길 수 있다.
  bool _retainsAndroidImeContext = false;
  bool _controlModifierActive = false;
  bool _altModifierActive = false;
  bool _metaModifierActive = false;
  bool _shiftModifierActive = false;
  // 마지막 하드웨어 키 입력 후 [_deferredClearKeyQuietWindow] 동안 살아 있는
  // 타이머. 활성이면 그 키의 IME 조합 갱신이 아직 도착 중일 수 있다.
  Timer? _hardwareKeyQuietTimer;
  // 하드웨어 폴백을 기다리는 글자들(누른 순서). 값은 타이머가 만료되면 할 일로,
  // Enter 같은 터미널 키가 앞지르지 않게 그 자리에서 먼저 실행할 수 있다.
  final Map<Timer, VoidCallback> _pendingHardwareTextInput = {};
  // 편집값(IME 텍스트)이 바뀐 뒤 [_androidRecentTypingWindow] 동안 살아 있는
  // 타이머. Enter 직전에 타이핑 중이었는지 본다.
  Timer? _recentTextEditTimer;
  Timer? _imeIdleCommitTimer;
  Timer? _imeBufferClearTimer;
  // Android에서 IME의 늦은 마지막 편집을 기다리는 Enter.
  Timer? _pendingSubmitTimer;
  VoidCallback? _pendingSubmit;
  Timer? _selectionCopyTimer;
  // xterm Terminal 은 Flutter Listenable 이 아니므로 출력·reflow 갱신을 선택
  // 오버레이의 ListenableBuilder 에 전달하는 브리지. 선택이 있을 때만 알린다.
  final _terminalChangeBridge = _ChangeBridge();
  Timer? _terminalLongPressTimer;
  Offset? _pointerDownGlobal;
  static const _terminalLongPressDelay = Duration(milliseconds: 500);
  static const _terminalLongPressSlop = 18.0;

  // 메뉴는 손을 뗄 때 연다. 누른 채 드래그하는 글자 선택을 가로채지 않는다.
  bool _longPressMenuPending = false;
  final Map<int, Offset> _activePointers = {};
  double _pinchBaseDistance = 0;
  double _pinchBaseFontSize = 14;

  // 테스트 전용: 선택 상태 검증용 컨트롤러 노출.
  @visibleForTesting
  TerminalController get terminalControllerForTest => _terminalController;

  void _requestTerminalRepaint() {
    _terminalViewKey.currentState?.requestRepaint();
    _requestFocus();
  }

  // 핸들 드래그 동안 고정할 반대쪽 끝의 anchor(버퍼 셀). 제스처 시작 시 한 번만
  // 잡고 종료 시 해제한다. 매 업데이트마다 live 선택에서 다시 읽으면, 끝 핸들을
  // 시작점보다 반대로 끌 때 selectCharacters가 begin/end를 재정렬해 anchor가
  // 드래그 지점으로 따라가고 양끝이 같이 움직이는 버그가 생긴다. 픽셀이 아니라
  // 셀로 들어야 드래그 중 스크롤(자동/휠)돼도 anchor가 따라 밀리지 않는다.
  CellOffset? _selectionDragAnchor;
  bool _draggingBeginHandle = false;
  bool _handleDragging = false;

  // 핸들을 잡은 지점에서 선택 끝 글자 중심까지의 거리(전역 px). 핸들은 글자
  // 아래 모서리에 걸려 있어 손가락 위치를 그대로 쓰면 잡는 순간 선택 끝이
  // 아래 행으로 튄다.
  Offset _handleGrabOffset = Offset.zero;

  // 드래그 선택 중 새 출력이 뷰포트를 바닥으로 끌어가거나 스크롤백 밀림으로
  // 글자를 움직이지 않게 잡는 소유자 토큰(핸들·선택 모드 드래그).
  final _selectionDragHold = Object();

  // compact 화면에서 선택이 남아 있는 동안 뷰포트를 잡는 토큰. 손을 뗀 뒤
  // 툴바로 복사할 때까지 고른 글자가 화면 밖으로 밀려나지 않게 한다.
  final _selectionPresenceHold = Object();

  // 터치로 선택하는 동안 손가락에 가려진 글자를 보여 줄 돋보기의 초점
  // (터미널 로컬 px). null이면 숨긴다.
  final _magnifierFocus = ValueNotifier<Offset?>(null);
  bool _magnifyHandleDrag = false;

  // xterm 롱프레스 드래그 선택 중인지.
  bool _touchSelecting = false;

  // 터미널을 마지막으로 누른 포인터 종류. 마우스면 선택 핸들을 숨긴다.
  PointerDeviceKind? _lastPointerKind;

  // 포인터를 누르고 있거나 선택을 드래그하는 동안 true. 툴바를 숨겨 끌고 있는
  // 글자를 가리지 않게 한다.
  final _selectionGestureActive = ValueNotifier<bool>(false);

  // 드래그 선택(핸들·선택 모드) 중 포인터가 뷰포트 밖으로 나가면 그쪽으로
  // 스크롤하고, 스크롤될 때마다 마지막 포인터 위치로 선택을 다시 계산한다.
  // 마우스 드래그 선택은 xterm TerminalGestureHandler가 같은 헬퍼로 처리한다.
  late final _selectionAutoScroller = SelectionAutoScroller(
    getScrollController: () => _terminalScrollController,
    onScrolled: _reapplyDragSelection,
  );
  Offset? _lastSelectionDragGlobal;

  void _beginSelectionDrag(bool begin, DragStartDetails details) {
    _selectionDragAnchor = null;
    _handleGrabOffset = _grabOffsetForHandle(begin, details.globalPosition);
    _magnifyHandleDrag = details.kind == PointerDeviceKind.touch;
    _handleDragging = true;
    _terminalController.holdViewport(_selectionDragHold);
    _selectionAutoScroller.begin();
    _syncSelectionGesture();
  }

  void _endSelectionDrag() {
    _selectionAutoScroller.end();
    _terminalController.releaseViewport(_selectionDragHold);
    _selectionDragAnchor = null;
    _lastSelectionDragGlobal = null;
    _handleGrabOffset = Offset.zero;
    _handleDragging = false;
    _magnifyHandleDrag = false;
    _magnifierFocus.value = null;
    _syncSelectionGesture();
  }

  /// 잡은 핸들이 움직이는 선택 끝 글자의 중심 - 잡은 지점.
  Offset _grabOffsetForHandle(bool begin, Offset grabGlobal) {
    final selection = _terminalController.selection;
    final render = _terminalViewKey.currentState?.renderTerminal;
    if (selection == null || render == null) return Offset.zero;
    final cell = render.cellSize;
    // 시작은 첫 글자, 끝은 끝(배타) 바로 앞 글자의 중심.
    final textCenter = begin
        ? render.getOffset(selection.begin) +
              Offset(cell.width / 2, cell.height / 2)
        : render.getOffset(selection.end) +
              Offset(-cell.width / 2, cell.height / 2);
    return render.localToGlobal(textCenter) - grabGlobal;
  }

  void _syncSelectionGesture() {
    _selectionGestureActive.value =
        _activePointers.isNotEmpty ||
        _handleDragging ||
        _selectionModeAnchor != null;
  }

  void _showMagnifierAt(Offset global) {
    final render = _terminalViewKey.currentState?.renderTerminal;
    if (render == null) return;
    _magnifierFocus.value = render.globalToLocal(global);
  }

  void _handleTouchSelectionChanged(bool selecting) {
    _touchSelecting = selecting;
    final start = _pointerDownGlobal;
    if (selecting && start != null) {
      _showMagnifierAt(start);
    } else if (!selecting) {
      _magnifierFocus.value = null;
    }
  }

  void _reapplyDragSelection() {
    final global = _lastSelectionDragGlobal;
    if (global == null) return;
    // 스크롤로 인한 재계산은 선택만 갱신한다. 여기서 자동 스크롤까지 다시
    // 갱신하면 jumpTo → 리스너 → 재계산이 같은 프레임 안에서 되돌아온다.
    if (_selectionMode && _selectionModeAnchor != null) {
      _selectionModePanUpdate(global, fromScroll: true);
    } else if (_selectionDragAnchor != null) {
      _dragSelectionEnd(
        global,
        draggingBegin: _draggingBeginHandle,
        fromScroll: true,
      );
    }
  }

  void _updateSelectionAutoScroll({
    required Offset local,
    required Size viewport,
    required double lineHeight,
  }) {
    _selectionAutoScroller.update(
      localY: local.dy,
      viewportHeight: viewport.height,
      lineHeight: lineHeight,
      edgeExtent: context.isCompact ? 32 : 0,
    );
  }

  /// 선택 모드: codex/claude 같은 TUI는 마우스 리포팅을 켜서 일반 드래그가
  /// 앱으로 전달돼 로컬 선택이 안 된다. 이 모드를 켜면 터미널 위에 드래그를
  /// 가로채는 레이어를 올려, 마우스 모드와 무관하게 로컬로 텍스트를 선택한다.
  bool _selectionMode = false;
  CellOffset? _selectionModeAnchor;

  void _enableSelectionMode() {
    _inputFocusNode.unfocus();
    if (_selectionMode) return;
    setState(() {
      _selectionMode = true;
      _selectionModeAnchor = null;
    });
  }

  void _disableSelectionMode({bool clearSelection = false}) {
    if (!_selectionMode && !clearSelection) return;
    setState(() {
      _selectionMode = false;
      _selectionModeAnchor = null;
      if (clearSelection) _terminalController.clearSelection();
    });
  }

  void _selectionModePanStart(DragStartDetails details) {
    final render = _terminalViewKey.currentState?.renderTerminal;
    if (render == null) return;
    final globalPos = details.globalPosition;
    final local = render.globalToLocal(globalPos);
    _selectionModeAnchor = render.getCellOffset(local);
    _lastSelectionDragGlobal = globalPos;
    _magnifyHandleDrag = details.kind == PointerDeviceKind.touch;
    _terminalController.holdViewport(_selectionDragHold);
    _selectionAutoScroller.begin();
    render.selectCharacters(local);
    if (_magnifyHandleDrag) _magnifierFocus.value = local;
    _syncSelectionGesture();
  }

  void _selectionModePanUpdate(Offset globalPos, {bool fromScroll = false}) {
    final render = _terminalViewKey.currentState?.renderTerminal;
    final anchor = _selectionModeAnchor;
    if (render == null || anchor == null) return;
    _lastSelectionDragGlobal = globalPos;
    final current = render.globalToLocal(globalPos);
    render.selectCharactersFromCell(anchor, current);
    if (fromScroll) return;
    if (_magnifyHandleDrag) _magnifierFocus.value = current;
    _updateSelectionAutoScroll(
      local: current,
      viewport: render.size,
      lineHeight: render.lineHeight,
    );
  }

  void _selectionModePanEnd() {
    _selectionAutoScroller.end();
    _terminalController.releaseViewport(_selectionDragHold);
    _lastSelectionDragGlobal = null;
    _magnifyHandleDrag = false;
    _magnifierFocus.value = null;
    _selectionModeAnchor = null;
    _syncSelectionGesture();
    if (!_selectionMode) return;
    _disableSelectionMode();
  }

  /// 화면 텍스트 스냅샷을 시트로 띄워 표준 [SelectableText]로 선택·복사한다.
  /// codex 같은 라이브 TUI는 화면을 계속 다시 그려 인라인 선택이 불안정하므로,
  /// 제스처와 무관한 정적 스냅샷에서 안정적으로 복사할 수 있게 한다.
  void _openCopySheet() {
    final text = widget.session.engine.terminal.buffer.getText().trimRight();
    final settings = widget.session.terminalPreferences.applyTo(
      ref.read(appSettingsProvider),
    );
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VibeColors.surface,
      showDragHandle: true,
      builder: (ctx) => _CopySheet(
        text: text.isEmpty ? '(빈 화면)' : text,
        fontFamily: settings.terminalFontFamily,
        fontFallback: settings.fontFallback,
      ),
    );
  }

  /// 핸들 드래그: 반대쪽 끝을 anchor로 고정하고 드래그 지점까지 문자 단위 선택.
  void _dragSelectionEnd(
    Offset globalPos, {
    required bool draggingBegin,
    bool fromScroll = false,
  }) {
    final selection = _terminalController.selection;
    final render = _terminalViewKey.currentState?.renderTerminal;
    if (selection == null || render == null) return;

    final cell = render.cellSize;
    // 고정 anchor는 반대쪽 끝에 포함된 글자다. end는 배타 경계이므로 시작
    // 핸들을 움직일 때는 그 바로 앞 글자를 고정해야 끝이 한 칸 늘어나지 않는다.
    // 제스처 첫 업데이트에서만 캡처하고 이후에는 그대로 재사용한다.
    _selectionDragAnchor ??= render.getCellOffset(
      render.getOffset(draggingBegin ? selection.end : selection.begin) +
          Offset(
            draggingBegin ? -cell.width / 2 : cell.width / 2,
            cell.height / 2,
          ),
    );
    _draggingBeginHandle = draggingBegin;
    _lastSelectionDragGlobal = globalPos;
    final anchor = _selectionDragAnchor!;
    final dragLocal = render.globalToLocal(globalPos + _handleGrabOffset);
    // selectCharactersFromCell은 anchor 셀과 드래그 지점을 읽기 순서로 정렬해
    // 고정한 anchor 쪽 끝은 그대로 두고 드래그하는 핸들만 움직인다.
    render.selectCharactersFromCell(anchor, dragLocal);
    if (fromScroll) return;
    if (_magnifyHandleDrag) _magnifierFocus.value = dragLocal;
    _updateSelectionAutoScroll(
      local: dragLocal,
      viewport: render.size,
      lineHeight: render.lineHeight,
    );
  }

  /// 선택 핸들 위에서 받은 휠/트랙패드 스크롤을 아래 터미널에 그대로 전달한다.
  /// 핸들은 터미널 위 Stack 형제라 히트 테스트가 핸들에서 멈추므로, 터미널
  /// 서브트리를 다시 히트 테스트해 같은 이벤트를 보낸다. 스크롤백(일반 셸)과
  /// 앱으로 보내는 휠(TUI) 모두 터미널 자체 경로가 처리한다.
  void _forwardPointerSignalToTerminal(PointerSignalEvent event) {
    final box = _terminalViewKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final result = BoxHitTestResult();
    final hit = result.addWithPaintTransform(
      transform: box.getTransformTo(null),
      position: event.position,
      hitTest: (result, position) => box.hitTest(result, position: position),
    );
    if (!hit) return;
    for (final entry in result.path) {
      entry.target.handleEvent(event.transformed(entry.transform), entry);
    }
  }

  void _selectAll() {
    final buffer = widget.session.engine.terminal.buffer;
    final lastLine = buffer.height - 1;
    final lastCol = buffer.viewWidth - 1;
    if (lastLine < 0 || lastCol < 0) return;
    _terminalController.setSelection(
      buffer.createAnchor(0, 0),
      buffer.createAnchor(lastCol, lastLine),
      mode: SelectionMode.line,
    );
    _scrollTerminalToBottomOnInput();
  }

  SelectionGeometry? _selectionGeometry() {
    final selection = _terminalController.selection;
    if (selection == null) return null;
    final grid = _terminalCellGrid();
    if (grid == null) return null;
    return SelectionGeometry(
      begin: grid.localOf(selection.begin),
      end: grid.localOf(selection.end),
      cellSize: grid.cellSize,
    );
  }

  // 하드웨어 키 채널과 IME 텍스트 채널이 같은 물리 키를 둘 다 전달할 때, 한 번만
  // 보내려고 최근 전송 텍스트를 기억해 두는 창(cross-channel echo 창).
  //
  // 이 창이 너무 길면(과거엔 2초) IME로만 확정된 글자('a')가 남긴 잔여가, 잠시 뒤
  // 같은 글자를 **일부러 다시 친** 하드웨어 입력까지 "중복"으로 오판해 드롭한다.
  // 실제 에코는 하드웨어 폴백 지연(120ms) 안에 도착하므로, 같은 keypress의 에코는
  // 확실히 잡되 사용자의 빠른 반복 입력('dd', 'aa' 등)은 살리도록 짧게 잡는다.
  // (증상: 빠르게 치면 몇몇 글자 누락, 천천히 치면 정상 — 이슈 #2)
  static const _hardwareTextDedupWindow = Duration(milliseconds: 200);
  // setEditingState(clear)가 플랫폼 모델에 닿기까지 기다려 줄 최대 시간.
  static const _unlandedClearWindow = Duration(milliseconds: 500);
  // 하드웨어 키 폴백 대기. IME 채널이 살아 있으면 같은 키의 텍스트가 이 전에
  // 도착해 폴백은 발동하지 않으므로, 이 값은 타이핑 지연이 아니라 "IME 조합
  // 갱신을 얼마나 기다려 줄지"다. 예전 24ms는 세션 수십 개로 프레임이 밀리면
  // 조합 갱신보다 먼저 만료돼, IME가 소비한 키의 라틴 자판값('ㅎ'의 'g')이
  // 서버로 새어 나갔다. 그래도 놓치면 [_retractUnconfirmedHardwareText]가
  // 되돌린다.
  static const _hardwareTextFallbackDelay = Duration(milliseconds: 120);
  // 하드웨어 경로로 이미 보냈지만 IME 채널의 확인(같은 문자 에코)을 아직 받지
  // 못한 텍스트를 기억하는 창. 이 안에 비ASCII IME 텍스트가 오면 그 하드웨어
  // 문자는 IME가 소비한 키의 라틴 자판값이었던 것이므로 되돌린다.
  static const _unconfirmedHardwareTextWindow = Duration(seconds: 1);
  static const _imeIdleCommitDelay = Duration(milliseconds: 450);
  // Android 엔진은 IME의 Enter(편집기 동작·키)를 바로 전달하지만, 같은 일괄
  // 편집 안의 마지막 조합 갱신은 일괄 편집이 끝날 때 보낸다. 빠르게 치고
  // Enter를 누르면 Enter가 마지막 음절보다 먼저 오므로 이만큼 기다린 뒤 보낸다.
  static const _androidSubmitSettleDelay = Duration(milliseconds: 60);
  // 조합 중에 누른 Enter가 조합을 끝내는 편집을 기다려 줄 상한. 그 편집이 오면
  // 바로 보내므로 상한까지 가는 것은 키보드가 편집을 보내지 않을 때뿐이다.
  static const _androidSubmitLateEditLimit = Duration(milliseconds: 250);
  // 이 안에 편집이 있었으면 "타이핑 중에 누른 Enter"로 본다.
  static const _androidRecentTypingWindow = Duration(milliseconds: 300);
  // 미룬 버퍼 clear가 발동하기 직전에 키가 눌렸다면 그 키의 IME 조합 갱신이
  // 아직 도착하지 않았을 수 있는 창. 하드웨어 폴백(120ms)보다 넉넉히 잡는다.
  static const _deferredClearKeyQuietWindow = Duration(milliseconds: 250);
  static const _selectionCopyDelay = Duration(milliseconds: 120);
  static const _staleImePrefixWindow = Duration(seconds: 5);
  static const _inputTracePath = String.fromEnvironment(
    'VIBE_TERMINAL_INPUT_TRACE',
  );

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _installTextInputChannelTrace();
    _terminalShortcutManager = _TerminalShortcutManager(
      onTerminalKey: (context, event) =>
          _handleTerminalKeyEvent(context, _inputFocusNode, event),
    );
    _inputFocusNode.onKeyEvent = _handleInputFocusKeyEvent;
    _terminalController.addListener(_handleTerminalSelectionChanged);
    widget.session.engine.terminal.addListener(_handleTerminalChanged);
    _inputController.addListener(_handleCommittedTextInput);
    _inputFocusNode.addListener(_handleInputFocusChanged);
    _appLifecycle = AppLifecycleListener(
      onStateChange: _handleAppLifecycleChanged,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _requestFocus());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 분할 덱·작업공간 전환은 보이지 않는 세션을 TickerMode(false)로 살려 둔다.
    // 보이는 동안만 엔진이 출력마다 프레임을 요청하게 알린다.
    widget.session.engine.setViewVisible(
      this,
      TickerMode.valuesOf(context).enabled,
    );
  }

  @override
  void dispose() {
    _recentTextEditTimer?.cancel();
    widget.session.engine.setViewVisible(this, false);
    TerminalNativeIme.instance.dispose(this);
    _composing.dispose();
    _nativeComposing.dispose();
    _imeOverlayRefresh.dispose();
    _pendingEchoExpiryTimer?.cancel();
    _imeIdleCommitTimer?.cancel();
    _imeBufferClearTimer?.cancel();
    _pendingSubmitTimer?.cancel();
    _hardwareKeyQuietTimer?.cancel();
    _cancelPendingHardwareTextInput();
    _selectionCopyTimer?.cancel();
    _terminalLongPressTimer?.cancel();
    _terminalController.removeListener(_handleTerminalSelectionChanged);
    widget.session.engine.terminal.removeListener(_handleTerminalChanged);
    _terminalChangeBridge.dispose();
    _terminalController.dispose();
    _terminalScrollController.dispose();
    _terminalShortcutManager.dispose();
    _selectionAutoScroller.dispose();
    _magnifierFocus.dispose();
    _selectionGestureActive.dispose();
    _appLifecycle.dispose();
    _inputFocusNode.dispose();
    _inputController.dispose();
    _mappedInputActivity.dispose();
    super.dispose();
  }

  void _handleTerminalChanged() {
    final terminal = widget.session.engine.terminal;
    if (!terminal.reportFocusMode) {
      _reportedFocus = false;
    } else if (_inputFocusNode.hasFocus && !_reportedFocus) {
      // DECSET 1004 can arrive after the view took focus during attach.
      scheduleMicrotask(() {
        if (mounted &&
            _inputFocusNode.hasFocus &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed) {
          _reportTerminalFocus(true);
        }
      });
    }
    if (_terminalController.selection != null) _terminalChangeBridge.bump();
    final pendingChanged = _pendingEcho.onScreenChanged(_pendingEchoScreen);
    if (pendingChanged) _schedulePendingEchoExpiry();
    _syncImeOverlayWithTerminal(force: pendingChanged);
  }

  /// 출력으로 커서가 움직였을 때 조합·에코 대기 오버레이와 IME 후보 창 위치를
  /// 따라가게 한다. 둘 다 없으면 아무것도 하지 않아 출력 폭주 시 비용이 없다.
  void _syncImeOverlayWithTerminal({bool force = false}) {
    final composing =
        _composing.value != null || _nativeComposing.value != null;
    if (!force && !composing && !_pendingEcho.hasPending) return;
    _imeOverlayRefresh.bump();
    if (_nativeComposing.value != null) _scheduleNativeImeCaretRectUpdate();
  }

  PendingEchoScreen get _pendingEchoScreen =>
      TerminalPendingEchoScreen(widget.session.engine.terminal);

  /// 원격으로 텍스트를 보낸다. 보내기 직전에 기록해야 동기 에코(로컬 PTY·
  /// 테스트)도 같은 순서로 확인된다.
  void _sendTextToRemote(String text) {
    _pendingEcho.recordSent(text, _pendingEchoScreen);
    widget.session.engine.terminal.textInput(text);
    _pendingEchoUpdated();
  }

  /// 원격으로 터미널 키를 보낸다. 수식키 없는 Backspace만 대기 텍스트를 한 글자
  /// 지우고, 나머지 키는 커서 맥락을 바꾸므로 예측을 멈춘다.
  void _sendKeyToRemote(
    TerminalKey key, {
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
  }) {
    if (key == TerminalKey.backspace && !ctrl && !alt) {
      _pendingEcho.recordBackspace();
    } else {
      _pendingEcho.recordUntrackedSend();
    }
    widget.session.engine.terminal.keyInput(
      key,
      ctrl: ctrl,
      alt: alt,
      shift: shift,
    );
    _pendingEchoUpdated();
  }

  /// 붙여넣기·매핑 키처럼 위치를 예측할 수 없는 입력을 보내기 전에 호출한다.
  void _beforeUntrackedRemoteInput() {
    _pendingEcho.recordUntrackedSend();
    _pendingEchoUpdated();
  }

  void _pendingEchoUpdated() {
    // dispose 중 포커스 해제 알림이 늦게 와도 해제된 notifier를 건드리지 않는다.
    if (!mounted) return;
    _imeOverlayRefresh.bump();
    _schedulePendingEchoExpiry();
  }

  void _schedulePendingEchoExpiry() {
    _pendingEchoExpiryTimer?.cancel();
    _pendingEchoExpiryTimer = null;
    final wait = _pendingEcho.timeUntilExpiry;
    if (wait == null) return;
    _pendingEchoExpiryTimer = Timer(wait, () {
      _pendingEchoExpiryTimer = null;
      if (!mounted) return;
      if (_pendingEcho.expire()) _imeOverlayRefresh.bump();
      _schedulePendingEchoExpiry();
    });
  }

  /// 후보 창 위치는 터미널이 새 출력으로 레이아웃(스크롤 보정)을 마친 뒤에
  /// 계산해야 한다. 같은 프레임의 여러 출력은 한 번으로 합친다.
  void _scheduleNativeImeCaretRectUpdate() {
    if (_nativeImeCaretUpdateScheduled) return;
    _nativeImeCaretUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _nativeImeCaretUpdateScheduled = false;
      if (mounted) _updateNativeImeCaretRect();
    });
  }

  void _handleTerminalSelectionChanged() {
    if (mounted && context.isCompact && _terminalController.selection != null) {
      _terminalController.holdViewport(_selectionPresenceHold);
    } else {
      _terminalController.releaseViewport(_selectionPresenceHold);
    }
    if (!widget.session.terminalPreferences
        .applyTo(ref.read(appSettingsProvider))
        .copyOnSelection) {
      return;
    }
    final selection = _terminalController.selection;
    if (selection == null) {
      _selectionCopyTimer?.cancel();
      _selectionCopyTimer = null;
      return;
    }

    _selectionCopyTimer?.cancel();
    _selectionCopyTimer = Timer(
      _selectionCopyDelay,
      () => unawaited(_copySelectionToClipboard()),
    );
  }

  String? _selectedText() {
    final selection = _terminalController.selection;
    if (selection == null) return null;
    // TUI 화면을 이어붙인 드래그 선택은 화면 밖까지 이어지므로 버퍼가 아니라
    // 이어붙인 텍스트를 쓴다.
    final text =
        _terminalController.selectionTextOverride ??
        widget.session.engine.terminal.buffer.getText(selection);
    if (text.trim().isEmpty) return null;
    return text;
  }

  Future<bool> _copySelectionToClipboard() async {
    final text = _selectedText();
    if (text == null) return false;
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  }

  /// 툴바 복사. 모바일에서는 복사를 끝으로 선택을 닫고 결과를 알린다.
  /// 선택이 남아 있으면 뷰포트도 계속 잡혀 있어 새 출력을 따라가지 않는다.
  Future<void> _copySelectionFromToolbar() async {
    final copied = await _copySelectionToClipboard();
    if (!mounted || !context.isCompact) return;
    _terminalController.clearSelection();
    if (copied) _showTerminalSnack('복사했습니다');
  }

  /// 이미지 업로드 경로를 터미널에 입력하고, 텍스트 붙여넣기와 동일하게 후처리한다.
  void _sendImagePathToTerminal(String text) {
    _flushTextInputBuffer();
    _beforeUntrackedRemoteInput();
    widget.session.engine.terminal.textInput(text);
    _terminalController.clearSelection();
    _requestFocus();
    _scrollTerminalToBottomOnInput();
  }

  void _showTerminalSnack(String message) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleContentInserted(KeyboardInsertedContent content) {
    final image = keyboardContentToImage(content);
    if (image == null) return;
    unawaited(
      handleImagePaste(
        context: context,
        ref: ref,
        session: widget.session,
        image: image,
        sendText: _sendImagePathToTerminal,
        showSnack: _showTerminalSnack,
      ),
    );
  }

  Future<bool> _pasteClipboardText(
    BuildContext context, {
    bool Function()? canPaste,
  }) async {
    if (canPaste?.call() == false) return false;
    // 클립보드에 이미지가 있으면 텍스트 대신 업로드 흐름으로 전환한다.
    ClipboardImage? image;
    try {
      image = await readClipboardImage();
    } catch (_) {
      image = null;
    }
    if (!mounted || !context.mounted || canPaste?.call() == false) return false;
    if (image != null) {
      await handleImagePaste(
        context: context,
        ref: ref,
        session: widget.session,
        image: image,
        sendText: (text) {
          if (canPaste?.call() != false) _sendImagePathToTerminal(text);
        },
        showSnack: _showTerminalSnack,
      );
      return true;
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || !context.mounted || canPaste?.call() == false) return false;
    final text = data?.text;
    if (text == null || text.isEmpty) return false;
    final settings = widget.session.terminalPreferences.applyTo(
      ref.read(appSettingsProvider),
    );
    if (settings.confirmMultilinePaste && _isMultilineText(text)) {
      final confirmed = await _confirmMultilinePaste(context, text);
      if (!confirmed || canPaste?.call() == false) return false;
    }

    _flushTextInputBuffer();
    _beforeUntrackedRemoteInput();
    widget.session.engine.terminal.paste(text);
    _terminalController.clearSelection();
    _requestFocus();
    _scrollTerminalToBottomOnInput();
    return true;
  }

  bool _isMultilineText(String text) {
    return text.contains('\n') || text.contains('\r');
  }

  Future<void> _restartLocalDaemonAndRetry() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('로컬 daemon 재시작'),
        content: const Text(
          '응답하지 않는 daemon을 강제로 종료하고 새로 시작합니다. '
          '그 daemon에서 실행 중이던 로컬 셸(WSL·PowerShell 등)은 모두 종료됩니다. 계속할까요?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('재시작'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(sessionManagerProvider.notifier).restartLocalDaemon();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('daemon 재시작 실패: $error')));
      return;
    }
    if (!mounted) return;
    widget.onRetry?.call();
  }

  Future<bool> _confirmMultilinePaste(BuildContext context, String text) async {
    final lineCount = text.split(RegExp(r'\r\n|\r|\n')).length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('여러 줄 붙여넣기'),
        content: Text('$lineCount줄 텍스트를 터미널에 붙여넣습니다. 계속할까요?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('붙여넣기'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  /// 스크롤백을 위로 올려 과거 출력을 보던 중 키를 입력하면, 현재
  /// 프롬프트(맨 아래)로 자동 복귀시킨다. 입력 결과가 반영되며 스크롤
  /// 범위가 바뀌므로 다음 프레임에 맨 아래로 점프한다.
  void _scrollTerminalToBottomOnInput() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_terminalScrollController.hasClients) return;
      final position = _terminalScrollController.position;
      if (position.pixels < position.maxScrollExtent) {
        _terminalScrollController.jumpTo(position.maxScrollExtent);
      }
    });
  }

  /// xterm와 동일한 방식('mmmmmmmmmm' 측정)으로 단일 셀 크기를 계산한다.
  /// composing 오버레이를 터미널 커서 셀에 맞춰 배치하는 데 쓴다.
  Size _terminalCellSize(AppSettings settings, double fontSize) {
    final key = Object.hash(
      fontSize,
      settings.terminalLineHeight,
      settings.terminalFontFamily,
      Object.hashAll(settings.fontFallback),
    );
    final cached = _cellSizeCache;
    if (cached != null && _cellSizeCacheKey == key) return cached;
    const probe = 'mmmmmmmmmm';
    final painter = TextPainter(
      text: TextSpan(
        text: probe,
        style: TextStyle(
          fontSize: fontSize,
          height: settings.terminalLineHeight,
          fontFamily: settings.terminalFontFamily,
          fontFamilyFallback: settings.fontFallback,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: TextScaler.noScaling,
    )..layout();
    final size = Size(painter.maxIntrinsicWidth / probe.length, painter.height);
    painter.dispose();
    _cellSizeCache = size;
    _cellSizeCacheKey = key;
    return size;
  }

  /// 조합 중인 한글을 터미널 커서 위치에 밑줄과 함께 표시한다(전송 전 로컬 echo).
  ///
  /// 터미널(앞 형제)의 레이아웃이 끝난 뒤 위치를 계산하도록 LayoutBuilder 안에서
  /// 빌드한다. 조합 갱신·출력(커서 이동)·스크롤 때만 이 오버레이만 다시 그린다.
  Widget _buildComposingOverlay(AppSettings settings, double fontSize) {
    return Positioned.fill(
      child: IgnorePointer(
        child: LayoutBuilder(
          builder: (context, _) => ListenableBuilder(
            listenable: _imeOverlayListenable,
            builder: (context, _) => _composingOverlayFor(
              _nativeComposing.value ?? _composing.value,
              settings,
              fontSize,
            ),
          ),
        ),
      ),
    );
  }

  void _handleInputFocusChanged() {
    _reportTerminalFocus(_inputFocusNode.hasFocus);
    if (_inputFocusNode.hasFocus) {
      TerminalNativeIme.instance.attach(this, orderedText: true);
      _updateNativeImeCaretRect();
    } else {
      _lastMarkedHangul = null;
      _finishedHangulContext = null;
      _cancelPendingHardwareTextInput();
      _nativeComposing.value = null;
      TerminalNativeIme.instance.detach(this);
      // 세션 전환·대화상자 등으로 입력 소유권을 잃으면 예측을 남기지 않는다.
      _pendingEcho.reset();
      _pendingEchoUpdated();
    }
  }

  /// 데스크톱은 창이 비활성화되면 Flutter가 포커스를 거뒀다가 돌려주므로 포커스
  /// 변경만으로 충분하다. 모바일은 앱을 떠났다 돌아와도 포커스가 그대로라
  /// 수명주기로 알린다.
  void _handleAppLifecycleChanged(AppLifecycleState state) {
    _reportTerminalFocus(
      state == AppLifecycleState.resumed && _inputFocusNode.hasFocus,
    );
  }

  /// 원격 프로그램이 포커스 보고(DECSET 1004)를 켰다면 focus-in/out을 보낸다.
  /// 작업 이어가기(tmux)는 여러 기기가 붙은 창을 마지막 입력 기기 크기에 맞추는데,
  /// 화면을 다시 보는 순간의 focus-in으로 이 기기가 창 크기를 되찾는다.
  void _reportTerminalFocus(bool focused) {
    final terminal = widget.session.engine.terminal;
    if (!terminal.reportFocusMode) {
      _reportedFocus = false;
      return;
    }
    if (_reportedFocus == focused) return;
    _reportedFocus = focused;
    terminal.focusInput(focused);
  }

  @override
  void handleNativeImeCommit(String text) {
    if (!mounted) return;
    _traceInput('nativeIme commit "$text"');
    // WM_IME_CHAR는 앞선 조합 알림 없이 확정만 전달할 수도 있다.
    if (text.runes.any(_isHangulSyllableOrJamo)) _nativeHangulRevision++;
    _retractUnconfirmedHardwareText(text);
    if (_terminalController.selection != null) {
      _terminalController.clearSelection();
    }
    _sendTextToRemote(_applyStickyCtrl(text));
    _prefixBeforeNativeCommit = _sentTextInputPrefix.length;
    _scrollTerminalToBottomOnInput();
  }

  @override
  void handleNativeImeComposing(String text) {
    if (!mounted || !_inputFocusNode.hasFocus) return;
    _traceInput('nativeIme composing "$text"');
    final normalized = text.isEmpty ? null : text;
    if (normalized != null) {
      if (_isHangulSyllableOrJamo(normalized.runes.first)) {
        _nativeHangulRevision++;
      }
      _retractUnconfirmedHardwareText(normalized);
      _updateNativeImeCaretRect();
    }
    if (_nativeComposing.value != normalized) {
      _nativeComposing.value = normalized;
    }
  }

  /// IME 후보 창(한자 변환 등)을 조합 오버레이가 그려지는 셀에 붙인다.
  void _updateNativeImeCaretRect() {
    final grid = _terminalCellGrid();
    if (grid == null) return;
    final origin = grid.globalOf(_composingCell());
    final cell = grid.cellSize;
    final ratio = View.of(context).devicePixelRatio;
    TerminalNativeIme.instance.setCaretRect(
      Rect.fromLTWH(
        origin.dx * ratio,
        origin.dy * ratio,
        cell.width * ratio,
        cell.height * ratio,
      ),
    );
  }

  /// 조합 텍스트가 시작될 터미널 셀(절대 행 기준). 에코 대기 텍스트가 보이면
  /// 그 바로 뒤, 아니면 원격 커서다.
  CellOffset _composingCell({bool? pendingVisible}) {
    final buffer = widget.session.engine.terminal.buffer;
    final showPending =
        pendingVisible ??
        _pendingEcho.shouldDisplay(_pendingEchoScreen, composing: true);
    if (!showPending) return CellOffset(buffer.cursorX, buffer.absoluteCursorY);
    return CellOffset(
      _pendingEcho.anchorCol + _pendingEcho.pendingCells,
      buffer.absoluteCursorY,
    );
  }

  /// xterm 렌더러의 실제 셀 크기·스크롤 오프셋으로 셀 좌표를 변환한다. 선택
  /// 영역 오버레이와 IME 오버레이·후보 창이 같은 변환을 쓴다. 렌더러는
  /// TerminalView 패딩 안에 있고 오버레이는 바깥 뷰를 채우므로, 렌더러 좌표를
  /// 전역을 거쳐 뷰 좌표로 바꾼다. 렌더러가 아직 레이아웃되지 않았으면 null.
  _TerminalCellGrid? _terminalCellGrid() {
    final render = _terminalViewKey.currentState?.renderTerminal;
    final box = _terminalViewKey.currentContext?.findRenderObject();
    if (render == null ||
        !render.attached ||
        !render.hasSize ||
        box is! RenderBox ||
        !box.attached) {
      return null;
    }
    return _TerminalCellGrid(
      cellSize: render.cellSize,
      globalOf: (cell) => render.localToGlobal(render.getOffset(cell)),
      localOf: (cell) =>
          box.globalToLocal(render.localToGlobal(render.getOffset(cell))),
    );
  }

  Widget _composingOverlayFor(
    String? composing,
    AppSettings settings,
    double fontSize,
  ) {
    final showPending = _pendingEcho.shouldDisplay(
      _pendingEchoScreen,
      composing: composing != null,
    );
    if (composing == null && !showPending) return const SizedBox.shrink();
    final buffer = widget.session.engine.terminal.buffer;
    final grid = _terminalCellGrid();
    final Size cell;
    final Offset Function(CellOffset) originOf;
    if (grid != null) {
      cell = grid.cellSize;
      originOf = grid.localOf;
    } else {
      // 첫 레이아웃 전: TerminalView padding(14, 10)과 측정 셀 크기로 근사한다.
      cell = _terminalCellSize(settings, fontSize);
      originOf = (c) => Offset(
        14 + c.x * cell.width,
        10 + (c.y - buffer.scrollBack) * cell.height,
      );
    }
    final theme = settings.resolvedTerminalTheme;
    TextStyle style(Color color) => TextStyle(
      color: color,
      fontSize: fontSize,
      height: settings.terminalLineHeight,
      fontFamily: settings.terminalFontFamily,
      fontFamilyFallback: settings.fontFallback,
    );
    Widget at(CellOffset c, Key key, Widget child) {
      final origin = originOf(c);
      return Positioned(
        key: key,
        left: origin.dx,
        top: origin.dy,
        child: child,
      );
    }

    return Stack(
      clipBehavior: Clip.none,
      children: [
        // 에코를 기다리는 확정 텍스트: 실제 에코가 나타날 칸에 흐리게 그린다.
        if (showPending)
          at(
            CellOffset(_pendingEcho.anchorCol, buffer.absoluteCursorY),
            const ValueKey('pending-echo-overlay'),
            TerminalImeCells(
              text: _pendingEcho.pendingText,
              cellSize: cell,
              background: theme.background,
              underline: BorderSide(
                color: theme.foreground.withAlpha(0x55),
                width: 1,
              ),
              style: style(theme.foreground.withAlpha(0xB0)),
            ),
          ),
        if (composing != null)
          at(
            _composingCell(pendingVisible: showPending),
            const ValueKey('composing-overlay'),
            TerminalImeCells(
              text: composing,
              cellSize: cell,
              background: theme.background,
              underline: const BorderSide(color: VibeColors.accent, width: 2),
              style: style(theme.foreground),
            ),
          ),
      ],
    );
  }

  /// 활성 포인터가 정확히 2개일 때만 핀치 기준을 잡고, 그 외에는 비활성화한다.
  /// 손가락 수가 바뀔 때마다 호출해 3→2 복귀 시 점프를 막는다.
  void _syncPinchBase() {
    if (_activePointers.length == 2) {
      _pinchBaseDistance = _currentPointerDistance();
      _pinchBaseFontSize = ref
          .read(terminalZoomProvider.notifier)
          .fontSizeFor(widget.session.id);
    } else {
      _pinchBaseDistance = 0;
    }
  }

  bool _handleConfiguredDoubleTap(TapDownDetails details) {
    if (_touchControlEnabled) return true;
    final binding = ref
        .read(appSettingsProvider)
        .inputBindings
        .forTrigger(
          details.kind == PointerDeviceKind.mouse
              ? TerminalInputTrigger.mouseDoubleClick
              : TerminalInputTrigger.touchDoubleTap,
        );
    if (binding.action == TerminalInputAction.defaultBehavior) return false;
    _performInputBinding(binding);
    return true;
  }

  bool get _mappedInputAllowed {
    if (!mounted ||
        _guiEnabled ||
        !_isCurrentRoute ||
        widget.session.status != SessionStatus.connected) {
      return false;
    }
    final active = ref.read(activeSessionIdProvider);
    return active == null || active == widget.session.id;
  }

  void _performInputBinding(TerminalInputBinding binding) {
    if (!_mappedInputAllowed) return;
    switch (binding.action) {
      case TerminalInputAction.none || TerminalInputAction.defaultBehavior:
        return;
      case TerminalInputAction.copy:
        unawaited(_copySelectionFromToolbar());
        return;
      case TerminalInputAction.paste:
        _mappedInputActivity.value++;
        unawaited(
          _pasteClipboardText(context, canPaste: () => _mappedInputAllowed),
        );
        return;
      case TerminalInputAction.keyboard:
        if (_inputFocusNode.hasFocus) {
          _inputFocusNode.unfocus();
          unawaited(
            SystemChannels.textInput.invokeMethod<void>('TextInput.hide'),
          );
        } else {
          _requestFocus(explicitKeyboard: true);
        }
        return;
      default:
        final key = terminalMappedKey(binding.keyBinding ?? '');
        if (key == null) return;
        _mappedInputActivity.value++;
        _cancelPendingHardwareTextInput();
        if (key.key == TerminalKey.escape ||
            (key.key == TerminalKey.keyC &&
                key.activator.control &&
                !key.activator.alt)) {
          _releaseTextInputBuffer();
        } else {
          _flushTextInputBuffer();
        }
        _disableSelectionMode(clearSelection: true);
        _beforeUntrackedRemoteInput();
        key.send(widget.session.engine.terminal);
        _forgetSentPrefixAfterTerminalKey(
          submitted: key.key == TerminalKey.enter,
        );
        _scrollTerminalToBottomOnInput();
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    // 모바일 입력은 키보드 버튼으로 요청하고 마우스 클릭 포커스는 유지한다.
    if (widget.session.status == SessionStatus.connected &&
        _activePointers.isEmpty &&
        event.kind == PointerDeviceKind.mouse) {
      _requestFocus(explicitKeyboard: true);
    }
    _longPressMenuPending = false;
    _lastPointerKind = event.kind;
    _activePointers[event.pointer] = event.position;
    _syncPinchBase();
    _syncSelectionGesture();
    if (_activePointers.length >= 2) {
      _longPressMenuPending = false;
      _terminalLongPressTimer?.cancel();
      return;
    }
    _pointerDownGlobal = event.position;
    _terminalLongPressTimer?.cancel();
    // 마우스 추적 TUI에 보내는 클릭은 오래 눌러도 로컬 메뉴를 함께 열지 않는다.
    if (_clicksMouseTrackingApp(event)) return;
    _terminalLongPressTimer = Timer(_terminalLongPressDelay, () {
      _longPressMenuPending = true;
    });
  }

  /// xterm `mouseClickInput`이 프로그램으로 보내는 클릭과 같은 조건이다.
  bool _clicksMouseTrackingApp(PointerDownEvent event) =>
      event.kind == PointerDeviceKind.mouse &&
      event.buttons == kPrimaryMouseButton &&
      !HardwareKeyboard.instance.isShiftPressed &&
      _terminalController.selection == null &&
      widget.session.engine.terminal.mouseMode != MouseMode.none;

  void _handlePointerMove(PointerMoveEvent event) {
    if (!_activePointers.containsKey(event.pointer)) return;
    _activePointers[event.pointer] = event.position;
    if (_touchSelecting) _showMagnifierAt(event.position);
    final start = _pointerDownGlobal;
    if (start != null &&
        (event.position - start).distance > _terminalLongPressSlop) {
      // 드래그는 선택 또는 스크롤이다. 손을 떼도 메뉴를 열지 않는다.
      _longPressMenuPending = false;
      _terminalLongPressTimer?.cancel();
    }
    if (_activePointers.length == 2 && _pinchBaseDistance > 0) {
      final scale = _currentPointerDistance() / _pinchBaseDistance;
      ref
          .read(terminalZoomProvider.notifier)
          .setFontSize(
            widget.session.id,
            _pinchBaseFontSize * scale,
            persist: false,
          );
    }
  }

  void _handlePointerUp(PointerEvent event) {
    _terminalLongPressTimer?.cancel();
    final wasPinching = _activePointers.length >= 2;
    _activePointers.remove(event.pointer);
    _syncPinchBase();
    _syncSelectionGesture();
    final menuPosition = _pointerDownGlobal;
    final showMenu = _longPressMenuPending && event is PointerUpEvent;
    _longPressMenuPending = false;
    if (showMenu && _activePointers.isEmpty && menuPosition != null) {
      // xterm의 선택 종료 처리가 끝난 뒤 복사/붙여넣기 메뉴를 표시한다.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_maybeShowTerminalContextMenu(menuPosition));
      });
      WidgetsBinding.instance.scheduleFrame();
    }
    if (wasPinching) {
      unawaited(
        ref
            .read(sessionManagerProvider.notifier)
            .persistOpenSessionsForRestore(),
      );
    }
  }

  /// 모바일 롱프레스에서는 위치와 무관하게 터미널 액션 메뉴를 띄운다.
  /// 데스크톱에서는 빈 셀이나 선택 영역에서만 열어 xterm의 단어 선택을 유지한다.
  Future<void> _maybeShowTerminalContextMenu(Offset globalPos) async {
    if (!mounted) return;
    final render = _terminalViewKey.currentState?.renderTerminal;
    if (render == null) return;

    final cell = render.getCellOffset(render.globalToLocal(globalPos));
    final text = widget.session.engine.terminal.buffer.getText(
      BufferRangeLine(cell, cell),
    );
    // 선택이 있으면 선택 툴바가 복사·전체 선택을 이미 보여 준다. 같은 항목의
    // 메뉴를 한 번 더 띄우면 툴바를 가리고 탭을 한 번 더 요구한다.
    if (_terminalController.selection != null) return;
    final compact = context.isCompact;
    final isBlankCell = text.trim().isEmpty;
    if (!_selectionMode && !isBlankCell && !compact) {
      return;
    }

    final overlay = Overlay.of(context);
    final renderObject = overlay.context.findRenderObject();
    if (renderObject is! RenderBox) return;
    final overlayBox = renderObject;
    final overlayPos = overlayBox.globalToLocal(globalPos);
    final position = RelativeRect.fromSize(
      Rect.fromLTWH(overlayPos.dx, overlayPos.dy, 0, 0),
      overlayBox.size,
    );
    final selected = await showMenu<String>(
      context: context,
      position: position,
      items: [
        const PopupMenuItem(value: 'paste', child: Text('붙여넣기')),
        if (compact)
          PopupMenuItem(
            value: _selectionMode ? 'selectionModeOff' : 'selectionModeOn',
            child: Text(_selectionMode ? '선택 종료' : '선택'),
          ),
        // 화면(스크롤백 포함) 전체 텍스트를 정적 스냅샷 시트로 보고 선택·복사한다.
        // claude/codex처럼 라이브로 재그리는 세션은 인라인 드래그 선택이
        // 불안정하고, 스크롤백으로 밀려난 긴 응답을 마우스 스크롤로 되짚기
        // 어렵다. 데스크톱·모바일 모두에서 안정적인 읽기·복사 경로를 제공한다.
        const PopupMenuItem(value: 'copyScreen', child: Text('화면 복사')),
      ],
    );
    if (!mounted || !context.mounted) return;
    switch (selected) {
      case 'paste':
        await _pasteClipboardText(context);
        break;
      case 'selectionModeOn':
        _enableSelectionMode();
        break;
      case 'selectionModeOff':
        _disableSelectionMode();
        break;
      case 'copyScreen':
        _openCopySheet();
        break;
    }
  }

  double _currentPointerDistance() {
    final points = _activePointers.values.toList(growable: false);
    if (points.length < 2) return 0;
    return (points[0] - points[1]).distance;
  }

  void _requestFocus({bool explicitKeyboard = false}) {
    if (!mounted ||
        _guiEnabled ||
        !_isCurrentRoute ||
        (context.isCompact && !explicitKeyboard)) {
      return;
    }
    final activeId = ref.read(activeSessionIdProvider);
    if ((widget.paneHeaderBuilder != null || activeId != null) &&
        activeId != widget.session.id) {
      return;
    }
    if (mounted && widget.session.status == SessionStatus.connected) {
      _traceInput('requestFocus hasFocus=${_inputFocusNode.hasFocus}');
      _inputFocusNode.requestFocus();
      _editableTextKey.currentState?.requestKeyboard();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            !_guiEnabled &&
            _isCurrentRoute &&
            widget.session.status == SessionStatus.connected &&
            ((widget.paneHeaderBuilder == null &&
                    ref.read(activeSessionIdProvider) == null) ||
                ref.read(activeSessionIdProvider) == widget.session.id)) {
          _traceInput(
            'requestFocus.postFrame hasFocus=${_inputFocusNode.hasFocus}',
          );
          _inputFocusNode.requestFocus();
          _editableTextKey.currentState?.requestKeyboard();
        }
      });
    }
  }

  /// 소프트키보드의 엔터(제출) 처리: 조합 중인 텍스트를 먼저 전송한 뒤
  /// 개행(Enter)을 터미널로 보낸다. onEditingComplete가 포커스를 유지하므로
  /// 키보드를 다시 띄울 필요가 없다(깜빡임 방지).
  void _handleImeSubmit([String _ = '']) {
    if (widget.session.status != SessionStatus.connected) return;
    _submitAfterImeSettles(() {
      _flushPendingHardwareTextInput();
      _flushTextInputBuffer();
      _sendKeyToRemote(TerminalKey.enter);
      _releaseTextInputBuffer();
      if (_defersTextInputBufferClear) {
        _forgetSentPrefixAfterTerminalKey(submitted: true);
      }
      _scrollTerminalToBottomOnInput();
    });
  }

  /// Enter를 보낸다. Android에서 편집 필드에 입력이 남아 있으면
  /// [_androidSubmitSettleDelay] 뒤로 미뤄, Enter보다 늦게 오는 IME의 마지막
  /// 조합 갱신(`안녀`→`안녕`)을 받은 다음 확정한다. 빈 필드의 Enter는 기다릴
  /// 편집이 없으므로 바로 보낸다.
  void _submitAfterImeSettles(VoidCallback submit) {
    _completePendingSubmit();
    final wait = _androidSubmitWait();
    if (wait == null) {
      submit();
      return;
    }
    _traceInput('submit wait ${wait.inMilliseconds}ms for late IME edit');
    _pendingSubmit = submit;
    _pendingSubmitTimer = Timer(wait, () {
      _pendingSubmitTimer = null;
      final pending = _pendingSubmit;
      _pendingSubmit = null;
      if (!mounted || widget.session.status != SessionStatus.connected) return;
      pending?.call();
    });
  }

  /// Android에서 Enter를 보내기 전에 늦은 편집을 기다릴 시간. null이면 바로 보낸다.
  ///
  /// - 방금까지 조합 중이었다면 키보드는 Enter와 함께 조합을 끝내는 편집을
  ///   반드시 보낸다. 그 편집에 마지막 글자가 실려 오는데, 키보드 프로세스와의
  ///   왕복이 밀리면 60ms를 넘긴다(`ls -al⏎` → `ls -a⏎` + 다음 줄의 `l`).
  ///   다음 편집이 오면 곧바로 Enter를 보내므로([_handleCommittedTextInput])
  ///   넉넉히 기다려도 평소 지연은 늘지 않는다.
  /// - 조합하지 않는 키보드·외장 키보드는 글자를 보낼 때마다 필드를 비워
  ///   Enter 시점에 필드가 비어 있다. 그래도 방금 타이핑했거나 폴백을 기다리는
  ///   글자가 있으면 마지막 글자가 아직 오는 중일 수 있어 짧게 기다린다.
  /// - 한참 쉬었다 누른 Enter, 빈 프롬프트의 Enter는 기다리지 않는다.
  Duration? _androidSubmitWait() {
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    final value = _logicalInputValue();
    final typedRecently = _recentTextEditTimer?.isActive ?? false;
    if (typedRecently && _hasActiveComposing(value)) {
      return _androidSubmitLateEditLimit;
    }
    if (value.text.isNotEmpty ||
        typedRecently ||
        _pendingHardwareTextInput.isNotEmpty) {
      return _androidSubmitSettleDelay;
    }
    return null;
  }

  /// 기다리던 Enter를 지금 보낸다. 그 사이 눌린 키가 Enter를 앞지르지 않게 한다.
  void _completePendingSubmit() {
    final pending = _pendingSubmit;
    if (pending == null) return;
    _pendingSubmitTimer?.cancel();
    _pendingSubmitTimer = null;
    _pendingSubmit = null;
    if (widget.session.status == SessionStatus.connected) pending();
  }

  void _prepareReplyOverlayInput() {
    _flushTextInputBuffer();
    _releaseTextInputBuffer();
    _cancelPendingHardwareTextInput();
    _inputFocusNode.unfocus();
  }

  void _handleCommittedTextInput() {
    if (_clearingInput) return;
    _recentTextEditTimer?.cancel();
    _recentTextEditTimer = Timer(_androidRecentTypingWindow, () {});
    _applyCommittedTextInput();
    // Enter가 기다리던 늦은 편집이 방금 반영됐다. 더 기다릴 이유가 없다.
    _completePendingSubmit();
  }

  bool _acceptWindowsEdit(String text, VoidCallback updateEditor) {
    if (!TerminalNativeIme.instance.usesOrderedText(this)) return false;
    // Windows TextHook의 개별 편집이다. 편집기 문맥은 갱신하되, 이미 보낸
    // 문자열과 비교해서 원격 삭제를 만들지 않는다. 실제 삭제는 키로 온다.
    _clearingInput = true;
    try {
      updateEditor();
    } finally {
      _clearingInput = false;
    }
    _imeIdleCommitTimer?.cancel();
    _imeBufferClearTimer?.cancel();
    if (_waitingForOrderedClear &&
        _inputController.text.startsWith(_editorAnchor)) {
      _waitingForOrderedClear = false;
      _prefixBeforeNativeCommit = 0;
    }
    _sentTextInputPrefix = _logicalInputValue().text;
    _prefixBeforeNativeCommit = _prefixBeforeNativeCommit.clamp(
      0,
      _sentTextInputPrefix.length,
    );
    _awaitingEditAfterSubmit = false;
    _lastMarkedHangul = null;
    _finishedHangulContext = null;
    _imeTailStart = null;
    _lastClearedImeText = '';
    _lastClearedImeTextAt = null;
    _unlandedClearText = '';
    _unlandedClearAt = null;
    if (text.isNotEmpty) {
      _sendCommittedText(text);
      _scrollTerminalToBottomOnInput();
    }
    _releaseTextInputBuffer();
    return true;
  }

  void _applyCommittedTextInput() {
    _imeIdleCommitTimer?.cancel();
    _imeBufferClearTimer?.cancel();
    if (_waitingForOrderedClear) {
      final raw = _inputController.text;
      final previousAnchor = _editorAnchor == _imeBufferAnchor
          ? _alternateWindowsAnchor
          : _imeBufferAnchor;
      if (!raw.startsWith(previousAnchor)) {
        // 이전 모델에 들어간 마지막 문자까지 이미 보냈다. 새 모델과
        // diff하면 그 문자들이 Backspace로 되돌려진다.
        _waitingForOrderedClear = false;
        _sentTextInputPrefix = '';
        _prefixBeforeNativeCommit = 0;
        if (raw.startsWith(_editorAnchor)) {
          _unlandedClearText = '';
          _unlandedClearAt = null;
          _lastClearedImeText = '';
          _lastClearedImeTextAt = null;
        }
      }
    }
    final value = _logicalInputValue();
    final text = value.text;
    _traceInput('textCommit candidate ${_describeEditingValue(value)}');
    if (_awaitingEditAfterSubmit && text != _sentTextInputPrefix) {
      _awaitingEditAfterSubmit = false;
      if (!text.startsWith(_sentTextInputPrefix)) {
        // 새 줄을 이전 줄과 diff하면 공통 영문은 빠지고 한글 길이만큼
        // Backspace가 새 줄로 전송된다. 새 문맥은 빈 prefix에서 시작한다.
        _sentTextInputPrefix = '';
        _prefixBeforeNativeCommit = 0;
        _imeTailStart = null;
      }
    }
    final wasFinished = _finishedHangulContext != null;
    final transition = _observeHangulComposition(value);
    if (transition == _HangulTransition.newContext ||
        _restartedHangulComposition(text)) {
      // 빈 값 뒤 이전 문맥이 다시 붙어 올 경우에는 이미 보낸 부분을
      // 한 번만 인정한다. 새 조합으로 바로 넘어갔다면 새로 추적한다.
      _traceInput('textCommit restart Hangul context');
      if (text.isEmpty) _rememberClearedPrefix(_sentTextInputPrefix);
      _sentTextInputPrefix = '';
      _prefixBeforeNativeCommit = 0;
      _lastClearedImeText = '';
      _lastClearedImeTextAt = null;
    }
    _imeTailStart = null;
    if (text.isEmpty) {
      // 데스크톱의 지연 clear와 Android의 문맥 보존에서는 버퍼에 남은
      // 텍스트가 이미 전송됐을 수 있다. 끝까지 지웠다면 서버에서도 지운다.
      // (백스페이스 방식 IME의 중간 '' 상태는 prefix가 비어 있어 영향 없음.)
      if ((_defersTextInputBufferClear ||
              _retainsAndroidImeContext ||
              wasFinished) &&
          _sentTextInputPrefix.isNotEmpty) {
        _sendNewCommittedPrefix('', 0);
      }
      _sentTextInputPrefix = '';
      _prefixBeforeNativeCommit = 0;
      _retainsAndroidImeContext = false;
      _updateComposingText(null);
      // IME가 Backspace 등으로 anchor까지 지웠다면 즉시 복구한다. 빈
      // setEditingState가 다음 조합의 한글 모드를 해제하지 않게 하기 위함이다.
      if (_inputController.value.text.isEmpty) {
        _clearTextInputBuffer();
      }
      return;
    }
    if (_isUnlandedComposingRecommit(value)) {
      _traceInput('textCommit skip composing recommit "$text"');
      _clearTextInputBuffer();
      return;
    }
    _scrollTerminalToBottomOnInput();
    _retractUnconfirmedHardwareText(text);
    _restoreStaleImePrefixIfNeeded(text);
    _restoreUnlandedClearPrefixIfNeeded(text);

    if (TerminalNativeIme.instance.usesOrderedText(this) &&
        !_hasActiveComposing(value)) {
      // 이 모드에서는 러너가 조합 중인 음절을 별도로 표시하고, 편집기로는
      // 확정만 보낸다. 키 대기열에서 꺼낸 순서대로 즉시 원격에 반영한다.
      _updateComposingText(null);
      if (_sendNewCommittedPrefix(text, text.length)) _releaseTextInputBuffer();
      return;
    }

    if (transition == _HangulTransition.finished) {
      // 조합 종료가 확인된 음절은 다음 편집값이나 유휴 타이머를 기다리지 않는다.
      // 편집기는 유지해야 누적 문맥을 쓰는 입력기가 다음 음절을 이어 쓸 수 있다.
      if (defaultTargetPlatform == TargetPlatform.android) {
        _retainsAndroidImeContext = true;
      }
      _commitImeTextWithoutClearing();
      return;
    }

    if (_shouldBufferImeText(value)) {
      final committedEnd = _committedPrefixEndForImeText(value);
      if (committedEnd < text.length) _imeTailStart = committedEnd;
      if (committedEnd > 0) {
        _sendNewCommittedPrefix(text, committedEnd);
      }
      if (_hasActiveComposing(value)) {
        // 일부 Android 키보드는 `안녕?`처럼 문장 부호까지 조합 범위에 넣는다.
        // 부호는 더 조합되지 않으므로 유휴 시간을 기다리지 않고 바로 보낸다.
        // 키보드가 조합을 이어 고치면 prefix 비교가 차이만 다시 맞춘다.
        if (defaultTargetPlatform == TargetPlatform.android &&
            _endsWithAsciiPunctuation(text)) {
          _retainsAndroidImeContext = true;
          _commitImeTextWithoutClearing();
          return;
        }
        // 조합 중인 꼬리(예: Android Gboard의 마지막 음절)는 서버로 보내지
        // 않고 커서 위치에 로컬로 표시한다. 다음 입력에서 확정 prefix로
        // 전송되거나 Enter/다음 키 시 flush된다. (xterm의 onComposing 패턴)
        _updateComposingText(text.substring(committedEnd));
        // 조합한 채로 입력을 멈추면 마지막 음절이 영영 전송되지 않으므로,
        // 일정 시간 변화가 없으면 꼬리까지 확정 전송한다(이슈 #2).
        _scheduleComposingIdleCommit(value);
      } else {
        // composing 없이 음절이 진화하는 IME(예: Windows)는 기존 idle 경로.
        // 이 경우에도 아직 서버로 보내지 않은 꼬리를 보여 줘야
        // 사용자가 idle commit을 기다리는 동안 입력이 누락된 것처럼 보이지 않는다.
        _updateComposingText(text.substring(committedEnd));
        // Android에서는 '/' 등으로 한글이 확정돼도 플랫폼 편집값을
        // 유지한다. 서버 전송과 IME 필드 초기화를 분리해 다음 한글 조합의
        // 문맥을 보존한다. Enter·커서 이동 등 명시적 터미널 키는 기존처럼
        // flush해서 이미 보낸 prefix를 다음 명령에 재사용하지 않는다.
        if (_endsAtImeCommitBoundary(text)) {
          if (defaultTargetPlatform == TargetPlatform.android) {
            _retainsAndroidImeContext = true;
            _commitImeTextWithoutClearing();
          } else {
            _flushTextInputBuffer();
          }
        } else {
          _scheduleImeIdleCommit(value);
        }
      }
      return;
    }

    _updateComposingText(null);
    // 추천을 켠 Android 키보드(Gboard 등)는 영문도 단어 전체를 조합 범위로
    // 들고 있다. 여기서 필드를 비우면 키보드가 단어 전체를 다시 넣어
    // `make`가 `mmamakmake`로 전송된다. 보낸 글자만 기록하고 문맥을 보존한다.
    if (defaultTargetPlatform == TargetPlatform.android &&
        _hasActiveComposing(value)) {
      _retainsAndroidImeContext = true;
    }
    if (_sendNewCommittedPrefix(text, text.length) &&
        !_retainsAndroidImeContext) {
      _releaseTextInputBuffer();
    }
  }

  /// 조합 중인 한글 꼬리를 로컬 표시 상태로 갱신한다. 빈 값은 null로 정규화.
  void _updateComposingText(String? text) {
    final normalized = (text == null || text.isEmpty) ? null : text;
    if (_composing.value == normalized) return;
    _composing.value = normalized;
  }

  bool _shouldBufferImeText(TextEditingValue value) {
    final text = value.text;
    if (!_containsNonAscii(text)) return false;
    if (_hasActiveComposing(value)) return true;
    if (_containsHangulJamo(text)) return true;
    return true;
  }

  int _committedPrefixEndForImeText(TextEditingValue value) {
    final text = value.text;
    if (_hasActiveComposing(value)) {
      return value.composing.start.clamp(0, text.length);
    }

    final firstJamo = _firstHangulJamoIndex(text);
    if (firstJamo >= 0) return firstJamo;

    return _sentTextInputPrefix.length.clamp(0, text.length);
  }

  bool _hasActiveComposing(TextEditingValue value) {
    return value.composing.isValid && !value.composing.isCollapsed;
  }

  /// 입력기가 명시한 조합 종료와 한 음절짜리 새 편집 문맥을 구분한다.
  /// 조합 범위를 생략하는 입력기는 기존 유휴 확정과 변경분 전송을 따른다.
  _HangulTransition _observeHangulComposition(TextEditingValue value) {
    final text = value.text;
    final marked = _lastMarkedHangul;
    final active = _hasActiveComposing(value);
    final endsInHangul =
        text.isNotEmpty &&
        _isHangulSyllableOrJamo(text.codeUnitAt(text.length - 1));
    // 한 음절씩 완료하는 입력기는 다음 조합을 빈 편집 문맥에서 시작한다.
    // 누적 편집값이라면 새 조합 앞에 이미 보낸 부분이 그대로 남는다.
    final freshAfterCommit =
        _finishedHangulContext != null &&
        active &&
        value.composing.start == 0 &&
        value.composing.end == text.length &&
        text.length == 1 &&
        endsInHangul;
    final finished =
        _inputFocusNode.hasFocus &&
        marked != null &&
        !active &&
        endsInHangul &&
        value.selection.isCollapsed &&
        value.selection.extentOffset == text.length &&
        text.length > marked.composing.start &&
        text.startsWith(marked.text.substring(0, marked.composing.start));
    _lastMarkedHangul =
        active && value.composing.end == text.length && endsInHangul
        ? value
        : null;
    if (finished) {
      _finishedHangulContext = text;
      return _HangulTransition.finished;
    }
    if (active || text != _finishedHangulContext) _finishedHangulContext = null;
    return freshAfterCommit
        ? _HangulTransition.newContext
        : _HangulTransition.update;
  }

  /// 데스크톱 IME가 조합 중에 편집 문맥을 통째로 교체한 경우.
  /// '배포ㅎ' → '해' 또는 '배포ㅎ' → '' → '해'에서 '배포'는 이미 확정됐다.
  /// 한 음절의 재조합('하' → '한')과 앞부분을 남기는 실제 삭제는 diff에 맡긴다.
  bool _restartedHangulComposition(String text) {
    final sent = _sentTextInputPrefix;
    if (!_defersTextInputBufferClear ||
        sent.isEmpty ||
        _imeTailStart != sent.length ||
        !_isHangulSyllableOrJamo(sent.codeUnitAt(sent.length - 1))) {
      return false;
    }
    if (text.isEmpty) return true;
    return text.codeUnitAt(0) != sent.codeUnitAt(0) &&
        _isHangulSyllableOrJamo(text.codeUnitAt(0));
  }

  bool _sendNewCommittedPrefix(String text, int committedEnd) {
    final committedText = text.substring(0, committedEnd);
    // 이미 서버로 보낸 prefix와 새 확정 텍스트의 공통 부분을 구한다. 전진 입력은
    // 공통 길이 = 보낸 prefix 길이라 백스페이스 없이 뒤만 추가된다. 한글 백스페이스로
    // 확정 음절이 분해/수정되면(예: '이'→'ㅇ') 공통 부분 이후가 줄어든 만큼
    // 백스페이스를 보내 서버 상태를 맞춘 뒤 새 글자를 보낸다. 이렇게 하지 않으면
    // 갈라진 prefix가 통째로 재전송되어 한글이 중복·깨져 들어간다.
    final common = _commonPrefixLength(_sentTextInputPrefix, committedText);
    final firstDeletable = common < _prefixBeforeNativeCommit
        ? _prefixBeforeNativeCommit
        : common;
    final deleteCount = _sentTextInputPrefix
        .substring(firstDeletable)
        .runes
        .length;
    final nextText = committedText.substring(common);
    if (common < _prefixBeforeNativeCommit) _prefixBeforeNativeCommit = common;
    if (deleteCount == 0 && nextText.isEmpty) {
      // 이전 공백의 제거처럼 원격 입력이 없는 변경도 다음 diff의 기준이다.
      _sentTextInputPrefix = committedText;
      return false;
    }

    if (deleteCount > 0) {
      _traceInput(
        'textCommit backspace x$deleteCount old="$_sentTextInputPrefix" '
        'new="$committedText"',
      );
      for (var i = 0; i < deleteCount; i++) {
        _sendKeyToRemote(TerminalKey.backspace);
      }
    }
    if (nextText.isNotEmpty) {
      _sendCommittedText(nextText);
    }
    _sentTextInputPrefix = committedText;
    return true;
  }

  /// substring에 쓸 UTF-16 오프셋을 돌려준다. 서로 다른 이모지가 같은 상위
  /// 서로게이트로 시작해도 문자 중간에서 잘라 원격에 보내지 않는다.
  int _commonPrefixLength(String a, String b) {
    final max = a.length < b.length ? a.length : b.length;
    var i = 0;
    while (i < max && a.codeUnitAt(i) == b.codeUnitAt(i)) {
      i++;
    }
    if (i > 0 && i < max) {
      final last = a.codeUnitAt(i - 1);
      if (last >= 0xd800 && last <= 0xdbff) return i - 1;
    }
    return i;
  }

  void _sendCommittedText(String text) {
    if (_terminalController.selection != null) {
      _terminalController.clearSelection();
    }
    if (text.isEmpty) return;
    // 보조 키바의 Ctrl sticky가 켜져 있으면 시스템 키보드로 친 첫 문자에도
    // Ctrl을 적용한다(예: Ctrl 토글 후 'c' → Ctrl+C). 적용 후 자동 해제.
    final outgoing = _applyStickyCtrl(text);
    if (!_consumeRecentHardwareText(text)) {
      _traceInput('textCommit send "$outgoing"');
      _sendTextToRemote(outgoing);
      _rememberCommittedText(text);
      _rememberLastCommittedText(text);
    } else {
      _traceInput('textCommit dedupe "$text"');
    }
  }

  /// Ctrl sticky가 활성이면 [text]의 첫 문자를 제어바이트로 변환하고 모디파이어를
  /// 소비한다. a~z는 0x01~0x1A로, 그 외 문자는 그대로 둔다.
  String _applyStickyCtrl(String text) {
    if (text.isEmpty) return text;
    if (!ref.read(ctrlStickyProvider)) return text;
    ref.read(ctrlStickyProvider.notifier).clear();
    final code = text[0].toLowerCase().codeUnitAt(0);
    if (code >= 0x61 && code <= 0x7a) {
      return String.fromCharCode(code - 0x60) + text.substring(1);
    }
    return text;
  }

  void _scheduleImeIdleCommit(TextEditingValue expectedValue) {
    if (!_isIdleCommittableImeText(expectedValue)) return;
    final expectedText = expectedValue.text;
    _imeIdleCommitTimer = Timer(_imeIdleCommitDelay, () {
      if (!mounted || widget.session.status != SessionStatus.connected) return;
      final value = _logicalInputValue();
      if (value.text != expectedText || value.text.isEmpty) return;
      _traceInput('imeIdleCommit "${value.text}"');
      // Windows IME는 조합 중에도 composing 범위를 비워서 보낼 수 있다. 여기서
      // 컨트롤러를 비우면 TSF가 아직 들고 있는 조합을 selection 0에 되밀어 넣어
      // 다음 음절이 앞에 삽입되고 입력 순서가 뒤집힐 수 있다. 서버 전송 상태만
      // 갱신하고 편집값은 공백·Enter 같은 실제 확정 경계까지 유지한다.
      _commitImeTextWithoutClearing();
    });
  }

  /// 조합(composing)이 멈춘 채 일정 시간이 지나면 조합 꼬리까지 확정 전송한다.
  /// 안드로이드 한글처럼 마지막 음절을 계속 조합 상태로 들고 있는 IME에서
  /// "마지막 글자가 바로 안 들어가는" 문제(이슈 #2)를 해결한다. 다음 입력이 오면
  /// _handleCommittedTextInput 진입부에서 타이머가 취소되어 조기 전송을 막는다.
  /// flush 후 같은 음절 조합이 이어지면 _restoreStaleImePrefixIfNeeded가 이미
  /// 보낸 prefix를 복원해 중복 전송을 막는다.
  void _scheduleComposingIdleCommit(TextEditingValue expectedValue) {
    final expectedText = expectedValue.text;
    final expectedComposing = expectedValue.composing;
    _imeIdleCommitTimer = Timer(_imeIdleCommitDelay, () {
      if (!mounted || widget.session.status != SessionStatus.connected) return;
      final value = _logicalInputValue();
      // 값이 그대로 멈춰 있을 때만 확정한다(조합이 더 진행되면 취소됨).
      if (value.text != expectedText ||
          value.composing != expectedComposing ||
          value.text.isEmpty) {
        return;
      }
      _traceInput('composingIdleCommit "${value.text}"');
      _commitImeTextWithoutClearing();
    });
  }

  /// IME 편집값이 유휴 상태가 됐을 때 전체 텍스트를 서버로 보내되 입력 버퍼는
  /// **비우지 않는다**. composing 범위가 활성인 IME와, 조합 중에도 그 범위를
  /// 비워 보내는 Windows IME가 같은 안전한 상태 전이를 사용한다.
  ///
  /// 여기서 컨트롤러를 비우면(= setEditingState empty) 플랫폼 IME는 아직 자기
  /// 조합 상태를 들고 있기 때문에, 비워진 필드에 그 상태를 그대로 다시 밀어
  /// 넣는다. 그 결과 사라지지 않는 자모가 버퍼 끝에 남고, 이후 조합이 그 앞에
  /// 삽입되면서(selection이 0으로 돌아간다) 결국 `ㄴㄴ`, `나나나` 같은 쓰레기
  /// 문자가 터미널로 전송된다. Windows TSF는 setEditingState로 조합이 끊기지
  /// 않아 특히 잘 재현된다.
  ///
  /// 비우지 않으면 [_sendNewCommittedPrefix]의 공통 prefix 비교가 계속 유효해서,
  /// 조합이 이어져도 백스페이스 + 새 글자로 정확히 동기화된다.
  void _commitImeTextWithoutClearing() {
    final text = _logicalInputValue().text;
    if (text.isEmpty) return;
    _imeIdleCommitTimer?.cancel();
    _sendNewCommittedPrefix(text, text.length);
    _updateComposingText(null);
  }

  bool _flushTextInputBuffer() {
    final text = _logicalInputValue().text;
    if (text.isEmpty) return false;
    _imeIdleCommitTimer?.cancel();
    _sendNewCommittedPrefix(text, text.length);
    _rememberLastClearedImeText(text);
    _releaseTextInputBuffer();
    return true;
  }

  /// Windows에서는 편집 버퍼 비우기(setEditingState)를 입력이 멈춘 뒤로 미룬다.
  ///
  /// Windows 엔진은 WM_KEYDOWN/WM_CHAR를 키마다 Dart 응답을 기다리는 큐에 넣지만
  /// WM_IME_COMPOSITION(조합 갱신)은 큐를 거치지 않고 즉시 플랫폼 텍스트 모델에
  /// 반영한다. 빠르게 치면 우리가 공백 등 경계에서 보낸 clear가 플랫폼에 닿기
  /// 전에 다음 음절 조합이 이미 시작돼 있고, 그 상태에서 clear가 적용되면 엔진
  /// 모델이 composing 플래그를 잃어 다음 조합 갱신을 커서 위치에 한 번 더
  /// 삽입한다(`하하`, `한하하`). 그 어긋난 편집값을 prefix diff가 그대로 반영해
  /// 백스페이스와 재전송이 서버로 나가 한글이 깨진다.
  ///
  /// 그래서 Windows는 서버 전송(shadow 갱신)만 즉시 하고, 실제 clear는
  /// [_scheduleDeferredBufferClear]로 미룬다. 입력이 이어지는 동안 플랫폼
  /// 버퍼를 건드리지 않으므로 조합 상태가 깨질 틈이 없다. 모바일 IME는 기존
  /// 동작(즉시 clear)을 유지한다.
  ///
  /// Linux(GTK/ibus)도 같은 공용 C++ TextInputModel을 쓴다. 키 이벤트는 Dart가
  /// 먼저 받고 그 뒤 IM 컨텍스트(ibus, 비동기)로 넘어가며, preedit 갱신은 플랫폼
  /// 모델에 즉시 반영되는 반면 우리 clear(setEditingState)는 채널을 거쳐 늦게
  /// 닿는다. 빠르게 치면 다음 음절의 preedit-start 뒤에 clear가 덮어써져 모델이
  /// composing 플래그를 잃고, 이후 갱신이 anchor 자리를 치환해 `한하한`처럼
  /// 자모 찌꺼기가 남는다(test/ui/session_terminal_view_linux_ime_sim_test.dart).
  /// 그래서 Linux도 clear를 입력이 멈춘 뒤로 미룬다.
  bool get _defersTextInputBufferClear =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  /// 버퍼 내용이 전부 서버로 전송돼 미룬 clear만 남은 상태인지.
  bool get _textInputBufferReleased => _imeBufferClearTimer?.isActive ?? false;

  /// 현재 버퍼를 "다 썼다"고 표시한다. 즉시 비우거나(기본), Windows에서는 미룬다.
  void _releaseTextInputBuffer() {
    if (!_defersTextInputBufferClear) {
      _clearTextInputBuffer();
      return;
    }
    _updateComposingText(null);
    _scheduleDeferredBufferClear();
  }

  /// 편집값이 [_imeIdleCommitDelay] 동안 그대로이고 조합 범위가 없을 때만
  /// 버퍼를 비운다. 그 사이 새 입력이 오면 [_handleCommittedTextInput]가
  /// 타이머를 취소하고, 남은 텍스트는 이미 보낸 prefix로서 diff 기준이 된다.
  void _scheduleDeferredBufferClear() {
    _imeBufferClearTimer?.cancel();
    final expected = _logicalInputValue();
    if (expected.text.isEmpty) {
      _clearTextInputBuffer();
      return;
    }
    _imeBufferClearTimer = Timer(_imeIdleCommitDelay, () {
      if (!mounted) return;
      final value = _logicalInputValue();
      if (value.text != expected.text || _hasActiveComposing(value)) return;
      // 편집값은 멈췄지만 방금 키가 눌렸다면 그 키의 조합 갱신이 IME에서
      // 아직 오는 중일 수 있다(키 이벤트는 IME보다 먼저 Dart에 닿는다). 지금
      // clear를 보내면 플랫폼 모델의 새 preedit 위로 덮어써져 찌꺼기가
      // 생기므로, 키 입력이 잠잠해질 때까지 다시 미룬다.
      if (_hardwareKeyQuietTimer?.isActive ?? false) {
        _traceInput('deferredClear postponed after recent key');
        _scheduleDeferredBufferClear();
        return;
      }
      _traceInput('deferredClear "${value.text}"');
      _clearTextInputBuffer();
    });
  }

  void _rememberClearedPrefix(String text, {bool wasComposing = false}) {
    _unlandedClearText = text;
    _unlandedClearAt = DateTime.now();
    _unlandedClearWasComposing = wasComposing;
    _unlandedClearKeyDownCount = _keyDownCount;
  }

  void _clearTextInputBuffer() {
    final ordered = TerminalNativeIme.instance.usesOrderedText(this);
    // 이전 clear가 적용되기 전에 두 번 바꾸면 같은 anchor를 재사용하게 된다.
    if (ordered && _waitingForOrderedClear) return;
    final clearedValue = _logicalInputValue();
    final cleared = clearedValue.text;
    if (cleared.isNotEmpty) {
      _rememberClearedPrefix(
        cleared,
        wasComposing: _hasActiveComposing(clearedValue),
      );
    }
    _waitingForOrderedClear = ordered;
    _editorAnchor = ordered && _editorAnchor == _imeBufferAnchor
        ? _alternateWindowsAnchor
        : _imeBufferAnchor;
    _clearingInput = true;
    _inputController.value = _emptyImeEditingValue.copyWith(
      text: _editorAnchor,
    );
    _awaitingEditAfterSubmit = false;
    if (!ordered) {
      _sentTextInputPrefix = '';
      _prefixBeforeNativeCommit = 0;
    }
    _imeTailStart = null;
    _lastMarkedHangul = null;
    _finishedHangulContext = null;
    _retainsAndroidImeContext = false;
    _clearingInput = false;
    _updateComposingText(null);
  }

  /// 플랫폼 편집값에만 존재하는 IME anchor를 제거하고 selection/composing 범위를
  /// 터미널 입력 기준으로 이동한다. 테스트 입력이나 일부 IME가 anchor 없이 값을
  /// 교체하는 경우에는 원본을 그대로 받아 여러 플랫폼의 입력 방식을 함께 지원한다.
  TextEditingValue _logicalInputValue() {
    final value = _inputController.value;
    if (!value.text.startsWith(_imeBufferAnchor) &&
        !((_waitingForOrderedClear ||
                _editorAnchor == _alternateWindowsAnchor) &&
            value.text.startsWith(_alternateWindowsAnchor))) {
      return value;
    }

    final text = value.text.substring(_imeBufferAnchor.length);
    int shiftOffset(int offset) {
      if (offset < 0) return offset;
      return (offset - _imeBufferAnchor.length).clamp(0, text.length);
    }

    final selection = value.selection;
    final composing = value.composing;
    return TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: shiftOffset(selection.baseOffset),
        extentOffset: shiftOffset(selection.extentOffset),
        affinity: selection.affinity,
        isDirectional: selection.isDirectional,
      ),
      composing: composing.isValid
          ? TextRange(
              start: shiftOffset(composing.start),
              end: shiftOffset(composing.end),
            )
          : TextRange.empty,
    );
  }

  void _scheduleHardwareTextInput(String text) {
    if (TerminalNativeIme.instance.usesOrderedText(this)) return;
    final revision = _nativeHangulRevision;
    final composing = _nativeComposing.value;
    final letter = text.length == 1 && _isAsciiLetter(text.codeUnitAt(0));
    if (letter &&
        composing != null &&
        _isHangulSyllableOrJamo(composing.runes.first)) {
      return;
    }
    void sendIfStillUnsent() {
      if (!mounted ||
          TerminalNativeIme.instance.usesOrderedText(this) ||
          _guiEnabled ||
          !_inputFocusNode.hasFocus ||
          !_isCurrentRoute ||
          widget.session.status != SessionStatus.connected) {
        return;
      }
      // 네이티브 IME 브리지가 조합 중이면 이 키는 IME가 소비한 것이다.
      if (_nativeComposing.value != null ||
          (letter && revision != _nativeHangulRevision)) {
        _traceInput('hardwareText skip "$text" native composing');
        return;
      }
      final value = _logicalInputValue();
      if (value.text.isNotEmpty || !value.composing.isCollapsed) {
        if (_flushPendingAsciiTextInput(value)) {
          _traceInput('hardwareText flush pending ascii before "$text"');
          return;
        }
        _traceInput(
          'hardwareText skip "$text" text="${value.text}" '
          'composing=${value.composing}',
        );
        return;
      }
      if (_consumeRecentCommittedText(text)) {
        _traceInput('hardwareText skip committed "$text"');
        return;
      }
      if (_wasRecentlyCommittedText(text)) {
        _traceInput('hardwareText skip recent committed "$text"');
        return;
      }
      _sendHardwareTextInput(text);
    }

    late final Timer timer;
    timer = Timer(_hardwareTextFallbackDelay, () {
      _pendingHardwareTextInput.remove(timer);
      sendIfStillUnsent();
    });
    _pendingHardwareTextInput[timer] = sendIfStillUnsent;
  }

  /// 폴백을 기다리는 글자를 지금 누른 순서대로 보낸다.
  ///
  /// 글자 키는 텍스트 입력 채널의 응답을 [_hardwareTextFallbackDelay]만큼
  /// 기다렸다가 보낸다. 그 사이 Enter·방향키가 오면 그 키가 먼저 나가
  /// `ls⏎`가 `l⏎s`가 된다. 터미널 키를 보내기 직전에 호출해 순서를 지킨다.
  /// 뒤늦게 텍스트 채널로 같은 글자가 오면 [_consumeRecentHardwareText]가
  /// 한 번만 보내도록 걸러 낸다.
  void _flushPendingHardwareTextInput() {
    if (_pendingHardwareTextInput.isEmpty) return;
    final pending = Map.of(_pendingHardwareTextInput);
    _pendingHardwareTextInput.clear();
    for (final entry in pending.entries) {
      entry.key.cancel();
      entry.value();
    }
  }

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  void _cancelPendingHardwareTextInput() {
    for (final timer in _pendingHardwareTextInput.keys) {
      timer.cancel();
    }
    _pendingHardwareTextInput.clear();
  }

  void _sendHardwareTextInput(String text) {
    if (_terminalController.selection != null) {
      _terminalController.clearSelection();
    }
    _traceInput('hardwareText send "$text"');
    _sendTextToRemote(text);
    _rememberHardwareText(text);
    // 모바일 IME는 영문을 KeyEvent로, 한글을 TextInput으로 전달할 수 있다.
    // 영문 에코가 없다는 이유만으로 다음 한글 입력 때 이미 보낸 영문을
    // 조합 누출로 추측해 지우면 안 된다. 중복 제거 기록은 그대로 유지한다.
    // 공백은 한글 조합을 끝낸다. 다음 음절의 지연 보정이 앞 단어나
    // 공백까지 지우지 않도록 되돌릴 수 있는 구간도 여기서 끊는다.
    if (text == ' ') {
      _unconfirmedHardwareText = '';
      _unconfirmedHardwareTextAt = null;
    } else if (!usesSoftKeyboard) {
      _unconfirmedHardwareText += text;
      _unconfirmedHardwareTextAt = DateTime.now();
    }
  }

  /// IME 채널에서 비ASCII 텍스트가 도착했는데, 직전에 하드웨어 경로로 보낸 라틴
  /// 문자가 아직 IME 에코로 확인되지 않았다면 그 문자는 IME가 소비한 키의 자판값
  /// ('ㅎ'을 치려던 'g')이 새어 나간 것이다. 폴백 타이머가 조합 갱신보다 먼저
  /// 발동할 만큼 프레임이 밀린 경우에 해당하므로 백스페이스로 되돌린다.
  void _retractUnconfirmedHardwareText(String imeText) {
    _clearStaleTextBuffers();
    final leaked = _unconfirmedHardwareText;
    if (leaked.isEmpty || !_containsNonAscii(imeText)) return;
    if (imeText.startsWith(leaked)) return;
    _traceInput('hardwareText retract "$leaked" before ime "$imeText"');
    for (var i = 0; i < leaked.length; i++) {
      _sendKeyToRemote(TerminalKey.backspace);
    }
    _unconfirmedHardwareText = '';
    _unconfirmedHardwareTextAt = null;
    // 되돌린 문자는 더 이상 IME 에코 중복 제거 대상이 아니다.
    if (_recentHardwareText.endsWith(leaked)) {
      _recentHardwareText = _recentHardwareText.substring(
        0,
        _recentHardwareText.length - leaked.length,
      );
      if (_recentHardwareText.isEmpty) _recentHardwareTextAt = null;
    }
  }

  bool _flushPendingAsciiTextInput(TextEditingValue value) {
    // Earlier physical keys can still have a timer pending after a Hangul
    // boundary. Deleting Hangul must not let that timer reset retained context.
    if (_retainsAndroidImeContext) return false;
    if (value.text.isEmpty) return false;
    if (!_isAsciiPrintableText(value.text)) return false;
    _traceInput('hardwareText pending ascii ${_describeEditingValue(value)}');
    return _flushTextInputBuffer();
  }

  void _rememberHardwareText(String text) {
    _clearStaleTextBuffers();
    _recentHardwareText += text;
    if (_recentHardwareText.length > 256) {
      _recentHardwareText = _recentHardwareText.substring(
        _recentHardwareText.length - 256,
      );
    }
    _recentHardwareTextAt = DateTime.now();
  }

  bool _consumeRecentHardwareText(String text) {
    _clearStaleTextBuffers();
    if (_recentHardwareText.isEmpty || text.isEmpty) return false;
    if (!_recentHardwareText.startsWith(text)) return false;
    _recentHardwareText = _recentHardwareText.substring(text.length);
    if (_recentHardwareText.isEmpty) {
      _recentHardwareTextAt = null;
    }
    // IME 채널이 같은 문자를 에코했으므로 하드웨어 전송이 확인됐다.
    if (_unconfirmedHardwareText.startsWith(text)) {
      _unconfirmedHardwareText = _unconfirmedHardwareText.substring(
        text.length,
      );
      if (_unconfirmedHardwareText.isEmpty) _unconfirmedHardwareTextAt = null;
    }
    return true;
  }

  void _rememberCommittedText(String text) {
    _clearStaleTextBuffers();
    _recentCommittedText += text;
    if (_recentCommittedText.length > 256) {
      _recentCommittedText = _recentCommittedText.substring(
        _recentCommittedText.length - 256,
      );
    }
    _recentCommittedTextAt = DateTime.now();
  }

  void _rememberLastCommittedText(String text) {
    _lastCommittedText = text;
    _lastCommittedTextAt = DateTime.now();
  }

  bool _wasRecentlyCommittedText(String text) {
    final lastAt = _lastCommittedTextAt;
    if (lastAt == null || _lastCommittedText != text) return false;
    if (DateTime.now().difference(lastAt) > _hardwareTextDedupWindow) {
      return false;
    }
    // 한 번의 커밋당 하드웨어 에코 하나만 억제한다(one-shot). 남겨 두면 같은
    // 글자를 다시 친 다음 하드웨어 입력까지 계속 중복으로 오판해 드롭한다.
    _lastCommittedText = '';
    _lastCommittedTextAt = null;
    return true;
  }

  bool _consumeRecentCommittedText(String text) {
    _clearStaleTextBuffers();
    if (_recentCommittedText.isEmpty || text.isEmpty) return false;
    if (!_recentCommittedText.startsWith(text)) return false;
    _recentCommittedText = _recentCommittedText.substring(text.length);
    if (_recentCommittedText.isEmpty) {
      _recentCommittedTextAt = null;
    }
    return true;
  }

  void _clearStaleTextBuffers() {
    final now = DateTime.now();
    final lastHardware = _recentHardwareTextAt;
    if (lastHardware != null &&
        now.difference(lastHardware) > _hardwareTextDedupWindow) {
      _recentHardwareText = '';
      _recentHardwareTextAt = null;
    }
    final lastCommitted = _recentCommittedTextAt;
    if (lastCommitted != null &&
        now.difference(lastCommitted) > _hardwareTextDedupWindow) {
      _recentCommittedText = '';
      _recentCommittedTextAt = null;
    }
    final lastExactCommit = _lastCommittedTextAt;
    if (lastExactCommit != null &&
        now.difference(lastExactCommit) > _hardwareTextDedupWindow) {
      _lastCommittedText = '';
      _lastCommittedTextAt = null;
    }
    final unconfirmed = _unconfirmedHardwareTextAt;
    if (unconfirmed != null &&
        now.difference(unconfirmed) > _unconfirmedHardwareTextWindow) {
      _unconfirmedHardwareText = '';
      _unconfirmedHardwareTextAt = null;
    }
    final lastClearedIme = _lastClearedImeTextAt;
    if (lastClearedIme != null &&
        now.difference(lastClearedIme) > _staleImePrefixWindow) {
      _lastClearedImeText = '';
      _lastClearedImeTextAt = null;
    }
  }

  void _rememberLastClearedImeText(String text) {
    if (!_containsNonAscii(text)) return;
    // 비한글 경계(공백·`/` 등)로 끝난 텍스트는 조합이 살아 있지 않아 IME가 clear
    // 뒤에 같은 값을 다시 밀어 넣을 일이 없다. 이런 값을 복원 후보로 남기면
    // 사용자가 같은 단어를 다시 칠 때(`한 한 `) 두 번째 입력이 "이미 보낸
    // prefix"로 오판돼 통째로 삼켜진다. 한글로 끝나 재푸시가 가능한 경우만 기억.
    if (_endsAtImeCommitBoundary(text)) return;
    _lastClearedImeText = text;
    _lastClearedImeTextAt = DateTime.now();
  }

  void _restoreStaleImePrefixIfNeeded(String text) {
    _clearStaleTextBuffers();
    if (_sentTextInputPrefix.isNotEmpty || _lastClearedImeText.isEmpty) {
      return;
    }
    final staleText = _lastClearedImeText;
    if (!text.startsWith(staleText) &&
        !_looksLikeStaleHangulEdit(staleText, text)) {
      return;
    }
    _sentTextInputPrefix = staleText;
    _traceInput('textCommit restore stale prefix "$_sentTextInputPrefix"');
  }

  /// 즉시 clear 플랫폼에서 clear(setEditingState)는 채널을 거쳐 플랫폼 모델에
  /// 늦게 닿는다. 그 사이 다음 키의 insertText가 들어오면 플랫폼은 아직 지우지
  /// 않은 텍스트 뒤에 새 글자를 붙여 `" -"`처럼 밀어 올린다. 이때
  /// [_sentTextInputPrefix]는 clear 때 이미 비워졌으므로 그대로 두면 앞의
  /// 공백을 한 번 더 보내고, 하드웨어 폴백 중복 제거 큐도 `" -"` 덩어리로
  /// 어긋나 `-`까지 중복된다(macOS에서 `df -h` → `df  -h-`).
  ///
  /// 플랫폼은 새 입력이 있어야만 값을 밀어 올리므로, clear가 닿지 않았다면 값은
  /// 반드시 "지운 텍스트 + 새 글자"로 지운 텍스트보다 길다. 같은 글자를 다시
  /// 친 경우(값 == 지운 텍스트)는 clear가 닿은 것이므로 새로 보낸다. 지운 텍스트로
  /// 시작하지 않는 값이 오면 clear가 닿았다고 보고 기억을 버린다.
  void _restoreUnlandedClearPrefixIfNeeded(String text) {
    final stale = _unlandedClearText;
    if (stale.isEmpty) return;
    final at = _unlandedClearAt;
    final expired =
        at == null || DateTime.now().difference(at) > _unlandedClearWindow;
    if (expired || !text.startsWith(stale) || text.length <= stale.length) {
      _unlandedClearText = '';
      _unlandedClearAt = null;
      return;
    }
    if (_sentTextInputPrefix.isNotEmpty) return;
    _sentTextInputPrefix = stale;
    _traceInput('textCommit restore unlanded clear prefix "$stale"');
  }

  /// macOS 한글 입력기는 영문 모드에서도 공백을 marked text(`" "`, composing
  /// 0:1)로 먼저 올리고, 곧바로 같은 공백을 확정(composing 없음)해 한 번 더
  /// 올린다. 첫 값은 ASCII라 바로 보내고 clear하므로, 두 번째 값이 그대로 오면
  /// 공백이 두 번 나간다. 중복 제거 큐도 공백 하나만큼 어긋나 뒤따르는 글자의
  /// 하드웨어 폴백까지 다시 나간다(`git pull` → `git  pupll`).
  ///
  /// 사용자가 같은 글자를 다시 친 경우에는 반드시 그 사이에 키 이벤트가 온다.
  /// 조합 상태로 지운 텍스트가 키 이벤트 없이 조합만 풀린 채 다시 오면 IME의
  /// 확정 에코로 보고 보내지 않는다.
  bool _isUnlandedComposingRecommit(TextEditingValue value) {
    if (usesSoftKeyboard || !_unlandedClearWasComposing) return false;
    if (_hasActiveComposing(value) || value.text != _unlandedClearText) {
      return false;
    }
    if (_keyDownCount != _unlandedClearKeyDownCount) return false;
    final at = _unlandedClearAt;
    return at != null && DateTime.now().difference(at) <= _unlandedClearWindow;
  }

  bool _looksLikeStaleHangulEdit(String staleText, String text) {
    if (text.isEmpty || staleText.isEmpty) return false;
    if (!_isHangulSyllableOrJamo(staleText.runes.last)) return false;

    final common = _commonPrefixLength(staleText, text);
    if (common <= 0) return false;
    if (common >= staleText.length - 1) return true;

    // idle flush 이후 백스페이스로 여러 글자를 줄인 경우. 예: '한글이' -> '한'.
    return text.length < staleText.length && common == text.length;
  }

  Map<ShortcutActivator, VoidCallback> _terminalShortcutCallbacks({
    required AppSettings settings,
    required VoidCallback zoomIn,
    required VoidCallback zoomOut,
    required VoidCallback zoomReset,
  }) {
    final bindings = <ShortcutActivator, VoidCallback>{};
    void add(String action, VoidCallback callback) {
      for (final activator in shortcutActivatorsForAction(settings, action)) {
        bindings[activator] = callback;
      }
    }

    for (final action in widget.paneShortcuts.entries) {
      add(action.key, action.value);
    }
    add('zoomIn', zoomIn);
    add('zoomOut', zoomOut);
    add('zoomReset', zoomReset);
    add('sessionPrevious', () => switchToPreviousActiveSession(ref));
    return bindings;
  }

  KeyEventResult _handleTerminalKeyEvent(
    BuildContext context,
    FocusNode _,
    KeyEvent event,
  ) {
    if (_guiEnabled || !_inputFocusNode.hasFocus || !_isCurrentRoute) {
      return KeyEventResult.ignored;
    }
    _trackModifierKey(event);
    _traceInput(
      'key ${event.runtimeType} logical=${event.logicalKey.debugName} '
      'character="${event.character}"',
    );
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    _keyDownCount++;
    _completePendingSubmit();
    _hardwareKeyQuietTimer?.cancel();
    _hardwareKeyQuietTimer = Timer(_deferredClearKeyQuietWindow, () {});
    _scrollTerminalToBottomOnInput();
    final key = _terminalKeyFor(event.logicalKey);
    if (key == TerminalKey.backspace || key == TerminalKey.delete) {
      _finishedHangulContext = null;
    }
    final ctrl =
        HardwareKeyboard.instance.isControlPressed && _controlModifierActive;
    final alt = HardwareKeyboard.instance.isAltPressed && _altModifierActive;
    final meta = HardwareKeyboard.instance.isMetaPressed && _metaModifierActive;
    final shift =
        HardwareKeyboard.instance.isShiftPressed && _shiftModifierActive;
    // 순서 보장 러너는 키를 받은 순간 조합용 Backspace를 처리한다.
    // 여기서 다시 판단하면 이미 다음 음절의 조합 표시를 보고 있을 수 있다.
    if (_nativeComposing.value != null &&
        event.logicalKey == LogicalKeyboardKey.backspace &&
        !TerminalNativeIme.instance.filtersImeBackspace(this) &&
        !ctrl &&
        !alt &&
        !meta) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (_shouldDeferEditingKeyToIme(
      event.logicalKey,
      ctrl: ctrl,
      alt: alt,
      meta: meta,
    )) {
      // Microsoft IME는 한글 자모를 완성형 음절로 교체할 때 raw
      // Backspace를 먼저 보낸다. 이 키를 터미널이 소비하면 EditableText가
      // 기존 자모를 지우지 못해 조합 문자와 DEL 바이트가 누적된다.
      // 방향키와 Home/End/Page 키는 미전송 텍스트를 먼저 확정한 뒤
      // 터미널 커서를 움직여야 하므로 여기서 가로채지 않는다.
      _traceInput('key defer to IME logical=${event.logicalKey.debugName}');
      return KeyEventResult.ignored;
    }
    final settings = widget.session.terminalPreferences.applyTo(
      ref.read(appSettingsProvider),
    );
    for (final action in widget.paneShortcuts.entries) {
      if (_matchesShortcut(
        action.key,
        event.logicalKey,
        settings: settings,
        ctrl: ctrl,
        alt: alt,
        meta: meta,
        shift: shift,
      )) {
        _flushTextInputBuffer();
        action.value();
        return KeyEventResult.handled;
      }
    }
    if (_matchesShortcut(
      'sessionPrevious',
      event.logicalKey,
      settings: settings,
      ctrl: ctrl,
      alt: alt,
      meta: meta,
      shift: shift,
    )) {
      switchToPreviousActiveSession(ref);
      return KeyEventResult.handled;
    }
    if (_matchesShortcut(
          'zoomIn',
          event.logicalKey,
          settings: settings,
          ctrl: ctrl,
          alt: alt,
          meta: meta,
          shift: shift,
        ) ||
        _matchesShortcut(
          'zoomOut',
          event.logicalKey,
          settings: settings,
          ctrl: ctrl,
          alt: alt,
          meta: meta,
          shift: shift,
        ) ||
        _matchesShortcut(
          'zoomReset',
          event.logicalKey,
          settings: settings,
          ctrl: ctrl,
          alt: alt,
          meta: meta,
          shift: shift,
        )) {
      return KeyEventResult.ignored;
    }
    if (_isCopyShortcut(
      event.logicalKey,
      settings: settings,
      ctrl: ctrl,
      alt: alt,
      meta: meta,
      shift: shift,
    )) {
      unawaited(_copySelectionToClipboard());
      return KeyEventResult.handled;
    }
    if (_isPasteShortcut(
      event.logicalKey,
      ctrl: ctrl,
      alt: alt,
      meta: meta,
      shift: shift,
    )) {
      unawaited(_pasteClipboardText(context));
      return KeyEventResult.handled;
    }
    if (ctrl && !alt && !meta && !shift && _isEnterKey(event.logicalKey)) {
      _sendLineFeedInput();
      return KeyEventResult.handled;
    }
    if (key != null &&
        (ctrl || alt || meta || _isNonPrintableKey(event.logicalKey))) {
      final flushFirst =
          !ctrl &&
          !alt &&
          !meta &&
          _shouldFlushBeforeTerminalKey(event.logicalKey);
      final logicalKey = event.logicalKey;
      void send() {
        if (!ctrl && !alt && !meta) _flushPendingHardwareTextInput();
        if (flushFirst) _flushTextInputBuffer();
        _sendKeyToRemote(key, ctrl: ctrl, alt: alt, shift: shift);
        _discardStaleImeBufferAfterServerEdit(logicalKey);
        // Enter, Tab, 커서 이동, Ctrl 조합 등 여기로 오는 모든 키는 커서 위치나
        // 줄 맥락을 바꾼다. 그 뒤로는 "이미 보낸 prefix가 커서 바로 앞에 있다"는
        // 전제가 깨지므로 shadow와 복원 후보를 버린다.
        _forgetSentPrefixAfterTerminalKey(submitted: _isEnterKey(logicalKey));
      }

      if (flushFirst && _isEnterKey(logicalKey)) {
        _submitAfterImeSettles(send);
      } else {
        send();
      }
      return KeyEventResult.handled;
    }

    if (!ctrl && !alt && !meta) {
      final character = _printableInputFor(event, shift: shift);
      if (character != null && _isAsciiPrintableText(character)) {
        // IME가 한글 등을 조합 중이면(_inputController에 미확정 텍스트 존재)
        // 이 문자를 하드웨어 경로로 가로채지 않는다. 여기서 버퍼를 비우면
        // 버퍼를 empty editing state로 초기화하면 블루투스 키보드의 한글 IME가
        // 영문 모드로 리셋되는 문제(이슈 #4)가 있다. IME가 직접 처리해
        // '안녕/'처럼 텍스트 채널로 들어오게 둔다.
        if (_logicalInputValue().text.isNotEmpty) {
          return KeyEventResult.ignored;
        }
        if (!_inputFocusNode.hasFocus) {
          _requestFocus();
        }
        _scheduleHardwareTextInput(character);
      }
    }

    return KeyEventResult.ignored;
  }

  void _sendLineFeedInput() {
    _flushPendingHardwareTextInput();
    _flushTextInputBuffer();
    if (_terminalController.selection != null) {
      _terminalController.clearSelection();
    }
    _traceInput('key send line feed');
    _sendTextToRemote('\n');
    _releaseTextInputBuffer();
    _scrollTerminalToBottomOnInput();
  }

  KeyEventResult _handleInputFocusKeyEvent(FocusNode node, KeyEvent event) {
    _trackModifierKey(event);
    final shouldForward =
        event.logicalKey == LogicalKeyboardKey.tab ||
        (_isEnterKey(event.logicalKey) &&
            HardwareKeyboard.instance.isControlPressed);
    if (!shouldForward) {
      return KeyEventResult.ignored;
    }
    return _handleTerminalKeyEvent(context, node, event);
  }

  void _trackModifierKey(KeyEvent event) {
    final pressed = event is KeyDownEvent || event is KeyRepeatEvent;
    final released = event is KeyUpEvent;
    if (!pressed && !released) return;

    final active = pressed;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.controlLeft:
      case LogicalKeyboardKey.controlRight:
        _controlModifierActive = active;
        break;
      case LogicalKeyboardKey.altLeft:
      case LogicalKeyboardKey.altRight:
        _altModifierActive = active;
        break;
      case LogicalKeyboardKey.metaLeft:
      case LogicalKeyboardKey.metaRight:
        _metaModifierActive = active;
        break;
      case LogicalKeyboardKey.shiftLeft:
      case LogicalKeyboardKey.shiftRight:
        _shiftModifierActive = active;
        break;
    }
  }

  void _syncModifierKeyState() {
    final keyboard = HardwareKeyboard.instance;
    _controlModifierActive = keyboard.isControlPressed;
    _altModifierActive = keyboard.isAltPressed;
    _metaModifierActive = keyboard.isMetaPressed;
    _shiftModifierActive = keyboard.isShiftPressed;
  }

  void _traceInput(String message) => _writeInputTrace(message);

  static bool _textInputChannelTraceInstalled = false;

  /// 입력 트레이스가 켜져 있으면 `flutter/textinput` 채널의 양방향 메시지를
  /// 기록한다. 엔진이 보낸 원본 편집값과 프레임워크가 엔진으로 되돌려 보내는
  /// setEditingState를 같은 타임라인에서 봐야 IME 경합을 진단할 수 있다.
  static void _installTextInputChannelTrace() {
    if (_inputTracePath.isEmpty || _textInputChannelTraceInstalled) return;
    _textInputChannelTraceInstalled = true;
    TerminalNativeIme.instance.traceSink = _writeInputTrace;
    // ignore: invalid_use_of_visible_for_testing_member
    TextInput.setChannel(_TracingTextInputChannel(_writeInputTrace));
  }

  static void _writeInputTrace(String message) {
    if (_inputTracePath.isEmpty) return;
    // `--dart-define=VIBE_TERMINAL_INPUT_TRACE=console`이면 콘솔로 출력해
    // 실기기에서 `flutter run` 로그만으로 IME/조합 흐름을 진단할 수 있다.
    if (_inputTracePath == 'console') {
      debugPrint('[input] ${DateTime.now().toIso8601String()} $message');
      return;
    }
    try {
      File(_inputTracePath).writeAsStringSync(
        '${DateTime.now().toIso8601String()} $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      // Trace logging is diagnostic-only and must not affect terminal input.
    }
  }

  bool _isCopyShortcut(
    LogicalKeyboardKey key, {
    required AppSettings settings,
    required bool ctrl,
    required bool alt,
    required bool meta,
    required bool shift,
  }) {
    if (_matchesShortcut(
      'copy',
      key,
      settings: settings,
      ctrl: ctrl,
      alt: alt,
      meta: meta,
      shift: shift,
    )) {
      return true;
    }
    return ctrl &&
        key == LogicalKeyboardKey.keyC &&
        !shift &&
        !meta &&
        settings.ctrlCBehavior == CtrlCBehavior.copySelection &&
        _selectedText() != null;
  }

  bool _isPasteShortcut(
    LogicalKeyboardKey key, {
    required bool ctrl,
    required bool alt,
    required bool meta,
    required bool shift,
  }) {
    return _matchesShortcut(
      'paste',
      key,
      settings: widget.session.terminalPreferences.applyTo(
        ref.read(appSettingsProvider),
      ),
      ctrl: ctrl,
      alt: alt,
      meta: meta,
      shift: shift,
    );
  }

  bool _matchesShortcut(
    String action,
    LogicalKeyboardKey key, {
    required AppSettings settings,
    required bool ctrl,
    required bool alt,
    required bool meta,
    required bool shift,
  }) {
    final bindings =
        settings.shortcutBindings[action] ?? kDefaultShortcutBindings[action];
    if (bindings == null) return false;
    return bindings.any(
      (binding) => _shortcutMatches(
        binding,
        key,
        ctrl: ctrl,
        alt: alt,
        meta: meta,
        shift: shift,
      ),
    );
  }

  bool _shortcutMatches(
    String binding,
    LogicalKeyboardKey key, {
    required bool ctrl,
    required bool alt,
    required bool meta,
    required bool shift,
  }) {
    final parts = binding
        .toLowerCase()
        .split('+')
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .toSet();
    final wantsCtrl = parts.remove('ctrl') || parts.remove('control');
    final wantsAlt = parts.remove('alt') || parts.remove('option');
    final wantsMeta =
        parts.remove('cmd') || parts.remove('command') || parts.remove('meta');
    final wantsShift = parts.remove('shift');
    if (ctrl != wantsCtrl ||
        alt != wantsAlt ||
        meta != wantsMeta ||
        shift != wantsShift ||
        parts.length != 1) {
      return false;
    }
    return _logicalKeyToken(key) == parts.single;
  }

  String? _logicalKeyToken(LogicalKeyboardKey key) =>
      shortcutTokenForKey(key)?.toLowerCase();

  bool _shouldFlushBeforeTerminalKey(LogicalKeyboardKey key) {
    return _isEnterKey(key) ||
        key == LogicalKeyboardKey.tab ||
        _movesServerCursor(key);
  }

  /// 서버의 커서 위치를 바꾸는 키.
  ///
  /// 이런 키를 누르기 전에 미전송 입력을 확정해야 사용자가 보고 있던 위치에
  /// 글자가 들어간다. 확정하지 않으면 유휴 커밋이 나중에 발동해 **이동한
  /// 커서 위치에** 남은 음절이 삽입된다.
  bool _movesServerCursor(LogicalKeyboardKey key) {
    return switch (key) {
      LogicalKeyboardKey.arrowLeft ||
      LogicalKeyboardKey.arrowRight ||
      LogicalKeyboardKey.arrowUp ||
      LogicalKeyboardKey.arrowDown ||
      LogicalKeyboardKey.home ||
      LogicalKeyboardKey.end ||
      LogicalKeyboardKey.pageUp ||
      LogicalKeyboardKey.pageDown => true,
      _ => false,
    };
  }

  /// 터미널 키를 보낸 뒤 shadow 상태를 버린다.
  ///
  /// [_sentTextInputPrefix]는 "커서 바로 앞에 우리가 넣어 둔 글자"라는 전제로
  /// 쓰인다. Enter로 명령이 실행되거나 커서가 이동하면 그 전제가 깨지므로,
  /// 이후 diff에서 나가는 백스페이스는 사용자가 손대지 않은 글자를 지운다.
  ///
  /// 복원 후보([_lastClearedImeText])도 반드시 함께 버려야 한다. 남겨 두면
  /// [_restoreStaleImePrefixIfNeeded]가 죽은 prefix를 되살린다. 실제로
  /// `괜찮은` + Enter 뒤 새 줄에서 `괜`을 치면 이전 줄 기준으로 백스페이스
  /// 두 개가 새 줄로 나갔다.
  void _forgetSentPrefixAfterTerminalKey({required bool submitted}) {
    _lastMarkedHangul = null;
    _finishedHangulContext = null;
    // Enter·커서 이동 뒤에는 하드웨어로 보낸 문자가 더 이상 커서 앞에 없으므로
    // 되돌리기 후보에서도 제외한다(백스페이스가 엉뚱한 글자를 지우지 않게).
    _unconfirmedHardwareText = '';
    _unconfirmedHardwareTextAt = null;
    // Ctrl+C 같은 서버 편집 키는 앞선 flush를 거치지 않아도 문맥을 바꾼다.
    // Android에서 보존한 편집값을 버려 다음 갱신이 이전 줄을 재전송하지 않게 한다.
    if (_retainsAndroidImeContext) _clearTextInputBuffer();
    if (_sentTextInputPrefix.isEmpty && _lastClearedImeText.isEmpty) return;
    _traceInput(
      'terminal key drops shadow sent="$_sentTextInputPrefix" '
      'lastCleared="$_lastClearedImeText"',
    );
    // clear를 미룬 버퍼(Windows)는 전부 전송된 텍스트가 아직 편집값에 남아
    // 있다. shadow를 비우면 다음 갱신에서 그 텍스트가 새 입력으로 재전송되므로,
    // 버퍼 텍스트 전체를 "이미 보낸 것"으로 유지해 diff가 꼬리만 보게 한다.
    if (!_waitingForOrderedClear) {
      _sentTextInputPrefix = _textInputBufferReleased
          ? _logicalInputValue().text
          : '';
    }
    _prefixBeforeNativeCommit = _prefixBeforeNativeCommit.clamp(
      0,
      _sentTextInputPrefix.length,
    );
    if (submitted && _sentTextInputPrefix.isNotEmpty) {
      _awaitingEditAfterSubmit = true;
      _prefixBeforeNativeCommit = _sentTextInputPrefix.length;
      _unlandedClearText = '';
      _unlandedClearAt = null;
    }
    _lastClearedImeText = '';
    _lastClearedImeTextAt = null;
  }

  /// 백스페이스/Delete를 서버로 그대로 보냈다면, IME 버퍼에 남아 있던 텍스트는
  /// 더 이상 서버 화면과 대응하지 않는다.
  ///
  /// 조합 중이 아닌데 버퍼에 글자가 남아 있는 상황은 이전 조합의 잔여물이다.
  /// 그대로 두면 다음 조합이 그 잔여물 앞에 삽입되고(커서가 0으로 돌아간다),
  /// shadow(_sentTextInputPrefix)도 실제 서버 상태와 어긋난 채로 계속 diff를
  /// 계산해 엉뚱한 문자가 전송된다. 조합 중일 때는 IME가 백스페이스를 직접
  /// 소비하므로 여기로 오지 않는다 — 그 경우는 건드리지 않는다.
  void _discardStaleImeBufferAfterServerEdit(LogicalKeyboardKey key) {
    if (key != LogicalKeyboardKey.backspace &&
        key != LogicalKeyboardKey.delete) {
      return;
    }
    final value = _logicalInputValue();
    if (value.text.isEmpty) return;
    if (_hasActiveComposing(value)) return;
    _traceInput('key backspace discards stale ime buffer "${value.text}"');
    _clearTextInputBuffer();
  }

  bool _shouldDeferEditingKeyToIme(
    LogicalKeyboardKey key, {
    required bool ctrl,
    required bool alt,
    required bool meta,
  }) {
    final value = _logicalInputValue();
    if (value.text.isEmpty || ctrl || alt || meta) return false;
    if (TerminalNativeIme.instance.usesOrderedText(this) &&
        !_hasActiveComposing(value) &&
        (key == LogicalKeyboardKey.backspace ||
            key == LogicalKeyboardKey.delete)) {
      // 편집기의 selection은 원격 커서가 아니다. 실제 편집 키는 원격으로
      // 한 번만 보내고, 네이티브 조합 중인 Backspace는 위에서 IME에 맡긴다.
      return false;
    }
    // 편집기에 이전 문맥만 남았다면 사용자가 누른 삭제 키는 원격 커서에 적용한다.
    if ((key == LogicalKeyboardKey.backspace ||
            key == LogicalKeyboardKey.delete) &&
        !_hasActiveComposing(value) &&
        _prefixBeforeNativeCommit == value.text.length &&
        value.text == _sentTextInputPrefix) {
      return false;
    }
    return switch (key) {
      LogicalKeyboardKey.backspace || LogicalKeyboardKey.delete => true,
      // Escape는 조합을 취소할 수 있을 때만 IME에 넘긴다. clear를 미룬 버퍼
      // (Windows)가 공백·ASCII로 끝나 있으면 조합이 없으므로 터미널로 보낸다.
      // 그렇지 않으면 vim 사용자가 입력 직후 누른 Esc가 삼켜진다.
      LogicalKeyboardKey.escape => _mayHaveLiveHangulComposition(value),
      _ => false,
    };
  }

  bool _mayHaveLiveHangulComposition(TextEditingValue value) {
    if (_hasActiveComposing(value)) return true;
    final text = value.text;
    return text.isNotEmpty && _isHangulSyllableOrJamo(text.runes.last);
  }

  bool _isEnterKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
  }

  bool _isAsciiPrintableText(String value) {
    return value.codeUnits.every((unit) => unit >= 0x20 && unit <= 0x7E);
  }

  bool _containsNonAscii(String value) {
    return value.runes.any((rune) => rune > 0x7F);
  }

  /// Android/Flutter가 끝까지 처리하지 못한 물리 문자만 받아들인다.
  /// 확정 경계 뒤에는 기존 하드웨어 fallback이 비어 있지 않은 편집값 때문에
  /// 동작하지 않으므로, 공유 네이티브 브리지로 정상 편집 경로에 삽입한다.
  /// 한글 꼬리·미전송 입력·다른 화면에는 영문 키를 강제로 끼워 넣지 않는다.
  bool _canInsertRetainedAndroidCharacter(TextEditingValue value) {
    if (!_retainsAndroidImeContext ||
        _guiEnabled ||
        !_isCurrentRoute ||
        widget.session.status != SessionStatus.connected) {
      return false;
    }
    final logical = _logicalInputValue();
    return logical.text == _sentTextInputPrefix &&
        _endsAtImeCommitBoundary(logical.text) &&
        value.selection.isCollapsed &&
        value.selection.extentOffset == value.text.length;
  }

  /// 마지막 문자가 한글 음절/자모가 아니면 직전 조합을 확정 전송할 수 있다.
  /// Android의 편집 문맥 보존 여부는 전송과 별도로 결정한다.
  bool _endsAtImeCommitBoundary(String text) {
    if (text.isEmpty) return false;
    final last = text.runes.last;
    return !_isHangulSyllableOrJamo(last);
  }

  /// 마지막 문자가 ASCII 문장 부호·공백인지. 로마자 조합(`かn`)의 영문은 제외한다.
  bool _endsWithAsciiPunctuation(String text) {
    if (text.isEmpty) return false;
    final last = text.runes.last;
    if (last > 0x7F) return false;
    final isDigit = last >= 0x30 && last <= 0x39;
    return !isDigit && !_isAsciiLetter(last);
  }

  bool _isAsciiLetter(int code) =>
      (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);

  bool _isHangulSyllableOrJamo(int rune) {
    // 완성형 한글 음절(가–힣)은 백스페이스로 직전 음절이 분해될 수 있다.
    if (rune >= 0xAC00 && rune <= 0xD7A3) return true;
    return _isHangulJamo(rune);
  }

  bool _isIdleCommittableImeText(TextEditingValue value) {
    if (_hasActiveComposing(value)) return false;
    final runes = value.text.runes.toList(growable: false);
    var hasNonAscii = false;
    for (final rune in runes) {
      if (rune > 0x7F) hasNonAscii = true;
      if (_isHangulJamo(rune)) return false;
    }
    return hasNonAscii;
  }

  bool _isHangulJamo(int rune) {
    return (rune >= 0x1100 && rune <= 0x11FF) ||
        (rune >= 0x3130 && rune <= 0x318F) ||
        (rune >= 0xA960 && rune <= 0xA97F) ||
        (rune >= 0xD7B0 && rune <= 0xD7FF);
  }

  bool _containsHangulJamo(String value) {
    return _firstHangulJamoIndex(value) >= 0;
  }

  int _firstHangulJamoIndex(String value) {
    for (var i = 0; i < value.length; i++) {
      if (_isHangulJamo(value.codeUnitAt(i))) return i;
    }
    return -1;
  }

  String _describeEditingValue(TextEditingValue value) {
    final selection = value.selection;
    final composing = value.composing;
    return 'text="${value.text}" '
        'selection=${selection.start}:${selection.end} '
        'composing=${composing.start}:${composing.end}';
  }

  String? _printableInputFor(KeyEvent event, {required bool shift}) {
    final character = event.character;
    if (character != null &&
        character.isNotEmpty &&
        !character.codeUnits.any((unit) => unit < 0x20 || unit == 0x7F)) {
      return character;
    }

    final key = event.logicalKey;
    if (key.keyId >= LogicalKeyboardKey.keyA.keyId &&
        key.keyId <= LogicalKeyboardKey.keyZ.keyId) {
      final codeUnit =
          'a'.codeUnitAt(0) + key.keyId - LogicalKeyboardKey.keyA.keyId;
      final letter = String.fromCharCode(codeUnit);
      return shift ? letter.toUpperCase() : letter;
    }

    final digits = {
      LogicalKeyboardKey.digit0: ['0', ')'],
      LogicalKeyboardKey.digit1: ['1', '!'],
      LogicalKeyboardKey.digit2: ['2', '@'],
      LogicalKeyboardKey.digit3: ['3', '#'],
      LogicalKeyboardKey.digit4: ['4', r'$'],
      LogicalKeyboardKey.digit5: ['5', '%'],
      LogicalKeyboardKey.digit6: ['6', '^'],
      LogicalKeyboardKey.digit7: ['7', '&'],
      LogicalKeyboardKey.digit8: ['8', '*'],
      LogicalKeyboardKey.digit9: ['9', '('],
    };
    final digit = digits[key];
    if (digit != null) return shift ? digit[1] : digit[0];

    final punctuation = {
      LogicalKeyboardKey.space: [' ', ' '],
      LogicalKeyboardKey.minus: ['-', '_'],
      LogicalKeyboardKey.equal: ['=', '+'],
      LogicalKeyboardKey.bracketLeft: ['[', '{'],
      LogicalKeyboardKey.bracketRight: [']', '}'],
      LogicalKeyboardKey.backslash: [r'\', '|'],
      LogicalKeyboardKey.semicolon: [';', ':'],
      LogicalKeyboardKey.quote: ["'", '"'],
      LogicalKeyboardKey.comma: [',', '<'],
      LogicalKeyboardKey.period: ['.', '>'],
      LogicalKeyboardKey.slash: ['/', '?'],
      LogicalKeyboardKey.backquote: ['`', '~'],
      LogicalKeyboardKey.numpad0: ['0', '0'],
      LogicalKeyboardKey.numpad1: ['1', '1'],
      LogicalKeyboardKey.numpad2: ['2', '2'],
      LogicalKeyboardKey.numpad3: ['3', '3'],
      LogicalKeyboardKey.numpad4: ['4', '4'],
      LogicalKeyboardKey.numpad5: ['5', '5'],
      LogicalKeyboardKey.numpad6: ['6', '6'],
      LogicalKeyboardKey.numpad7: ['7', '7'],
      LogicalKeyboardKey.numpad8: ['8', '8'],
      LogicalKeyboardKey.numpad9: ['9', '9'],
      LogicalKeyboardKey.numpadDecimal: ['.', '.'],
      LogicalKeyboardKey.numpadAdd: ['+', '+'],
      LogicalKeyboardKey.numpadSubtract: ['-', '-'],
      LogicalKeyboardKey.numpadMultiply: ['*', '*'],
      LogicalKeyboardKey.numpadDivide: ['/', '/'],
    };
    final value = punctuation[key];
    if (value == null) return null;
    return shift ? value[1] : value[0];
  }

  bool _isNonPrintableKey(LogicalKeyboardKey key) {
    return switch (key) {
      LogicalKeyboardKey.enter ||
      LogicalKeyboardKey.numpadEnter ||
      LogicalKeyboardKey.backspace ||
      LogicalKeyboardKey.tab ||
      LogicalKeyboardKey.escape ||
      LogicalKeyboardKey.arrowLeft ||
      LogicalKeyboardKey.arrowRight ||
      LogicalKeyboardKey.arrowUp ||
      LogicalKeyboardKey.arrowDown ||
      LogicalKeyboardKey.home ||
      LogicalKeyboardKey.end ||
      LogicalKeyboardKey.pageUp ||
      LogicalKeyboardKey.pageDown ||
      LogicalKeyboardKey.insert ||
      LogicalKeyboardKey.delete ||
      LogicalKeyboardKey.f1 ||
      LogicalKeyboardKey.f2 ||
      LogicalKeyboardKey.f3 ||
      LogicalKeyboardKey.f4 ||
      LogicalKeyboardKey.f5 ||
      LogicalKeyboardKey.f6 ||
      LogicalKeyboardKey.f7 ||
      LogicalKeyboardKey.f8 ||
      LogicalKeyboardKey.f9 ||
      LogicalKeyboardKey.f10 ||
      LogicalKeyboardKey.f11 ||
      LogicalKeyboardKey.f12 => true,
      _ => false,
    };
  }

  TerminalKey? _terminalKeyFor(LogicalKeyboardKey key) {
    if (key.keyId >= LogicalKeyboardKey.keyA.keyId &&
        key.keyId <= LogicalKeyboardKey.keyZ.keyId) {
      final offset = key.keyId - LogicalKeyboardKey.keyA.keyId;
      return TerminalKey.values[TerminalKey.keyA.index + offset];
    }

    return switch (key) {
      LogicalKeyboardKey.digit0 => TerminalKey.digit0,
      LogicalKeyboardKey.digit1 => TerminalKey.digit1,
      LogicalKeyboardKey.digit2 => TerminalKey.digit2,
      LogicalKeyboardKey.digit3 => TerminalKey.digit3,
      LogicalKeyboardKey.digit4 => TerminalKey.digit4,
      LogicalKeyboardKey.digit5 => TerminalKey.digit5,
      LogicalKeyboardKey.digit6 => TerminalKey.digit6,
      LogicalKeyboardKey.digit7 => TerminalKey.digit7,
      LogicalKeyboardKey.digit8 => TerminalKey.digit8,
      LogicalKeyboardKey.digit9 => TerminalKey.digit9,
      LogicalKeyboardKey.enter ||
      LogicalKeyboardKey.numpadEnter => TerminalKey.enter,
      LogicalKeyboardKey.backspace => TerminalKey.backspace,
      LogicalKeyboardKey.tab => TerminalKey.tab,
      LogicalKeyboardKey.escape => TerminalKey.escape,
      LogicalKeyboardKey.space => TerminalKey.space,
      LogicalKeyboardKey.minus => TerminalKey.minus,
      LogicalKeyboardKey.equal => TerminalKey.equal,
      LogicalKeyboardKey.bracketLeft => TerminalKey.bracketLeft,
      LogicalKeyboardKey.bracketRight => TerminalKey.bracketRight,
      LogicalKeyboardKey.backslash => TerminalKey.backslash,
      LogicalKeyboardKey.semicolon => TerminalKey.semicolon,
      LogicalKeyboardKey.quote => TerminalKey.quote,
      LogicalKeyboardKey.comma => TerminalKey.comma,
      LogicalKeyboardKey.period => TerminalKey.period,
      LogicalKeyboardKey.slash => TerminalKey.slash,
      LogicalKeyboardKey.backquote => TerminalKey.backquote,
      LogicalKeyboardKey.arrowLeft => TerminalKey.arrowLeft,
      LogicalKeyboardKey.arrowRight => TerminalKey.arrowRight,
      LogicalKeyboardKey.arrowUp => TerminalKey.arrowUp,
      LogicalKeyboardKey.arrowDown => TerminalKey.arrowDown,
      LogicalKeyboardKey.home => TerminalKey.home,
      LogicalKeyboardKey.end => TerminalKey.end,
      LogicalKeyboardKey.pageUp => TerminalKey.pageUp,
      LogicalKeyboardKey.pageDown => TerminalKey.pageDown,
      LogicalKeyboardKey.insert => TerminalKey.insert,
      LogicalKeyboardKey.delete => TerminalKey.delete,
      LogicalKeyboardKey.f1 => TerminalKey.f1,
      LogicalKeyboardKey.f2 => TerminalKey.f2,
      LogicalKeyboardKey.f3 => TerminalKey.f3,
      LogicalKeyboardKey.f4 => TerminalKey.f4,
      LogicalKeyboardKey.f5 => TerminalKey.f5,
      LogicalKeyboardKey.f6 => TerminalKey.f6,
      LogicalKeyboardKey.f7 => TerminalKey.f7,
      LogicalKeyboardKey.f8 => TerminalKey.f8,
      LogicalKeyboardKey.f9 => TerminalKey.f9,
      LogicalKeyboardKey.f10 => TerminalKey.f10,
      LogicalKeyboardKey.f11 => TerminalKey.f11,
      LogicalKeyboardKey.f12 => TerminalKey.f12,
      _ => null,
    };
  }

  Widget _physicalInputScope(Widget child, AppSettings settings) =>
      TerminalPhysicalKeyScope(
        enabled:
            widget.session.status == SessionStatus.connected &&
            !ref.watch(terminalGuiModesProvider).contains(widget.session.id) &&
            ref.watch(activeSessionIdProvider) == widget.session.id &&
            ref.watch(appForegroundProvider),
        focusNode: _inputFocusNode,
        bindings: settings.inputBindings,
        onBinding: _performInputBinding,
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    super.build(context); // keep-alive 필수 호출
    final touchControl = ref.watch(
      terminalTouchModesProvider.select(
        (ids) => ids.contains(widget.session.id),
      ),
    );
    final guiMode = ref.watch(
      terminalGuiModesProvider.select((ids) => ids.contains(widget.session.id)),
    );
    ref.listen(
      terminalTouchModesProvider.select(
        (ids) => ids.contains(widget.session.id),
      ),
      (_, enabled) {
        if (enabled) _disableSelectionMode(clearSelection: true);
      },
    );
    // 보조 키바의 키보드 토글 등 외부에서 포커스를 요청하면, 활성 세션의
    // 터미널만 반응해 소프트키보드를 띄운다.
    ref.listen(keyboardFocusRequestProvider, (_, _) {
      if (widget.session.id == ref.read(activeSessionIdProvider)) {
        _requestFocus(explicitKeyboard: true);
      }
    });
    ref.listen(ctrlStickyProvider, (_, enabled) {
      // 보조 키바의 Ctrl도 다음 입력부터 서버 문맥을 바꾼다. 확정 경계에
      // 보관한 이전 텍스트가 제어 문자 뒤의 새 줄 편집에 섞이지 않게 한다.
      if (enabled &&
          _retainsAndroidImeContext &&
          !_hasActiveComposing(_logicalInputValue()) &&
          _logicalInputValue().text == _sentTextInputPrefix) {
        _clearTextInputBuffer();
      }
    });
    ref.listen(activeSessionIdProvider, (previousId, activeId) {
      if (previousId == widget.session.id && activeId != widget.session.id) {
        _flushTextInputBuffer();
        _releaseTextInputBuffer();
        _inputFocusNode.unfocus();
      }
      if (activeId == widget.session.id) {
        _syncModifierKeyState();
        _requestFocus();
      }
    });
    ref.listen(
      terminalGuiModesProvider.select((ids) => ids.contains(widget.session.id)),
      (_, enabled) {
        if (enabled) {
          _flushTextInputBuffer();
          _releaseTextInputBuffer();
          _cancelPendingHardwareTextInput();
          _inputFocusNode.unfocus();
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) => _requestFocus());
        }
      },
    );
    final settings = widget.session.terminalPreferences.applyTo(
      ref.watch(appSettingsProvider),
    );
    // 줌은 세션별(터미널 칸별)이다. 설정의 글꼴 크기는 기본값일 뿐이다.
    final fontSize = watchTerminalFontSize(ref, widget.session.id);
    final zoom = ref.read(terminalZoomProvider.notifier);
    void zoomIn() => zoom.zoomIn(widget.session.id);
    void zoomOut() => zoom.zoomOut(widget.session.id);
    void zoomReset() => zoom.reset(widget.session.id);

    // 키는 헤더 카탈로그 토큰(`retry`, `repaint`, `zoomIn`…). 칸 헤더가
    // 어떤 액션을 아이콘으로 빼고 어떤 것을 ⋮ 메뉴에 둘지 토큰으로 고른다.
    final paneActions = <String, VoidCallback>{};
    for (final token in settings.terminalHeaderItems) {
      final definition = resolveHeaderToken(token);
      final callback = switch (token) {
        // 분할 화면(칸 헤더)에서는 이전/다음 세션이 칸 조작이 아니라 그룹 조작이라
        // 좌측 세션 레일이 맡는다. 칸 메뉴에는 넣지 않는다.
        'sessionPrev' || 'sessionNext' => null,
        'retry' => widget.onRetry,
        'zoomIn' => zoomIn,
        'zoomOut' => zoomOut,
        'zoomReset' => zoomReset,
        'repaint' => _requestTerminalRepaint,
        _ => null,
      };
      if (definition != null && callback != null) {
        paneActions[token] = callback;
      }
    }
    paneActions['terminalGui'] = () =>
        openTerminalDocument(ref, widget.session.id);
    final paneHeader = widget.paneHeaderBuilder?.call(paneActions);
    Widget withPaneHeader(Widget body) => paneHeader == null
        ? body
        : Column(
            children: [
              paneHeader,
              Expanded(child: body),
            ],
          );
    switch (widget.session.status) {
      case SessionStatus.connecting:
        return withPaneHeader(_ConnectingView(onRetry: widget.onRetry));
      case SessionStatus.error:
        return withPaneHeader(
          _SessionErrorView(
            failure: widget.session.failure,
            detail: widget.session.error,
            onRetry: widget.onRetry,
            onEditHost: widget.onEditHost,
            onFallbackToCmd: widget.onFallbackToCmd,
            isPowershellFallbackAvailable: widget.isPowershellFallbackAvailable,
            onForgetHostKey: widget.onRetry == null
                ? null
                : () async {
                    final host = widget.session.host;
                    await ref
                        .read(hostKeyStoreProvider)
                        .remove(hostname: host.hostname, port: host.port);
                    if (!mounted) return;
                    ref.invalidate(knownHostListProvider);
                    widget.onRetry!();
                  },
            onRestartLocalDaemon: widget.onRetry == null
                ? null
                : _restartLocalDaemonAndRetry,
          ),
        );
      case SessionStatus.disconnected:
        final disconnectedPane = Column(
          children: [
            paneHeader ??
                _TerminalHeader(
                  session: widget.session,
                  onRetry: widget.onRetry,
                  onZoomIn: zoomIn,
                  onZoomOut: zoomOut,
                  onZoomReset: zoomReset,
                  onRepaint: _requestTerminalRepaint,
                ),
            if (widget.session.fellBackToDirectSsh)
              _DirectSshFallbackNotice(onEditHost: widget.onEditHost),
            if (widget.session.resumePending)
              _ResumePendingNotice(
                onResume: () => ref
                    .read(sessionManagerProvider.notifier)
                    .resumeRestoredSession(widget.session.id),
                onResumeAll: () => ref
                    .read(sessionManagerProvider.notifier)
                    .resumeAllRestoredSessions(),
              ),
            Expanded(
              child: TerminalGuiSurface(
                terminalInputActivity: _replyInputActivity,
                session: widget.session,
                theme: settings.resolvedTerminalTheme,
                fontSize: fontSize,
                onReplyOverlayOpened: _prepareReplyOverlayInput,
                onReplyOverlayClosed: _requestFocus,
                terminal: Stack(
                  children: [
                    TerminalView(
                      widget.session.engine.terminal,
                      key: _terminalViewKey,
                      controller: _terminalController,
                      scrollController: _terminalScrollController,
                      readOnly: true,
                      hardwareKeyboardOnly: true,
                      resizeDebounce: context.isCompact
                          ? const Duration(milliseconds: 150)
                          : Duration.zero,
                      theme: settings.resolvedTerminalTheme,
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                      alwaysShowCursor: false,
                      textStyle: TerminalStyle(
                        fontSize: fontSize,
                        height: settings.terminalLineHeight,
                        fontFamily: settings.terminalFontFamily,
                        fontFamilyFallback: settings.fontFallback,
                      ),
                    ),
                    const Positioned(
                      top: 12,
                      right: 12,
                      child: _DisconnectedBadge(),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
        return _physicalInputScope(disconnectedPane, settings);
      case SessionStatus.connected:
        final pane = Column(
          children: [
            paneHeader ??
                _TerminalHeader(
                  session: widget.session,
                  onRetry: widget.onRetry,
                  onZoomIn: zoomIn,
                  onZoomOut: zoomOut,
                  onZoomReset: zoomReset,
                  onRepaint: _requestTerminalRepaint,
                ),
            if (widget.session.fellBackToDirectSsh)
              _DirectSshFallbackNotice(onEditHost: widget.onEditHost),
            if (widget.session.host.isLocalShell)
              SessionRecoveryNotice(
                sessionId: widget.session.id,
                onRunCommand: (command) {
                  widget.session.engine.terminal.textInput('$command\r');
                  _requestFocus();
                },
              ),
            Expanded(
              child: TerminalGuiSurface(
                terminalInputActivity: _replyInputActivity,
                session: widget.session,
                theme: settings.resolvedTerminalTheme,
                fontSize: fontSize,
                onReplyOverlayOpened: _prepareReplyOverlayInput,
                onReplyOverlayClosed: _requestFocus,
                terminal: CallbackShortcuts(
                  bindings: _terminalShortcutCallbacks(
                    settings: settings,
                    zoomIn: zoomIn,
                    zoomOut: zoomOut,
                    zoomReset: zoomReset,
                  ),
                  child: Shortcuts.manager(
                    debugLabel: 'Terminal input shortcuts',
                    manager: _terminalShortcutManager,
                    child: Stack(
                      children: [
                        Listener(
                          onPointerDown: _handlePointerDown,
                          onPointerMove: _handlePointerMove,
                          onPointerUp: _handlePointerUp,
                          onPointerCancel: _handlePointerUp,
                          child: GestureDetector(
                            behavior: HitTestBehavior.deferToChild,
                            onTap: () {
                              _disableSelectionMode(clearSelection: true);
                              _requestFocus();
                            },
                            child: TerminalView(
                              widget.session.engine.terminal,
                              key: _terminalViewKey,
                              controller: _terminalController,
                              scrollController: _terminalScrollController,
                              onDoubleTap: _handleConfiguredDoubleTap,
                              readOnly: true,
                              tapInputMode: touchControl && !guiMode,
                              // 마우스 추적을 켠 TUI(OpenCode 등)는 데스크톱
                              // 클릭·더블클릭을 프로그램이 직접 처리한다.
                              mouseClickInput: true,
                              hardwareKeyboardOnly: true,
                              resizeDebounce: context.isCompact
                                  ? const Duration(milliseconds: 150)
                                  : Duration.zero,
                              theme: settings.resolvedTerminalTheme,
                              padding: const EdgeInsets.fromLTRB(
                                14,
                                10,
                                14,
                                12,
                              ),
                              alwaysShowCursor: true,
                              onTouchSelectionChanged:
                                  _handleTouchSelectionChanged,
                              onSecondaryTapDown: settings.rightClickPaste
                                  ? (_, _) =>
                                        unawaited(_pasteClipboardText(context))
                                  : null,
                              textStyle: TerminalStyle(
                                fontSize: fontSize,
                                height: settings.terminalLineHeight,
                                fontFamily: settings.terminalFontFamily,
                                fontFamilyFallback: settings.fontFallback,
                              ),
                            ),
                          ),
                        ),
                        TerminalNativeTextInput(
                          controller: _inputController,
                          focusNode: _inputFocusNode,
                          enabled: !_guiEnabled,
                          canInsert: _canInsertRetainedAndroidCharacter,
                          child: _TerminalImeInputLayer(
                            editableTextKey: _editableTextKey,
                            controller: _inputController,
                            focusNode: _inputFocusNode,
                            fontSize: fontSize,
                            fontFamily: settings.terminalFontFamily,
                            fontFallback: settings.fontFallback,
                            onSubmitted: _handleImeSubmit,
                            onWindowsEdit: _acceptWindowsEdit,
                            onContentInserted: _handleContentInserted,
                          ),
                        ),
                        _buildComposingOverlay(settings, fontSize),
                        // 선택 모드: 드래그를 가로채 마우스 모드(TUI)와 무관하게
                        // 로컬 선택. 셀렉션 오버레이보다 아래에 둬 핸들 조작은 유지.
                        if (_selectionMode)
                          Positioned.fill(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onPanStart: _selectionModePanStart,
                              onPanUpdate: (d) =>
                                  _selectionModePanUpdate(d.globalPosition),
                              onPanEnd: (_) => _selectionModePanEnd(),
                              onPanCancel: _selectionModePanEnd,
                            ),
                          ),
                        // 선택 핸들·툴바는 셀 픽셀 좌표로 배치되므로 선택/스크롤
                        // 변화뿐 아니라 레이아웃 변화(패널·창 크기 조정)와 터미널
                        // 갱신(출력·reflow)에도 다시 계산해야 한다. xterm은 레이아웃
                        // 중 스크롤 오프셋을 correctBy로 조용히 바꾸기 때문에 스크롤
                        // 컨트롤러 알림만으로는 핸들이 옛 위치에 남아 하이라이트와
                        // 어긋난다. LayoutBuilder는 터미널(앞 형제) 레이아웃 뒤에
                        // 빌드되므로 보정된 오프셋을 읽는다.
                        Positioned.fill(
                          child: LayoutBuilder(
                            builder: (context, _) => ListenableBuilder(
                              listenable: Listenable.merge([
                                _terminalController,
                                _terminalScrollController,
                                _terminalChangeBridge,
                                _selectionGestureActive,
                              ]),
                              builder: (context, _) {
                                final geo = _selectionGeometry();
                                return TerminalSelectionOverlay(
                                  geometry: geo,
                                  showHandles:
                                      _lastPointerKind !=
                                      PointerDeviceKind.mouse,
                                  onPointerSignal:
                                      _forwardPointerSignalToTerminal,
                                  onHandleDragStart: _beginSelectionDrag,
                                  onHandleDragStop: _endSelectionDrag,
                                  onHandleDragBegin: (g) =>
                                      _dragSelectionEnd(g, draggingBegin: true),
                                  onHandleDragEnd: (g) => _dragSelectionEnd(
                                    g,
                                    draggingBegin: false,
                                  ),
                                  // 끌고 있는 동안에는 툴바가 고르는 글자를
                                  // 가리지 않게 숨기고, 손을 떼면 다시 띄운다.
                                  toolbar:
                                      geo == null ||
                                          _selectionGestureActive.value
                                      ? const SizedBox.shrink()
                                      : SelectionToolbar(
                                          aboveAnchorGap:
                                              (56 - geo.cellSize.height).clamp(
                                                8.0,
                                                double.infinity,
                                              ),
                                          belowAnchorGap:
                                              geo.cellSize.height + 32,
                                          anchor: Offset(
                                            (geo.begin.dx + geo.end.dx) / 2 +
                                                geo.cellSize.width / 2,
                                            geo.begin.dy < geo.end.dy
                                                ? geo.begin.dy
                                                : geo.end.dy,
                                          ),
                                          onCopy: () => unawaited(
                                            _copySelectionFromToolbar(),
                                          ),
                                          onSelectAll: _selectAll,
                                        ),
                                );
                              },
                            ),
                          ),
                        ),
                        ValueListenableBuilder<Offset?>(
                          valueListenable: _magnifierFocus,
                          builder: (context, focus, _) => focus == null
                              ? const SizedBox.shrink()
                              : _SelectionMagnifier(focus: focus),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
        return _physicalInputScope(pane, settings);
    }
  }
}

/// 터치로 선택할 때 손가락에 가려진 글자를 손가락 위에 확대해 보여 준다.
/// [focus]는 터미널 로컬 좌표로 확대할 지점이다.
class _SelectionMagnifier extends StatelessWidget {
  const _SelectionMagnifier({required this.focus});

  final Offset focus;

  static const _size = Size(140, 56);
  static const _scale = 1.6;
  // 손가락 끝에 가리지 않도록 초점에서 띄우는 거리.
  static const _gap = 36.0;

  @override
  Widget build(BuildContext context) {
    // 위쪽에 자리가 없으면(화면 첫 줄 근처) 손가락 아래에 띄운다.
    final above = focus.dy - _gap - _size.height >= 0;
    final top = above ? focus.dy - _gap - _size.height : focus.dy + _gap;
    final center = Offset(focus.dx, top + _size.height / 2);
    return Positioned(
      key: const ValueKey('sel-magnifier'),
      left: focus.dx - _size.width / 2,
      top: top,
      child: IgnorePointer(
        child: RawMagnifier(
          size: _size,
          magnificationScale: _scale,
          focalPointOffset: focus - center,
          decoration: MagnifierDecoration(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: const BorderSide(color: VibeColors.accent),
            ),
            shadows: const [
              BoxShadow(
                color: Color(0x66000000),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 진단 전용: `flutter/textinput` 채널 호출을 기록하고 그대로 전달한다.
class _TracingTextInputChannel extends MethodChannel {
  _TracingTextInputChannel(this._trace)
    : super(SystemChannels.textInput.name, SystemChannels.textInput.codec);

  final void Function(String message) _trace;

  static const _tracedMethods = {
    'TextInput.setEditingState',
    'TextInput.setClient',
    'TextInput.clearClient',
    'TextInput.show',
    'TextInput.hide',
    'TextInput.finishAutofillContext',
  };

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) {
    if (_tracedMethods.contains(method)) {
      final args = method == 'TextInput.setClient' ? '' : ' $arguments';
      _trace('channel -> $method$args');
    }
    return super.invokeMethod<T>(method, arguments);
  }

  @override
  void setMethodCallHandler(
    Future<dynamic> Function(MethodCall call)? handler,
  ) {
    if (handler == null) {
      super.setMethodCallHandler(null);
      return;
    }
    super.setMethodCallHandler((call) {
      if (call.method != 'TextInputClient.updateEditingStateWithDeltas') {
        final args = call.arguments;
        final state = args is List && args.length > 1 ? args[1] : args;
        _trace('channel <- ${call.method} $state');
      }
      return handler(call);
    });
  }
}

class _TerminalImeInputLayer extends StatelessWidget {
  const _TerminalImeInputLayer({
    required this.editableTextKey,
    required this.controller,
    required this.focusNode,
    required this.fontSize,
    required this.fontFamily,
    required this.fontFallback,
    required this.onSubmitted,
    required this.onWindowsEdit,
    required this.onContentInserted,
  });

  final GlobalKey<EditableTextState> editableTextKey;
  final TextEditingController controller;
  final FocusNode focusNode;
  final double fontSize;
  final String fontFamily;
  final List<String> fontFallback;
  final ValueChanged<String> onSubmitted;
  final bool Function(String text, VoidCallback updateEditor) onWindowsEdit;
  final ValueChanged<KeyboardInsertedContent> onContentInserted;

  @override
  Widget build(BuildContext context) {
    final height = (fontSize * 1.35).clamp(18.0, 40.0);
    final createEditor = TerminalNativeIme.platformSupported
        ? _WindowsTerminalEditor.new
        : EditableText.new;

    return Positioned(
      left: 14,
      top: 10,
      width: 320,
      height: height,
      child: IgnorePointer(
        child: ClipRect(
          child: createEditor(
            key: editableTextKey,
            controller: controller,
            focusNode: focusNode,
            autofocus: !context.isCompact,
            style: TextStyle(
              color: const Color(0x01000000),
              fontSize: fontSize,
              height: 1.25,
              fontFamily: fontFamily,
              fontFamilyFallback: fontFallback,
            ),
            rendererIgnoresPointer: true,
            enableInteractiveSelection: false,
            selectionColor: Colors.transparent,
            showCursor: false,
            cursorWidth: 0,
            cursorColor: Colors.transparent,
            backgroundCursorColor: Colors.transparent,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.done,
            // onEditingComplete를 직접 제공하면 기본 동작(포커스 해제 → 키보드 닫힘)이
            // 일어나지 않아, 엔터 후에도 키보드가 유지된다(깜빡임 방지).
            onEditingComplete: () => onSubmitted(''),
            autocorrect: false,
            // Android maps suggestions=false to VISIBLE_PASSWORD as well as
            // NO_SUGGESTIONS, which can restrict Korean/other IME languages.
            // Keep normal text input while disabling correction and learning.
            enableSuggestions: defaultTargetPlatform == TargetPlatform.android,
            enableIMEPersonalizedLearning:
                defaultTargetPlatform != TargetPlatform.android,
            maxLines: 1,
            scrollPadding: EdgeInsets.zero,
            contentInsertionConfiguration: ContentInsertionConfiguration(
              allowedMimeTypes: kImageInsertionMimeTypes,
              onContentInserted: onContentInserted,
            ),
          ),
        ),
      ),
    );
  }
}

class _WindowsTerminalEditor extends EditableText {
  _WindowsTerminalEditor({
    super.key,
    required super.controller,
    required super.focusNode,
    required super.style,
    required super.cursorColor,
    required super.backgroundCursorColor,
    super.autofocus,
    super.rendererIgnoresPointer,
    super.enableInteractiveSelection,
    super.selectionColor,
    super.showCursor,
    super.cursorWidth,
    super.keyboardType,
    super.textInputAction,
    super.onEditingComplete,
    super.autocorrect,
    super.enableSuggestions,
    super.enableIMEPersonalizedLearning,
    super.maxLines,
    super.scrollPadding,
    super.contentInsertionConfiguration,
  });

  @override
  EditableTextState createState() => _WindowsTerminalEditorState();
}

class _WindowsTerminalEditorState extends EditableTextState
    implements DeltaTextInputClient {
  @override
  TextInputConfiguration get textInputConfiguration =>
      super.textInputConfiguration.copyWith(enableDeltaModel: true);

  @override
  void updateEditingValueWithDeltas(List<TextEditingDelta> deltas) {
    final layer = context
        .findAncestorWidgetOfExactType<_TerminalImeInputLayer>()!;
    for (final delta in deltas) {
      final current = widget.controller.value;
      // 커서 알림의 오프셋은 oldText 기준이다. 이를 다른 문서에 적용하면
      // delta.apply가 예전 문자열까지 복원해 터미널에 삭제 키를 보낸다.
      if (delta is TextEditingDeltaNonTextUpdate &&
          delta.oldText != current.text &&
          delta.composing.isCollapsed &&
          current.composing.isCollapsed) {
        continue;
      }
      final next = delta.apply(current);
      void updateEditor() => updateEditingValue(next);
      // TextHook도 숨은 편집기에 선택 범위가 있으면 replacement로 온다.
      // 그 선택 범위는 원격 터미널에서 사용자가 지울 범위가 아니다.
      final committed = switch (delta) {
        TextEditingDeltaInsertion(:final textInserted) => textInserted,
        TextEditingDeltaReplacement(:final replacementText)
            when current.composing.isCollapsed =>
          replacementText,
        // Flutter는 선택 범위가 짧아진 갱신도 삭제로 분류한다. 네이티브
        // 조합과 실제 Backspace를 별도로 받는 경우에는 로컬 편집만 반영한다.
        TextEditingDeltaDeletion() when current.composing.isCollapsed => '',
        _ => null,
      };
      if (committed != null &&
          delta.composing.isCollapsed &&
          layer.onWindowsEdit(committed, updateEditor)) {
        continue;
      }
      updateEditor();
    }
  }
}

class _DisconnectedBadge extends StatelessWidget {
  const _DisconnectedBadge();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: VibeColors.surface.withValues(alpha: 0.92),
        border: Border.all(color: VibeColors.borderSoft),
        borderRadius: BorderRadius.circular(6),
      ),
      child: const Padding(
        padding: EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.link_off,
              size: 16,
              color: VibeColors.statusDisconnected,
            ),
            SizedBox(width: 6),
            Text('연결이 종료되었습니다'),
          ],
        ),
      ),
    );
  }
}

class _TerminalShortcutManager extends ShortcutManager {
  _TerminalShortcutManager({required this.onTerminalKey})
    : super(shortcuts: const <ShortcutActivator, Intent>{});

  final KeyEventResult Function(BuildContext context, KeyEvent event)
  onTerminalKey;

  @override
  KeyEventResult handleKeypress(BuildContext context, KeyEvent event) {
    final result = onTerminalKey(context, event);
    if (result != KeyEventResult.ignored) {
      return result;
    }
    return super.handleKeypress(context, event);
  }
}

/// 화면 텍스트 스냅샷 시트: 표준 [SelectableText]로 선택/복사하고 전체 복사도 제공.
class _CopySheet extends StatelessWidget {
  const _CopySheet({
    required this.text,
    required this.fontFamily,
    required this.fontFallback,
  });

  final String text;
  final String fontFamily;
  final List<String> fontFallback;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return SizedBox(
      height: media.size.height * 0.8,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    '화면 텍스트 — 길게 눌러 선택·복사',
                    style: TextStyle(
                      color: VibeColors.onSurface,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: text));
                    if (context.mounted) Navigator.of(context).pop();
                  },
                  icon: const Icon(Icons.copy_all, size: 18),
                  label: const Text('모두 복사'),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: VibeColors.borderSoft),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SelectableText(
                  text,
                  style: TextStyle(
                    color: VibeColors.onSurface,
                    fontSize: 13,
                    height: 1.3,
                    fontFamily: fontFamily,
                    fontFamilyFallback: fontFallback,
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

/// 자동 재연결이 진행 중인 화면. 네트워크가 반쯤 죽어 연결 시도가 오래
/// 걸리는 동안에도 사용자가 즉시 "다시 연결"로 새 연결을 시작할 수 있다.
class _ConnectingView extends StatelessWidget {
  const _ConnectingView({this.onRetry});

  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          const Text(
            '연결 중…',
            style: TextStyle(color: VibeColors.onSurfaceMuted, fontSize: 13),
          ),
          if (onRetry != null) ...[
            const SizedBox(height: 12),
            TextButton.icon(
              key: const ValueKey('connecting-retry'),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('다시 연결'),
            ),
          ],
        ],
      ),
    );
  }
}

/// 앱 시작 복원 뒤 아직 연결을 시작하지 않은 원격 탭에 띄우는 안내.
class _ResumePendingNotice extends ConsumerWidget {
  const _ResumePendingNotice({
    required this.onResume,
    required this.onResumeAll,
  });

  final VoidCallback onResume;
  final VoidCallback onResumeAll;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pendingCount = ref.watch(
      sessionManagerProvider.select(
        (sessions) => sessions.where((s) => s.resumePending).length,
      ),
    );
    return Container(
      key: const ValueKey('resume-pending-notice'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: VibeColors.accent.withValues(alpha: 0.10),
        border: const Border(bottom: BorderSide(color: VibeColors.accent)),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          const Icon(
            Icons.pause_circle_outline,
            size: 18,
            color: VibeColors.accent,
          ),
          const Text(
            '앱을 다시 시작했습니다. 이 탭은 연결을 재개할 때까지 기다립니다.',
            style: TextStyle(
              color: VibeColors.onSurfaceMuted,
              fontSize: 12,
              height: 1.35,
            ),
          ),
          FilledButton.tonalIcon(
            key: const ValueKey('resume-session'),
            onPressed: onResume,
            icon: const Icon(Icons.play_arrow, size: 16),
            label: const Text('연결 재개'),
          ),
          if (pendingCount > 1)
            TextButton(
              key: const ValueKey('resume-all-sessions'),
              onPressed: onResumeAll,
              child: Text('모두 연결 재개 ($pendingCount)'),
            ),
        ],
      ),
    );
  }
}

class _DirectSshFallbackNotice extends StatelessWidget {
  const _DirectSshFallbackNotice({this.onEditHost});

  final VoidCallback? onEditHost;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('direct-ssh-fallback-notice'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: VibeColors.warning.withValues(alpha: 0.12),
        border: const Border(bottom: BorderSide(color: VibeColors.warning)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: VibeColors.warning,
          ),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'tmux가 없어 일반 SSH로 연결했습니다. 연결이 끊기거나 앱을 '
              '다시 시작하면 이 작업은 복원되지 않습니다.',
              style: TextStyle(
                color: VibeColors.onSurfaceMuted,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
          if (onEditHost != null)
            IconButton(
              tooltip: '호스트 설정 열기',
              onPressed: onEditHost,
              icon: const Icon(Icons.settings_outlined, size: 18),
              color: VibeColors.warning,
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }
}

class _TerminalHeader extends ConsumerWidget {
  const _TerminalHeader({
    required this.session,
    required this.onRetry,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onZoomReset,
    required this.onRepaint,
  });

  final SessionInfo session;
  final VoidCallback? onRetry;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onZoomReset;
  final VoidCallback onRepaint;

  Color get _statusColor => switch (session.status) {
    SessionStatus.connecting => VibeColors.statusConnecting,
    SessionStatus.connected => VibeColors.statusConnected,
    SessionStatus.disconnected => VibeColors.statusDisconnected,
    SessionStatus.error => VibeColors.statusError,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 세션이 2개 이상일 때만 세션 전환(위/아래) 버튼을 활성화한다. 목록 전체를
    // 구독하면 아무 세션의 상태·제목이 바뀔 때마다 모든 탭 헤더가 다시 빌드된다.
    final canSwitchSession = ref.watch(
      sessionManagerProvider.select((sessions) => sessions.length > 1),
    );
    final items = ref.watch(
      appSettingsProvider.select((s) => s.terminalHeaderItems),
    );
    final compact = context.isCompact;
    final iconSize = compact ? 18.0 : 16.0;

    // 토큰 하나를 헤더 아이콘 버튼으로. 알 수 없는 토큰은 null로 건너뛴다.
    Widget? headerItem(String token) {
      final def = resolveHeaderToken(token);
      if (def == null) return null;
      final onTap = switch (token) {
        'sessionPrev' =>
          canSwitchSession ? () => cycleActiveSession(ref, -1) : null,
        'sessionNext' =>
          canSwitchSession ? () => cycleActiveSession(ref, 1) : null,
        'retry' => onRetry,
        'zoomIn' => onZoomIn,
        'zoomOut' => onZoomOut,
        'zoomReset' => onZoomReset,
        'repaint' => onRepaint,
        _ => null,
      };
      return IconButton(
        tooltip: def.label,
        onPressed: onTap,
        icon: Icon(def.icon ?? Icons.help_outline, size: iconSize),
      );
    }

    return Container(
      // 데스크톱은 터미널에 자리를 더 주려고 낮게, 터치 기기는 누르기 쉽게 둔다.
      height: compact ? 44 : 32,
      decoration: const BoxDecoration(
        color: VibeColors.surface,
        border: Border(bottom: BorderSide(color: VibeColors.borderSoft)),
      ),
      padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 10),
      child: IconButtonTheme(
        data: compact ? IconButtonTheme.of(context) : compactPaneIconButtons,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // 데스크톱 좌측 묶음의 고정 폭(상태점 8 + 간격 10). 액션 상한에서 이만큼을
            // 남겨 두지 않으면 좌측 Row가 0에 가까운 폭을 받아 대신 넘친다.
            const leadingMinWidth = 18.0;
            final actionsMaxWidth =
                (constraints.maxWidth -
                        (context.isCompact ? 0.0 : leadingMinWidth))
                    .clamp(0.0, double.infinity);
            return Row(
              children: [
                // 모바일은 AppBar가 이미 세션명을 보여주므로, 여기서는 세션명·상태점
                // 대신 연결 지속 시간(상태는 글자 색)으로 대체한다.
                // 데스크톱은 AppBar가 없으므로 상태점 + 세션명을 유지한다.
                //
                // 좌측 묶음을 Expanded 하나로 모아 두면 Row의 비-flex 자식이 우측
                // 액션뿐이라, 아래 상한만으로 넘침을 막을 수 있다.
                Expanded(
                  child: context.isCompact
                      ? _SessionStatusLine(session: session)
                      : Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: _statusColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                session.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: VibeColors.onSurface,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                ),
                // 우측 액션이 헤더 폭을 넘으면 가로 스크롤되도록 감싼다(모바일 대응).
                //
                // Row의 비-flex 자식은 주축 제약이 무한이어서 스크롤 뷰가 내용 폭을
                // 그대로 가져간다. 액션이 늘어나면 Expanded가 0이 되고도 헤더를
                // 넘치므로, 헤더 안쪽 폭을 상한으로 걸어 넘침 대신 스크롤로 흐르게 한다.
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: actionsMaxWidth),
                  child: _HeaderActions(
                    children: [
                      if (!items.contains('retry')) ...[
                        TerminalTouchModeButton(
                          sessionId: session.id,
                          enabled: session.status == SessionStatus.connected,
                          iconSize: iconSize,
                        ),
                        TerminalGuiModeButton(
                          sessionId: session.id,
                          iconSize: iconSize,
                        ),
                      ],
                      for (final token in items) ...[
                        if (token == 'retry') ...[
                          TerminalTouchModeButton(
                            sessionId: session.id,
                            enabled: session.status == SessionStatus.connected,
                            iconSize: iconSize,
                          ),
                          TerminalGuiModeButton(
                            sessionId: session.id,
                            iconSize: iconSize,
                          ),
                        ],
                        ?headerItem(token),
                      ],
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 헤더 우측 액션들을 묶고, 폭이 부족하면 가로 스크롤되게 한다.
class _HeaderActions extends StatelessWidget {
  const _HeaderActions({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}

/// 헤더 좌측에 연결 지속 시간(uptime)을 라이브로 표시한다.
/// connected가 아니면 상태 텍스트를 보여주며, 글자 색으로 상태를 나타낸다.
class _SessionStatusLine extends StatefulWidget {
  const _SessionStatusLine({required this.session});

  final SessionInfo session;

  @override
  State<_SessionStatusLine> createState() => _SessionStatusLineState();
}

class _SessionStatusLineState extends State<_SessionStatusLine> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(_SessionStatusLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  /// connected일 때만 주기적으로 uptime을 갱신한다.
  void _syncTicker() {
    final shouldRun = widget.session.status == SessionStatus.connected;
    if (shouldRun && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 10), (_) {
        // 분할 덱은 보이지 않는 세션을 Offstage+TickerMode(false)로 살려 둔다.
        // 그 세션의 uptime까지 10초마다 다시 그리면 세션 수만큼 리빌드가 쌓인다.
        // 다시 보일 때 어차피 헤더가 재빌드되므로 건너뛴다.
        if (mounted && TickerMode.valuesOf(context).enabled) setState(() {});
      });
    } else if (!shouldRun && _ticker != null) {
      _ticker!.cancel();
      _ticker = null;
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Color get _color => switch (widget.session.status) {
    SessionStatus.connecting => VibeColors.statusConnecting,
    SessionStatus.connected => VibeColors.statusConnected,
    SessionStatus.disconnected => VibeColors.statusDisconnected,
    SessionStatus.error => VibeColors.statusError,
  };

  String _label() {
    switch (widget.session.status) {
      case SessionStatus.connecting:
        return '연결 중…';
      case SessionStatus.disconnected:
        return widget.session.resumePending ? '연결 대기' : '연결 종료됨';
      case SessionStatus.error:
        return '연결 오류';
      case SessionStatus.connected:
        final since = widget.session.connectedAt;
        if (since == null) return '연결됨';
        return _formatUptime(DateTime.now().difference(since));
    }
  }

  static String _formatUptime(Duration d) {
    if (d.inSeconds < 60) return '방금 연결됨';
    if (d.inMinutes < 60) return '${d.inMinutes}분 연결됨';
    final hours = d.inHours;
    final minutes = d.inMinutes % 60;
    if (minutes == 0) return '$hours시간 연결됨';
    return '$hours시간 $minutes분 연결됨';
  }

  @override
  Widget build(BuildContext context) {
    return Text(
      _label(),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: _color,
        fontWeight: FontWeight.w600,
        fontSize: 12,
      ),
    );
  }
}

class _SessionErrorView extends StatelessWidget {
  const _SessionErrorView({
    required this.failure,
    required this.detail,
    required this.onRetry,
    required this.onEditHost,
    required this.onFallbackToCmd,
    required this.isPowershellFallbackAvailable,
    this.onForgetHostKey,
    this.onRestartLocalDaemon,
  });

  final Failure? failure;
  final String? detail;
  final VoidCallback? onRetry;
  final VoidCallback? onEditHost;
  final VoidCallback? onFallbackToCmd;
  final bool isPowershellFallbackAvailable;
  final VoidCallback? onForgetHostKey;
  final VoidCallback? onRestartLocalDaemon;

  String get _title => switch (failure) {
    LocalShellMissingExecutableFailure() => '로컬 셸 실행 파일 누락',
    LocalDaemonUnresponsiveFailure() => '로컬 daemon이 응답하지 않습니다',
    AuthFailure() => '인증에 실패했습니다',
    HostKeyMismatchFailure() => '호스트 키가 변경되었습니다',
    NetworkFailure() => '네트워크 연결에 실패했습니다',
    KubernetesFailure() => 'Kubernetes 경유 연결에 실패했습니다',
    RemoteSessionFailure() => '작업 이어가기를 시작하지 못했습니다',
    StorageFailure() => '자격증명 저장소를 읽지 못했습니다',
    JumpChainFailure() => 'Jump 호스트 체인 오류',
    UnknownFailure() || null => '연결에 실패했습니다',
  };

  String get _message => switch (failure) {
    LocalShellMissingExecutableFailure(
      shellLabel: final missingShellLabel,
      executable: final executable,
      guidance: final guidance,
    ) =>
      '로컬 셸 [$missingShellLabel]를 시작할 실행 파일을 찾지 못했습니다.\n'
          '$executable\n'
          '$guidance',
    LocalDaemonUnresponsiveFailure(:final pid) =>
      '로컬 작업을 맡은 daemon(pid $pid)이 실행 중이지만 응답하지 않아 '
          '새 로컬 셸도 시작할 수 없습니다. daemon을 재시작하면 복구되며, '
          '그 daemon에서 실행 중이던 로컬 셸은 모두 종료됩니다.',
    AuthFailure() => '사용자명, 비밀번호 또는 인증 방식을 확인하세요.',
    HostKeyMismatchFailure() =>
      '서버 신원이 저장된 호스트 키와 다릅니다. 서버 변경 여부를 확인한 뒤 다시 시도하세요.',
    NetworkFailure() => '주소, 포트, 네트워크 상태와 SSH 서버 실행 여부를 확인하세요.',
    KubernetesFailure(:final message) => _kubernetesGuidance(message),
    RemoteSessionFailure() => '서버에 tmux를 설치하거나 호스트 설정에서 작업 이어가기를 꺼 주세요.',
    StorageFailure() => '저장된 자격증명을 읽을 수 없습니다. 비밀번호를 다시 저장하세요.',
    JumpChainFailure() => 'Jump 호스트 설정을 확인한 뒤 다시 연결하세요.',
    UnknownFailure() || null => '설정을 확인한 뒤 다시 연결하세요.',
  };

  String _kubernetesGuidance(String message) {
    if (message.contains('final SSH host or port is empty')) {
      final defaultContainerNote = message.contains('Default container ')
          ? ' 상세의 “Default container …” 문구는 kubectl이 Pod의 기본 컨테이너를 골랐다는 안내입니다.'
          : '';
      return 'Pod 안에서 릴레이가 실행됐지만 최종 SSH 주소 또는 포트가 전달되지 않아 '
          'SSH 연결을 시작하지 못했습니다.$defaultContainerNote '
          '호스트 설정의 “최종 SSH 대상” 주소와 포트를 저장한 뒤 다시 시도하세요. '
          '값이 이미 맞다면 앱의 릴레이 명령 전달 오류일 수 있으니 최신 버전으로 업데이트하세요. '
          '이 단계에서는 최종 SSH 사용자 인증이 아직 시작되지 않았습니다.';
    }
    return '선택한 게이트웨이의 kubectl과 kubeconfig로 Pod에 접근한 뒤, '
        '이 호스트 프로필의 사용자명·인증 방식으로 최종 SSH에 접속합니다. '
        'SSH 게이트웨이를 선택했다면 해당 SSH 프로필에도 먼저 인증해야 합니다. '
        '상세 오류에서 실패한 단계를 확인하세요.';
  }

  @override
  Widget build(BuildContext context) {
    final errorDetail = detail;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                failure is HostKeyMismatchFailure
                    ? Icons.security
                    : Icons.error_outline,
                size: 36,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 16),
              Text(_title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(_message),
              if (errorDetail != null && errorDetail.isNotEmpty) ...[
                const SizedBox(height: 12),
                SelectableText(
                  errorDetail,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 20),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (failure is LocalShellMissingExecutableFailure &&
                      isPowershellFallbackAvailable &&
                      onFallbackToCmd != null)
                    FilledButton.icon(
                      onPressed: onFallbackToCmd,
                      icon: const Icon(Icons.compare_arrows),
                      label: const Text('CMD로 전환 후 다시 시도'),
                    ),
                  if (failure is LocalShellMissingExecutableFailure)
                    OutlinedButton.icon(
                      onPressed: () => Clipboard.setData(
                        ClipboardData(
                          text: (failure as LocalShellMissingExecutableFailure)
                              .executable,
                        ),
                      ),
                      icon: const Icon(Icons.content_copy),
                      label: const Text('실행 파일 경로 복사'),
                    ),
                  if (failure is LocalDaemonUnresponsiveFailure &&
                      onRestartLocalDaemon != null)
                    FilledButton.icon(
                      onPressed: onRestartLocalDaemon,
                      icon: const Icon(Icons.restart_alt),
                      label: const Text('daemon 재시작 후 다시 시도'),
                    ),
                  if (failure is HostKeyMismatchFailure &&
                      onForgetHostKey != null)
                    OutlinedButton.icon(
                      onPressed: onForgetHostKey,
                      icon: const Icon(Icons.delete_sweep_outlined),
                      label: const Text('저장된 키 삭제 후 다시 시도'),
                    ),
                  if (onRetry != null)
                    FilledButton.icon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh),
                      label: const Text('다시 시도'),
                    ),
                  if (onEditHost != null)
                    OutlinedButton.icon(
                      onPressed: onEditHost,
                      icon: const Icon(Icons.tune),
                      label: const Text('호스트 수정'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChangeBridge extends ChangeNotifier {
  void bump() => notifyListeners();
}

/// 터미널 셀 → 좌표 변환기. [localOf]는 TerminalView(=오버레이 Stack) 기준,
/// [globalOf]는 화면 전역 좌표다.
class _TerminalCellGrid {
  const _TerminalCellGrid({
    required this.cellSize,
    required this.globalOf,
    required this.localOf,
  });

  final Size cellSize;
  final Offset Function(CellOffset cell) globalOf;
  final Offset Function(CellOffset cell) localOf;
}

enum _HangulTransition { update, finished, newContext }
