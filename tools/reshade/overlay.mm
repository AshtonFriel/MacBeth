// tools/reshade/overlay.mm
//
// Dear ImGui + Metal in-game overlay for MacBeth's native ReShade path
// (Stage R2A). Implements the ABI v2 fnv_reshade_overlay_* surface declared in
// macos/FNVReShadeBridge.h.
//
// Threading model:
//   - fnv_reshade_overlay_{mouse_move,mouse_button,mouse_scroll,key,char} and
//     fnv_reshade_overlay_set_visible are called from the AppKit main thread.
//     They never touch ImGui; events are appended to a std::mutex-protected
//     queue and atomics only.
//   - fnv_reshade_overlay_render runs on the Metal render thread. It drains the
//     queued events into ImGui just before ImGui::NewFrame() and owns the ImGui
//     context for the duration of the call.
//
// The ImGui context, input queue and Metal state live in static storage of this
// translation unit; everything except the exported ABI is hidden.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "imgui.h"
#include "imgui_impl_metal.h"

#include "FNVReShadeBridge.h"

// ---------------------------------------------------------------------------
// Hidden state
// ---------------------------------------------------------------------------

namespace {

struct QueuedEvent {
    enum class Kind {
        MouseMove,
        MouseButton,
        MouseScroll,
        Key,
        Char,
    } kind;
    float x = 0, y = 0, dx = 0, dy = 0;
    int button = 0, down = 0, keycode = 0, mods = 0;
    unsigned int codepoint = 0;
};

struct OverlayState {
    std::mutex event_mutex;
    std::vector<QueuedEvent> event_queue;
    std::atomic<int> visible{0};
    id<MTLDevice> device = nil; // Guarded by render_mutex.
    std::mutex render_mutex;
    bool initialized = false;

    // Overlay UI state carried between frames (render thread only).
    char filter[128] = {0};
    char new_preset_name[128] = {0};
    bool new_preset_popup_open = false;
    int selected_technique = -1;
    bool ui_state_valid = false; // Reset whenever the ImGui context is (re)created.
};

OverlayState g_overlay;

// ---------------------------------------------------------------------------
// macOS virtual keycode -> ImGuiKey mapping
// ---------------------------------------------------------------------------

ImGuiKey map_keycode(int kc)
{
    switch (kc) {
        case 51: return ImGuiKey_Backspace;
        case 117: return ImGuiKey_Delete;
        case 48: return ImGuiKey_Tab;
        case 36: return ImGuiKey_Enter;
        case 76: return ImGuiKey_KeypadEnter;
        case 53: return ImGuiKey_Escape;
        case 123: return ImGuiKey_LeftArrow;
        case 124: return ImGuiKey_RightArrow;
        case 125: return ImGuiKey_DownArrow;
        case 126: return ImGuiKey_UpArrow;
        case 115: return ImGuiKey_Home;
        case 119: return ImGuiKey_End;
        case 116: return ImGuiKey_PageUp;
        case 121: return ImGuiKey_PageDown;
        case 49: return ImGuiKey_Space;
        case 0: return ImGuiKey_A;
        case 8: return ImGuiKey_C;
        case 9: return ImGuiKey_V;
        case 7: return ImGuiKey_X;
        case 6: return ImGuiKey_Z;
        default: return ImGuiKey_None;
    }
}

void drain_input_events()
{
    std::vector<QueuedEvent> events;
    {
        std::lock_guard<std::mutex> lock(g_overlay.event_mutex);
        events.swap(g_overlay.event_queue);
    }
    if (events.empty())
        return;

    ImGuiIO &io = ImGui::GetIO();
    for (const QueuedEvent &e : events) {
        switch (e.kind) {
            case QueuedEvent::Kind::MouseMove:
                io.AddMousePosEvent(e.x, e.y);
                break;
            case QueuedEvent::Kind::MouseButton:
                io.AddMouseButtonEvent(e.button, e.down != 0);
                break;
            case QueuedEvent::Kind::MouseScroll:
                io.AddMouseWheelEvent(e.dx, e.dy);
                break;
            case QueuedEvent::Kind::Key: {
                const int mods = e.mods;
                // Submit modifier events first so ImGui knows the modifier
                // state of the key that follows (they are also level-triggered:
                // re-submitting an unchanged modifier is harmless).
                io.AddKeyEvent(ImGuiMod_Shift, (mods & FNV_RS_MOD_SHIFT) != 0);
                io.AddKeyEvent(ImGuiMod_Ctrl, (mods & FNV_RS_MOD_CTRL) != 0);
                io.AddKeyEvent(ImGuiMod_Alt, (mods & FNV_RS_MOD_ALT) != 0);
                io.AddKeyEvent(ImGuiMod_Super, (mods & FNV_RS_MOD_SUPER) != 0);
                if (const ImGuiKey key = map_keycode(e.keycode); key != ImGuiKey_None)
                    io.AddKeyEvent(key, e.down != 0);
                break;
            }
            case QueuedEvent::Kind::Char:
                io.AddInputCharacter(e.codepoint);
                break;
        }
    }
}

// ---------------------------------------------------------------------------
// Theming
// ---------------------------------------------------------------------------

void apply_reshade_theme()
{
    ImGui::StyleColorsDark();
    ImGuiStyle &style = ImGui::GetStyle();
    style.WindowRounding = 6.0f;
    style.FrameRounding = 4.0f;
    style.GrabRounding = 4.0f;
    style.PopupRounding = 4.0f;
    style.ScrollbarRounding = 6.0f;
    style.TabRounding = 4.0f;
    style.WindowBorderSize = 1.0f;
    style.FramePadding = ImVec2(8, 5);
    style.ItemSpacing = ImVec2(8, 6);
    style.WindowPadding = ImVec2(10, 10);

    // Dark, desaturated, blue-leaning ReShade-ish palette.
    ImVec4 *c = style.Colors;
    c[ImGuiCol_WindowBg] = ImVec4(0.075f, 0.078f, 0.086f, 0.96f);
    c[ImGuiCol_PopupBg] = ImVec4(0.090f, 0.094f, 0.102f, 0.98f);
    c[ImGuiCol_Border] = ImVec4(0.20f, 0.21f, 0.23f, 0.60f);
    c[ImGuiCol_TitleBg] = ImVec4(0.060f, 0.062f, 0.070f, 1.00f);
    c[ImGuiCol_TitleBgActive] = ImVec4(0.090f, 0.094f, 0.105f, 1.00f);
    c[ImGuiCol_MenuBarBg] = ImVec4(0.090f, 0.094f, 0.102f, 1.00f);
    c[ImGuiCol_FrameBg] = ImVec4(0.130f, 0.135f, 0.148f, 1.00f);
    c[ImGuiCol_FrameBgHovered] = ImVec4(0.170f, 0.176f, 0.192f, 1.00f);
    c[ImGuiCol_FrameBgActive] = ImVec4(0.200f, 0.208f, 0.227f, 1.00f);
    c[ImGuiCol_Header] = ImVec4(0.130f, 0.190f, 0.280f, 1.00f);
    c[ImGuiCol_HeaderHovered] = ImVec4(0.170f, 0.240f, 0.345f, 1.00f);
    c[ImGuiCol_HeaderActive] = ImVec4(0.200f, 0.290f, 0.410f, 1.00f);
    c[ImGuiCol_Button] = ImVec4(0.150f, 0.156f, 0.170f, 1.00f);
    c[ImGuiCol_ButtonHovered] = ImVec4(0.200f, 0.260f, 0.350f, 1.00f);
    c[ImGuiCol_ButtonActive] = ImVec4(0.240f, 0.330f, 0.450f, 1.00f);
    c[ImGuiCol_CheckMark] = ImVec4(0.35f, 0.62f, 0.95f, 1.00f);
    c[ImGuiCol_SliderGrab] = ImVec4(0.35f, 0.62f, 0.95f, 1.00f);
    c[ImGuiCol_SliderGrabActive] = ImVec4(0.45f, 0.72f, 1.00f, 1.00f);
    c[ImGuiCol_Tab] = ImVec4(0.100f, 0.104f, 0.115f, 1.00f);
    c[ImGuiCol_TabHovered] = ImVec4(0.170f, 0.240f, 0.345f, 1.00f);
    c[ImGuiCol_TabSelected] = ImVec4(0.150f, 0.200f, 0.290f, 1.00f);
    c[ImGuiCol_ScrollbarBg] = ImVec4(0.060f, 0.062f, 0.070f, 1.00f);
    c[ImGuiCol_ScrollbarGrab] = ImVec4(0.220f, 0.227f, 0.247f, 1.00f);
    c[ImGuiCol_ScrollbarGrabHovered] = ImVec4(0.300f, 0.310f, 0.335f, 1.00f);
    c[ImGuiCol_ScrollbarGrabActive] = ImVec4(0.380f, 0.392f, 0.424f, 1.00f);
    c[ImGuiCol_TextDisabled] = ImVec4(0.50f, 0.52f, 0.56f, 1.00f);
    c[ImGuiCol_TableHeaderBg] = ImVec4(0.110f, 0.114f, 0.125f, 1.00f);
    c[ImGuiCol_TableRowBg] = ImVec4(0.000f, 0.000f, 0.000f, 0.00f);
    c[ImGuiCol_TableRowBgAlt] = ImVec4(1.000f, 1.000f, 1.000f, 0.04f);
}

// ---------------------------------------------------------------------------
// Uniform widgets
// ---------------------------------------------------------------------------

bool combo_items_parse(const char *items, int items_len, ImVector<const char *> *out,
                       ImVector<char> *storage)
{
    out->clear();
    if (items == nullptr || items_len <= 0)
        return false;
    storage->resize(items_len + 2);
    std::memcpy(storage->Data, items, (size_t)items_len);
    storage->Data[items_len] = '\0';
    storage->Data[items_len + 1] = '\0';
    // Items are separated by NUL bytes or newlines; the buffer is doubly
    // NUL-terminated so a trailing separator can't run off the end.
    const char *p = storage->Data;
    const char *end = storage->Data + items_len;
    while (p < end && *p != '\0') {
        out->push_back(p);
        while (p < end && *p != '\0' && *p != '\n')
            p++;
        if (p < end) {
            // '\n' becomes '\0' (already inside a writable copy); skip any
            // extra separators between items.
            *(char *)p = '\0';
            p++;
            while (p < end && (*p == '\0' || *p == '\n'))
                p++;
        } else {
            break;
        }
    }
    return out->Size > 0;
}

const char *ui_label_or_name(const FNVReShadeOverlayUniform &u)
{
    return (u.ui_label != nullptr && u.ui_label[0] != '\0') ? u.ui_label : u.name;
}

void tooltip_if_hovered(const char *tooltip)
{
    if (tooltip != nullptr && tooltip[0] != '\0' && ImGui::IsItemHovered())
        ImGui::SetTooltip("%s", tooltip);
}

void reset_button(const FNVReShadeOverlayUniform &u, const FNVReShadeOverlayCallbacks *cb)
{
    ImGui::SameLine();
    ImGui::PushID(u.index);
    const bool pressed = ImGui::SmallButton("R");
    ImGui::PopID();
    tooltip_if_hovered("Reset to default");
    if (pressed && cb != nullptr && cb->on_reset_uniform != nullptr)
        cb->on_reset_uniform(cb->user_data, u.index);
}

template <typename T>
void edited(const FNVReShadeOverlayUniform &u, const FNVReShadeOverlayCallbacks *cb, const T *v,
            int count = -1)
{
    if (cb != nullptr && cb->on_set_uniform != nullptr) {
        const int n = std::clamp(count > 0 ? count : u.components, 1, 4);
        float vals[4] = {0.0f, 0.0f, 0.0f, 0.0f};
        for (int i = 0; i < n; i++)
            vals[i] = (float)v[i];
        cb->on_set_uniform(cb->user_data, u.index, vals, n);
    }
}

void edited_bool(const FNVReShadeOverlayUniform &u, const FNVReShadeOverlayCallbacks *cb, bool b)
{
    if (cb != nullptr && cb->on_set_uniform != nullptr) {
        const float vals[4] = {b ? 1.0f : 0.0f, 0.0f, 0.0f, 0.0f};
        cb->on_set_uniform(cb->user_data, u.index, vals, 1);
    }
}

bool contains_icase(const char *haystack, const char *needle)
{
    if (needle == nullptr || needle[0] == '\0')
        return true;
    if (haystack == nullptr)
        return false;
    const size_t nlen = std::strlen(needle);
    for (const char *h = haystack; *h != '\0'; h++) {
        size_t i = 0;
        while (i < nlen && h[i] != '\0' &&
               std::tolower((unsigned char)h[i]) == std::tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen)
            return true;
    }
    return false;
}

void render_uniform_widget(const FNVReShadeOverlayUniform &u,
                           const FNVReShadeOverlayCallbacks *cb)
{
    const bool is_int_like = (u.type == FNV_RS_UNIFORM_INT || u.type == FNV_RS_UNIFORM_UINT);

    ImGui::PushID(u.index);

    switch (u.ui_type) {
        case FNV_RS_UI_BOOL:
        case FNV_RS_UI_DRAG:
        case FNV_RS_UI_SLIDER:
        case FNV_RS_UI_COLOR:
        case FNV_RS_UI_COMBO:
        case FNV_RS_UI_RADIO:
        case FNV_RS_UI_INPUT:
            break;
    }

    if (u.type == FNV_RS_UNIFORM_BOOL || u.ui_type == FNV_RS_UI_BOOL) {
        bool b = u.values[0] != 0.0f;
        if (ImGui::Checkbox(ui_label_or_name(u), &b))
            edited_bool(u, cb, b);
        tooltip_if_hovered(u.ui_tooltip);
        reset_button(u, cb);
        ImGui::PopID();
        return;
    }

    if (u.ui_type == FNV_RS_UI_COLOR && (u.components == 3 || u.components == 4)) {
        if (u.components == 3) {
            float col[3] = {u.values[0], u.values[1], u.values[2]};
            if (ImGui::ColorEdit3("##color", col))
                edited(u, cb, col);
        } else {
            float col[4] = {u.values[0], u.values[1], u.values[2], u.values[3]};
            if (ImGui::ColorEdit4("##color", col))
                edited(u, cb, col);
        }
        tooltip_if_hovered(u.ui_tooltip);
        reset_button(u, cb);
        ImGui::PopID();
        return;
    }

    if (u.ui_type == FNV_RS_UI_COMBO) {
        ImVector<const char *> items;
        ImVector<char> storage;
        if (combo_items_parse(u.ui_items, u.ui_items_len, &items, &storage)) {
            int current = 0;
            for (int i = 0; i < items.Size; i++)
                if ((int)std::lroundf(u.values[0]) == i)
                    current = i;
            if (ImGui::Combo(ui_label_or_name(u), &current, items.Data, items.Size))
                edited(u, cb, &current);
            tooltip_if_hovered(u.ui_tooltip);
        } else {
            ImGui::TextUnformatted(ui_label_or_name(u));
            ImGui::TextDisabled("(no combo items)");
        }
        reset_button(u, cb);
        ImGui::PopID();
        return;
    }

    if (u.ui_type == FNV_RS_UI_RADIO) {
        ImVector<const char *> items;
        ImVector<char> storage;
        if (combo_items_parse(u.ui_items, u.ui_items_len, &items, &storage)) {
            int current = (int)std::lroundf(u.values[0]);
            ImGui::TextUnformatted(ui_label_or_name(u));
            for (int i = 0; i < items.Size; i++) {
                ImGui::PushID(i);
                if (ImGui::RadioButton(items[i], &current, i))
                    edited(u, cb, &current);
                ImGui::PopID();
            }
            tooltip_if_hovered(u.ui_tooltip);
        } else {
            ImGui::TextUnformatted(ui_label_or_name(u));
            ImGui::TextDisabled("(no radio items)");
        }
        reset_button(u, cb);
        ImGui::PopID();
        return;
    }

    // Slider / drag widgets for scalar and vector uniforms.
    const bool slider = (u.ui_type == FNV_RS_UI_SLIDER) && u.has_range != 0;
    const int n = std::clamp(u.components, 1, 4);
    bool any_edit = false;
    int ivals[4] = {0, 0, 0, 0};
    for (int i = 0; i < n; i++)
        ivals[i] = (int)std::lroundf(u.values[i]);

    char label[192];
    std::snprintf(label, sizeof(label), "%s##val", ui_label_or_name(u));

    if (is_int_like) {
        int lo = u.has_range ? (int)std::lroundf(u.ui_min) : 0;
        int hi = u.has_range ? (int)std::lroundf(u.ui_max) : 100;
        if (hi < lo)
            hi = lo;
        if (slider) {
            switch (n) {
                case 1: any_edit = ImGui::SliderInt(label, &ivals[0], lo, hi); break;
                case 2: any_edit = ImGui::SliderInt2(label, ivals, lo, hi); break;
                case 3: any_edit = ImGui::SliderInt3(label, ivals, lo, hi); break;
                default: any_edit = ImGui::SliderInt4(label, ivals, lo, hi); break;
            }
        } else {
            const int step = u.ui_step > 0.0f ? std::max(1, (int)std::lroundf(u.ui_step)) : 1;
            switch (n) {
                case 1: any_edit = ImGui::DragInt(label, &ivals[0], (float)step, lo, hi); break;
                case 2: any_edit = ImGui::DragInt2(label, ivals, (float)step, lo, hi); break;
                case 3: any_edit = ImGui::DragInt3(label, ivals, (float)step, lo, hi); break;
                default: any_edit = ImGui::DragInt4(label, ivals, (float)step, lo, hi); break;
            }
        }
        if (any_edit)
            edited(u, cb, ivals);
    } else {
        float fvals[4];
        for (int i = 0; i < 4; i++)
            fvals[i] = u.values[i];
        const float lo = u.has_range ? u.ui_min : 0.0f;
        const float hi = u.has_range ? u.ui_max : 1.0f;
        if (slider) {
            switch (n) {
                case 1: any_edit = ImGui::SliderFloat(label, &fvals[0], lo, hi); break;
                case 2: any_edit = ImGui::SliderFloat2(label, fvals, lo, hi); break;
                case 3: any_edit = ImGui::SliderFloat3(label, fvals, lo, hi); break;
                default: any_edit = ImGui::SliderFloat4(label, fvals, lo, hi); break;
            }
        } else {
            const float speed = u.ui_step > 0.0f ? u.ui_step : 0.01f;
            switch (n) {
                case 1: any_edit = ImGui::DragFloat(label, &fvals[0], speed, lo, hi); break;
                case 2: any_edit = ImGui::DragFloat2(label, fvals, speed, lo, hi); break;
                case 3: any_edit = ImGui::DragFloat3(label, fvals, speed, lo, hi); break;
                default: any_edit = ImGui::DragFloat4(label, fvals, speed, lo, hi); break;
            }
        }
        if (any_edit)
            edited(u, cb, fvals);
    }
    tooltip_if_hovered(u.ui_tooltip);
    reset_button(u, cb);
    ImGui::PopID();
}

// ---------------------------------------------------------------------------
// UI panels
// ---------------------------------------------------------------------------

const char *technique_label(const FNVReShadeOverlayTechnique &t)
{
    return (t.ui_label != nullptr && t.ui_label[0] != '\0') ? t.ui_label : t.name;
}

void draw_startup_banner(const FNVReShadeOverlayModel &model)
{
    const float alpha = std::clamp(model.startup_banner_alpha, 0.0f, 1.0f);
    static const char *kBannerText =
        "MacBeth ReShade - Shift+F2 (or Home) for overlay | Shift+F10 to toggle effects";
    const ImGuiStyle &style = ImGui::GetStyle();
    const ImVec2 text_sz = ImGui::CalcTextSize(kBannerText);
    const ImVec2 win_sz(text_sz.x + style.WindowPadding.x * 2.0f + 4.0f,
                        text_sz.y + style.WindowPadding.y * 2.0f + 4.0f);
    ImGui::SetNextWindowPos(ImVec2(20.0f, 20.0f), ImGuiCond_Always);
    ImGui::SetNextWindowSize(win_sz, ImGuiCond_Always);
    ImGui::SetNextWindowBgAlpha(0.75f * alpha);
    const ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoInputs |
                                   ImGuiWindowFlags_NoSavedSettings |
                                   ImGuiWindowFlags_NoFocusOnAppearing | ImGuiWindowFlags_NoNav;
    ImGui::PushStyleVar(ImGuiStyleVar_Alpha, alpha);
    if (ImGui::Begin("##reshade_startup_banner", nullptr, flags))
        ImGui::TextUnformatted(kBannerText);
    ImGui::End();
    ImGui::PopStyleVar();
}

void draw_top_bar(const FNVReShadeOverlayModel &model, const FNVReShadeOverlayCallbacks *cb,
                  bool *new_preset_popup)
{
    // Preset dropdown: "Off" + preset_names.
    const char *current_label = "Off";
    int current = -1; // -1 == Off.
    if (model.active_preset_name != nullptr && model.active_preset_name[0] != '\0') {
        current_label = model.active_preset_name;
        current = model.active_preset_index;
    }
    const char *preview = current_label;
    bool selection_changed = false;
    ImGui::SetNextItemWidth(-1.0f);
    if (ImGui::BeginCombo("##preset", preview)) {
        if (ImGui::Selectable("Off", current == -1)) {
            current = -1;
            selection_changed = true;
            preview = "Off";
        }
        for (int i = 0; i < model.preset_count; i++) {
            const char *name = model.preset_names != nullptr ? model.preset_names[i] : nullptr;
            if (name == nullptr)
                continue;
            ImGui::PushID(i);
            if (ImGui::Selectable(name, current == i)) {
                current = i;
                selection_changed = true;
            }
            ImGui::PopID();
        }
        ImGui::EndCombo();
    }
    if (selection_changed && cb != nullptr && cb->on_select_preset != nullptr)
        cb->on_select_preset(cb->user_data, current);

    // Save (highlighted while dirty).
    const bool dirty = model.preset_dirty != 0;
    if (dirty) {
        ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.55f, 0.35f, 0.10f, 1.00f));
        ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.70f, 0.45f, 0.14f, 1.00f));
        ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.80f, 0.52f, 0.18f, 1.00f));
    }
    if (ImGui::Button(dirty ? "Save*" : "Save") && cb != nullptr && cb->on_save_preset != nullptr)
        cb->on_save_preset(cb->user_data);
    if (dirty)
        ImGui::PopStyleColor(3);
    tooltip_if_hovered(dirty ? "Preset has unsaved changes" : "Save the current preset");

    // New... (opens the name popup).
    ImGui::SameLine();
    if (ImGui::Button("New...")) {
        *new_preset_popup = true;
        ImGui::OpenPopup("New preset");
    }
    tooltip_if_hovered("Create a new preset");

    ImGui::SameLine();
    if (ImGui::Button("Reload") && cb != nullptr && cb->on_reload_shaders != nullptr)
        cb->on_reload_shaders(cb->user_data);
    tooltip_if_hovered("Reload all effect shaders from disk");

    ImGui::SameLine();
    bool effects = model.effects_enabled != 0;
    if (ImGui::Checkbox("Effects", &effects) && cb != nullptr &&
        cb->on_toggle_effects != nullptr)
        cb->on_toggle_effects(cb->user_data, effects ? 1 : 0);
    tooltip_if_hovered("Enable/disable all effects (Shift+F10)");

    ImGui::SameLine();
    const float close_w = ImGui::CalcTextSize("Close").x + ImGui::GetStyle().FramePadding.x * 2.0f;
    const float avail_x = ImGui::GetContentRegionAvail().x;
    if (avail_x > close_w)
        ImGui::SetCursorPosX(ImGui::GetCursorPosX() + avail_x - close_w);
    if (ImGui::Button("Close") && cb != nullptr && cb->on_close_overlay != nullptr)
        cb->on_close_overlay(cb->user_data);

    if (model.status_message != nullptr && model.status_message[0] != '\0')
        ImGui::TextDisabled("%s", model.status_message);
}

void draw_home_tab(const FNVReShadeOverlayModel &model, const FNVReShadeOverlayCallbacks *cb)
{
    const float avail = ImGui::GetContentRegionAvail().y;
    const float top_h = std::clamp(avail * 0.5f, 120.0f, std::max(120.0f, avail - 120.0f));

    // ---- Top half: filter + technique list --------------------------------
    ImGui::SetNextItemWidth(-1.0f);
    ImGui::InputTextWithHint("##filter", "Filter techniques...", g_overlay.filter,
                             sizeof(g_overlay.filter));

    ImGui::BeginChild("##techniques", ImVec2(0.0f, top_h),
                      ImGuiChildFlags_Borders | ImGuiChildFlags_ResizeY);
    for (int ti = 0; ti < model.technique_count; ti++) {
        const FNVReShadeOverlayTechnique &t = model.techniques[ti];
        const char *label = technique_label(t);

        if (g_overlay.filter[0] != '\0') {
            // Case-insensitive substring match against label, name and file.
            const char *hay[3] = {label, t.name, t.effect_file};
            bool match = false;
            for (const char *h : hay) {
                if (contains_icase(h, g_overlay.filter)) {
                    match = true;
                    break;
                }
            }
            if (!match)
                continue;
        }

        ImGui::PushID(ti);
        bool enabled = t.enabled != 0;
        if (ImGui::Checkbox("##en", &enabled) && cb != nullptr &&
            cb->on_toggle_technique != nullptr)
            cb->on_toggle_technique(cb->user_data, t.index, enabled ? 1 : 0);

        ImGui::SameLine();
        if (t.has_error != 0)
            ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(0.95f, 0.35f, 0.30f, 1.00f));
        const float arrow_sz = ImGui::GetFrameHeight();
        const float buttons_w = arrow_sz * 2.0f + ImGui::GetStyle().ItemSpacing.x * 2.0f;
        const float sel_w = std::max(60.0f, ImGui::GetContentRegionAvail().x - buttons_w);
        const bool selected = (g_overlay.selected_technique == t.index);
        if (ImGui::Selectable(label, selected, ImGuiSelectableFlags_None, ImVec2(sel_w, 0.0f)))
            g_overlay.selected_technique = t.index;
        if (t.has_error != 0) {
            ImGui::PopStyleColor();
            if (ImGui::IsItemHovered())
                ImGui::SetTooltip("%s", t.error_summary != nullptr ? t.error_summary : "error");
        } else {
            tooltip_if_hovered(t.ui_tooltip);
        }

        // Reorder buttons, right-aligned.
        ImGui::SameLine();
        if (ImGui::ArrowButton("##up", ImGuiDir_Up) && cb != nullptr &&
            cb->on_move_technique != nullptr)
            cb->on_move_technique(cb->user_data, t.index, -1);
        ImGui::SameLine();
        if (ImGui::ArrowButton("##dn", ImGuiDir_Down) && cb != nullptr &&
            cb->on_move_technique != nullptr)
            cb->on_move_technique(cb->user_data, t.index, +1);
        ImGui::PopID();
    }
    ImGui::EndChild();

    // ---- Bottom half: uniforms of the selected technique ------------------
    ImGui::BeginChild("##uniforms", ImVec2(0.0f, 0.0f));
    const FNVReShadeOverlayTechnique *sel = nullptr;
    for (int ti = 0; ti < model.technique_count; ti++)
        if (model.techniques[ti].index == g_overlay.selected_technique)
            sel = &model.techniques[ti];

    if (sel == nullptr) {
        ImGui::TextDisabled("Select a technique above to edit its variables.");
    } else {
        const int lo = sel->uniform_offset;
        const int hi = sel->uniform_offset + sel->uniform_count;
        std::string last_category;
        bool has_category = false;
        bool category_open = true;
        for (int ui = lo; ui < hi && ui < model.uniform_count; ui++) {
            const FNVReShadeOverlayUniform &u = model.uniforms[ui];
            if (u.hidden != 0)
                continue;
            const char *category = (u.ui_category != nullptr && u.ui_category[0] != '\0')
                                       ? u.ui_category
                                       : "General";
            if (!has_category || last_category != category) {
                ImGui::PushID(ui);
                ImGui::PushID(category);
                category_open = ImGui::CollapsingHeader(category, ImGuiTreeNodeFlags_DefaultOpen);
                ImGui::PopID();
                ImGui::PopID();
                last_category = category;
                has_category = true;
            }
            if (!category_open)
                continue;
            ImGui::PushID(ui);
            render_uniform_widget(u, cb);
            ImGui::PopID();
        }
    }
    ImGui::EndChild();
}

void draw_statistics_tab(const FNVReShadeOverlayModel &model)
{
    if (ImGui::BeginTable("##stats", 2, ImGuiTableFlags_None)) {
        ImGui::TableNextRow();
        ImGui::TableNextColumn();
        ImGui::TextUnformatted("FPS");
        ImGui::TableNextColumn();
        ImGui::Text("%.1f", (double)model.fps);
        ImGui::TableNextRow();
        ImGui::TableNextColumn();
        ImGui::TextUnformatted("Frame time");
        ImGui::TableNextColumn();
        ImGui::Text("%.2f ms", (double)model.frame_time_ms);
        ImGui::TableNextRow();
        ImGui::TableNextColumn();
        ImGui::TextUnformatted("Render resolution");
        ImGui::TableNextColumn();
        ImGui::Text("%d x %d", model.render_width, model.render_height);
        ImGui::TableNextRow();
        ImGui::TableNextColumn();
        ImGui::TextUnformatted("Active preset");
        ImGui::TableNextColumn();
        if (model.active_preset_name != nullptr && model.active_preset_name[0] != '\0')
            ImGui::TextUnformatted(model.active_preset_name);
        else
            ImGui::TextUnformatted("Off");
        ImGui::EndTable();
    }

    ImGui::Separator();
    ImGui::TextUnformatted("Techniques");
    if (ImGui::BeginTable("##techniques", 4,
                          ImGuiTableFlags_Borders | ImGuiTableFlags_RowBg |
                              ImGuiTableFlags_Resizable | ImGuiTableFlags_ScrollY)) {
        ImGui::TableSetupScrollFreeze(0, 1);
        ImGui::TableSetupColumn("Name");
        ImGui::TableSetupColumn("Effect File");
        ImGui::TableSetupColumn("Passes");
        ImGui::TableSetupColumn("Status");
        ImGui::TableHeadersRow();
        for (int ti = 0; ti < model.technique_count; ti++) {
            const FNVReShadeOverlayTechnique &t = model.techniques[ti];
            ImGui::TableNextRow();
            ImGui::TableNextColumn();
            if (t.has_error != 0)
                ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(0.95f, 0.35f, 0.30f, 1.00f));
            ImGui::TextUnformatted(technique_label(t));
            if (t.has_error != 0)
                ImGui::PopStyleColor();
            ImGui::TableNextColumn();
            ImGui::TextUnformatted(t.effect_file != nullptr ? t.effect_file : "");
            ImGui::TableNextColumn();
            ImGui::Text("%d", t.pass_count);
            ImGui::TableNextColumn();
            if (t.has_error != 0)
                ImGui::TextUnformatted("error");
            else if (t.enabled != 0)
                ImGui::TextUnformatted("enabled");
            else
                ImGui::TextDisabled("disabled");
        }
        ImGui::EndTable();
    }
}

// Depth tab (ABI v3): live depth status, the DisplayDepth preview toggle and the
// PreprocessorDefinitions that linearize the scene depth for effects (MXAO, DoF,
// RTGI, ...). Every change is reported through on_set_depth_options, so the host
// recompiles the depth-using effects immediately.
void draw_depth_tab(const FNVReShadeOverlayModel &model, const FNVReShadeOverlayCallbacks *cb)
{
    const FNVReShadeOverlayDepthInfo &d = model.depth;
    if (d.available != 0) {
        ImGui::Text("Active: %dx%d (%s, %dx)", d.width, d.height,
                    d.format_name != nullptr ? d.format_name : "unknown", d.sample_count);
    } else {
        ImGui::TextDisabled("Inactive (enable a depth shader or DisplayDepth preview)");
    }

    bool preview = d.preview_enabled != 0;
    if (ImGui::Checkbox("Show Depth Preview (DisplayDepth)", &preview) &&
        cb != nullptr && cb->on_set_depth_preview != nullptr)
        cb->on_set_depth_preview(cb->user_data, preview ? 1 : 0);

    ImGui::Separator();
    ImGui::TextUnformatted("Linearization (PreprocessorDefinitions)");

    bool reversed = d.reversed != 0;
    bool upside_down = d.upside_down != 0;
    bool logarithmic = d.logarithmic != 0;
    float far_plane = d.far_plane;
    bool changed = false;
    changed |= ImGui::Checkbox("Reversed depth (RESHADE_DEPTH_INPUT_IS_REVERSED)", &reversed);
    changed |= ImGui::Checkbox("Upside down (RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN)", &upside_down);
    changed |= ImGui::Checkbox("Logarithmic depth (RESHADE_DEPTH_INPUT_IS_LOGARITHMIC)", &logarithmic);
    changed |= ImGui::SliderFloat("Far plane", &far_plane, 10.0f, 5000.0f, "%.1f");
    if (ImGui::Button("Reset to D3D9 Defaults (Fallout/TES)")) {
        reversed = false;
        upside_down = false;
        logarithmic = false;
        far_plane = 1000.0f;
        changed = true;
    }
    if (changed && cb != nullptr && cb->on_set_depth_options != nullptr)
        cb->on_set_depth_options(cb->user_data, reversed ? 1 : 0, upside_down ? 1 : 0,
                                 logarithmic ? 1 : 0, far_plane);
}

void draw_overlay_window(const FNVReShadeOverlayModel &model, const FNVReShadeOverlayCallbacks *cb,
                         float display_w, float display_h)
{
    const float width = std::clamp(430.0f, 280.0f, std::max(280.0f, display_w - 40.0f));
    const float height =
        std::clamp(std::min(display_h - 40.0f, 720.0f), 200.0f, std::max(200.0f, display_h - 40.0f));
    ImGui::SetNextWindowPos(ImVec2(20.0f, 20.0f), ImGuiCond_FirstUseEver);
    ImGui::SetNextWindowSize(ImVec2(width, height), ImGuiCond_FirstUseEver);
    const ImGuiWindowFlags flags = ImGuiWindowFlags_NoCollapse | ImGuiWindowFlags_NoSavedSettings;
    if (!ImGui::Begin("MacBeth ReShade", nullptr, flags))
    {
        ImGui::End();
        return;
    }

    bool new_preset_popup_open = g_overlay.new_preset_popup_open;
    draw_top_bar(model, cb, &new_preset_popup_open);
    g_overlay.new_preset_popup_open = new_preset_popup_open;

    if (ImGui::BeginTabBar("##tabs")) {
        if (ImGui::BeginTabItem("Home")) {
            draw_home_tab(model, cb);
            ImGui::EndTabItem();
        }
        if (ImGui::BeginTabItem("Statistics")) {
            draw_statistics_tab(model);
            ImGui::EndTabItem();
        }
        if (ImGui::BeginTabItem("Depth")) {
            draw_depth_tab(model, cb);
            ImGui::EndTabItem();
        }
        ImGui::EndTabBar();
    }

    // New-preset modal popup (same window ID scope as OpenPopup in draw_top_bar).
    if (g_overlay.new_preset_popup_open) {
        ImGui::SetNextWindowSize(ImVec2(360.0f, 0.0f));
        ImGui::SetNextWindowPos(
            ImVec2(display_w * 0.5f, display_h * 0.5f), ImGuiCond_Appearing, ImVec2(0.5f, 0.5f));
        if (ImGui::BeginPopupModal("New preset", &g_overlay.new_preset_popup_open)) {
            ImGui::SetNextItemWidth(-1.0f);
            ImGui::InputTextWithHint("##presetname", "Preset name", g_overlay.new_preset_name,
                                     sizeof(g_overlay.new_preset_name));
            const bool can_create = g_overlay.new_preset_name[0] != '\0';
            if (!can_create)
                ImGui::BeginDisabled();
            if (ImGui::Button("Create") && cb != nullptr && cb->on_new_preset != nullptr) {
                cb->on_new_preset(cb->user_data, g_overlay.new_preset_name);
                g_overlay.new_preset_name[0] = '\0';
                g_overlay.new_preset_popup_open = false;
                ImGui::CloseCurrentPopup();
            }
            if (!can_create)
                ImGui::EndDisabled();
            ImGui::SameLine();
            if (ImGui::Button("Cancel")) {
                g_overlay.new_preset_name[0] = '\0';
                g_overlay.new_preset_popup_open = false;
                ImGui::CloseCurrentPopup();
            }
            ImGui::EndPopup();
        } else if (!g_overlay.new_preset_popup_open) {
            g_overlay.new_preset_name[0] = '\0';
        }
    } else {
        g_overlay.new_preset_name[0] = '\0';
    }
    ImGui::End();
}

int init_locked(id<MTLDevice> device)
{
    if (device == nil)
        return 0;
    if (g_overlay.initialized && g_overlay.device == device)
        return 1;
    if (g_overlay.initialized) {
        ImGui_ImplMetal_Shutdown();
        ImGui::DestroyContext();
        g_overlay.initialized = false;
        g_overlay.ui_state_valid = false;
        g_overlay.device = nil;
    }

    IMGUI_CHECKVERSION();
    ImGuiContext *ctx = ImGui::CreateContext();
    if (ctx == nullptr)
        return 0;
    ImGuiIO &io = ImGui::GetIO();
    io.IniFilename = nullptr; // Never create imgui.ini in the game directory.
    if (!ImGui_ImplMetal_Init(device)) {
        ImGui::DestroyContext();
        return 0;
    }
    apply_reshade_theme();
    g_overlay.device = device;
    g_overlay.initialized = true;
    return 1;
}

} // namespace

// ---------------------------------------------------------------------------
// Init / shutdown / visibility / input (public C ABI)
// ---------------------------------------------------------------------------

extern "C" __attribute__((visibility("default"))) int fnv_reshade_overlay_init(void *mtl_device)
{
    if (mtl_device == nullptr)
        return 0;
    std::lock_guard<std::mutex> lock(g_overlay.render_mutex);
    id<MTLDevice> device = (__bridge id<MTLDevice>)mtl_device;
    return init_locked(device);
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_shutdown(void)
{
    std::lock_guard<std::mutex> lock(g_overlay.render_mutex);
    if (!g_overlay.initialized)
        return;
    ImGui_ImplMetal_Shutdown();
    ImGui::DestroyContext();
    g_overlay.initialized = false;
    g_overlay.ui_state_valid = false;
    g_overlay.device = nil;
    g_overlay.selected_technique = -1;
    std::lock_guard<std::mutex> ev_lock(g_overlay.event_mutex);
    g_overlay.event_queue.clear();
    g_overlay.visible.store(0, std::memory_order_release);
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_set_visible(int visible)
{
    g_overlay.visible.store(visible ? 1 : 0, std::memory_order_release);
}

extern "C" __attribute__((visibility("default"))) int fnv_reshade_overlay_is_visible(void)
{
    return g_overlay.visible.load(std::memory_order_acquire) != 0 ? 1 : 0;
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_mouse_move(float x,
                                                                                      float y)
{
    QueuedEvent e;
    e.kind = QueuedEvent::Kind::MouseMove;
    e.x = x;
    e.y = y;
    std::lock_guard<std::mutex> lock(g_overlay.event_mutex);
    g_overlay.event_queue.push_back(e);
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_mouse_button(int button,
                                                                                        int down)
{
    QueuedEvent e;
    e.kind = QueuedEvent::Kind::MouseButton;
    e.button = button;
    e.down = down;
    std::lock_guard<std::mutex> lock(g_overlay.event_mutex);
    g_overlay.event_queue.push_back(e);
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_mouse_scroll(float dx,
                                                                                        float dy)
{
    QueuedEvent e;
    e.kind = QueuedEvent::Kind::MouseScroll;
    e.dx = dx;
    e.dy = dy;
    std::lock_guard<std::mutex> lock(g_overlay.event_mutex);
    g_overlay.event_queue.push_back(e);
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_key(int mac_keycode,
                                                                               int down, int mods)
{
    QueuedEvent e;
    e.kind = QueuedEvent::Kind::Key;
    e.keycode = mac_keycode;
    e.down = down;
    e.mods = mods;
    std::lock_guard<std::mutex> lock(g_overlay.event_mutex);
    g_overlay.event_queue.push_back(e);
}

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_char(
    unsigned int codepoint)
{
    QueuedEvent e;
    e.kind = QueuedEvent::Kind::Char;
    e.codepoint = codepoint;
    std::lock_guard<std::mutex> lock(g_overlay.event_mutex);
    g_overlay.event_queue.push_back(e);
}

// ---------------------------------------------------------------------------
// Render (public C ABI, Metal render thread)
// ---------------------------------------------------------------------------

extern "C" __attribute__((visibility("default"))) void fnv_reshade_overlay_render(
    void *mtl_device, void *mtl_cmd_buf, void *mtl_target_tex, float display_w, float display_h,
    float scale_factor, float dt_sec, const FNVReShadeOverlayModel *model,
    const FNVReShadeOverlayCallbacks *cb)
{
    if (mtl_device == nullptr || mtl_cmd_buf == nullptr || mtl_target_tex == nullptr)
        return;

    const bool visible = g_overlay.visible.load(std::memory_order_acquire) != 0;
    const bool banner =
        model != nullptr && model->startup_banner_alpha > 0.001f;
    if (!visible && !banner)
        return; // Zero GPU / zero ImGui cost.

    id<MTLCommandBuffer> cmd_buf = (__bridge id<MTLCommandBuffer>)mtl_cmd_buf;
    id<MTLTexture> target = (__bridge id<MTLTexture>)mtl_target_tex;
    if (cmd_buf == nil || target == nil)
        return;

    std::lock_guard<std::mutex> lock(g_overlay.render_mutex);
    id<MTLDevice> device = (__bridge id<MTLDevice>)mtl_device;

    // Lazy (re-)init; a device reset (nil or different device) rebuilds cleanly.
    if (!g_overlay.initialized || g_overlay.device != device) {
        if (!init_locked(device))
            return;
    }

    ImGuiIO &io = ImGui::GetIO();
    io.DisplaySize = ImVec2(display_w, display_h);
    io.DisplayFramebufferScale = ImVec2(std::max(scale_factor, 0.0f), std::max(scale_factor, 0.0f));
    io.DeltaTime = std::clamp(dt_sec, 1e-4f, 0.1f);

    MTLRenderPassDescriptor *pass_desc = [MTLRenderPassDescriptor renderPassDescriptor];
    pass_desc.colorAttachments[0].texture = target;
    pass_desc.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass_desc.colorAttachments[0].storeAction = MTLStoreActionStore;
    ImGui_ImplMetal_NewFrame(pass_desc);

    drain_input_events();
    if (!g_overlay.ui_state_valid) {
        g_overlay.ui_state_valid = true;
        g_overlay.selected_technique = -1;
        g_overlay.new_preset_popup_open = false;
        g_overlay.new_preset_name[0] = '\0';
        g_overlay.filter[0] = '\0';
    }

    FNVReShadeOverlayModel empty_model = {};
    const FNVReShadeOverlayModel &eff_model = (model != nullptr) ? *model : empty_model;

    ImGui::NewFrame();
    if (visible)
        draw_overlay_window(eff_model, cb, display_w, display_h);
    else if (model != nullptr)
        draw_startup_banner(eff_model);
    ImGui::Render();

    id<MTLRenderCommandEncoder> encoder = [cmd_buf renderCommandEncoderWithDescriptor:pass_desc];
    ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), cmd_buf, encoder);
    [encoder endEncoding];
}
