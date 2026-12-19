//! The server's client slots.  There are svs.numClients of them, allocated with
//! a map.  sv_maxclients says how many the next map will have: the menu and the
//! game can set it at any time, so it's no guide to how many there are now.
const c = @import("server_c");

/// All of them; none before the first map and after the server has ended
pub fn all() []c.client_t {
    if (c.svs.clients == null or c.svs.numClients <= 0) return &.{};
    return c.svs.clients[0..@intCast(c.svs.numClients)];
}

/// One by a number that may be anyone's, or null
pub fn get(num: c_int) ?*c.client_t {
    const slots = all();
    if (num < 0 or @as(c_int, @intCast(slots.len)) <= num) return null;
    return &slots[@intCast(num)];
}
