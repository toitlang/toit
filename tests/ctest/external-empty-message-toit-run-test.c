// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Empty messages from an embedder (include/toit/toit.h): with a length of 0
// the data may be NULL (ESP-IDF's malloc(0) returns NULL) or a block from
// malloc; both arrive as an empty byte array. NULL data with a non-zero
// length is refused with TOIT_ERR_ERROR and sends nothing.
//
// RPC functions (the request's data is ignored):
//   1: reply (NULL, 0).
//   2: reply (a block, 0).
//   3: reply (NULL, BIG): must fail; then reply #[the error code].
//   4: notify (NULL, 0), then reply #[the error code].
//   5: notify (a block, 0), then reply #[the error code].
//   6: notify (NULL, BIG), then reply #[the error code].

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

#include "../../include/toit/toit.h"

#define BIG 1000000

static toit_msg_context_t* msg_context = NULL;

static toit_err_t on_created(void* user_data, toit_msg_context_t* context) {
  msg_context = context;
  return TOIT_OK;
}

static toit_err_t reply_code(toit_msg_request_handle_t handle, toit_err_t code) {
  uint8_t* data = (uint8_t*)malloc(1);
  if (data == NULL) return TOIT_ERR_OOM;
  data[0] = (uint8_t)code;
  return toit_msg_request_reply(handle, data, 1, true);
}

static toit_err_t on_rpc_request(void* user_data, int sender, int function,
                                 toit_msg_request_handle_t handle, uint8_t* data, int length) {
  free(data);
  toit_err_t err = TOIT_ERR_ERROR;
  switch (function) {
    case 1:
      err = toit_msg_request_reply(handle, NULL, 0, true);
      if (err != TOIT_OK) printf("reply (NULL, 0) failed: %d\n", err);
      return TOIT_OK;
    case 2:
      err = toit_msg_request_reply(handle, (uint8_t*)malloc(1), 0, true);
      if (err != TOIT_OK) printf("reply (block, 0) failed: %d\n", err);
      return TOIT_OK;
    case 3:
      err = toit_msg_request_reply(handle, NULL, BIG, true);
      break;
    case 4:
      err = toit_msg_notify(msg_context, sender, NULL, 0, true);
      break;
    case 5:
      err = toit_msg_notify(msg_context, sender, (uint8_t*)malloc(1), 0, true);
      break;
    case 6:
      err = toit_msg_notify(msg_context, sender, NULL, BIG, true);
      break;
  }
  if (reply_code(handle, err) != TOIT_OK) printf("unable to reply\n");
  return TOIT_OK;
}

static toit_err_t on_removed(void* user_data) {
  return TOIT_OK;
}

static void __attribute__((constructor)) init() {
  toit_msg_cbs_t cbs = TOIT_MSG_EMPTY_CBS();
  cbs.on_created = on_created;
  cbs.on_rpc_request = on_rpc_request;
  cbs.on_removed = on_removed;
  toit_msg_add_handler("toit.io/external-empty", NULL, cbs);
}
