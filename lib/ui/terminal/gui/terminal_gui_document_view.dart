import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection, SelectedContent;
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:xterm/xterm.dart';

import '../../../app/theme.dart';
import '../../../terminal/gui/terminal_gui_controller.dart';
import '../../../terminal/gui/terminal_gui_document.dart';
import 'terminal_gui_links.dart';

/// The same transcript reader is used in AI Chat and the standalone terminal.
class TerminalGuiDocumentView extends StatefulWidget {
  const TerminalGuiDocumentView({
    super.key,
    required this.terminal,
    required this.theme,
    required this.fontSize,
    this.active = true,
    this.compact = false,
    this.title,
    this.projection,
    this.onQuote,
  });

  final Terminal terminal;
  final TerminalTheme theme;
  final double fontSize;
  final bool active;
  final bool compact;
  final String? title;
  final TerminalGuiDocument Function(TerminalGuiDocument)? projection;
  final ValueChanged<String>? onQuote;

  @override
  State<TerminalGuiDocumentView> createState() =>
      TerminalGuiDocumentViewState();
}

class TerminalGuiDocumentViewState extends State<TerminalGuiDocumentView>
    with WidgetsBindingObserver {
  late TerminalGuiController _document;
  late TerminalGuiDocument _presented;
  late List<TerminalGuiBlock> _blocks;
  TerminalGuiDocument? _projected;
  final _scroll = ScrollController();
  var _follow = true;
  var _manualPause = false;
  var _hasSelection = false;
  var _visible = true;
  var _foreground = true;
  var _resumeScheduled = false;
  var _selectionEpoch = 0;
  String _selectedText = '';
  Offset? _linkPosition;
  final _documentPointers = <int>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _attach();
    _scroll.addListener(_scrolled);
    _scrollToLatest();
  }

  bool get _enabled => _visible && _foreground && widget.active;

  void _attach() {
    _document = TerminalGuiController(widget.terminal)..addListener(_changed);
    _project();
    _document.setEnabled(_enabled);
  }

  void _project() {
    _projected = _document.document;
    _presented =
        widget.projection?.call(_document.document) ?? _document.document;
    _blocks = terminalGuiBlocks(_presented);
  }

  @override
  void didUpdateWidget(TerminalGuiDocumentView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.terminal != widget.terminal) {
      _document.dispose();
      _documentPointers.clear();
      _attach();
      showLatest();
      return;
    }
    if (oldWidget.projection != widget.projection) _project();
    _document.setEnabled(_enabled);
    if (!widget.active) _clearDocumentPointers();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    _document.setEnabled(_enabled);
    if (!_visible) _clearDocumentPointers();
    _resumeAtLatest();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _document.setEnabled(_enabled);
    if (_foreground) {
      _resumeAtLatest();
    } else {
      _clearDocumentPointers();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _document.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {
      if (_projected != _document.document) _project();
    });
    if (_follow && !_document.paused) _scrollToLatest();
  }

  void _scrollToLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _follow && _scroll.hasClients && !_document.paused) {
        _scroll.jumpTo(0);
      }
    });
  }

  void _scrolled() {
    if (_scroll.position.userScrollDirection != ScrollDirection.idle &&
        _scroll.position.pixels > 48) {
      _follow = false;
      _document.pause();
    } else {
      _resumeAtLatest();
    }
  }

  void _selectionChanged(SelectedContent? selection) {
    _selectedText = selection?.plainText ?? "";
    _hasSelection = _selectedText.isNotEmpty;
    if (_hasSelection) {
      _follow = false;
      _document.pause();
    } else {
      _resumeAtLatest();
    }
  }

  void _quoteSelection(String text) {
    if (!mounted || !_enabled || text != _selectedText) return;
    widget.onQuote?.call(text);
  }

  void _documentPointerDown(PointerDownEvent event) {
    _documentPointers.add(event.pointer);
    _document.setPointerActive(true);
  }

  void _documentPointerEnded(PointerEvent event) {
    if (!_documentPointers.remove(event.pointer) ||
        _documentPointers.isNotEmpty) {
      return;
    }
    _document.setPointerActive(false);
    _resumeAtLatest();
  }

  void _clearDocumentPointers() {
    _documentPointers.clear();
    _document.setPointerActive(false);
  }

  bool get _canResumeAtLatest =>
      _enabled &&
      !_manualPause &&
      !_hasSelection &&
      _documentPointers.isEmpty &&
      _document.paused &&
      _scroll.hasClients &&
      _scroll.position.pixels <= 12;

  void _resumeAtLatest() {
    if (_resumeScheduled || !_canResumeAtLatest) return;
    _resumeScheduled = true;
    // Selection and scroll callbacks can run while descendants are laying out.
    // Reconcile the document after that frame, keeping selected text stable.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _resumeScheduled = false;
      if (mounted && _canResumeAtLatest) showLatest();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void showLatest() {
    setState(() {
      _follow = true;
      _manualPause = false;
      _hasSelection = false;
      _selectedText = '';
      _selectionEpoch++;
    });
    _document.resume();
    _scrollToLatest();
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('복사했습니다.'), duration: Duration(seconds: 1)),
    );
  }

  Future<void> _linkMenu(Uri uri, Offset? position) async {
    final paused = _document.paused;
    final follow = _follow;
    _follow = false;
    _document.pause();
    await showTerminalGuiLinkMenu(context, uri, position: position);
    if (mounted && !paused && !_manualPause && !_hasSelection) {
      _follow = follow;
      _document.resume();
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            if (widget.title != null)
              Text(
                widget.title!,
                style: const TextStyle(
                  color: VibeColors.accent,
                  fontWeight: FontWeight.w700,
                ),
              ),
            Text(
              _document.paused ? '갱신 일시정지' : '실시간',
              style: const TextStyle(fontSize: 11),
            ),
            TextButton.icon(
              key: const ValueKey('terminal-gui-pause'),
              onPressed: _document.paused
                  ? showLatest
                  : () {
                      _manualPause = true;
                      _follow = false;
                      _document.pause();
                    },
              icon: Icon(
                _document.paused ? Icons.vertical_align_bottom : Icons.pause,
                size: 16,
              ),
              label: Text(
                _document.paused
                    ? (_document.pending ? '새 출력 · 최신으로' : '최신으로')
                    : '읽기 일시정지',
              ),
            ),
            IconButton(
              key: const ValueKey('terminal-gui-refresh'),
              tooltip: '현재 터미널 화면으로 새로고침',
              onPressed: showLatest,
              icon: const Icon(Icons.refresh, size: 18),
            ),
            IconButton(
              key: const ValueKey('terminal-gui-copy-all'),
              tooltip: '전체 출력 복사',
              onPressed: _presented.text.isEmpty
                  ? null
                  : () => unawaited(_copy(_presented.text)),
              icon: const Icon(Icons.copy_all_outlined, size: 18),
            ),
          ],
        ),
      ),
      if (_presented.truncated)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12),
          child: Text(
            '최근 출력 일부를 표시합니다. 앞선 기록은 터미널 모드에서 확인하세요.',
            style: TextStyle(fontSize: 11, color: VibeColors.onSurfaceDim),
          ),
        ),
      const Divider(height: 1),
      Expanded(
        child: Listener(
          onPointerDown: _documentPointerDown,
          onPointerUp: _documentPointerEnded,
          onPointerCancel: _documentPointerEnded,
          child: SelectionArea(
            key: ValueKey('terminal-gui-selection-$_selectionEpoch'),
            contextMenuBuilder: (context, state) => terminalGuiSelectionToolbar(
              context,
              state.contextMenuAnchors,
              state.contextMenuButtonItems,
              selectedText: _selectedText,
              hideToolbar: state.hideToolbar,
              onQuote: widget.onQuote == null ? null : _quoteSelection,
            ),
            onSelectionChanged: _selectionChanged,
            child: Scrollbar(
              controller: _scroll,
              child: ListView.builder(
                key: const PageStorageKey('terminal-gui-document-scroll'),
                controller: _scroll,
                reverse: true,
                padding: widget.compact
                    ? const EdgeInsets.fromLTRB(12, 10, 12, 16)
                    : const EdgeInsets.fromLTRB(20, 18, 20, 28),
                itemCount: _blocks.isEmpty ? 1 : _blocks.length,
                itemBuilder: (context, index) => _blocks.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('아직 출력이 없습니다.'),
                      )
                    : Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: _block(
                          _blocks[_blocks.length - 1 - index],
                          _blocks.length - 1 - index,
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
      const Divider(height: 1),
    ],
  );

  Widget _block(TerminalGuiBlock block, int index) {
    final bodyStyle = TextStyle(
      color: VibeColors.onSurface,
      fontSize: widget.fontSize,
      height: 1.5,
    );
    if (block.kind == TerminalGuiBlockKind.markdown) {
      return Listener(
        onPointerDown: (event) => _linkPosition = event.position,
        child: MarkdownBody(
          data: block.text,
          onTapLink: (_, href, _) {
            final uri = terminalGuiWebUri(href ?? "");
            if (uri != null) {
              unawaited(_linkMenu(uri, _linkPosition));
            }
          },
          selectable: false,
          // CLI text must never cause an implicit network image request.
          imageBuilder: (uri, title, alt) => Text(alt ?? title ?? '[이미지]'),
          styleSheet: MarkdownStyleSheet(
            p: bodyStyle,
            listBullet: bodyStyle,
            h1: bodyStyle.copyWith(
              fontSize: widget.fontSize + 6,
              fontWeight: FontWeight.w700,
            ),
            h2: bodyStyle.copyWith(
              fontSize: widget.fontSize + 4,
              fontWeight: FontWeight.w700,
            ),
            h3: bodyStyle.copyWith(
              fontSize: widget.fontSize + 2,
              fontWeight: FontWeight.w700,
            ),
            code: bodyStyle.copyWith(
              fontFamily: kMonoFontFamily,
              backgroundColor: VibeColors.surfaceHigh,
            ),
          ),
        ),
      );
    }
    final rich = TerminalGuiLinkText(
      onLink: _linkMenu,
      spans: [
        for (final run in block.runs)
          TextSpan(text: run.text, style: _runStyle(run)),
      ],
      style: bodyStyle.copyWith(
        fontFamily: kMonoFontFamily,
        fontFamilyFallback: kMonoFontFallback,
      ),
    );
    if (block.kind != TerminalGuiBlockKind.code) return rich;
    return Container(
      decoration: BoxDecoration(
        color: VibeColors.surfaceHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: VibeColors.borderSoft),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    block.language.isEmpty ? '코드' : block.language,
                    style: const TextStyle(
                      fontSize: 11,
                      color: VibeColors.onSurfaceDim,
                    ),
                  ),
                ),
                IconButton(
                  key: ValueKey('terminal-gui-copy-code-$index'),
                  tooltip: '코드 복사',
                  icon: const Icon(Icons.copy_outlined, size: 16),
                  onPressed: () => unawaited(_copy(block.text)),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: rich,
            ),
          ),
        ],
      ),
    );
  }

  TextStyle _runStyle(TerminalGuiRun run) {
    var foreground = _color(run.foreground, VibeColors.onSurface);
    var background = _color(run.background, Colors.transparent);
    if (run.flags & CellFlags.inverse != 0) {
      final previous = foreground;
      foreground = _color(run.background, VibeColors.surface);
      background = previous;
    }
    return TextStyle(
      color: run.flags & CellFlags.faint != 0
          ? foreground.withValues(alpha: 0.65)
          : foreground,
      backgroundColor: background,
      fontWeight: run.flags & CellFlags.bold != 0 ? FontWeight.w700 : null,
      fontStyle: run.flags & CellFlags.italic != 0 ? FontStyle.italic : null,
      decoration: TextDecoration.combine([
        if (run.flags & CellFlags.underline != 0) TextDecoration.underline,
        if (run.flags & CellAttr.strikethrough != 0) TextDecoration.lineThrough,
      ]),
    );
  }

  Color _color(int value, Color fallback) {
    final type = value & CellColor.typeMask;
    final color = value & CellColor.valueMask;
    if (type == CellColor.normal) return fallback;
    if (type == CellColor.rgb) return Color(0xFF000000 | color);
    final palette = [
      widget.theme.black,
      widget.theme.red,
      widget.theme.green,
      widget.theme.yellow,
      widget.theme.blue,
      widget.theme.magenta,
      widget.theme.cyan,
      widget.theme.white,
      widget.theme.brightBlack,
      widget.theme.brightRed,
      widget.theme.brightGreen,
      widget.theme.brightYellow,
      widget.theme.brightBlue,
      widget.theme.brightMagenta,
      widget.theme.brightCyan,
      widget.theme.brightWhite,
    ];
    if (color < 16) return palette[color];
    if (color >= 232) {
      final shade = 8 + (color.clamp(232, 255) - 232) * 10;
      return Color.fromARGB(255, shade, shade, shade);
    }
    final cube = (color - 16).clamp(0, 215);
    const levels = [0, 95, 135, 175, 215, 255];
    return Color.fromARGB(
      255,
      levels[cube ~/ 36],
      levels[(cube ~/ 6) % 6],
      levels[cube % 6],
    );
  }
}
