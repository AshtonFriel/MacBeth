#pragma once
#include <stdint.h>

void fnv_display_configure(unsigned native_width, unsigned native_height);
unsigned fnv_display_width(void);
unsigned fnv_display_height(void);
void fnv_display_client(unsigned width, unsigned height);
unsigned fnv_client_width(void);
unsigned fnv_client_height(void);
const char *fnv_display_adapter_description(void);
void fnv_display_set_refresh(int hz);
int fnv_display_refresh(void);
void fnv_display_set_max_fps(int fps);
int fnv_display_max_fps(void);
void fnv_display_set_vsync(int enabled);
int fnv_display_vsync(void);
void fnv_graphics_set_sharpness(int sharpness);
int fnv_graphics_sharpness(void);
