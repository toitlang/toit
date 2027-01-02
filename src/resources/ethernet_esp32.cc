// Copyright (C) 2021 Toitware ApS.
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

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_ETHERNET) && (defined(CONFIG_ETH_USE_SPI_ETHERNET) || defined(CONFIG_ETH_USE_ESP32_EMAC) || defined(CONFIG_ETH_USE_OPENETH))

#include <esp_eth.h>
#if CONFIG_IDF_TARGET_ESP32 && (defined(CONFIG_ETH_USE_ESP32_EMAC) || defined(CONFIG_ETH_USE_OPENETH))
#include <esp_eth_phy_ip101.h>
#include <esp_eth_phy_lan87xx.h>
#include <esp_eth_phy_dp83848.h>
#endif
#ifdef CONFIG_ETH_USE_SPI_ETHERNET
#include <esp_eth_mac_w5500.h>
#include <esp_eth_phy_w5500.h>
#endif
#include <esp_mac.h>
#include <esp_netif.h>
#include <rom/ets_sys.h>

#include "../resource.h"
#include "../objects.h"
#include "../objects_inline.h"
#include "../process.h"
#include "../primitive.h"
#include "../resource_pool.h"
#include "../vm.h"

#include "../event_sources/system_esp32.h"
#include "spi_esp32.h"
#include "gpio_esp32.h"

namespace toit {

enum {
  ETHERNET_CONNECTED    = 1 << 0,
  ETHERNET_DHCP_SUCCESS = 1 << 1,
  ETHERNET_DISCONNECTED = 1 << 2,
  ETHERNET_IP_LOST      = 1 << 3,
};

enum {
  MAC_CHIP_ESP32    = 0,
  MAC_CHIP_W5500    = 1,
  MAC_CHIP_OPENETH  = 2,
};

enum {
  PHY_CHIP_IP101    = 1,
  PHY_CHIP_LAN8720  = 2,
  PHY_CHIP_DP83848  = 3,
};

// Keep in sync with the definitions in ethernet.toit.
enum {
  CLOCK_MODE_DEFAULT = 0,
  CLOCK_MODE_IN      = 1,
  CLOCK_MODE_OUT     = 2,
};

const int kInvalidEthernet = -1;

// Starting the driver waits this long for the negotiation of the link, and
// blocks the thread of the process meanwhile. Without a cable there is never
// a link, so only wait until the PHY has dropped the old one. The driver
// notices the new link the next time it checks for it.
const int kNegotiationTimeoutMs = 100;
const int kCheckLinkPeriodMs = 500;

// Only allow one instance of WiFi running.
static ResourcePool<int, kInvalidEthernet> ethernet_pool(
    0
);

// Releases everything that belongs to an installed driver.
// Errors don't stop the clean-up, as nothing better can be done about them.
static void uninstall_driver(int id, esp_eth_mac_t* mac, esp_eth_phy_t* phy,
                             esp_netif_t* netif, esp_eth_handle_t eth_handle,
                             esp_eth_netif_glue_handle_t netif_glue) {
  // The driver counts the glue as a user, and can't be uninstalled before the
  // glue is gone.
  if (netif_glue) esp_eth_del_netif_glue(netif_glue);
  esp_err_t err = esp_eth_driver_uninstall(eth_handle);
  if (err != ESP_OK) {
    ets_printf("[ethernet] uninstalling the driver failed: %s\n", esp_err_to_name(err));
  }
  esp_netif_destroy(netif);
  ethernet_pool.put(id);
  phy->del(phy);
  mac->del(mac);
}

class EthernetResourceGroup : public ResourceGroup {
 public:
  TAG(EthernetResourceGroup);
  EthernetResourceGroup(Process* process, SystemEventSource* event_source, int id,
                        esp_eth_mac_t* mac, esp_eth_phy_t* phy,
                        esp_netif_t* netif, esp_eth_handle_t eth_handle,
                        esp_eth_netif_glue_handle_t netif_glue)
      : ResourceGroup(process, event_source)
      , id_(id)
      , mac_(mac)
      , phy_(phy)
      , netif_(netif)
      , eth_handle_(eth_handle)
      , netif_glue_(netif_glue) {
    clear_ip_addresses();
  }

  // Keep in sync with the definitions in ethernet.toit.
  static const int OWN_ADDRESS = 0;
  static const int MAIN_DNS_ADDRESS = 1;
  static const int BACKUP_DNS_ADDRESS = 2;
  static const int NUMBER_OF_ADDRESSES = 3;

  // Returns 0 if there is no such address.
  // Callers must hold event_source()->mutex().
  uint32 ip_address(int index) const { return ip_addresses_[index]; }
  bool has_ip_address(int index) const { return ip_addresses_[index] != 0; }

  void set_ip_address(int index, uint32 address) { ip_addresses_[index] = address; }
  void clear_ip_addresses() {
    for (int i = 0; i < NUMBER_OF_ADDRESSES; i++) ip_addresses_[i] = 0;
  }

  esp_err_t connect() {
    return esp_eth_start(eth_handle_);
  }

  ~EthernetResourceGroup() {
    // Fails with ESP_ERR_INVALID_STATE if the driver was never started, for
    // example because the task was canceled before it could connect.
    esp_err_t err = esp_eth_stop(eth_handle_);
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
      ets_printf("[ethernet] stopping the driver failed: %s\n", esp_err_to_name(err));
    }
    uninstall_driver(id_, mac_, phy_, netif_, eth_handle_, netif_glue_);
    owned_pins_.release();
  }

  uint32_t on_event(Resource* resource, word data, uint32_t state) override;

  esp_err_t set_hostname(const char* hostname) {
    return esp_netif_set_hostname(netif_, hostname);
  }

  GpioPins& owned_pins() { return owned_pins_; }

 private:
  uint32 read_dns_address(esp_netif_dns_type_t type) {
    esp_netif_dns_info_t dns_info = {};
    if (esp_netif_get_dns_info(netif_, type, &dns_info) == ESP_OK &&
        dns_info.ip.type == ESP_IPADDR_TYPE_V4) {
      return dns_info.ip.u_addr.ip4.addr;
    }
    return 0;
  }

  int id_;
  esp_eth_mac_t* mac_;
  esp_eth_phy_t* phy_;
  esp_netif_t* netif_;
  esp_eth_handle_t eth_handle_;
  esp_eth_netif_glue_handle_t netif_glue_;
  uint32 ip_addresses_[NUMBER_OF_ADDRESSES];
  GpioPins owned_pins_;
};

class EthernetEvents : public SystemResource {
 public:
  TAG(EthernetEvents);
  explicit EthernetEvents(EthernetResourceGroup* group)
      : SystemResource(group, ETH_EVENT)
      , connected_(false) {}

  ~EthernetEvents() {}

  bool connected() const { return connected_; }
  void set_connected(bool connected) { connected_ = connected; }

 private:
  friend class EthernetResourceGroup;
  bool connected_;
};

class EthernetIpEvents : public SystemResource {
 public:
  TAG(EthernetIpEvents);
  explicit EthernetIpEvents(EthernetResourceGroup* group)
      : SystemResource(group, IP_EVENT) {}

 private:
  friend class EthernetResourceGroup;
};

uint32_t EthernetResourceGroup::on_event(Resource* resource, word data, uint32_t state) {
  SystemEvent* system_event = reinterpret_cast<SystemEvent*>(data);
  if (system_event->base == ETH_EVENT) {
    if (system_event->event_data == null ||
        *reinterpret_cast<esp_eth_handle_t*>(system_event->event_data) != eth_handle_) {
      return state;
    }
    EthernetEvents* events = static_cast<EthernetEvents*>(resource);
    switch (system_event->id) {
      case ETHERNET_EVENT_CONNECTED:
        events->set_connected(true);
        state |= ETHERNET_CONNECTED;
        break;

      case ETHERNET_EVENT_DISCONNECTED:
        // Ignore stale or initial disconnected events before a link has been
        // established.
        if (!events->connected()) break;
        state |= ETHERNET_DISCONNECTED;
        break;

      case ETHERNET_EVENT_START:
        break;

      case ETHERNET_EVENT_STOP:
        break;

      default:
        ets_printf("unhandled Ethernet event: %d\n", system_event->id);
    }
  } else if (system_event->base == IP_EVENT) {
    switch (system_event->id) {
      case IP_EVENT_ETH_GOT_IP: {
        ip_event_got_ip_t* event = reinterpret_cast<ip_event_got_ip_t*>(system_event->event_data);
        if (event == null || event->esp_netif != netif_) break;
        uint32 main_dns = read_dns_address(ESP_NETIF_DNS_MAIN);
        uint32 backup_dns = read_dns_address(ESP_NETIF_DNS_BACKUP);
        clear_ip_addresses();
        set_ip_address(OWN_ADDRESS, event->ip_info.ip.addr);
        set_ip_address(MAIN_DNS_ADDRESS, main_dns);
        set_ip_address(BACKUP_DNS_ADDRESS, backup_dns);
        state |= ETHERNET_DHCP_SUCCESS;
        break;
      }

      case IP_EVENT_ETH_LOST_IP: {
        ip_event_got_ip_t* event = reinterpret_cast<ip_event_got_ip_t*>(system_event->event_data);
        if (event == null || event->esp_netif != netif_) break;
        // The timer behind this event can be from before the connection was
        // closed and opened again. Nothing is lost before there is an address.
        if (!has_ip_address(OWN_ADDRESS)) break;
        clear_ip_addresses();
        state |= ETHERNET_IP_LOST;
        break;
      }

      default:
        // The events of the other network interfaces.
        break;
    }
  } else {
    FATAL("unhandled event: %d\n", system_event->base);
  }

  return state;
}

MODULE_IMPLEMENTATION(ethernet, MODULE_ETHERNET)

PRIMITIVE(init) {
  ARGS(int, mac_chip, int, phy_chip, int, phy_addr, int, phy_reset_num, int, mdc_num, int, mdio_num,
       int, clock_mode, int, clock_pin)

#if (!CONFIG_IDF_TARGET_ESP32) || (!defined(CONFIG_ETH_USE_ESP32_EMAC) && !defined(CONFIG_ETH_USE_OPENETH))
  return Primitive::os_error(ESP_FAIL, process);
#else
  int resolved_clock_mode = clock_mode;
  int resolved_clock_pin = clock_pin;
  if (mac_chip == MAC_CHIP_ESP32) {
    if (resolved_clock_mode == CLOCK_MODE_DEFAULT) {
#if defined(CONFIG_TOIT_ETHERNET_CLOCK_OUT_GPIO) && CONFIG_TOIT_ETHERNET_CLOCK_OUT_GPIO >= 0
      resolved_clock_mode = CLOCK_MODE_OUT;
      resolved_clock_pin = CONFIG_TOIT_ETHERNET_CLOCK_OUT_GPIO;
#else
      resolved_clock_mode = CLOCK_MODE_IN;
      resolved_clock_pin = 0;
#endif
    }
    if (resolved_clock_mode == CLOCK_MODE_OUT) {
      // The ESP32 can only output the clock on these pins.
      if (resolved_clock_pin != 0 && resolved_clock_pin != 16 && resolved_clock_pin != 17) {
        FAIL(INVALID_ARGUMENT);
      }
    } else if (resolved_clock_mode == CLOCK_MODE_IN) {
      // The ESP32 can only receive an external clock on GPIO 0.
      if (resolved_clock_pin != 0) {
        FAIL(INVALID_ARGUMENT);
      }
    } else {
      FAIL(INVALID_ARGUMENT);
    }
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  // Decode the pins and reserve them from the shared pool. The reserver
  // releases them again if we leave without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  int phy_reset = reserver.decode_and_take(phy_reset_num, &reserve_ok);
  int mdc = reserver.decode_and_take(mdc_num, &reserve_ok);
  int mdio = reserver.decode_and_take(mdio_num, &reserve_ok);
  if (mac_chip == MAC_CHIP_ESP32) {
    reserver.decode_and_take(resolved_clock_pin, &reserve_ok);
  }
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  int id = ethernet_pool.any();
  if (id == kInvalidEthernet) FAIL(ALREADY_IN_USE);

  esp_netif_config_t cfg = ESP_NETIF_DEFAULT_ETH();
  esp_netif_t* netif = esp_netif_new(&cfg);
  if (!netif) {
    ethernet_pool.put(id);
    FAIL(MALLOC_FAILED);
  }

  // Init MAC and PHY configs to default.
  eth_mac_config_t mac_config = ETH_MAC_DEFAULT_CONFIG();
  eth_phy_config_t phy_config = ETH_PHY_DEFAULT_CONFIG();

  phy_config.phy_addr = phy_addr;
  phy_config.reset_gpio_num = phy_reset;
  phy_config.autonego_timeout_ms = kNegotiationTimeoutMs;

  esp_eth_mac_t* mac = null;
  if (mac_chip == MAC_CHIP_ESP32) {
#ifdef CONFIG_ETH_USE_ESP32_EMAC
    eth_esp32_emac_config_t emac_config = ETH_ESP32_EMAC_DEFAULT_CONFIG();
    emac_config.smi_gpio.mdc_num = mdc;
    emac_config.smi_gpio.mdio_num = mdio;
    emac_config.clock_config.rmii.clock_mode =
        (resolved_clock_mode == CLOCK_MODE_OUT) ? EMAC_CLK_OUT : EMAC_CLK_EXT_IN;
    emac_config.clock_config.rmii.clock_gpio = resolved_clock_pin;
    mac = esp_eth_mac_new_esp32(&emac_config, &mac_config);
#endif
  } else if (mac_chip == MAC_CHIP_OPENETH) {
#ifdef CONFIG_ETH_USE_OPENETH
    // Openeth is the network driver that is used with QEMU.
    mac = esp_eth_mac_new_openeth(&mac_config);
#endif
  } else {
    ethernet_pool.put(id);
    esp_netif_destroy(netif);
    FAIL(INVALID_ARGUMENT);
  }

  if (!mac) {
    ethernet_pool.put(id);
    esp_netif_destroy(netif);
    return Primitive::os_error(ESP_FAIL, process);
  }
  esp_eth_phy_t* phy = null;
  switch (phy_chip) {
    case PHY_CHIP_IP101:
      phy = esp_eth_phy_new_ip101(&phy_config);
      break;
    case PHY_CHIP_LAN8720:
      phy = esp_eth_phy_new_lan87xx(&phy_config);
      break;
    case PHY_CHIP_DP83848: {
      phy = esp_eth_phy_new_dp83848(&phy_config);
    }
  }
  if (!phy) {
    ethernet_pool.put(id);
    esp_netif_destroy(netif);
    mac->del(mac);
    return Primitive::os_error(ESP_ERR_INVALID_ARG, process);
  }

  esp_eth_config_t config = ETH_DEFAULT_CONFIG(mac, phy);
  config.check_link_period_ms = kCheckLinkPeriodMs;
  esp_eth_handle_t eth_handle = NULL;
  esp_err_t err = esp_eth_driver_install(&config, &eth_handle);
  if (err != ESP_OK) {
    ethernet_pool.put(id);
    esp_netif_destroy(netif);
    phy->del(phy);
    mac->del(mac);
    return Primitive::os_error(err, process);
  }

  esp_eth_netif_glue_handle_t netif_glue = esp_eth_new_netif_glue(eth_handle);
  if (!netif_glue) {
    uninstall_driver(id, mac, phy, netif, eth_handle, netif_glue);
    FAIL(MALLOC_FAILED);
  }
  // Attach Ethernet driver to TCP/IP stack.
  err = esp_netif_attach(netif, netif_glue);
  if (err != ESP_OK) {
    uninstall_driver(id, mac, phy, netif, eth_handle, netif_glue);
    return Primitive::os_error(err, process);
  }

  EthernetResourceGroup* resource_group = _new EthernetResourceGroup(
    process, SystemEventSource::instance(), id, mac, phy, netif, eth_handle, netif_glue);
  if (!resource_group) {
    uninstall_driver(id, mac, phy, netif, eth_handle, netif_glue);
    FAIL(MALLOC_FAILED);
  }

  resource_group->owned_pins().adopt(reserver);
  reserver.keep();

  proxy->set_external_address(resource_group);
  return proxy;
#endif
}


PRIMITIVE(init_spi) {
  ARGS(int, mac_chip, SpiResourceGroup, spi, int, frequency, int, cs, int, int_num)
#ifndef CONFIG_ETH_USE_SPI_ETHERNET
  FAIL(UNIMPLEMENTED);
#else

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  // Decode the pins and reserve them from the shared pool. The reserver
  // releases them again if we leave without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  int cs_num = reserver.decode_and_take(cs, &reserve_ok);
  int interrupt_num = reserver.decode_and_take(int_num, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  int id = ethernet_pool.any();
  if (id == kInvalidEthernet) FAIL(ALREADY_IN_USE);

  esp_netif_config_t cfg = ESP_NETIF_DEFAULT_ETH();
  esp_netif_t* netif = esp_netif_new(&cfg);
  if (!netif) {
    ethernet_pool.put(id);
    FAIL(MALLOC_FAILED);
  }

  spi_host_device_t spi_host = spi->host_device();
  spi_device_interface_config_t spi_config = {
    .command_bits     = 0,
    .address_bits     = 0,
    .dummy_bits       = 0,
    .mode             = 0,
    .clock_source     = SPI_CLK_SRC_DEFAULT,
    .duty_cycle_pos   = 0,
    .cs_ena_pretrans  = 0,
    .cs_ena_posttrans = 0,
    .clock_speed_hz   = frequency,
    .input_delay_ns   = 0,
    .sample_point     = SPI_SAMPLING_POINT_PHASE_0,
    .spics_io_num     = cs_num,
    .flags            = 0,
    .queue_size       = 1,
    .pre_cb           = null,
    .post_cb          = null,
  };

  // Init MAC and PHY configs to default.
  eth_mac_config_t mac_config = ETH_MAC_DEFAULT_CONFIG();
  eth_phy_config_t phy_config = ETH_PHY_DEFAULT_CONFIG();
  phy_config.reset_gpio_num = -1;

  esp_eth_mac_t* mac = null;
  esp_eth_phy_t* phy = null;
  switch (mac_chip) {
    case MAC_CHIP_W5500: {
      eth_w5500_config_t w5500_config = ETH_W5500_DEFAULT_CONFIG(spi_host, &spi_config);
      w5500_config.base.int_gpio_num = interrupt_num;
      mac = esp_eth_mac_new_w5500(&w5500_config, &mac_config);
      phy = esp_eth_phy_new_w5500(&phy_config);
      break;
    }
  }
  if (!phy || !mac) {
    ethernet_pool.put(id);
    esp_netif_destroy(netif);
    if (phy) phy->del(phy);
    if (mac) mac->del(mac);
    return Primitive::os_error(ESP_ERR_INVALID_ARG, process);
  }

  esp_eth_config_t config = ETH_DEFAULT_CONFIG(mac, phy);
  config.check_link_period_ms = kCheckLinkPeriodMs;
  esp_eth_handle_t eth_handle = NULL;
  esp_err_t err = esp_eth_driver_install(&config, &eth_handle);
  if (err != ESP_OK) {
    ethernet_pool.put(id);
    esp_netif_destroy(netif);
    phy->del(phy);
    mac->del(mac);
    return Primitive::os_error(err, process);
  }

  uint8 mac_addr[6];
  err = esp_read_mac(mac_addr, ESP_MAC_ETH);
  if (err == ESP_OK) err = esp_eth_ioctl(eth_handle, ETH_CMD_S_MAC_ADDR, mac_addr);
  if (err != ESP_OK) {
    uninstall_driver(id, mac, phy, netif, eth_handle, null);
    return Primitive::os_error(err, process);
  }

  esp_eth_netif_glue_handle_t netif_glue = esp_eth_new_netif_glue(eth_handle);
  if (!netif_glue) {
    uninstall_driver(id, mac, phy, netif, eth_handle, netif_glue);
    FAIL(MALLOC_FAILED);
  }
  // Attach Ethernet driver to TCP/IP stack.
  err = esp_netif_attach(netif, netif_glue);
  if (err != ESP_OK) {
    uninstall_driver(id, mac, phy, netif, eth_handle, netif_glue);
    return Primitive::os_error(err, process);
  }

  EthernetResourceGroup* resource_group = _new EthernetResourceGroup(
      process, SystemEventSource::instance(), id, mac, phy, netif, eth_handle, netif_glue);
  if (!resource_group) {
    uninstall_driver(id, mac, phy, netif, eth_handle, netif_glue);
    FAIL(MALLOC_FAILED);
  }

  resource_group->owned_pins().adopt(reserver);
  reserver.keep();

  proxy->set_external_address(resource_group);
  return proxy;
#endif
}

PRIMITIVE(close) {
  ARGS(EthernetResourceGroup, group);
  group->tear_down();
  group_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(connect) {
  ARGS(EthernetResourceGroup, group);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  EthernetEvents* ethernet = _new EthernetEvents(group);
  if (ethernet == null) FAIL(MALLOC_FAILED);

  group->register_resource(ethernet);
  esp_err_t err = group->connect();
  if (err != ESP_OK) {
    group->unregister_resource(ethernet);
    return Primitive::os_error(err, process);
  }

  proxy->set_external_address(ethernet);
  return proxy;
}

PRIMITIVE(setup_ip) {
  ARGS(EthernetResourceGroup, group);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  EthernetIpEvents* ip_events = _new EthernetIpEvents(group);
  if (ip_events == null) FAIL(MALLOC_FAILED);

  group->register_resource(ip_events);

  proxy->set_external_address(ip_events);
  return proxy;
}


PRIMITIVE(disconnect) {
  ARGS(EthernetResourceGroup, group, EthernetEvents, ethernet);

  group->unregister_resource(ethernet);
  ethernet_proxy->clear_external_address();

  return process->null_object();
}

PRIMITIVE(get_ip) {
  ARGS(EthernetResourceGroup, group, int, index);
  if (index < 0 || index >= EthernetResourceGroup::NUMBER_OF_ADDRESSES) FAIL(INVALID_ARGUMENT);

  uint32 address;
  {
    Locker locker(group->event_source()->mutex());
    address = group->ip_address(index);
  }
  if (address == 0) return process->null_object();

  ByteArray* result = process->object_heap()->allocate_internal_byte_array(4);
  if (!result) FAIL(ALLOCATION_FAILED);
  ByteArray::Bytes bytes(result);
  Utils::write_unaligned_uint32_le(bytes.address(), address);
  return result;
}

PRIMITIVE(set_hostname) {
  ARGS(EthernetResourceGroup, group, cstring, hostname);

  if (strlen(hostname) > 32) FAIL(INVALID_ARGUMENT);

  esp_err_t err = group->set_hostname(hostname);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  return process->null_object();
}

} // namespace toit

#endif // defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_ETHERNET) && (defined(CONFIG_ETH_USE_SPI_ETHERNET) || defined(CONFIG_ETH_USE_ESP32_EMAC) || defined(CONFIG_ETH_USE_OPENETH))
