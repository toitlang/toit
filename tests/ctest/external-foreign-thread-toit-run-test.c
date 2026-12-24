// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Calls the external C API from a thread that the VM did not create, the way
// an external service calls it from its own task: `toit_gc`, the allocation
// wrappers, `toit_msg_request_reply`, `toit_msg_request_fail` and
// `toit_msg_notify`.

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

#include "../../include/toit/toit.h"

typedef struct {
  toit_msg_context_t* msg_context;
} test_service_t;

typedef struct {
  test_service_t* service;
  int sender;
  int function;
  toit_msg_request_handle_t handle;
  uint8_t* data;
  int length;
} job_t;

static toit_err_t on_created(void* user_data, toit_msg_context_t* context) {
  test_service_t* test_service = (test_service_t*)user_data;
  test_service->msg_context = context;
  return TOIT_OK;
}

static void* run_job(void* arg) {
  job_t* job = (job_t*)arg;
  if (toit_gc() != TOIT_OK) {
    printf("toit_gc failed\n");
    exit(1);
  }
  uint8_t* buffer = (uint8_t*)toit_malloc(job->length + 1);
  uint8_t* zeroed = (uint8_t*)toit_calloc(4, 4);
  if (buffer == NULL || zeroed == NULL || zeroed[15] != 0) {
    printf("allocation failed\n");
    exit(1);
  }
  buffer = (uint8_t*)toit_realloc(buffer, job->length + 2);
  if (buffer == NULL) {
    printf("reallocation failed\n");
    exit(1);
  }
  free(zeroed);
  if (job->function == 0) {
    // Echo the request as a notification and as the reply.
    memcpy(buffer, job->data, job->length);
    uint8_t* copy = (uint8_t*)toit_malloc(job->length + 1);
    if (copy == NULL) {
      printf("copy allocation failed\n");
      exit(1);
    }
    memcpy(copy, job->data, job->length);
    if (toit_msg_notify(job->service->msg_context, job->sender, copy, job->length, true) != TOIT_OK) {
      printf("unable to notify\n");
      exit(1);
    }
    if (toit_msg_request_reply(job->handle, buffer, job->length, true) != TOIT_OK) {
      printf("unable to reply\n");
      exit(1);
    }
  } else {
    free(buffer);
    if (toit_msg_request_fail(job->handle, "FOREIGN_FAIL") != TOIT_OK) {
      printf("unable to fail\n");
      exit(1);
    }
  }
  free(job->data);
  free(job);
  return NULL;
}

static toit_err_t on_rpc_request(void* user_data, int sender, int function, toit_msg_request_handle_t handle, uint8_t* data, int length) {
  // Answer on a thread of our own, like a service that hands requests to a
  // worker task.
  job_t* job = (job_t*)malloc(sizeof(job_t));
  job->service = (test_service_t*)user_data;
  job->sender = sender;
  job->function = function;
  job->handle = handle;
  job->data = data;
  job->length = length;
  pthread_t thread;
  if (pthread_create(&thread, NULL, run_job, job) != 0) {
    printf("unable to create thread\n");
    exit(1);
  }
  pthread_detach(thread);
  return TOIT_OK;
}

static toit_err_t on_removed(void* user_data) {
  free(user_data);
  return TOIT_OK;
}

static void __attribute__((constructor)) init() {
  test_service_t* test_service = (test_service_t*)malloc(sizeof(test_service_t));
  test_service->msg_context = NULL;
  toit_msg_cbs_t cbs = TOIT_MSG_EMPTY_CBS();
  cbs.on_created = on_created;
  cbs.on_rpc_request = on_rpc_request;
  cbs.on_removed = on_removed;
  toit_msg_add_handler("toit.io/external-foreign-thread", test_service, cbs);
}
