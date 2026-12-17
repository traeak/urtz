/*
 * The reference for src/client/cinematic_test.zig: code/client/cl_cin.c
 * with its globals renamed ref_*, so it builds beside
 * src/client/cinematic.zig.
 */
#define CIN_CloseAllVideos ref_CIN_CloseAllVideos
#define CIN_StopCinematic ref_CIN_StopCinematic
#define CIN_RunCinematic ref_CIN_RunCinematic
#define CIN_PlayCinematic ref_CIN_PlayCinematic
#define CIN_SetExtents ref_CIN_SetExtents
#define CIN_SetLooping ref_CIN_SetLooping
#define CIN_DrawCinematic ref_CIN_DrawCinematic
#define CIN_UploadCinematic ref_CIN_UploadCinematic
#define CL_PlayCinematic_f ref_CL_PlayCinematic_f
#define SCR_DrawCinematic ref_SCR_DrawCinematic
#define SCR_RunCinematic ref_SCR_RunCinematic
#define SCR_StopCinematic ref_SCR_StopCinematic
#define RllDecodeMonoToMono ref_RllDecodeMonoToMono
#define RllDecodeMonoToStereo ref_RllDecodeMonoToStereo
#define RllDecodeStereoToStereo ref_RllDecodeStereoToStereo
#define RllDecodeStereoToMono ref_RllDecodeStereoToMono
#include "../code/client/cl_cin.c"

/* back to the state at load, between scenarios */
void ref_cin_reset( void ) {
	memset( &cin, 0, sizeof( cin ) );
	memset( cinTable, 0, sizeof( cinTable ) );
	currentHandle = -1;
	CL_handle = -1;
	roqRestarts = 0;
	memset( vq2, 0, sizeof( vq2 ) );
	memset( vq4, 0, sizeof( vq4 ) );
	memset( vq8, 0, sizeof( vq8 ) );
}
