/*
 * pk3 (zip) archive reading: src/fs/pk3.zig, which replaced unzip.c.
 *
 * An archive is opened once and its directory read into memory; files in it
 * are numbered 0 .. PK3_NumFiles-1 in directory order.  Each PK3_OpenFile
 * returns a reader of its own, so any number can be open at once.  All
 * readers of an archive share its FILE (they seek before each read), so they
 * are for one thread at a time.
 */
#ifndef PK3_H
#define PK3_H

typedef struct pk3_s pk3_t;
typedef struct pk3File_s pk3File_t;

// NULL if the file cannot be opened or is not a zip archive unzip.c read
pk3_t        *PK3_Open(const char *path);
void          PK3_Close(pk3_t *pk3);   // after closing its files
int           PK3_NumFiles(const pk3_t *pk3);
// at most 255 characters, as stored (no case or separator changes)
const char   *PK3_FileName(const pk3_t *pk3, int i);
unsigned int  PK3_FileCRC(const pk3_t *pk3, int i);
unsigned int  PK3_FileSize(const pk3_t *pk3, int i);   // uncompressed

// NULL if the entry is damaged, encrypted or not stored or deflated
pk3File_t    *PK3_OpenFile(pk3_t *pk3, int i);
// bytes read (len unless at the end), 0 at the end; -1 if the data is
// damaged, with buffer[0 .. len) zeroed
int           PK3_Read(pk3File_t *f, void *buffer, int len);
long          PK3_Tell(const pk3File_t *f);   // uncompressed bytes read
void          PK3_Rewind(pk3File_t *f);
void          PK3_CloseFile(pk3File_t *f);

#endif
