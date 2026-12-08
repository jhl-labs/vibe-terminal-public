#include "terminal_ime_bridge.h"

#include <commctrl.h>
#include <flutter/standard_method_codec.h>
#include <imm.h>

#include "utils.h"

namespace {

constexpr char kChannelName[] = "vibe_terminal/terminal_ime";
// 한/영 상태 채널. 앱 쪽에서 입력기의 한/영 상태를 읽고 바꿀 때 쓴다.
constexpr char kInputSourceChannelName[] = "vibe_terminal/input_source";
constexpr UINT_PTR kSubclassId = 0x56544945;  // 'VTIE'

// ImmGetContext/ImmReleaseContext RAII.
class ImmContext {
 public:
  explicit ImmContext(HWND window)
      : window_(window), context_(::ImmGetContext(window)) {}
  ~ImmContext() {
    if (context_ != nullptr) {
      ::ImmReleaseContext(window_, context_);
    }
  }
  ImmContext(const ImmContext&) = delete;
  ImmContext& operator=(const ImmContext&) = delete;

  HIMC get() const { return context_; }
  bool IsValid() const { return context_ != nullptr; }

 private:
  HWND window_;
  HIMC context_;
};

const flutter::EncodableValue* FindArg(const flutter::EncodableMap& map,
                                       const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  return it == map.end() ? nullptr : &it->second;
}

LONG IntArg(const flutter::EncodableMap& map, const char* key) {
  const auto* value = FindArg(map, key);
  if (value == nullptr) return 0;
  if (const auto* v = std::get_if<int32_t>(value)) return *v;
  if (const auto* v = std::get_if<int64_t>(value)) return static_cast<LONG>(*v);
  if (const auto* v = std::get_if<double>(value)) return static_cast<LONG>(*v);
  return 0;
}

}  // namespace

TerminalImeBridge::TerminalImeBridge(flutter::BinaryMessenger* messenger,
                                     HWND view_window)
    : view_window_(view_window) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleMethodCall(call, std::move(result));
  });
  input_source_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, kInputSourceChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  input_source_channel_->SetMethodCallHandler([this](const auto& call,
                                                     auto result) {
    if (call.method_name() == "current") {
      result->Success(InputMode());
      return;
    }
    if (call.method_name() == "setHangul") {
      const auto* hangul = std::get_if<bool>(call.arguments());
      if (hangul == nullptr) {
        result->Error("bad_args", "setHangul expects a bool");
        return;
      }
      SetHangul(*hangul);
      result->Success(InputMode());
      return;
    }
    result->NotImplemented();
  });
  ::SetWindowSubclass(view_window_, SubclassProc, kSubclassId,
                      reinterpret_cast<DWORD_PTR>(this));
}

TerminalImeBridge::~TerminalImeBridge() {
  ::RemoveWindowSubclass(view_window_, SubclassProc, kSubclassId);
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
  if (input_source_channel_) {
    input_source_channel_->SetMethodCallHandler(nullptr);
  }
}

// static
LRESULT CALLBACK TerminalImeBridge::SubclassProc(HWND window, UINT message,
                                                 WPARAM wparam, LPARAM lparam,
                                                 UINT_PTR subclass_id,
                                                 DWORD_PTR ref_data) {
  auto* bridge = reinterpret_cast<TerminalImeBridge*>(ref_data);
  if (bridge != nullptr) {
    std::optional<LRESULT> handled =
        bridge->HandleMessage(message, wparam, lparam);
    if (handled) {
      return *handled;
    }
  }
  return ::DefSubclassProc(window, message, wparam, lparam);
}

std::optional<LRESULT> TerminalImeBridge::HandleMessage(UINT message,
                                                        WPARAM wparam,
                                                        LPARAM lparam) {
  if (trace_) {
    Trace(message, wparam, lparam);
  }
  // 한/영 전환은 켜짐 여부와 상관없이 알린다(메시지는 엔진에도 그대로 넘긴다).
  if ((message == WM_IME_NOTIFY && (wparam == IMN_SETCONVERSIONMODE ||
                                    wparam == IMN_SETOPENSTATUS)) ||
      message == WM_INPUTLANGCHANGE) {
    SendInputMode();
  }
  if (!enabled_) {
    // 엔진이 조합을 시작했는지 기억해 둔다. 조합 도중 활성화되면 그 조합의
    // 종료 메시지를 엔진에도 전달해야 엔진 편집 모델이 조합 상태에 갇히지
    // 않는다.
    if (message == WM_IME_STARTCOMPOSITION) {
      engine_composing_ = true;
    } else if (message == WM_IME_ENDCOMPOSITION) {
      engine_composing_ = false;
    }
    return std::nullopt;
  }

  switch (message) {
    case WM_KEYDOWN:
      // VK_PACKET 뒤에는 TranslateMessage가 만든 WM_CHAR가 반드시 온다. 그 사이
      // 엔진이 앞선 키를 다시 보낼 수 있으므로 다른 키로 지우지 않는다.
      if (wparam == VK_PACKET) {
        packet_pending_ = true;
      }
      return std::nullopt;
    case WM_CHAR:
      return HandlePacketChar(wparam);
    case WM_IME_CHAR:
      // 일부 입력기는 확정 문자를 별도 메시지로 보낸다. 일반 WM_CHAR로
      // 변환되기 전에 같은 네이티브 확정 경로로 전달한다.
      return HandleCommittedChar(wparam, ime_high_surrogate_);
    case WM_IME_STARTCOMPOSITION:
      BeginImeWindow();
      // 엔진 핸들러와 같이 DefWindowProc의 기본 조합 창을 띄우지 않는다.
      return TRUE;
    case WM_IME_COMPOSITION: {
      if (lparam == 0) {
        // 조합 취소: 표시 중인 조합 문자열만 지운다.
        SendComposition(std::nullopt, std::wstring());
        return TRUE;
      }
      std::optional<std::wstring> commit;
      std::optional<std::wstring> composing;
      // 일부 IME는 확정과 다음 조합을 한 메시지로 보낸다. 확정을 먼저 처리한다.
      if (lparam & GCS_RESULTSTR) {
        commit = ReadCompositionString(GCS_RESULTSTR);
        if (!commit || commit->empty()) {
          // 다음 조합을 읽을 수 있어도 확정을 읽지 못한 메시지까지
          // 소비하면 Windows의 기본 확정 문자 전달 경로가 막힌다.
          return std::nullopt;
        }
      }
      if (lparam & GCS_COMPSTR) {
        composing = ReadCompositionString(GCS_COMPSTR);
      }
      if (!commit && !composing) {
        return std::nullopt;
      }
      SendComposition(commit, composing);
      MoveImeWindow();
      // DefWindowProc에 넘기면 확정 문자열이 WM_IME_CHAR/WM_CHAR로 한 번 더
      // 들어온다.
      return TRUE;
    }
    case WM_IME_ENDCOMPOSITION:
      EndImeWindow();
      SendComposition(std::nullopt, std::wstring());
      if (engine_composing_) {
        engine_composing_ = false;
        return std::nullopt;
      }
      return TRUE;
  }
  return std::nullopt;
}

std::optional<LRESULT> TerminalImeBridge::HandlePacketChar(WPARAM wparam) {
  if (!packet_pending_) {
    return std::nullopt;
  }
  packet_pending_ = false;
  return HandleCommittedChar(wparam, packet_high_surrogate_);
}

std::optional<LRESULT> TerminalImeBridge::HandleCommittedChar(
    WPARAM wparam, wchar_t& high_surrogate) {
  const wchar_t unit = static_cast<wchar_t>(wparam);
  if (IS_HIGH_SURROGATE(unit)) {
    high_surrogate = unit;
    return 0;
  }
  std::wstring text;
  if (high_surrogate != 0 && IS_LOW_SURROGATE(unit)) {
    text.push_back(high_surrogate);
  }
  high_surrogate = 0;
  if (unit < 0x20 || unit == 0x7f) {
    // 제어 문자는 엔진의 키 처리에 맡긴다.
    return std::nullopt;
  }
  text.push_back(unit);
  SendComposition(text, std::nullopt);
  return 0;
}

void TerminalImeBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "setEnabled") {
    const auto* enabled = std::get_if<bool>(call.arguments());
    if (enabled == nullptr) {
      result->Error("bad_args", "setEnabled expects a bool");
      return;
    }
    SetEnabled(*enabled);
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "setTrace") {
    const auto* enabled = std::get_if<bool>(call.arguments());
    trace_ = enabled != nullptr && *enabled;
    result->Success();
    return;
  }
  if (method == "setCaretRect") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args == nullptr) {
      result->Error("bad_args", "setCaretRect expects a map");
      return;
    }
    const LONG x = IntArg(*args, "x");
    const LONG y = IntArg(*args, "y");
    const LONG width = IntArg(*args, "width");
    const LONG height = IntArg(*args, "height");
    caret_rect_ = {x, y, x + (width > 0 ? width : 1),
                   y + (height > 0 ? height : 1)};
    MoveImeWindow();
    result->Success();
    return;
  }
  result->NotImplemented();
}

void TerminalImeBridge::SetEnabled(bool enabled) {
  if (enabled == enabled_) {
    return;
  }
  // 전환 시점에 진행 중인 조합은 현재 소유자(엔진 또는 브리지)에게 확정시켜
  // 끝낸다. IMM은 이 호출 안에서 확정/종료 메시지를 동기적으로 보낸다.
  CompleteComposition();
  if (!enabled) {
    EndImeWindow();
    packet_pending_ = false;
    packet_high_surrogate_ = 0;
    ime_high_surrogate_ = 0;
  }
  enabled_ = enabled;
}

flutter::EncodableValue TerminalImeBridge::InputMode() {
  const LANGID language = LOWORD(::GetKeyboardLayout(0));
  const bool korean = PRIMARYLANGID(language) == LANG_KOREAN;
  bool hangul = false;
  ImmContext context(view_window_);
  if (korean && context.IsValid() && ::ImmGetOpenStatus(context.get())) {
    DWORD conversion = 0;
    DWORD sentence = 0;
    if (::ImmGetConversionStatus(context.get(), &conversion, &sentence)) {
      hangul = (conversion & IME_CMODE_NATIVE) != 0;
    }
  }
  flutter::EncodableMap mode;
  mode[flutter::EncodableValue("korean")] = flutter::EncodableValue(korean);
  mode[flutter::EncodableValue("hangul")] = flutter::EncodableValue(hangul);
  return flutter::EncodableValue(mode);
}

void TerminalImeBridge::SendInputMode() {
  input_source_channel_->InvokeMethod(
      "changed", std::make_unique<flutter::EncodableValue>(InputMode()));
}

void TerminalImeBridge::SetHangul(bool hangul) {
  ImmContext context(view_window_);
  if (!context.IsValid()) {
    return;
  }
  DWORD conversion = 0;
  DWORD sentence = 0;
  ::ImmGetConversionStatus(context.get(), &conversion, &sentence);
  conversion = hangul ? (conversion | IME_CMODE_NATIVE)
                      : (conversion & ~static_cast<DWORD>(IME_CMODE_NATIVE));
  if (hangul) {
    ::ImmSetOpenStatus(context.get(), TRUE);
  }
  ::ImmSetConversionStatus(context.get(), conversion, sentence);
}

void TerminalImeBridge::CompleteComposition() {
  ImmContext context(view_window_);
  if (!context.IsValid()) {
    return;
  }
  const LONG bytes =
      ::ImmGetCompositionStringW(context.get(), GCS_COMPSTR, nullptr, 0);
  if (bytes > 0) {
    ::ImmNotifyIME(context.get(), NI_COMPOSITIONSTR, CPS_COMPLETE, 0);
  }
}

void TerminalImeBridge::BeginImeWindow() {
  // 일부 IME는 ImmSetCandidateWindow 대신 시스템 캐럿 위치를 쓴다(엔진과 동일).
  if (!caret_created_) {
    caret_created_ = ::CreateCaret(view_window_, nullptr, 1, 1) != FALSE;
  }
  MoveImeWindow();
}

void TerminalImeBridge::EndImeWindow() {
  if (caret_created_) {
    ::DestroyCaret();
    caret_created_ = false;
  }
}

void TerminalImeBridge::MoveImeWindow() {
  if (::GetFocus() != view_window_) {
    return;
  }
  ImmContext context(view_window_);
  if (!context.IsValid()) {
    return;
  }
  if (caret_created_) {
    ::SetCaretPos(caret_rect_.left, caret_rect_.bottom);
  }
  COMPOSITIONFORM composition_form = {
      CFS_POINT, {caret_rect_.left, caret_rect_.top}};
  ::ImmSetCompositionWindow(context.get(), &composition_form);
  CANDIDATEFORM candidate_form = {
      0, CFS_EXCLUDE, {caret_rect_.left, caret_rect_.bottom}, caret_rect_};
  ::ImmSetCandidateWindow(context.get(), &candidate_form);
}

std::optional<std::wstring> TerminalImeBridge::ReadCompositionString(
    DWORD type) {
  ImmContext context(view_window_);
  if (!context.IsValid()) {
    return std::nullopt;
  }
  const LONG bytes = ::ImmGetCompositionStringW(context.get(), type, nullptr, 0);
  if (bytes < 0 || bytes % sizeof(wchar_t) != 0) {
    return std::nullopt;
  }
  std::wstring text(bytes / sizeof(wchar_t), L'\0');
  if (bytes > 0) {
    const LONG copied =
        ::ImmGetCompositionStringW(context.get(), type, text.data(), bytes);
    if (copied < 0 || copied > bytes || copied % sizeof(wchar_t) != 0) {
      return std::nullopt;
    }
    text.resize(copied / sizeof(wchar_t));
  }
  return text;
}

void TerminalImeBridge::Trace(UINT message, WPARAM wparam, LPARAM lparam) {
  const char* name = nullptr;
  switch (message) {
    case WM_IME_STARTCOMPOSITION:
      name = "START";
      break;
    case WM_IME_COMPOSITION:
      name = "COMPOSITION";
      break;
    case WM_IME_ENDCOMPOSITION:
      name = "END";
      break;
    case WM_IME_CHAR:
      name = "IME_CHAR";
      break;
    case WM_IME_NOTIFY:
      name = "IME_NOTIFY";
      break;
    case WM_CHAR:
      name = "CHAR";
      break;
    case WM_KEYDOWN:
      name = "KEYDOWN";
      break;
    default:
      return;
  }
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("message")] = flutter::EncodableValue(name);
  payload[flutter::EncodableValue("wparam")] =
      flutter::EncodableValue(static_cast<int64_t>(wparam));
  payload[flutter::EncodableValue("lparam")] =
      flutter::EncodableValue(static_cast<int64_t>(lparam));
  payload[flutter::EncodableValue("enabled")] = flutter::EncodableValue(enabled_);
  if (message == WM_IME_COMPOSITION) {
    if (auto result = ReadCompositionString(GCS_RESULTSTR)) {
      payload[flutter::EncodableValue("result")] =
          flutter::EncodableValue(Utf8FromUtf16(result->c_str()));
    }
    if (auto comp = ReadCompositionString(GCS_COMPSTR)) {
      payload[flutter::EncodableValue("comp")] =
          flutter::EncodableValue(Utf8FromUtf16(comp->c_str()));
    }
  }
  channel_->InvokeMethod(
      "trace", std::make_unique<flutter::EncodableValue>(std::move(payload)));
}

void TerminalImeBridge::SendComposition(
    const std::optional<std::wstring>& commit,
    const std::optional<std::wstring>& composing) {
  flutter::EncodableMap payload;
  if (commit) {
    payload[flutter::EncodableValue("commit")] =
        flutter::EncodableValue(Utf8FromUtf16(commit->c_str()));
  }
  if (composing) {
    payload[flutter::EncodableValue("composing")] =
        flutter::EncodableValue(Utf8FromUtf16(composing->c_str()));
  }
  channel_->InvokeMethod(
      "composition",
      std::make_unique<flutter::EncodableValue>(std::move(payload)));
}
