/*
 * The engine around the sound codecs for src/sound/codec_test.zig, and the
 * scenario both run: the C (side 0, test/codec_ref.c, every global renamed
 * ref_*) and the Zig (side 1, src/sound/codec.zig).
 *
 * The filesystem is in memory.  A file is either loose (FS_Seek as fseek:
 * anywhere at or past 0, returning 0, or -1 before the start) or in a pk3
 * (FS_Seek as files.c does it there: by reading, returning the offset, and
 * fatal for a negative offset or FS_SEEK_END).  The zone refuses (fatally,
 * as Z_Malloc does) more than ZONE_MAX bytes.  Each scenario makes up WAV
 * files with every kind of header, damages copies of the Ogg files the
 * test passes in (codec_add_file), and loads and streams them under many
 * names.  After every operation the driver records a digest: what came
 * back, the info, the samples, what was printed, every filesystem and
 * zone call, errors, and the handles and allocations left over.
 */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include "../code/client/client.h"
#include "../code/client/snd_codec.h"

void ref_S_CodecInit( void );
void ref_S_CodecShutdown( void );
void *ref_S_CodecLoad( const char *filename, snd_info_t *info );
snd_stream_t *ref_S_CodecOpenStream( const char *filename );
void ref_S_CodecCloseStream( snd_stream_t *stream );
int ref_S_CodecReadStream( snd_stream_t *stream, int bytes, void *buffer );

typedef struct {
	void (*init)( void );
	void (*shutdown)( void );
	void *(*load)( const char *filename, snd_info_t *info );
	snd_stream_t *(*open)( const char *filename );
	void (*close)( snd_stream_t *stream );
	int (*read)( snd_stream_t *stream, int bytes, void *buffer );
} side_t;

static const side_t sides[2] = {
	{ ref_S_CodecInit, ref_S_CodecShutdown, ref_S_CodecLoad, ref_S_CodecOpenStream, ref_S_CodecCloseStream, ref_S_CodecReadStream },
	{ S_CodecInit, S_CodecShutdown, S_CodecLoad, S_CodecOpenStream, S_CodecCloseStream, S_CodecReadStream },
};

/* ---- hashing ---- */

static unsigned fnv( unsigned h, const void *p, size_t n ) {
	const unsigned char *b = p;
	while ( n-- ) { h ^= *b++; h *= 16777619u; }
	return h;
}
#define HASH(h, v) ( (h) = fnv( (h), &(v), sizeof(v) ) )

static unsigned print_hash, trace_hash, err_hash;
static int fatal_count;
static jmp_buf on_error;

void QDECL Com_Printf( const char *fmt, ... ) {
	char buf[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	print_hash = fnv( print_hash, buf, strlen( buf ) );
	if ( getenv( "CODEC_VERBOSE" ) && atoi( getenv( "CODEC_VERBOSE" ) ) >= 2 ) fputs( buf, stderr );
}
void QDECL Com_DPrintf( const char *fmt, ... ) { (void)fmt; }
void QDECL Com_Error( int code, const char *fmt, ... ) {
	char buf[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	err_hash = fnv( err_hash ^ (unsigned)code, buf, strlen( buf ) );
	if ( getenv( "CODEC_VERBOSE" ) ) fprintf( stderr, "Com_Error: %s\n", buf );
	fatal_count++;
	longjmp( on_error, 1 );
}

/* ---- the zone ---- */

#define ZONE_MAX ( 48 << 20 )
static int live_allocs;

void *Z_Malloc( int size ) {
	HASH( trace_hash, size );
	if ( size < 0 || size > ZONE_MAX ) Com_Error( ERR_FATAL, "Z_Malloc: failed on allocation of %i bytes", size );
	live_allocs++;
	return calloc( 1, size ? size : 1 );
}
void Z_Free( void *p ) {
	live_allocs--;
	free( p );
}

/* ---- the filesystem ---- */

#define MAX_FILES 1024
#define MAX_HANDLES 32
typedef struct { char name[96]; byte *data; int len, pk3; } vfile_t;
static vfile_t files[MAX_FILES];
static int num_files, num_fixed;
static struct { int used, file, pos; } handles[MAX_HANDLES];
static int open_handles;

static int find_file( const char *name ) {
	int i;
	for ( i = 0; i < num_files; i++ )
		if ( !strcmp( files[i].name, name ) ) return i;
	return -1;
}

static int handle_file( fileHandle_t h ) {
	if ( h <= 0 || h >= MAX_HANDLES || !handles[h].used ) Com_Error( ERR_FATAL, "bad file handle %i", h );
	return handles[h].file;
}

int FS_FOpenFileRead( const char *name, fileHandle_t *file, qboolean unique ) {
	int i = find_file( name ), h;
	(void)unique;
	trace_hash = fnv( trace_hash ^ 0x0F, name, strlen( name ) );
	if ( !file ) return i < 0 ? -1 : files[i].len;
	*file = 0;
	if ( i < 0 ) return -1;
	for ( h = 1; h < MAX_HANDLES; h++ ) {
		if ( !handles[h].used ) {
			handles[h].used = 1;
			handles[h].file = i;
			handles[h].pos = 0;
			open_handles++;
			*file = h;
			return files[i].len;
		}
	}
	Com_Error( ERR_FATAL, "out of handles" );
	return -1;
}

int FS_ReadFile( const char *name, void **buffer ) {
	if ( buffer ) abort();
	return FS_FOpenFileRead( name, NULL, qtrue );
}

void FS_FCloseFile( fileHandle_t h ) {
	handle_file( h );
	HASH( trace_hash, h );
	handles[h].used = 0;
	open_handles--;
}

int FS_Read( void *buffer, int len, fileHandle_t h ) {
	vfile_t *f = &files[handle_file( h )];
	int n;
	HASH( trace_hash, len );
	if ( len < 0 ) Com_Error( ERR_FATAL, "FS_Read: %i bytes", len );
	n = f->len - handles[h].pos;
	if ( n < 0 ) n = 0;
	if ( n > len ) n = len;
	memcpy( buffer, f->data + handles[h].pos, n );
	handles[h].pos += n;
	return n;
}

int FS_Seek( fileHandle_t h, long offset, int origin ) {
	vfile_t *f = &files[handle_file( h )];
	long long target;
	trace_hash ^= 0x5EE;
	HASH( trace_hash, offset );
	HASH( trace_hash, origin );
	if ( f->pk3 ) {
		/* files.c: rewind (FS_SEEK_SET) and read on */
		if ( offset < 0 || origin == FS_SEEK_END ) Com_Error( ERR_FATAL, "Negative offsets and FS_SEEK_END not implemented for FS_Seek on pk3 file contents" );
		if ( origin == FS_SEEK_SET ) handles[h].pos = 0;
		else if ( origin != FS_SEEK_CUR ) Com_Error( ERR_FATAL, "Bad origin in FS_Seek" );
		target = (long long)handles[h].pos + offset;
		handles[h].pos = target > f->len ? f->len : (int)target;
		return (int)offset;
	}
	switch ( origin ) {
	case FS_SEEK_SET: target = offset; break;
	case FS_SEEK_CUR: target = (long long)handles[h].pos + offset; break;
	case FS_SEEK_END: target = (long long)f->len + offset; break;
	default: Com_Error( ERR_FATAL, "Bad origin in FS_Seek" ); return -1;
	}
	if ( target < 0 || target > 0x7fffffff ) return -1;
	handles[h].pos = (int)target;
	return 0;
}

int FS_FTell( fileHandle_t h ) {
	handle_file( h );
	return handles[h].pos;
}

static void add_file( const char *name, const byte *data, int len, int pk3 ) {
	vfile_t *f;
	if ( num_files == MAX_FILES ) return;
	f = &files[num_files++];
	Q_strncpyz( f->name, name, sizeof( f->name ) );
	f->data = malloc( len ? len : 1 );
	memcpy( f->data, data, len );
	f->len = len;
	f->pk3 = pk3;
}

/* the Ogg fixtures, and SND_CORPUS's sounds: kept for every scenario */
void codec_add_file( const char *name, const byte *data, int len, int pk3 ) {
	add_file( name, data, len, pk3 );
	num_fixed = num_files;
}

/* ---- making up files ---- */

static unsigned rnd( unsigned *s ) { *s = *s * 1664525u + 1013904223u; return *s >> 8; }
static int pick( unsigned *s, int n ) { return (int)( rnd( s ) % (unsigned)n ); }

typedef struct { byte *b; int n, cap; } buf_t;
static void put( buf_t *w, const void *p, int n ) {
	if ( w->n + n > w->cap ) { w->cap = ( w->n + n ) * 2; w->b = realloc( w->b, w->cap ); }
	memcpy( w->b + w->n, p, n );
	w->n += n;
}
static void put32( buf_t *w, unsigned v ) { byte b[4] = { v, v >> 8, v >> 16, v >> 24 }; put( w, b, 4 ); }
static void put16( buf_t *w, unsigned v ) { byte b[2] = { v, v >> 8 }; put( w, b, 2 ); }
static void put_random( buf_t *w, unsigned *s, int n ) { while ( n-- > 0 ) { byte c = rnd( s ); put( w, &c, 1 ); } }

/* a chunk that isn't fmt or data: odd lengths and their pad byte */
static void junk_chunk( buf_t *w, unsigned *s ) {
	static const char *ids[] = { "LIST", "junk", "fact", "cue ", "smpl", "dat" };
	int len = pick( s, 4 ) ? pick( s, 40 ) : pick( s, 3000 );
	put( w, ids[pick( s, 6 )], 4 );
	put32( w, len );
	put_random( w, s, len + ( ( len & 1 ) && pick( s, 4 ) ? 1 : 0 ) );
}

static void make_wav( buf_t *w, unsigned *s ) {
	static const int chans[] = { 1, 2, 1, 2, 1, 2, 0, -1, 3, 6 };
	static const int rates[] = { 22050, 44100, 11025, 8000, 48000, 0, -1 };
	static const int bitss[] = { 16, 8, 16, 8, 16, 8, 0, 4, 7, 12, 24, 32, -8, 0x7ff8 };
	int ch = chans[pick( s, 10 )], bits = bitss[pick( s, 14 )], rate = rates[pick( s, 7 )];
	int width = bits / 8 > 0 ? ( bits / 8 < 4 ? bits / 8 : 4 ) : 1;	/* (the data, not the header: a big width's file would be big) */
	int frames = pick( s, 3 ) ? pick( s, 3000 ) : pick( s, 5 );
	int datalen = frames * width * ( ch > 0 ? ch : 1 ), claimed = datalen, fmtlen, i;
	int has_fmt = pick( s, 12 ) != 0, has_data = pick( s, 12 ) != 0;

	switch ( pick( s, 12 ) ) {
	case 0: claimed = 0x7fffffff; break;
	case 1: claimed = 0x40000000; break;
	case 2: claimed = datalen + 1 + pick( s, 5000 ); break;
	case 3: claimed = datalen / 2; break;
	case 4: claimed = (int)0x80000001u; break;
	case 5: claimed = datalen | 1; break;
	}
	put( w, "RIFF", 4 );
	put32( w, pick( s, 4 ) ? 0 : rnd( s ) );
	put( w, pick( s, 20 ) ? "WAVE" : "AVI ", 4 );
	for ( i = pick( s, 3 ) ? 0 : pick( s, 4 ); i > 0; i-- ) junk_chunk( w, s );
	if ( has_fmt ) {
		static const int fmtlens[] = { 16, 16, 18, 20, 17, 14, 0, 0x7fffffff };
		fmtlen = fmtlens[pick( s, 8 )];
		put( w, "fmt ", 4 );
		put32( w, fmtlen );
		put16( w, 1 );
		put16( w, (unsigned)ch );
		put32( w, (unsigned)rate );
		put32( w, (unsigned)( rate * width * ch ) );
		put16( w, (unsigned)( width * ch ) );
		put16( w, (unsigned)bits );
		if ( fmtlen > 16 && fmtlen < 64 ) put_random( w, s, fmtlen - 16 );
		if ( ( fmtlen & 1 ) && fmtlen < 64 && pick( s, 2 ) ) put_random( w, s, 1 );
	}
	for ( i = pick( s, 3 ) ? 0 : pick( s, 3 ); i > 0; i-- ) junk_chunk( w, s );
	if ( has_data ) {
		put( w, "data", 4 );
		put32( w, (unsigned)claimed );
		put_random( w, s, datalen );
	}
	if ( !pick( s, 4 ) ) junk_chunk( w, s );
	/* cut short anywhere */
	if ( !pick( s, 5 ) && w->n ) w->n = pick( s, w->n );
}

/* the Ogg page checksum (CRC-32, polynomial 0x04c11db7, no reflection) */
static unsigned ogg_crc( const byte *p, int n ) {
	unsigned c = 0;
	int i, k;
	for ( i = 0; i < n; i++ ) {
		c ^= (unsigned)p[i] << 24;
		for ( k = 0; k < 8; k++ ) c = c & 0x80000000u ? ( c << 1 ) ^ 0x04c11db7u : c << 1;
	}
	return c;
}

/* give the last page another granule position (the length the stream
 * claims), with a good checksum so it isn't dropped */
static void set_last_granule( buf_t *w, unsigned *s ) {
	int at = -1, i, len;
	long long g;
	unsigned c;
	for ( i = 0; i + 27 <= w->n; i++ )
		if ( !memcmp( w->b + i, "OggS", 4 ) ) at = i;
	if ( at < 0 ) return;
	len = 27 + w->b[at + 26];
	if ( at + len > w->n ) return;
	for ( i = 0; i < w->b[at + 26]; i++ ) len += w->b[at + 27 + i];
	if ( at + len > w->n ) return;
	memcpy( &g, w->b + at + 6, 8 );
	switch ( pick( s, 6 ) ) {
	case 0: g /= 2; break;
	case 1: g = g / 4 + 1; break;
	case 2: g *= 1000; break;
	case 3: g = 0x7fffffffll * 3; break;
	case 4: g = -1; break;
	default: g += 1 + pick( s, 5000 ); break;
	}
	memcpy( w->b + at + 6, &g, 8 );
	memset( w->b + at + 22, 0, 4 );
	c = ogg_crc( w->b + at, len );
	w->b[at + 22] = c; w->b[at + 23] = c >> 8; w->b[at + 24] = c >> 16; w->b[at + 25] = c >> 24;
}

static void make_ogg( buf_t *w, unsigned *s ) {
	const vfile_t *a, *b;
	int i, n;
	if ( !num_fixed ) { make_wav( w, s ); return; }
	a = &files[pick( s, num_fixed )];
	b = &files[pick( s, num_fixed )];
	put( w, a->data, a->len );
	switch ( pick( s, 10 ) ) {
	case 0: case 1: break;	/* as it is */
	case 8: case 9: set_last_granule( w, s ); break;	/* claims another length */
	case 2: w->n = pick( s, w->n ); break;	/* cut short */
	case 3: put( w, b->data, b->len ); break;	/* chained */
	case 4: case 5:	/* damaged */
		for ( n = 1 + pick( s, 8 ), i = 0; i < n; i++ ) w->b[pick( s, w->n )] ^= 1 << pick( s, 8 );
		break;
	case 6:	/* damaged early: the headers */
		for ( n = 1 + pick( s, 3 ), i = 0; i < n; i++ ) w->b[pick( s, w->n < 200 ? w->n : 200 )] ^= 1 << pick( s, 8 );
		break;
	default:	/* garbage after */
		put_random( w, s, 1 + pick( s, 3000 ) );
		break;
	}
}

/* ---- names ---- */

#define NUM_MADE 40
static char made_names[NUM_MADE][96];

/* the name an operation asks for: often a file's, often not quite */
static void name_for( unsigned *s, char *out, int size ) {
	char base[96], *dot;
	int i = pick( s, num_files );
	Q_strncpyz( base, files[i].name, sizeof( base ) );
	dot = strrchr( base, '.' );
	switch ( pick( s, 16 ) ) {
	default: Q_strncpyz( out, base, size ); break;
	case 0: case 1:	/* no extension: found by trying each codec's */
		if ( dot ) *dot = 0;
		Q_strncpyz( out, base, size );
		break;
	case 2:	/* upper case extension */
		if ( dot ) for ( dot++; *dot; dot++ ) *dot = toupper( *dot );
		Q_strncpyz( out, base, size );
		break;
	case 3:	/* the other codec's extension */
		if ( dot ) strcpy( dot, !strcmp( dot, ".wav" ) ? ".ogg" : ".wav" );
		Q_strncpyz( out, base, size );
		break;
	case 4: Com_sprintf( out, size, "%s.mp3", base ); break;
	case 5: Com_sprintf( out, size, "%s", base + ( dot ? 1 : 0 ) ); break;
	case 6: {
		static const char *odd[] = { "", ".", ".wav", "a/.wav", "dir.x/name", "dir.x/", "/", "x.", "music/x.y.wav", "missing.wav", "missing" };
		Q_strncpyz( out, odd[pick( s, 11 )], size );
		break;
	}
	case 8:	/* 58 to 63 characters, no extension: the extension only partly fits */
		if ( dot ) *dot = 0;
		Com_sprintf( out, size, "%.*s%s", 63, "sound/padding/padding/padding/padding/padding/padding/padding/pad", base );
		out[58 + pick( s, 6 )] = 0;
		break;
	case 7:	/* long: cut to 63 */
		Com_sprintf( out, size, "%s%s", "sound/a/very/long/path/that/goes/on/and/on/and/on/to/", base );
		break;
	}
}

/* ---- the scenario ---- */

typedef struct {
	unsigned ret, info, data, prints, trace, err;
	int open, live, op;
} digest_t;

static byte read_buf[70000];

static unsigned hash_info( unsigned h, const snd_info_t *info ) { HASH( h, *info ); return h; }

int codec_fatal_count( void ) { return fatal_count; }

/* (static: kept across a longjmp) */
static unsigned s;
static int op, n;

int codec_run( int side, unsigned seed, int nops, digest_t *out ) {
	const side_t *sd = &sides[side];
	unsigned fs = seed ^ 0x9e3779b9u;
	int i;
	buf_t w = { 0 };

	s = seed;
	n = 0;

	/* this scenario's files: the same for both sides */
	for ( i = num_fixed; i < num_files; i++ ) free( files[i].data );
	num_files = num_fixed;
	for ( i = 0; i < NUM_MADE; i++ ) {
		int ogg = pick( &fs, 3 ) == 0;
		w.n = 0;
		if ( ogg ) make_ogg( &w, &fs ); else make_wav( &w, &fs );
		Com_sprintf( made_names[i], sizeof( made_names[i] ), "%ssound/s%d_%d.%s",
			pick( &fs, 6 ) ? "" : "sound/a/very/long/path/that/goes/on/and/on/and/on/to/", (int)( seed % 1000 ), i,
			pick( &fs, 10 ) ? ( ogg ? "ogg" : "wav" ) : ( ogg ? "wav" : "ogg" ) );
		add_file( made_names[i], w.b, w.n, pick( &fs, 2 ) );
		if ( !pick( &fs, 4 ) ) {	/* also there under its name cut to 63 */
			char cut[64];
			Q_strncpyz( cut, made_names[i], sizeof( cut ) );
			add_file( cut, w.b, w.n, pick( &fs, 2 ) );
		}
	}
	free( w.b );

	print_hash = trace_hash = err_hash = 0;
	live_allocs = open_handles = 0;
	memset( handles, 0, sizeof( handles ) );
	if ( setjmp( on_error ) ) { n = -1; goto done; }
	sd->init();

	for ( op = 0; op < nops; op++ ) {
		digest_t *d = &out[n];
		char name[128];
		memset( d, 0, sizeof( *d ) );
		d->op = op;
		print_hash = trace_hash = err_hash = 0;
		name_for( &s, name, sizeof( name ) );
		if ( getenv( "CODEC_VERBOSE" ) && atoi( getenv( "CODEC_VERBOSE" ) ) >= 2 ) fprintf( stderr, "op %d: %s\n", op, name );

		if ( setjmp( on_error ) ) {
			/* a fatal error: note it and go on afresh */
			memset( handles, 0, sizeof( handles ) );
			open_handles = 0;
			live_allocs = 0;
			sd->shutdown();
			sd->init();
			d->ret = 0xdead;
		} else switch ( pick( &s, 10 ) ) {
		default: {	/* load */
			snd_info_t info;
			byte *data;
			memset( &info, 0xAB, sizeof( info ) );
			data = sd->load( name, &info );
			d->ret = data != NULL;
			d->info = hash_info( 0, &info );
			if ( data ) {
				d->data = fnv( 0, data, info.size > 0 ? info.size : 0 );
				Z_Free( data );
			}
			break;
		}
		case 0: case 1: case 2: case 3: {	/* stream */
			static const int sizes[] = { 0, -5, 1, 2, 3, 7, 64, 1000, 4096, 16384, 65536, 4095, 2 };
			snd_stream_t *st = sd->open( name );
			int k, zeros = 0;
			d->ret = st != NULL;
			if ( !st ) break;
			d->info = hash_info( 0, &st->info );
			HASH( d->info, st->length );
			for ( k = 0; k < 200 && zeros < 2; k++ ) {
				int want = pick( &s, 4 ) ? sizes[pick( &s, 13 )] : pick( &s, 65536 );
				int got;
				memset( read_buf, 0xCD, sizeof( read_buf ) );
				got = sd->read( st, want, read_buf );
				HASH( d->data, got );
				if ( got > 0 ) d->data = fnv( d->data, read_buf, got );
				if ( got <= 0 && want > 0 ) zeros++;
			}
			sd->close( st );
			break;
		}
		case 4:	/* the codecs off: nothing loads */
			if ( pick( &s, 4 ) ) goto load_again;
			sd->shutdown();
			{
				snd_info_t info;
				memset( &info, 0, sizeof( info ) );
				d->ret = sd->load( name, &info ) != NULL;
			}
			sd->init();
			break;
		load_again: {
			snd_info_t info;
			byte *data;
			memset( &info, 0, sizeof( info ) );
			data = sd->load( name, &info );
			d->ret = 2 + ( data != NULL );
			d->info = hash_info( 0, &info );
			if ( data ) Z_Free( data );
			break;
		}
		}
		d->prints = print_hash;
		d->trace = trace_hash;
		d->err = err_hash;
		d->open = open_handles;
		d->live = live_allocs;
		n++;
	}
done:
	sd->shutdown();
	return n;
}
