// CoreServices UnicodeUtilities (UCKeyTranslate) and LaunchServices helpers on iOS.
// SDL2 Cocoa_UpdateKeymap translates macOS virtual keycodes to SDL_Keycode via UCKeyTranslate;
// without a real US ANSI mapping here, all letter/digit SDL_Keycodes become SDLK_UNKNOWN.
#import <CoreFoundation/CoreFoundation.h>
#include <TargetConditionals.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <sys/sysctl.h>

#define EXPORT __attribute__((visibility("default")))

static uint16_t ShimTranslateMacKeyCode(uint16_t vk, uint32_t modState) {
    int shift = (modState & 0x02u) != 0;
    int caps = (modState & 0x01u) != 0;
    char base = 0;
    switch (vk) {
        case 0:  base = 'a'; break;
        case 1:  base = 's'; break;
        case 2:  base = 'd'; break;
        case 3:  base = 'f'; break;
        case 4:  base = 'h'; break;
        case 5:  base = 'g'; break;
        case 6:  base = 'z'; break;
        case 7:  base = 'x'; break;
        case 8:  base = 'c'; break;
        case 9:  base = 'v'; break;
        case 11: base = 'b'; break;
        case 12: base = 'q'; break;
        case 13: base = 'w'; break;
        case 14: base = 'e'; break;
        case 15: base = 'r'; break;
        case 16: base = 'y'; break;
        case 17: base = 't'; break;
        case 31: base = 'o'; break;
        case 32: base = 'u'; break;
        case 34: base = 'i'; break;
        case 35: base = 'p'; break;
        case 37: base = 'l'; break;
        case 38: base = 'j'; break;
        case 40: base = 'k'; break;
        case 45: base = 'n'; break;
        case 46: base = 'm'; break;
        default: break;
    }
    if (base) {
        return (uint16_t)((shift ^ caps) ? (base - ('a' - 'A')) : base);
    }
    switch (vk) {
        case 18: return (uint16_t)(shift ? '!' : '1');
        case 19: return (uint16_t)(shift ? '@' : '2');
        case 20: return (uint16_t)(shift ? '#' : '3');
        case 21: return (uint16_t)(shift ? '$' : '4');
        case 22: return (uint16_t)(shift ? '^' : '6');
        case 23: return (uint16_t)(shift ? '%' : '5');
        case 24: return (uint16_t)(shift ? '+' : '=');
        case 25: return (uint16_t)(shift ? '(' : '9');
        case 26: return (uint16_t)(shift ? '&' : '7');
        case 27: return (uint16_t)(shift ? '_' : '-');
        case 28: return (uint16_t)(shift ? '*' : '8');
        case 29: return (uint16_t)(shift ? ')' : '0');
        case 30: return (uint16_t)(shift ? '}' : ']');
        case 33: return (uint16_t)(shift ? '{' : '[');
        case 36: return '\r';
        case 39: return (uint16_t)(shift ? '"' : '\'');
        case 41: return (uint16_t)(shift ? ':' : ';');
        case 42: return (uint16_t)(shift ? '|' : '\\');
        case 43: return (uint16_t)(shift ? '<' : ',');
        case 44: return (uint16_t)(shift ? '?' : '/');
        case 47: return (uint16_t)(shift ? '>' : '.');
        case 48: return '\t';
        case 49: return ' ';
        case 50: return (uint16_t)(shift ? '~' : '`');
        case 51: return 0x08;
        case 53: return 0x1b;
        case 65: return '.';
        case 67: return '*';
        case 69: return '+';
        case 75: return '/';
        case 76: return '\r';
        case 78: return '-';
        case 81: return '=';
        case 82: return '0';
        case 83: return '1';
        case 84: return '2';
        case 85: return '3';
        case 86: return '4';
        case 87: return '5';
        case 88: return '6';
        case 89: return '7';
        case 91: return '8';
        case 92: return '9';
        default: return 0;
    }
}

EXPORT int32_t UCKeyTranslate(const void *keyLayoutPtr,
                              uint16_t virtualKeyCode,
                              uint16_t keyAction,
                              uint32_t modifierKeyState,
                              uint32_t keyboardType,
                              uint32_t keyTranslateOptions,
                              uint32_t *deadKeyState,
                              unsigned long maxStringLength,
                              unsigned long *actualStringLength,
                              uint16_t unicodeString[]) {
    (void)keyLayoutPtr;
    (void)keyAction;
    (void)keyboardType;
    (void)keyTranslateOptions;
    if (deadKeyState) *deadKeyState = 0;
    uint16_t ch = ShimTranslateMacKeyCode(virtualKeyCode, modifierKeyState);
    if (ch != 0 && unicodeString && maxStringLength > 0) {
        unicodeString[0] = ch;
        if (actualStringLength) *actualStringLength = 1;
    } else {
        if (actualStringLength) *actualStringLength = 0;
    }
    return 0;
}

EXPORT int32_t LSOpenCFURLRef(CFURLRef inURL, CFURLRef *outLaunchedURL) {
    (void)inURL;
    if (outLaunchedURL) *outLaunchedURL = NULL;
    return -1;
}

static void ShimGetMacOSVersion(int32_t *outMaj, int32_t *outMin, int32_t *outPat) {
    int32_t maj = 15, min = 0, pat = 0;
    char buf[64] = {0};
    size_t len = sizeof(buf) - 1;
    if (sysctlbyname("kern.osproductversion", buf, &len, NULL, 0) == 0 && buf[0]) {
        int a = 0, b = 0, c = 0;
        if (sscanf(buf, "%d.%d.%d", &a, &b, &c) >= 1 && a > 0) {
#if TARGET_OS_IPHONE
            maj = (a >= 26) ? a : ((a > 3) ? (a - 3) : 15);
#else
            maj = a;
#endif
            min = (b >= 0) ? b : 0;
            pat = (c >= 0) ? c : 0;
        }
    }
    if (outMaj) *outMaj = maj;
    if (outMin) *outMin = min;
    if (outPat) *outPat = pat;
}

EXPORT int16_t Gestalt(uint32_t selector, int32_t *response) {
    if (!response) return -50;
    int32_t maj = 15, min = 0, pat = 0;
    ShimGetMacOSVersion(&maj, &min, &pat);
    switch (selector) {
        case 0x73797331u: /* 'sys1' */
            *response = maj;
            return 0;
        case 0x73797332u: /* 'sys2' */
            *response = min;
            return 0;
        case 0x73797333u: /* 'sys3' */
            *response = pat;
            return 0;
        case 0x73797376u: /* 'sysv' */
            *response = 0x1090;
            return 0;
        default:
            *response = 0;
            return -5551;
    }
}
