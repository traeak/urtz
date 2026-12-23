/* code/client/cl_avi.c as the reference for src/client/avi_test.zig: its
 * functions renamed ref_*, so that the Zig's own (the C names) link beside
 * them. */
#include <stddef.h>
#define CL_WriteAVIHeader ref_CL_WriteAVIHeader
#define CL_OpenAVIForWriting ref_CL_OpenAVIForWriting
#define CL_WriteAVIVideoFrame ref_CL_WriteAVIVideoFrame
#define CL_WriteAVIAudioFrame ref_CL_WriteAVIAudioFrame
#define CL_TakeVideoFrame ref_CL_TakeVideoFrame
#define CL_CloseAVI ref_CL_CloseAVI
#define CL_VideoRecording ref_CL_VideoRecording
void *avi_malloc(size_t size);
void avi_free(void *p);
#define AVI_MALLOC avi_malloc
#define AVI_FREE avi_free
#include "../code/client/cl_avi.c"

void *ref_avi_data(void) { return &afd; }
int ref_avi_data_size(void) { return sizeof(afd); }
int ref_avi_buffers_at(void) { return offsetof(aviFileData_t, cBuffer); }
int ref_avi_filesize_at(void) { return offsetof(aviFileData_t, fileSize); }
int *ref_avi_pcm(void) { return &bytesInBuffer; }
