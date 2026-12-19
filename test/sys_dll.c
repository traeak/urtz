/* A native game module for src/sys/unix_main_test.zig */
static long (*syscalls)(long, ...);
#ifndef NO_ENTRY
void dllEntry(long (*f)(long, ...)) { syscalls = f; f(7, 8L); }
#endif
#ifndef NO_MAIN
long vmMain(int command, int arg) { return command * 100 + arg; }
#endif
