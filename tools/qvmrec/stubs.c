/* Minimal engine stubs for the QVM recorder (tools/qvmrec) and the
   qvm_engine shim's unit tests.  Just enough of the engine's C ABI for
   the interpreter (src/vm/interp.zig) and the checked arg helpers
   (src/vm/args.zig) to link and run a real .qvm outside the engine.

   Com_Error longjmps to the innermost qvmrec_catch frame, exactly as the
   real engine's Com_Error longjmps to its abort frame, so a VM error
   during a scenario unwinds out of the interpreter instead of killing
   the recorder.  With no catch frame installed it aborts. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

static jmp_buf *catch_frame;
static char last_error[512];

/* interp.zig reads this extern (normally defined in vm.zig). */
int vm_debugLevel = 0;

void Com_Error(int level, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(last_error, sizeof last_error, fmt, ap);
    va_end(ap);
    if (catch_frame) longjmp(*catch_frame, 1);
    fprintf(stderr, "Com_Error(%d): %s\n", level, last_error);
    abort();
}

/* Recorder routes engine print output here; default to stdout so a human
   watching the run sees the game's own messages. */
void Com_Printf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    va_end(ap);
}

/* The interpreter allocates its code base and jump tables from the hunk.
   calloc keeps them zeroed like the engine's hunk does on a fresh load. */
void *Hunk_Alloc(int size, int pref) {
    (void)pref;
    return calloc(1, (size_t)size);
}

/* Run fn(vm, args) under a catch frame.  Returns fn's result in *result
   and 0 on normal return, or 1 if a Com_Error longjmped out (with the
   message in *err).  Mirrors test_catch in test/vm_test_stubs.c; the
   signature matches VM_CallInterpreted (vm_t*, int args[]) -> int. */
typedef int (*vm_entry)(void *vm, const int *args);

int qvmrec_catch(vm_entry fn, void *vm, const int *args, int *result, const char **err) {
    jmp_buf buf;
    jmp_buf *volatile saved = catch_frame;
    catch_frame = &buf;
    if (setjmp(buf)) {
        catch_frame = saved;
        if (err) *err = last_error;
        return 1;
    }
    int r = fn(vm, args);
    catch_frame = saved;
    if (result) *result = r;
    if (err) *err = (const char *)0;
    return 0;
}
