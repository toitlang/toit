// Copyright (C) 2018 Toitware ApS.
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

#include "../top.h"

#ifdef TOIT_ESP32

#include <esp_event.h>

#include "../os.h"
#include "../objects_inline.h"
#include "system_esp32.h"

ESP_EVENT_DEFINE_BASE(RUN_EVENT);

namespace toit {

static const int RUN_MAX_DELAY_MS = 5 * 1000;

SystemEventSource::SystemEventSource()
    : EventSource("System", 1)
    , run_cond_(OS::allocate_condition_variable(mutex()))
    , in_run_(false)
    , run_handler_instance_(null) {
  { HeapTagScope scope(ITERATE_CUSTOM_TAGS + THREAD_SPAWN_MALLOC_TAG);
    FATAL_IF_NOT_ESP_OK(esp_event_loop_create_default());
  }
  FATAL_IF_NOT_ESP_OK(esp_event_handler_instance_register(
      RUN_EVENT, ESP_EVENT_ANY_ID, on_run_event, this, &run_handler_instance_));
  ASSERT(instance_ == null);
  instance_ = this;
}

SystemEventSource::~SystemEventSource() {
  FATAL_IF_NOT_ESP_OK(esp_event_handler_instance_unregister(
      RUN_EVENT, ESP_EVENT_ANY_ID, run_handler_instance_));
  FATAL_IF_NOT_ESP_OK(esp_event_loop_delete_default());
  OS::dispose(run_cond_);
  instance_ = null;
}

void SystemEventSource::run(const std::function<void ()>& func) {
  Locker locker(mutex());
  while (in_run_) {
    OS::wait(run_cond_);
  }
  in_run_ = true;
  is_run_done_ = false;
  // The event has no data, so posting it doesn't need to allocate memory.
  run_function_ = &func;
  { // The call to post an event must be done without holding
    // the lock, because we will wait if the queue is full and
    // we need the lock to handle and thus consume events.
    Unlocker unlock(locker);
    TickType_t ticks = RUN_MAX_DELAY_MS / portTICK_PERIOD_MS;
    FATAL_IF_NOT_ESP_OK(esp_event_post(RUN_EVENT, 0, null, 0, ticks));
  }
  while (!is_run_done_) {
    OS::wait(run_cond_);
  }
  run_function_ = null;
  in_run_ = false;
  // The condition is also used by threads that wait for their function to be done.
  // Waking up only one thread could pick the wrong one.
  OS::signal_all(run_cond_);
}

void SystemEventSource::on_register_resource(Locker& locker, Resource* resource) {
  SystemResource* system_resource = static_cast<SystemResource*>(resource);
  esp_event_base_t base = system_resource->event_base();
  int32_t id = system_resource->event_id();
  esp_event_handler_instance_t handler_instance = null;
  { // The call to register the event handler must be done
    // without holding the lock, because registering might
    // be forced to wait until any ongoing event handling
    // is done. If the event handling itself is blocked on
    // the mutex in SystemEventSource::on_event, then we
    // would get stuck here if we do not release the lock.
    Unlocker unlock(locker);
    FATAL_IF_NOT_ESP_OK(esp_event_handler_instance_register(
        base, id, on_resource_event, system_resource, &handler_instance));
  }
  system_resource->set_handler_instance(handler_instance);
}

void SystemEventSource::on_unregister_resource(Locker& locker, Resource* resource) {
  SystemResource* system_resource = static_cast<SystemResource*>(resource);
  esp_event_handler_instance_t handler_instance = system_resource->handler_instance();
  if (handler_instance == null) return;
  system_resource->set_handler_instance(null);
  esp_event_base_t base = system_resource->event_base();
  int32_t id = system_resource->event_id();
  { // The call to unregister the event handler must be done
    // without holding the lock. See comment for the equivalent
    // situation in SystemEventSource::on_register_resource.
    Unlocker unlock(locker);
    FATAL_IF_NOT_ESP_OK(esp_event_handler_instance_unregister(base, id, handler_instance));
  }
}

void SystemEventSource::on_run_event() {
  Thread::ensure_system_thread();
  Locker locker(mutex());

  HeapTagScope scope(ITERATE_CUSTOM_TAGS + EVENT_SOURCE_MALLOC_TAG);
  (*run_function_)();
  is_run_done_ = true;
  OS::signal_all(run_cond_);
}

void SystemEventSource::on_event(SystemResource* system_resource, esp_event_base_t base, int32_t id, void* event_data) {
  Thread::ensure_system_thread();
  Locker locker(mutex());

  if (!is_linked_resource(system_resource)) return;

  HeapTagScope scope(ITERATE_CUSTOM_TAGS + EVENT_SOURCE_MALLOC_TAG);
  SystemEvent event = {base, id, event_data};
  dispatch(locker, system_resource, reinterpret_cast<word>(&event));
}

void SystemEventSource::on_run_event(void* arg, esp_event_base_t base, int32_t id, void* event_data) {
  unvoid_cast<SystemEventSource*>(arg)->on_run_event();
}

void SystemEventSource::on_resource_event(void* arg, esp_event_base_t base, int32_t id, void* event_data) {
  instance_->on_event(unvoid_cast<SystemResource*>(arg), base, id, event_data);
}

SystemEventSource* SystemEventSource::instance_ = null;

} // namespace toit

#endif // TOIT_ESP32
