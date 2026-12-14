#ifndef RUNNER_TERMINAL_IME_BRIDGE_H_
#define RUNNER_TERMINAL_IME_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>
#include <optional>
#include <string>

// 터미널 입력 전용 Windows IME 브리지.
//
// Flutter 엔진은 IME 조합을 자체 편집 모델(TextInputModel)에 반영한 뒤
// 프레임워크와 비동기로 동기화한다. MS 한글 IME로 빠르게 치면 이 동기화가
// 어긋날 수 있다. 터미널이 활성화하면 IMM32 조합 문자열은 오버레이에 표시하고,
// 확정 문자만 Flutter의 Windows 키 대기열을 통해 편집기로 전달한다.
// Enter와 Backspace도 같은 대기열에서 처리된다.
//
// 원격 데스크톱(특히 모바일 클라이언트)이나 SendInput이 유니코드로 보낸 글자
// (VK_PACKET)도 편집기에 들어간다. VNC처럼 편집기가 없는 클라이언트는
// 확정 문자를 메서드 채널로 직접 받는다.
//
// 한/영 상태(한국어 자판인지, 한글 모드인지)는 별도 채널
// `vibe_terminal/input_source`로 알려 주고(`current`, `changed`) 바꾼다
// (`setHangul`). 앱 화면의 한/영 표시가 입력기 상태를 따라간다.
class TerminalImeBridge {
 public:
  TerminalImeBridge(flutter::BinaryMessenger* messenger, HWND view_window);
  ~TerminalImeBridge();

  TerminalImeBridge(const TerminalImeBridge&) = delete;
  TerminalImeBridge& operator=(const TerminalImeBridge&) = delete;

 private:
  static LRESULT CALLBACK SubclassProc(HWND window, UINT message,
                                       WPARAM wparam, LPARAM lparam,
                                       UINT_PTR subclass_id,
                                       DWORD_PTR ref_data);

  // 메시지를 소비했으면 결과를, 엔진에 넘겨야 하면 std::nullopt를 반환한다.
  std::optional<LRESULT> HandleMessage(UINT message, WPARAM wparam,
                                       LPARAM lparam);
  // VK_PACKET 뒤의 WM_CHAR를 확정 문자열로 보낸다.
  std::optional<LRESULT> HandlePacketChar(WPARAM wparam);
  bool HandleBackspace(UINT message, WPARAM wparam, LPARAM lparam);
  void ResolvePendingBackspace(bool ime_consumed);
  LRESULT ForwardEditKey(WPARAM key, LPARAM lparam);
  std::optional<LRESULT> HandleCommittedChar(WPARAM wparam,
                                             wchar_t& high_surrogate);
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void SetEnabled(bool enabled);
  flutter::EncodableValue InputMode();
  void SendInputMode();
  void SetHangul(bool hangul);
  void CompleteComposition();
  void BeginImeWindow();
  void EndImeWindow();
  void MoveImeWindow();
  std::optional<std::wstring> ReadCompositionString(DWORD type);
  void Trace(UINT message, WPARAM wparam, LPARAM lparam);
  void SendComposition(const std::optional<std::wstring>& commit,
                       const std::optional<std::wstring>& composing);

  HWND view_window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      input_source_channel_;
  bool enabled_ = false;
  bool ordered_terminal_text_ = false;
  // 조합 알림과 비동기 Flutter 키 대기열은 서로 앞지를 수 있다.
  // 삭제 대상은 Windows가 키를 전달하는 시점에 결정한다.
  bool preedit_active_ = false;
  bool ime_backspace_down_ = false;
  bool waiting_for_ime_ = false;
  struct PendingBackspace {
    LPARAM down;
    std::optional<LPARAM> up;
  };
  std::optional<PendingBackspace> pending_backspace_;
  // 진단 전용: 켜져 있으면 IME 관련 원본 메시지를 Dart 입력 트레이스로 보낸다.
  bool trace_ = false;
  bool caret_created_ = false;
  // 비활성 상태에서 엔진이 조합을 시작해 아직 끝내지 않았는지.
  bool engine_composing_ = false;
  RECT caret_rect_ = {0, 0, 1, 1};
  // 직전 WM_KEYDOWN이 VK_PACKET이었는지, 기다리는 짝 글자 앞 반쪽.
  bool packet_pending_ = false;
  wchar_t packet_high_surrogate_ = 0;
  wchar_t ime_high_surrogate_ = 0;
};

#endif  // RUNNER_TERMINAL_IME_BRIDGE_H_
