/* The server's functions that take printf arguments, which Zig can't define
 * (src/server/main.zig has the rest of sv_main.c): they make the text and hand
 * it over. */
#include "server.h"

void SV_SendServerCommandString(client_t *cl, const char *message);
void SV_LogPrintString(const char *text);

/////////////////////////////////////////////////////////////////////
// Name        : SV_SendServerCommand
// Description : Sends a reliable command string to be interpreted by
//               the client game module: "cp", "print", "chat", etc
//               A NULL client will broadcast to all clients
/////////////////////////////////////////////////////////////////////
void QDECL SV_SendServerCommand(client_t *cl, const char *fmt, ...) {

    va_list argptr;
    char    message[MAX_MSGLEN];

    va_start(argptr, fmt);
    Q_vsnprintf(message, sizeof(message), fmt, argptr);
    va_end(argptr);

    SV_SendServerCommandString(cl, message);
}

/////////////////////////////////////////////////////////////////////
// Name        : SV_BroadcastMessageToClient
// Description : Send a server message to a specific client
// Author      : Fenix
/////////////////////////////////////////////////////////////////////
void SV_BroadcastMessageToClient(client_t *cl, const char *fmt, ...) {

    char    str[MAX_STRING_CHARS];
    va_list ap;

    va_start(ap, fmt);
    Q_vsnprintf(str, sizeof(str), fmt, ap);
    va_end(ap);

    SV_SendServerCommand(cl, "print \"%s\n\"", str);
}

/////////////////////////////////////////////////////////////////////
// Name        : SV_LogPrintf
// Description : Print in the log file
// Author      : Fenix
/////////////////////////////////////////////////////////////////////
void QDECL SV_LogPrintf(const char *fmt, ...) {

    va_list argptr;
    char    text[MAX_STRING_CHARS];

    va_start(argptr, fmt);
    Q_vsnprintf(text, sizeof(text), fmt, argptr);
    va_end(argptr);

    SV_LogPrintString(text);
}
