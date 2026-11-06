/*
 * uv_mach_shim.h - macOS-only translate-c workaround.
 *
 * On macOS the SDK's <mach/message.h> guards several Mach message descriptor
 * structs with `xnu_static_assert_struct_size(...)` (a `_Static_assert` on
 * `sizeof(...)`). Zig's translate-c renders those bitfield/anonymous-union
 * structs as `opaque {}`, so the assert becomes `@sizeOf(opaque)` and fails
 * with "no size available for uninstantiable type". libuv's uv.h pulls these
 * headers in, which breaks translating `uv.h` on macOS.
 *
 * The assert macro is defined in <mach/port.h>, which has an include guard.
 * By including <mach/port.h> here first and then redefining the macros to a
 * no-op, the later `#include <mach/port.h>` from <mach/message.h> is a guarded
 * no-op, so our neutralized definitions survive and the size asserts vanish.
 *
 * This only affects translate-c size checks; it does not change any struct
 * layout or generated code. Include this BEFORE uv.h, macOS only.
 */
#pragma once

#include <mach/port.h>

#undef xnu_static_assert_struct_size
#define xnu_static_assert_struct_size(name, expected_size) \
    _Static_assert(1, "size assert disabled for translate-c")

#undef xnu_static_assert_struct_size_kernel_user
#define xnu_static_assert_struct_size_kernel_user(name, k_size, u_size) \
    _Static_assert(1, "size assert disabled for translate-c")

#undef xnu_static_assert_struct_size_kernel_user64_user32
#define xnu_static_assert_struct_size_kernel_user64_user32(name, k_size, u64_size, u32_size) \
    _Static_assert(1, "size assert disabled for translate-c")
