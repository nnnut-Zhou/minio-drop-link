// Local, read-only by default. This is not the MinioDropLink app process.
// Build in an x64 Native Tools prompt with Windows SDK C++/WinRT headers:
// cl /nologo /std:c++17 /EHsc /W4 /O2 /MT /DUNICODE /D_UNICODE /I"%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt" WindowsNotificationCheck.cpp
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <roapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <propsys.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.UI.Notifications.h>
#include <chrono>
#include <cstring>
#include <cstdio>
#include <cwchar>
#include <string>

#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "uuid.lib")
#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "runtimeobject.lib")

namespace {
using namespace winrt::Windows::UI::Notifications;
constexpr wchar_t kAppId[] = L"com.nnnut-zhou.minio-drop-link";
constexpr wchar_t kInstallKey[] = L"Software\\MinioDropLink";
constexpr wchar_t kUninstallKey[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{E084215C-7B2B-4681-9D43-EA36D19456F1}_is1";
constexpr wchar_t kAppClass[] = L"Software\\Classes\\AppUserModelId\\com.nnnut-zhou.minio-drop-link";
constexpr wchar_t kExe[] = L"MinioDropLink.exe";
constexpr wchar_t kShortcut[] = L"MinioDropLink.lnk";
// PKEY_AppUserModel_ID, as documented in Propkey.h / Microsoft Learn.
constexpr PROPERTYKEY kAppIdProperty = {
    {0x9f4c2855, 0x9f79, 0x4b39, {0xa8, 0xd0, 0xe1, 0xd4, 0x2d, 0xe1, 0xd5, 0xf3}}, 5
};

void line(const char* key, const char* value) { std::printf("%s=%s\n", key, value); }
void number(const char* key, unsigned long n) { std::printf("%s=%lu\n", key, n); }
void hrline(const char* key, HRESULT hr) { std::printf("%s=0x%08lX\n", key, static_cast<unsigned long>(hr)); }

const char* registry_result(LSTATUS rc) {
    switch (rc) {
        case ERROR_SUCCESS: return "present";
        case ERROR_FILE_NOT_FOUND:
        case ERROR_PATH_NOT_FOUND: return "absent";
        case ERROR_ACCESS_DENIED: return "access-denied";
        case ERROR_UNSUPPORTED_TYPE:
        case ERROR_INVALID_DATA: return "invalid-value";
        case ERROR_MORE_DATA: return "oversized-value";
        default: return "read-error";
    }
}

LSTATUS registry_string(const wchar_t* key, const wchar_t* name, std::wstring& value) {
    wchar_t buffer[1024]{};
    DWORD size = sizeof buffer;
    const auto rc = RegGetValueW(HKEY_CURRENT_USER, key, name, RRF_RT_REG_SZ | RRF_NOEXPAND, nullptr, buffer, &size);
    if (rc != ERROR_SUCCESS) return rc;
    const size_t count = size / sizeof(wchar_t);
    if (size % sizeof(wchar_t) || count < 2 || count > _countof(buffer) ||
        buffer[count - 1] != L'\0' || std::wcslen(buffer) != count - 1) return ERROR_INVALID_DATA;
    value.assign(buffer, count - 1);
    return ERROR_SUCCESS;
}

enum class FileState { Present, Absent, Denied, Error, Unsafe };
const char* file_name(FileState state) {
    switch (state) {
        case FileState::Present: return "present";
        case FileState::Absent: return "absent";
        case FileState::Denied: return "access-denied";
        case FileState::Unsafe: return "nonlocal-or-unsafe";
        default: return "read-error";
    }
}

// Reject UNC, device spelling, mapped/remote drives, ADS and dot segments
// before probing. No Resolve(), ShellExecute(), or opening an install image.
FileState inspect_local(std::wstring path, bool directory) {
    if (directory) while (path.size() > 3 && path.back() == L'\\') path.pop_back();
    if (path.size() < 4 || path.size() >= MAX_PATH || path[1] != L':' || path[2] != L'\\' ||
        !((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) ||
        path.find_first_of(L":/\"<>|?*", 2) != std::wstring::npos) return FileState::Unsafe;
    const std::wstring root = path.substr(0, 3);
    if (GetDriveTypeW(root.c_str()) != DRIVE_FIXED) return FileState::Unsafe;
    size_t start = 3;
    for (;;) {
        const size_t end = path.find(L'\\', start);
        const bool last = end == std::wstring::npos;
        const auto segment = path.substr(start, last ? end : end - start);
        if (segment.empty() || segment.back() == L'.' || segment.back() == L' ' ||
            segment.find_first_of(L"\r\n\t") != std::wstring::npos) return FileState::Unsafe;
        const auto prefix = last ? path : path.substr(0, end);
        const DWORD attr = GetFileAttributesW(prefix.c_str());
        if (attr == INVALID_FILE_ATTRIBUTES) {
            const auto code = GetLastError();
            if (code == ERROR_FILE_NOT_FOUND || code == ERROR_PATH_NOT_FOUND) return FileState::Absent;
            if (code == ERROR_ACCESS_DENIED) return FileState::Denied;
            return FileState::Error;
        }
        if (attr & FILE_ATTRIBUTE_REPARSE_POINT) return FileState::Unsafe;
        if (((attr & FILE_ATTRIBUTE_DIRECTORY) != 0) != (!last || directory)) return FileState::Unsafe;
        if (last) return FileState::Present;
        start = end + 1;
    }
}

bool report_install() {
    std::wstring exe, directory;
    const auto erc = registry_string(kInstallKey, L"InstalledExe", exe);
    const auto drc = registry_string(kUninstallKey, L"InstallLocation", directory);
    line("install_marker", registry_result(erc));
    line("uninstall_location", registry_result(drc));
    const auto state = erc == ERROR_SUCCESS ? inspect_local(exe, false) : FileState::Error;
    line("registered_executable", erc == ERROR_SUCCESS ? file_name(state) : "not-checked");
    if (erc != ERROR_SUCCESS || drc != ERROR_SUCCESS) {
        line("install_registration", "not-checked");
        return false;
    }
    while (directory.size() > 3 && directory.back() == L'\\') directory.pop_back();
    if (directory.back() != L'\\') directory += L'\\';
    directory += kExe;
    const bool same = CompareStringOrdinal(exe.c_str(), -1, directory.c_str(), -1, TRUE) == CSTR_EQUAL;
    line("install_registration", same ? "consistent" : "mismatch");
    return same && state == FileState::Present;
}

void report_app_class() {
    HKEY key{};
    const auto rc = RegOpenKeyExW(HKEY_CURRENT_USER, kAppClass, 0, KEY_QUERY_VALUE, &key);
    line("aumid_user_class", registry_result(rc));
    if (rc != ERROR_SUCCESS) {
        line("class_toast_enabled", "not-checked");
        return;
    }
    DWORD value{}, size = sizeof value;
    const auto result = RegGetValueW(key, nullptr, L"ToastEnabled", RRF_RT_REG_DWORD, nullptr, &value, &size);
    RegCloseKey(key);
    if (result == ERROR_SUCCESS && size == sizeof value && value <= 1)
        number("class_toast_enabled", value);
    else
        line("class_toast_enabled", result == ERROR_SUCCESS ? "nonboolean-dword" : registry_result(result));
}

void report_os() {
    using GetVersion = LONG(WINAPI*)(OSVERSIONINFOW*);
    const auto ntdll = GetModuleHandleW(L"ntdll.dll");
    const auto proc = ntdll ? GetProcAddress(ntdll, "RtlGetVersion") : nullptr;
    GetVersion get_version{};
    static_assert(sizeof(get_version) == sizeof(proc));
    std::memcpy(&get_version, &proc, sizeof(proc)); // avoid an incompatible-function cast warning
    OSVERSIONINFOW version{};
    version.dwOSVersionInfoSize = sizeof version;
    if (!get_version || get_version(&version) != 0) {
        line("windows_version", "unavailable");
        return;
    }
    std::printf("windows_version=%lu.%lu.%lu\n", version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber);
}

bool report_shortcut() {
    PWSTR raw{};
    const HRESULT known = SHGetKnownFolderPath(FOLDERID_Programs, KF_FLAG_DONT_VERIFY, nullptr, &raw);
    if (FAILED(known) || !raw) {
        CoTaskMemFree(raw);
        hrline("start_menu_folder_hr", FAILED(known) ? known : E_UNEXPECTED);
        line("shortcut_aumid", "not-checked");
        return false;
    }
    std::wstring path(raw);
    CoTaskMemFree(raw);
    if (path.empty()) { line("shortcut_aumid", "not-checked"); return false; }
    if (path.back() != L'\\') path += L'\\';
    path += kShortcut;
    const auto state = inspect_local(path, false);
    line("start_menu_shortcut", file_name(state));
    if (state != FileState::Present) {
        line("shortcut_aumid", "not-checked");
        return false;
    }
    try {
        winrt::com_ptr<IShellLinkW> link;
        winrt::check_hresult(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
            __uuidof(IShellLinkW), link.put_void()));
        winrt::check_hresult(link.as<IPersistFile>()->Load(path.c_str(), STGM_READ));
        const auto store = link.as<IPropertyStore>();
        PROPVARIANT value{};
        struct Clear { PROPVARIANT* p; ~Clear() { PropVariantClear(p); } } clear{&value};
        const HRESULT got = store->GetValue(kAppIdProperty, &value);
        hrline("shortcut_aumid_hr", got);
        if (FAILED(got)) { line("shortcut_aumid", "read-error"); return false; }
        const bool have = value.vt == VT_LPWSTR && value.pwszVal && *value.pwszVal;
        const bool match = have && std::wcscmp(value.pwszVal, kAppId) == 0;
        line("shortcut_aumid", match ? "match" : have ? "mismatch" : "absent");
        return match;
    } catch (const winrt::hresult_error& e) {
        hrline("shortcut_aumid_hr", e.code());
        line("shortcut_aumid", "read-error");
        return false;
    }
}

const char* setting_name(NotificationSetting v) {
    switch (v) {
        case NotificationSetting::Enabled: return "Enabled";
        case NotificationSetting::DisabledForApplication: return "DisabledForApplication";
        case NotificationSetting::DisabledForUser: return "DisabledForUser";
        case NotificationSetting::DisabledByGroupPolicy: return "DisabledByGroupPolicy";
        case NotificationSetting::DisabledByManifest: return "DisabledByManifest";
        default: return "Unknown";
    }
}

void report_history(const winrt::hstring& tag, const winrt::hstring& group) {
    // Search only this AUMID and compare unique test tag/group; never fetch XML/body.
    const ULONGLONG start = GetTickCount64();
    try {
        const auto history = ToastNotificationManager::History();
        do {
            for (const auto& item : history.GetHistory(kAppId)) {
                if (item.Group() == group && item.Tag() == tag) {
                    hrline("history_hr", S_OK);
                    line("diagnostic_in_history", "yes");
                    return;
                }
            }
            Sleep(200);
        } while (GetTickCount64() - start < 3000);
        hrline("history_hr", S_OK);
        line("diagnostic_in_history", "not-observed");
    } catch (const winrt::hresult_error& e) {
        hrline("history_hr", e.code());
        line("diagnostic_in_history", "unavailable");
    }
}

int show_test(const ToastNotifier& notifier) {
    GUID guid{};
    const HRESULT guid_hr = CoCreateGuid(&guid);
    if (FAILED(guid_hr)) {
        hrline("diagnostic_tag_hr", guid_hr);
        line("show", "not-submitted");
        return 4;
    }
    wchar_t chars[20]{};
    swprintf_s(chars, _countof(chars), L"%08lX%04X%04X", guid.Data1, static_cast<unsigned>(guid.Data2), static_cast<unsigned>(guid.Data3));
    const winrt::hstring tag(chars), group(L"MDLProbe");
    const char* stage = "toast_create_hr";
    try {
        winrt::Windows::Data::Xml::Dom::XmlDocument doc;
        doc.LoadXml(L"<toast><visual><binding template=\"ToastGeneric\"><text>MinioDropLink &#x901A;&#x77E5;&#x6D4B;&#x8BD5;</text><text>1 &#x6761;&#x8BCA;&#x65AD;&#x901A;&#x77E5;</text></binding></visual></toast>");
        const ToastNotification toast(doc);
        toast.Tag(tag);
        toast.Group(group);
        // Limit this diagnostic's lifetime. Never clear existing app notifications.
        const auto expires = winrt::box_value(winrt::clock::now() + std::chrono::minutes(2))
            .as<winrt::Windows::Foundation::IReference<winrt::Windows::Foundation::DateTime>>();
        toast.ExpirationTime(expires);
        hrline(stage, S_OK);
        stage = "show_hr";
        notifier.Show(toast);
        hrline(stage, S_OK);
        line("show", "submitted-not-proof-of-banner");
    } catch (const winrt::hresult_error& e) {
        hrline(stage, e.code());
        line("show", "failed");
        return 4;
    }
    report_history(tag, group);
    return 0;
}
} // namespace

static int run_probe(int argc, wchar_t* argv[]) try {
    const bool show = argc == 2 && std::wcscmp(argv[1], L"--show") == 0;
    if (argc != 1 && !show) {
        std::puts("usage=MinioDropLink-NotificationCheck.exe [--show]");
        return 2;
    }
    line("probe", "standalone-not-the-running-app");
    line("mode", show ? "explicit-one-toast" : "read-only");
    report_os();
    const bool installed = report_install();
    report_app_class();
    DWORD global{},size=sizeof(global);
    const auto gr=RegGetValueW(HKEY_CURRENT_USER,L"Software\\Microsoft\\Windows\\CurrentVersion\\PushNotifications",L"ToastEnabled",RRF_RT_REG_DWORD,nullptr,&global,&size);
    if(gr==ERROR_SUCCESS && size==sizeof(global) && global<=1) number("user_toast_enabled_registry",global);
    else line("user_toast_enabled_registry",gr==ERROR_SUCCESS?"nonboolean-dword":registry_result(gr));
    const HRESULT initialized = RoInitialize(RO_INIT_MULTITHREADED);
    hrline("ro_initialize_hr", initialized);
    if (FAILED(initialized)) {
        line("notifier", "not-checked");
        if (show) line("show", "not-submitted");
        return show ? 4 : 0;
    }
    struct Apartment { ~Apartment() { RoUninitialize(); } } apartment;
    const bool shortcut = report_shortcut();
    ToastNotifier notifier{nullptr};
    try {
        notifier = ToastNotificationManager::CreateToastNotifier(kAppId);
        hrline("notifier_hr", notifier ? S_OK : E_UNEXPECTED);
    } catch (const winrt::hresult_error& e) {
        hrline("notifier_hr", e.code());
    }
    if (!notifier) {
        if (show) line("show", "not-submitted");
        return show ? 4 : 0;
    }
    NotificationSetting setting{};
    try {
        setting = notifier.Setting();
        hrline("setting_hr", S_OK);
        line("setting", setting_name(setting));
        std::printf("setting_raw=%d\n", static_cast<int>(setting));
    } catch (const winrt::hresult_error& e) {
        hrline("setting_hr", e.code());
        if (show) line("show", "not-submitted");
        return show ? 4 : 0;
    }
    if (!show) return 0;
    if (setting != NotificationSetting::Enabled) { line("show", "blocked-by-notification-setting"); return 3; }
    if (!installed || !shortcut) { line("show", "blocked-by-install-or-shortcut-check"); return 3; }
    return show_test(notifier);
} catch (...) {
    line("probe_error", "unexpected-error");
    return 4;
}

int wmain(int argc,wchar_t* argv[]) {
    const int code=run_probe(argc,argv);
    DWORD in{},out{};
    if(GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE),&in) && GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE),&out)) {
        std::puts("\nPress Enter to close.");
        std::getchar();
    }
    return code;
}
