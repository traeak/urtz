/*
 * The client and renderer state src/client/cinematic.zig reaches, which is
 * easier to get at from C than to lay out in Zig: the connection state,
 * the renderer's raw image calls, the card's limits and the UI's menu.
 */
#include "client.h"

extern glconfig_t glConfig;

int CIN_Glue_ClsState( void ) {
	return cls.state;
}

void CIN_Glue_SetClsState( int state ) {
	cls.state = state;
}

// rage pro is very slow at 512 wide textures, voodoo can't do it at all
int CIN_Glue_HwLimited( void ) {
	return glConfig.hardwareType == GLHW_RAGEPRO || glConfig.maxTextureSize <= 256;
}

void CIN_Glue_CloseMenu( void ) {
	if ( uivm ) {
		VM_Call( uivm, UI_SET_ACTIVE_MENU, UIMENU_NONE );
	}
}

void CIN_Glue_DrawStretchRaw( int x, int y, int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty ) {
	re.DrawStretchRaw( x, y, w, h, cols, rows, data, client, dirty );
}

void CIN_Glue_UploadCinematic( int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty ) {
	re.UploadCinematic( w, h, cols, rows, data, client, dirty );
}
