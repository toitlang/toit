// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Collections requested by threads that are not scheduler threads run on a
// scheduler thread while the requester waits (Scheduler::gc_on_scheduler_thread).
// Several threads the VM did not create call `toit_gc` and the allocation
// wrappers at the same time, while the Toit process is idle (waiting for
// the reply) or busy (allocating). Each call must come back well before the
// hand-off's timeout: a call that takes a second or more was not served.

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#include "../../include/toit/toit.h"

#define WORKERS 4

typedef struct {
  toit_msg_request_handle_t handle;
  int rounds;
} job_t;

static int64_t now_us() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static int64_t max_call_us = 0;
static pthread_mutex_t max_mutex = PTHREAD_MUTEX_INITIALIZER;

static void* run_worker(void* arg) {
  job_t* job = (job_t*)arg;
  for (int i = 0; i < job->rounds; i++) {
    int64_t start = now_us();
    if (toit_gc() != TOIT_OK) {
      printf("toit_gc failed\n");
      exit(1);
    }
    void* p = toit_malloc(64);
    if (p == NULL) {
      printf("toit_malloc failed\n");
      exit(1);
    }
    free(p);
    int64_t took = now_us() - start;
    pthread_mutex_lock(&max_mutex);
    if (took > max_call_us) max_call_us = took;
    pthread_mutex_unlock(&max_mutex);
  }
  return NULL;
}

static void* run_job(void* arg) {
  job_t* job = (job_t*)arg;
  pthread_t workers[WORKERS];
  for (int i = 0; i < WORKERS; i++) {
    if (pthread_create(&workers[i], NULL, run_worker, job) != 0) {
      printf("unable to create thread\n");
      exit(1);
    }
  }
  for (int i = 0; i < WORKERS; i++) pthread_join(workers[i], NULL);
  if (max_call_us >= 1000000) {
    printf("a collection request took %lld us: not served\n", (long long)max_call_us);
    exit(1);
  }
  uint8_t* reply = (uint8_t*)malloc(1);
  reply[0] = 1;
  if (toit_msg_request_reply(job->handle, reply, 1, true) != TOIT_OK) {
    printf("unable to reply\n");
    exit(1);
  }
  free(job);
  return NULL;
}

static toit_err_t on_created(void* user_data, toit_msg_context_t* context) {
  return TOIT_OK;
}

static toit_err_t on_rpc_request(void* user_data, int sender, int function, toit_msg_request_handle_t handle, uint8_t* data, int length) {
  job_t* job = (job_t*)malloc(sizeof(job_t));
  job->handle = handle;
  job->rounds = length > 0 ? data[0] : 1;
  free(data);
  pthread_t thread;
  if (pthread_create(&thread, NULL, run_job, job) != 0) {
    printf("unable to create thread\n");
    exit(1);
  }
  pthread_detach(thread);
  return TOIT_OK;
}

static void __attribute__((constructor)) init() {
  toit_msg_cbs_t cbs = TOIT_MSG_EMPTY_CBS();
  cbs.on_created = on_created;
  cbs.on_rpc_request = on_rpc_request;
  toit_msg_add_handler("toit.io/external-gc-hand-off", NULL, cbs);
}
