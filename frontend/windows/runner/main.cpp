#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <filesystem>
#include <fstream>

#include "flutter_window.h"
#include "utils.h"

namespace {
// launch_at_startup checks the exact Run command. After an update the old
// version no longer matches, even if the user still has login enabled.
// Only migrate our quoted executable within the same versions directory.
// Leave Explorer's StartupApproved setting (including disabled) intact.
void RefreshLoginPath() {
  constexpr wchar_t run[] =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  wchar_t command[MAX_PATH + 3] = {};
  DWORD bytes = sizeof(command);
  if (::RegGetValueW(HKEY_CURRENT_USER, run, L"connective", RRF_RT_REG_SZ,
                     nullptr, command, &bytes) != ERROR_SUCCESS) {
    return;
  }
  const std::wstring previous(command);
  if (previous.size() < 3 || previous.front() != L'"' ||
      previous.find(L'"', 1) != previous.size() - 1) {
    return;
  }
  wchar_t exe[MAX_PATH];
  const DWORD length = ::GetModuleFileNameW(nullptr, exe, MAX_PATH);
  if (length == 0 || length >= MAX_PATH) return;
  const std::wstring next = L"\"" + std::wstring(exe) + L"\"";
  if (previous == next) return;

  const std::filesystem::path current(exe);
  const std::filesystem::path old(previous.substr(1, previous.size() - 2));
  const auto versions = current.parent_path().parent_path();
  if (versions.filename() != L"versions" ||
      current.filename() != L"connective.exe" ||
      old.filename() != current.filename() ||
      old.parent_path().parent_path() != versions) {
    return;
  }
  // A manually launched old version must never undo the update.
  std::ifstream pointer(versions.parent_path() / L"current.txt");
  std::string active;
  if (!(pointer >> active) ||
      current.parent_path().filename() != std::wstring(active.begin(), active.end())) {
    return;
  }
  ::RegSetKeyValueW(HKEY_CURRENT_USER, run, L"connective", REG_SZ, next.c_str(),
                    static_cast<DWORD>((next.size() + 1) * sizeof(wchar_t)));
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Single-instance guard (Bug 3): if another Connective window exists,
  // bring it to the foreground and exit immediately. The mutex handle is
  // released automatically by the kernel if this process crashes.
  // NB: the namespace separator must be an escaped backslash — a
  // bare "\C" is an unrecognized escape sequence (C4129), and the
  // Flutter build treats warnings as errors (C2220), which broke
  // `flutter build windows` entirely on current MSVC toolsets.
  HANDLE instance_mutex = ::CreateMutexW(
      nullptr, TRUE, L"Local\\ConnectiveDesktopSingleInstance");
  if (instance_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    // Scope the search to our window class: matching on the title
    // alone would happily foreground any unrelated window that
    // happens to be titled "connective" (the runner sets that title
    // at creation; Dart renames it to "Connective" right after).
    HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"connective");
    if (existing != nullptr) {
      if (::IsIconic(existing)) {
        ::ShowWindow(existing, SW_RESTORE);
      } else if (!::IsWindowVisible(existing)) {
        // Close-to-tray hides the window without minimizing it.
        ::ShowWindow(existing, SW_SHOW);
      }
      ::SetForegroundWindow(existing);
    }
    ::CloseHandle(instance_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  RefreshLoginPath();
  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"connective", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (instance_mutex != nullptr) {
    ::ReleaseMutex(instance_mutex);
    ::CloseHandle(instance_mutex);
  }
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
