/* Stage 3 Win64 DenuvoCompat comprehensive verification probe.
 * Compile: x86_64-w64-mingw32-gcc -O2 -o denuvo_compat_probe.exe denuvo_compat_probe.c -lntdll -lwinhttp -ladvapi32
 * Contains a legitimate synthetic .denuvo section marker for PE64 inspector testing
 * and performs zero patching or bypass logic. */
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

__attribute__((section(".denuvo"), used))
static const unsigned char g_denuvo_probe_marker[4096] = "MACHBOX_DENUVO_COMPAT_PROBE_SECTION";

typedef NTSTATUS (NTAPI *fn_NtQueryInformationProcess)(HANDLE, PROCESSINFOCLASS, PVOID, ULONG, PULONG);
typedef NTSTATUS (NTAPI *fn_NtSetInformationThread)(HANDLE, THREADINFOCLASS, PVOID, ULONG);
typedef NTSTATUS (NTAPI *fn_NtQueryInformationThread)(HANDLE, THREADINFOCLASS, PVOID, ULONG, PULONG);

static volatile LONG g_guard_hit = 0;

static LONG CALLBACK veh_guard_handler(PEXCEPTION_POINTERS ep) {
    if (ep && ep->ExceptionRecord && ep->ExceptionRecord->ExceptionCode == EXCEPTION_GUARD_PAGE) {
        InterlockedExchange(&g_guard_hit, 1);
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    return EXCEPTION_CONTINUE_SEARCH;
}

static unsigned long long safe_xgetbv0(void) {
    unsigned int eax = 0, edx = 0;
    __asm__ volatile (".byte 0x0f, 0x01, 0xd0" : "=a"(eax), "=d"(edx) : "c"(0));
    return ((unsigned long long)edx << 32) | eax;
}

static void read_machine_guid(char *out, size_t cap) {
    HKEY hk = NULL;
    DWORD sz = (DWORD)cap;
    out[0] = '\0';
    if (RegOpenKeyExA(HKEY_LOCAL_MACHINE, "SOFTWARE\\Microsoft\\Cryptography", 0, KEY_READ, &hk) == ERROR_SUCCESS) {
        RegQueryValueExA(hk, "MachineGuid", NULL, NULL, (LPBYTE)out, &sz);
        RegCloseKey(hk);
    }
}

int main(void) {
    HMODULE ntdll = GetModuleHandleA("ntdll.dll");
    fn_NtQueryInformationProcess pNtQIP = ntdll ? (fn_NtQueryInformationProcess)GetProcAddress(ntdll, "NtQueryInformationProcess") : NULL;
    fn_NtSetInformationThread pNtSIT = ntdll ? (fn_NtSetInformationThread)GetProcAddress(ntdll, "NtSetInformationThread") : NULL;
    fn_NtQueryInformationThread pNtQIT = ntdll ? (fn_NtQueryInformationThread)GetProcAddress(ntdll, "NtQueryInformationThread") : NULL;

    /* 1. Anti-debug stealth checks */
    int is_dbg = IsDebuggerPresent() ? 1 : 0;
    PROCESS_BASIC_INFORMATION pbi;
    memset(&pbi, 0, sizeof(pbi));
    NTSTATUS st_pbi = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessBasicInformation, &pbi, sizeof(pbi), NULL) : -1;
    int peb_being_dbg = (st_pbi == 0 && pbi.PebBaseAddress) ? (int)((unsigned char *)pbi.PebBaseAddress)[2] : -1;
    DWORD_PTR dbg_port = 0xDEAD;
    NTSTATUS st_port = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessDebugPort, &dbg_port, sizeof(dbg_port), NULL) : -1;
    DWORD dbg_flags = 0;
    NTSTATUS st_flags = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessDebugFlags, &dbg_flags, sizeof(dbg_flags), NULL) : -1;
    HANDLE dbg_obj = (HANDLE)0xDEAD;
    NTSTATUS st_obj = pNtQIP ? pNtQIP(GetCurrentProcess(), ProcessDebugObjectHandle, &dbg_obj, sizeof(dbg_obj), NULL) : -1;
    NTSTATUS st_hide = pNtSIT ? pNtSIT(GetCurrentThread(), ThreadHideFromDebugger, NULL, 0) : -1;
    ULONG dummy_hide = 1;
    NTSTATUS st_hide_bad_len = pNtSIT ? pNtSIT(GetCurrentThread(), ThreadHideFromDebugger, &dummy_hide, sizeof(dummy_hide)) : -1;
    BOOLEAN hidden_val = 0;
    NTSTATUS st_qhide = pNtQIT ? pNtQIT(GetCurrentThread(), ThreadHideFromDebugger, &hidden_val, sizeof(hidden_val), NULL) : -1;

    /* 1b. Synthetic Denuvo token file for DenuvoTokenVault backup verification */
    int probe_token_written = 0;
    CreateDirectoryA("C:\\ProgramData\\MachBoxDenuvoProbe", NULL);
    {
        FILE *tf = fopen("C:\\ProgramData\\MachBoxDenuvoProbe\\token.bin", "wb");
        if (tf) {
            const char tok[] = "MACHBOX_DENUVO_PROBE_TOKEN_V1";
            fwrite(tok, 1, sizeof(tok) - 1, tf);
            fclose(tf);
            probe_token_written = 1;
        }
    }

    /* 2. SEH/VEH PAGE_GUARD & CONTEXT_DEBUG_REGISTERS */
    PVOID veh = AddVectoredExceptionHandler(1, veh_guard_handler);
    volatile int *guard_page = (volatile int *)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE | PAGE_GUARD);
    int guard_ok = 0;
    if (guard_page) {
        int val = *guard_page;
        (void)val;
        guard_ok = (g_guard_hit == 1);
        VirtualFree((LPVOID)guard_page, 0, MEM_RELEASE);
    }
    if (veh) RemoveVectoredExceptionHandler(veh);

    CONTEXT ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    BOOL dr_get1 = GetThreadContext(GetCurrentThread(), &ctx);
    ctx.Dr0 = 0x12345678ULL;
    ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    BOOL dr_set = SetThreadContext(GetCurrentThread(), &ctx);
    CONTEXT ctx2;
    memset(&ctx2, 0, sizeof(ctx2));
    ctx2.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    BOOL dr_get2 = GetThreadContext(GetCurrentThread(), &ctx2);

    /* 3. FEX runtime RWX self-modifying code (SMC) */
    unsigned char *code = (unsigned char *)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    uint32_t smc_v1 = 0, smc_v2 = 0;
    if (code) {
        unsigned char stub1[] = { 0xB8, 0x44, 0x33, 0x22, 0x11, 0xC3 }; /* mov eax, 0x11223344; ret */
        unsigned char stub2[] = { 0xB8, 0x88, 0x77, 0x66, 0x55, 0xC3 }; /* mov eax, 0x55667788; ret */
        memcpy(code, stub1, sizeof(stub1));
        FlushInstructionCache(GetCurrentProcess(), code, 16);
        typedef uint32_t (*jit_fn)(void);
        smc_v1 = ((jit_fn)code)();
        memcpy(code, stub2, sizeof(stub2));
        FlushInstructionCache(GetCurrentProcess(), code, 16);
        smc_v2 = ((jit_fn)code)();
        VirtualFree(code, 0, MEM_RELEASE);
    }

    /* 4. CPUID & XGETBV consistency */
    int regs[4] = {0, 0, 0, 0};
    __cpuid(regs, 1);
    int has_osxsave = (regs[2] & (1 << 27)) != 0;
    unsigned long long xcr0 = has_osxsave ? safe_xgetbv0() : 0ULL;

    /* 5. Constant hardware fingerprint */
    char mguid[128] = {0};
    char comp[128] = {0};
    DWORD comp_sz = sizeof(comp);
    DWORD vol_serial = 0;
    read_machine_guid(mguid, sizeof(mguid));
    GetComputerNameA(comp, &comp_sz);
    GetVolumeInformationA("C:\\", NULL, 0, &vol_serial, NULL, NULL, NULL, 0);

    /* 6. WinHTTP symbol link sanity + optional Steam EncryptedAppTicket probe */
    int has_winhttp = (GetProcAddress(GetModuleHandleA("winhttp.dll") ? GetModuleHandleA("winhttp.dll") : LoadLibraryA("winhttp.dll"), "WinHttpSendRequest") != NULL);
    int ticket_ok = 0;
    uint32_t ticket_len = 0;
    HMODULE steam_dll = LoadLibraryA("steamclient64.dll");
    if (steam_dll) {
        typedef uint64_t (*req_fn)(void *, const void *, int);
        typedef int (*get_fn)(void *, void *, int, uint32_t *);
        req_fn fnReq = (req_fn)GetProcAddress(steam_dll, "mb_user_RequestEncryptedAppTicket");
        get_fn fnGet = (get_fn)GetProcAddress(steam_dll, "mb_user_GetEncryptedAppTicket");
        if (fnReq && fnGet) {
            const char ud[16] = "MACHBOX_DENUVO16";
            fnReq(NULL, ud, 16);
            unsigned char buf[4096];
            ticket_ok = fnGet(NULL, buf, sizeof(buf), &ticket_len);
        }
    }

    const char *out_path = getenv("MACHBOX_PROBE_OUT");
    if (!out_path || !out_path[0]) out_path = "C:\\users\\mobile\\Documents\\denuvo_probe_result.json";
    FILE *f = fopen(out_path, "wb");
    if (f) {
        fprintf(f,
            "{\n"
            "  \"is_debugger_present\": %d,\n"
            "  \"peb_being_debugged\": %d,\n"
            "  \"dbg_port\": %llu,\n"
            "  \"dbg_port_status\": \"0x%08lX\",\n"
            "  \"dbg_flags\": %lu,\n"
            "  \"dbg_obj_status\": \"0x%08lX\",\n"
            "  \"thread_hide_set_status\": \"0x%08lX\",\n"
            "  \"thread_hide_bad_len_status\": \"0x%08lX\",\n"
            "  \"thread_hide_query_val\": %d,\n"
            "  \"thread_hide_query_status\": \"0x%08lX\",\n"
            "  \"probe_token_written\": %d,\n"
            "  \"page_guard_ok\": %d,\n"
            "  \"dr_get1\": %d,\n"
            "  \"dr_set\": %d,\n"
            "  \"dr_get2\": %d,\n"
            "  \"dr0_readback\": \"0x%llX\",\n"
            "  \"smc_v1\": \"0x%08X\",\n"
            "  \"smc_v2\": \"0x%08X\",\n"
            "  \"smc_ok\": %d,\n"
            "  \"cpuid_leaf1_ecx\": \"0x%08X\",\n"
            "  \"has_osxsave\": %d,\n"
            "  \"xcr0\": \"0x%llX\",\n"
            "  \"machine_guid\": \"%s\",\n"
            "  \"computer_name\": \"%s\",\n"
            "  \"volume_serial\": \"%08lX\",\n"
            "  \"has_winhttp\": %d,\n"
            "  \"ticket_ok\": %d,\n"
            "  \"ticket_len\": %u,\n"
            "  \"marker_len\": %zu\n"
            "}\n",
            is_dbg, peb_being_dbg,
            (unsigned long long)dbg_port, (unsigned long)st_port,
            (unsigned long)dbg_flags,
            (unsigned long)st_obj,
            (unsigned long)st_hide,
            (unsigned long)st_hide_bad_len,
            (int)hidden_val, (unsigned long)st_qhide,
            probe_token_written,
            guard_ok,
            dr_get1 ? 1 : 0, dr_set ? 1 : 0, dr_get2 ? 1 : 0,
            (unsigned long long)ctx2.Dr0,
            smc_v1, smc_v2, (smc_v1 == 0x11223344u && smc_v2 == 0x55667788u) ? 1 : 0,
            (unsigned int)regs[2], has_osxsave, xcr0,
            mguid, comp, (unsigned long)vol_serial,
            has_winhttp, ticket_ok, (unsigned)ticket_len,
            strlen((const char *)g_denuvo_probe_marker)
        );
        fclose(f);
    }
    return 0;
}
