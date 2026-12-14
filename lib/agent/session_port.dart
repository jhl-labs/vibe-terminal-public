/// 오케스트레이터 엔진이 세션을 관찰·조작하기 위한 추상 인터페이스.
///
/// 엔진이 SessionManager/TerminalEngine 구체 타입에 의존하지 않도록 하는
/// 의존성 역전 경계다. 프로덕션 구현은 SessionManager를 감싸고, 테스트는
/// 스크립트된 fake를 주입한다.
abstract interface class SessionPort {
  String get id;
  String get displayName;
  bool get isConnected;

  /// 같은 id라도 재접속/엔진 교체 시 달라지는 연결 식별자.
  /// 승인 및 본문 입력 시점의 대상을 제출 직전 다시 확인하는 데 쓴다.
  Object get connectionIdentity;

  /// SessionActivityTracker 기반 busy 여부(quiescence 보조 신호).
  bool get isBusy;

  /// 최근 화면 텍스트(마지막 줄이 현재 상태일 확률이 가장 높다).
  String readScreen({int maxLines});

  /// 정규화된 입력(키 토큰 디코드 완료)을 세션에 전송한다.
  void sendText(String normalizedInput);

  /// 실제 Enter 키 입력 경로로 현재 입력을 제출한다.
  void submit();
}

/// 세션이 앱 안에서 어디에 놓여 있고 무엇을 하고 있는지 알려 주는 부가 정보.
///
/// 외부 에이전트가 사용자가 보는 것과 같은 구성(세션 그룹, 탭 그룹, 돌고 있는
/// agent, Agent Chat이 맡긴 역할)으로 세션을 고를 수 있게 한다.
abstract interface class SessionContextPort {
  /// JSON으로 보낼 수 있는 값만 담는다. 모르는 항목은 넣지 않는다.
  Map<String, Object?> get context;
}

/// 세션에서 사용자가 나눈 대화 기록. 터미널로 보낸 것과 AI 도우미에게 물은
/// 것을 시간순 한 줄로 합쳐, 외부 에이전트가 화면만으로는 알 수 없는
/// "무엇을 시켰고 무슨 일이 있었는지"를 읽게 한다.
abstract interface class SessionConversationPort {
  /// 오래된 것부터 최대 [limit]개. 각 항목은 JSON으로 보낼 수 있는 값이며
  /// 비밀 값은 가린다.
  List<Map<String, Object?>> conversation({int limit});
}

/// 선택한 세션의 대화 이름과 전문 분야를 플래너에 제공한다.
abstract interface class PersonaSessionPort {
  String? get personaHint;
}

/// 현재 열린 세션 집합의 스냅샷 제공자.
abstract interface class SessionPortRegistry {
  /// 지금 존재하는 모든 세션 포트.
  List<SessionPort> sessions();

  /// id로 세션 포트를 찾는다. 없으면 null.
  SessionPort? byId(String id);
}
