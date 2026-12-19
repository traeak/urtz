/* The server's functions that take printf arguments, which Zig can't define
 * (src/server/main.zig has the rest of sv_main.c, src/server/bot.zig of
 * sv_bot.c): they make the text and hand it over. */
#include "server.h"
#include "../botlib/botlib.h"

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

/////////////////////////////////////////////////////////////////////
// Name        : BotImport_Print
// Description : What the bot library prints
/////////////////////////////////////////////////////////////////////
void QDECL BotImport_Print(int type, char *fmt, ...) {

    char      str[2048];
    va_list   ap;

    va_start(ap, fmt);
    Q_vsnprintf(str, sizeof(str), fmt, ap);	// (botlib prints the game's strings)
    va_end(ap);

    switch(type) {

        case PRT_MESSAGE: {
            Com_Printf("%s", str);
            break;
        }

        case PRT_WARNING: {
            Com_Printf("WARNING: %s", str);
            break;
        }

        case PRT_ERROR: {
            Com_Printf("ERROR: %s", str);
            break;
        }

        case PRT_FATAL: {
            Com_Printf("FATAL: %s", str);
            break;
        }

        case PRT_EXIT: {
            Com_Error(ERR_DROP, "EXIT: %s", str);
            break;
        }

        default: {
            Com_Printf("unknown print type\n");
            break;
        }

    }
}
