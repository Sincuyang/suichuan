#ifndef RUNNER_FILE_DROP_TARGET_H_
#define RUNNER_FILE_DROP_TARGET_H_

#include <windows.h>
#include <ole2.h>
#include <shellapi.h>
#include <wrl/implements.h>

#include <functional>
#include <string>
#include <utility>
#include <vector>

#include "utils.h"

// Accept filesystem paths only. Never tell Explorer to move or delete originals.
class FileDropTarget final
    : public Microsoft::WRL::RuntimeClass<
          Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>,
          IDropTarget> {
 public:
  using Paths = std::vector<std::string>;
  FileDropTarget(std::function<void(bool)> hover,
                 std::function<void(Paths)> receive)
      : hover_(std::move(hover)), receive_(std::move(receive)) {}

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL,
                                      DWORD* effect) override {
    accepts_ = data && data->QueryGetData(&format_) == S_OK;
    return DragOver(0, {}, effect);
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL, DWORD* effect) override {
    *effect = accepts_ ? (*effect & DROPEFFECT_COPY) : DROPEFFECT_NONE;
    SetHover(*effect != DROPEFFECT_NONE);
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    accepts_ = false;
    SetHover(false);
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL,
                                 DWORD* effect) override {
    const bool allowed = accepts_ && (*effect & DROPEFFECT_COPY);
    DragLeave();
    *effect = DROPEFFECT_NONE;
    STGMEDIUM medium{};
    if (!allowed || !data || FAILED(data->GetData(&format_, &medium))) {
      return S_OK;
    }
    Paths paths;
    if (medium.tymed == TYMED_HGLOBAL && medium.hGlobal) {
      const auto files = static_cast<HDROP>(medium.hGlobal);
      const UINT count = DragQueryFileW(files, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; ++i) {
        const UINT length = DragQueryFileW(files, i, nullptr, 0);
        if (!length || length >= UNICODE_STRING_MAX_CHARS) continue;
        std::vector<wchar_t> path(length + 1);
        if (DragQueryFileW(files, i, path.data(), length + 1) == length) {
          auto utf8 = Utf8FromUtf16(path.data());
          if (!utf8.empty()) paths.push_back(std::move(utf8));
        }
      }
    }
    ReleaseStgMedium(&medium);
    if (!paths.empty()) *effect = DROPEFFECT_COPY;
    receive_(std::move(paths));
    return S_OK;
  }

 private:
  void SetHover(bool hovering) {
    if (hovering_ == hovering) return;
    hovering_ = hovering;
    hover_(hovering);
  }

  FORMATETC format_{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  bool accepts_ = false;
  bool hovering_ = false;
  std::function<void(bool)> hover_;
  std::function<void(Paths)> receive_;
};

#endif  // RUNNER_FILE_DROP_TARGET_H_
