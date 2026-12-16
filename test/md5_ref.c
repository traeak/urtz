/*
 * The reference for src/md5.zig's test: code/qcommon/md5.c, built with
 * Com_MD5File renamed ref_Com_MD5File, and the engine pieces it calls,
 * here reading one file from memory.  md5_ref_set_file sets the file
 * (NULL or chunk 0: there is none) and the most one read returns.
 */
#define Com_MD5File ref_Com_MD5File
#include "../code/qcommon/md5.c"

static const unsigned char *file_data;
static int file_len, file_pos, file_chunk, file_open;

void md5_ref_set_file( const unsigned char *data, int len, int chunk ) {
	file_data = data;
	file_len = len;
	file_pos = 0;
	file_chunk = chunk;
	file_open = 0;
}

int FS_SV_FOpenFileRead( const char *filename, fileHandle_t *fp ) {
	(void)filename;
	if ( !file_data || !file_chunk ) {
		*fp = 0;
		return 0;
	}
	file_open = 1;
	*fp = 1;
	return file_len;
}

int FS_Read2( void *buffer, int len, fileHandle_t f ) {
	int n = file_len - file_pos;
	if ( f != 1 || !file_open ) return 0;
	if ( n > len ) n = len;
	if ( n > file_chunk ) n = file_chunk;
	memcpy( buffer, file_data + file_pos, n );
	file_pos += n;
	return n;
}

void FS_FCloseFile( fileHandle_t f ) {
	(void)f;
	file_open = 0;
}

/* q_shared.c's, as md5.c uses them */
void Q_strncpyz( char *dest, const char *src, int destsize ) {
	strncpy( dest, src, destsize - 1 );
	dest[destsize - 1] = 0;
}

void Q_strcat( char *dest, int size, const char *src ) {
	int l1 = strlen( dest );
	Q_strncpyz( dest + l1, src, size - l1 );
}

char *QDECL va( char *format, ... ) {
	static char string[2][32000];
	static int index = 0;
	char *buf = string[index++ & 1];
	va_list argptr;
	va_start( argptr, format );
	vsnprintf( buf, sizeof( string[0] ), format, argptr );
	va_end( argptr );
	return buf;
}
