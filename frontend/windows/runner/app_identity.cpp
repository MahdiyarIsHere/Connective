#include "app_identity.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <tlhelp32.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <initguid.h>
#include <propkey.h>

#include <set>
#include <thread>

#include "utils.h"

namespace {
using flutter::EncodableList;
using flutter::EncodableMap;
using Value = flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

std::string Description(const wchar_t* path) {
  ComPtr<IShellItem2> item;
  if (FAILED(SHCreateItemFromParsingName(path, nullptr, IID_PPV_ARGS(&item)))) {
    return {};
  }
  PWSTR text = nullptr;
  if (FAILED(item->GetString(PKEY_FileDescription, &text))) return {};
  auto name = Utf8FromUtf16(text);
  CoTaskMemFree(text);
  return name;
}

// Send the same encoded PNG format as the Linux and Android pickers.
std::vector<uint8_t> Logo(IWICImagingFactory* factory, const wchar_t* path) {
  SHFILEINFOW file = {};
  if (!factory || !SHGetFileInfoW(path, 0, &file, sizeof(file),
                                  SHGFI_ICON | SHGFI_LARGEICON)) {
    return {};
  }
  ComPtr<IWICBitmap> image;
  HRESULT status = factory->CreateBitmapFromHICON(file.hIcon, &image);
  DestroyIcon(file.hIcon);
  if (FAILED(status)) return {};

  ComPtr<IStream> stream;
  stream.Attach(SHCreateMemStream(nullptr, 0));
  ComPtr<IWICBitmapEncoder> encoder;
  ComPtr<IWICBitmapFrameEncode> frame;
  if (!stream || FAILED(factory->CreateEncoder(GUID_ContainerFormatPng,
                                                nullptr, &encoder)) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(encoder->CreateNewFrame(&frame, nullptr)) ||
      FAILED(frame->Initialize(nullptr)) ||
      FAILED(frame->WriteSource(image.Get(), nullptr)) ||
      FAILED(frame->Commit()) || FAILED(encoder->Commit())) {
    return {};
  }
  STATSTG stat = {};
  if (FAILED(stream->Stat(&stat, STATFLAG_NONAME)) ||
      stat.cbSize.QuadPart > 256 * 1024 ||
      FAILED(stream->Seek({}, STREAM_SEEK_SET, nullptr))) {
    return {};
  }
  std::vector<uint8_t> bytes(stat.cbSize.LowPart);
  ULONG read = 0;
  if (FAILED(stream->Read(bytes.data(), stat.cbSize.LowPart, &read)) ||
      read != bytes.size()) return {};
  return bytes;
}

// The backend supplies normalized basenames. Resolve only requested IDs and
// keep the executable paths local to this lookup, including on refresh.
EncodableMap Lookup(std::set<std::string> ids) {
  EncodableMap result;
  ComPtr<IWICImagingFactory> factory;
  CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                   IID_PPV_ARGS(&factory));
  HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot == INVALID_HANDLE_VALUE) return result;
  PROCESSENTRY32W entry = {};
  entry.dwSize = sizeof(entry);
  std::vector<wchar_t> path(32768);
  for (BOOL more = Process32FirstW(snapshot, &entry); more && !ids.empty();
       more = Process32NextW(snapshot, &entry)) {
    CharLowerBuffW(entry.szExeFile, static_cast<DWORD>(wcslen(entry.szExeFile)));
    auto id = Utf8FromUtf16(entry.szExeFile);
    if (id.size() > 4 && id.compare(id.size() - 4, 4, ".exe") == 0) {
      id.resize(id.size() - 4);
    }
    if (!ids.count(id)) continue;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE,
                                 entry.th32ProcessID);
    if (!process) continue;
    DWORD length = static_cast<DWORD>(path.size());
    BOOL found = QueryFullProcessImageNameW(process, 0, path.data(), &length);
    CloseHandle(process);
    if (!found) continue;
    ids.erase(id);
    auto name = Description(path.data());
    EncodableMap info = {{Value("label"), Value(name.empty() ? id : name)}};
    auto icon = Logo(factory.Get(), path.data());
    if (!icon.empty()) info[Value("icon")] = Value(std::move(icon));
    result[Value(id)] = Value(std::move(info));
  }
  CloseHandle(snapshot);
  return result;
}
}  // namespace

void RegisterAppIdentity(flutter::BinaryMessenger* messenger) {
  flutter::MethodChannel<Value> channel(messenger, "dev.connective/app_identity",
                                         &flutter::StandardMethodCodec::GetInstance());
  channel.SetMethodCallHandler([](const flutter::MethodCall<Value>& call,
                                  std::unique_ptr<flutter::MethodResult<Value>> reply) {
    const auto* list = std::get_if<EncodableList>(call.arguments());
    if (call.method_name() != "lookup" || !list) {
      reply->NotImplemented();
      return;
    }
    std::set<std::string> ids;
    for (const auto& value : *list) {
      if (auto* id = std::get_if<std::string>(&value)) ids.insert(*id);
    }
    // Shell properties and icon extraction can block. Flutter's binary reply
    // supports worker threads and discards replies after engine shutdown.
    std::thread([ids = std::move(ids), reply = std::move(reply)]() mutable {
      if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {
        reply->Success(Value(EncodableMap{}));
        return;
      }
      auto result = Lookup(std::move(ids));
      CoUninitialize();
      reply->Success(Value(std::move(result)));
    }).detach();
  });
}
