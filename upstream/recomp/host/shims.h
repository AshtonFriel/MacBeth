#pragma once
#include "host.h"

typedef struct { const char *name; ShimFn fn; } Shim;
typedef struct { const Shim *list; int count; } ShimTable;
#define SHIM(n) static void n##_(CPU *c)
#define E(n) { #n, n##_ },
#define SHIM_TABLE(var, ...) static const Shim var##_list[] = { __VA_ARGS__ }; \
    const ShimTable var = { var##_list, (int)(sizeof var##_list / sizeof *var##_list) };

extern _Thread_local uint32_t host_last_error;
#define SETERR(e) (host_last_error = (e))

// Windows path -> host path (backslashes, drive letters, the game root)
void host_path(const char *win, char *out, size_t n);

// Native mod manager, stage 1: a read overlay over Data/ plus a write redirect into the
// manager's overwrite directory. Configuration is expected before the game starts.
void host_path_for_write(const char *win, char *out, size_t n);   // same, but Data/ writes land in overwrite
void host_vfs_clear(void);                                        // drop every overlay setting
void host_vfs_add_mod_dir(const char *abs_dir);                   // ascending priority (last added wins)
void host_vfs_set_overwrite_dir(const char *abs_dir);
void host_vfs_set_plugin_order(const char *const *names, int count);   // plugin basenames, load order
void host_vfs_set_loose_newer(int enabled);                       // loose mod files outrank vanilla BSAs
// UTF-16 guest string helpers
void w2a(uint32_t w, char *out, size_t n);
uint32_t wlen(uint32_t w);

// handles
enum { H_FILE = 1, H_FIND, H_EVENT, H_SEMA, H_MUTEX, H_THREAD };
uint32_t handle_new(int type, void *obj);
void *handle_get(uint32_t h, int type);
// handle_get, then ref(obj) while the table lock is held: the object cannot be closed in between
void *handle_get_ref(uint32_t h, int type, void (*ref)(void *obj));
void file_close_obj(void *obj);    // handle_close of an H_FILE: drops the table's reference
int handle_type(uint32_t h);
void handle_close(uint32_t h);
