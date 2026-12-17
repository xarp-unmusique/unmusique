// Unmusique Setup.exe - writes the installer script to %TEMP% and runs it with no console window.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

extern const unsigned char payload[];
extern const unsigned int payload_len;

int WINAPI WinMain(HINSTANCE hInst, HINSTANCE hPrev, LPSTR lpCmd, int nShow) {
    wchar_t exe[MAX_PATH], tmp[MAX_PATH], script[MAX_PATH], cmd[4096];
    DWORD written = 0;
    GetModuleFileNameW(NULL, exe, MAX_PATH);
    GetTempPathW(MAX_PATH, tmp);
    swprintf(script, MAX_PATH, L"%sUnmusiqueSetup-%lu.ps1", tmp, GetTickCount());

    HANDLE h = CreateFileW(script, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE || !WriteFile(h, payload, payload_len, &written, NULL) || written != payload_len) {
        if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
        MessageBoxW(NULL, L"Unmusique Setup couldn't write to your temp folder.", L"Unmusique Setup", MB_ICONERROR);
        return 1;
    }
    CloseHandle(h);

    swprintf(cmd, 4096,
        L"powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"%ls\" -SetupPath \"%ls\"",
        script, exe);
    STARTUPINFOW si; PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si)); si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW; si.wShowWindow = SW_HIDE;
    ZeroMemory(&pi, sizeof(pi));
    if (!CreateProcessW(NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
        MessageBoxW(NULL, L"Unmusique Setup couldn't start Windows PowerShell.", L"Unmusique Setup", MB_ICONERROR);
        return 1;
    }
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    return 0;
}
