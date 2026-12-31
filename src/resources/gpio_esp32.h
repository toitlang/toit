// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#pragma once

#include "../top.h"

#ifdef TOIT_ESP32

namespace toit {

// Shared access to the GPIO pin pool (defined in gpio_esp32.cc).
//
// Peripherals (RMT, I2C, SPI, ...) take a raw GPIO number and reserve/release
// the pin from this pool themselves.
//
// Pins are encoded as a single signed integer (see lib/gpio/gpio.toit
// `to-pin-num_`):
//   * -1       : no pin.
//   * num >= 0 : the peripheral reserves the pin and releases it when it is
//                closed.
//   * num <= -2: old API (deprecated). The Toit-side `gpio.Pin` owns the reservation;
//                the GPIO number is `-num - 2` and must not be reserved here.

// Reserves the GPIO pin `num` in the shared pin pool.
// Returns false if the pin is already in use.
bool gpio_pool_take(int num);

// Resets the configuration of `num` and returns it to the shared pin pool.
void gpio_pool_put(int num);

// Whether nobody has reserved the pin.
bool gpio_pool_is_available(int num);

// Whether the pin is restricted (for example used for flash or PSRAM).
bool gpio_is_restricted_pin(int num);

// The configuration of a pin that was opened as `gpio.Pin`.
enum GpioConfigFlag {
  GPIO_CONFIG_INPUT = 1,
  GPIO_CONFIG_OUTPUT = 2,
  GPIO_CONFIG_PULL_UP = 4,
  GPIO_CONFIG_PULL_DOWN = 8,
  GPIO_CONFIG_OPEN_DRAIN = 16,
};

// Prepares a pin that is open as `gpio.Pin` for being used by the ULP.
// The `flags` are the new configuration of the pin. This function doesn't
// change the pin itself.
// Returns false if the pin isn't open, or if a task is waiting for an edge.
bool gpio_share(int num, int flags, int* current_level);

// Gives a pin that was used by the ULP back to the GPIO peripheral.
// If it is still open as `gpio.Pin`, then it is configured the same way as
// before, and keeps its level.
// The caller must hold the global mutex.
void gpio_restore_digital(const Locker& global_locker, int num);

// Decodes an encoded pin value.
// Returns the GPIO number, -1 for "no pin", or -2 for an invalid encoding.
// Sets `*owned` to true when the caller must reserve the pin and release it
// again when done (encoded >= 0); false for a deprecated `gpio.Pin`.
static inline int gpio_decode_pin(int encoded, bool* owned) {
  if (encoded >= 0) {
    *owned = true;
    return encoded;
  }
  *owned = false;
  if (encoded == -1) return -1;
  if (encoded < -65) return -2;
  return -encoded - 2;
}

// Returns pin numbers back to the shared pool for every set bit in `mask`.
static inline void gpio_pool_put_mask(uint64_t mask) {
  for (int num = 0; mask != 0; num++, mask >>= 1) {
    if (mask & 1) gpio_pool_put(num);
  }
}

// Restores the standard Toit GPIO ISR handler on `pin` (e.g. after a peripheral
// borrowed a `gpio.Pin` and installed its own ISR handler).
void gpio_restore_pin_isr_handler(int pin);

// Reserves a set of GPIO pins for a single peripheral transactionally.
//
// Decode each encoded pin with `decode_and_take`. If any reservation fails the
// destructor releases everything taken so far, unless `keep()` was called. On
// success, copy the owned pins into the peripheral's resource (see `GpioPins`)
// and call `keep()`.
//
// The reserved pins are tracked as a bit-mask (bit N == GPIO N). GPIO numbers
// stay well below 64 on all supported chips, so a single `uint64_t` suffices.
class GpioPinReserver {
 public:
  ~GpioPinReserver() { gpio_pool_put_mask(owned_); }

  // Decodes `encoded` and, when the peripheral owns the pin (>= 0), reserves it.
  // On a failed reservation sets `*ok` to false and returns -1. Otherwise
  // returns the decoded GPIO number (or -1 for "no pin").
  // When `owned_out` is given, it is set to true iff the pin was reserved here,
  // so the caller can apply any extra pin configuration.
  int decode_and_take(int encoded, bool* ok, bool* owned_out = null) {
    bool owned;
    int num = gpio_decode_pin(encoded, &owned);
    if (owned_out) *owned_out = owned;
    if (encoded == -1) return -1;
    if (num < 0 || num >= 64) {
      *ok = false;
      return -2;
    }
    if (owned) {
      if (!gpio_pool_take(num)) {
        *ok = false;
        return -1;
      }
      owned_ |= uint64_t(1) << num;
    }
    return num;
  }

  // Transfers ownership of the reserved pins out of the reserver so the
  // destructor no longer releases them. Call after the pins have been copied
  // into the resource with `GpioPins::adopt`/`append`.
  void keep() { owned_ = 0; }

  // Whether at least one pin was reserved here.
  bool any() const { return owned_ != 0; }

  // The set of reserved pins as a bit-mask (bit N == GPIO N).
  uint64_t mask() const { return owned_; }

 private:
  uint64_t owned_ = 0;
};

// Holds the GPIO pins owned by a peripheral resource so they can be released
// when the resource is destroyed. Store one of these in the resource and call
// `adopt` after a successful reservation.
class GpioPins {
 public:
  void adopt(const GpioPinReserver& reserver) { mask_ = reserver.mask(); }

  bool any() const { return mask_ != 0; }

  // Like `adopt`, but adds to the already-owned pins instead of replacing them.
  // Used by peripherals that reserve pins across several primitive calls (e.g.
  // a pulse-counter unit that adds channels one at a time).
  void append(const GpioPinReserver& reserver) { mask_ |= reserver.mask(); }

  // Releases all owned pins back into the pool. Safe to call more than once.
  void release() {
    gpio_pool_put_mask(mask_);
    mask_ = 0;
  }

 private:
  uint64_t mask_ = 0;
};

} // namespace toit

#endif // TOIT_ESP32
