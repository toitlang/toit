// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

#include <stdint.h>
#include <stdlib.h>

#include "../../include/toit/toit.h"

static toit_err_t on_rpc_request(void* user_data, int sender, int function, toit_msg_request_handle_t handle, uint8_t* data, int length) {
  return toit_msg_request_reply(handle, data, length, true);
}

static void __attribute__((constructor)) init() {
  toit_msg_cbs_t cbs = TOIT_MSG_EMPTY_CBS();
  toit_msg_add_handler("toit.io/external-test-no-callbacks", NULL, cbs);
  cbs.on_rpc_request = on_rpc_request;
  toit_msg_add_handler("toit.io/external-test-echo", NULL, cbs);
}
