#pragma once
#include "cpu_ctx.hpp"
#include <cstdint>
#include <string>

// Flat 4GB virtual memory reservation: guest address `va` -> g_mem_base + va
bool guest_mem_init();

// Map & relocate all 6 PE modules from game_dir into guest memory and apply IAT patches
bool guest_load_all_modules(const std::string& game_dir);

// Guest Heap / VirtualAlloc (allocates inside 0x20000000 .. 0x5FFFFFFF)
uint32_t guest_alloc(uint32_t size, uint32_t align = 16, bool zero_init = true);
uint32_t guest_realloc(uint32_t ptr, uint32_t new_size, bool zero_init = false);
void     guest_free(uint32_t ptr);
uint32_t guest_alloc_size(uint32_t ptr);

// Allocate a guest thread stack (2MB) + TEB (4KB) inside 0x60000000 .. 0x6FFFFFFF
bool guest_alloc_thread_stack(uint32_t& out_stack_top, uint32_t& out_teb_va, uint32_t tid);

// Synthetic COM / static data allocator inside 0x7E000000 .. 0x7EFFFFFF
uint32_t guest_alloc_static(uint32_t size, uint32_t align = 16);

// String helpers between guest 32-bit pointers and host std::string
std::string guest_read_cstr(uint32_t va);
std::string guest_read_wstr_utf8(uint32_t va);
uint32_t    guest_write_cstr(uint32_t dst_va, uint32_t max_chars, const std::string& s);
uint32_t    guest_write_wstr(uint32_t dst_va, uint32_t max_chars, const std::string& s);

// Resolve a Windows path (relative or absolute) to a host macOS path inside game_dir
extern std::string g_game_dir;
extern std::string g_save_dir;
std::string win_path_to_host(const std::string& win_path);
// Fast cached existence/stat lookup (zero syscalls for nonexistent loose files in read-only g_game_dir)
bool win_path_stat_cached(const std::string& win_path, bool& out_is_dir, uint64_t& out_size);
