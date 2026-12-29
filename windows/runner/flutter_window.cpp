#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <shlobj.h>

#include <optional>
#include <variant>

#include "file_drop_target.h"
#include "flutter/generated_plugin_registrant.h"

namespace {
// Explorer consumes a double-NUL-terminated list of UTF-16 paths. The
// clipboard owns the allocation only after SetClipboardData succeeds.
bool CopyFileToClipboard(HWND owner, const std::string& path) {
  if (path.empty() || path.find('\0') != std::string::npos) return false;
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                        path.c_str(), -1, nullptr, 0);
  if (count <= 1) return false;
  const SIZE_T bytes = sizeof(DROPFILES) +
                       (static_cast<SIZE_T>(count) + 1) * sizeof(wchar_t);
  HGLOBAL memory = GlobalAlloc(GHND, bytes);
  if (!memory) return false;
  auto* drop = static_cast<DROPFILES*>(GlobalLock(memory));
  if (!drop) {
    GlobalFree(memory);
    return false;
  }
  drop->pFiles = sizeof(DROPFILES);
  drop->fWide = TRUE;
  auto* names = reinterpret_cast<wchar_t*>(drop + 1);
  const bool converted = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                             path.c_str(), -1, names, count) == count;
  GlobalUnlock(memory);
  bool copied = false;
  if (converted && OpenClipboard(owner)) {
    copied = EmptyClipboard() && SetClipboardData(CF_HDROP, memory) != nullptr;
    CloseClipboard();
  }
  if (!copied) GlobalFree(memory);
  return copied;
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  flutter::MethodChannel<flutter::EncodableValue> files(
      flutter_controller_->engine()->messenger(), "suichuan/files",
      &flutter::StandardMethodCodec::GetInstance());
  files.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "copyFile") {
      result->NotImplemented();
      return;
    }
    const auto* path = std::get_if<std::string>(call.arguments());
    if (path && CopyFileToClipboard(GetHandle(), *path)) {
      result->Success();
    } else {
      result->Error("copy_failed", "Could not copy file to clipboard");
    }
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  using Value = flutter::EncodableValue;
  auto drop_channel = std::make_shared<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), "suichuan/drop",
      &flutter::StandardMethodCodec::GetInstance());
  auto target = Microsoft::WRL::Make<FileDropTarget>(
      [drop_channel](bool hovering) {
        drop_channel->InvokeMethod("hover", std::make_unique<Value>(hovering));
      },
      [drop_channel](FileDropTarget::Paths paths) {
        flutter::EncodableList files;
        files.reserve(paths.size());
        for (auto& path : paths) files.emplace_back(std::move(path));
        drop_channel->InvokeMethod("drop", std::make_unique<Value>(std::move(files)));
      });
  drop_registered_ = SUCCEEDED(RegisterDragDrop(GetHandle(), target.Get()));

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (drop_registered_ && GetHandle()) {
    RevokeDragDrop(GetHandle());
    drop_registered_ = false;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Win32Window clears its handle before calling OnDestroy on WM_DESTROY.
  if (message == WM_DESTROY && drop_registered_) {
    RevokeDragDrop(hwnd);
    drop_registered_ = false;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
