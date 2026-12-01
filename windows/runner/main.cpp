#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

// Marks the main Noterr window, so a second launch can find it. Sticky
// windows run in their own processes and don't get this mark.
constexpr const wchar_t kMainWindowProp[] = L"NoterrMainWindow";

BOOL CALLBACK FindMainWindow(HWND hwnd, LPARAM found) {
  if (::GetPropW(hwnd, kMainWindowProp) != nullptr) {
    *reinterpret_cast<HWND*>(found) = hwnd;
    return FALSE;
  }
  return TRUE;
}

// Noterr is already running, often hidden in the tray (for example after an
// update restarted it). Bring its window to the front instead of quitting
// silently, which looked like "Noterr closes right after opening".
void ShowRunningNoterr() {
  HWND hwnd = nullptr;
  ::EnumWindows(FindMainWindow, reinterpret_cast<LPARAM>(&hwnd));
  if (hwnd == nullptr) {
    return;
  }
  ::ShowWindow(hwnd, ::IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(hwnd);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  bool is_multi_window =
      !command_line_arguments.empty() && command_line_arguments[0] == "multi_window";
  HANDLE single_instance_mutex = nullptr;
  HANDLE sticky_instance_mutex = nullptr;
  if (!is_multi_window) {
    single_instance_mutex =
        ::CreateMutexW(nullptr, TRUE, L"NoterrSingleInstanceMutex");
    if (single_instance_mutex != nullptr &&
        ::GetLastError() == ERROR_ALREADY_EXISTS) {
      ::CloseHandle(single_instance_mutex);
      ShowRunningNoterr();
      ::CoUninitialize();
      return EXIT_SUCCESS;
    }
  } else {
    sticky_instance_mutex =
        ::CreateMutexW(nullptr, TRUE, L"NoterrStickySingleInstanceMutex");
    if (sticky_instance_mutex != nullptr &&
        ::GetLastError() == ERROR_ALREADY_EXISTS) {
      ::CloseHandle(sticky_instance_mutex);
      ::CoUninitialize();
      return EXIT_SUCCESS;
    }
  }

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"noterr", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);
  if (!is_multi_window) {
    ::SetPropW(window.GetHandle(), kMainWindowProp, reinterpret_cast<HANDLE>(1));
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single_instance_mutex != nullptr) {
    ::CloseHandle(single_instance_mutex);
  }
  if (sticky_instance_mutex != nullptr) {
    ::CloseHandle(sticky_instance_mutex);
  }
  return EXIT_SUCCESS;
}
