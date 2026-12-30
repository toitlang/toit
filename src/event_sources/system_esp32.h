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

#pragma once

#include <functional>
#include <esp_event.h>

#include "../resource.h"

ESP_EVENT_DECLARE_BASE(WIFI_EVENT);
ESP_EVENT_DECLARE_BASE(IP_EVENT);
ESP_EVENT_DECLARE_BASE(RUN_EVENT);

namespace toit {

struct SystemEvent {
  esp_event_base_t base;
  int32_t id;
  void* event_data;
};

class WifiResourceGroup;

class SystemResource : public Resource {
 public:
  SystemResource(ResourceGroup* group, esp_event_base_t event_base, int32_t event_id = ESP_EVENT_ANY_ID)
      : Resource(group)
      , event_base_(event_base)
      , event_id_(event_id)
      , handler_instance_(null) {}

  esp_event_base_t event_base() { return event_base_; }
  int32_t event_id() { return event_id_; }

  esp_event_handler_instance_t handler_instance() { return handler_instance_; }
  void set_handler_instance(esp_event_handler_instance_t instance) { handler_instance_ = instance; }

 private:
  esp_event_base_t event_base_;
  int32_t event_id_;
  esp_event_handler_instance_t handler_instance_;
};

class SystemEventSource : public EventSource {
 public:
  static SystemEventSource* instance() { return instance_; }

  SystemEventSource();

  ~SystemEventSource();

  void on_register_resource(Locker& locker, Resource* resource) override;

  void on_unregister_resource(Locker& locker, Resource* resource) override;

  // Run the function on the system event core.
  void run(const std::function<void ()>& func);

 private:
  static void on_run_event(void* arg, esp_event_base_t base, int32_t id, void* event_data);
  static void on_resource_event(void* arg, esp_event_base_t base, int32_t id, void* event_data);

  void on_run_event();
  void on_event(SystemResource* system_resource, esp_event_base_t base, int32_t id, void* event_data);

  ConditionVariable* run_cond_;
  bool in_run_;
  bool is_run_done_;
  esp_event_handler_instance_t run_handler_instance_;
  const std::function<void ()>* run_function_ = null;

  static SystemEventSource* instance_;
};

} // namespace toit
