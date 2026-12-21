/* What the AAS C linked into the route finding's test calls that the
 * routing never reaches (the BSP, movement, entities, clustering): each
 * stops the test.  No headers, so one stub does for every signature. */
void u_die(const char *what);

#define DIE(name) void name(void) { u_die(#name); }
DIE(AAS_DumpBSPData)
DIE(AAS_InitClustering)
DIE(AAS_InitSettings)
DIE(AAS_InvalidateEntities)
DIE(AAS_LoadBSPFile)
DIE(AAS_Optimize)
DIE(AAS_ResetEntityLinks)
DIE(AAS_UnlinkInvalidEntities)
DIE(AAS_EntityCollision)
DIE(AAS_BSPModelMinsMaxsOrigin)
DIE(AAS_ClientMovementHitBBox)
DIE(AAS_DropToFloor)
DIE(AAS_FloatForBSPEpairKey)
DIE(AAS_HorizontalVelocityForJump)
DIE(AAS_IntForBSPEpairKey)
DIE(AAS_NextBSPEntity)
DIE(AAS_PermanentLine)
DIE(AAS_PointContents)
DIE(AAS_PredictClientMovement)
DIE(AAS_RocketJumpZVelocity)
DIE(AAS_Trace)
DIE(AAS_ValueForBSPEpairKey)
DIE(AAS_VectorForBSPEpairKey)

