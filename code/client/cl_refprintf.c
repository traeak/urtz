/*
===========================================================================
Copyright (C) 1999-2005 Id Software, Inc.

This file is part of Quake III Arena source code.

Quake III Arena source code is free software; you can redistribute it
and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation; either version 2 of the License,
or (at your option) any later version.

Quake III Arena source code is distributed in the hope that it will be
useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with Quake III Arena source code; if not, write to the Free Software
Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
===========================================================================
*/
// cl_refprintf.c  -- printing for the renderer; the rest of cl_main.c is
// src/client/main.zig.  Zig can't define a function with "..." on every
// system it builds for (Windows and Linux on ARM, as of 0.17).

#include "client.h"

void QDECL CL_RefPrintf(int print_level, const char *fmt, ...) {

    va_list argptr;
    char    msg[MAXPRINTMSG];

    va_start(argptr,fmt);
    Q_vsnprintf(msg, sizeof(msg), fmt, argptr);
    va_end(argptr);

    if (print_level == PRINT_ALL) {
        Com_Printf("%s", msg);
    } else if (print_level == PRINT_WARNING) {
        Com_Printf(S_COLOR_YELLOW "%s", msg);      // yellow
    } else if (print_level == PRINT_DEVELOPER) {
        Com_DPrintf(S_COLOR_RED "%s", msg);        // red
    }

}
