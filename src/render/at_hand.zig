//! What each view needs to know of each flat surface of the map, kept in the list
//! of surfaces.  The surfaces themselves are far apart in memory, and most of the
//! time of finding what is in view went into waiting for them: many face away, and
//! are looked at for nothing else.
const c = @import("renderer_c");

/// Once a map is loaded.  Without this it is all read from the surfaces
pub fn keep(surfaces: []c.msurface_t) void {
    for (surfaces) |*s| {
        s.face = 0;
        s.lit = 0;
        if (s.data == null or s.data.* != c.SF_FACE) continue;
        const face: *const c.srfSurfaceFace_t = @ptrCast(@alignCast(s.data));
        s.face = 1;
        s.normal = face.plane.normal;
        s.dist = face.plane.dist;
        for (face.dlightBits, 0..) |bits, frame| {
            if (bits != 0) s.lit |= @as(c_int, 1) << @intCast(frame);
        }
    }
}
