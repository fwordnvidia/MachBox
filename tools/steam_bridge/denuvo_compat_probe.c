/* Stage 2 Win64 DenuvoCompat comprehensive hardware verification probe.
 * Compile:
 *   x86_64-w64-mingw32-gcc -O2 -o build/steam_bridge/denuvo_compat_probe.exe \
 *     tools/steam_bridge/denuvo_compat_probe.c -lntdll -lwinhttp -ladvapi32 -luser32 -lgdi32
 * Contains a legitimate synthetic .denuvo section marker and >=164 MiB .bss pad so
 * PE64 SizeOfImage triggers dynamic MADEIRA_EXE_WINDOW_MB sizing without bloating disk size.
 * Also supports `--hold-window <secs>` for Journey E real Win64 window + 30 FPS redraw testing. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winternl.h>
#include <winhttp.h>
#include <intrin.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ProcessDebugFlags
#define ProcessDebugFlags ((PROCESSINFOCLASS)31)
#endif
#ifndef ProcessDebugObjectHandle
#define ProcessDebugObjectHandle ((PROCESSINFOCLASS)30)
#endif
#ifndef ThreadHideFromDebugger
#define ThreadHideFromDebugger ((THREADINFOCLASS)0x11)
#endif
#ifndef STATUS_INFO_LENGTH_MISMATCH
#define STATUS_INFO_LENGTH_MISMATCH ((NTSTATUS)0xC0000004L)
#endif
#ifndef STATUS_PORT_NOT_SET
#define STATUS_PORT_NOT_SET ((NTSTATUS)0xC0000353L)
#endif

__attribute__((section(".denuvo"), used))
static const unsigned char g_denuvo_probe_marker[4096] = "MACHBOX_DENUVO_COMPAT_PROBE_SECTION";

/* Force PE64 SizeOfImage >= 164 MiB while staying in .bss (near-zero disk footprint). */
__attribute__((used))
unsigned char g_denuvo_bss_pad[164u * 1024u * 1024u];

typedef NTSTATUS (NTAPI *fn_NtQueryInformationProcess)(HANDLE, PROCESSINFOCLASS, PVOID, ULONG, PULONG);
typedef NTSTATUS (NTAPI *fn_NtSetInformationThread)(HANDLE, THREADINFOCLASS, PVOID, ULONG);
typedef NTSTATUS (NTAPI *fn_NtQueryInformationThread)(HANDLE, THREADINFOCLASS, PVOID, ULONG, PULONG);

typedef struct {
    int32_t m_hSteamUser;
    int32_t m_iCallback;
    uint8_t *m_pubParam;
    int32_t m_cubParam;
} ProbeCallbackMsg;

static volatile LONG g_guard_hit = 0;

static LONG CALLBACK veh_guard_handler(PEXCEPTION_POINTERS ep) {
    if (ep && ep->ExceptionRecord && ep->ExceptionRecord->ExceptionCode == EXCEPTION_GUARD_PAGE) {
        InterlockedIncrement(&g_guard_hit);
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    return EXCEPTION_CONTINUE_SEARCH;
}

static unsigned long long safe_xgetbv0(void) {
    unsigned int eax = 0, edx = 0;
    __asm__ volatile (".byte 0x0f, 0x01, 0xd0" : "=a"(eax), "=d"(edx) : "c"(0));
    return ((unsigned long long)edx << 32) | eax;
}

static void read_reg_str(const char *subkey, const char *value_name, char *out, size_t cap) {
    HKEY hk = NULL;
    DWORD sz = (DWORD)cap;
    out[0] = '\0';
    if (RegOpenKeyExA(HKEY_LOCAL_MACHINE, subkey, 0, KEY_READ, &hk) == ERROR_SUCCESS) {
        RegQueryValueExA(hk, value_name, NULL, NULL, (LPBYTE)out, &sz);
        RegCloseKey(hk);
    }
}

static LRESULT CALLBACK hold_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            RECT rc;
            GetClientRect(hwnd, &rc);
            HBRUSH br = CreateSolidBrush(RGB(18, 28, 38));
            FillRect(hdc, &rc, br);
            DeleteObject(br);
            SetBkMode(hdc, TRANSPARENT);
            SetTextColor(hdc, RGB(120, 240, 220));
            const char *txt = "MachBox x86 Madeira Live Window (30 FPS Probe)";
            DrawTextA(hdc, txt, -1, &rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_TIMER:
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static void run_hold_window(int hold_sec) {
    WNDCLASSA wc;
    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = hold_wnd_proc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "MachBoxDenuvoProbeWnd";
    RegisterClassA(&wc);

    HWND hwnd = CreateWindowExA(
        0, wc.lpszClassName, "MachBox x86 Probe",
        WS_OVERLAPPEDWINDOW | WS_VISIBLE,
        CW_USEDEFAULT, CW_USEDEFAULT, 1280, 720,
        NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) {
        Sleep((DWORD)hold_sec * 1000u);
        return;
    }
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
    /* 33ms ~= 30 FPS cadence */
    SetTimer(hwnd, 1, 33, NULL);
    ULONGLONG end_tick = GetTickCount64() + (ULONGLONG)hold_sec * 1000ULL;
    MSG msg;
    while (GetTickCount64() < end_tick) {
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) return;
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        Sleep(10);
    }
    KillTimer(hwnd, 1);
    DestroyWindow(hwnd);
}

static void write_json_report(const char *path, const char *json) {
    if (!path || !path[0]) return;
    FILE *f = fopen(path, "wb");
    if (f) {
        fwrite(json, 1, strlen(json), f);
        fflush(f);
        fclose(f);
    }
}

int main(int argc, char **argv) {
    int hold_sec = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--hold-window") == 0 && i + 1 < argc) {
            hold_sec = atoi(argv[++i]);
        }
    }
    if (hold_sec <= 0) {
        const char *hold_env = getenv("MACHBOX_PROBE_HOLD_SECS");
        if (hold_env && hold_env[0]) hold_sec = atoi(hold_env);
    }

    /* Reference large .bss pad so linker preserves PE64 SizeOfImage >= 164 MiB. */
    g_denuvo_bss_pad[0] = (unsigned char)(argc & 0xFF);
    volatile unsigned char bss_touch = g_denuvo_bss_pad[sizeof(g_denuvo_bss_pad) - 1];
    (void)bss_touch;

    HMODULE ntdll = GetModuleHandleA("ntdll.dll");
    fn_NtQueryInformationProcess pNtQIP = ntdll ? (fn_NtQueryInformationProcess)GetProcAddress(ntdll, "NtQueryInformationProcess") : NULL;
    fn_NtSetInformationThread pNtSIT = ntdll ? (fn_NtSetInformationThread)GetProcAddress(ntdll, "NtSetInformationThread") : NULL;
    fn_NtQueryInformationThread pNtQIT = ntdll ? (fn_NtQueryInformationThread)GetProcAddress(ntdll, "NtQueryInformationThread") : NULL;

    /* 1. Anti-debug stealth checks */
    int is_dbg = IsDebuggerPresent() ? 1 : 0;
    PROCESS_BASIC_INFORMATION pbi;
    memset(&pbi, 0, sizeof(pbi));
    NTSTATUS st_pbi = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessBasicInformation, &pbi, sizeof(pbi), NULL) : -1;
    int peb_being_dbg = -1;
    DWORD peb_nt_global_flag = 0xFFFFFFFFu;
    if (st_pbi == 0 && pbi.PebBaseAddress) {
        unsigned char *peb_bytes = (unsigned char *)pbi.PebBaseAddress;
        peb_being_dbg = (int)peb_bytes[2];
        peb_nt_global_flag = *(DWORD *)(peb_bytes + 0xBC);
    }
    int kd_dbg_enabled = (int)(*(volatile unsigned char *)(uintptr_t)0x7FFE02D4ULL);

    DWORD_PTR dbg_port = 0xDEAD;
    NTSTATUS st_port = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessDebugPort, &dbg_port, sizeof(dbg_port), NULL) : -1;
    DWORD dbg_flags = 0;
    NTSTATUS st_flags = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessDebugFlags, &dbg_flags, sizeof(dbg_flags), NULL) : -1;
    HANDLE dbg_obj = (HANDLE)0xDEAD;
    NTSTATUS st_obj = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessDebugObjectHandle, &dbg_obj, sizeof(dbg_obj), NULL) : -1;

    ULONG dummy_hide = 1;
    NTSTATUS st_hide_bad_len = pNtSIT ? pNtSIT(GetCurrentThread(), ThreadHideFromDebugger, &dummy_hide, sizeof(dummy_hide)) : -1;
    NTSTATUS st_hide = pNtSIT ? pNtSIT(GetCurrentThread(), ThreadHideFromDebugger, NULL, 0) : -1;
    BOOLEAN hidden_val = 0;
    NTSTATUS st_qhide = pNtQIT ? pNtQIT(GetCurrentThread(), ThreadHideFromDebugger, &hidden_val, sizeof(hidden_val), NULL) : -1;

    /* 2. SEH/VEH PAGE_GUARD (1st + 2nd read) & CONTEXT_DEBUG_REGISTERS (Dr0..Dr3, Dr7) */
    PVOID veh = AddVectoredExceptionHandler(1, veh_guard_handler);
    volatile int *guard_page = (volatile int *)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE | PAGE_GUARD);
    int guard_ok = 0;
    int guard_second_ok = 0;
    if (guard_page) {
        int val1 = *guard_page;
        (void)val1;
        guard_ok = (g_guard_hit == 1);
        int val2 = *guard_page;
        (void)val2;
        guard_second_ok = (g_guard_hit == 1);
        VirtualFree((LPVOID)guard_page, 0, MEM_RELEASE);
    }
    if (veh) RemoveVectoredExceptionHandler(veh);

    CONTEXT ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    BOOL dr_get1 = GetThreadContext(GetCurrentThread(), &ctx);
    ctx.Dr0 = 0x12345678ULL;
    ctx.Dr1 = 0x23456789ULL;
    ctx.Dr2 = 0x3456789AULL;
    ctx.Dr3 = 0x456789ABULL;
    ctx.Dr7 = 0x00000455ULL;
    ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    BOOL dr_set = SetThreadContext(GetCurrentThread(), &ctx);
    CONTEXT ctx2;
    memset(&ctx2, 0, sizeof(ctx2));
    ctx2.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    BOOL dr_get2 = GetThreadContext(GetCurrentThread(), &ctx2);
    int dr_all_match = (dr_get1 && dr_set && dr_get2 &&
                        ctx2.Dr0 == 0x12345678ULL &&
                        ctx2.Dr1 == 0x23456789ULL &&
                        ctx2.Dr2 == 0x3456789AULL &&
                        ctx2.Dr3 == 0x456789ABULL &&
                        (ctx2.Dr7 & 0xFFFFULL) == 0x0455ULL) ? 1 : 0;

    /* 3. FEX runtime RWX self-modifying code (SMC) — STRICTLY NO FlushInstructionCache! */
    unsigned char *code = (unsigned char *)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    uint32_t smc_v1 = 0, smc_v2 = 0;
    if (code) {
        unsigned char stub1[] = { 0xB8, 0x44, 0x33, 0x22, 0x11, 0xC3 }; /* mov eax, 0x11223344; ret */
        memcpy(code, stub1, sizeof(stub1));
        typedef uint32_t (*jit_fn)(void);
        smc_v1 = ((jit_fn)code)();
        /* Overwrite immediate bytes in place WITHOUT calling FlushInstructionCache! */
        code[1] = 0x88;
        code[2] = 0x77;
        code[3] = 0x66;
        code[4] = 0x55;
        smc_v2 = ((jit_fn)code)();
        VirtualFree(code, 0, MEM_RELEASE);
    }

    /* 4. CPUID & XGETBV(0) consistency */
    int regs1[4] = {0, 0, 0, 0};
    int regs7[4] = {0, 0, 0, 0};
    __cpuid(regs1, 1);
    __cpuidex(regs7, 7, 0);
    int has_sse42 = (regs1[2] & (1 << 20)) != 0;
    int has_aes = (regs1[2] & (1 << 25)) != 0;
    int has_pclmul = (regs1[2] & (1 << 1)) != 0;
    int has_avx = (regs1[2] & (1 << 28)) != 0;
    int has_osxsave = (regs1[2] & (1 << 27)) != 0;
    int has_bmi1 = (regs7[1] & (1 << 3)) != 0;
    int has_bmi2 = (regs7[1] & (1 << 8)) != 0;
    unsigned long long xcr0 = has_osxsave ? safe_xgetbv0() : 0ULL;
    int cpuid_xgetbv_ok = (!has_osxsave || ((xcr0 & 0x3ULL) == 0x3ULL)) ? 1 : 0;
    int avx_vaddps_ok = 0;
    if (has_avx && ((xcr0 & 0x6ULL) == 0x6ULL)) {
        float __attribute__((aligned(32))) a[8] = {1,2,3,4,5,6,7,8};
        float __attribute__((aligned(32))) b[8] = {10,20,30,40,50,60,70,80};
        float __attribute__((aligned(32))) c[8] = {0};
        __asm__ volatile (
            ".byte 0xc5, 0xfc, 0x28, 0x00\n\t" /* vmovaps ymm0, [rax] */
            ".byte 0xc5, 0xfc, 0x58, 0x03\n\t" /* vaddps  ymm0, ymm0, [rbx] */
            ".byte 0xc5, 0xfc, 0x29, 0x01\n\t" /* vmovaps [rcx], ymm0 */
            ".byte 0xc5, 0xf8, 0x77\n\t"       /* vzeroupper */
            : : "a"(a), "b"(b), "c"(c) : "memory", "ymm0"
        );
        avx_vaddps_ok = 1;
        for (int k = 0; k < 8; k++) {
            if (c[k] != a[k] + b[k]) { avx_vaddps_ok = 0; break; }
        }
    }

    /* 5. Constant hardware fingerprint & DenuvoTokenVault backup/restore check */
    char mguid[128] = {0};
    char prod_id[128] = {0};
    char comp[128] = {0};
    DWORD comp_sz = sizeof(comp);
    DWORD vol_serial = 0;
    read_reg_str("SOFTWARE\\Microsoft\\Cryptography", "MachineGuid", mguid, sizeof(mguid));
    read_reg_str("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", "ProductId", prod_id, sizeof(prod_id));
    GetComputerNameA(comp, &comp_sz);
    GetVolumeInformationA("C:\\", NULL, 0, &vol_serial, NULL, NULL, NULL, 0);

    const char *tok_dir = "C:\\ProgramData\\DenuvoTest";
    const char *tok_path = "C:\\ProgramData\\DenuvoTest\\token.bin";
    const char expected_tok[] = "MACHBOX_DENUVO_PROBE_TOKEN_V2_OFFLINE";
    int token_preexisted = 0;
    int token_content_ok = 0;
    int token_written = 0;
    {
        FILE *tf = fopen(tok_path, "rb");
        if (tf) {
            char tbuf[128] = {0};
            size_t tn = fread(tbuf, 1, sizeof(tbuf) - 1, tf);
            fclose(tf);
            if (tn > 0) {
                token_preexisted = 1;
                if (tn == strlen(expected_tok) && memcmp(tbuf, expected_tok, tn) == 0) {
                    token_content_ok = 1;
                }
            }
        }
    }
    if (!token_preexisted) {
        CreateDirectoryA(tok_dir, NULL);
        FILE *tf = fopen(tok_path, "wb");
        if (tf) {
            fwrite(expected_tok, 1, strlen(expected_tok), tf);
            fflush(tf);
            fclose(tf);
            token_written = 1;
        }
    }

    /* 6. WinHTTP link sanity + cross-dylib Steam EncryptedAppTicket round-trip */
    int has_winhttp = (GetProcAddress(GetModuleHandleA("winhttp.dll") ? GetModuleHandleA("winhttp.dll") : LoadLibraryA("winhttp.dll"), "WinHttpSendRequest") != NULL);
    int ticket_ok = 0;
    int ticket_eresult = -1;
    int ticket_cb_seen = 0;
    int ticket_userdata_echo_ok = 0;
    uint32_t ticket_len = 0;
    ULONGLONG ticket_elapsed_ms = 0;
    const char ud[16] = "MACHBOX_DENUVO16";
    HMODULE steam_dll = LoadLibraryA("steamclient64.dll");
    if (!steam_dll) {
        steam_dll = LoadLibraryA("C:\\Program Files (x86)\\Steam\\steamclient64.dll");
    }
    if (steam_dll) {
        typedef uint64_t (*req_fn)(void *, const void *, int);
        typedef int (*get_fn)(void *, void *, int, uint32_t *);
        typedef int (*bget_cb_fn)(uint32_t, void *);
        typedef int (*get_api_fn)(uint32_t, uint64_t, void *, int, int, uint8_t *);
        req_fn fnReq = (req_fn)GetProcAddress(steam_dll, "mb_user_RequestEncryptedAppTicket");
        get_fn fnGet = (get_fn)GetProcAddress(steam_dll, "mb_user_GetEncryptedAppTicket");
        bget_cb_fn fnBGetCb = (bget_cb_fn)GetProcAddress(steam_dll, "Steam_BGetCallback");
        get_api_fn fnGetApi = (get_api_fn)GetProcAddress(steam_dll, "Steam_GetAPICallResult");
        if (fnReq && fnGet) {
            ULONGLONG t0 = GetTickCount64();
            uint64_t call_id = fnReq(NULL, ud, 16);
            ticket_elapsed_ms = GetTickCount64() - t0;
            if (fnBGetCb) {
                ProbeCallbackMsg msg;
                memset(&msg, 0, sizeof(msg));
                if (fnBGetCb(1, &msg) && msg.m_pubParam) {
                    if (msg.m_iCallback == 703 && fnGetApi && msg.m_cubParam >= 16) {
                        uint64_t completed_call = 0;
                        int32_t inner_cb = 0;
                        memcpy(&completed_call, msg.m_pubParam, 8);
                        memcpy(&inner_cb, msg.m_pubParam + 8, 4);
                        if (completed_call == call_id && inner_cb == 154) {
                            int32_t er = -1;
                            uint8_t failed = 0;
                            if (fnGetApi(1, completed_call, &er, sizeof(er), 154, &failed) && !failed) {
                                ticket_cb_seen = 1;
                                ticket_eresult = er;
                            }
                        }
                    } else if (msg.m_iCallback == 154 && msg.m_cubParam >= 4) {
                        ticket_cb_seen = 1;
                        memcpy(&ticket_eresult, msg.m_pubParam, 4);
                    }
                }
            }
            if (!ticket_cb_seen && fnGetApi) {
                int32_t er = -1;
                uint8_t failed = 0;
                if (fnGetApi(1, call_id, &er, sizeof(er), 154, &failed) && !failed) {
                    ticket_cb_seen = 1;
                    ticket_eresult = er;
                }
            }
            unsigned char buf[4096];
            ticket_ok = fnGet(NULL, buf, sizeof(buf), &ticket_len);
            if (ticket_ok && ticket_len >= 16) {
                if (memcmp(buf + ticket_len - 16, ud, 16) == 0) {
                    ticket_userdata_echo_ok = 1;
                }
            }
        }
    }

    char json[4096];
    snprintf(json, sizeof(json),
        "{\n"
        "  \"is_debugger_present\": %d,\n"
        "  \"peb_being_debugged\": %d,\n"
        "  \"peb_nt_global_flag\": \"0x%08lX\",\n"
        "  \"kd_debugger_enabled\": %d,\n"
        "  \"dbg_port\": %llu,\n"
        "  \"dbg_port_status\": \"0x%08lX\",\n"
        "  \"dbg_flags\": %lu,\n"
        "  \"dbg_flags_status\": \"0x%08lX\",\n"
        "  \"dbg_obj_status\": \"0x%08lX\",\n"
        "  \"thread_hide_bad_len_status\": \"0x%08lX\",\n"
        "  \"thread_hide_set_status\": \"0x%08lX\",\n"
        "  \"thread_hide_query_val\": %d,\n"
        "  \"thread_hide_query_status\": \"0x%08lX\",\n"
        "  \"page_guard_ok\": %d,\n"
        "  \"page_guard_second_read_ok\": %d,\n"
        "  \"dr_get1\": %d,\n"
        "  \"dr_set\": %d,\n"
        "  \"dr_get2\": %d,\n"
        "  \"dr0_readback\": \"0x%llX\",\n"
        "  \"dr1_readback\": \"0x%llX\",\n"
        "  \"dr2_readback\": \"0x%llX\",\n"
        "  \"dr3_readback\": \"0x%llX\",\n"
        "  \"dr7_readback\": \"0x%llX\",\n"
        "  \"dr_all_match\": %d,\n"
        "  \"smc_v1\": \"0x%08X\",\n"
        "  \"smc_v2\": \"0x%08X\",\n"
        "  \"smc_flush_icache_called\": 0,\n"
        "  \"smc_ok\": %d,\n"
        "  \"cpuid_leaf1_ecx\": \"0x%08X\",\n"
        "  \"has_sse42\": %d,\n"
        "  \"has_aes\": %d,\n"
        "  \"has_pclmulqdq\": %d,\n"
        "  \"has_avx\": %d,\n"
        "  \"has_osxsave\": %d,\n"
        "  \"has_bmi1\": %d,\n"
        "  \"has_bmi2\": %d,\n"
        "  \"xcr0\": \"0x%llX\",\n"
        "  \"cpuid_xgetbv_ok\": %d,\n"
        "  \"avx_vaddps_ok\": %d,\n"
        "  \"machine_guid\": \"%s\",\n"
        "  \"product_id\": \"%s\",\n"
        "  \"computer_name\": \"%s\",\n"
        "  \"volume_serial\": \"%08lX\",\n"
        "  \"token_preexisted_from_vault\": %d,\n"
        "  \"token_content_ok\": %d,\n"
        "  \"token_written\": %d,\n"
        "  \"has_winhttp\": %d,\n"
        "  \"ticket_cb_seen\": %d,\n"
        "  \"ticket_eresult\": %d,\n"
        "  \"ticket_ok\": %d,\n"
        "  \"ticket_len\": %u,\n"
        "  \"ticket_elapsed_ms\": %llu,\n"
        "  \"ticket_userdata_echo_ok\": %d,\n"
        "  \"bss_pad_mb\": 164,\n"
        "  \"marker_len\": %zu\n"
        "}\n",
        is_dbg, peb_being_dbg, (unsigned long)peb_nt_global_flag, kd_dbg_enabled,
        (unsigned long long)dbg_port, (unsigned long)st_port,
        (unsigned long)dbg_flags, (unsigned long)st_flags,
        (unsigned long)st_obj,
        (unsigned long)st_hide_bad_len,
        (unsigned long)st_hide,
        (int)hidden_val, (unsigned long)st_qhide,
        guard_ok, guard_second_ok,
        dr_get1 ? 1 : 0, dr_set ? 1 : 0, dr_get2 ? 1 : 0,
        (unsigned long long)ctx2.Dr0, (unsigned long long)ctx2.Dr1,
        (unsigned long long)ctx2.Dr2, (unsigned long long)ctx2.Dr3,
        (unsigned long long)ctx2.Dr7, dr_all_match,
        smc_v1, smc_v2, (smc_v1 == 0x11223344u && smc_v2 == 0x55667788u) ? 1 : 0,
        (unsigned int)regs1[2],
        has_sse42, has_aes, has_pclmul, has_avx, has_osxsave, has_bmi1, has_bmi2,
        xcr0, cpuid_xgetbv_ok, avx_vaddps_ok,
        mguid, prod_id, comp, (unsigned long)vol_serial,
        token_preexisted, token_content_ok, token_written,
        has_winhttp, ticket_cb_seen, ticket_eresult, ticket_ok,
        (unsigned)ticket_len, (unsigned long long)ticket_elapsed_ms,
        ticket_userdata_echo_ok,
        strlen((const char *)g_denuvo_probe_marker)
    );

    write_json_report(".\\denuvo_probe_result.json", json);
    const char *out_path = getenv("MACHBOX_PROBE_OUT");
    if (out_path && out_path[0]) {
        write_json_report(out_path, json);
    }

    if (hold_sec > 0) {
        run_hold_window(hold_sec);
    }
    return 0;
}
