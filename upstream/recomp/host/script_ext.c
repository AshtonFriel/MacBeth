#include <ctype.h>
#include <dirent.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include "host.h"
#include "input.h"
#include "script_bridge.h"
#include "script_ext.h"

extern void input_set_scancode_disabled(int sc, int disabled);
extern int input_is_scancode_disabled(int sc);
extern void input_script_tap_scancode(int sc);
extern void input_script_hold_scancode(int sc);
extern void input_script_release_scancode(int sc);
extern int input_is_script_held(int sc);
extern void input_script_reset_overrides(void);

// Relocated ScriptCommands bounds read by patched generated TUs.
// Initialized to vanilla FNV defaults so unpatched builds and FNV_SCRIPT_EXT=0 stay identical.
uint32_t host_script_cmd_base = 0x01190910u;
uint32_t host_script_cmd_max_opcode = 0x1280u;
uint32_t host_script_cmd_count = 0x280u;

enum {
    CMD_SIZE = 0x28,
    PARAM_SIZE = 12,
    FNV_OPCODE_BASE = 0x1000u,
    FNV_VANILLA_SCRIPT_BASE = 0x01190910u,
    FNV_VANILLA_SCRIPT_COUNT = 0x280u,
    FNV_VANILLA_CONSOLE_BASE = 0x0118e8e0u,
    FNV_VANILLA_CONSOLE_COUNT = 205u,
    EXT_TABLE_COUNT = 0x3000u,
    FNV_DEFAULT_PARSE_FN = 0x005b1ba0u,
    FNV_EXTRACT_ARGS_FN = 0x005accb0u,
    FNV_CONSOLE_PRINT_FN = 0x00703c00u,
    FNV_LOOKUP_FORM_FN = 0x004839c0u,
    FNV_INPUT_GLOBALS_PTR = 0x011f35ccu,
    FNV_INI_GET_FN = 0x0044f560u,
    FNV_INI_PREF_GET_FN = 0x004de490u,
    FNV_SETTING_LOOKUP_FN = 0x005e02b0u,
    FNV_DATA_HANDLER_PTR = 0x011c3f2cu,
    FNV_MENU_TABLE_PTR = 0x011f350cu,
    FNV_MENU_TABLE_COUNT_PTR = 0x011f3512u,
    FNV_TILE_TRAIT_ID_FN = 0x00a01860u,
    FNV_TILE_GET_VALUE_FN = 0x00a00f30u,
    FNV_TILE_SET_FLOAT_FN = 0x00a012d0u,
    FNV_TILE_SET_STRING_FN = 0x00a01350u,
    FNV_GET_FULLNAME_FN = 0x00482720u,
    FNV_GET_CONTAINER_FN = 0x0055d310u,
    FNV_GET_CONTAINER_CHANGES_FN = 0x004bf220u,
    FNV_RTDYNAMIC_CAST_FN = 0x00ec43fbu,
    FNV_RTTI_TESFORM = 0x01183128u,
    FNV_RTTI_TESVALUEFORM = 0x01186b6cu,
    FNV_NUM_CONTROLS = 28,
    FNV_FORM_TYPE_REFR = 61,
    FNV_INVALID_TRAIT_ID = 0x80000000u,
};

enum {
    PARAM_STRING = 0x00u,
    PARAM_INT = 0x01u,
    PARAM_FLOAT = 0x02u,
    PARAM_FORM_LIST = 0x25u,
    PARAM_INVENTORY_OBJ = 0x32u,
    PARAM_ANY_FORM = 0x3du,
};

typedef struct {
    const char *type_str;
    uint32_t type_id;
    uint32_t is_optional;
} NativeParamDesc;

static uint32_t g_extract_fn;
static uint32_t g_console_print_fn;
static uint32_t g_lookup_form_fn;
static uint32_t g_input_globals_ptr;
static uint32_t g_ini_get_fn;
static uint32_t g_ini_pref_get_fn;
static uint32_t g_setting_lookup_fn;
static uint32_t g_data_handler_ptr;
static uint32_t g_menu_table_ptr;
static uint32_t g_menu_table_count_ptr;
static uint32_t g_tile_trait_id_fn;
static uint32_t g_tile_get_value_fn;
static uint32_t g_tile_set_float_fn;
static uint32_t g_tile_set_string_fn;
static uint32_t g_get_fullname_fn;
static uint32_t g_get_container_fn;
static uint32_t g_get_container_changes_fn;
static uint32_t g_rtdynamic_cast_fn;
static uint32_t g_rtti_tesform;
static uint32_t g_rtti_tesvalueform;
static uint32_t g_empty_str;
static uint8_t g_disabled_keys[264];
static uint8_t g_disabled_controls[FNV_NUM_CONTROLS];

// Session tracking for Label/Goto, GetGameRestarted/GetGameLoaded, and DebugPrint.
enum {
    MAX_TRACKED_SCRIPTS = 512,
    MAX_IF_STACK_DEPTH = 10,
};

typedef struct {
    uint32_t script_obj;
    uint32_t restarted_seen;
    uint32_t last_load_gen;
} ScriptRunState;

static ScriptRunState g_script_states[MAX_TRACKED_SCRIPTS];
static uint32_t g_script_state_count;
static uint32_t g_game_load_gen;
static uint32_t g_debug_mode;

static volatile uint32_t g_goto_pending;
static uint32_t g_goto_script_obj;
static uint32_t g_goto_target_offset;
static uint32_t g_goto_target_depth;

void script_ext_set_fnv_extras(uint32_t input_globals_ptr,
                               uint32_t ini_get_fn,
                               uint32_t ini_pref_get_fn,
                               uint32_t setting_lookup_fn) {
    g_input_globals_ptr = input_globals_ptr;
    g_ini_get_fn = ini_get_fn;
    g_ini_pref_get_fn = ini_pref_get_fn;
    g_setting_lookup_fn = setting_lookup_fn;
}

void script_ext_set_mcm_extras(uint32_t data_handler_ptr,
                               uint32_t menu_table_ptr,
                               uint32_t menu_table_count_ptr,
                               uint32_t tile_trait_id_fn,
                               uint32_t tile_get_value_fn,
                               uint32_t tile_set_float_fn,
                               uint32_t tile_set_string_fn,
                               uint32_t get_fullname_fn,
                               uint32_t get_container_fn,
                               uint32_t get_container_changes_fn,
                               uint32_t rtdynamic_cast_fn,
                               uint32_t rtti_tesform,
                               uint32_t rtti_tesvalueform) {
    g_data_handler_ptr = data_handler_ptr;
    g_menu_table_ptr = menu_table_ptr;
    g_menu_table_count_ptr = menu_table_count_ptr;
    g_tile_trait_id_fn = tile_trait_id_fn;
    g_tile_get_value_fn = tile_get_value_fn;
    g_tile_set_float_fn = tile_set_float_fn;
    g_tile_set_string_fn = tile_set_string_fn;
    g_get_fullname_fn = get_fullname_fn;
    g_get_container_fn = get_container_fn;
    g_get_container_changes_fn = get_container_changes_fn;
    g_rtdynamic_cast_fn = rtdynamic_cast_fn;
    g_rtti_tesform = rtti_tesform;
    g_rtti_tesvalueform = rtti_tesvalueform;
}

void host_script_on_game_loaded(void) {
    __atomic_add_fetch(&g_game_load_gen, 1u, __ATOMIC_RELAXED);
}

static void apply_goto_to_frame(uint32_t runner_ebp, uint32_t offset_disp, uint32_t sr_disp) {
    if (__builtin_expect(!g_goto_pending, 1)) return;
    if (G32(runner_ebp + 0x08u) != g_goto_script_obj) return;
    g_goto_pending = 0u;
    // Clear RunLine/Run's instruction advance offset and reset skipCount + conditional stack (+0x20, +0x24).
    P32(runner_ebp + offset_disp, g_goto_target_offset);
    P32(runner_ebp - 0x10u, 0u);
    uint32_t sr = G32(runner_ebp + sr_disp);
    if (sr) {
        uint32_t depth = g_goto_target_depth;
        if (depth > MAX_IF_STACK_DEPTH) depth = MAX_IF_STACK_DEPTH;
        if (depth == 0u) {
            P32(sr + 0x20u, 0u);
            for (uint32_t i = 0; i < MAX_IF_STACK_DEPTH; i++) {
                P32(sr + 0x24u + 4u * i, 0u);
            }
        } else {
            // FNV stores 0-based active block index in +0x20 when at least one If is open.
            P32(sr + 0x20u, depth - 1u);
            for (uint32_t i = 0; i < MAX_IF_STACK_DEPTH; i++) {
                P32(sr + 0x24u + 4u * i, (i < depth) ? 3u : 0u);
            }
        }
    }
}

void host_script_apply_goto(uint32_t runner_ebp) {
    apply_goto_to_frame(runner_ebp, 0xffffffdcu /* -0x24 */, 0xfffff8bcu /* -0x744 */);
}

void host_script_apply_goto_main(uint32_t runner_ebp) {
    apply_goto_to_frame(runner_ebp, 0xffffffc4u /* -0x3c */, 0xfffff88cu /* -0x774 */);
}

static void script_ext_reset_session_state(void) {
    memset(g_script_states, 0, sizeof g_script_states);
    g_script_state_count = 0u;
    g_game_load_gen = 0u;
    g_debug_mode = 0u;
    g_goto_pending = 0u;
    g_goto_script_obj = 0u;
    g_goto_target_offset = 0u;
    g_goto_target_depth = 0u;
}

static uint32_t guest_strdup(const char *s) {
    if (!s || !s[0]) return g_empty_str;
    size_t len = strlen(s) + 1;
    uint32_t addr = gmalloc((uint32_t)len);
    memcpy(MEM + addr, s, len);
    return addr;
}

static void write_u16(uint32_t addr, uint16_t v) { memcpy(MEM + addr, &v, 2); }

static void set_result_double(uint32_t result_ptr, double v) {
    if (!result_ptr) return;
    memcpy(MEM + result_ptr, &v, 8);
}

static void set_result_formid(uint32_t result_ptr, uint32_t form_id) {
    if (!result_ptr) return;
    memset(MEM + result_ptr, 0, 8);
    P32(result_ptr, form_id);
}

static double env_double(const char *name, double defval) {
    const char *s = getenv(name);
    if (!s || !s[0]) return defval;
    char *end = NULL;
    double v = strtod(s, &end);
    return (end && end != s) ? v : defval;
}

static int extract_args(CPU *c, uint32_t caller_esp, int num_out, const uint32_t *out_ptrs) {
    if (!g_extract_fn) return 0;
    uint32_t args[32];
    if (num_out < 0 || num_out > 24) return 0;
    args[0] = G32(caller_esp + 4u + 4u * 0u); // paramInfo
    args[1] = G32(caller_esp + 4u + 4u * 1u); // scriptData
    args[2] = G32(caller_esp + 4u + 4u * 7u); // opcodeOffsetPtr
    args[3] = G32(caller_esp + 4u + 4u * 2u); // thisObj
    args[4] = G32(caller_esp + 4u + 4u * 3u); // containingObj
    args[5] = G32(caller_esp + 4u + 4u * 4u); // scriptObj
    args[6] = G32(caller_esp + 4u + 4u * 5u); // eventList
    for (int i = 0; i < num_out; i++) {
        args[7 + i] = out_ptrs[i];
    }
    return (guest_call_cdecl(c, g_extract_fn, 7 + num_out, args) & 0xFFu) != 0;
}

// ---- command handlers ----------------------------------------------------------------------

static void cmd_unimplemented(CPU *c) {
    static uint32_t warn_count;
    if (warn_count < 32) {
        warn_count++;
        fprintf(stderr, "[nvse-lite] unimplemented NVSE command invoked (scriptObj=%#x, params=%#x)\n",
                ARG(c, 4), ARG(c, 0));
    }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_get_nvse_version(CPU *c) {
    set_result_double(ARG(c, 6), env_double("FNV_NVSE_VERSION", 2.0));
    RET(c, 1, 0);
}

static void eval_get_nvse_version(CPU *c) {
    set_result_double(ARG(c, 3), env_double("FNV_NVSE_VERSION", 2.0));
    RET(c, 1, 0);
}

static void cmd_get_nvse_revision(CPU *c) {
    set_result_double(ARG(c, 6), env_double("FNV_NVSE_REVISION", 0.0));
    RET(c, 1, 0);
}

static void eval_get_nvse_revision(CPU *c) {
    set_result_double(ARG(c, 3), env_double("FNV_NVSE_REVISION", 0.0));
    RET(c, 1, 0);
}

static void cmd_get_nvse_beta(CPU *c) {
    set_result_double(ARG(c, 6), env_double("FNV_NVSE_BETA", 12.0));
    RET(c, 1, 0);
}

static void eval_get_nvse_beta(CPU *c) {
    set_result_double(ARG(c, 3), env_double("FNV_NVSE_BETA", 12.0));
    RET(c, 1, 0);
}

static void cmd_get_base_object(CPU *c) {
    uint32_t this_obj = ARG(c, 2);
    uint32_t base_form = this_obj ? G32(this_obj + 0x20u) : 0u;
    uint32_t form_id = base_form ? G32(base_form + 0x0cu) : 0u;
    set_result_formid(ARG(c, 6), form_id);
    RET(c, 1, 0);
}

static void cmd_get_type(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    uint32_t form = ok ? G32(scratch) : 0u;
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    if (!form) form = ARG(c, 2); // fallback to thisObj when optional arg omitted
    double type_id = form ? (double)MEM[form + 0x04u] : 0.0;
    set_result_double(ARG(c, 6), type_id);
    RET(c, 1, 0);
}

static void eval_get_type(CPU *c) {
    uint32_t form = ARG(c, 1);
    if (!form) form = ARG(c, 0);
    set_result_double(ARG(c, 3), form ? (double)MEM[form + 0x04u] : 0.0);
    RET(c, 1, 0);
}

static int query_scancode_down(int32_t scancode) {
    if (scancode >= 0 && scancode < 256) {
        uint8_t keys[256];
        input_keyboard_state(keys);
        return keys[scancode] != 0 || input_is_script_held(scancode);
    }
    if (scancode >= 256 && scancode < 264) {
        uint8_t btns[8];
        input_mouse_buttons(btns);
        return btns[scancode - 256] != 0 || input_is_script_held(scancode);
    }
    return 0;
}

static void cmd_is_key_pressed(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    int32_t key = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    set_result_double(ARG(c, 6), query_scancode_down(key) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void eval_is_key_pressed(CPU *c) {
    int32_t key = (int32_t)ARG(c, 1);
    set_result_double(ARG(c, 3), query_scancode_down(key) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void set_scancode_state(int32_t scancode, int mode) {
    // mode: 0 = release, 1 = hold, 2 = tap (single DirectInput poll pulse)
    if (scancode <= 0 || scancode >= 264) return;
    if (mode == 2) input_script_tap_scancode(scancode);
    else if (mode == 1) input_script_hold_scancode(scancode);
    else input_script_release_scancode(scancode);
}

static uint32_t get_input_globals(void) {
    return g_input_globals_ptr ? G32(g_input_globals_ptr) : 0u;
}

static uint32_t control_table_offset(int32_t ctrl_type) {
    switch (ctrl_type) {
    case 0: return 0x1b94u; // keyBinds[28]
    case 1: return 0x1bb0u; // mouseBinds[28]
    case 2: return 0x1bccu; // joyBinds[28]
    case 3: return 0x1be8u; // xinputBinds[28]
    default: return 0u;
    }
}

static int32_t get_control_bind(int32_t ctrl, int32_t ctrl_type) {
    uint32_t ig = get_input_globals();
    uint32_t off = control_table_offset(ctrl_type);
    if (!ig || !off || ctrl < 0 || ctrl >= FNV_NUM_CONTROLS) return -1;
    uint8_t b = MEM[ig + off + (uint32_t)ctrl];
    if (b == 0xFFu) return -1;
    return (ctrl_type == 1) ? (256 + (int32_t)b) : (int32_t)b;
}

static int is_scancode_bound_to_disabled_control(int sc) {
    uint32_t ig = get_input_globals();
    if (!ig || sc < 0 || sc >= 264) return 0;
    for (int i = 0; i < FNV_NUM_CONTROLS; i++) {
        if (!g_disabled_controls[i]) continue;
        if (sc < 255 && MEM[ig + 0x1b94u + (uint32_t)i] == (uint8_t)sc) return 1;
        if (sc >= 256 && MEM[ig + 0x1bb0u + (uint32_t)i] == (uint8_t)(sc - 256)) return 1;
    }
    return 0;
}

static void sync_scancode_disabled(int sc) {
    if (sc < 0 || sc >= 264) return;
    input_set_scancode_disabled(sc, g_disabled_keys[sc] || is_scancode_bound_to_disabled_control(sc));
}

static void set_control_bind(int32_t ctrl, int32_t key, int32_t ctrl_type) {
    uint32_t ig = get_input_globals();
    uint32_t off = control_table_offset(ctrl_type);
    if (!ig || !off || ctrl < 0 || ctrl >= FNV_NUM_CONTROLS) return;
    int32_t old_sc = (ctrl_type == 0 || ctrl_type == 1) ? get_control_bind(ctrl, ctrl_type) : -1;
    uint8_t encoded = 0xFFu;
    if (ctrl_type == 1) {
        if (key >= 256 && key < 264) encoded = (uint8_t)(key - 256);
        else if (key >= 0 && key < 8) encoded = (uint8_t)key;
    } else if (key >= 0 && key < 255) {
        encoded = (uint8_t)key;
    }
    MEM[ig + off + (uint32_t)ctrl] = encoded;
    if (ctrl_type == 0 || ctrl_type == 1) {
        int32_t new_sc = get_control_bind(ctrl, ctrl_type);
        if (old_sc >= 0) sync_scancode_disabled(old_sc);
        if (new_sc >= 0) sync_scancode_disabled(new_sc);
    }
}

static int is_scancode_a_control(int32_t sc) {
    uint32_t ig = get_input_globals();
    if (!ig || sc < 0 || sc >= 264) return 0;
    for (int i = 0; i < FNV_NUM_CONTROLS; i++) {
        if (sc < 255 && MEM[ig + 0x1b94u + (uint32_t)i] == (uint8_t)sc) return 1;
        if (sc >= 256 && MEM[ig + 0x1bb0u + (uint32_t)i] == (uint8_t)(sc - 256)) return 1;
    }
    return 0;
}

static void handle_key_action(CPU *c, int mode) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t key = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    set_scancode_state(key, mode);
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_tap_key(CPU *c) { handle_key_action(c, 2); }
static void cmd_hold_key(CPU *c) { handle_key_action(c, 1); }
static void cmd_release_key(CPU *c) { handle_key_action(c, 0); }

static int count_keys_pressed(void) {
    uint8_t keys[256];
    input_keyboard_state(keys);
    int n = 0;
    for (int i = 0; i < 256; i++) {
        if (keys[i] || input_is_script_held(i)) n++;
    }
    return n;
}

static int nth_key_pressed(int32_t nth) {
    if (nth < 0) return -1;
    uint8_t keys[256];
    input_keyboard_state(keys);
    int seen = 0;
    for (int i = 0; i < 256; i++) {
        if (keys[i] || input_is_script_held(i)) {
            if (seen == nth) return i;
            seen++;
        }
    }
    return -1;
}

static int count_mouse_pressed(void) {
    uint8_t btns[8];
    input_mouse_buttons(btns);
    int n = 0;
    for (int i = 0; i < 8; i++) {
        if (btns[i] || input_is_script_held(256 + i)) n++;
    }
    return n;
}

static int nth_mouse_pressed(int32_t nth) {
    if (nth < 0) return -1;
    uint8_t btns[8];
    input_mouse_buttons(btns);
    int seen = 0;
    for (int i = 0; i < 8; i++) {
        if (btns[i] || input_is_script_held(256 + i)) {
            if (seen == nth) return 256 + i;
            seen++;
        }
    }
    return -1;
}

static void cmd_get_num_keys_pressed(CPU *c) {
    set_result_double(ARG(c, 6), (double)count_keys_pressed());
    RET(c, 1, 0);
}

static void eval_get_num_keys_pressed(CPU *c) {
    set_result_double(ARG(c, 3), (double)count_keys_pressed());
    RET(c, 1, 0);
}

static void cmd_get_key_press(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t nth = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    set_result_double(ARG(c, 6), (double)nth_key_pressed(nth));
    RET(c, 1, 0);
}

static void eval_get_key_press(CPU *c) {
    set_result_double(ARG(c, 3), (double)nth_key_pressed((int32_t)ARG(c, 1)));
    RET(c, 1, 0);
}

static void cmd_get_num_mouse_buttons_pressed(CPU *c) {
    set_result_double(ARG(c, 6), (double)count_mouse_pressed());
    RET(c, 1, 0);
}

static void eval_get_num_mouse_buttons_pressed(CPU *c) {
    set_result_double(ARG(c, 3), (double)count_mouse_pressed());
    RET(c, 1, 0);
}

static void cmd_get_mouse_button_press(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t nth = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    set_result_double(ARG(c, 6), (double)nth_mouse_pressed(nth));
    RET(c, 1, 0);
}

static void eval_get_mouse_button_press(CPU *c) {
    set_result_double(ARG(c, 3), (double)nth_mouse_pressed((int32_t)ARG(c, 1)));
    RET(c, 1, 0);
}

static void handle_key_disable(CPU *c, int disable) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t key = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    if (key >= 0 && key < 264) {
        g_disabled_keys[key] = disable ? 1 : 0;
        sync_scancode_disabled(key);
    }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_disable_key(CPU *c) { handle_key_disable(c, 1); }
static void cmd_enable_key(CPU *c) { handle_key_disable(c, 0); }

static void cmd_is_key_disabled(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t key = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), input_is_scancode_disabled(key) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void eval_is_key_disabled(CPU *c) {
    set_result_double(ARG(c, 3), input_is_scancode_disabled((int32_t)ARG(c, 1)) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void cmd_get_control(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    int32_t ctrl_type = (int32_t)G32(scratch + 4u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), (double)get_control_bind(ctrl, ctrl_type));
    RET(c, 1, 0);
}

static void eval_get_control(CPU *c) {
    set_result_double(ARG(c, 3), (double)get_control_bind((int32_t)ARG(c, 1), (int32_t)ARG(c, 2)));
    RET(c, 1, 0);
}

static void cmd_get_alt_control(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), (double)get_control_bind(ctrl, 1));
    RET(c, 1, 0);
}

static void eval_get_alt_control(CPU *c) {
    set_result_double(ARG(c, 3), (double)get_control_bind((int32_t)ARG(c, 1), 1));
    RET(c, 1, 0);
}

static void handle_control_disable(CPU *c, int disable) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    if (ctrl >= 0 && ctrl < FNV_NUM_CONTROLS) {
        g_disabled_controls[ctrl] = disable ? 1 : 0;
        int32_t kb = get_control_bind(ctrl, 0);
        int32_t mb = get_control_bind(ctrl, 1);
        if (kb >= 0) sync_scancode_disabled(kb);
        if (mb >= 256) sync_scancode_disabled(mb);
    }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_disable_control(CPU *c) { handle_control_disable(c, 1); }
static void cmd_enable_control(CPU *c) { handle_control_disable(c, 0); }

static void cmd_is_control_disabled(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    double r = (ctrl >= 0 && ctrl < FNV_NUM_CONTROLS && g_disabled_controls[ctrl]) ? 1.0 : 0.0;
    set_result_double(ARG(c, 6), r);
    RET(c, 1, 0);
}

static void eval_is_control_disabled(CPU *c) {
    int32_t ctrl = (int32_t)ARG(c, 1);
    double r = (ctrl >= 0 && ctrl < FNV_NUM_CONTROLS && g_disabled_controls[ctrl]) ? 1.0 : 0.0;
    set_result_double(ARG(c, 3), r);
    RET(c, 1, 0);
}

static void cmd_tap_control(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    int32_t kb = get_control_bind(ctrl, 0);
    int32_t mb = get_control_bind(ctrl, 1);
    if (kb > 0) input_script_tap_scancode(kb);
    else if (mb >= 256) input_script_tap_scancode(mb);
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_set_control(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    P32(scratch + 4u, 0xffffffffu);
    P32(scratch + 8u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[3] = {scratch, scratch + 4u, scratch + 8u};
    int ok = extract_args(c, saved_esp, 3, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    int32_t key = (int32_t)G32(scratch + 4u);
    int32_t ctrl_type = (int32_t)G32(scratch + 8u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_control_bind(ctrl, key, ctrl_type);
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_set_alt_control(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    P32(scratch + 4u, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    int32_t key = (int32_t)G32(scratch + 4u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_control_bind(ctrl, key, 1);
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_is_control(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t key = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), is_scancode_a_control(key) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void eval_is_control(CPU *c) {
    set_result_double(ARG(c, 3), is_scancode_a_control((int32_t)ARG(c, 1)) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static int query_control_pressed(int32_t ctrl) {
    int32_t kb = get_control_bind(ctrl, 0);
    if (kb >= 0 && query_scancode_down(kb)) return 1;
    int32_t mb = get_control_bind(ctrl, 1);
    if (mb >= 256 && query_scancode_down(mb)) return 1;
    return 0;
}

static void cmd_is_control_pressed(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0xffffffffu);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t ctrl = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), query_control_pressed(ctrl) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void eval_is_control_pressed(CPU *c) {
    set_result_double(ARG(c, 3), query_control_pressed((int32_t)ARG(c, 1)) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static uint32_t lookup_ini_setting(CPU *c, uint32_t name_guest_addr) {
    if (!g_setting_lookup_fn || !name_guest_addr) return 0u;
    uint32_t s = 0u;
    if (g_ini_get_fn) {
        uint32_t col = guest_call_cdecl(c, g_ini_get_fn, 0, NULL);
        if (col) s = guest_call_thiscall(c, g_setting_lookup_fn, col, 1, &name_guest_addr);
    }
    if (!s && g_ini_pref_get_fn) {
        uint32_t col = guest_call_cdecl(c, g_ini_pref_get_fn, 0, NULL);
        if (col) s = guest_call_thiscall(c, g_setting_lookup_fn, col, 1, &name_guest_addr);
    }
    return s;
}

static char setting_type_char(uint32_t setting, uint32_t fallback_name_addr) {
    uint32_t np = G32(setting + 0x08u);
    if (np) return (char)MEM[np];
    return fallback_name_addr ? (char)MEM[fallback_name_addr] : '\0';
}

static void cmd_get_numeric_ini_setting(CPU *c) {
    enum { STR_BUF_SZ = 512 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - STR_BUF_SZ) & ~15u;
    memset(MEM + scratch, 0, STR_BUF_SZ);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    double out_val = -1.0;
    if (ok) {
        uint32_t s = lookup_ini_setting(c, scratch);
        if (s) {
            char tc = setting_type_char(s, scratch);
            if (tc == 'f' || tc == 'F') {
                float fv = 0.0f;
                memcpy(&fv, MEM + s + 4u, 4);
                out_val = (double)fv;
            } else if (tc == 'i' || tc == 'I') {
                out_val = (double)(int32_t)G32(s + 4u);
            } else if (tc == 'u' || tc == 'U') {
                out_val = (double)G32(s + 4u);
            } else if (tc == 'b' || tc == 'B') {
                out_val = MEM[s + 4u] ? 1.0 : 0.0;
            } else if (tc == 'c' || tc == 'C') {
                out_val = (double)(int8_t)MEM[s + 4u];
            } else if (tc == 'h' || tc == 'H') {
                out_val = (double)MEM[s + 4u];
            }
        }
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), out_val);
    RET(c, 1, 0);
}

static void cmd_set_numeric_ini_setting(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t str_addr = scratch;
    uint32_t val_addr = scratch + STR_BUF_SZ;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {str_addr, val_addr};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    double updated = 0.0;
    if (ok) {
        float new_val = 0.0f;
        memcpy(&new_val, MEM + val_addr, 4);
        uint32_t s = lookup_ini_setting(c, str_addr);
        if (s) {
            char tc = setting_type_char(s, str_addr);
            if (tc == 'f' || tc == 'F') {
                memcpy(MEM + s + 4u, &new_val, 4);
                updated = 1.0;
            } else if (tc == 'i' || tc == 'I') {
                P32(s + 4u, (uint32_t)(int32_t)new_val);
                updated = 1.0;
            } else if (tc == 'u' || tc == 'U') {
                P32(s + 4u, (uint32_t)new_val);
                updated = 1.0;
            } else if (tc == 'b' || tc == 'B') {
                MEM[s + 4u] = (new_val != 0.0f) ? 1 : 0;
                updated = 1.0;
            } else if (tc == 'c' || tc == 'C') {
                MEM[s + 4u] = (uint8_t)(int8_t)new_val;
                updated = 1.0;
            } else if (tc == 'h' || tc == 'H') {
                MEM[s + 4u] = (uint8_t)new_val;
                updated = 1.0;
            }
        }
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), updated);
    RET(c, 1, 0);
}

static const char *dinput_scancode_name(int32_t sc) {
    switch (sc) {
    case 1: return "Escape";
    case 2: return "1";
    case 3: return "2";
    case 4: return "3";
    case 5: return "4";
    case 6: return "5";
    case 7: return "6";
    case 8: return "7";
    case 9: return "8";
    case 10: return "9";
    case 11: return "0";
    case 12: return "-";
    case 13: return "=";
    case 14: return "Backspace";
    case 15: return "Tab";
    case 16: return "Q";
    case 17: return "W";
    case 18: return "E";
    case 19: return "R";
    case 20: return "T";
    case 21: return "Y";
    case 22: return "U";
    case 23: return "I";
    case 24: return "O";
    case 25: return "P";
    case 26: return "[";
    case 27: return "]";
    case 28: return "Enter";
    case 29: return "Left Control";
    case 30: return "A";
    case 31: return "S";
    case 32: return "D";
    case 33: return "F";
    case 34: return "G";
    case 35: return "H";
    case 36: return "J";
    case 37: return "K";
    case 38: return "L";
    case 39: return ";";
    case 40: return "'";
    case 41: return "~";
    case 42: return "Left Shift";
    case 43: return "\\";
    case 44: return "Z";
    case 45: return "X";
    case 46: return "C";
    case 47: return "V";
    case 48: return "B";
    case 49: return "N";
    case 50: return "M";
    case 51: return ",";
    case 52: return ".";
    case 53: return "/";
    case 54: return "Right Shift";
    case 55: return "NumPad*";
    case 56: return "Left Alt";
    case 57: return "SpaceBar";
    case 58: return "CapsLock";
    case 59: return "F1";
    case 60: return "F2";
    case 61: return "F3";
    case 62: return "F4";
    case 63: return "F5";
    case 64: return "F6";
    case 65: return "F7";
    case 66: return "F8";
    case 67: return "F9";
    case 68: return "F10";
    case 69: return "NumLock";
    case 70: return "ScrollLock";
    case 71: return "NumPad7";
    case 72: return "NumPad8";
    case 73: return "NumPad9";
    case 74: return "NumPad-";
    case 75: return "NumPad4";
    case 76: return "NumPad5";
    case 77: return "NumPad6";
    case 78: return "NumPad+";
    case 79: return "NumPad1";
    case 80: return "NumPad2";
    case 81: return "NumPad3";
    case 82: return "NumPad0";
    case 83: return "NumPad.";
    case 87: return "F11";
    case 88: return "F12";
    case 156: return "NumPadEnter";
    case 157: return "Right Control";
    case 181: return "NumPad/";
    case 183: return "PrintScreen";
    case 184: return "Right Alt";
    case 197: return "Pause";
    case 199: return "Home";
    case 200: return "Up";
    case 201: return "PageUp";
    case 203: return "Left";
    case 205: return "Right";
    case 207: return "End";
    case 208: return "Down";
    case 209: return "PageDown";
    case 210: return "Insert";
    case 211: return "Delete";
    case 256: return "Left Mouse";
    case 257: return "Right Mouse";
    case 258: return "Middle Mouse";
    case 259: return "Mouse4";
    case 260: return "Mouse5";
    case 261: return "Mouse6";
    case 262: return "Mouse7";
    case 263: return "Mouse8";
    case 264: return "WheelUp";
    case 265: return "WheelDown";
    default: return "";
    }
}

static void format_printc_safe(char *out, size_t out_sz, const char *fmt, const float *vals, int nvals) {
    size_t pos = 0;
    int arg_i = 0;
    for (const char *p = fmt; *p && pos + 1 < out_sz; p++) {
        if (*p != '%') {
            out[pos++] = *p;
            continue;
        }
        const char *spec_start = p++;
        if (*p == '%') {
            out[pos++] = '%';
            continue;
        }
        while (*p && strchr("-+ #0", *p)) p++;
        while (*p && isdigit((unsigned char)*p)) p++;
        if (*p == '.') {
            p++;
            while (*p && isdigit((unsigned char)*p)) p++;
        }
        char conv = *p;
        if (!conv) break;
        if ((size_t)(p - spec_start) > 16) {
            out[pos++] = '%';
            p = spec_start;
            continue;
        }
        char subfmt[24];
        size_t slen = (size_t)(p - spec_start + 1);
        memcpy(subfmt, spec_start, slen);
        subfmt[slen] = '\0';

        if (slen == 2 && conv == 'e') {
            continue;
        }
        if (slen == 2 && conv == 'q') {
            out[pos++] = '"';
            continue;
        }
        if (slen == 2 && conv == 'r') {
            out[pos++] = '\n';
            continue;
        }

        float fv = (arg_i < nvals) ? vals[arg_i] : 0.0f;
        int n = 0;
        if (conv == 'f' || conv == 'F' || conv == 'g' || conv == 'G' || conv == 'e' || conv == 'E') {
            arg_i++;
            n = snprintf(out + pos, out_sz - pos, subfmt, (double)fv);
        } else if (conv == 'd' || conv == 'i') {
            arg_i++;
            n = snprintf(out + pos, out_sz - pos, subfmt, (int32_t)fv);
        } else if (conv == 'u' || conv == 'x' || conv == 'X' || conv == 'o') {
            arg_i++;
            n = snprintf(out + pos, out_sz - pos, subfmt, (uint32_t)(int64_t)fv);
        } else if (conv == 'c') {
            arg_i++;
            n = snprintf(out + pos, out_sz - pos, subfmt, (int)(unsigned char)(int32_t)fv);
        } else if (conv == 'k') {
            arg_i++;
            n = snprintf(out + pos, out_sz - pos, "%s", dinput_scancode_name((int32_t)fv));
        } else if (conv == 'a') {
            arg_i++;
            int ch = (int)(unsigned char)(int32_t)fv;
            if (ch && pos + 1 < out_sz) out[pos++] = (char)ch;
        } else {
            // Avoid interpreting untrusted %s/%n/%p against host/guest pointers.
            n = snprintf(out + pos, out_sz - pos, "%s", subfmt);
        }
        if (n > 0) {
            size_t add = (size_t)n;
            pos = (pos + add < out_sz) ? (pos + add) : (out_sz - 1);
        }
    }
    out[pos] = '\0';
}

static void handle_formatted_print(CPU *c, int is_debug) {
    enum { STR_BUF_SZ = 512, NUM_FLOATS = 9, TOTAL_SCRATCH = 512 + 4 * 9 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t str_addr = scratch;
    uint32_t flt_base = scratch + STR_BUF_SZ;
    uint32_t fmt_pc_addr = flt_base + 4u * NUM_FLOATS;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);

    uint32_t out_ptrs[10];
    out_ptrs[0] = str_addr;
    for (int i = 0; i < NUM_FLOATS; i++) {
        out_ptrs[1 + i] = flt_base + 4u * (uint32_t)i;
    }
    int ok = extract_args(c, saved_esp, 10, out_ptrs);
    if (ok) {
        char fmt[STR_BUF_SZ];
        memcpy(fmt, MEM + str_addr, STR_BUF_SZ);
        fmt[STR_BUF_SZ - 1] = '\0';
        float vals[NUM_FLOATS];
        memcpy(vals, MEM + flt_base, sizeof vals);
        char formatted[STR_BUF_SZ];
        format_printc_safe(formatted, sizeof formatted, fmt, vals, NUM_FLOATS);
        if (getenv("FNV_TRACE_SCRIPT") ||
            (is_debug && (g_debug_mode || strncmp(formatted, "Fault:", 6) == 0))) {
            fprintf(stderr, "[nvse-lite:%s] %s\n", is_debug ? "DebugPrint" : "PrintC", formatted);
        }
        if (g_console_print_fn && (!is_debug || g_debug_mode)) {
            memcpy(MEM + str_addr, formatted, sizeof formatted);
            memcpy(MEM + fmt_pc_addr, "%s", 3);
            uint32_t pargs[2] = {fmt_pc_addr, str_addr};
            guest_call_cdecl(c, g_console_print_fn, 2, pargs);
        }
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_print_to_console(CPU *c) { handle_formatted_print(c, 0); }
static void cmd_debug_print(CPU *c) { handle_formatted_print(c, 1); }

static void cmd_set_debug_mode(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    uint32_t mode = G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    g_debug_mode = mode ? 1u : 0u;
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_build_ref(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    uint32_t mod_idx = G32(scratch);
    uint32_t base_id = G32(scratch + 4u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) {
        RET(c, 0, 0);
        return;
    }
    uint32_t fid = ((mod_idx & 0xFFu) << 24) | (base_id & 0x00FFFFFFu);
    uint32_t form = (g_lookup_form_fn && fid) ? guest_call_cdecl(c, g_lookup_form_fn, 1, &fid) : 0u;
    set_result_formid(ARG(c, 6), form ? fid : 0u);
    RET(c, 1, 0);
}

// ---- NVSE v1/v2 & clean-room MCM 1.5 command helpers + handlers ----------------------------

static double resolve_form_value(CPU *c, uint32_t form) {
    if (!form || !g_rtdynamic_cast_fn || !g_rtti_tesform || !g_rtti_tesvalueform) return 0.0;
    if (MEM[form + 0x04u] == FNV_FORM_TYPE_REFR) {
        uint32_t base = G32(form + 0x20u);
        if (!base) return 0.0;
        form = base;
    }
    uint32_t cast_args[5] = {form, 0u, g_rtti_tesform, g_rtti_tesvalueform, 0u};
    uint32_t vf = guest_call_cdecl(c, g_rtdynamic_cast_fn, 5, cast_args);
    if (!vf) return 0.0;
    return (double)(int32_t)G32(vf + 0x04u);
}

static void cmd_get_value(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    uint32_t form = G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    if (!form) form = ARG(c, 2);
    set_result_double(ARG(c, 6), resolve_form_value(c, form));
    RET(c, 1, 0);
}

static void eval_get_value(CPU *c) {
    uint32_t form = ARG(c, 1);
    if (!form) form = ARG(c, 0);
    set_result_double(ARG(c, 3), resolve_form_value(c, form));
    RET(c, 1, 0);
}

static uint32_t formlist_count(uint32_t list_form) {
    if (!list_form) return 0u;
    uint32_t node = list_form + 0x18u;
    uint32_t count = 0u;
    for (uint32_t guard = 0; node && guard < 65536u; guard++) {
        if (G32(node)) count++;
        node = G32(node + 0x04u);
    }
    return count;
}

static void cmd_list_get_count(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    uint32_t list_form = G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), (double)formlist_count(list_form));
    RET(c, 1, 0);
}

static void eval_list_get_count(CPU *c) {
    set_result_double(ARG(c, 3), (double)formlist_count(ARG(c, 1)));
    RET(c, 1, 0);
}

static void cmd_list_get_nth_form(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    uint32_t list_form = G32(scratch);
    int32_t idx = (int32_t)G32(scratch + 4u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    uint32_t form_id = 0u;
    if (list_form && idx >= 0) {
        uint32_t node = list_form + 0x18u;
        int32_t pos = 0;
        for (uint32_t guard = 0; node && guard < 65536u; guard++) {
            uint32_t item = G32(node);
            if (item) {
                if (pos == idx) {
                    form_id = G32(item + 0x0cu);
                    break;
                }
                pos++;
            }
            node = G32(node + 0x04u);
        }
    }
    set_result_formid(ARG(c, 6), form_id);
    RET(c, 1, 0);
}

static void cmd_list_add_form(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    P32(scratch + 4u, 0u);
    P32(scratch + 8u, 0xffffffffu); // optional index: -1 = append
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[3] = {scratch, scratch + 4u, scratch + 8u};
    int ok = extract_args(c, saved_esp, 3, out_ptrs);
    uint32_t list_form = G32(scratch);
    uint32_t form = G32(scratch + 4u);
    int32_t idx = (int32_t)G32(scratch + 8u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }

    double added_idx = -1.0;
    if (list_form && form) {
        uint32_t head = list_form + 0x18u;
        // Check for duplicate first (NVSE ListAddForm does not add duplicates).
        uint32_t node = head;
        uint32_t count = 0u;
        int dup = 0;
        for (uint32_t guard = 0; node && guard < 65536u; guard++) {
            uint32_t item = G32(node);
            if (item == form) { dup = 1; break; }
            if (item) count++;
            node = G32(node + 0x04u);
        }
        if (!dup) {
            if (G32(head) == 0u && G32(head + 0x04u) == 0u) {
                P32(head, form);
                added_idx = 0.0;
            } else if (idx == 0) {
                uint32_t next_node = gmalloc(8u);
                P32(next_node, G32(head));
                P32(next_node + 0x04u, G32(head + 0x04u));
                P32(head, form);
                P32(head + 0x04u, next_node);
                added_idx = 0.0;
            } else {
                uint32_t target = (idx < 0 || (uint32_t)idx >= count) ? count : (uint32_t)idx;
                uint32_t prev = head;
                for (uint32_t i = 1u; i < target && G32(prev + 0x04u); i++) {
                    prev = G32(prev + 0x04u);
                }
                uint32_t new_node = gmalloc(8u);
                P32(new_node, form);
                P32(new_node + 0x04u, G32(prev + 0x04u));
                P32(prev + 0x04u, new_node);
                added_idx = (double)target;
            }
        }
    }
    set_result_double(ARG(c, 6), added_idx);
    if (getenv("FNV_TRACE_SCRIPT")) {
        static uint32_t log_cnt;
        if (log_cnt < 32u) {
            log_cnt++;
            fprintf(stderr, "[nvse-lite:ListAddForm] list=%#x form=%#x fid=%#x -> idx=%.0f\n",
                    list_form, form, form ? G32(form + 0x0cu) : 0u, added_idx);
        }
    }
    RET(c, 1, 0);
}

typedef struct {
    uint32_t form;
    int32_t count;
} ContainerItemAcc;

static int acc_container_item(ContainerItemAcc **arr, size_t *len, size_t *cap, uint32_t form, int32_t delta) {
    if (!form) return 1;
    for (size_t i = 0; i < *len; i++) {
        if ((*arr)[i].form == form) {
            (*arr)[i].count += delta;
            return 1;
        }
    }
    if (*len >= *cap) {
        size_t ncap = *cap ? (*cap * 2u) : 64u;
        if (ncap > 65536u) return 0;
        ContainerItemAcc *n = (ContainerItemAcc *)realloc(*arr, ncap * sizeof *n);
        if (!n) return 0;
        *arr = n;
        *cap = ncap;
    }
    (*arr)[*len].form = form;
    (*arr)[*len].count = delta;
    (*len)++;
    return 1;
}

static uint32_t count_container_items(CPU *c, uint32_t this_obj) {
    if (!this_obj) return 0u;
    ContainerItemAcc *arr = NULL;
    size_t len = 0u, cap = 0u;

    uint32_t container = g_get_container_fn ? guest_call_thiscall(c, g_get_container_fn, this_obj, 0, NULL) : 0u;
    if (container) {
        uint32_t node = container + 0x04u;
        for (uint32_t guard = 0; node && guard < 65536u; guard++) {
            uint32_t fc = G32(node);
            if (fc) {
                int32_t cnt = (int32_t)G32(fc);
                uint32_t form = G32(fc + 0x04u);
                if (!acc_container_item(&arr, &len, &cap, form, cnt)) break;
            }
            node = G32(node + 0x04u);
        }
    }

    uint32_t ecc = g_get_container_changes_fn ? guest_call_cdecl(c, g_get_container_changes_fn, 1, &this_obj) : 0u;
    if (ecc) {
        uint32_t node = G32(ecc);
        for (uint32_t guard = 0; node && guard < 65536u; guard++) {
            uint32_t entry = G32(node);
            if (entry) {
                int32_t delta = (int32_t)G32(entry + 0x04u);
                uint32_t form = G32(entry + 0x08u);
                if (!acc_container_item(&arr, &len, &cap, form, delta)) break;
            }
            node = G32(node + 0x04u);
        }
    }

    uint32_t total = 0u;
    for (size_t i = 0; i < len; i++) {
        if (arr[i].count > 0) total++;
    }
    free(arr);
    return total;
}

static void cmd_get_num_items(CPU *c) {
    set_result_double(ARG(c, 6), (double)count_container_items(c, ARG(c, 2)));
    RET(c, 1, 0);
}

static void eval_get_num_items(CPU *c) {
    set_result_double(ARG(c, 3), (double)count_container_items(c, ARG(c, 0)));
    RET(c, 1, 0);
}

static void cmd_label(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_goto(CPU *c) {
    uint32_t cur_pos = ARG(c, 7) ? G32(ARG(c, 7)) : 0u;
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t target_label = (int32_t)G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }

    uint32_t script_obj = ARG(c, 4);
    if (script_obj) {
        uint32_t data_len = G32(script_obj + 0x20u);
        uint32_t data = G32(script_obj + 0x30u);
        if (data && data_len >= 4u) {
            uint32_t pos = 0u;
            uint32_t blk_depth = 0u;
            int cur_in_blk = 0;
            int found = 0;
            uint32_t target_off = 0u;
            uint32_t target_depth = 0u;

            while (pos + 4u <= data_len) {
                uint16_t op = 0u;
                memcpy(&op, MEM + data + pos, 2);
                if (op == 0x001Du || op == 0x001Cu) {
                    if (cur_pos >= pos && cur_pos < pos + 4u) cur_in_blk = 1;
                    pos += 4u;
                    continue;
                }
                uint16_t ln = 0u;
                memcpy(&ln, MEM + data + pos + 2u, 2);
                uint32_t stmt_end = pos + 4u + (uint32_t)ln;
                if (stmt_end > data_len) break;

                if (op == 0x0010u) {
                    if (cur_in_blk && found) break;
                    blk_depth = 0u;
                    cur_in_blk = 0;
                    found = 0;
                }
                if (cur_pos >= pos && cur_pos <= stmt_end) {
                    cur_in_blk = 1;
                }
                if (op == 0x0016u) {
                    blk_depth++;
                } else if (op == 0x0019u) {
                    if (blk_depth > 0u) blk_depth--;
                } else if (op == 0x149Eu) {
                    int32_t lid = 0;
                    if (stmt_end - pos >= 6u) {
                        uint16_t nargs = 0u;
                        memcpy(&nargs, MEM + data + pos + 4u, 2);
                        if (nargs >= 1u && stmt_end - pos >= 11u && MEM[data + pos + 6u] == 0x6eu) {
                            lid = (int32_t)G32(data + pos + 7u);
                        }
                    }
                    if (!found && lid == target_label) {
                        found = 1;
                        target_off = stmt_end;
                        target_depth = blk_depth;
                    }
                } else if (op == 0x0011u) {
                    if (cur_in_blk) break;
                    blk_depth = 0u;
                    found = 0;
                }
                pos = stmt_end;
            }
            if (cur_in_blk && found) {
                g_goto_script_obj = script_obj;
                g_goto_target_offset = target_off;
                g_goto_target_depth = target_depth;
                g_goto_pending = 1u;
            }
        }
    }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static ScriptRunState *get_or_alloc_script_state(uint32_t script_obj) {
    if (!script_obj) return NULL;
    for (uint32_t i = 0; i < g_script_state_count; i++) {
        if (g_script_states[i].script_obj == script_obj) return &g_script_states[i];
    }
    if (g_script_state_count >= MAX_TRACKED_SCRIPTS) return NULL;
    ScriptRunState *s = &g_script_states[g_script_state_count++];
    s->script_obj = script_obj;
    s->restarted_seen = 0u;
    s->last_load_gen = 0u;
    return s;
}

static void cmd_get_game_restarted(CPU *c) {
    ScriptRunState *s = get_or_alloc_script_state(ARG(c, 4));
    double res = 0.0;
    if (s && !s->restarted_seen) {
        s->restarted_seen = 1u;
        res = 1.0;
    }
    set_result_double(ARG(c, 6), res);
    RET(c, 1, 0);
}

static void cmd_get_game_loaded(CPU *c) {
    uint32_t gen = __atomic_load_n(&g_game_load_gen, __ATOMIC_RELAXED);
    ScriptRunState *s = get_or_alloc_script_state(ARG(c, 4));
    double res = 0.0;
    if (gen > 0u && s && s->last_load_gen != gen) {
        s->last_load_gen = gen;
        res = 1.0;
    }
    set_result_double(ARG(c, 6), res);
    RET(c, 1, 0);
}

static int32_t find_loaded_mod_index(const char *mod_name) {
    if (!mod_name || !mod_name[0] || !g_data_handler_ptr) return -1;
    uint32_t dh = G32(g_data_handler_ptr);
    if (!dh) return -1;
    uint32_t count = G32(dh + 0x218u);
    if (count > 255u) count = 255u;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t mod = G32(dh + 0x21cu + 4u * i);
        if (!mod || (uint64_t)mod + 0x20u + 260u >= 0x100000000ULL) continue;
        const char *name = GSTR(mod + 0x20u);
        if (name && strcasecmp(name, mod_name) == 0) return (int32_t)i;
    }
    return -1;
}

static void cmd_is_mod_loaded(CPU *c) {
    enum { STR_BUF_SZ = 512 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - STR_BUF_SZ) & ~15u;
    memset(MEM + scratch, 0, STR_BUF_SZ);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t idx = ok ? find_loaded_mod_index(GSTR(scratch)) : -1;
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), idx >= 0 ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void cmd_get_mod_index(CPU *c) {
    enum { STR_BUF_SZ = 512 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - STR_BUF_SZ) & ~15u;
    memset(MEM + scratch, 0, STR_BUF_SZ);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    int32_t idx = ok ? find_loaded_mod_index(GSTR(scratch)) : -1;
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), idx >= 0 ? (double)idx : 255.0);
    RET(c, 1, 0);
}

static double form_source_mod_index(uint32_t form) {
    if (!form) return 255.0;
    return (double)((G32(form + 0x0cu) >> 24) & 0xFFu);
}

static void cmd_get_source_mod_index(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    uint32_t form = G32(scratch);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    if (!form) form = ARG(c, 2);
    set_result_double(ARG(c, 6), form_source_mod_index(form));
    RET(c, 1, 0);
}

static void eval_get_source_mod_index(CPU *c) {
    uint32_t form = ARG(c, 1);
    if (!form) form = ARG(c, 0);
    set_result_double(ARG(c, 3), form_source_mod_index(form));
    RET(c, 1, 0);
}

static void cmd_fmod(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    float x = 0.0f, y = 0.0f;
    if (ok) {
        memcpy(&x, MEM + scratch, 4);
        memcpy(&y, MEM + scratch + 4u, 4);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), (y == 0.0f) ? 0.0 : fmod((double)x, (double)y));
    RET(c, 1, 0);
}

// ---- Tile UI traversal helpers -------------------------------------------------------------

static void parse_segment_index(char *seg, uint32_t *out_idx) {
    *out_idx = 0u;
    char *colon = strrchr(seg, ':');
    if (!colon || !colon[1]) return;
    for (const char *p = colon + 1; *p; p++) {
        if (!isdigit((unsigned char)*p)) return;
    }
    *out_idx = (uint32_t)strtoul(colon + 1, NULL, 10);
    *colon = '\0';
}

static uint32_t ui_find_menu(const char *name, uint32_t idx) {
    if (!g_menu_table_ptr || !g_menu_table_count_ptr) return 0u;
    uint32_t arr = G32(g_menu_table_ptr);
    uint16_t cnt = 0u;
    memcpy(&cnt, MEM + g_menu_table_count_ptr, 2);
    if (!arr || cnt == 0u) return 0u;
    if (cnt > 128u) cnt = 128u;
    int wildcard = (strcmp(name, "*") == 0);
    uint32_t seen = 0u;
    for (uint32_t i = 0; i < cnt; i++) {
        uint32_t menu = G32(arr + 4u * i);
        if (!menu) continue;
        uint32_t nptr = G32(menu + 0x20u);
        if (wildcard || (nptr && strcasecmp(GSTR(nptr), name) == 0)) {
            if (seen == idx) return menu;
            seen++;
        }
    }
    return 0u;
}

static uint32_t ui_find_child(uint32_t tile, const char *name, uint32_t idx) {
    if (!tile) return 0u;
    int wildcard = (strcmp(name, "*") == 0);
    // In NVSE UI paths, wildcard "*:N" is 1-based ("*:1" = first child, "*:0" also first),
    // whereas named "Name:N" is 0-based ("MCM:0" = first MCM, "MCM:1" = second MCM).
    // FNV's Tile::AddChild (g_a0c9f0) prepends new children to children.first (+0x04),
    // so XML declaration order is children.last (+0x08) walking node->prev (+0x04).
    uint32_t want = (wildcard && idx > 0u) ? (idx - 1u) : idx;
    uint32_t node = G32(tile + 0x08u);
    int use_prev = 1;
    if (!node) {
        node = G32(tile + 0x04u);
        use_prev = 0;
    }
    uint32_t seen = 0u;
    for (uint32_t guard = 0; node && guard < 65536u; guard++) {
        uint32_t child = G32(node + 0x08u);
        uint32_t next = G32(node + (use_prev ? 0x04u : 0x00u));
        if (child) {
            uint32_t nptr = G32(child + 0x20u);
            if (wildcard || (nptr && strcasecmp(GSTR(nptr), name) == 0)) {
                if (seen == want) return child;
                seen++;
            }
        }
        node = next;
    }
    return 0u;
}

static int ui_resolve_trait(const char *path, uint32_t *out_tile, char *out_trait, size_t trait_sz) {
    *out_tile = 0u;
    if (trait_sz) out_trait[0] = '\0';
    if (!path || !path[0]) return 0;

    char buf[512];
    size_t k = 0u;
    for (const char *p = path; *p && k + 1 < sizeof buf; p++) {
        buf[k++] = (*p == '\\') ? '/' : *p;
    }
    buf[k] = '\0';
    while (k > 0u && buf[k - 1u] == '/') buf[--k] = '\0';
    char *start = buf;
    while (*start == '/') start++;
    char *last_slash = strrchr(start, '/');
    if (!last_slash || !last_slash[1]) return 0;
    *last_slash = '\0';
    snprintf(out_trait, trait_sz, "%s", last_slash + 1);

    char *save = NULL;
    char *tok = strtok_r(start, "/", &save);
    if (!tok) return 0;
    uint32_t idx = 0u;
    parse_segment_index(tok, &idx);
    uint32_t cur = ui_find_menu(tok, idx);
    while (cur && (tok = strtok_r(NULL, "/", &save)) != NULL) {
        parse_segment_index(tok, &idx);
        cur = ui_find_child(cur, tok, idx);
    }
    *out_tile = cur;
    return cur != 0u;
}

static uint32_t ui_trait_id(CPU *c, const char *trait) {
    if (!g_tile_trait_id_fn || !trait || !trait[0]) return FNV_INVALID_TRAIT_ID;
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 256u) & ~15u;
    size_t len = strlen(trait);
    if (len >= 255u) len = 254u;
    memcpy(MEM + scratch, trait, len);
    MEM[scratch + len] = '\0';
    SETREG(c, R_ESP, scratch);
    uint32_t tid = guest_call_cdecl(c, g_tile_trait_id_fn, 1, &scratch);
    SETREG(c, R_ESP, saved_esp);
    return tid;
}

static double ui_get_float(CPU *c, const char *path) {
    uint32_t tile = 0u;
    char trait[256];
    if (!ui_resolve_trait(path, &tile, trait, sizeof trait)) return 0.0;
    uint32_t tid = ui_trait_id(c, trait);
    if (tid != FNV_INVALID_TRAIT_ID && g_tile_get_value_fn) {
        uint32_t val = guest_call_thiscall(c, g_tile_get_value_fn, tile, 1, &tid);
        if (val) {
            float fv = 0.0f;
            memcpy(&fv, MEM + val + 0x08u, 4);
            return (double)fv;
        }
    }
    if (strcasecmp(trait, "childcount") == 0) {
        return (double)G32(tile + 0x0cu);
    }
    return 0.0;
}

static int ui_set_float(CPU *c, const char *path, float val) {
    uint32_t tile = 0u;
    char trait[256];
    if (!g_tile_set_float_fn || !ui_resolve_trait(path, &tile, trait, sizeof trait)) return 0;
    uint32_t tid = ui_trait_id(c, trait);
    if (tid == FNV_INVALID_TRAIT_ID) return 0;
    uint32_t fbits = 0u;
    memcpy(&fbits, &val, 4);
    uint32_t args[3] = {tid, fbits, 1u};
    guest_call_thiscall(c, g_tile_set_float_fn, tile, 3, args);
    return 1;
}

static int ui_set_string(CPU *c, const char *path, const char *val) {
    uint32_t tile = 0u;
    char trait[256];
    if (!g_tile_set_string_fn || !ui_resolve_trait(path, &tile, trait, sizeof trait)) return 0;
    uint32_t tid = ui_trait_id(c, trait);
    if (tid == FNV_INVALID_TRAIT_ID) return 0;
    const char *s = val ? val : "";
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 512u) & ~15u;
    size_t len = strlen(s);
    if (len >= 511u) len = 510u;
    memcpy(MEM + scratch, s, len);
    MEM[scratch + len] = '\0';
    SETREG(c, R_ESP, scratch);
    uint32_t args[3] = {tid, scratch, 1u};
    guest_call_thiscall(c, g_tile_set_string_fn, tile, 3, args);
    SETREG(c, R_ESP, saved_esp);
    return 1;
}

static void cmd_get_ui_float(CPU *c) {
    enum { STR_BUF_SZ = 512 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - STR_BUF_SZ) & ~15u;
    memset(MEM + scratch, 0, STR_BUF_SZ);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    char path[STR_BUF_SZ];
    if (ok) {
        memcpy(path, MEM + scratch, STR_BUF_SZ);
        path[STR_BUF_SZ - 1] = '\0';
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), ui_get_float(c, path));
    RET(c, 1, 0);
}

static void cmd_set_ui_float(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t str_addr = scratch;
    uint32_t val_addr = scratch + STR_BUF_SZ;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {str_addr, val_addr};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    char path[STR_BUF_SZ];
    float val = 0.0f;
    if (ok) {
        memcpy(path, MEM + str_addr, STR_BUF_SZ);
        path[STR_BUF_SZ - 1] = '\0';
        memcpy(&val, MEM + val_addr, 4);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), ui_set_float(c, path, val) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void cmd_set_ui_string(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 512 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t path_addr = scratch;
    uint32_t val_addr = scratch + STR_BUF_SZ;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {path_addr, val_addr};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    char path[STR_BUF_SZ], val[STR_BUF_SZ];
    if (ok) {
        memcpy(path, MEM + path_addr, STR_BUF_SZ);
        path[STR_BUF_SZ - 1] = '\0';
        memcpy(val, MEM + val_addr, STR_BUF_SZ);
        val[STR_BUF_SZ - 1] = '\0';
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), ui_set_string(c, path, val) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void cmd_set_ui_string_ex(CPU *c) {
    enum { STR_BUF_SZ = 512, NUM_FLOATS = 20, TOTAL_SCRATCH = 512 + 512 + 4 * 20 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t path_addr = scratch;
    uint32_t fmt_addr = scratch + STR_BUF_SZ;
    uint32_t flt_base = fmt_addr + STR_BUF_SZ;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);

    uint32_t out_ptrs[2 + NUM_FLOATS];
    out_ptrs[0] = path_addr;
    out_ptrs[1] = fmt_addr;
    for (int i = 0; i < NUM_FLOATS; i++) {
        out_ptrs[2 + i] = flt_base + 4u * (uint32_t)i;
    }
    int ok = extract_args(c, saved_esp, 2 + NUM_FLOATS, out_ptrs);
    char path[STR_BUF_SZ], fmt[STR_BUF_SZ], formatted[STR_BUF_SZ];
    float vals[NUM_FLOATS];
    if (ok) {
        memcpy(path, MEM + path_addr, STR_BUF_SZ);
        path[STR_BUF_SZ - 1] = '\0';
        memcpy(fmt, MEM + fmt_addr, STR_BUF_SZ);
        fmt[STR_BUF_SZ - 1] = '\0';
        memcpy(vals, MEM + flt_base, sizeof vals);
        format_printc_safe(formatted, sizeof formatted, fmt, vals, NUM_FLOATS);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), ui_set_string(c, path, formatted) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

// ---- Mod INI config helpers (GetModINISetting / SetModINISetting) --------------------------

// Same host file layer the Win32 shims use, so a manager's overwrite directory and mod overlay
// apply to mod configs too. Declared locally: script_ext.c does not otherwise pull in the shims.
extern void host_path(const char *win, char *out, size_t n);
extern void host_path_for_write(const char *win, char *out, size_t n);

static void mkdir_p_host(const char *path) {
    char tmp[1024];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *q = tmp + 1; *q; q++) {
        if (*q != '/') continue;
        *q = '\0';
        mkdir(tmp, 0755);
        *q = '/';
    }
    mkdir(tmp, 0755);
}

static void resolve_ci_component(const char *parent, const char *want, char *out, size_t out_sz) {
    snprintf(out, out_sz, "%s/%s", parent, want);
    struct stat st;
    if (lstat(out, &st) == 0) return;
    DIR *d = opendir(parent);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (strcasecmp(e->d_name, want) == 0) {
            snprintf(out, out_sz, "%s/%s", parent, e->d_name);
            break;
        }
    }
    closedir(d);
}

static int parse_mod_ini_spec(const char *spec,
                              char *file_out, size_t file_sz,
                              char *sec_out, size_t sec_sz,
                              char *key_out, size_t key_sz) {
    if (!spec || !spec[0]) return 0;
    char norm[512];
    size_t k = 0u;
    for (const char *p = spec; *p && k + 1 < sizeof norm; p++) {
        norm[k++] = (*p == '\\') ? '/' : *p;
    }
    norm[k] = '\0';
    char *s1 = strchr(norm, '/');
    if (!s1 || s1 == norm) return 0;
    *s1 = '\0';
    char *s2 = strchr(s1 + 1, '/');
    if (!s2 || s2 == s1 + 1 || !s2[1]) return 0;
    *s2 = '\0';
    if (strstr(norm, "..") || strchr(norm, ':')) return 0;

    size_t flen = strlen(norm);
    if (flen >= 4u && strcasecmp(norm + flen - 4u, ".ini") == 0) {
        snprintf(file_out, file_sz, "%s", norm);
    } else {
        snprintf(file_out, file_sz, "%s.ini", norm);
    }
    snprintf(sec_out, sec_sz, "%s", s1 + 1);
    snprintf(key_out, key_sz, "%s", s2 + 1);
    return 1;
}

// "Data\Config\<file_name>" resolved through the host file layer: reads follow the mod overlay,
// writes are redirected into the mod manager's overwrite directory when one is configured.
static int resolve_mod_ini_path(const char *file_name, int create_dirs, char *out, size_t out_sz) {
    char win[768];
    snprintf(win, sizeof win, "Data\\Config\\%s", file_name ? file_name : "");
    if (create_dirs) host_path_for_write(win, out, out_sz);
    else host_path(win, out, out_sz);
    if (out[0]) {
        if (create_dirs) {
            char parent[1024];
            snprintf(parent, sizeof parent, "%s", out);
            char *slash = strrchr(parent, '/');
            if (slash && slash != parent) { *slash = 0; mkdir_p_host(parent); }
        }
        return 1;
    }
    const char *root = getenv("FNV_ROOT");                        // host_path cannot fail, but stay safe
    if (!root || !root[0]) root = ".";
    char p1[1024], p2[1024];
    resolve_ci_component(root, "Data", p1, sizeof p1);
    if (create_dirs) mkdir(p1, 0755);
    resolve_ci_component(p1, "Config", p2, sizeof p2);
    if (create_dirs) mkdir(p2, 0755);
    resolve_ci_component(p2, file_name, out, out_sz);
    return 1;
}

static char *trim_ws(char *s) {
    while (*s && isspace((unsigned char)*s)) s++;
    size_t n = strlen(s);
    while (n > 0u && isspace((unsigned char)s[n - 1u])) s[--n] = '\0';
    return s;
}

static double ini_read_float(const char *path, const char *section, const char *key) {
    FILE *fp = fopen(path, "r");
    if (!fp) return 0.0;
    char line[2048];
    int in_sec = 0;
    double res = 0.0;
    while (fgets(line, sizeof line, fp)) {
        char *t = trim_ws(line);
        if (!t[0] || t[0] == ';' || t[0] == '#') continue;
        if (t[0] == '[') {
            char *end = strchr(t + 1, ']');
            if (end) {
                *end = '\0';
                in_sec = (strcasecmp(trim_ws(t + 1), section) == 0);
            }
            continue;
        }
        if (!in_sec) continue;
        char *eq = strchr(t, '=');
        if (!eq) continue;
        *eq = '\0';
        if (strcasecmp(trim_ws(t), key) == 0) {
            char *v = trim_ws(eq + 1);
            char *endp = NULL;
            double d = strtod(v, &endp);
            if (endp && endp != v) res = d;
            break;
        }
    }
    fclose(fp);
    return res;
}

static int ini_write_float(const char *path, const char *section, const char *key, float val) {
    char formatted_val[64];
    snprintf(formatted_val, sizeof formatted_val, "%.4f", (double)val);

    char **lines = NULL;
    size_t nlines = 0u, cap = 0u;
    FILE *fp = fopen(path, "r");
    if (fp) {
        char buf[2048];
        while (fgets(buf, sizeof buf, fp)) {
            size_t len = strlen(buf);
            while (len > 0u && (buf[len - 1u] == '\n' || buf[len - 1u] == '\r')) buf[--len] = '\0';
            if (nlines >= cap) {
                size_t ncap = cap ? cap * 2u : 64u;
                char **nl = (char **)realloc(lines, ncap * sizeof *nl);
                if (!nl) { fclose(fp); for (size_t i = 0; i < nlines; i++) free(lines[i]); free(lines); return 0; }
                lines = nl;
                cap = ncap;
            }
            lines[nlines++] = strdup(buf);
        }
        fclose(fp);
    }

    int in_sec = 0;
    int sec_found = 0;
    int key_updated = 0;
    size_t insert_at = nlines;
    char newline[512];
    snprintf(newline, sizeof newline, "%s=%s", key, formatted_val);

    for (size_t i = 0; i < nlines; i++) {
        char tmp[2048];
        snprintf(tmp, sizeof tmp, "%s", lines[i]);
        char *t = trim_ws(tmp);
        if (!t[0] || t[0] == ';' || t[0] == '#') continue;
        if (t[0] == '[') {
            if (in_sec && !key_updated) {
                insert_at = i;
                break;
            }
            char *end = strchr(t + 1, ']');
            if (end) {
                *end = '\0';
                in_sec = (strcasecmp(trim_ws(t + 1), section) == 0);
                if (in_sec) sec_found = 1;
            }
            continue;
        }
        if (in_sec) {
            char *eq = strchr(t, '=');
            if (eq) {
                *eq = '\0';
                if (strcasecmp(trim_ws(t), key) == 0) {
                    free(lines[i]);
                    lines[i] = strdup(newline);
                    key_updated = 1;
                    break;
                }
            }
            insert_at = i + 1u;
        }
    }

    FILE *out = fopen(path, "w");
    if (!out) {
        for (size_t i = 0; i < nlines; i++) free(lines[i]);
        free(lines);
        return 0;
    }
    for (size_t i = 0; i < nlines; i++) {
        if (!key_updated && sec_found && i == insert_at) {
            fprintf(out, "%s\n", newline);
        }
        fprintf(out, "%s\n", lines[i]);
        free(lines[i]);
    }
    free(lines);
    if (!key_updated) {
        if (!sec_found) {
            fprintf(out, "[%s]\n%s\n", section, newline);
        } else if (insert_at >= nlines) {
            fprintf(out, "%s\n", newline);
        }
    }
    fclose(out);
    return 1;
}

static void cmd_get_mod_ini(CPU *c) {
    enum { STR_BUF_SZ = 512 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - STR_BUF_SZ) & ~15u;
    memset(MEM + scratch, 0, STR_BUF_SZ);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[1] = {scratch};
    int ok = extract_args(c, saved_esp, 1, out_ptrs);
    char file[256], sec[128], key[128];
    double res = 0.0;
    if (ok && parse_mod_ini_spec(GSTR(scratch), file, sizeof file, sec, sizeof sec, key, sizeof key)) {
        char path[1024];
        resolve_mod_ini_path(file, 0, path, sizeof path);
        res = ini_read_float(path, sec, key);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), res);
    RET(c, 1, 0);
}

static void cmd_set_mod_ini(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t str_addr = scratch;
    uint32_t val_addr = scratch + STR_BUF_SZ;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {str_addr, val_addr};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    char file[256], sec[128], key[128];
    float val = 0.0f;
    int written = 0;
    if (ok && parse_mod_ini_spec(GSTR(str_addr), file, sizeof file, sec, sizeof sec, key, sizeof key)) {
        memcpy(&val, MEM + val_addr, 4);
        char path[1024];
        resolve_mod_ini_path(file, 1, path, sizeof path);
        written = ini_write_float(path, sec, key, val);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), written ? 1.0 : 0.0);
    RET(c, 1, 0);
}

// ---- Clean-room MCM 1.5 path builders & handlers (0x21C2..0x21C8) -------------------------

static int build_mcm_path(int32_t menu, int32_t item, const char *trait, char *out, size_t out_sz) {
    const char *t = trait ? trait : "";
    while (*t == '/') t++;
    if (!t[0]) return 0;

    switch (menu) {
    case 0:
        snprintf(out, out_sz, "StartMenu/MCM/%s", t);
        return 1;
    case 1:
        if (item > 0) snprintf(out, out_sz, "StartMenu/MCM/MCM_Options/Option%d/%s", item, t);
        else snprintf(out, out_sz, "StartMenu/MCM/MCM_Options/%s", t);
        return 1;
    case 2:
        snprintf(out, out_sz, "StartMenu/MCM/MCM_Scale/%s", t);
        return 1;
    case 3:
        if (item > 0) snprintf(out, out_sz, "StartMenu/MCM/MCM_List/Item%d/%s", item, t);
        else snprintf(out, out_sz, "StartMenu/MCM/MCM_List/%s", t);
        return 1;
    case 4:
        snprintf(out, out_sz, "StartMenu/MCM/MCM_Trigger/%s", t);
        return 1;
    case 5:
        if (item >= 24 && item <= 33) {
            snprintf(out, out_sz, "StartMenu/MCM/MCM_ModList/SubMenu%d/%s", item - 23, t);
        } else if (item >= 1 && item <= 23) {
            snprintf(out, out_sz, "StartMenu/MCM/MCM_ModList/Mod%d/%s", item, t);
        } else {
            snprintf(out, out_sz, "StartMenu/MCM/MCM_ModList/%s", t);
        }
        return 1;
    case 9:
        snprintf(out, out_sz, "StartMenu/MCM/MCM_Info/%s", t);
        return 1;
    case 15:
        snprintf(out, out_sz, "StartMenu/MCM/MCM_Input/%s", t);
        return 1;
    case 17:
        snprintf(out, out_sz, "StartMenu/MCM/MCM_Images/%s", t);
        return 1;
    default:
        return 0;
    }
}

static void cmd_get_mcm_float(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t trait_addr = scratch;
    uint32_t menu_addr = scratch + STR_BUF_SZ;
    uint32_t item_addr = scratch + STR_BUF_SZ + 4u;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[3] = {menu_addr, item_addr, trait_addr};
    int ok = extract_args(c, saved_esp, 3, out_ptrs);
    int32_t menu = (int32_t)G32(menu_addr);
    int32_t item = (int32_t)G32(item_addr);
    char path[768];
    int has_path = ok ? build_mcm_path(menu, item, GSTR(trait_addr), path, sizeof path) : 0;
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), has_path ? ui_get_float(c, path) : 0.0);
    RET(c, 1, 0);
}

static void cmd_set_mcm_float(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t trait_addr = scratch;
    uint32_t menu_addr = scratch + STR_BUF_SZ;
    uint32_t item_addr = scratch + STR_BUF_SZ + 4u;
    uint32_t val_addr = scratch + STR_BUF_SZ + 8u;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[4] = {menu_addr, item_addr, trait_addr, val_addr};
    int ok = extract_args(c, saved_esp, 4, out_ptrs);
    int32_t menu = (int32_t)G32(menu_addr);
    int32_t item = (int32_t)G32(item_addr);
    float val = 0.0f;
    memcpy(&val, MEM + val_addr, 4);
    char path[768];
    int has_path = ok ? build_mcm_path(menu, item, GSTR(trait_addr), path, sizeof path) : 0;
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }
    set_result_double(ARG(c, 6), (has_path && ui_set_float(c, path, val)) ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void cmd_set_mcm_float_mass(CPU *c) {
    enum { STR_BUF_SZ = 512, TOTAL_SCRATCH = 512 + 32 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t trait_addr = scratch;
    uint32_t menu_addr = scratch + STR_BUF_SZ;
    uint32_t start_addr = scratch + STR_BUF_SZ + 4u;
    uint32_t end_addr = scratch + STR_BUF_SZ + 8u;
    uint32_t val_addr = scratch + STR_BUF_SZ + 12u;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[5] = {menu_addr, start_addr, end_addr, trait_addr, val_addr};
    int ok = extract_args(c, saved_esp, 5, out_ptrs);
    int32_t menu = (int32_t)G32(menu_addr);
    int32_t start_item = (int32_t)G32(start_addr);
    int32_t end_item = (int32_t)G32(end_addr);
    char trait[STR_BUF_SZ];
    float val = 0.0f;
    if (ok) {
        memcpy(trait, MEM + trait_addr, STR_BUF_SZ);
        trait[STR_BUF_SZ - 1] = '\0';
        memcpy(&val, MEM + val_addr, 4);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }

    int applied = 0;
    if (end_item >= start_item && (end_item - start_item) <= 256) {
        for (int32_t i = start_item; i <= end_item; i++) {
            char path[768];
            if (build_mcm_path(menu, i, trait, path, sizeof path)) {
                applied |= ui_set_float(c, path, val);
            }
        }
    }
    set_result_double(ARG(c, 6), applied ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void handle_set_mcm_string(CPU *c, int is_mass) {
    enum { STR_BUF_SZ = 512, NUM_FLOATS = 9, TOTAL_SCRATCH = 512 + 512 + 16 + 4 * 9 + 16 };
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - TOTAL_SCRATCH) & ~15u;
    uint32_t trait_addr = scratch;
    uint32_t fmt_addr = scratch + STR_BUF_SZ;
    uint32_t menu_addr = fmt_addr + STR_BUF_SZ;
    uint32_t i1_addr = menu_addr + 4u;
    uint32_t i2_addr = menu_addr + 8u;
    uint32_t flt_base = menu_addr + 16u;
    memset(MEM + scratch, 0, TOTAL_SCRATCH);
    SETREG(c, R_ESP, scratch);

    uint32_t out_ptrs[14];
    int idx = 0;
    out_ptrs[idx++] = menu_addr;
    out_ptrs[idx++] = i1_addr;
    if (is_mass) out_ptrs[idx++] = i2_addr;
    out_ptrs[idx++] = trait_addr;
    out_ptrs[idx++] = fmt_addr;
    for (int i = 0; i < NUM_FLOATS; i++) {
        out_ptrs[idx++] = flt_base + 4u * (uint32_t)i;
    }

    int ok = extract_args(c, saved_esp, idx, out_ptrs);
    int32_t menu = (int32_t)G32(menu_addr);
    int32_t start_item = (int32_t)G32(i1_addr);
    int32_t end_item = is_mass ? (int32_t)G32(i2_addr) : start_item;
    char trait[STR_BUF_SZ], fmt[STR_BUF_SZ], formatted[STR_BUF_SZ];
    float vals[NUM_FLOATS];
    if (ok) {
        memcpy(trait, MEM + trait_addr, STR_BUF_SZ);
        trait[STR_BUF_SZ - 1] = '\0';
        memcpy(fmt, MEM + fmt_addr, STR_BUF_SZ);
        fmt[STR_BUF_SZ - 1] = '\0';
        memcpy(vals, MEM + flt_base, sizeof vals);
        format_printc_safe(formatted, sizeof formatted, fmt, vals, NUM_FLOATS);
    }
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }

    int applied = 0;
    if (end_item >= start_item && (end_item - start_item) <= 256) {
        for (int32_t i = start_item; i <= end_item; i++) {
            char path[768];
            if (build_mcm_path(menu, i, trait, path, sizeof path)) {
                applied |= ui_set_string(c, path, formatted);
            }
        }
    }
    set_result_double(ARG(c, 6), applied ? 1.0 : 0.0);
    RET(c, 1, 0);
}

static void cmd_set_mcm_string(CPU *c) { handle_set_mcm_string(c, 0); }
static void cmd_set_mcm_string_mass(CPU *c) { handle_set_mcm_string(c, 1); }

static void cmd_set_mcm_mod_list(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 32u) & ~15u;
    memset(MEM + scratch, 0, 32u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[5] = {
        scratch + 0u, scratch + 4u, scratch + 8u, scratch + 12u, scratch + 16u,
    };
    int ok = extract_args(c, saved_esp, 5, out_ptrs);
    int32_t slot = (int32_t)G32(scratch + 0u);
    int32_t enable = (int32_t)G32(scratch + 4u);
    int32_t mod_idx = (int32_t)G32(scratch + 8u);
    int32_t mod_idx2 = (int32_t)G32(scratch + 12u);
    uint32_t item_ref = G32(scratch + 16u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }

    if ((slot >= 1 && slot <= 23) || (slot >= 24 && slot <= 33)) {
        char mod_prefix[96], title_path[128], pbuf[160];
        if (slot <= 23) {
            snprintf(mod_prefix, sizeof mod_prefix, "StartMenu/MCM/MCM_ModList/Mod%d/", slot);
            snprintf(title_path, sizeof title_path, "StartMenu/MCM/MCM_ModTitle/Title%d/string", slot);
        } else {
            int sub = slot - 23;
            snprintf(mod_prefix, sizeof mod_prefix, "StartMenu/MCM/MCM_ModList/SubMenu%d/", sub);
            snprintf(title_path, sizeof title_path, "StartMenu/MCM/MCM_ModTitle/SubTitle%d/string", sub);
        }
        snprintf(pbuf, sizeof pbuf, "%s_enable", mod_prefix);
        ui_set_float(c, pbuf, (float)enable);
        snprintf(pbuf, sizeof pbuf, "%s_modIndex", mod_prefix);
        ui_set_float(c, pbuf, (float)mod_idx);
        snprintf(pbuf, sizeof pbuf, "%s_modIndex2", mod_prefix);
        ui_set_float(c, pbuf, (float)mod_idx2);

        if (item_ref) {
            uint32_t name_ptr = g_get_fullname_fn ? guest_call_cdecl(c, g_get_fullname_fn, 1, &item_ref) : 0u;
            const char *name = (name_ptr && GSTR(name_ptr)) ? GSTR(name_ptr) : "";
            snprintf(pbuf, sizeof pbuf, "%stext/string", mod_prefix);
            ui_set_string(c, pbuf, name);
            ui_set_string(c, title_path, name);
            if (getenv("FNV_TRACE_SCRIPT")) {
                static uint32_t log_cnt;
                if (log_cnt < 32u) {
                    log_cnt++;
                    fprintf(stderr, "[nvse-lite:SetMCMModList] slot=%d enable=%d mod=%d idx2=%d fid=%#x name=%s\n",
                            slot, enable, mod_idx, mod_idx2, G32(item_ref + 0x0cu), name);
                }
            }
        }
    }
    set_result_double(ARG(c, 6), 0.0);
    RET(c, 1, 0);
}

static void cmd_get_mcm_list_width(CPU *c) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t scratch = (saved_esp - 16u) & ~15u;
    P32(scratch, 0u);
    P32(scratch + 4u, 0u);
    SETREG(c, R_ESP, scratch);
    uint32_t out_ptrs[2] = {scratch, scratch + 4u};
    int ok = extract_args(c, saved_esp, 2, out_ptrs);
    int32_t type = (int32_t)G32(scratch);
    int32_t item = (int32_t)G32(scratch + 4u);
    SETREG(c, R_ESP, saved_esp);
    if (!ok) { RET(c, 0, 0); return; }

    double width = 0.0;
    char path[128];
    if (type == 1 && item > 0) {
        snprintf(path, sizeof path, "StartMenu/MCM/MCM_ModList/Mod%d/text/width", item);
        width = ui_get_float(c, path);
    } else if (type == 2 && item > 0) {
        snprintf(path, sizeof path, "StartMenu/MCM/MCM_ModList/SubMenu%d/text/width", item);
        width = ui_get_float(c, path);
    }
    set_result_double(ARG(c, 6), width);
    RET(c, 1, 0);
}

// ---- command registration helpers ----------------------------------------------------------

static void write_cmd_entry(uint32_t table_base,
                            uint32_t opcode,
                            const char *long_name,
                            const char *short_name,
                            const char *help_text,
                            uint16_t needs_parent,
                            uint16_t num_params,
                            const NativeParamDesc *params,
                            uint32_t execute_fn,
                            uint32_t parse_fn,
                            uint32_t eval_fn,
                            uint32_t flags) {
    uint32_t idx = opcode - FNV_OPCODE_BASE;
    uint32_t slot = table_base + idx * CMD_SIZE;
    uint32_t params_addr = 0u;
    if (num_params > 0 && params) {
        params_addr = gmalloc((uint32_t)num_params * PARAM_SIZE);
        for (uint16_t i = 0; i < num_params; i++) {
            uint32_t p = params_addr + (uint32_t)i * PARAM_SIZE;
            P32(p + 0u, guest_strdup(params[i].type_str));
            P32(p + 4u, params[i].type_id);
            P32(p + 8u, params[i].is_optional);
        }
    }
    P32(slot + 0x00u, guest_strdup(long_name));
    P32(slot + 0x04u, guest_strdup(short_name));
    P32(slot + 0x08u, opcode);
    P32(slot + 0x0cu, guest_strdup(help_text));
    write_u16(slot + 0x10u, needs_parent);
    write_u16(slot + 0x12u, num_params);
    P32(slot + 0x14u, params_addr);
    P32(slot + 0x18u, execute_fn);
    P32(slot + 0x1cu, parse_fn);
    P32(slot + 0x20u, eval_fn);
    P32(slot + 0x24u, flags);
}

static int import_console_command(uint32_t table_base,
                                  uint32_t opcode,
                                  uint32_t vanilla_console_base,
                                  uint32_t console_count,
                                  const char *name) {
    if (!vanilla_console_base) return 0;
    for (uint32_t i = 0; i < console_count; i++) {
        uint32_t src = vanilla_console_base + i * CMD_SIZE;
        uint32_t name_ptr = G32(src + 0x00u);
        if (name_ptr && strcasecmp(GSTR(name_ptr), name) == 0) {
            uint32_t dst = table_base + (opcode - FNV_OPCODE_BASE) * CMD_SIZE;
            memcpy(MEM + dst, MEM + src, CMD_SIZE);
            P32(dst + 0x08u, opcode);
            return 1;
        }
    }
    return 0;
}

void script_ext_init_table(uint32_t vanilla_script_base,
                           uint32_t vanilla_console_base,
                           uint32_t console_count,
                           uint32_t parse_fn,
                           uint32_t extract_fn,
                           uint32_t console_print_fn,
                           uint32_t lookup_form_fn) {
    const char *env = getenv("FNV_SCRIPT_EXT");
    if (!env || !env[0] || strcmp(env, "0") == 0) {
        return;
    }

    g_extract_fn = extract_fn;
    g_console_print_fn = console_print_fn;
    g_lookup_form_fn = lookup_form_fn;
    memset(g_disabled_keys, 0, sizeof g_disabled_keys);
    memset(g_disabled_controls, 0, sizeof g_disabled_controls);
    input_script_reset_overrides();
    script_ext_reset_session_state();
    g_empty_str = gmalloc(4);
    MEM[g_empty_str] = '\0';

    uint32_t ext_table = gmalloc(EXT_TABLE_COUNT * CMD_SIZE);
    memset(MEM + ext_table, 0, EXT_TABLE_COUNT * CMD_SIZE);

    // 1. Copy vanilla ScriptCommands (0x1000..0x127F) intact.
    memcpy(MEM + ext_table, MEM + vanilla_script_base, FNV_VANILLA_SCRIPT_COUNT * CMD_SIZE);

    // 2. Pad gap 0x1280..0x13FF so direct indexing remains valid.
    for (uint32_t op = 0x1280u; op < 0x1400u; op++) {
        write_cmd_entry(ext_table, op, "", "", "", 0, 0, NULL, 0u, parse_fn, 0u, 0u);
    }

    // 3. Populate 0x1400..0x3FFF with safe unimplemented sentinel by default.
    uint32_t unimpl_exec = script_thunk_alloc("nvse_unimplemented", cmd_unimplemented);
    for (uint32_t op = 0x1400u; op < 0x1000u + EXT_TABLE_COUNT; op++) {
        write_cmd_entry(ext_table, op, "", "", "", 0, 0, NULL, unimpl_exec, parse_fn, 0u, 0u);
    }

    // 4. Register clean-room NVSE & MCM 1.5 commands at standard opcodes.
    uint32_t registered = 0;

    write_cmd_entry(ext_table, 0x1400u, "GetNVSEVersion", "", "returns the installed version of NVSE",
                    0, 0, NULL,
                    script_thunk_alloc("GetNVSEVersion", cmd_get_nvse_version),
                    parse_fn,
                    script_thunk_alloc("Eval_GetNVSEVersion", eval_get_nvse_version), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1401u, "GetNVSERevision", "", "returns the minor revision of NVSE",
                    0, 0, NULL,
                    script_thunk_alloc("GetNVSERevision", cmd_get_nvse_revision),
                    parse_fn,
                    script_thunk_alloc("Eval_GetNVSERevision", eval_get_nvse_revision), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1402u, "GetNVSEBeta", "", "returns the beta version of NVSE",
                    0, 0, NULL,
                    script_thunk_alloc("GetNVSEBeta", cmd_get_nvse_beta),
                    parse_fn,
                    script_thunk_alloc("Eval_GetNVSEBeta", eval_get_nvse_beta), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1403u, "GetBaseObject", "gbo", "returns the base form of a reference",
                    1, 0, NULL,
                    script_thunk_alloc("GetBaseObject", cmd_get_base_object),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_opt_any_form[1] = {{"form", PARAM_ANY_FORM, 1}};
    write_cmd_entry(ext_table, 0x1406u, "GetValue", "", "returns the gold value of a form",
                    0, 1, p_opt_any_form,
                    script_thunk_alloc("GetValue", cmd_get_value),
                    parse_fn,
                    script_thunk_alloc("Eval_GetValue", eval_get_value), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x140Au, "GetType", "", "returns the form type ID of an object",
                    0, 1, p_opt_any_form,
                    script_thunk_alloc("GetType", cmd_get_type),
                    parse_fn,
                    script_thunk_alloc("Eval_GetType", eval_get_type), 0u);
    registered++;

    // 0x1435..0x143E: standard console commands imported into script table
    static const char *const imported_console_cmds[10] = {
        "SetGameSetting", "SetINISetting", "GetINISetting", "RefreshINI", "Save",
        "SaveINI", "QuitGame", "LoadGame", "CloseAllMenus", "SetVel",
    };
    for (uint32_t i = 0; i < 10u; i++) {
        if (import_console_command(ext_table, 0x1435u + i, vanilla_console_base, console_count,
                                   imported_console_cmds[i])) {
            registered++;
        }
    }

    static const NativeParamDesc p_formlist[1] = {{"formList", PARAM_FORM_LIST, 0}};
    write_cmd_entry(ext_table, 0x143Fu, "ListGetCount", "", "returns the number of forms in a FormList",
                    0, 1, p_formlist,
                    script_thunk_alloc("ListGetCount", cmd_list_get_count),
                    parse_fn,
                    script_thunk_alloc("Eval_ListGetCount", eval_list_get_count), 0u);
    registered++;

    static const NativeParamDesc p_list_nth[2] = {
        {"formList", PARAM_FORM_LIST, 0},
        {"index", PARAM_INT, 0},
    };
    write_cmd_entry(ext_table, 0x1440u, "ListGetNthForm", "", "returns the nth form in a FormList",
                    0, 2, p_list_nth,
                    script_thunk_alloc("ListGetNthForm", cmd_list_get_nth_form),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_list_add[3] = {
        {"formList", PARAM_FORM_LIST, 0},
        {"form", PARAM_ANY_FORM, 0},
        {"index", PARAM_INT, 1},
    };
    write_cmd_entry(ext_table, 0x1442u, "ListAddForm", "", "adds a form to a FormList",
                    0, 3, p_list_add,
                    script_thunk_alloc("ListAddForm", cmd_list_add_form),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x144Eu, "GetNumItems", "", "returns distinct item count in container",
                    1, 0, NULL,
                    script_thunk_alloc("GetNumItems", cmd_get_num_items),
                    parse_fn,
                    script_thunk_alloc("Eval_GetNumItems", eval_get_num_items), 0u);
    registered++;

    static const NativeParamDesc p_is_key_pressed[2] = {
        {"key", PARAM_INT, 0},
        {"includeDisabled", PARAM_INT, 1},
    };
    write_cmd_entry(ext_table, 0x1453u, "IsKeyPressed", "", "returns 1 if key scancode is pressed",
                    0, 2, p_is_key_pressed,
                    script_thunk_alloc("IsKeyPressed", cmd_is_key_pressed),
                    parse_fn,
                    script_thunk_alloc("Eval_IsKeyPressed", eval_is_key_pressed), 0u);
    registered++;

    static const NativeParamDesc p_one_key[1] = {{"key", PARAM_INT, 0}};
    write_cmd_entry(ext_table, 0x1454u, "TapKey", "", "taps a DirectInput key scancode",
                    0, 1, p_one_key, script_thunk_alloc("TapKey", cmd_tap_key), parse_fn, 0u, 0u);
    registered++;
    write_cmd_entry(ext_table, 0x1455u, "HoldKey", "", "holds a DirectInput key scancode",
                    0, 1, p_one_key, script_thunk_alloc("HoldKey", cmd_hold_key), parse_fn, 0u, 0u);
    registered++;
    write_cmd_entry(ext_table, 0x1456u, "ReleaseKey", "", "releases a DirectInput key scancode",
                    0, 1, p_one_key, script_thunk_alloc("ReleaseKey", cmd_release_key), parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1459u, "GetNumKeysPressed", "gnkp", "returns number of keys currently held",
                    0, 0, NULL,
                    script_thunk_alloc("GetNumKeysPressed", cmd_get_num_keys_pressed),
                    parse_fn,
                    script_thunk_alloc("Eval_GetNumKeysPressed", eval_get_num_keys_pressed), 0u);
    registered++;

    static const NativeParamDesc p_nth[1] = {{"which", PARAM_INT, 0}};
    write_cmd_entry(ext_table, 0x145Au, "GetKeyPress", "gkp", "returns the nth pressed key scancode",
                    0, 1, p_nth,
                    script_thunk_alloc("GetKeyPress", cmd_get_key_press),
                    parse_fn,
                    script_thunk_alloc("Eval_GetKeyPress", eval_get_key_press), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x145Bu, "GetNumMouseButtonsPressed", "gnmbp",
                    "returns number of mouse buttons currently held",
                    0, 0, NULL,
                    script_thunk_alloc("GetNumMouseButtonsPressed", cmd_get_num_mouse_buttons_pressed),
                    parse_fn,
                    script_thunk_alloc("Eval_GetNumMouseButtonsPressed", eval_get_num_mouse_buttons_pressed), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x145Cu, "GetMouseButtonPress", "gmbp",
                    "returns the nth pressed mouse button scancode",
                    0, 1, p_nth,
                    script_thunk_alloc("GetMouseButtonPress", cmd_get_mouse_button_press),
                    parse_fn,
                    script_thunk_alloc("Eval_GetMouseButtonPress", eval_get_mouse_button_press), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1457u, "DisableKey", "", "prevents a key from registering input",
                    0, 1, p_one_key, script_thunk_alloc("DisableKey", cmd_disable_key), parse_fn, 0u, 0u);
    registered++;
    write_cmd_entry(ext_table, 0x1458u, "EnableKey", "", "re-enables a disabled key",
                    0, 1, p_one_key, script_thunk_alloc("EnableKey", cmd_enable_key), parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_get_ctrl[2] = {
        {"control", PARAM_INT, 0},
        {"type", PARAM_INT, 1},
    };
    write_cmd_entry(ext_table, 0x145Du, "GetControl", "", "returns the scancode bound to a control",
                    0, 2, p_get_ctrl,
                    script_thunk_alloc("GetControl", cmd_get_control),
                    parse_fn,
                    script_thunk_alloc("Eval_GetControl", eval_get_control), 0u);
    registered++;

    static const NativeParamDesc p_one_ctrl[1] = {{"control", PARAM_INT, 0}};
    write_cmd_entry(ext_table, 0x145Eu, "GetAltControl", "", "returns the mouse button bound to a control",
                    0, 1, p_one_ctrl,
                    script_thunk_alloc("GetAltControl", cmd_get_alt_control),
                    parse_fn,
                    script_thunk_alloc("Eval_GetAltControl", eval_get_alt_control), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1462u, "DisableControl", "", "disables a game control",
                    0, 1, p_one_ctrl, script_thunk_alloc("DisableControl", cmd_disable_control), parse_fn, 0u, 0u);
    registered++;
    write_cmd_entry(ext_table, 0x1463u, "EnableControl", "", "enables a game control",
                    0, 1, p_one_ctrl, script_thunk_alloc("EnableControl", cmd_enable_control), parse_fn, 0u, 0u);
    registered++;
    write_cmd_entry(ext_table, 0x1464u, "TapControl", "", "taps the key bound to a game control",
                    0, 1, p_one_ctrl, script_thunk_alloc("TapControl", cmd_tap_control), parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_set_ctrl[3] = {
        {"control", PARAM_INT, 0},
        {"key", PARAM_INT, 0},
        {"type", PARAM_INT, 1},
    };
    write_cmd_entry(ext_table, 0x1465u, "SetControl", "", "assigns a scancode to a control",
                    0, 3, p_set_ctrl, script_thunk_alloc("SetControl", cmd_set_control), parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_set_alt_ctrl[2] = {
        {"control", PARAM_INT, 0},
        {"key", PARAM_INT, 0},
    };
    write_cmd_entry(ext_table, 0x1466u, "SetAltControl", "", "assigns a mouse button to a control",
                    0, 2, p_set_alt_ctrl, script_thunk_alloc("SetAltControl", cmd_set_alt_control), parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1468u, "IsControl", "", "returns 1 if scancode is bound to any control",
                    0, 1, p_one_key,
                    script_thunk_alloc("IsControl", cmd_is_control),
                    parse_fn,
                    script_thunk_alloc("Eval_IsControl", eval_is_control), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x1469u, "IsKeyDisabled", "", "returns 1 if key scancode is disabled",
                    0, 1, p_one_key,
                    script_thunk_alloc("IsKeyDisabled", cmd_is_key_disabled),
                    parse_fn,
                    script_thunk_alloc("Eval_IsKeyDisabled", eval_is_key_disabled), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x146Au, "IsControlDisabled", "", "returns 1 if control is disabled",
                    0, 1, p_one_ctrl,
                    script_thunk_alloc("IsControlDisabled", cmd_is_control_disabled),
                    parse_fn,
                    script_thunk_alloc("Eval_IsControlDisabled", eval_is_control_disabled), 0u);
    registered++;

    write_cmd_entry(ext_table, 0x146Bu, "IsControlPressed", "", "returns 1 if control key is pressed",
                    0, 1, p_one_ctrl,
                    script_thunk_alloc("IsControlPressed", cmd_is_control_pressed),
                    parse_fn,
                    script_thunk_alloc("Eval_IsControlPressed", eval_is_control_pressed), 0u);
    registered++;

    static const NativeParamDesc p_get_ini[1] = {{"setting", PARAM_STRING, 0}};
    write_cmd_entry(ext_table, 0x149Cu, "GetNumericIniSetting", "", "returns numeric INI setting value",
                    0, 1, p_get_ini,
                    script_thunk_alloc("GetNumericIniSetting", cmd_get_numeric_ini_setting),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_set_ini[2] = {
        {"setting", PARAM_STRING, 0},
        {"value", PARAM_FLOAT, 0},
    };
    write_cmd_entry(ext_table, 0x149Du, "SetNumericIniSetting", "", "sets numeric INI setting value",
                    0, 2, p_set_ini,
                    script_thunk_alloc("SetNumericIniSetting", cmd_set_numeric_ini_setting),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_label_id[1] = {{"labelID", PARAM_INT, 1}};
    write_cmd_entry(ext_table, 0x149Eu, "Label", "", "defines a jump target inside a script block",
                    0, 1, p_label_id,
                    script_thunk_alloc("Label", cmd_label),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x149Fu, "Goto", "", "jumps execution to a matching Label",
                    0, 1, p_label_id,
                    script_thunk_alloc("Goto", cmd_goto),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_printc[10] = {
        {"format", PARAM_STRING, 0},
        {"var1", PARAM_FLOAT, 1}, {"var2", PARAM_FLOAT, 1}, {"var3", PARAM_FLOAT, 1},
        {"var4", PARAM_FLOAT, 1}, {"var5", PARAM_FLOAT, 1}, {"var6", PARAM_FLOAT, 1},
        {"var7", PARAM_FLOAT, 1}, {"var8", PARAM_FLOAT, 1}, {"var9", PARAM_FLOAT, 1},
    };
    write_cmd_entry(ext_table, 0x14A0u, "PrintToConsole", "PrintC", "prints a formatted string to console",
                    0, 10, p_printc,
                    script_thunk_alloc("PrintToConsole", cmd_print_to_console),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x14A1u, "DebugPrint", "dbprintc", "prints a debug message when debug mode is enabled",
                    0, 10, p_printc,
                    script_thunk_alloc("DebugPrint", cmd_debug_print),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_debug_mode[2] = {
        {"mode", PARAM_INT, 1},
        {"modIndex", PARAM_INT, 1},
    };
    write_cmd_entry(ext_table, 0x14A2u, "SetDebugMode", "", "toggles NVSE debug output",
                    0, 2, p_debug_mode,
                    script_thunk_alloc("SetDebugMode", cmd_set_debug_mode),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_ui_path[1] = {{"traitPath", PARAM_STRING, 0}};
    write_cmd_entry(ext_table, 0x14A4u, "GetUIFloat", "", "returns float value of a UI tile trait",
                    0, 1, p_ui_path,
                    script_thunk_alloc("GetUIFloat", cmd_get_ui_float),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_set_ui_float[2] = {
        {"traitPath", PARAM_STRING, 0},
        {"value", PARAM_FLOAT, 0},
    };
    write_cmd_entry(ext_table, 0x14A5u, "SetUIFloat", "", "sets float value of a UI tile trait",
                    0, 2, p_set_ui_float,
                    script_thunk_alloc("SetUIFloat", cmd_set_ui_float),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_set_ui_str[2] = {
        {"traitPath", PARAM_STRING, 0},
        {"value", PARAM_STRING, 0},
    };
    write_cmd_entry(ext_table, 0x14A6u, "SetUIString", "", "sets string value of a UI tile trait",
                    0, 2, p_set_ui_str,
                    script_thunk_alloc("SetUIString", cmd_set_ui_string),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x14A8u, "GetGameRestarted", "", "returns 1 once per script per launch",
                    0, 0, NULL,
                    script_thunk_alloc("GetGameRestarted", cmd_get_game_restarted),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x14ACu, "GetGameLoaded", "", "returns 1 once per script after save load",
                    0, 0, NULL,
                    script_thunk_alloc("GetGameLoaded", cmd_get_game_loaded),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mod_name[1] = {{"modName", PARAM_STRING, 0}};
    write_cmd_entry(ext_table, 0x14AEu, "IsModLoaded", "", "returns 1 if a plugin is currently loaded",
                    0, 1, p_mod_name,
                    script_thunk_alloc("IsModLoaded", cmd_is_mod_loaded),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x14AFu, "GetModIndex", "", "returns load order index of a loaded plugin",
                    0, 1, p_mod_name,
                    script_thunk_alloc("GetModIndex", cmd_get_mod_index),
                    parse_fn, 0u, 0u);
    registered++;

    write_cmd_entry(ext_table, 0x14B1u, "GetSourceModIndex", "", "returns load order index that owns a form",
                    0, 1, p_opt_any_form,
                    script_thunk_alloc("GetSourceModIndex", cmd_get_source_mod_index),
                    parse_fn,
                    script_thunk_alloc("Eval_GetSourceModIndex", eval_get_source_mod_index), 0u);
    registered++;

    static const NativeParamDesc p_fmod[2] = {
        {"x", PARAM_FLOAT, 0},
        {"y", PARAM_FLOAT, 0},
    };
    write_cmd_entry(ext_table, 0x14D4u, "fmod", "", "returns floating-point remainder of x / y",
                    0, 2, p_fmod,
                    script_thunk_alloc("fmod", cmd_fmod),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_build_ref[2] = {
        {"modIndex", PARAM_INT, 0},
        {"baseFormID", PARAM_INT, 0},
    };
    write_cmd_entry(ext_table, 0x14D9u, "BuildRef", "", "builds and resolves a FormID from mod index and base ID",
                    0, 2, p_build_ref,
                    script_thunk_alloc("BuildRef", cmd_build_ref),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_set_ui_str_ex[22] = {
        {"traitPath", PARAM_STRING, 0}, {"format", PARAM_STRING, 0},
        {"var1", PARAM_FLOAT, 1}, {"var2", PARAM_FLOAT, 1}, {"var3", PARAM_FLOAT, 1}, {"var4", PARAM_FLOAT, 1},
        {"var5", PARAM_FLOAT, 1}, {"var6", PARAM_FLOAT, 1}, {"var7", PARAM_FLOAT, 1}, {"var8", PARAM_FLOAT, 1},
        {"var9", PARAM_FLOAT, 1}, {"var10", PARAM_FLOAT, 1}, {"var11", PARAM_FLOAT, 1}, {"var12", PARAM_FLOAT, 1},
        {"var13", PARAM_FLOAT, 1}, {"var14", PARAM_FLOAT, 1}, {"var15", PARAM_FLOAT, 1}, {"var16", PARAM_FLOAT, 1},
        {"var17", PARAM_FLOAT, 1}, {"var18", PARAM_FLOAT, 1}, {"var19", PARAM_FLOAT, 1}, {"var20", PARAM_FLOAT, 1},
    };
    write_cmd_entry(ext_table, 0x14E2u, "SetUIStringEx", "", "sets formatted string value of a UI tile trait",
                    0, 22, p_set_ui_str_ex,
                    script_thunk_alloc("SetUIStringEx", cmd_set_ui_string_ex),
                    parse_fn, 0u, 0u);
    registered++;

    // 5. Native clean-room MCM 1.5 commands (0x21C0..0x21C8).
    static const NativeParamDesc p_mod_ini_get[1] = {{"setting", PARAM_STRING, 0}};
    write_cmd_entry(ext_table, 0x21C0u, "GetModINISetting", "GetModINI", "reads float from Data/Config INI",
                    0, 1, p_mod_ini_get,
                    script_thunk_alloc("GetModINISetting", cmd_get_mod_ini),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mod_ini_set[2] = {
        {"setting", PARAM_STRING, 0},
        {"value", PARAM_FLOAT, 0},
    };
    write_cmd_entry(ext_table, 0x21C1u, "SetModINISetting", "SetModINI", "writes float to Data/Config INI",
                    0, 2, p_mod_ini_set,
                    script_thunk_alloc("SetModINISetting", cmd_set_mod_ini),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_get_flt[3] = {
        {"menu", PARAM_INT, 0},
        {"item", PARAM_INT, 0},
        {"trait", PARAM_STRING, 0},
    };
    write_cmd_entry(ext_table, 0x21C2u, "GetMCMFloat", "", "Gets MCM float value",
                    0, 3, p_mcm_get_flt,
                    script_thunk_alloc("GetMCMFloat", cmd_get_mcm_float),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_set_flt[4] = {
        {"menu", PARAM_INT, 0},
        {"item", PARAM_INT, 0},
        {"trait", PARAM_STRING, 0},
        {"value", PARAM_FLOAT, 0},
    };
    write_cmd_entry(ext_table, 0x21C3u, "SetMCMFloat", "", "Sets MCM float value",
                    0, 4, p_mcm_set_flt,
                    script_thunk_alloc("SetMCMFloat", cmd_set_mcm_float),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_set_str[13] = {
        {"menu", PARAM_INT, 0},
        {"item", PARAM_INT, 0},
        {"trait", PARAM_STRING, 0},
        {"format", PARAM_STRING, 0},
        {"var1", PARAM_FLOAT, 1}, {"var2", PARAM_FLOAT, 1}, {"var3", PARAM_FLOAT, 1},
        {"var4", PARAM_FLOAT, 1}, {"var5", PARAM_FLOAT, 1}, {"var6", PARAM_FLOAT, 1},
        {"var7", PARAM_FLOAT, 1}, {"var8", PARAM_FLOAT, 1}, {"var9", PARAM_FLOAT, 1},
    };
    write_cmd_entry(ext_table, 0x21C4u, "SetMCMString", "", "Sets MCM string value",
                    0, 13, p_mcm_set_str,
                    script_thunk_alloc("SetMCMString", cmd_set_mcm_string),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_set_flt_mass[5] = {
        {"menu", PARAM_INT, 0},
        {"startItem", PARAM_INT, 0},
        {"endItem", PARAM_INT, 0},
        {"trait", PARAM_STRING, 0},
        {"value", PARAM_FLOAT, 0},
    };
    write_cmd_entry(ext_table, 0x21C5u, "SetMCMFloatMass", "", "Sets multiple MCM float values",
                    0, 5, p_mcm_set_flt_mass,
                    script_thunk_alloc("SetMCMFloatMass", cmd_set_mcm_float_mass),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_set_str_mass[14] = {
        {"menu", PARAM_INT, 0},
        {"startItem", PARAM_INT, 0},
        {"endItem", PARAM_INT, 0},
        {"trait", PARAM_STRING, 0},
        {"format", PARAM_STRING, 0},
        {"var1", PARAM_FLOAT, 1}, {"var2", PARAM_FLOAT, 1}, {"var3", PARAM_FLOAT, 1},
        {"var4", PARAM_FLOAT, 1}, {"var5", PARAM_FLOAT, 1}, {"var6", PARAM_FLOAT, 1},
        {"var7", PARAM_FLOAT, 1}, {"var8", PARAM_FLOAT, 1}, {"var9", PARAM_FLOAT, 1},
    };
    write_cmd_entry(ext_table, 0x21C6u, "SetMCMStringMass", "", "Sets multiple MCM string values",
                    0, 14, p_mcm_set_str_mass,
                    script_thunk_alloc("SetMCMStringMass", cmd_set_mcm_string_mass),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_mod_list[5] = {
        {"slot", PARAM_INT, 0},
        {"enable", PARAM_INT, 0},
        {"modIndex", PARAM_INT, 1},
        {"modIndex2", PARAM_INT, 1},
        {"item", PARAM_ANY_FORM, 1},
    };
    write_cmd_entry(ext_table, 0x21C7u, "SetMCMModList", "", "Sets ModList info",
                    0, 5, p_mcm_mod_list,
                    script_thunk_alloc("SetMCMModList", cmd_set_mcm_mod_list),
                    parse_fn, 0u, 0u);
    registered++;

    static const NativeParamDesc p_mcm_list_width[2] = {
        {"type", PARAM_INT, 0},
        {"item", PARAM_INT, 0},
    };
    write_cmd_entry(ext_table, 0x21C8u, "GetMCMListWidth", "", "Gets ModList width",
                    0, 2, p_mcm_list_width,
                    script_thunk_alloc("GetMCMListWidth", cmd_get_mcm_list_width),
                    parse_fn, 0u, 0u);
    registered++;

    host_script_cmd_base = ext_table;
    host_script_cmd_count = EXT_TABLE_COUNT;
    host_script_cmd_max_opcode = FNV_OPCODE_BASE + EXT_TABLE_COUNT;

    fprintf(stderr,
            "[nvse-lite] relocated ScriptCommands -> %#x (%u slots, %u native commands registered, version=%.0f.%.0f.%.0f)\n",
            host_script_cmd_base, EXT_TABLE_COUNT, registered,
            env_double("FNV_NVSE_VERSION", 2.0),
            env_double("FNV_NVSE_REVISION", 0.0),
            env_double("FNV_NVSE_BETA", 12.0));
}

void script_ext_init(void) {
#if defined(FNV_SCRIPT_EXT_PATCHED) && !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_FALLOUT3)
    script_ext_set_fnv_extras(FNV_INPUT_GLOBALS_PTR,
                              FNV_INI_GET_FN,
                              FNV_INI_PREF_GET_FN,
                              FNV_SETTING_LOOKUP_FN);
    script_ext_set_mcm_extras(FNV_DATA_HANDLER_PTR,
                              FNV_MENU_TABLE_PTR,
                              FNV_MENU_TABLE_COUNT_PTR,
                              FNV_TILE_TRAIT_ID_FN,
                              FNV_TILE_GET_VALUE_FN,
                              FNV_TILE_SET_FLOAT_FN,
                              FNV_TILE_SET_STRING_FN,
                              FNV_GET_FULLNAME_FN,
                              FNV_GET_CONTAINER_FN,
                              FNV_GET_CONTAINER_CHANGES_FN,
                              FNV_RTDYNAMIC_CAST_FN,
                              FNV_RTTI_TESFORM,
                              FNV_RTTI_TESVALUEFORM);
    script_ext_init_table(FNV_VANILLA_SCRIPT_BASE,
                          FNV_VANILLA_CONSOLE_BASE,
                          FNV_VANILLA_CONSOLE_COUNT,
                          FNV_DEFAULT_PARSE_FN,
                          FNV_EXTRACT_ARGS_FN,
                          FNV_CONSOLE_PRINT_FN,
                          FNV_LOOKUP_FORM_FN);
#endif
}
