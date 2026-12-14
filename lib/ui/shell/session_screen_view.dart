import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../app/theme.dart';
import '../../session/session.dart';
import '../../settings/app_settings.dart';
import '../../state/providers.dart';

/// 대화창 안에서 세션 터미널 화면을 보여 주는 방식.
enum SessionScreenMode {
  /// 보이지 않는다.
  off,

  /// 대화 위에 떠 있는 작은 창. 끌어서 옮기고 모서리로 크기를 바꾼다.
  floating,

  /// 대화창 위·왼쪽·오른쪽에 붙는다([SessionScreenLayout.dock]). 경계를 끌어
  /// 크기를 바꾼다.
  docked;

  String get label => switch (this) {
    SessionScreenMode.off => '화면 숨기기',
    SessionScreenMode.floating => '떠 있는 화면',
    SessionScreenMode.docked => '고정',
  };

  IconData get icon => switch (this) {
    SessionScreenMode.off => Icons.visibility_off_outlined,
    SessionScreenMode.floating => Icons.picture_in_picture_alt_outlined,
    SessionScreenMode.docked => Icons.view_agenda_outlined,
  };
}

/// 고정한 화면이 붙는 쪽. 왼쪽·오른쪽은 세로로 긴 화면이 된다.
enum SessionScreenDock {
  top,
  left,
  right;

  bool get vertical => this != SessionScreenDock.top;

  String get label => switch (this) {
    SessionScreenDock.top => '위에 고정',
    SessionScreenDock.left => '왼쪽에 고정',
    SessionScreenDock.right => '오른쪽에 고정',
  };

  IconData get icon => switch (this) {
    SessionScreenDock.top => Icons.view_agenda_outlined,
    SessionScreenDock.left => Icons.vertical_split_outlined,
    SessionScreenDock.right => Icons.view_sidebar_outlined,
  };
}

/// 미니 화면에 터미널을 맞추는 방법.
enum SessionScreenFit {
  /// 창 프레임을 빈 곳 없이 꽉 채운다. 넘치는 쪽은 커서가 있는 곳을 따라가고
  /// [SessionScreenLayout.zoom]으로 더 확대할 수 있다.
  fill,

  /// 터미널 전체가 들어가게 줄인다. 창과 비율이 다르면 남는 곳이 생긴다.
  whole,
}

@immutable
class SessionScreenLayout {
  const SessionScreenLayout({
    this.mode = SessionScreenMode.off,
    this.fit = SessionScreenFit.fill,
    this.zoom = 1,
    this.dock = SessionScreenDock.top,
    this.dockedHeight = 220,
    this.dockedWidth = 300,
    this.floatingOffset,
    this.floatingSize = const Size(340, 230),
    this.interactive = false,
  });

  final SessionScreenMode mode;
  final SessionScreenFit fit;

  /// 폭 맞춤 기준 배율. 1이면 폭에 꼭 맞고, 1보다 작으면 전체 보기 쪽으로
  /// 줄어든다(전체 보기보다 작아지지는 않는다).
  final double zoom;
  final SessionScreenDock dock;

  /// 위에 고정했을 때의 높이.
  final double dockedHeight;

  /// 왼쪽·오른쪽에 고정했을 때의 폭.
  final double dockedWidth;

  /// 떠 있는 창의 왼쪽 위 위치. null이면 오른쪽 위 모서리에 둔다.
  final Offset? floatingOffset;
  final Size floatingSize;

  /// 미니 화면에서 바로 입력할 수 있는지. 끄면 읽기 전용으로 끌어서 둘러본다.
  final bool interactive;

  static const minDockedHeight = 90.0;
  static const minDockedWidth = 160.0;
  static const minFloatingSize = Size(230, 120);
  static const maxZoom = 4.0;

  SessionScreenLayout copyWith({
    SessionScreenMode? mode,
    SessionScreenFit? fit,
    double? zoom,
    SessionScreenDock? dock,
    double? dockedHeight,
    double? dockedWidth,
    Offset? floatingOffset,
    Size? floatingSize,
    bool? interactive,
  }) => SessionScreenLayout(
    mode: mode ?? this.mode,
    fit: fit ?? this.fit,
    zoom: zoom ?? this.zoom,
    dock: dock ?? this.dock,
    dockedHeight: dockedHeight ?? this.dockedHeight,
    dockedWidth: dockedWidth ?? this.dockedWidth,
    floatingOffset: floatingOffset ?? this.floatingOffset,
    floatingSize: floatingSize ?? this.floatingSize,
    interactive: interactive ?? this.interactive,
  );
}

/// 대화창 속 터미널 화면의 배치. 세션을 바꿔도 같은 배치를 쓴다.
class SessionScreenLayoutController extends Notifier<SessionScreenLayout> {
  @override
  SessionScreenLayout build() => const SessionScreenLayout();

  void setMode(SessionScreenMode mode) => state = state.copyWith(mode: mode);

  void setDockedHeight(double height) =>
      state = state.copyWith(dockedHeight: height);

  void setDockedWidth(double width) =>
      state = state.copyWith(dockedWidth: width);

  /// [dock] 쪽에 고정한다.
  void setDock(SessionScreenDock dock) =>
      state = state.copyWith(mode: SessionScreenMode.docked, dock: dock);

  /// 지금 화면에서 전체 보기 배율 ÷ 꽉 채우기 배율(1 이하). 화면이 그릴 때마다
  /// 알려 준다.
  double _wholeRatio = 1;

  void reportWholeRatio(double ratio) => _wholeRatio = ratio.clamp(0.01, 1);

  /// 지금 보이는 배율(꽉 채우기 = 1).
  double get effectiveZoom => state.fit == SessionScreenFit.whole
      ? _wholeRatio
      : state.zoom.clamp(1, SessionScreenLayout.maxZoom);

  void setFloating({Offset? offset, Size? size}) =>
      state = state.copyWith(floatingOffset: offset, floatingSize: size);

  /// 꽉 채우기는 배율 1에서, 전체 보기는 칸에 다 들어가는 배율에서 시작한다.
  void setFit(SessionScreenFit fit) => state = state.copyWith(
    fit: fit,
    zoom: fit == SessionScreenFit.fill ? 1 : _wholeRatio,
  );

  void setInteractive(bool interactive) =>
      state = state.copyWith(interactive: interactive);

  /// 지금 보이는 배율에서 한 단계 확대·축소한다. 축소는 창을 꽉 채우는
  /// 배율에서 멈춰 빈 곳이 생기지 않는다. 전체 보기에서 확대하면 꽉 채우기로
  /// 돌아온다.
  void zoomBy(double factor) {
    if (state.fit == SessionScreenFit.whole) {
      if (factor > 1) setFit(SessionScreenFit.fill);
      return;
    }
    state = state.copyWith(
      zoom: (state.zoom * factor).clamp(1, SessionScreenLayout.maxZoom),
    );
  }
}

final sessionScreenLayoutProvider =
    NotifierProvider<SessionScreenLayoutController, SessionScreenLayout>(
      SessionScreenLayoutController.new,
    );

/// 대화 본문([child])에 세션 터미널 화면을 고정하거나 띄워 함께 보여 준다.
class SessionScreenHost extends ConsumerWidget {
  const SessionScreenHost({
    super.key,
    required this.session,
    required this.child,
  });

  final SessionInfo? session;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layout = ref.watch(sessionScreenLayoutProvider);
    final target = session;
    if (target == null || layout.mode == SessionScreenMode.off) return child;
    final controller = ref.read(sessionScreenLayoutProvider.notifier);
    return LayoutBuilder(
      builder: (context, constraints) {
        if (layout.mode == SessionScreenMode.docked) {
          return _docked(layout, target, controller, constraints);
        }
        final bounds = constraints.biggest;
        final size = _clampSize(layout.floatingSize, bounds);
        final width = size.width;
        final height = size.height;
        final offset = _clampOffset(
          layout.floatingOffset ?? Offset(bounds.width - width - 8, 8),
          Size(width, height),
          bounds,
        );
        return Stack(
          children: [
            Positioned.fill(child: child),
            Positioned(
              left: offset.dx,
              top: offset.dy,
              width: width,
              height: height,
              child: _ScreenFrame(
                key: const ValueKey('session-screen-floating'),
                session: target,
                mode: SessionScreenMode.floating,
                onMove: (delta) => controller.setFloating(
                  offset: _clampOffset(
                    offset + delta,
                    Size(width, height),
                    bounds,
                  ),
                ),
                onResize: (delta) => controller.setFloating(
                  size: _clampSize(
                    Size(width + delta.dx, height + delta.dy),
                    Size(bounds.width - offset.dx, bounds.height - offset.dy),
                  ),
                  offset: offset,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _docked(
    SessionScreenLayout layout,
    SessionInfo target,
    SessionScreenLayoutController controller,
    BoxConstraints constraints,
  ) {
    final screen = _ScreenFrame(
      key: const ValueKey('session-screen-docked'),
      session: target,
      mode: SessionScreenMode.docked,
    );
    if (!layout.dock.vertical) {
      final maxHeight = (constraints.maxHeight * 0.75).clamp(
        SessionScreenLayout.minDockedHeight,
        double.infinity,
      );
      final height = layout.dockedHeight.clamp(
        SessionScreenLayout.minDockedHeight,
        maxHeight,
      );
      return Column(
        children: [
          SizedBox(height: height, child: screen),
          _DockedResizeBar(
            axis: Axis.vertical,
            onDrag: (dy) => controller.setDockedHeight(
              (height + dy).clamp(
                SessionScreenLayout.minDockedHeight,
                maxHeight,
              ),
            ),
          ),
          Expanded(child: child),
        ],
      );
    }
    // 왼쪽·오른쪽: 대화 옆에 세로로 긴 화면을 둔다.
    final maxWidth = (constraints.maxWidth * 0.75).clamp(
      SessionScreenLayout.minDockedWidth,
      double.infinity,
    );
    final width = layout.dockedWidth.clamp(
      SessionScreenLayout.minDockedWidth,
      maxWidth,
    );
    final left = layout.dock == SessionScreenDock.left;
    final bar = _DockedResizeBar(
      axis: Axis.horizontal,
      onDrag: (dx) => controller.setDockedWidth(
        (width + (left ? dx : -dx)).clamp(
          SessionScreenLayout.minDockedWidth,
          maxWidth,
        ),
      ),
    );
    final side = SizedBox(width: width, child: screen);
    return Row(
      children: left
          ? [side, bar, Expanded(child: child)]
          : [Expanded(child: child), bar, side],
    );
  }

  static Size _clampSize(Size size, Size bounds) {
    const min = SessionScreenLayout.minFloatingSize;
    return Size(
      size.width.clamp(
        min.width,
        bounds.width.clamp(min.width, double.infinity),
      ),
      size.height.clamp(
        min.height,
        bounds.height.clamp(min.height, double.infinity),
      ),
    );
  }

  static Offset _clampOffset(Offset offset, Size size, Size bounds) => Offset(
    offset.dx.clamp(0, (bounds.width - size.width).clamp(0, double.infinity)),
    offset.dy.clamp(0, (bounds.height - size.height).clamp(0, double.infinity)),
  );
}

/// 미니 화면의 테두리와 제목줄(옮기기·전환·닫기).
class _ScreenFrame extends ConsumerWidget {
  const _ScreenFrame({
    super.key,
    required this.session,
    required this.mode,
    this.onMove,
    this.onResize,
  });

  static const titleHeight = 26.0;

  final SessionInfo session;
  final SessionScreenMode mode;
  final ValueChanged<Offset>? onMove;

  /// 떠 있는 창의 크기 조절(폭·높이 변화량).
  final ValueChanged<Offset>? onResize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.read(sessionScreenLayoutProvider.notifier);
    final layout = ref.watch(sessionScreenLayoutProvider);
    final whole = layout.fit == SessionScreenFit.whole;
    final floating = mode == SessionScreenMode.floating;
    final secondary = <(String, IconData, VoidCallback)>[
      (
        whole ? '꽉 채우기' : '전체 보기',
        whole ? Icons.crop_free : Icons.fit_screen,
        () => controller.setFit(
          whole ? SessionScreenFit.fill : SessionScreenFit.whole,
        ),
      ),
      (
        '터미널로 이동',
        Icons.open_in_new,
        () {
          ref.read(rightPanelMaximizedProvider.notifier).restore();
          ref.read(keyboardFocusRequestProvider.notifier).request();
        },
      ),
      (
        floating ? layout.dock.label : '떠 있는 화면으로',
        floating ? layout.dock.icon : SessionScreenMode.floating.icon,
        () => controller.setMode(
          floating ? SessionScreenMode.docked : SessionScreenMode.floating,
        ),
      ),
    ];
    final title = LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 300;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanUpdate: onMove == null ? null : (d) => onMove!(d.delta),
          child: MouseRegion(
            cursor: floating ? SystemMouseCursors.move : MouseCursor.defer,
            child: Container(
              height: titleHeight,
              padding: const EdgeInsets.only(left: 8),
              color: VibeColors.surfaceHigh,
              child: Row(
                children: [
                  const Icon(
                    Icons.terminal,
                    size: 13,
                    color: VibeColors.onSurfaceDim,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      session.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: VibeColors.onSurfaceMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  // 아주 좁으면 버튼 묶음을 조금 줄여 그려 제목줄이 넘치지 않게 한다.
                  ConstrainedBox(
                    // 아이콘과 이름이 보일 최소 자리(약 70px)는 남긴다.
                    constraints: BoxConstraints(
                      maxWidth: math.max(0, constraints.maxWidth - 70),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _FrameButton(
                            key: const ValueKey('session-screen-input-toggle'),
                            tooltip: layout.interactive
                                ? '입력 끄기 (보기 전용)'
                                : '이 화면에서 입력',
                            icon: layout.interactive
                                ? Icons.keyboard
                                : Icons.keyboard_outlined,
                            color: layout.interactive
                                ? VibeColors.accent
                                : null,
                            onPressed: () =>
                                controller.setInteractive(!layout.interactive),
                          ),
                          _FrameButton(
                            tooltip: '축소',
                            icon: Icons.remove,
                            onPressed: whole || layout.zoom <= 1.001
                                ? null
                                : () => controller.zoomBy(1 / 1.25),
                          ),
                          _FrameButton(
                            tooltip: '확대',
                            icon: Icons.add,
                            onPressed:
                                !whole &&
                                    layout.zoom >= SessionScreenLayout.maxZoom
                                ? null
                                : () => controller.zoomBy(1.25),
                          ),
                          // 좁으면 덜 쓰는 버튼은 ⋯ 메뉴로 접어 제목줄이 넘치지 않게 한다.
                          if (wide)
                            for (final action in secondary)
                              _FrameButton(
                                tooltip: action.$1,
                                icon: action.$2,
                                onPressed: action.$3,
                              )
                          else
                            SizedBox.square(
                              dimension: 26,
                              child: PopupMenuButton<int>(
                                tooltip: '더 보기',
                                padding: EdgeInsets.zero,
                                iconSize: 13,
                                constraints: const BoxConstraints(
                                  minWidth: 140,
                                ),
                                icon: const Icon(
                                  Icons.more_horiz,
                                  color: VibeColors.onSurfaceDim,
                                ),
                                style: IconButton.styleFrom(
                                  minimumSize: const Size(26, 26),
                                  fixedSize: const Size(26, 26),
                                ),
                                onSelected: (index) => secondary[index].$3(),
                                itemBuilder: (context) => [
                                  for (final (index, action)
                                      in secondary.indexed)
                                    PopupMenuItem(
                                      value: index,
                                      height: 34,
                                      child: Row(
                                        children: [
                                          Icon(action.$2, size: 15),
                                          const SizedBox(width: 8),
                                          Text(action.$1),
                                        ],
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          _FrameButton(
                            tooltip: '화면 숨기기',
                            icon: Icons.close,
                            onPressed: () =>
                                controller.setMode(SessionScreenMode.off),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
    return Material(
      color: VibeColors.terminal,
      elevation: floating ? 8 : 0,
      shadowColor: Colors.black,
      borderRadius: BorderRadius.circular(floating ? 8 : 0),
      clipBehavior: Clip.antiAlias,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(floating ? 8 : 0),
          // 입력 중이면 테두리로 알린다.
          border: layout.interactive
              ? Border.all(color: VibeColors.accent, width: 1.5)
              : floating
              ? Border.all(color: VibeColors.border)
              : null,
        ),
        child: Stack(
          children: [
            Column(
              children: [
                title,
                Expanded(child: SessionScreenView(session: session)),
              ],
            ),
            if (onResize case final resize?) ...[
              // 오른쪽·아래 가장자리와 오른쪽 아래 모서리로 크기를 바꾼다.
              Positioned(
                right: 0,
                top: titleHeight,
                bottom: 14,
                width: 6,
                child: _ResizeEdge(
                  key: const ValueKey('session-screen-resize-right'),
                  cursor: SystemMouseCursors.resizeLeftRight,
                  onDrag: (d) => resize(Offset(d.dx, 0)),
                ),
              ),
              Positioned(
                left: 0,
                right: 14,
                bottom: 0,
                height: 6,
                child: _ResizeEdge(
                  key: const ValueKey('session-screen-resize-bottom'),
                  cursor: SystemMouseCursors.resizeUpDown,
                  onDrag: (d) => resize(Offset(0, d.dy)),
                ),
              ),
              Positioned(
                right: 0,
                bottom: 0,
                width: 20,
                height: 20,
                child: Tooltip(
                  message: '크기 조절',
                  child: _ResizeEdge(
                    key: const ValueKey('session-screen-resize'),
                    cursor: SystemMouseCursors.resizeDownRight,
                    onDrag: resize,
                    child: const Align(
                      alignment: Alignment.bottomRight,
                      child: Padding(
                        padding: EdgeInsets.all(2),
                        child: Icon(
                          Icons.south_east,
                          size: 13,
                          color: VibeColors.onSurfaceMuted,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ResizeEdge extends StatelessWidget {
  const _ResizeEdge({
    super.key,
    required this.cursor,
    required this.onDrag,
    this.child,
  });

  final MouseCursor cursor;
  final ValueChanged<Offset> onDrag;
  final Widget? child;

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: cursor,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanUpdate: (d) => onDrag(d.delta),
      child: child,
    ),
  );
}

class _FrameButton extends StatelessWidget {
  const _FrameButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.color,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    icon: Icon(icon, size: 13),
    color: color ?? VibeColors.onSurfaceDim,
    visualDensity: VisualDensity.compact,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 26, height: 26),
  );
}

class _DockedResizeBar extends StatelessWidget {
  const _DockedResizeBar({required this.axis, required this.onDrag});

  /// [Axis.vertical]이면 위아래로 끌어 높이를, 아니면 좌우로 끌어 폭을 바꾼다.
  final Axis axis;
  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    final vertical = axis == Axis.vertical;
    return Tooltip(
      message: vertical ? '화면 높이 조절' : '화면 폭 조절',
      child: MouseRegion(
        cursor: vertical
            ? SystemMouseCursors.resizeUpDown
            : SystemMouseCursors.resizeLeftRight,
        child: GestureDetector(
          key: ValueKey(
            vertical
                ? 'session-screen-docked-resize'
                : 'session-screen-docked-resize-side',
          ),
          behavior: HitTestBehavior.opaque,
          onVerticalDragUpdate: vertical ? (d) => onDrag(d.delta.dy) : null,
          onHorizontalDragUpdate: vertical ? null : (d) => onDrag(d.delta.dx),
          child: Container(
            height: vertical ? 7 : null,
            width: vertical ? null : 7,
            color: VibeColors.surface,
            alignment: Alignment.center,
            child: Container(
              width: vertical ? 36 : 3,
              height: vertical ? 3 : 36,
              decoration: BoxDecoration(
                color: VibeColors.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 세션 터미널을 원래 행·열 그대로 그려 주어진 칸에 맞게 줄인 읽기 전용 화면.
///
/// 같은 [Terminal]을 그리지만 `autoResize`를 꺼서 PTY 크기를 바꾸지 않고,
/// 포인터·키보드 입력도 받지 않는다.
class SessionScreenView extends ConsumerStatefulWidget {
  const SessionScreenView({super.key, required this.session});

  final SessionInfo session;

  @override
  ConsumerState<SessionScreenView> createState() => _SessionScreenViewState();
}

class _SessionScreenViewState extends ConsumerState<SessionScreenView> {
  late (int, int, int, int) _size = _terminalSize();

  /// 끌어서 둘러볼 때 화면 가운데에 둔 터미널 지점(배율 1 기준 좌표). null이면
  /// 커서를 따라간다. 배율이 바뀌어도 같은 지점을 가운데에 두어 보던 곳이
  /// 유지된다.
  Offset? _anchor;

  /// 다음 그리기를 애니메이션 없이 바로 옮긴다(끌기 중).
  bool _instant = false;

  /// 칸 크기나 터미널 행·열이 바뀐 그리기는 애니메이션 없이 바로 맞춘다.
  Size? _lastView;
  (int, int)? _lastGrid;

  /// 입력 모드에서 키보드 초점을 받는다.
  final _focus = FocusNode(debugLabel: 'session-screen-input');

  Terminal get _terminal => widget.session.engine.terminal;

  /// 행·열과 커서 위치. 커서가 움직이면 따라가도록 다시 그린다.
  (int, int, int, int) _terminalSize() => (
    _terminal.viewWidth,
    _terminal.viewHeight,
    _terminal.buffer.cursorX,
    _terminal.buffer.cursorY,
  );

  @override
  void initState() {
    super.initState();
    _terminal.addListener(_onTerminalChanged);
  }

  @override
  void didUpdateWidget(SessionScreenView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.session.engine.terminal;
    if (old != _terminal) {
      old.removeListener(_onTerminalChanged);
      _terminal.addListener(_onTerminalChanged);
      _size = _terminalSize();
      _anchor = null;
    }
  }

  /// 내용 변경은 TerminalView가 직접 다시 그린다. 여기서는 행·열이나 커서가
  /// 바뀔 때만 그릴 크기와 위치를 다시 잡는다.
  void _onTerminalChanged() {
    final next = _terminalSize();
    if (next != _size && mounted) setState(() => _size = next);
  }

  @override
  void dispose() {
    _terminal.removeListener(_onTerminalChanged);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final global = ref.watch(appSettingsProvider);
    final settings = widget.session.terminalPreferences.applyTo(global);
    final layout = ref.watch(sessionScreenLayoutProvider);
    // 입력을 켜면 바로 칠 수 있게 초점을 준다. 입력 중에는 커서를 따라간다.
    ref.listen(sessionScreenLayoutProvider.select((l) => l.interactive), (
      _,
      interactive,
    ) {
      if (!interactive) return;
      setState(() => _anchor = null);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    });
    final interactive = layout.interactive;
    final style = _screenStyle(settings);
    final cell = _cellSize(style);
    final (cols, rows, cursorX, cursorY) = _size;
    final natural = Size(
      cols.clamp(1, 1000) * cell.width + _screenPadding * 2,
      rows.clamp(1, 1000) * cell.height + _screenPadding * 2,
    );
    return Semantics(
      label: '${widget.session.displayName} 터미널 화면',
      image: true,
      child: ColoredBox(
        color: settings.resolvedTerminalTheme.background,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final view = constraints.biggest;
            final widthScale = view.width / natural.width;
            final heightScale = view.height / natural.height;
            // 꽉 채우기: 가로·세로 모두 창을 덮는 배율. 창 크기를 바꾸면 이
            // 배율이 함께 바뀌어 늘 빈 곳 없이 프레임에 맞는다.
            final fillScale = math.max(widthScale, heightScale);
            final wholeScale = math.min(widthScale, heightScale);
            ref
                .read(sessionScreenLayoutProvider.notifier)
                .reportWholeRatio(wholeScale / fillScale);
            final scale = layout.fit == SessionScreenFit.whole
                ? wholeScale
                : fillScale *
                      layout.zoom.clamp(1.0, SessionScreenLayout.maxZoom);
            final content = natural * scale;
            final center = view.center(Offset.zero);
            final Offset target;
            if (!interactive && _anchor != null) {
              target = center - _anchor! * scale;
            } else {
              // 커서 줄이 아래쪽 4/5 지점에, 커서 칸이 가운데에 오게 한다.
              final focus = Offset(
                (_screenPadding + (cursorX + 0.5) * cell.width) * scale,
                (_screenPadding + (cursorY + 1) * cell.height) * scale,
              );
              target = Offset(
                view.width / 2 - focus.dx,
                view.height * 0.8 - focus.dy,
              );
            }
            final origin = _clampOrigin(target, content, view);
            final grid = (cols, rows);
            final immediate =
                _instant || _lastView != view || _lastGrid != grid;
            _instant = false;
            _lastView = view;
            _lastGrid = grid;
            // 입력 중에는 클릭·선택을 터미널이 받으므로 둘러보기를 끈다.
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanUpdate: interactive
                  ? null
                  : (d) => setState(() {
                      final moved = _clampOrigin(
                        origin + d.delta,
                        content,
                        view,
                      );
                      _anchor = (center - moved) / scale;
                      _instant = true;
                    }),
              onDoubleTap: interactive
                  ? null
                  : () => setState(() => _anchor = null),
              child: Tooltip(
                message: interactive ? '' : '끌어서 둘러보기 · 두 번 눌러 커서 따라가기',
                waitDuration: const Duration(seconds: 1),
                child: ClipRect(
                  // 배율·위치가 바뀌면 지금 보이는 모습에서 부드럽게 옮겨 간다.
                  // 끌기나 칸 크기 조절은 손을 바로 따라가게 애니메이션을 뺀다.
                  child: TweenAnimationBuilder<_ScreenTransform>(
                    tween: _ScreenTransformTween(
                      end: _ScreenTransform(scale, origin),
                    ),
                    duration: immediate
                        ? Duration.zero
                        : const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    builder: (context, value, child) => Transform(
                      transform: Matrix4.identity()
                        ..translateByDouble(
                          value.origin.dx,
                          value.origin.dy,
                          0,
                          1,
                        )
                        ..scaleByDouble(value.scale, value.scale, 1, 1),
                      child: child,
                    ),
                    child: OverflowBox(
                      alignment: Alignment.topLeft,
                      minWidth: natural.width,
                      maxWidth: natural.width,
                      minHeight: natural.height,
                      maxHeight: natural.height,
                      child: ExcludeFocus(
                        excluding: !interactive,
                        child: IgnorePointer(
                          ignoring: !interactive,
                          child: ExcludeSemantics(
                            excluding: !interactive,
                            // autoResize를 끈 채로 입력만 받으므로 실제 터미널
                            // 크기(PTY 행·열)는 바뀌지 않는다.
                            child: TerminalView(
                              _terminal,
                              focusNode: _focus,
                              autoResize: false,
                              readOnly: !interactive,
                              hardwareKeyboardOnly: !interactive,
                              alwaysShowCursor: interactive,
                              padding: const EdgeInsets.all(_screenPadding),
                              theme: settings.resolvedTerminalTheme,
                              textStyle: style,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// 내용이 칸보다 작으면(전체 보기) 가운데에 둔다. 크면 빈 곳이
  /// 보이지 않는 범위에서만 옮긴다.
  static Offset _clampOrigin(Offset origin, Size content, Size view) {
    double axis(
      double value,
      double contentLen,
      double viewLen,
      double small,
    ) => contentLen <= viewLen ? small : value.clamp(viewLen - contentLen, 0);
    return Offset(
      axis(
        origin.dx,
        content.width,
        view.width,
        (view.width - content.width) / 2,
      ),
      axis(
        origin.dy,
        content.height,
        view.height,
        (view.height - content.height) / 2,
      ),
    );
  }
}

@immutable
class _ScreenTransform {
  const _ScreenTransform(this.scale, this.origin);

  final double scale;
  final Offset origin;
}

class _ScreenTransformTween extends Tween<_ScreenTransform> {
  _ScreenTransformTween({super.end});

  @override
  _ScreenTransform lerp(double t) => _ScreenTransform(
    lerpDouble(begin!.scale, end!.scale, t)!,
    Offset.lerp(begin!.origin, end!.origin, t)!,
  );
}

/// 대화창 화면 배치를 고르는 작은 메뉴 버튼.
class SessionScreenModeButton extends ConsumerWidget {
  const SessionScreenModeButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(
      sessionScreenLayoutProvider.select((layout) => layout.mode),
    );
    final dock = ref.watch(
      sessionScreenLayoutProvider.select((layout) => layout.dock),
    );
    final controller = ref.read(sessionScreenLayoutProvider.notifier);
    final current = mode == SessionScreenMode.docked ? dock.label : mode.label;
    final choices = <(String, IconData, VoidCallback)>[
      for (final option in [SessionScreenMode.off, SessionScreenMode.floating])
        (option.label, option.icon, () => controller.setMode(option)),
      for (final side in SessionScreenDock.values)
        (side.label, side.icon, () => controller.setDock(side)),
    ];
    return PopupMenuButton<int>(
      key: const ValueKey('session-screen-mode'),
      tooltip: '터미널 화면 보기',
      onSelected: (index) => choices[index].$3(),
      icon: Icon(
        mode == SessionScreenMode.off
            ? Icons.monitor_outlined
            : mode == SessionScreenMode.docked
            ? dock.icon
            : mode.icon,
        size: 17,
        color: mode == SessionScreenMode.off
            ? VibeColors.onSurfaceMuted
            : VibeColors.accent,
      ),
      itemBuilder: (context) => [
        for (final (index, choice) in choices.indexed)
          CheckedPopupMenuItem(
            value: index,
            checked: choice.$1 == current,
            child: Text(choice.$1),
          ),
      ],
    );
  }
}

TerminalStyle _screenStyle(AppSettings settings) => TerminalStyle(
  fontSize: settings.terminalFontSize,
  height: settings.terminalLineHeight,
  fontFamily: settings.terminalFontFamily,
  fontFamilyFallback: settings.fontFallback,
);

const _screenPadding = 6.0;

Size _cellSize(TerminalStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: 'mmmmmmmmmm', style: style.toTextStyle()),
    textDirection: TextDirection.ltr,
  )..layout();
  final size = Size(painter.width / 10, painter.height);
  painter.dispose();
  return size;
}
