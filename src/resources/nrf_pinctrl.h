// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.
#pragma once

#include <zephyr/drivers/pinctrl.h>
#include <zephyr/dt-bindings/pinctrl/nrf-pinctrl.h>

namespace toit {

// Zephyr keeps these tables by reference until the next remap.
template <unsigned N> class NrfPinctrl {
 public:
  int map(pinctrl_dev_config* config, const int (&pins)[N],
          const uint32_t (&functions)[N], uint32_t pull_ups = 0) {
    for (unsigned i = 0; i < N; i++) {
      active_[i] = (functions[i] << NRF_FUN_POS) |
          (pins[i] < 0 ? NRF_PIN_DISCONNECTED : static_cast<uint32_t>(pins[i]));
      sleep_[i] = active_[i] | BIT(NRF_LP_POS);
      if (pull_ups & BIT(i)) active_[i] |= NRF_PULL_UP << NRF_PULL_POS;
    }
    states_[0] = {active_, N, PINCTRL_STATE_DEFAULT};
    states_[1] = {sleep_, N, PINCTRL_STATE_SLEEP};
    return pinctrl_update_states(config, states_, 2);
  }

 private:
  pinctrl_soc_pin_t active_[N], sleep_[N];
  pinctrl_state states_[2];
};
}  // namespace toit
