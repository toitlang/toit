local TARGET_NAME = "toit"
local LIB_DIR = "$(buildir)/" .. TARGET_NAME .. "/"
local LIB_NAME = "lib" .. TARGET_NAME .. ".a "

-- Path to the Toit VM build output (built by cmake/ninja separately).
local TOIT_BUILD = SDK_TOP .. "/../../build/ec618"

-- Toit-owned build-time configuration header. Force-included here so the
-- PLAT side of the build sees the same CONFIG_TOIT_EC618_* values the
-- CMake build (toolchains/ec618.cmake) has already compiled into
-- libtoit_vm.a.
local TOIT_EC618_CONFIG = SDK_TOP .. "/../../toolchains/ec618/ec618_config.h"

target(TARGET_NAME)
    set_kind("static")
    set_targetdir(LIB_DIR)

    add_includedirs("./inc", {public = true})
    add_includedirs(USER_PROJECT_DIR .. "/src/cmpctmalloc", {public = true})
    add_files("./src/*.c|bsp_custom.c|sys_ro_override.c", {public = true})
    add_cxflags("-include " .. TOIT_EC618_CONFIG, {force = true, public = true})

    -- Link the project's own library.
    LIB_USER = LIB_USER .. SDK_TOP .. "/" .. LIB_DIR .. LIB_NAME .. " "

    -- Link the Toit VM library and mbedTLS libraries, except in the base
    -- half of the two-stage link:
    -- TOIT_BASE_LINK=1 links the base alone, with no VM archives; slots
    -- link separately against the resulting base.elf.
    if os.getenv("TOIT_BASE_LINK") ~= "1" then
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/src/libtoit_vm.a "
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/mbedtls/library/libmbedtls.a "
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/mbedtls/library/libmbedx509.a "
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/mbedtls/tf-psa-crypto/core/libtfpsacrypto.a "
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/mbedtls/tf-psa-crypto/drivers/builtin/libbuiltin.a "
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/mbedtls/tf-psa-crypto/drivers/everest/libeverest.a "
        LIB_USER = LIB_USER .. TOIT_BUILD .. "/mbedtls/tf-psa-crypto/drivers/p256-m/libp256-m.a "
    end
target_end()

-- Align the prebuilt kernel's task stacks and use Toit's platform entry.
target(TARGET_NAME .. ".elf")
    add_ldflags("-Wl,--wrap=pxPortInitialiseStack,--wrap=main_entry", {force = true})
target_end()

-- Optional progress markers for early platform bring-up.
if os.getenv("TOIT_EC618_BOOT_DIAGNOSTICS") == "1" then
    target(TARGET_NAME)
        add_cxflags("-DTOIT_EC618_BOOT_DIAGNOSTICS=1", {force = true})
    target_end()
    target(TARGET_NAME .. ".elf")
        add_cxflags("-DTOIT_EC618_BOOT_DIAGNOSTICS=1", {force = true})
    target_end()
end

-- Recursive SDK source globs follow filesystem enumeration order. Freeze the
-- object order before archiving/linking so identical inputs retain the same
-- base addresses across checkouts. Normalize Windows path separators too.
for _, name in ipairs({"driver", TARGET_NAME, TARGET_NAME .. ".elf"}) do
    target(name)
        before_link(function (target)
            table.sort(target:objectfiles(), function (a, b)
                a = a:gsub("\\", "/")
                b = b:gsub("\\", "/")
                -- Lua string comparison can use host locale collation.
                -- Compare bytes so punctuation has the same order everywhere.
                for i = 1, math.min(#a, #b) do
                    local x, y = a:byte(i), b:byte(i)
                    if x ~= y then
                        return x < y
                    end
                end
                return #a < #b
            end)
        end)
    target_end()
end
