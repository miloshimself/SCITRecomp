#pragma once

void register_mod_hooks();
void mods_install_macos_menu();

bool mods_is_first_person_enabled();
void mods_set_first_person_enabled(bool enabled);

// Cursor-lock & vertical mouselook integration (called from win32_user.cpp / input_sdl.cpp)
bool mods_is_cursor_locked();
// Returns false if the delta should be discarded (e.g. initial warp settle on cursor lock)
bool mods_on_mouse_motion(int dx, int dy);
void mods_on_focus_changed(bool focused);
