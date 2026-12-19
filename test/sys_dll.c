/* A native game module for src/sys/unix_main_test.zig and windows_test.zig */
#include <stdint.h>
static intptr_t (*syscalls)(intptr_t, ...);
#ifndef NO_ENTRY
void dllEntry(intptr_t (*f)(intptr_t, ...)) { syscalls = f; f(7, (intptr_t)8); }
#endif
#ifndef NO_MAIN
intptr_t vmMain(int command, int arg) { return command * 100 + arg; }
#endif
