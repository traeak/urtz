/* Just enough of GL/glx.h for qgl.h's glX pointers (see gl.h here). */
#ifndef GLSTUB_GLX_H
#define GLSTUB_GLX_H

typedef struct _XDisplay Display;
typedef struct { void *visual; } XVisualInfo;
typedef struct __GLXcontextRec *GLXContext;
typedef unsigned long GLXDrawable;
typedef int Bool;

#endif
