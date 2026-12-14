import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../session/session.dart';
import '../../session/session_persona.dart';
import '../../state/providers.dart';

Future<void> editSessionPersona(
  BuildContext context,
  WidgetRef ref,
  SessionInfo session,
) async {
  final result = await showDialog<({SessionPersona? persona})>(
    context: context,
    builder: (_) => _PersonaEditor(session: session),
  );
  if (result == null || !context.mounted) return;
  if (!ref
      .read(sessionManagerProvider)
      .any(
        (s) =>
            s.id == session.id && s.authorizationId == session.authorizationId,
      )) {
    return;
  }
  ref
      .read(sessionManagerProvider.notifier)
      .setPersona(session.id, result.persona);
}

class _PersonaEditor extends StatefulWidget {
  const _PersonaEditor({required this.session});
  final SessionInfo session;

  @override
  State<_PersonaEditor> createState() => _PersonaEditorState();
}

class _PersonaEditorState extends State<_PersonaEditor> {
  late final _name = TextEditingController(text: widget.session.persona?.name);
  late final _instructions = TextEditingController(
    text: widget.session.persona?.instructions,
  );
  late String _avatar =
      widget.session.persona?.avatar ?? SessionPersona.avatars.first;
  late TerminalProgressDetail _progressDetail =
      widget.session.persona?.progressDetail ?? TerminalProgressDetail.brief;
  static const _presets = {
    '🦉 설계': '설계자의 관점에서 요구사항과 대안을 비교하고 결정 근거를 설명해 줘.',
    '🐙 구현': '개발자로서 작은 단위로 구현하고 변경한 파일과 검증 결과를 요약해 줘.',
    '🦊 리뷰': '리뷰어로서 결함과 회귀 위험을 우선순위와 재현 방법 순으로 알려 줘.',
    '🐝 테스트': '테스터로서 경계 조건과 실패 사례를 찾고 기대 결과와 실제 결과를 구분해 줘.',
  };

  @override
  void dispose() {
    _name.dispose();
    _instructions.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final persona = SessionPersona.fromJson({
      'name': _name.text,
      'avatar': _avatar,
      'instructions': _instructions.text,
      'progressDetail': _progressDetail.name,
    });
    return AlertDialog(
      title: const Text('세션 페르소나'),
      scrollable: true,
      content: SizedBox(
        width: 400,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.session.displayName,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: VibeColors.onSurfaceMuted),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Text(_avatar, style: const TextStyle(fontSize: 32)),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _name,
                    maxLength: SessionPersona.nameLimit,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: '이름',
                      hintText: '예) 모카',
                      counterText: '',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 3,
              runSpacing: 3,
              children: [
                for (final avatar in SessionPersona.avatars)
                  IconButton(
                    tooltip: '아바타 $avatar',
                    isSelected: _avatar == avatar,
                    style: IconButton.styleFrom(
                      backgroundColor: _avatar == avatar
                          ? VibeColors.accentSoft
                          : null,
                    ),
                    icon: Text(avatar, style: const TextStyle(fontSize: 19)),
                    onPressed: () => setState(() => _avatar = avatar),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              children: [
                for (final preset in _presets.entries)
                  ActionChip(
                    label: Text(preset.key),
                    onPressed: () => setState(() {
                      _avatar = preset.key.split(' ').first;
                      if (_name.text.trim().isEmpty ||
                          _presets.keys.any(
                            (key) => key.endsWith(' ${_name.text}'),
                          )) {
                        _name.text = preset.key.split(' ').last;
                      }
                      _instructions.text = preset.value;
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _instructions,
              minLines: 3,
              maxLines: 5,
              maxLength: SessionPersona.instructionsLimit,
              inputFormatters: [
                FilteringTextInputFormatter.singleLineFormatter,
              ],
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '전문 분야와 말투',
                hintText: '어떤 관점에서 어떻게 답할지 적어 주세요.',
              ),
            ),
            DropdownButtonFormField<TerminalProgressDetail>(
              initialValue: _progressDetail,
              decoration: const InputDecoration(labelText: '터미널 진행 요약'),
              items: [
                for (final detail in TerminalProgressDetail.values)
                  DropdownMenuItem(value: detail, child: Text(detail.label)),
              ],
              onChanged: (detail) {
                if (detail != null) setState(() => _progressDetail = detail);
              },
            ),
            const SizedBox(height: 10),
            const Text(
              '진행 요약에도 위 말투를 사용합니다. CLI의 최종 답변은 원문으로 표시합니다.',
              style: TextStyle(fontSize: 12, color: VibeColors.onSurfaceMuted),
            ),
            const SizedBox(height: 10),
            const Text(
              '이름과 지침은 이 세션에 저장되며 대화할 때 AI 서비스 또는 CLI에 전달됩니다. 비밀값은 넣지 마세요. 실행 권한은 바뀌지 않습니다.',
              style: TextStyle(
                fontSize: 12,
                color: VibeColors.onSurfaceMuted,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (widget.session.persona != null)
          TextButton(
            onPressed: () =>
                Navigator.pop(context, (persona: null as SessionPersona?)),
            child: const Text('초기화'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed: persona == null
              ? null
              : () => Navigator.pop(context, (persona: persona)),
          child: const Text('저장'),
        ),
      ],
    );
  }
}

/// 두 패널에서 같은 위치에 대화 경로와 현재 대상을 표시한다.
class ChatModeBar extends ConsumerWidget {
  const ChatModeBar({
    super.key,
    required this.direct,
    required this.onChanged,
    this.session,
    this.team = false,
    this.document = false,
    this.onDocument,
    this.showModes = true,
  });

  /// false면 모드 전환 버튼을 그리지 않는다. 받는 대상을 입력창 위에서
  /// 고르는 통합 대화 화면에서 쓴다.
  final bool showModes;
  final SessionInfo? session;
  final bool team;
  final bool document;
  final VoidCallback? onDocument;
  final bool direct;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final persona = session?.persona;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Row(
        children: [
          for (final mode in showModes ? [false, true] : const <bool>[])
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: mode == direct && (!document || direct)
                    ? VibeColors.accent
                    : VibeColors.onSurfaceMuted,
                backgroundColor: mode == direct && (!document || direct)
                    ? VibeColors.accentSoft
                    : null,
                textStyle: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                minimumSize: const Size(0, 36),
              ),
              onPressed: () => onChanged(mode),
              child: Text(
                team ? (mode ? '팀 대화' : '목표 실행') : (mode ? '터미널 대화' : 'AI 도우미'),
              ),
            ),
          if (onDocument != null)
            IconButton(
              tooltip: document ? '대화로 돌아가기' : '터미널 원문 보기',
              visualDensity: VisualDensity.compact,
              onPressed: onDocument,
              color: document ? VibeColors.accent : VibeColors.onSurfaceMuted,
              icon: Icon(
                document ? Icons.chat_outlined : Icons.article_outlined,
                size: 18,
              ),
            ),
          if (session case final target?) ...[
            const SizedBox(width: 4),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                  ),
                  onPressed: () => editSessionPersona(context, ref, target),
                  child: Tooltip(
                    message: '세션 페르소나 설정',
                    child: Text(
                      persona == null
                          ? '＋ 페르소나'
                          : '${persona.avatar} ${persona.name} ✎',
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 입력한 글을 누가 받는지 고른다. 터미널로 보낸 글은 서버에서 실행되고 AI
/// 도우미에게 보낸 글은 설정한 AI 서비스로 나가므로, 입력창 바로 위에 늘
/// 보이게 둔다.
class ChatTargetSelector extends StatelessWidget {
  const ChatTargetSelector({
    super.key,
    required this.terminal,
    required this.onChanged,
  });

  final bool terminal;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
      child: Row(
        children: [
          const Text(
            '받는 대상',
            style: TextStyle(fontSize: 11, color: VibeColors.onSurfaceMuted),
          ),
          const SizedBox(width: 6),
          for (final (value, label, icon, hint) in const [
            (
              false,
              'AI 도우미',
              Icons.auto_awesome_outlined,
              'AI 서비스에 질문합니다. 터미널에는 입력하지 않습니다.',
            ),
            (true, '터미널 대화', Icons.terminal, '이 세션의 CLI 에이전트나 셸에 그대로 입력합니다.'),
          ])
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Tooltip(
                message: hint,
                child: TextButton.icon(
                  key: ValueKey(
                    value ? 'chat-target-terminal' : 'chat-target-ai',
                  ),
                  style: TextButton.styleFrom(
                    foregroundColor: value == terminal
                        ? VibeColors.accent
                        : VibeColors.onSurfaceMuted,
                    backgroundColor: value == terminal
                        ? VibeColors.accentSoft
                        : null,
                    textStyle: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: () => onChanged(value),
                  icon: Icon(icon, size: 14),
                  label: Text(label),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
