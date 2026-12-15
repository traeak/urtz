/* Just enough of GL/gl.h for the renderer's headers (tr_local.h, qgl.h) in
   tests that build renderer C without GL: the types, and the constants
   the code they build uses, with GL's values. */
#ifndef GLSTUB_GL_H
#define GLSTUB_GL_H

typedef unsigned int GLenum;
typedef unsigned char GLboolean;
typedef unsigned int GLbitfield;
typedef void GLvoid;
typedef signed char GLbyte;
typedef short GLshort;
typedef int GLint;
typedef unsigned char GLubyte;
typedef unsigned short GLushort;
typedef unsigned int GLuint;
typedef int GLsizei;
typedef float GLfloat;
typedef float GLclampf;
typedef double GLdouble;
typedef double GLclampd;

#ifndef APIENTRY
#define APIENTRY
#endif

#define GL_DEPTH_BUFFER_BIT   0x00000100
#define GL_STENCIL_BUFFER_BIT 0x00000400
#define GL_COLOR_BUFFER_BIT   0x00004000
#define GL_ADD                0x0104
#define GL_UNSIGNED_INT       0x1405
#define GL_REPLACE            0x1E01
#define GL_MODULATE           0x2100
#define GL_DECAL              0x2101
#define GL_CLAMP              0x2900
#define GL_REPEAT             0x2901
#define GL_CLAMP_TO_EDGE      0x812F

#endif
