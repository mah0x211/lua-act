/**
 *  Copyright (C) 2026 Masatoshi Fukunaga
 *
 *  Permission is hereby granted, free of charge, to any person obtaining a copy
 *  of this software and associated documentation files (the "Software"), to
 *  deal in the Software without restriction, including without limitation the
 *  rights to use, copy, modify, merge, publish, distribute, sublicense, and/or
 *  sell copies of the Software, and to permit persons to whom the Software is
 *  furnished to do so, subject to the following conditions:
 *
 *  The above copyright notice and this permission notice shall be included in
 *  all copies or substantial portions of the Software.
 *
 *  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 *  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 *  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
 *  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 *  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 *  FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 *  IN THE SOFTWARE.
 */

#include <math.h>
#include <stdint.h>
#include <string.h>
// depend
#include "lauxhlib.h"
// lua
#include <lauxlib.h>

#define MODULE_MT "act.timewheel"

// number of ticks per second
#define HZ         1000
// each level has 64 slots, and a slot of the level n has 64^n ticks
#define SLOT_BITS  6
#define NSLOT      (1 << SLOT_BITS)
#define SLOT_MASK  (NSLOT - 1)
#define NLEVEL     6
// the list heads of all slots are placed at the beginning of the nodes
#define NHEAD      (NLEVEL * NSLOT)
#define NNODE_INIT 64
#define NNODE_MAX  (INT32_MAX / 2)
// upper limit of ticks to avoid integer overflow
#define TICK_MAX   ((uint64_t)1 << 62)
#define WAKE_NONE  UINT64_MAX
#define NOT_FOUND  (-1)

// indexes of the uservalue table
#define UV_ITEMS   1 // node index -> item
#define UV_INDEXES 2 // item -> node index
#define UV_NODES   3 // userdata that holds the nodes

typedef struct {
    // tick at which the item expires
    uint64_t tick;
    // circular doubly linked list. next is also used for the free list
    int32_t prev;
    int32_t next;
    // level in which the node is placed
    int32_t level;
} node_t;

/**
 * hierarchical timing wheel
 *
 * deadlines are rounded up to a tick (1 ms). a node is placed in the level
 * determined by the remaining ticks, and moved to a lower level when the start
 * of its slot is reached. a node with a deadline beyond the range of the wheel
 * (about 2.2 years) stays in the highest level until it falls within the range.
 *
 * the items and the nodes are held by the uservalue so that all of them are
 * managed by the garbage collector.
 */
typedef struct {
    // time of the tick 0
    double base;
    // current tick
    uint64_t tick;
    // no slot has to be processed before this tick
    uint64_t wake;
    // number of nodes in each level
    int32_t counts[NLEVEL];
    // number of items
    int32_t nitem;
    // number of nodes that have been used at least once, including heads
    int32_t nused;
    int32_t capacity;
    // first index of the free list
    int32_t free;
    node_t *nodes;
} timewheel_t;

/**
 * convert the ticks since the epoch of the clock to the ticks since the base
 */
static inline uint64_t ticks_since_base(timewheel_t *w, double ticks)
{
    ticks -= w->base;
    if (ticks <= 0) {
        return 0;
    } else if (ticks >= (double)TICK_MAX) {
        return TICK_MAX;
    }
    return (uint64_t)ticks;
}

static inline int32_t slot_head(int level, uint64_t pos)
{
    return level * NSLOT + (int32_t)(pos & SLOT_MASK);
}

/**
 * convert the node index to the index of the items table that starts from 1
 */
static inline int item_index(int32_t idx)
{
    return idx - NHEAD + 1;
}

/**
 * push the i-th value of the uservalue table
 */
static inline void push_uservalue(lua_State *L, int i)
{
#if LUA_VERSION_NUM >= 502
    lua_getuservalue(L, 1);
#else
    lua_getfenv(L, 1);
#endif
    lua_rawgeti(L, -1, i);
    lua_replace(L, -2);
}

/**
 * place a node in the slot determined by the remaining ticks
 */
static void place_node(timewheel_t *w, int32_t idx)
{
    node_t *nodes   = w->nodes;
    node_t *node    = nodes + idx;
    // the expired node is placed in the current slot
    uint64_t tick   = (node->tick > w->tick) ? node->tick : w->tick;
    uint64_t remain = tick - w->tick;
    int level       = 0;

    while (level < NLEVEL - 1 && remain >> (SLOT_BITS * (level + 1))) {
        level++;
    }

    // append to the list
    uint64_t pos     = tick >> (SLOT_BITS * level);
    int32_t head     = slot_head(level, pos);
    int32_t prev     = nodes[head].prev;
    node->level      = level;
    node->prev       = prev;
    node->next       = head;
    nodes[prev].next = idx;
    nodes[head].prev = idx;
    w->counts[level] += 1;

    // the slot must be processed at the start of it
    uint64_t wake = pos << (SLOT_BITS * level);
    if (wake < w->wake) {
        w->wake = wake;
    }
}

/**
 * detach a node from the list and add it to the free list
 */
static void release_node(timewheel_t *w, int32_t idx)
{
    node_t *nodes = w->nodes;
    node_t *node  = nodes + idx;

    nodes[node->prev].next = node->next;
    nodes[node->next].prev = node->prev;
    w->counts[node->level] -= 1;
    w->nitem -= 1;
    node->next = w->free;
    w->free    = idx;
}

/**
 * move all nodes in the current slot of the level to the lower levels
 */
static void cascade(timewheel_t *w, int level)
{
    node_t *nodes = w->nodes;
    int32_t head  = slot_head(level, w->tick >> (SLOT_BITS * level));
    int32_t idx   = nodes[head].next;

    // empty the slot before placing the nodes, because a node of the highest
    // level may be placed in the same slot. the last node still refers to the
    // head, and it is used as a terminator.
    nodes[head].prev = head;
    nodes[head].next = head;
    while (idx != head) {
        int32_t next = nodes[idx].next;
        w->counts[level] -= 1;
        place_node(w, idx);
        idx = next;
    }
}

/**
 * find the start tick of the earliest slot that is not empty
 */
static uint64_t find_wake(timewheel_t *w)
{
    uint64_t wake = WAKE_NONE;

    for (int level = 0; level < NLEVEL; level++) {
        if (w->counts[level] == 0) {
            continue;
        }

        uint64_t pos = w->tick >> (SLOT_BITS * level);
        // the current slot is already processed, so if it is not empty, its
        // nodes are for the next round.
        for (int i = 1; i <= NSLOT; i++) {
            uint64_t tick = (pos + i) << (SLOT_BITS * level);
            if (tick >= wake) {
                // a lower level has an earlier slot
                break;
            }
            int32_t head = slot_head(level, pos + i);
            if (w->nodes[head].next != head) {
                wake = tick;
                break;
            }
        }
    }
    return wake;
}

/**
 * get the node index of the item from the indexes table at the top of the stack
 */
static inline int32_t find_item(lua_State *L, int item)
{
    int32_t idx = NOT_FOUND;

    lua_pushvalue(L, item);
    lua_rawget(L, -2);
    if (!lua_isnil(L, -1)) {
        idx = (int32_t)lua_tointeger(L, -1);
    }
    lua_pop(L, 1);
    return idx;
}

static int len_lua(lua_State *L)
{
    timewheel_t *w = luaL_checkudata(L, 1, MODULE_MT);
    lua_pushinteger(L, w->nitem);
    return 1;
}

/**
 * return the number of seconds until the expire method should be called, or nil
 * if no item is registered. it may be earlier than the earliest deadline.
 */
static int next_lua(lua_State *L)
{
    timewheel_t *w = luaL_checkudata(L, 1, MODULE_MT);
    lua_Number now = lauxh_checkfinite(L, 2);

    if (w->nitem == 0) {
        lua_pushnil(L);
        return 1;
    }

    double sec = (w->base + (double)w->wake) / HZ - now;
    lua_pushnumber(L, sec > 0 ? sec : 0);
    return 1;
}

/**
 * remove the expired items and append them to the list, and return the number
 * of them
 */
static int expire_lua(lua_State *L)
{
    timewheel_t *w  = luaL_checkudata(L, 1, MODULE_MT);
    lua_Number now  = lauxh_checkfinite(L, 2);
    uint64_t target = ticks_since_base(w, floor(now * HZ));
    int len         = 0;
    int n           = 0;

    lauxh_checktable(L, 3);
    lua_settop(L, 3);
    len = (int)lauxh_rawlen(L, 3);
    if (w->wake <= target) {
        push_uservalue(L, UV_ITEMS);
        push_uservalue(L, UV_INDEXES);
    }

    while (w->wake <= target) {
        if (w->wake > w->tick) {
            w->tick = w->wake;
        }

        // move nodes to the lower levels at the start of the slot
        for (int level = NLEVEL - 1; level > 0; level--) {
            uint64_t mask = ((uint64_t)1 << (SLOT_BITS * level)) - 1;
            if (w->counts[level] && (w->tick & mask) == 0) {
                cascade(w, level);
            }
        }

        int32_t head = slot_head(0, w->tick);
        int32_t idx  = w->nodes[head].next;
        while (idx != head) {
            // NOTE: the node must be released after the item is appended to the
            // list, because lua_rawseti may throw a memory error.
            lua_rawgeti(L, 4, item_index(idx));
            lua_pushvalue(L, -1);
            lua_rawseti(L, 3, len + n + 1);
            lua_pushnil(L);
            lua_rawset(L, 5);
            lua_pushnil(L);
            lua_rawseti(L, 4, item_index(idx));
            release_node(w, idx);
            n++;
            idx = w->nodes[head].next;
        }
        w->wake = find_wake(w);
    }

    if (target > w->tick) {
        w->tick = target;
    }
    lua_pushinteger(L, n);
    return 1;
}

/**
 * remove an item, and return false if the item is not registered
 */
static int remove_lua(lua_State *L)
{
    timewheel_t *w = luaL_checkudata(L, 1, MODULE_MT);
    int32_t idx    = NOT_FOUND;

    luaL_checkany(L, 2);
    lua_settop(L, 2);
    push_uservalue(L, UV_INDEXES);
    idx = find_item(L, 2);
    if (idx == NOT_FOUND) {
        lua_pushboolean(L, 0);
        return 1;
    }

    lua_pushvalue(L, 2);
    lua_pushnil(L);
    lua_rawset(L, 3);
    push_uservalue(L, UV_ITEMS);
    lua_pushnil(L);
    lua_rawseti(L, 4, item_index(idx));
    release_node(w, idx);
    // NOTE: the wake is not updated here to avoid searching the slots each
    // time. it is updated when the current wake is reached.
    if (w->nitem == 0) {
        w->wake = WAKE_NONE;
    }

    lua_pushboolean(L, 1);
    return 1;
}

/**
 * allocate the nodes as a userdata and set it to the uservalue table at the
 * specified index of the stack
 */
static void alloc_nodes(lua_State *L, int uv, timewheel_t *w, int32_t capacity)
{
    node_t *nodes = lua_newuserdata(L, sizeof(node_t) * (size_t)capacity);

    if (w->nused) {
        memcpy(nodes, w->nodes, sizeof(node_t) * (size_t)w->nused);
    }
    // the old nodes are released by replacing the reference
    lua_rawseti(L, uv, UV_NODES);
    w->nodes    = nodes;
    w->capacity = capacity;
}

/**
 * add an item that expires at the deadline
 */
static int add_lua(lua_State *L)
{
    timewheel_t *w      = luaL_checkudata(L, 1, MODULE_MT);
    lua_Number deadline = 0;
    int32_t idx         = 0;

    luaL_argcheck(L, !lua_isnoneornil(L, 2), 2, "item must not be nil");
    deadline = lauxh_checkfinite(L, 3);
    lua_settop(L, 2);
    push_uservalue(L, UV_INDEXES);
    luaL_argcheck(L, find_item(L, 2) == NOT_FOUND, 2,
                  "item is already registered");

    idx = w->free;
    if (idx == NOT_FOUND) {
        if (w->nused == w->capacity) {
            if (w->capacity > NNODE_MAX) {
                return luaL_error(L, "too many items");
            }
#if LUA_VERSION_NUM >= 502
            lua_getuservalue(L, 1);
#else
            lua_getfenv(L, 1);
#endif
            alloc_nodes(L, 4, w, w->capacity * 2);
            lua_pop(L, 1);
        }
        idx = w->nused;
    }

    // NOTE: the state of the wheel must be changed after setting the item to
    // the tables, because these functions may throw an error.
    push_uservalue(L, UV_ITEMS);
    lua_pushvalue(L, 2);
    lua_rawseti(L, 4, item_index(idx));
    lua_pushvalue(L, 2);
    lua_pushinteger(L, idx);
    lua_rawset(L, 3);

    if (idx == w->free) {
        w->free = w->nodes[idx].next;
    } else {
        w->nused += 1;
    }
    w->nitem += 1;
    w->nodes[idx].tick = ticks_since_base(w, ceil(deadline * HZ));
    place_node(w, idx);
    return 0;
}

static int tostring_lua(lua_State *L)
{
    lua_pushfstring(L, MODULE_MT ": %p", lua_touserdata(L, 1));
    return 1;
}

static int new_lua(lua_State *L)
{
    lua_Number now = lauxh_checkfinite(L, 1);
    timewheel_t *w = NULL;

    lua_settop(L, 1);
    w  = lua_newuserdata(L, sizeof(timewheel_t));
    *w = (timewheel_t){
        .base = floor(now * HZ),
        .wake = WAKE_NONE,
        .free = NOT_FOUND,
    };

    lua_createtable(L, 3, 0);
    lua_newtable(L);
    lua_rawseti(L, 3, UV_ITEMS);
    lua_newtable(L);
    lua_rawseti(L, 3, UV_INDEXES);
    alloc_nodes(L, 3, w, NHEAD + NNODE_INIT);
    for (int32_t i = 0; i < NHEAD; i++) {
        w->nodes[i] = (node_t){
            .prev = i,
            .next = i,
        };
    }
    w->nused = NHEAD;
#if LUA_VERSION_NUM >= 502
    lua_setuservalue(L, 2);
#else
    lua_setfenv(L, 2);
#endif
    lauxh_setmetatable(L, MODULE_MT);
    return 1;
}

LUALIB_API int luaopen_act_timewheel(lua_State *L)
{
    struct luaL_Reg mmethod[] = {
        {"__tostring", tostring_lua},
        {"__len",      len_lua     },
        {NULL,         NULL        }
    };
    struct luaL_Reg method[] = {
        {"add",    add_lua   },
        {"remove", remove_lua},
        {"expire", expire_lua},
        {"next",   next_lua  },
        {"len",    len_lua   },
        {NULL,     NULL      }
    };

    // create table __metatable
    luaL_newmetatable(L, MODULE_MT);
    // metamethods
    for (struct luaL_Reg *ptr = mmethod; ptr->name; ptr++) {
        lauxh_pushfn2tbl(L, ptr->name, ptr->func);
    }
    lua_newtable(L);
    for (struct luaL_Reg *ptr = method; ptr->name; ptr++) {
        lauxh_pushfn2tbl(L, ptr->name, ptr->func);
    }
    lua_setfield(L, -2, "__index");
    lua_pop(L, 1);

    // add new function
    lua_pushcfunction(L, new_lua);
    return 1;
}
