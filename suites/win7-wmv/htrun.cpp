// htrun: one play, pause, close session of the player with heaptrace.dll loaded before its first instruction.
//
//   htrun.exe --dll <heaptrace.dll> [--play S] [--pause S] [--wait S] -- <player command line>
//
// After w7run.cpp in the amd-driver-emulator repo. The DLL goes in through a remote LoadLibraryW while the main
// thread is still suspended, so only the static imports' own start-up is missed. Static CRT: runs on Windows 7.
#include <windows.h>
#include <stdio.h>
#include <string>

#pragma comment(lib, "user32.lib")

static DWORD g_pid;
static HWND g_frame;

static BOOL CALLBACK FindFrame(HWND h, LPARAM)
{
    DWORD pid = 0;
    GetWindowThreadProcessId(h, &pid);
    wchar_t cls[64];
    if (pid == g_pid && IsWindowVisible(h) && GetClassNameW(h, cls, 64) && !wcscmp(cls, L"MediaPlayerClassicW")) {
        g_frame = h;
        return FALSE;
    }
    return TRUE;
}

static BOOL CALLBACK ListOthers(HWND h, LPARAM)
{
    DWORD pid = 0;
    GetWindowThreadProcessId(h, &pid);
    wchar_t cls[128], title[256];
    if (pid == g_pid && IsWindowVisible(h)) {
        GetClassNameW(h, cls, 128);
        GetWindowTextW(h, title, 256);
        printf("window=%ls '%ls'\n", cls, title);
    }
    return TRUE;
}

int wmain(int argc, wchar_t** argv)
{
    int play = 10, pause = 3, wait = 60;
    std::wstring dll;
    for (int i = 1; i < argc && wcscmp(argv[i], L"--"); i++) {
        if (!wcscmp(argv[i], L"--dll") && i + 1 < argc) dll = argv[++i];
        else if (!wcscmp(argv[i], L"--play") && i + 1 < argc) play = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--pause") && i + 1 < argc) pause = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--wait") && i + 1 < argc) wait = _wtoi(argv[++i]);
    }
    const wchar_t* sep = wcsstr(GetCommandLineW(), L" -- ");
    if (!sep || dll.empty()) { fprintf(stderr, "usage: htrun --dll <full path> [--play S] [--pause S] [--wait S] -- <command line>\n"); return 2; }
    std::wstring cmd = sep + 4;
    STARTUPINFOW si = { sizeof si };
    PROCESS_INFORMATION pi = {};
    if (!CreateProcessW(nullptr, &cmd[0], nullptr, nullptr, FALSE, CREATE_SUSPENDED, nullptr, nullptr, &si, &pi)) {
        printf("CreateProcess failed: %lu\n", GetLastError());
        return 2;
    }
    g_pid = pi.dwProcessId;
    if (wcsstr(GetCommandLineW(), L" --pageheap ") && wcsstr(GetCommandLineW(), L" --pageheap ") < sep) {
        // As w7run --pageheap: FLG_HEAP_PAGE_ALLOCS in the PEB, before the remote thread below runs process start-up.
        struct { LONG_PTR status; BYTE* peb; ULONG_PTR rest[4]; } pbi = {};
        typedef LONG(NTAPI* Q)(HANDLE, int, PVOID, ULONG, PULONG);
        ((Q)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtQueryInformationProcess"))(pi.hProcess, 0, &pbi, sizeof pbi, nullptr);
        DWORD flags = 0;
        ReadProcessMemory(pi.hProcess, pbi.peb + 0xBC, &flags, 4, nullptr);
        flags |= 0x02000000;
        printf("pageheap flag written: %d\n", WriteProcessMemory(pi.hProcess, pbi.peb + 0xBC, &flags, 4, nullptr));
    }
    SIZE_T bytes = (dll.size() + 1) * 2;
    void* remote = VirtualAllocEx(pi.hProcess, nullptr, bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    WriteProcessMemory(pi.hProcess, remote, dll.c_str(), bytes, nullptr);
    HANDLE t = CreateRemoteThread(pi.hProcess, nullptr, 0,
                                  (LPTHREAD_START_ROUTINE)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "LoadLibraryW"),
                                  remote, 0, nullptr);
    DWORD ok = 0;
    if (t) { WaitForSingleObject(t, 30000); GetExitCodeThread(t, &ok); CloseHandle(t); }
    if (!ok) { printf("injection failed: %lu\n", GetLastError()); TerminateProcess(pi.hProcess, 2); return 2; }
    printf("pid=%lu injected\n", g_pid);
    fflush(stdout);
    ResumeThread(pi.hThread);
    for (int i = 0; i < 120 && !g_frame; i++) {
        if (WaitForSingleObject(pi.hProcess, 500) == WAIT_OBJECT_0) break;
        EnumWindows(FindFrame, 0);
    }
    printf("frameFound=%s\n", g_frame ? "True" : "False");
    if (g_frame && WaitForSingleObject(pi.hProcess, play * 1000) == WAIT_TIMEOUT) {
        EnumWindows(ListOthers, 0);
        PostMessageW(g_frame, WM_COMMAND, 888, 0);   // ID_PLAY_PAUSE
        if (WaitForSingleObject(pi.hProcess, pause * 1000) == WAIT_TIMEOUT)
            PostMessageW(g_frame, WM_SYSCOMMAND, SC_CLOSE, 0);
    }
    DWORD code = 0xDEAD;
    if (WaitForSingleObject(pi.hProcess, wait * 1000) == WAIT_OBJECT_0) {
        GetExitCodeProcess(pi.hProcess, &code);
        printf("exitCode=%ld (%08lx)\n", (long)code, code);
    } else {
        printf("exitCode=hung\n");
        TerminateProcess(pi.hProcess, 0xDEAD);
    }
    return (int)code;
}
