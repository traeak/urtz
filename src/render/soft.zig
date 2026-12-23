//! r_softSmoke: smoke, explosions and the like are pictures that face the
//! camera, which the map cuts off along a line.  They can fade towards it
//! instead.  Only towards the map and its doors: smoke in front of a player
//! hides as much of them as before.
const c = @import("renderer_c");

/// Not those in front of the player's eyes, such as blood, nor small ones:
/// where a bullet hits there is a spark and a puff, too small for the line to
/// show, and some are there most of the time
pub fn isSoft(e: *const c.refEntity_t) bool {
    return e.reType == c.RT_SPRITE and e.renderfx & (c.RF_FIRST_PERSON | c.RF_DEPTHHACK) == 0 and c.SOFT_RADIUS < e.radius;
}

/// From how far in front of the map one fades, in the game's units.  Smoke
/// that grows past SOFT_RADIUS starts with 0
pub fn distance(e: *const c.refEntity_t) f32 {
    const amount = c.r_softSmoke.*.value;
    if (!(0 < amount) or !isSoft(e)) return 0;
    return @min(e.radius * c.SOFT_DISTANCE, 2 * (e.radius - c.SOFT_RADIUS)) * amount;
}
