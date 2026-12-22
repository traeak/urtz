//! The bot library's goals (be_ai_goal.c): the items of the level (from the
//! map's entities and the item config, items.c) and the dropped ones seen
//! since, the map locations and camp spots, and for each bot a state with
//! its item weights, its stack of goals and the goals it avoids for a while.
//! The long and near term goal items are chosen from these by weight over
//! travel time.
//!
//! Faults of the C, fixed here and in the C (tested in goal_test.zig):
//!  - interbreeding or mutating the item weights of a goal state that isn't
//!    one, or has no weights, read address 0;
//!  - an item config whose item name wasn't a string freed the source with
//!    FreeMemory, leaving its script and tokens allocated; a config name of
//!    64 characters or more was kept without its end; a config too large
//!    for memory gave no block, which was written to (and where an unsigned
//!    long is 32 bits, a size past it wrapped to a small block);
//!  - max_levelitems of 0 or less (or past memory) wrote before the block
//!    of level items, or to address 0;
//!  - a goal name asked for into a buffer of no size was written before it;
//!  - loading item weights again lost the weights and index loaded before,
//!    and freeing them kept them, freed, to be freed again with the state;
//!  - whether an item goal should be visible was asked of the point between
//!    its origin and its mins, twice (mins + mins), not of its middle.
//! Kept as the C does them: a camp spot or map location goal keeps the
//! number and flags it had; the level items of entities numbered past the
//! map's items can share their numbers; "counldn't load".

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const toInt = @import("weap.zig").toInt;

const MAX_PATH = c.MAX_QPATH;
const AVOID_MINIMUM_TIME = 10;
const AVOID_DEFAULT_TIME = 30;
const AVOID_DROPPED_TIME = 10;
const TRAVELTIME_SCALE = 0.01;
const IFL_NOTFREE = 1;
const IFL_NOTTEAM = 2;
const IFL_NOTSINGLE = 4;
const IFL_NOTBOT = 8;
const IFL_ROAM = 16;
const GT_SINGLE_PLAYER = 2;
const GT_TEAM = 3;
/// enum entityType_t in bg_public.h
const ET_ITEM = 2;

const MapLocation = extern struct {
    origin: [3]f32,
    areanum: c_int,
    name: [c.MAX_EPAIRKEY]u8,
    next: ?*MapLocation,
};

const CampSpot = extern struct {
    origin: [3]f32,
    areanum: c_int,
    name: [c.MAX_EPAIRKEY]u8,
    range: f32,
    weight: f32,
    wait: f32,
    random: f32,
    next: ?*CampSpot,
};

const LevelItem = extern struct {
    number: c_int,
    iteminfo: c_int,
    flags: c_int,
    weight: f32,
    origin: [3]f32,
    goalareanum: c_int,
    goalorigin: [3]f32,
    entitynum: c_int,
    timeout: f32,
    prev: ?*LevelItem,
    next: ?*LevelItem,
};

const ItemInfo = extern struct {
    classname: [32]u8,
    name: [c.MAX_STRINGFIELD]u8,
    model: [c.MAX_STRINGFIELD]u8,
    modelindex: c_int,
    type: c_int,
    index: c_int,
    respawntime: f32,
    mins: [3]f32,
    maxs: [3]f32,
    number: c_int,
};

const ItemConfig = extern struct {
    numiteminfo: c_int,
    iteminfo: [*]ItemInfo,
};

const GoalState = extern struct {
    itemweightconfig: ?*c.weightconfig_t,
    itemweightindex: ?[*]c_int,
    client: c_int,
    lastreachabilityarea: c_int,
    goalstack: [c.MAX_GOALSTACK]c.bot_goal_t,
    goalstacktop: c_int,
    avoidgoals: [c.MAX_AVOIDGOALS]c_int,
    avoidgoaltimes: [c.MAX_AVOIDGOALS]f32,
};

fn field(comptime name: [:0]const u8, t: c_int, n: c_int) c.fielddef_t {
    return .{ .name = @constCast(name.ptr), .offset = @offsetOf(ItemInfo, name), .type = t, .maxarray = n, .floatmin = 0, .floatmax = 0, .substruct = null };
}

var iteminfo_fields = [_]c.fielddef_t{
    field("name", c.FT_STRING, 0),
    field("model", c.FT_STRING, 0),
    field("modelindex", c.FT_INT, 0),
    field("type", c.FT_INT, 0),
    field("index", c.FT_INT, 0),
    field("respawntime", c.FT_FLOAT, 0),
    field("mins", c.FT_FLOAT | c.FT_ARRAY, 3),
    field("maxs", c.FT_FLOAT | c.FT_ARRAY, 3),
    std.mem.zeroes(c.fielddef_t),
};
var iteminfo_struct = c.structdef_t{ .size = @sizeOf(ItemInfo), .fields = &iteminfo_fields };

var botgoalstates: [c.MAX_CLIENTS + 1]?*GoalState = @splat(null);
var itemconfig: ?*ItemConfig = null;
var levelitemheap: ?[*]LevelItem = null;
var freelevelitems: ?*LevelItem = null;
var levelitems: ?*LevelItem = null;
var numlevelitems: c_int = 0;
var maplocations: ?*MapLocation = null;
var campspots: ?*CampSpot = null;
var g_gametype: c_int = 0;
var droppedweight: ?*c.libvar_t = null;

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn print(t: c_int, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.botimport.Print.?, .{ t, str(fmt) } ++ args);
}

fn stateFromHandle(handle: c_int) ?*GoalState {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        print(c.PRT_FATAL, "goal state handle %d out of range\n", .{handle});
        return null;
    }
    return botgoalstates[cast(usize, handle)] orelse {
        print(c.PRT_FATAL, "invalid goal state %d\n", .{handle});
        return null;
    };
}

export fn BotInterbreedGoalFuzzyLogic(parent1: c_int, parent2: c_int, child: c_int) void {
    // (the C read address 0 for a state that isn't one, or has no weights)
    const p1 = stateFromHandle(parent1);
    const p2 = stateFromHandle(parent2);
    const ch = stateFromHandle(child);
    const w1 = (p1 orelse return).itemweightconfig orelse return;
    const w2 = (p2 orelse return).itemweightconfig orelse return;
    const wc = (ch orelse return).itemweightconfig orelse return;
    c.InterbreedWeightConfigs(w1, w2, wc);
}

export fn BotSaveGoalFuzzyLogic(goalstate: c_int, filename: [*c]u8) void {
    _ = filename;
    _ = stateFromHandle(goalstate);
}

export fn BotMutateGoalFuzzyLogic(goalstate: c_int, range: f32) void {
    _ = range;
    // (the C read address 0 for a state that isn't one, or has no weights)
    const gs = stateFromHandle(goalstate) orelse return;
    c.EvolveWeightConfig(gs.itemweightconfig orelse return);
}

fn loadItemConfig(filename: [*c]u8) ?*ItemConfig {
    var token: c.token_t = undefined;
    var path: [MAX_PATH]u8 = undefined;
    var max_iteminfo = toInt(c.LibVarValue(str("max_iteminfo"), str("256")));
    if (max_iteminfo < 0) {
        print(c.PRT_ERROR, "max_iteminfo = %d\n", .{max_iteminfo});
        max_iteminfo = 256;
        c.LibVarSet(str("max_iteminfo"), str("256"));
    }
    // (the C left a name of MAX_PATH or more without its end)
    c.Q_strncpyz(&path, filename, MAX_PATH);
    c.PC_SetBaseFolder(str(c.BOTFILESBASEFOLDER));
    const source: *c.source_t = c.LoadSourceFile(&path) orelse {
        print(c.PRT_ERROR, "counldn't load %s\n", .{&path});
        return null;
    };
    // (in 64 bits: where an unsigned long is 32, the C's size wrapped to a
    // small block; past an int there is none)
    const size: u64 = @sizeOf(ItemConfig) + cast(u64, max_iteminfo) * @sizeOf(ItemInfo);
    const got = if (std.math.maxInt(c_int) < size) null else c.GetClearedHunkMemory(cast(c_ulong, size));
    const block: [*]u8 = @ptrCast(got orelse {
        // (the C wrote to the block it didn't get)
        print(c.PRT_ERROR, "no memory for %d item info\n", .{max_iteminfo});
        c.FreeSource(source);
        return null;
    });
    const ic: *ItemConfig = @ptrCast(@alignCast(block));
    ic.iteminfo = @ptrCast(@alignCast(block + @sizeOf(ItemConfig)));
    ic.numiteminfo = 0;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (c.strcmp(&token.string, "iteminfo") != 0) {
            c.SourceError(source, str("unknown definition %s\n"), &token.string);
            c.FreeMemory(ic);
            c.FreeSource(source);
            return null;
        }
        if (max_iteminfo <= ic.numiteminfo) {
            c.SourceError(source, str("more than %d item info defined\n"), max_iteminfo);
            c.FreeMemory(ic);
            c.FreeSource(source);
            return null;
        }
        const ii = &ic.iteminfo[cast(usize, ic.numiteminfo)];
        ii.* = std.mem.zeroes(ItemInfo);
        if (c.PC_ExpectTokenType(source, c.TT_STRING, 0, &token) == 0) {
            c.FreeMemory(ic);
            // (the C gave the source to FreeMemory: its script and tokens
            // were left)
            c.FreeSource(source);
            return null;
        }
        c.StripDoubleQuotes(&token.string);
        _ = c.strncpy(&ii.classname, &token.string, ii.classname.len - 1);
        if (c.ReadStructure(source, &iteminfo_struct, @ptrCast(ii)) == 0) {
            c.FreeMemory(ic);
            c.FreeSource(source);
            return null;
        }
        ii.number = ic.numiteminfo;
        ic.numiteminfo += 1;
    }
    c.FreeSource(source);
    if (ic.numiteminfo == 0) print(c.PRT_WARNING, "no item info loaded\n", .{});
    print(c.PRT_MESSAGE, "loaded %s\n", .{&path});
    return ic;
}

/// for each item info the number of its weight in the weights
fn itemWeightIndex(iwc: *c.weightconfig_t, ic: *ItemConfig) [*]c_int {
    const n = cast(usize, ic.numiteminfo);
    const index: [*]c_int = @ptrCast(@alignCast(c.GetClearedMemory(cast(c_ulong, @sizeOf(c_int) * n))));
    for (0..n) |i| {
        index[i] = c.FindFuzzyWeight(iwc, &ic.iteminfo[i].classname);
        if (index[i] < 0) c.Log_Write(str("item info %d \"%s\" has no fuzzy weight\r\n"), cast(c_int, i), &ic.iteminfo[i].classname);
    }
    return index;
}

fn initLevelItemHeap() void {
    if (levelitemheap) |h| c.FreeMemory(h);
    levelitemheap = null;
    freelevelitems = null;
    const max_levelitems = toInt(c.LibVarValue(str("max_levelitems"), str("256")));
    // (with none, or none to be had, the C wrote before the block or to
    // address 0)
    if (max_levelitems <= 0) return;
    const size: u64 = cast(u64, max_levelitems) * @sizeOf(LevelItem);
    if (std.math.maxInt(c_int) < size) return;
    const heap: [*]LevelItem = @ptrCast(@alignCast(c.GetClearedMemory(cast(c_ulong, size)) orelse return));
    const n = cast(usize, max_levelitems);
    for (0..n - 1) |i| heap[i].next = &heap[i + 1];
    heap[n - 1].next = null;
    levelitemheap = heap;
    freelevelitems = &heap[0];
}

fn allocLevelItem() ?*LevelItem {
    const li = freelevelitems orelse {
        print(c.PRT_FATAL, "out of level items\n", .{});
        return null;
    };
    freelevelitems = li.next;
    li.* = std.mem.zeroes(LevelItem);
    return li;
}

fn freeLevelItem(li: *LevelItem) void {
    li.next = freelevelitems;
    freelevelitems = li;
}

fn addLevelItemToList(li: *LevelItem) void {
    if (levelitems) |l| l.prev = li;
    li.prev = null;
    li.next = levelitems;
    levelitems = li;
}

fn removeLevelItemFromList(li: *LevelItem) void {
    if (li.prev) |p| p.next = li.next else levelitems = li.next;
    if (li.next) |n| n.prev = li.prev;
}

fn freeInfoEntities() void {
    var ml = maplocations;
    while (ml) |m| {
        ml = m.next;
        c.FreeMemory(m);
    }
    maplocations = null;
    var cs = campspots;
    while (cs) |s| {
        cs = s.next;
        c.FreeMemory(s);
    }
    campspots = null;
}

fn initInfoEntities() void {
    var classname: [c.MAX_EPAIRKEY]u8 = undefined;
    freeInfoEntities();
    var numlocations: c_int = 0;
    var numcampspots: c_int = 0;
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (c.AAS_ValueForBSPEpairKey(ent, str("classname"), &classname, c.MAX_EPAIRKEY) == 0) continue;
        if (c.strcmp(&classname, "target_location") == 0) {
            const ml: *MapLocation = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(MapLocation))));
            _ = c.AAS_VectorForBSPEpairKey(ent, str("origin"), &ml.origin);
            _ = c.AAS_ValueForBSPEpairKey(ent, str("message"), &ml.name, ml.name.len);
            ml.areanum = c.AAS_PointAreaNum(&ml.origin);
            ml.next = maplocations;
            maplocations = ml;
            numlocations += 1;
        } else if (c.strcmp(&classname, "info_camp") == 0) {
            const cs: *CampSpot = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(CampSpot))));
            _ = c.AAS_VectorForBSPEpairKey(ent, str("origin"), &cs.origin);
            _ = c.AAS_ValueForBSPEpairKey(ent, str("message"), &cs.name, cs.name.len);
            _ = c.AAS_FloatForBSPEpairKey(ent, str("range"), &cs.range);
            _ = c.AAS_FloatForBSPEpairKey(ent, str("weight"), &cs.weight);
            _ = c.AAS_FloatForBSPEpairKey(ent, str("wait"), &cs.wait);
            _ = c.AAS_FloatForBSPEpairKey(ent, str("random"), &cs.random);
            cs.areanum = c.AAS_PointAreaNum(&cs.origin);
            if (cs.areanum == 0) {
                print(c.PRT_MESSAGE, "camp spot at %1.1f %1.1f %1.1f in solid\n", .{ @as(f64, cs.origin[0]), @as(f64, cs.origin[1]), @as(f64, cs.origin[2]) });
                c.FreeMemory(cs);
                continue;
            }
            cs.next = campspots;
            campspots = cs;
            numcampspots += 1;
        }
    }
    if (c.bot_developer != 0) {
        print(c.PRT_MESSAGE, "%d map locations\n", .{numlocations});
        print(c.PRT_MESSAGE, "%d camp spots\n", .{numcampspots});
    }
}

export fn BotInitLevelItems() void {
    var classname: [c.MAX_EPAIRKEY]u8 = undefined;
    var origin: [3]f32 = undefined;
    initInfoEntities();
    initLevelItemHeap();
    levelitems = null;
    numlevelitems = 0;
    const ic = itemconfig orelse return;
    if (c.AAS_Loaded() == 0) return;
    const items = ic.iteminfo[0..cast(usize, ic.numiteminfo)];
    for (items) |*ii| {
        if (ii.modelindex == 0) c.Log_Write(str("item %s has modelindex 0"), &ii.classname);
    }
    var ent = c.AAS_NextBSPEntity(0);
    while (ent != 0) : (ent = c.AAS_NextBSPEntity(ent)) {
        if (c.AAS_ValueForBSPEpairKey(ent, str("classname"), &classname, c.MAX_EPAIRKEY) == 0) continue;
        var spawnflags: c_int = 0;
        _ = c.AAS_IntForBSPEpairKey(ent, str("spawnflags"), &spawnflags);
        const i = for (items, 0..) |*ii, k| {
            if (c.strcmp(&classname, &ii.classname) == 0) break k;
        } else {
            c.Log_Write(str("entity %s unknown item\r\n"), &classname);
            continue;
        };
        const ii = &items[i];
        if (c.AAS_VectorForBSPEpairKey(ent, str("origin"), &origin) == 0) {
            print(c.PRT_ERROR, "item %s without origin\n", .{&classname});
            continue;
        }
        var goalareanum: c_int = 0;
        // a floating item, not in water and not near the ground: if it can
        // be reached from a jump pad, from there
        if (spawnflags & 1 != 0 and c.AAS_PointContents(&origin) & c.CONTENTS_WATER == 0) {
            var end = origin;
            end[2] -= 32;
            const trace = c.AAS_Trace(&origin, &ii.mins, &ii.maxs, &end, -1, c.CONTENTS_SOLID | c.CONTENTS_PLAYERCLIP);
            if (1 <= trace.fraction) {
                goalareanum = c.AAS_BestReachableFromJumpPadArea(&origin, &ii.mins, &ii.maxs);
                c.Log_Write(str("item %s reachable from jumppad area %d\r\n"), &ii.classname, goalareanum);
                if (goalareanum == 0) continue;
            }
        }
        const li = allocLevelItem() orelse return;
        numlevelitems += 1;
        li.number = numlevelitems;
        li.timeout = 0;
        li.entitynum = 0;
        li.flags = 0;
        var value: c_int = 0;
        _ = c.AAS_IntForBSPEpairKey(ent, str("notfree"), &value);
        if (value != 0) li.flags |= IFL_NOTFREE;
        _ = c.AAS_IntForBSPEpairKey(ent, str("notteam"), &value);
        if (value != 0) li.flags |= IFL_NOTTEAM;
        _ = c.AAS_IntForBSPEpairKey(ent, str("notsingle"), &value);
        if (value != 0) li.flags |= IFL_NOTSINGLE;
        _ = c.AAS_IntForBSPEpairKey(ent, str("notbot"), &value);
        if (value != 0) li.flags |= IFL_NOTBOT;
        if (c.strcmp(&classname, "item_botroam") == 0) {
            li.flags |= IFL_ROAM;
            _ = c.AAS_FloatForBSPEpairKey(ent, str("weight"), &li.weight);
        }
        if (spawnflags & 1 == 0) {
            if (c.AAS_DropToFloor(&origin, &ii.mins, &ii.maxs) == 0) {
                print(c.PRT_MESSAGE, "%s in solid at (%1.1f %1.1f %1.1f)\n", .{ &classname, @as(f64, origin[0]), @as(f64, origin[1]), @as(f64, origin[2]) });
            }
        }
        li.iteminfo = cast(c_int, i);
        li.origin = origin;
        if (goalareanum != 0) {
            li.goalareanum = goalareanum;
            li.goalorigin = origin;
        } else {
            li.goalareanum = c.AAS_BestReachableArea(&origin, &ii.mins, &ii.maxs, &li.goalorigin);
            if (li.goalareanum == 0) {
                print(c.PRT_MESSAGE, "%s not reachable for bots at (%1.1f %1.1f %1.1f)\n", .{ &classname, @as(f64, origin[0]), @as(f64, origin[1]), @as(f64, origin[2]) });
            }
        }
        addLevelItemToList(li);
    }
    print(c.PRT_MESSAGE, "found %d level items\n", .{numlevelitems});
}

export fn BotGoalName(number: c_int, name: [*c]u8, size: c_int) void {
    // (the C wrote before a buffer of no size)
    if (size <= 0) return;
    // (with no item config the C left the name as it was: the dumps logged
    // what was in their buffers)
    const ic = itemconfig orelse {
        name[0] = 0;
        return;
    };
    const n = cast(usize, size);
    var li = levelitems;
    while (li) |l| : (li = l.next) {
        if (l.number == number) {
            _ = c.strncpy(name, &ic.iteminfo[cast(usize, l.iteminfo)].name, n - 1);
            name[n - 1] = 0;
            return;
        }
    }
    name[0] = 0;
}

export fn BotResetAvoidGoals(goalstate: c_int) void {
    const gs = stateFromHandle(goalstate) orelse return;
    gs.avoidgoals = @splat(0);
    gs.avoidgoaltimes = @splat(0);
}

export fn BotDumpAvoidGoals(goalstate: c_int) void {
    var name: [32]u8 = undefined;
    const gs = stateFromHandle(goalstate) orelse return;
    for (gs.avoidgoals, gs.avoidgoaltimes) |number, t| {
        if (c.AAS_Time() <= t) {
            BotGoalName(number, &name, 32);
            c.Log_Write(str("avoid goal %s, number %d for %f seconds"), &name, number, @as(f64, t - c.AAS_Time()));
        }
    }
}

fn addToAvoidGoals(gs: *GoalState, number: c_int, avoidtime: f32) void {
    for (&gs.avoidgoals, &gs.avoidgoaltimes) |*n, *t| {
        if (n.* == number) {
            t.* = c.AAS_Time() + avoidtime;
            return;
        }
    }
    for (&gs.avoidgoals, &gs.avoidgoaltimes) |*n, *t| {
        if (t.* < c.AAS_Time()) {
            n.* = number;
            t.* = c.AAS_Time() + avoidtime;
            return;
        }
    }
}

export fn BotRemoveFromAvoidGoals(goalstate: c_int, number: c_int) void {
    const gs = stateFromHandle(goalstate) orelse return;
    for (gs.avoidgoals, &gs.avoidgoaltimes) |n, *t| {
        if (n == number and c.AAS_Time() <= t.*) {
            t.* = 0;
            return;
        }
    }
}

export fn BotAvoidGoalTime(goalstate: c_int, number: c_int) f32 {
    const gs = stateFromHandle(goalstate) orelse return 0;
    for (gs.avoidgoals, gs.avoidgoaltimes) |n, t| {
        if (n == number and c.AAS_Time() <= t) return t - c.AAS_Time();
    }
    return 0;
}

/// an item's avoid time: its respawn time, 30 seconds if none, 10 at least
fn respawnAvoidTime(ii: *const ItemInfo) f32 {
    var avoidtime = ii.respawntime;
    if (avoidtime == 0) avoidtime = AVOID_DEFAULT_TIME;
    if (avoidtime < AVOID_MINIMUM_TIME) avoidtime = AVOID_MINIMUM_TIME;
    return avoidtime;
}

export fn BotSetAvoidGoalTime(goalstate: c_int, number: c_int, avoidtime: f32) void {
    const gs = stateFromHandle(goalstate) orelse return;
    if (0 <= avoidtime or avoidtime != avoidtime) {
        addToAvoidGoals(gs, number, avoidtime);
        return;
    }
    const ic = itemconfig orelse return;
    var li = levelitems;
    while (li) |l| : (li = l.next) {
        if (l.number == number) {
            addToAvoidGoals(gs, number, respawnAvoidTime(&ic.iteminfo[cast(usize, l.iteminfo)]));
            return;
        }
    }
}

/// whether the game type leaves the item out
fn notInGame(li: *const LevelItem) bool {
    if (g_gametype == GT_SINGLE_PLAYER) return li.flags & IFL_NOTSINGLE != 0;
    if (GT_TEAM <= g_gametype) return li.flags & IFL_NOTTEAM != 0;
    return li.flags & IFL_NOTFREE != 0;
}

export fn BotGetLevelItemGoal(index: c_int, name: [*c]u8, goal: *c.bot_goal_t) c_int {
    const ic = itemconfig orelse return -1;
    var li = levelitems;
    if (0 <= index) {
        while (li) |l| : (li = l.next) {
            if (l.number == index) {
                li = l.next;
                break;
            }
        }
    }
    while (li) |l| : (li = l.next) {
        if (notInGame(l)) continue;
        if (l.flags & IFL_NOTBOT != 0) continue;
        const ii = &ic.iteminfo[cast(usize, l.iteminfo)];
        if (c.Q_stricmp(name, &ii.name) == 0) {
            goal.areanum = l.goalareanum;
            goal.origin = l.goalorigin;
            goal.entitynum = l.entitynum;
            goal.mins = ii.mins;
            goal.maxs = ii.maxs;
            goal.number = l.number;
            goal.flags = c.GFL_ITEM;
            if (l.timeout != 0) goal.flags |= c.GFL_DROPPED;
            return l.number;
        }
    }
    return -1;
}

export fn BotGetMapLocationGoal(name: [*c]u8, goal: *c.bot_goal_t) c_int {
    var ml = maplocations;
    while (ml) |m| : (ml = m.next) {
        if (c.Q_stricmp(&m.name, name) == 0) {
            goal.areanum = m.areanum;
            goal.origin = m.origin;
            goal.entitynum = 0;
            goal.mins = .{ -8, -8, -8 };
            goal.maxs = .{ 8, 8, 8 };
            return c.qtrue;
        }
    }
    return c.qfalse;
}

export fn BotGetNextCampSpotGoal(num_: c_int, goal: *c.bot_goal_t) c_int {
    const num: c_int = @max(num_, 0);
    var i: c_int = num;
    var cs = campspots;
    while (cs) |s| : (cs = s.next) {
        i -= 1;
        if (i < 0) {
            goal.areanum = s.areanum;
            goal.origin = s.origin;
            goal.entitynum = 0;
            goal.mins = .{ -8, -8, -8 };
            goal.maxs = .{ 8, 8, 8 };
            return num + 1;
        }
    }
    return 0;
}

fn moved(a: [3]f32, b: [3]f32) bool {
    return a[0] != b[0] or a[1] != b[1] or a[2] != b[2];
}

/// whether the entity is within 30 of the level item
fn near(li: *const LevelItem, entinfo: *const c.aas_entityinfo_t) bool {
    var dir: [3]f32 = undefined;
    for (0..3) |k| dir[k] = li.origin[k] - entinfo.origin[k];
    return c.VectorLength(&dir) < 30;
}

/// the level item at the entity's origin, its goal area found again
fn moveTo(li: *LevelItem, ii: *ItemInfo, entinfo: *const c.aas_entityinfo_t) void {
    if (!moved(entinfo.origin, li.origin)) return;
    li.origin = entinfo.origin;
    li.goalareanum = c.AAS_BestReachableArea(&li.origin, &ii.mins, &ii.maxs, &li.goalorigin);
}

export fn BotUpdateEntityItems() void {
    // the items that time out, out
    var li = levelitems;
    while (li) |l| {
        li = l.next;
        if (l.timeout != 0 and l.timeout < c.AAS_Time()) {
            removeLevelItemFromList(l);
            freeLevelItem(l);
        }
    }
    const ic = itemconfig orelse return;
    var entinfo: c.aas_entityinfo_t = undefined;
    var ent = c.AAS_NextEntity(0);
    while (ent != 0) : (ent = c.AAS_NextEntity(ent)) {
        if (c.AAS_EntityType(ent) != ET_ITEM) continue;
        const modelindex = c.AAS_EntityModelindex(ent);
        if (modelindex == 0) continue;
        c.AAS_EntityInfo(ent, &entinfo);
        // still moving
        if (moved(entinfo.origin, entinfo.lastvisorigin)) continue;
        // a level item of the entity already: if of another model the
        // entity is used again, and the item is out
        var found = false;
        li = levelitems;
        while (li) |l| : (li = l.next) {
            if (l.entitynum == 0 or l.entitynum != ent) continue;
            const ii = &ic.iteminfo[cast(usize, l.iteminfo)];
            if (ii.modelindex != modelindex) {
                removeLevelItemFromList(l);
                freeLevelItem(l);
            } else {
                moveTo(l, ii, &entinfo);
                found = true;
            }
            break;
        }
        if (found) continue;
        // a level item of no entity, of the same model and near
        li = levelitems;
        while (li) |l| : (li = l.next) {
            if (l.entitynum != 0) continue;
            if (notInGame(l)) continue;
            const ii = &ic.iteminfo[cast(usize, l.iteminfo)];
            if (ii.modelindex == modelindex and near(l, &entinfo)) {
                l.entitynum = ent;
                moveTo(l, ii, &entinfo);
                found = true;
                break;
            }
        }
        if (found) continue;
        // a new level item, if the model is a known item's
        const items = ic.iteminfo[0..cast(usize, ic.numiteminfo)];
        const i = for (items, 0..) |*ii, k| {
            if (ii.modelindex == modelindex) break k;
        } else continue;
        const l = allocLevelItem() orelse continue;
        l.entitynum = ent;
        l.number = numlevelitems + ent;
        l.iteminfo = cast(c_int, i);
        l.origin = entinfo.origin;
        l.goalareanum = c.AAS_BestReachableArea(&l.origin, &items[i].mins, &items[i].maxs, &l.goalorigin);
        // never one dropped into a jump pad
        if (c.AAS_AreaJumpPad(l.goalareanum) != 0) {
            freeLevelItem(l);
            continue;
        }
        // dropped items go after 30 seconds
        l.timeout = c.AAS_Time() + 30;
        addLevelItemToList(l);
    }
}

export fn BotDumpGoalStack(goalstate: c_int) void {
    var name: [32]u8 = undefined;
    const gs = stateFromHandle(goalstate) orelse return;
    var i: c_int = 1;
    while (i <= gs.goalstacktop) : (i += 1) {
        BotGoalName(gs.goalstack[cast(usize, i)].number, &name, 32);
        c.Log_Write(str("%d: %s"), i, &name);
    }
}

export fn BotPushGoal(goalstate: c_int, goal: *const c.bot_goal_t) void {
    const gs = stateFromHandle(goalstate) orelse return;
    if (c.MAX_GOALSTACK - 1 <= gs.goalstacktop) {
        print(c.PRT_ERROR, "goal heap overflow\n", .{});
        BotDumpGoalStack(goalstate);
        return;
    }
    gs.goalstacktop += 1;
    gs.goalstack[cast(usize, gs.goalstacktop)] = goal.*;
}

export fn BotPopGoal(goalstate: c_int) void {
    const gs = stateFromHandle(goalstate) orelse return;
    if (0 < gs.goalstacktop) gs.goalstacktop -= 1;
}

export fn BotEmptyGoalStack(goalstate: c_int) void {
    const gs = stateFromHandle(goalstate) orelse return;
    gs.goalstacktop = 0;
}

export fn BotGetTopGoal(goalstate: c_int, goal: *c.bot_goal_t) c_int {
    const gs = stateFromHandle(goalstate) orelse return c.qfalse;
    if (gs.goalstacktop == 0) return c.qfalse;
    goal.* = gs.goalstack[cast(usize, gs.goalstacktop)];
    return c.qtrue;
}

export fn BotGetSecondGoal(goalstate: c_int, goal: *c.bot_goal_t) c_int {
    const gs = stateFromHandle(goalstate) orelse return c.qfalse;
    if (gs.goalstacktop <= 1) return c.qfalse;
    goal.* = gs.goalstack[cast(usize, gs.goalstacktop - 1)];
    return c.qtrue;
}

/// the area the bot is in, or the last one it was in with reachabilities
fn botArea(gs: *GoalState, origin: [*c]f32) c_int {
    var areanum = c.BotReachabilityArea(origin, gs.client);
    if (areanum == 0 or c.AAS_AreaReachability(areanum) == 0) areanum = gs.lastreachabilityarea;
    gs.lastreachabilityarea = areanum;
    return areanum;
}

/// the weight of the level item, before its travel time; null when it
/// isn't to be gone for
fn itemWeight(gs: *GoalState, ic: *ItemConfig, li: *const LevelItem, inventory: [*c]c_int) ?f32 {
    if (notInGame(li)) return null;
    if (li.flags & IFL_NOTBOT != 0) return null;
    if (li.goalareanum == 0) return null;
    // (items that never spawned into the game)
    if (li.entitynum == 0 and li.flags & IFL_ROAM == 0) return null;
    const ii = &ic.iteminfo[cast(usize, li.iteminfo)];
    const weightnum = gs.itemweightindex.?[cast(usize, ii.number)];
    if (weightnum < 0) return null;
    // (undecided: be_interface.h has RANDOMIZE, which the C has as
    // UNDECIDEDFUZZY; a balance's weight is a random one between its ends)
    var weight = c.FuzzyWeightUndecided(inventory, gs.itemweightconfig, weightnum);
    // dropped items more attractive
    if (li.timeout != 0) weight += droppedweight.?.value;
    if (li.flags & IFL_ROAM != 0) weight *= li.weight;
    return weight;
}

/// the weight over the travel time, in double as the C has it
fn overTime(weight: f32, t: c_int) f32 {
    return cast(f32, @as(f64, weight) / (@as(f64, cast(f32, t)) * TRAVELTIME_SCALE));
}

/// the goal of the level item pushed, and avoided for a while
fn pushItemGoal(goalstate: c_int, gs: *GoalState, ic: *ItemConfig, best: *const LevelItem) void {
    const ii = &ic.iteminfo[cast(usize, best.iteminfo)];
    var goal = std.mem.zeroes(c.bot_goal_t);
    goal.origin = best.goalorigin;
    goal.mins = ii.mins;
    goal.maxs = ii.maxs;
    goal.areanum = best.goalareanum;
    goal.entitynum = best.entitynum;
    goal.number = best.number;
    goal.flags = c.GFL_ITEM;
    if (best.timeout != 0) goal.flags |= c.GFL_DROPPED;
    if (best.flags & IFL_ROAM != 0) goal.flags |= c.GFL_ROAM;
    goal.iteminfo = best.iteminfo;
    const avoidtime: f32 = if (best.timeout != 0) AVOID_DROPPED_TIME else respawnAvoidTime(ii);
    addToAvoidGoals(gs, best.number, avoidtime);
    BotPushGoal(goalstate, &goal);
}

/// whether the item won't have respawned when the bot gets there
fn avoided(goalstate: c_int, li: *const LevelItem, t: c_int) bool {
    const avoidtime = BotAvoidGoalTime(goalstate, li.number);
    return 0 < @as(f64, avoidtime) - cast(f64, t) * 0.009;
}

export fn BotChooseLTGItem(goalstate: c_int, origin: [*c]f32, inventory: [*c]c_int, travelflags: c_int) c_int {
    const gs = stateFromHandle(goalstate) orelse return c.qfalse;
    if (gs.itemweightconfig == null) return c.qfalse;
    const areanum = botArea(gs, origin);
    if (areanum == 0) return c.qfalse;
    const ic = itemconfig orelse return c.qfalse;
    var bestweight: f32 = 0;
    var bestitem: ?*LevelItem = null;
    var li = levelitems;
    while (li) |l| : (li = l.next) {
        var weight = itemWeight(gs, ic, l, inventory) orelse continue;
        if (!(0 < weight)) continue;
        const t = c.AAS_AreaTravelTimeToGoalArea(areanum, origin, l.goalareanum, travelflags);
        if (t <= 0) continue;
        if (avoided(goalstate, l, t)) continue;
        weight = overTime(weight, t);
        if (bestweight < weight) {
            bestweight = weight;
            bestitem = l;
        }
    }
    pushItemGoal(goalstate, gs, ic, bestitem orelse return c.qfalse);
    return c.qtrue;
}

export fn BotChooseNBGItem(goalstate: c_int, origin: [*c]f32, inventory: [*c]c_int, travelflags: c_int, ltg: ?*c.bot_goal_t, maxtime: f32) c_int {
    const gs = stateFromHandle(goalstate) orelse return c.qfalse;
    if (gs.itemweightconfig == null) return c.qfalse;
    const areanum = botArea(gs, origin);
    if (areanum == 0) return c.qfalse;
    const ltg_time = if (ltg) |g| c.AAS_AreaTravelTimeToGoalArea(areanum, origin, g.areanum, travelflags) else 99999;
    const ic = itemconfig orelse return c.qfalse;
    var bestweight: f32 = 0;
    var bestitem: ?*LevelItem = null;
    var li = levelitems;
    while (li) |l| : (li = l.next) {
        var weight = itemWeight(gs, ic, l, inventory) orelse continue;
        if (!(0 < weight)) continue;
        var t = c.AAS_AreaTravelTimeToGoalArea(areanum, origin, l.goalareanum, travelflags);
        if (t <= 0 or !(cast(f32, t) < maxtime)) continue;
        if (avoided(goalstate, l, t)) continue;
        weight = overTime(weight, t);
        if (bestweight < weight) {
            // the travel from the item to the long term goal no longer than
            // from here
            t = 0;
            if (ltg) |g| {
                if (l.timeout == 0) t = c.AAS_AreaTravelTimeToGoalArea(l.goalareanum, &l.goalorigin, g.areanum, travelflags);
            }
            if (t <= ltg_time) {
                bestweight = weight;
                bestitem = l;
            }
        }
    }
    pushItemGoal(goalstate, gs, ic, bestitem orelse return c.qfalse);
    return c.qtrue;
}

export fn BotTouchingGoal(origin: [*c]const f32, goal: *const c.bot_goal_t) c_int {
    var boxmins: [3]f32 = undefined;
    var boxmaxs: [3]f32 = undefined;
    c.AAS_PresenceTypeBoundingBox(c.PRESENCE_NORMAL, &boxmins, &boxmaxs);
    for (0..3) |i| {
        // (the C's safety margins are 0)
        const absmins = (goal.mins[i] - boxmaxs[i]) + goal.origin[i] - 0;
        const absmaxs = (goal.maxs[i] - boxmins[i]) + goal.origin[i] - 0;
        if (origin[i] < absmins or absmaxs < origin[i]) return c.qfalse;
    }
    return c.qtrue;
}

export fn BotItemGoalInVisButNotVisible(viewer: c_int, eye: [*c]f32, viewangles: [*c]f32, goal: *const c.bot_goal_t) c_int {
    _ = viewangles;
    var entinfo: c.aas_entityinfo_t = undefined;
    var middle: [3]f32 = undefined;
    if (goal.flags & c.GFL_ITEM == 0) return c.qfalse;
    // (the C took mins + mins)
    for (0..3) |i| middle[i] = goal.origin[i] + cast(f32, @as(f64, goal.mins[i] + goal.maxs[i]) * 0.5);
    const trace = c.AAS_Trace(eye, null, null, &middle, viewer, c.CONTENTS_SOLID);
    if (1 <= trace.fraction) {
        if (goal.entitynum <= 0) return c.qfalse;
        c.AAS_EntityInfo(goal.entitynum, &entinfo);
        // (entities are sometimes not updated)
        if (@as(f64, entinfo.ltime) < @as(f64, c.AAS_Time()) - 0.5) return c.qtrue;
    }
    return c.qfalse;
}

export fn BotResetGoalState(goalstate: c_int) void {
    const gs = stateFromHandle(goalstate) orelse return;
    gs.goalstack = std.mem.zeroes(@TypeOf(gs.goalstack));
    gs.goalstacktop = 0;
    BotResetAvoidGoals(goalstate);
}

fn freeItemWeights(gs: *GoalState) void {
    // (the C kept them, freed, to be freed again)
    if (gs.itemweightconfig) |w| c.FreeWeightConfig(w);
    gs.itemweightconfig = null;
    if (gs.itemweightindex) |x| c.FreeMemory(x);
    gs.itemweightindex = null;
}

export fn BotLoadItemWeights(goalstate: c_int, filename: [*c]u8) c_int {
    const gs = stateFromHandle(goalstate) orelse return c.BLERR_CANNOTLOADITEMWEIGHTS;
    // (the C lost those loaded before)
    freeItemWeights(gs);
    gs.itemweightconfig = c.ReadWeightConfig(filename) orelse {
        print(c.PRT_FATAL, "couldn't load weights\n", .{});
        return c.BLERR_CANNOTLOADITEMWEIGHTS;
    };
    const ic = itemconfig orelse return c.BLERR_CANNOTLOADITEMWEIGHTS;
    gs.itemweightindex = itemWeightIndex(gs.itemweightconfig.?, ic);
    return c.BLERR_NOERROR;
}

export fn BotFreeItemWeights(goalstate: c_int) void {
    freeItemWeights(stateFromHandle(goalstate) orelse return);
}

export fn BotAllocGoalState(client: c_int) c_int {
    for (botgoalstates[1..], 1..) |*s, i| {
        if (s.* == null) {
            const gs: *GoalState = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(GoalState))));
            gs.client = client;
            s.* = gs;
            return cast(c_int, i);
        }
    }
    return 0;
}

export fn BotFreeGoalState(handle: c_int) void {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        print(c.PRT_FATAL, "goal state handle %d out of range\n", .{handle});
        return;
    }
    const gs = botgoalstates[cast(usize, handle)] orelse {
        print(c.PRT_FATAL, "invalid goal state handle %d\n", .{handle});
        return;
    };
    freeItemWeights(gs);
    c.FreeMemory(gs);
    botgoalstates[cast(usize, handle)] = null;
}

export fn BotSetupGoalAI() c_int {
    g_gametype = toInt(c.LibVarValue(str("g_gametype"), str("0")));
    const filename = c.LibVarString(str("itemconfig"), str("items.c"));
    itemconfig = loadItemConfig(filename);
    if (itemconfig == null) {
        print(c.PRT_FATAL, "couldn't load item config\n", .{});
        return c.BLERR_CANNOTLOADITEMCONFIG;
    }
    droppedweight = c.LibVar(str("droppedweight"), str("1000"));
    return c.BLERR_NOERROR;
}

export fn BotShutdownGoalAI() void {
    if (itemconfig) |ic| c.FreeMemory(ic);
    itemconfig = null;
    if (levelitemheap) |h| c.FreeMemory(h);
    levelitemheap = null;
    freelevelitems = null;
    levelitems = null;
    numlevelitems = 0;
    freeInfoEntities();
    for (botgoalstates[1..], 1..) |s, i| {
        if (s != null) BotFreeGoalState(cast(c_int, i));
    }
}
