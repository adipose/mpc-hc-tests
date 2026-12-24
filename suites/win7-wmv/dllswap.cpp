// dllswap.dll: loads a DLL from DLLSWAP_DIR in place of the one asked for, when a file of that name is there. For #4257:
// the July 2021 WMVDECOD.DLL in the test player on a guest whose System32 has the 2016 one, without touching System32
// or the registry. Works on Windows 7, whose COM is in ole32 (w7shim's W7RT_DLL_DIR needs combase).
//
// Logs to DLLSWAP_LOG: each swap with the path and PE timestamp of what really loaded, whether full page heap is
// active (tested, not assumed), and every access violation, first chance, with its stack as module+rva.
//
// Without page heap: just before wmvdecod.dll loads, copies every busy 89-104 byte block of the process heap, then
// polls them and logs any where one dword changed and all the rest did not (VECTOR = looks like a menu vector).
// With page heap and DLLSWAP_LETGO=1: a write into the no-access page after a block logs that block's start and size
// (from page heap's own header), commits the page zero-filled, lets the write go on, and logs what landed there.
//
// DLLSWAP_PAD=n: right after wmvdecod.dll loads, points its own malloc, operator new, HeapAlloc and CoTaskMemAlloc
// imports at versions that ask for n bytes more, and logs which of them make 100 and 124 byte requests.
// DLLSWAP_PADCOM=n: the same for every CoTaskMemAlloc of 88-167 bytes in the process, whoever calls it.
#include <windows.h>
#include <stdio.h>
#include <stdarg.h>
#include "MinHook.h"

typedef HMODULE(WINAPI* LoadFn)(LPCWSTR, HANDLE, DWORD);
static LoadFn oLoad;
static wchar_t g_dir[MAX_PATH], g_log[MAX_PATH];
static volatile LONG g_faults;
static bool g_pageHeap, g_letGo;
struct Watched { BYTE* p; DWORD cb; bool vec, done; BYTE copy[104]; };
static Watched g_w[20000];
static volatile LONG g_nw, g_changed;
static BYTE* g_pages[8]; static BYTE g_seen[8][4096];
static volatile LONG g_np;

static void Out(const char* fmt, ...)
{
    char b[1024];
    va_list ap; va_start(ap, fmt);
    int n = _vsnprintf_s(b, sizeof b, _TRUNCATE, fmt, ap);
    va_end(ap);
    if (n < 0) n = (int)strlen(b);
    HANDLE f = CreateFileW(g_log, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS, 0, nullptr);
    if (f == INVALID_HANDLE_VALUE) return;
    DWORD w; WriteFile(f, b, n, &w, nullptr); CloseHandle(f);
}

static void Where(DWORD64 a, char* out, size_t cb)
{
    HMODULE m = nullptr; wchar_t p[MAX_PATH] = L"?";
    if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCWSTR)a, &m) && m) {
        GetModuleFileNameW(m, p, MAX_PATH);
        wchar_t* s = wcsrchr(p, L'\\');
        sprintf_s(out, cb, "%ls+%llx", s ? s + 1 : p, a - (DWORD64)m);
    } else sprintf_s(out, cb, "%llx", a);
}

// The busy block whose end is at or just before page (full page heap): its header ends with stamp dcbabbbb.
static void OwnerOf(BYTE* page)
{
    __try {
        for (BYTE* q = page - 16; q > page - 0x4000; q -= 16)
            if (*(DWORD*)(q - 4) == 0xdcbabbbb && *(DWORD*)(q - 0x40) == 0xabcdbbbb) {
                Out("  block in front of the page: start %p, requested %llu bytes, ends %lld before the page\r\n", q,
                    *(DWORD64*)(q - 0x30), (long long)(page - q - *(DWORD64*)(q - 0x30)));
                return;
            }
    } __except (EXCEPTION_EXECUTE_HANDLER) {}
    Out("  no page-heap header found in front of the page\r\n");
}

static void Snapshot()
{
    HANDLE h = GetProcessHeap(); PROCESS_HEAP_ENTRY e = {}; LONG n = 0, v = 0;
    HeapLock(h);
    while (n < 20000 && HeapWalk(h, &e)) {
        if (!(e.wFlags & PROCESS_HEAP_ENTRY_BUSY) || e.cbData < 89 || e.cbData > 104) continue;
        Watched& w = g_w[n];
        w.p = (BYTE*)e.lpData; w.cb = e.cbData; memcpy(w.copy, w.p, e.cbData);
        DWORD64* q = (DWORD64*)w.copy;
        w.vec = e.cbData == 104;
        for (int i = 0; w.vec && i < 7; i++) w.vec = q[i] > 0x10000 && q[i] < 0x100000000 && !(q[i] & 7);
        v += w.vec; n++;
    }
    DWORD err = GetLastError();
    HeapUnlock(h);
    g_nw = n;
    Out("snapshot: %ld blocks of 89-104 bytes, %ld look like menu vectors (walk ended with %lu)\r\n", n, v, err);
}

static DWORD WINAPI Poll(LPVOID)
{
    for (bool run = true; run; Sleep(20)) {
        for (LONG i = 0; i < g_nw; i++) {
            Watched& w = g_w[i];
            if (w.done) continue;
            __try {
                int diffs = 0, at = 0;
                for (DWORD o = 0; o + 4 <= w.cb; o += 4)
                    if (*(DWORD*)(w.p + o) != *(DWORD*)(w.copy + o)) { diffs++; at = o; }
                if (diffs != 1 || (!w.vec && at != 0x34)) continue;
                w.done = true; InterlockedIncrement(&g_changed);
                Out("CHANGED %s block %p (%lu bytes): only +0x%x, %08lx -> %08lx\r\n", w.vec ? "VECTOR" : "other", w.p, w.cb, at,
                    *(DWORD*)(w.copy + at), *(DWORD*)(w.p + at));
            } __except (EXCEPTION_EXECUTE_HANDLER) { w.done = true; }
        }
        for (LONG i = 0; i < g_np && i < 8; i++) {
            if (!g_pages[i]) continue;
            __try {
                for (int o = 0; o < 4096; o++)
                    if (g_pages[i][o] != g_seen[i][o]) {
                        Out("LANDED page %p +0x%x: byte %02x -> %02x\r\n", g_pages[i], o, g_seen[i][o], g_pages[i][o]);
                        g_seen[i][o] = g_pages[i][o];
                    }
            } __except (EXCEPTION_EXECUTE_HANDLER) { Out("page %p gone (block freed)\r\n", g_pages[i]); g_pages[i] = nullptr; }
        }
    }
    return 0;
}

static LONG CALLBACK Veh(EXCEPTION_POINTERS* e)
{
    DWORD c = e->ExceptionRecord->ExceptionCode;
    if (c != EXCEPTION_ACCESS_VIOLATION && c != 0xC0000374 && c != 0x80000003) return EXCEPTION_CONTINUE_SEARCH;
    if (InterlockedIncrement(&g_faults) > 20) return EXCEPTION_CONTINUE_SEARCH;
    char s[300];
    Where((DWORD64)e->ExceptionRecord->ExceptionAddress, s, sizeof s);
    Out("FAULT %08lx at %s, %s %p, tid %lu\r\n", c, s, e->ExceptionRecord->NumberParameters > 1 && e->ExceptionRecord->ExceptionInformation[0] == 1 ? "WRITE" : "read",
        (void*)(e->ExceptionRecord->NumberParameters > 1 ? e->ExceptionRecord->ExceptionInformation[1] : 0), GetCurrentThreadId());
    bool go = false;
    if (g_letGo && c == EXCEPTION_ACCESS_VIOLATION && e->ExceptionRecord->ExceptionInformation[0] == 1) {
        BYTE* page = (BYTE*)(e->ExceptionRecord->ExceptionInformation[1] & ~0xFFFull);
        MEMORY_BASIC_INFORMATION mi = {}; VirtualQuery(page, &mi, sizeof mi);
        if (mi.State == MEM_RESERVE) {
            OwnerOf(page);
            go = VirtualAlloc(page, 4096, MEM_COMMIT, PAGE_READWRITE) != nullptr;
            Out("  page committed and write let through: %d\r\n", go);
            LONG k = go ? InterlockedIncrement(&g_np) - 1 : 8;
            if (k < 8) g_pages[k] = page;
        }
    }
    CONTEXT x = *e->ContextRecord;
    Out("  rax=%llx rbx=%llx rcx=%llx rdx=%llx rsi=%llx rdi=%llx rbp=%llx r8=%llx r9=%llx r10=%llx r11=%llx r12=%llx r13=%llx r14=%llx r15=%llx\r\n",
        x.Rax, x.Rbx, x.Rcx, x.Rdx, x.Rsi, x.Rdi, x.Rbp, x.R8, x.R9, x.R10, x.R11, x.R12, x.R13, x.R14, x.R15);
    for (int i = 0; i < 30 && x.Rip; i++) {
        Where(x.Rip, s, sizeof s); Out("  #%d %s\r\n", i, s);
        DWORD64 base, est; PVOID hd;
        PRUNTIME_FUNCTION f = RtlLookupFunctionEntry(x.Rip, &base, nullptr);
        if (f) RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, x.Rip, f, &x, &hd, &est, nullptr);
        else { x.Rip = *(DWORD64*)x.Rsp; x.Rsp += 8; }
    }
    return go ? EXCEPTION_CONTINUE_EXECUTION : EXCEPTION_CONTINUE_SEARCH;
}

static SIZE_T g_pad;
static void* (__cdecl* rMalloc)(size_t); static void* (__cdecl* rNew)(size_t);
static LPVOID(WINAPI* rHeap)(HANDLE, DWORD, SIZE_T); static LPVOID(WINAPI* rTask)(SIZE_T);
static volatile LONG g_padded;
static void Note(const char* fn, SIZE_T n, void* ret)
{
    InterlockedIncrement(&g_padded);
    if (n == 100 || n == 124) { char s[300]; Where((DWORD64)ret, s, sizeof s); Out("  %s(%llu) from %s\r\n", fn, n, s); }
}
#include <intrin.h>
static void* __cdecl pMalloc(size_t n) { Note("malloc", n, _ReturnAddress()); return rMalloc(n + g_pad); }
static void* __cdecl pNew(size_t n) { Note("new", n, _ReturnAddress()); return rNew(n + g_pad); }
static LPVOID WINAPI pHeap(HANDLE h, DWORD f, SIZE_T n) { Note("HeapAlloc", n, _ReturnAddress()); return rHeap(h, f, n + g_pad); }
static LPVOID WINAPI pTask(SIZE_T n) { Note("CoTaskMemAlloc", n, _ReturnAddress()); return rTask(n + g_pad); }

static LPVOID(WINAPI* oTask)(SIZE_T); static SIZE_T g_padCom;
static LPVOID WINAPI hTask(SIZE_T n)
{
    if (n < 88 || n > 167) return oTask(n);
    void* r = oTask(n + g_padCom);
    if (n == 100 || n == 124) { char s[300]; Where((DWORD64)_ReturnAddress(), s, sizeof s); Out("  COM alloc %llu from %s -> %p\r\n", n, s, r); }
    return r;
}

static int PadImports(HMODULE m)
{
    int done = 0;
    BYTE* b = (BYTE*)m;
    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(b + ((IMAGE_DOS_HEADER*)b)->e_lfanew);
    auto* d = (IMAGE_IMPORT_DESCRIPTOR*)(b + nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT].VirtualAddress);
    struct { const char* name; void* mine; void** real; } t[] = {
        {"malloc", (void*)pMalloc, (void**)&rMalloc}, {"??2@YAPEAX_K@Z", (void*)pNew, (void**)&rNew},
        {"HeapAlloc", (void*)pHeap, (void**)&rHeap}, {"CoTaskMemAlloc", (void*)pTask, (void**)&rTask}};
    for (; d->Name; d++) {
        auto* names = (IMAGE_THUNK_DATA*)(b + d->OriginalFirstThunk); auto* iat = (IMAGE_THUNK_DATA*)(b + d->FirstThunk);
        for (; names->u1.AddressOfData; names++, iat++) {
            if (IMAGE_SNAP_BY_ORDINAL(names->u1.Ordinal)) continue;
            const char* n = ((IMAGE_IMPORT_BY_NAME*)(b + names->u1.AddressOfData))->Name;
            for (auto& x : t) if (!strcmp(n, x.name)) {
                DWORD old; VirtualProtect(&iat->u1.Function, 8, PAGE_READWRITE, &old);
                *x.real = (void*)iat->u1.Function; iat->u1.Function = (ULONGLONG)x.mine;
                VirtualProtect(&iat->u1.Function, 8, old, &old); done++;
            }
        }
    }
    return done;
}

static HMODULE WINAPI hLoad(LPCWSTR path, HANDLE file, DWORD flags)
{
    const wchar_t* n = path ? wcsrchr(path, L'\\') : nullptr;
    n = n ? n + 1 : path;
    wchar_t alt[MAX_PATH];
    if (n && g_dir[0] && !(flags & (LOAD_LIBRARY_AS_DATAFILE | LOAD_LIBRARY_AS_IMAGE_RESOURCE | 0x40)) &&
        swprintf_s(alt, L"%s\\%s", g_dir, n) > 0 && GetFileAttributesW(alt) != INVALID_FILE_ATTRIBUTES) {
        if (!g_pageHeap && !g_nw && !_wcsicmp(n, L"wmvdecod.dll")) Snapshot();
        HMODULE m = oLoad(alt, file, LOAD_WITH_ALTERED_SEARCH_PATH);
        if (m) {
            wchar_t got[MAX_PATH] = L"?"; GetModuleFileNameW(m, got, MAX_PATH);
            IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)((BYTE*)m + ((IMAGE_DOS_HEADER*)m)->e_lfanew);
            Out("SWAP %ls -> %ls at %p, timestamp %08lx\r\n", path, got, m, nt->FileHeader.TimeDateStamp);
            wchar_t pd[8] = L"";
            if (!_wcsicmp(n, L"wmvdecod.dll") && !rMalloc && GetEnvironmentVariableW(L"DLLSWAP_PAD", pd, 8)) {
                g_pad = _wtoi(pd); Out("PAD %llu bytes, %d imports redirected\r\n", g_pad, PadImports(m));
            }
            return m;
        }
        Out("SWAP FAILED %ls: %lu\r\n", alt, GetLastError());
    }
    return oLoad(path, file, flags);
}

BOOL WINAPI DllMain(HINSTANCE, DWORD why, LPVOID)
{
    if (why == DLL_PROCESS_ATTACH) {
        GetEnvironmentVariableW(L"DLLSWAP_DIR", g_dir, MAX_PATH);
        if (!GetEnvironmentVariableW(L"DLLSWAP_LOG", g_log, MAX_PATH)) return TRUE;
        AddVectoredExceptionHandler(1, Veh);
        // Full page heap puts a block's end, rounded up to 16, at a page boundary.
        BYTE* p = (BYTE*)HeapAlloc(GetProcessHeap(), 0, 93); BYTE* q = (BYTE*)HeapAlloc(GetProcessHeap(), 0, 93);
        MEMORY_BASIC_INFORMATION mi = {}; VirtualQuery(p + 96, &mi, sizeof mi);
        g_pageHeap = !(((SIZE_T)p + 96) & 0xFFF) && !(((SIZE_T)q + 96) & 0xFFF);
        wchar_t lg[4] = L""; g_letGo = GetEnvironmentVariableW(L"DLLSWAP_LETGO", lg, 4) && lg[0] == L'1';
        CloseHandle(CreateThread(nullptr, 0, Poll, nullptr, 0, nullptr));
        Out("page heap %s (93-byte blocks at %p, %p; page after: protect %lx state %lx)\r\n",
            g_pageHeap ? "ACTIVE" : "off", p, q, mi.Protect, mi.State);
        HeapFree(GetProcessHeap(), 0, p); HeapFree(GetProcessHeap(), 0, q);
        void* t = (void*)GetProcAddress(GetModuleHandleW(L"kernelbase.dll"), "LoadLibraryExW");
        wchar_t pc[8] = L"";
        bool ok = MH_Initialize() == MH_OK;
        if (GetEnvironmentVariableW(L"DLLSWAP_PADCOM", pc, 8)) {
            g_padCom = _wtoi(pc);
            HMODULE com = LoadLibraryW(L"combase.dll"); if (!com) com = LoadLibraryW(L"ole32.dll");
            void* c = (void*)GetProcAddress(com, "CoTaskMemAlloc");
            Out("PADCOM %llu: hook %d\r\n", g_padCom, MH_CreateHook(c, (LPVOID)hTask, (LPVOID*)&oTask) == MH_OK && MH_EnableHook(c) == MH_OK);
        }
        ok = ok && MH_CreateHook(t, (LPVOID)hLoad, (LPVOID*)&oLoad) == MH_OK && MH_EnableHook(t) == MH_OK;
        Out("LoadLibraryExW hook %s, dir %ls\r\n", ok ? "ok" : "FAILED", g_dir);
    } else if (why == DLL_PROCESS_DETACH) Out("detach, %ld faults logged, %ld watched blocks changed, %ld allocations seen by PAD\r\n", g_faults, g_changed, g_padded);
    return TRUE;
}
