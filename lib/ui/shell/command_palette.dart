import 'dart:async';

import 'package:flutter/material.dart';

typedef PaletteContentSearch =
    Future<({Map<String, String> previews, bool incomplete})> Function(
      String query,
      bool Function() isCanceled,
    );

class CommandPaletteEntry {
  const CommandPaletteEntry({
    required this.id,
    required this.label,
    required this.icon,
    required this.onSelected,
    this.description,
    this.keywords = const [],
  });

  final String id;
  final String label;
  final String? description;
  final IconData icon;
  final List<String> keywords;
  final FutureOr<void> Function() onSelected;

  bool matches(String query) {
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    return [
      label,
      description ?? '',
      ...keywords,
    ].join(' ').toLowerCase().contains(normalized);
  }
}

Future<void> showVibeCommandPalette(
  BuildContext context,
  List<CommandPaletteEntry> entries, {
  String searchHint = '명령, 세션, Agent 검색…',
  String emptyMessage = '일치하는 명령이 없습니다.',
  String? shortcutHint = 'Ctrl/Cmd+K',
  PaletteContentSearch? searchContent,
}) async {
  final selected = await showDialog<CommandPaletteEntry>(
    context: context,
    barrierColor: Colors.black54,
    builder: (_) => _CommandPalette(
      entries: entries,
      searchHint: searchHint,
      emptyMessage: emptyMessage,
      shortcutHint: shortcutHint,
      searchContent: searchContent,
    ),
  );
  if (selected == null) return;
  await Future<void>.delayed(Duration.zero);
  await selected.onSelected();
}

class _CommandPalette extends StatefulWidget {
  const _CommandPalette({
    required this.entries,
    required this.searchHint,
    required this.emptyMessage,
    required this.shortcutHint,
    this.searchContent,
  });

  final List<CommandPaletteEntry> entries;
  final String searchHint;
  final String emptyMessage;
  final String? shortcutHint;
  final PaletteContentSearch? searchContent;

  @override
  State<_CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<_CommandPalette> {
  final _searchController = TextEditingController();
  String _query = '';
  Timer? _debounce;
  int _searchRevision = 0;
  bool _searching = false;
  bool _incomplete = false;
  Map<String, String> _previews = const {};

  void _updateQuery(String query) {
    _debounce?.cancel();
    final search = widget.searchContent;
    final revision = ++_searchRevision;
    setState(() {
      _query = query;
      _previews = const {};
      _incomplete = false;
      _searching = search != null && query.trim().isNotEmpty;
    });
    if (search != null && _searching) {
      _debounce = Timer(const Duration(milliseconds: 250), () async {
        bool canceled() => !mounted || revision != _searchRevision;
        try {
          final matches = await search(query, canceled);
          if (canceled()) return;
          setState(() {
            _previews = matches.previews;
            _incomplete = matches.incomplete;
            _searching = false;
          });
        } catch (_) {
          if (canceled()) return;
          setState(() {
            _incomplete = true;
            _searching = false;
          });
        }
      });
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchRevision++;
    _searchController.dispose();
    super.dispose();
  }

  void _select(CommandPaletteEntry entry) => Navigator.of(context).pop(entry);

  @override
  Widget build(BuildContext context) {
    final filtered = [
      for (final entry in widget.entries)
        if (entry.matches(_query) || _previews.containsKey(entry.id)) entry,
    ];
    return Dialog(
      alignment: const Alignment(0, -0.62),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 520),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('command-palette-search'),
              controller: _searchController,
              autofocus: true,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: widget.searchHint,
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 18),
              ),
              onChanged: _updateQuery,
              onSubmitted: (_) {
                if (filtered.isNotEmpty) _select(filtered.first);
              },
            ),
            const Divider(height: 1),
            if (_searching) const LinearProgressIndicator(minHeight: 2),
            if (_incomplete)
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text('일부 세션 로그를 읽지 못했습니다.'),
              ),
            if (filtered.isEmpty && !_searching)
              Padding(
                padding: const EdgeInsets.all(28),
                child: Text(widget.emptyMessage),
              )
            else if (filtered.isNotEmpty)
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: filtered.length,
                  itemBuilder: (context, index) {
                    final entry = filtered[index];
                    final preview = _previews[entry.id];
                    return ListTile(
                      key: ValueKey('command-${entry.id}'),
                      leading: Icon(entry.icon),
                      title: Text(entry.label),
                      subtitle: entry.description == null && preview == null
                          ? null
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (entry.description case final description?)
                                  Text(
                                    description,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                if (preview != null)
                                  Text(
                                    preview,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                              ],
                            ),
                      isThreeLine: preview != null && entry.description != null,
                      onTap: () => _select(entry),
                    );
                  },
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
              child: Row(
                children: [
                  const Text('Enter 선택  ·  Esc 닫기'),
                  if (widget.shortcutHint case final shortcut?) ...[
                    const Spacer(),
                    Text(shortcut),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
