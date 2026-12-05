// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import system.power

/**
Platform operations for Toit on Zephyr.

Reset causes are bit flags, not mutually exclusive enum values. Use a bitwise
  test such as `reset-reason & RESET-WATCHDOG != 0`. The supported flags depend
  on the board; see $supported-reset-reasons.
Zero means no reported cause, rather than a confirmed power-on reset.
*/

/** Reset triggered by the external reset pin. */
RESET-PIN ::= power.RESET-PIN
/** Reset requested by software. */
RESET-SOFTWARE ::= power.RESET-SOFTWARE
/** Reset caused by a supply-voltage drop or power glitch. */
RESET-BROWNOUT ::= power.RESET-BROWNOUT
/** Reset caused by powering on the device. */
RESET-POWER-ON ::= power.RESET-POWER-ON
/** Reset caused by an expired watchdog timer. */
RESET-WATCHDOG ::= power.RESET-WATCHDOG
/** Reset triggered by a debugger or debug interface. */
RESET-DEBUG ::= power.RESET-DEBUG
/** Reset caused by a security violation. */
RESET-SECURITY ::= power.RESET-SECURITY
/** Reset caused by waking from a low-power state. */
RESET-LOW-POWER-WAKE ::= power.RESET-LOW-POWER-WAKE
/** Reset caused by a detected CPU lockup. */
RESET-CPU-LOCKUP ::= power.RESET-CPU-LOCKUP
/** Reset caused by a parity error. */
RESET-PARITY ::= power.RESET-PARITY
/** Reset caused by a phase-locked loop (PLL) error. */
RESET-PLL ::= power.RESET-PLL
/** Reset caused by a clock error. */
RESET-CLOCK ::= power.RESET-CLOCK
/** Reset reported as a hardware fault or platform-specific fatal error. */
RESET-HARDWARE ::= power.RESET-HARDWARE
/** Reset reported by the platform as a user reset. */
RESET-USER ::= power.RESET-USER
/** Reset caused by an unsafe temperature. */
RESET-TEMPERATURE ::= power.RESET-TEMPERATURE
/** Reset caused by entering or leaving the bootloader. */
RESET-BOOTLOADER ::= power.RESET-BOOTLOADER
/** Reset caused by a flash error-correcting code (ECC) error. */
RESET-FLASH ::= power.RESET-FLASH

/**
Resets the device and does not return.

Stops every container and releases its native resources before requesting
  a hardware reset. This does not unwind Toit stacks or run application shutdown
  code. Flush buffered application data and coordinate cleanup beforehand.
On nRF5340, resource cleanup disconnects pins owned by VM peripherals. External
  devices attached to those pins are not reset by this cleanup.
After reboot, $reset-reason includes $RESET-SOFTWARE on the nRF5340.
*/
reset -> none:
  __reset__

/**
Returns the reset-cause bit mask captured at boot.

The port clears the hardware's sticky flags immediately after capturing them,
  so subsequent resets do not accumulate previous causes. Every process reads
  the same cached value for the current boot.
*/
reset-reason -> int:
  #primitive.zephyr.reset-reason

/** Returns the bit mask of reset causes the hardware driver can report. */
supported-reset-reasons -> int:
  #primitive.zephyr.supported-reset-reasons
