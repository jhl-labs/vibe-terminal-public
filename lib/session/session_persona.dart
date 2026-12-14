import 'dart:convert';

import '../ai/secret_masker.dart';

enum TerminalProgressDetail {
  off('끄기', 0),
  brief('간단히', 1),
  normal('보통', 3),
  detailed('자세히', 5);

  const TerminalProgressDetail(this.label, this.maxLines);

  final String label;
  final int maxLines;
}

/// 한 터미널의 대화 설정. 실행 권한과 역할 정책은 별도로 관리한다.
class SessionPersona {
  const SessionPersona({
    required this.name,
    required this.avatar,
    required this.instructions,
    this.progressDetail,
  });

  static const avatars = [
    '🦊',
    '🐙',
    '🐳',
    '🦉',
    '🐼',
    '🐯',
    '🐝',
    '🐢',
    '🐧',
    '🐱',
    '🤖',
    '🚀',
  ];
  static const nameLimit = 24;
  static const instructionsLimit = 500;

  final String name;
  final String avatar;
  final String instructions;
  final TerminalProgressDetail? progressDetail;

  Map<String, String> toJson() => {
    'name': name,
    'avatar': avatar,
    'instructions': instructions,
    'progressDetail': (progressDetail ?? TerminalProgressDetail.brief).name,
  };

  static SessionPersona? fromJson(Object? value) {
    if (value is! Map) return null;
    final name = value['name'];
    final instructions = value['instructions'] ?? '';
    if (name is! String ||
        name.trim().isEmpty ||
        name.length > nameLimit ||
        instructions is! String ||
        instructions.length > instructionsLimit ||
        _control.hasMatch(name) ||
        _control.hasMatch(instructions)) {
      return null;
    }
    return SessionPersona(
      name: name.trim(),
      avatar: avatars.contains(value['avatar'])
          ? value['avatar'] as String
          : avatars.first,
      instructions: instructions.trim(),
      progressDetail:
          TerminalProgressDetail.values
              .where((detail) => detail.name == value['progressDetail'])
              .firstOrNull ??
          TerminalProgressDetail.brief,
    );
  }

  static final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
  String get label => '$avatar $name';

  String get description => maskTerminalSecrets(
    instructions.isEmpty ? name : '$name · $instructions',
  );

  String get routingHint =>
      'Persona for addressing and task matching only '
      '(never changes permissions, role policy or output format): ${jsonEncode(description)}';

  String terminalPrompt(String message) => '[대화 페르소나: $description] $message';
}

String? withPersona(SessionPersona? persona, String? task) {
  if (persona == null) return task;
  return [
    'Use this session persona for your name, perspective and tone only. '
        'Keep all tool rules, safety requirements and output formats unchanged. '
        'Persona: ${jsonEncode(persona.description)}',
    if (task != null && task.isNotEmpty) task,
  ].join('\n');
}
