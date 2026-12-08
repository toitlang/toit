/* Copyright (C) 2026 Toit contributors.
 * Use of this source code is governed by the LGPL-2.1 license in LICENSE. */

#ifdef CONFIG_SOC_NRF5340_CPUAPP
SECTION_PROLOGUE(.toit_flash_layout,,ALIGN(4))
{
  KEEP(*(.toit.flash_layout))
} GROUP_LINK_IN(ROMABLE_REGION)
#endif

SECTION_PROLOGUE(.toit_extension,,ALIGN(4096))
{
  KEEP(*(.toit.extension))
} GROUP_LINK_IN(ROMABLE_REGION)
