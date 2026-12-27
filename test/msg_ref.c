/* Reference for the network message test (src/net/msg_test.zig): the
   original code/qcommon/msg.c and huffman.c, their symbols renamed ref_* so
   they link beside the Zig port, with the few engine functions they call.
   (msg.c clears the last byte of a message as msg.zig does.)
   Com_Error longjmps back to the ref_try_* wrappers, which report it. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>

#define MSG_Init ref_MSG_Init
#define MSG_InitOOB ref_MSG_InitOOB
#define MSG_Clear ref_MSG_Clear
#define MSG_Bitstream ref_MSG_Bitstream
#define MSG_BeginReading ref_MSG_BeginReading
#define MSG_BeginReadingOOB ref_MSG_BeginReadingOOB
#define MSG_Copy ref_MSG_Copy
#define MSG_WriteBits ref_MSG_WriteBits
#define MSG_ReadBits ref_MSG_ReadBits
#define MSG_WriteChar ref_MSG_WriteChar
#define MSG_WriteByte ref_MSG_WriteByte
#define MSG_WriteData ref_MSG_WriteData
#define MSG_WriteShort ref_MSG_WriteShort
#define MSG_WriteLong ref_MSG_WriteLong
#define MSG_WriteFloat ref_MSG_WriteFloat
#define MSG_WriteString ref_MSG_WriteString
#define MSG_WriteBigString ref_MSG_WriteBigString
#define MSG_WriteAngle ref_MSG_WriteAngle
#define MSG_WriteAngle16 ref_MSG_WriteAngle16
#define MSG_ReadChar ref_MSG_ReadChar
#define MSG_ReadByte ref_MSG_ReadByte
#define MSG_ReadShort ref_MSG_ReadShort
#define MSG_ReadLong ref_MSG_ReadLong
#define MSG_ReadFloat ref_MSG_ReadFloat
#define MSG_ReadString ref_MSG_ReadString
#define MSG_ReadBigString ref_MSG_ReadBigString
#define MSG_ReadStringLine ref_MSG_ReadStringLine
#define MSG_ReadAngle16 ref_MSG_ReadAngle16
#define MSG_ReadData ref_MSG_ReadData
#define MSG_WriteDelta ref_MSG_WriteDelta
#define MSG_ReadDelta ref_MSG_ReadDelta
#define MSG_WriteDeltaFloat ref_MSG_WriteDeltaFloat
#define MSG_ReadDeltaFloat ref_MSG_ReadDeltaFloat
#define MSG_WriteDeltaKey ref_MSG_WriteDeltaKey
#define MSG_ReadDeltaKey ref_MSG_ReadDeltaKey
#define MSG_WriteDeltaKeyFloat ref_MSG_WriteDeltaKeyFloat
#define MSG_ReadDeltaKeyFloat ref_MSG_ReadDeltaKeyFloat
#define MSG_WriteDeltaUsercmd ref_MSG_WriteDeltaUsercmd
#define MSG_ReadDeltaUsercmd ref_MSG_ReadDeltaUsercmd
#define MSG_WriteDeltaUsercmdKey ref_MSG_WriteDeltaUsercmdKey
#define MSG_ReadDeltaUsercmdKey ref_MSG_ReadDeltaUsercmdKey
#define MSG_WriteDeltaEntity ref_MSG_WriteDeltaEntity
#define MSG_ReadDeltaEntity ref_MSG_ReadDeltaEntity
#define MSG_WriteDeltaPlayerstate ref_MSG_WriteDeltaPlayerstate
#define MSG_ReadDeltaPlayerstate ref_MSG_ReadDeltaPlayerstate
#define MSG_ReportChangeVectors_f ref_MSG_ReportChangeVectors_f
#define MSG_initHuffman ref_MSG_initHuffman
#define Huff_Compress ref_Huff_Compress
#define Huff_Decompress ref_Huff_Decompress
#define Huff_Init ref_Huff_Init
#define Huff_addRef ref_Huff_addRef
#define Huff_Receive ref_Huff_Receive
#define Huff_transmit ref_Huff_transmit
#define Huff_offsetReceive ref_Huff_offsetReceive
#define Huff_offsetTransmit ref_Huff_offsetTransmit
#define Huff_putBit ref_Huff_putBit
#define Huff_getBit ref_Huff_getBit
#define oldsize ref_oldsize
#define overflows ref_overflows
#define pcount ref_pcount
#define kbitmask ref_kbitmask
#define msg_hData ref_msg_hData
#define entityStateFields ref_entityStateFields
#define playerStateFields ref_playerStateFields
#define cl_shownet ref_cl_shownet

#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"

/* huffman.c's internals, which qcommon.h no longer declares. */
/* This is based on the Adaptive Huffman algorithm described in Sayood's Data
 * Compression book.  The ranks are not actually stored, but implicitly defined
 * by the location of a node within a doubly-linked list */

#define NYT HMAX					/* NYT = Not Yet Transmitted */
#define INTERNAL_NODE (HMAX+1)

typedef struct nodetype {
	struct	nodetype *left, *right, *parent; /* tree structure */
	struct	nodetype *next, *prev; /* doubly-linked list */
	struct	nodetype **head; /* highest ranked node in block */
	int		weight;
	int		symbol;
} node_t;

#define HMAX 256 /* Maximum symbol */

typedef struct {
	int			blocNode;
	int			blocPtrs;

	node_t*		tree;
	node_t*		lhead;
	node_t*		ltail;
	node_t*		loc[HMAX+1];
	node_t**	freelist;

	node_t		nodeList[768];
	node_t*		nodePtrs[768];
} huff_t;

typedef struct {
	huff_t		compressor;
	huff_t		decompressor;
} huffman_t;

void	Huff_Init(huffman_t *huff);
void	Huff_addRef(huff_t* huff, byte ch);
int		Huff_Receive (node_t *node, int *ch, byte *fin);
void	Huff_transmit (huff_t *huff, int ch, byte *fout);
void	Huff_offsetReceive (node_t *node, int *ch, byte *fin, int *offset);
void	Huff_offsetTransmit (huff_t *huff, int ch, byte *fout, int *offset);
void	Huff_putBit( int bit, byte *fout, int *offset);
int		Huff_getBit( byte *fout, int *offset);


#include "../code/qcommon/msg.c"
#include "../code/qcommon/huffman.c"

cvar_t *ref_cl_shownet;
static cvar_t shownet_cvar;

void ref_set_shownet( int value ) {
	shownet_cvar.integer = value;
	ref_cl_shownet = value ? &shownet_cvar : NULL;
}

/* Com_Printf output, for comparing cl_shownet logs. */
char ref_log[65536];
int ref_log_len;

void QDECL Com_Printf( const char *fmt, ... ) {
	va_list ap;
	int room = sizeof( ref_log ) - ref_log_len;
	if ( room <= 1 ) return;
	va_start( ap, fmt );
	int n = vsnprintf( ref_log + ref_log_len, room, fmt, ap );
	va_end( ap );
	if ( n > 0 ) ref_log_len += n < room ? n : room - 1;
}

static jmp_buf *ref_jmp;

void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level; (void)fmt;
	if ( ref_jmp ) longjmp( *ref_jmp, 1 );
	abort();
}


void Q_strncpyz( char *dest, const char *src, int destsize ) {
	strncpy( dest, src, destsize - 1 );
	dest[destsize - 1] = 0;
}

/* Each returns 1 if the call ended in Com_Error. */
#define TRY( call ) do { \
	jmp_buf jb, *old = ref_jmp; \
	ref_jmp = &jb; \
	if ( setjmp( jb ) ) { ref_jmp = old; return 1; } \
	call; \
	ref_jmp = old; \
	return 0; \
} while ( 0 )

int ref_try_WriteBits( msg_t *m, int value, int bits ) { TRY( MSG_WriteBits( m, value, bits ) ); }
int ref_try_ReadBits( msg_t *m, int bits, int *out ) { TRY( *out = MSG_ReadBits( m, bits ) ); }
int ref_try_ReadDeltaEntity( msg_t *m, entityState_t *from, entityState_t *to, int number ) {
	TRY( MSG_ReadDeltaEntity( m, from, to, number ) );
}
int ref_try_WriteDeltaEntity( msg_t *m, entityState_t *from, entityState_t *to, int force ) {
	TRY( MSG_WriteDeltaEntity( m, from, to, force ) );
}
int ref_try_ReadDeltaPlayerstate( msg_t *m, playerState_t *from, playerState_t *to ) {
	TRY( MSG_ReadDeltaPlayerstate( m, from, to ) );
}

/* Layout facts the Zig structures must match. */
const int ref_layout[] = {
	sizeof( msg_t ), offsetof( msg_t, data ), offsetof( msg_t, bit ),
	sizeof( usercmd_t ), offsetof( usercmd_t, weapon ), offsetof( usercmd_t, upmove ),
	sizeof( entityState_t ), sizeof( playerState_t ),
	offsetof( playerState_t, stats ), offsetof( playerState_t, powerups ), offsetof( playerState_t, ammo ),
	offsetof( cvar_t, integer ),
	sizeof( entityStateFields ) / sizeof( entityStateFields[0] ),
	sizeof( playerStateFields ) / sizeof( playerStateFields[0] ),
};
