// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#pragma once

#include <stdint.h>

namespace toit {

// Serializes explicit, nonblocking scans. The radio topology mutex must cover
// these transitions AND their corresponding IDF calls. IDF supplies no token
// from scan_start; a canceled scan therefore keeps the slot until its terminal
// callback and successful result-list disposal. Tokens protect VM-side stale
// reads/cancellation, not arbitrary duplicate events from the driver.
class RawWifiScanLifecycle {
public:
  enum Phase { IDLE, RUNNING, READY, DRAINING, DISCARDING, CLOSED };
  enum Action { NO_ACTION, STOP_SCAN, CLEAR_RESULTS };
  // Positive Smis on 32-bit Toit. Never wrap and alias an old request.
  static constexpr uint32_t kMaximumToken = 0x3fffffff;

  explicit RawWifiScanLifecycle(uint32_t token = 0) : token_(token) {}

  Phase phase() const { return phase_; }
  uint32_t token() const { return token_; }
  int result() const { return result_; }
  bool owns(uint32_t token) const { return token != 0 && token == token_; }

  bool begin() {
    if (phase_ != IDLE || token_ >= kMaximumToken) return false;
    token_++;
    result_ = 0;
    phase_ = RUNNING;
    return true;
  }

  // Only for a rejected scan_start, which did not admit a driver operation.
  bool start_failed(uint32_t token) {
    if (!owns(token) || phase_ != RUNNING) return false;
    phase_ = IDLE;
    return true;
  }

  Action driver_done(int result) {
    if (phase_ == RUNNING) {
      result_ = result;
      phase_ = READY;
    } else if (phase_ == DRAINING) {
      phase_ = DISCARDING;
      return CLEAR_RESULTS;
    }
    return NO_ACTION;
  }

  bool readable(uint32_t token) const {
    return owns(token) && phase_ == READY && result_ == 0;
  }

  Action cancel(uint32_t token) {
    if (!owns(token)) return NO_ACTION;
    if (phase_ == RUNNING) {
      phase_ = DRAINING;
      return STOP_SCAN;
    }
    if (phase_ == READY || phase_ == DISCARDING) {
      phase_ = DISCARDING;
      return CLEAR_RESULTS;
    }
    return NO_ACTION;
  }

  // A failed clear leaves DISCARDING intact and prevents successor admission.
  bool discarded(uint32_t token) {
    if (!owns(token) || phase_ != DISCARDING) return false;
    phase_ = IDLE;
    return true;
  }

  // The owner must stop/deinitialize the driver and dispose its result list
  // before destroying storage; this transition alone does neither operation.
  void close() { phase_ = CLOSED; }

private:
  Phase phase_ = IDLE;
  uint32_t token_;
  int result_ = 0;
};

// One consumed driver record stays owned until conversion into managed values
// has succeeded. A retry must not fetch another record. Fetch returns zero on
// success and a driver error otherwise; it must not consume on failure. Calls
// require the same topology lock as the lifecycle. The record type must be a
// self-contained value, never a pointer into the driver's freed scan list.
template<typename Record>
class RawWifiScanRecord {
public:
  bool pending() const { return pending_; }

  template<typename Fetch>
  int prepare(Fetch fetch, const Record** result) {
    *result = nullptr;
    if (!pending_) {
      int error = fetch(&record_);
      if (error != 0) return error;
      pending_ = true;
    }
    *result = &record_;
    return 0;
  }

  bool commit() {
    if (!pending_) return false;
    pending_ = false;
    return true;
  }

  // The enclosing scan owner clears any unconsumed driver list separately.
  void discard() { pending_ = false; }

private:
  Record record_ = {};
  bool pending_ = false;
};

}  // namespace toit
