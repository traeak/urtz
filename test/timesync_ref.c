/*
 * Reference copy of the decision logic in the original CL_AdjustTimeDelta
 * (code/client/cl_cgame.c, before the Zig port), with the cl/cls globals
 * turned into parameters. Used only by `zig build test` to check that the
 * legacy mode of src/net/timesync.zig is bit-identical.
 * kind: 0 reset, 1 fast, 2 +1, 3 -2, 4 no change.
 */
#include <stdlib.h>

#define RESET_TIME 500

int ref_adjust_time_delta(int snapServerTime, int realtime, int serverTimeDelta,
                          int extrapolatedSnapshot, int timescaleIs1, int *kind) {
    int newDelta;
    int deltaDelta;

    newDelta = snapServerTime - realtime;
    deltaDelta = abs(newDelta - serverTimeDelta);

    if (deltaDelta > RESET_TIME) {
        serverTimeDelta = newDelta;
        *kind = 0;
    } else if (deltaDelta > 100) {
        serverTimeDelta = (serverTimeDelta + newDelta) >> 1;
        *kind = 1;
    } else {
        *kind = 4;
        if (timescaleIs1) {
            if (extrapolatedSnapshot) {
                serverTimeDelta -= 2;
                *kind = 3;
            } else {
                serverTimeDelta++;
                *kind = 2;
            }
        }
    }
    return serverTimeDelta;
}
