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

#include <unistd.h>

#include "driver/gpio.h"
#include "driver/uart.h"
#include "hal/uart_periph.h"
#include "esp_log.h"
#include "esp_rom_gpio.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"

#include "../objects_inline.h"
#include "../resource_pool.h"
#include "../event_sources/system_esp32.h"
#include "../event_sources/ev_queue_esp32.h"
#include "../utils.h"

#include "gpio_esp32.h"
#include "uart_console_esp32.h"

#ifndef FORCE_INLINE
#error "FORCE_INLINE not defined"
#endif
#define UART_ISR_INLINE FORCE_INLINE

// Valid UART port numbers.
#define UART_NUM_0             (static_cast<uart_port_t>(0)) /*!< UART port 0 */
#define UART_NUM_1             (static_cast<uart_port_t>(1)) /*!< UART port 1 */
#if SOC_UART_HP_NUM > 2
#define UART_NUM_2             (static_cast<uart_port_t>(2)) /*!< UART port 2 */
#endif
#if SOC_UART_HP_NUM > 3
#define UART_NUM_3             (static_cast<uart_port_t>(3)) /*!< UART port 3 */
#endif
#if SOC_UART_HP_NUM > 4
#define UART_NUM_4             (static_cast<uart_port_t>(4)) /*!< UART port 4 */
#endif
#if SOC_UART_HP_NUM > 5
#error "SOC_UART_HP_NUM > 5"
#endif
#define UART_NUM_MAX           (SOC_UART_HP_NUM) /*!< UART port max */

namespace toit {

static_assert(SOC_UART_HP_NUM * UART_QUEUE_SIZE <= UART_EVENT_QUEUE_SIZE,
              "Increase UART_EVENT_QUEUE_SIZE");

class UartResource;

const uart_port_t kInvalidUartPort = static_cast<uart_port_t>(-1);

const int kReadState = 1 << 0;
const int kErrorState = 1 << 1;
const int kWriteState = 1 << 2;
const int kBreakState = 1 << 3;

const int kHighSpeedBaudRate = 460800;
const uint8 kHighSpeedRxFullThreshold = 35;
const uint8 kLowSpeedRxFullThreshold = 105;

static ResourcePool<uart_port_t, kInvalidUartPort> uart_ports(
#ifndef CONFIG_ESP_CONSOLE_UART
    UART_NUM_0,
    UART_NUM_1
#elif (CONFIG_ESP_CONSOLE_UART_NUM != 0)
    UART_NUM_0
#else
    UART_NUM_1
#endif
#if SOC_UART_HP_NUM > 2
  , UART_NUM_2
#endif
#if SOC_UART_HP_NUM > 3
  , UART_NUM_3
#endif
#if SOC_UART_HP_NUM > 4
  , UART_NUM_4
#endif
);

#ifdef CONFIG_ESP_CONSOLE_UART
// The console UART is excluded from `uart_ports` above. It can only be
// opened through the dedicated console primitive.
static ResourcePool<uart_port_t, kInvalidUartPort> console_uart_port(
    static_cast<uart_port_t>(CONFIG_ESP_CONSOLE_UART_NUM)
);
#endif

class UartResourceGroup;

class UartResource : public EventQueueResource {
public:
  TAG(UartResource);

  UartResource(ResourceGroup* group, uart_port_t port, int tx_buffer_size, QueueHandle_t queue)
      : EventQueueResource(group, queue)
      , port_(port)
      , tx_buffer_size_(tx_buffer_size) {}

  UartResource(ResourceGroup* group, uart_port_t port, int tx_buffer_size, QueueHandle_t queue, bool is_console)
      : EventQueueResource(group, queue)
      , port_(port)
      , tx_buffer_size_(tx_buffer_size)
      , is_console_(is_console) {}

  ~UartResource() override;

  uart_port_t port() const { return port_; }

  int errors() const { return errors_; }

  int tx_buffer_size() const { return tx_buffer_size_; }

  bool is_console() const { return is_console_; }

  // GPIO pins reserved by this port (tx/rx/rts/cts).
  GpioPins& owned_pins() { return owned_pins_; }

 bool receive_event(word* data) override;

#ifdef CONFIG_TOIT_REPORT_UART_DATA_LOSS
  bool has_dropped_data() const { return dropped_data_; }
  bool has_reported_dropped_data() const { return has_reported_dropped_data_; }
  void set_has_reported_dropped_data() { has_reported_dropped_data_ = true; }
#endif

 private:
  const uart_port_t port_;
  const int tx_buffer_size_;
  const bool is_console_ = false;
  int64 errors_ = 0;
  GpioPins owned_pins_;

  #ifdef CONFIG_TOIT_REPORT_UART_DATA_LOSS
  bool dropped_data_ = false;
  bool has_reported_dropped_data_ = false;

  void signal_dropped_data() { dropped_data_ = true; }
#else
  void signal_dropped_data() {}
#endif

  // TODO(florian): do we need a lock.
  // Errors is a 64-bit number. Could the 'errors' function read only part of it.?
  // I don't think we need to worry about incrementing itself, as that happens only
  // in the 'on_event' method, which should run "single-threaded".
  void increment_errors() { errors_++; }

  friend class UartResourceGroup;
};

class UartResourceGroup : public ResourceGroup {
 public:
  TAG(UartResourceGroup);
  UartResourceGroup(Process* process, EventSource* event_source)
      : ResourceGroup(process, event_source){}

  uint32 on_event(Resource* r, word data, uint32 state) override;
};

UartResource::~UartResource() {
#ifdef CONFIG_ESP_CONSOLE_UART
  if (is_console_) {
    console_uart_release();
  } else
#endif
  {
    esp_err_t err = uart_driver_delete(port_);
    if (err != ESP_OK) {
      esp_rom_printf("[uart] error: failed to delete UART driver\n");
      ESP_ERROR_CHECK(err);
    }
  }
  // Release any GPIO pins this port reserved.
  owned_pins_.release();
  // Only return the port now that its driver is gone. Otherwise another process
  // could take the port and fail to install its driver, or lose it again.
#ifdef CONFIG_ESP_CONSOLE_UART
  if (is_console_) {
    console_uart_port.put(port_);
    return;
  }
#endif
  uart_ports.put(port_);
}

bool UartResource::receive_event(word* data) {
  uart_event_t event;
  bool result = xQueueReceive(queue(), &event, 0);
  *data = event.type;
  return result;
}

uint32 UartResourceGroup::on_event(Resource* r, word data, uint32 state) {
  switch (data) {
    case UART_DATA:
      state |= kReadState;
      break;

    case UART_TX_DONE:
      state |= kWriteState;
      break;

    case UART_BREAK:
      state |= kBreakState;
      break;

    case UART_BUFFER_FULL:
    case UART_FIFO_OVF:
      reinterpret_cast<UartResource*>(r)->signal_dropped_data();
      [[fallthrough]];

    case UART_PARITY_ERR:
      state |= kErrorState;
      reinterpret_cast<UartResource*>(r)->increment_errors();
      break;

    case UART_DATA_BREAK:
      // UART TX data and break event.
      // Only used by the driver to signal the interrupt that it has data that
      // should be terminated with a break.
      esp_rom_printf("[uart] error: received unexpected UART_DATA_BREAK event\n");
      break;

    case UART_PATTERN_DET:
      // We haven't given access to pattern detection.
      esp_rom_printf("[uart] error: received unexpected UART_PATTERN_DET event\n");
      break;
#if SOC_UART_SUPPORT_WAKEUP_INT
    case UART_WAKEUP:
      esp_rom_printf("[uart] error: received unexpected UART_WAKEUP event\n");
      break;
#endif

    case UART_TX_ENTRY_RETIRED:
      state |= kWriteState;
      break;

    case UART_EVENT_MAX:
      UNREACHABLE();
  }

  return state;
}

MODULE_IMPLEMENTATION(uart, MODULE_UART)

// Calls `uart_driver_install`, but reports a lack of memory as such.
// The driver returns `ESP_FAIL` for failed allocations and for invalid arguments. Our
// arguments are always valid.
static esp_err_t install_driver(uart_port_t port,
                                int rx_buffer_size,
                                int tx_buffer_size,
                                int queue_size,
                                QueueHandle_t* queue,
                                int interrupt_flags) {
  esp_err_t err = uart_driver_install(port,
                                      rx_buffer_size,
                                      tx_buffer_size,
                                      queue_size,
                                      queue,
                                      interrupt_flags);
  return err == ESP_FAIL ? ESP_ERR_NO_MEM : err;
}

#ifdef CONFIG_ESP_CONSOLE_UART
static int console_uart_users = 0;
static QueueHandle_t console_uart_queue = null;

esp_err_t console_uart_acquire(int rx_buffer_size, int tx_buffer_size, QueueHandle_t* queue) {
  Locker locker(OS::global_mutex());
  if (console_uart_users > 0) {
    // Buffer sizes only affect the first driver installation. Stdin requests
    // the largest sizes exposed by Port.console. If Port.console installs its
    // smaller default receive buffer first, stdin still works and makes no
    // public buffer-size guarantee.
    console_uart_users++;
    *queue = console_uart_queue;
    return ESP_OK;
  }

  struct {
    uart_port_t port;
    int rx_buffer_size;
    int tx_buffer_size;
    esp_err_t result;
  } args = {
    .port = static_cast<uart_port_t>(CONFIG_ESP_CONSOLE_UART_NUM),
    .rx_buffer_size = rx_buffer_size,
    .tx_buffer_size = tx_buffer_size,
    .result = ESP_FAIL,
  };
  SystemEventSource::instance()->run([&args]() -> void {
    args.result = install_driver(args.port,
                                 args.rx_buffer_size,
                                 args.tx_buffer_size,
                                 UART_QUEUE_SIZE,
                                 &console_uart_queue,
                                 ESP_INTR_FLAG_SHARED | ESP_INTR_FLAG_LEVEL2 | ESP_INTR_FLAG_LEVEL1);
  });
  if (args.result != ESP_OK) return args.result;

  esp_err_t err = uart_flush_input(args.port);
  if (err != ESP_OK) {
    SystemEventSource::instance()->run([&args]() -> void {
      uart_driver_delete(args.port);
    });
    console_uart_queue = null;
    return err;
  }

  console_uart_users = 1;
  *queue = console_uart_queue;
  return ESP_OK;
}

void console_uart_release() {
  Locker locker(OS::global_mutex());
  ASSERT(console_uart_users > 0);
  if (--console_uart_users != 0) return;

  uart_port_t port = static_cast<uart_port_t>(CONFIG_ESP_CONSOLE_UART_NUM);
  esp_err_t err = ESP_FAIL;
  SystemEventSource::instance()->run([&]() -> void {
    err = uart_driver_delete(port);
  });
  console_uart_queue = null;
  if (err != ESP_OK) {
    esp_rom_printf("[uart] error: failed to delete console UART driver\n");
    ESP_ERROR_CHECK(err);
  }
}
#endif

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  UartResourceGroup* uart_group = _new UartResourceGroup(process, EventQueueEventSource::instance());
  if (!uart_group) FAIL(MALLOC_FAILED);

  proxy->set_external_address(uart_group);
  return proxy;
}

static uart_port_t determine_preferred_port(int tx, int rx, int rts, int cts) {
  for (int uart = UART_NUM_0; uart < SOC_UART_HP_NUM; uart++) {
    if ((tx == -1 || tx == uart_periph_signal[uart].pins[SOC_UART_PERIPH_SIGNAL_TX].default_gpio) &&
        (rx == -1 || rx == uart_periph_signal[uart].pins[SOC_UART_PERIPH_SIGNAL_RX].default_gpio) &&
        (rts == -1 || rts == uart_periph_signal[uart].pins[SOC_UART_PERIPH_SIGNAL_RTS].default_gpio) &&
        (cts == -1 || cts == uart_periph_signal[uart].pins[SOC_UART_PERIPH_SIGNAL_CTS].default_gpio)) {
      return static_cast<uart_port_t>(uart);
    }
  }
  return kInvalidUartPort;
}

static inline uart_parity_t int_to_uart_parity(int parity) {
  switch (parity) {
    case 1: return UART_PARITY_DISABLE;
    case 2: return UART_PARITY_EVEN;
    case 3: return UART_PARITY_ODD;
    default: UNREACHABLE(); return UART_PARITY_DISABLE;
  }
}
static uart_word_length_t data_bits_to_uart_word_length(int data_bits) {
  switch (data_bits) {
    case 5: return UART_DATA_5_BITS;
    case 6: return UART_DATA_6_BITS;
    case 7: return UART_DATA_7_BITS;
    case 8: return UART_DATA_8_BITS;
    default: UNREACHABLE();
  }
}

static uart_stop_bits_t int_to_uart_stop_bits(int stop_bits) {
  switch (stop_bits) {
    case 1: return UART_STOP_BITS_1;
    case 2: return UART_STOP_BITS_1_5;
    case 3: return UART_STOP_BITS_2;
    default: UNREACHABLE();
  }
}

static uart_mode_t int_to_uart_mode(int mode) {
  switch (mode) {
    case 0: return UART_MODE_UART;
    case 1: return UART_MODE_RS485_HALF_DUPLEX;
    case 2: return UART_MODE_IRDA;
    default: UNREACHABLE();
  }
}

namespace {  // Anonymous.
struct DriverArgs {
  uart_port_t port;
  uint16_t rx_buffer_size;
  uint16_t tx_buffer_size;
  int interrupt_flags;
  QueueHandle_t* queue;
  size_t queue_size;
};
}  // Anonymous namespace.

PRIMITIVE(create) {
  ARGS(UartResourceGroup, group, int, tx, int, rx, int, rts, int, cts,
       int, baud_rate, int, data_bits, int, stop_bits, int, parity,
       int, options, int, mode)

  // Keep the encoded pin values for reservation, then switch tx/rx/rts/cts to
  // the decoded GPIO numbers so the validation and the rest of the primitive can
  // use them directly. Pins to reserve (>= 0) are handled below, after validation.
  int tx_encoded = tx, rx_encoded = rx, rts_encoded = rts, cts_encoded = cts;
  bool decode_owned;
  tx = gpio_decode_pin(tx, &decode_owned);
  rx = gpio_decode_pin(rx, &decode_owned);
  rts = gpio_decode_pin(rts, &decode_owned);
  cts = gpio_decode_pin(cts, &decode_owned);

  if (data_bits < 5 || data_bits > 8) FAIL(INVALID_ARGUMENT);
  if (stop_bits < 1 || stop_bits > 3) FAIL(INVALID_ARGUMENT);
  if (parity < 1 || parity > 3) FAIL(INVALID_ARGUMENT);
  if (options < 0 || options > 31) FAIL(INVALID_ARGUMENT);
  if (mode < UART_MODE_UART || mode > UART_MODE_IRDA) FAIL(INVALID_ARGUMENT);
  if (mode == UART_MODE_RS485_HALF_DUPLEX && (rts == -1 || cts != -1)) FAIL(INVALID_ARGUMENT);
  if (baud_rate < 0 || baud_rate > SOC_UART_BITRATE_MAX) FAIL(INVALID_ARGUMENT);
  if (tx >= 0 && !GPIO_IS_VALID_OUTPUT_GPIO(tx)) FAIL(INVALID_ARGUMENT);
  if (rx >= 0 && !GPIO_IS_VALID_GPIO(rx)) FAIL(INVALID_ARGUMENT);
  if (tx == rx && tx != -1) {
    // It's theoretically possible to share pins for TX and RX, but that could
    // damage the hardware, if the pins aren't configured for open-drain and pull-up.
    // For now we just disallow it.
    FAIL(INVALID_ARGUMENT);
  }
  if (rts >= 0 && !GPIO_IS_VALID_OUTPUT_GPIO(rts)) FAIL(INVALID_ARGUMENT);
  if (cts >= 0 && !GPIO_IS_VALID_GPIO(cts)) FAIL(INVALID_ARGUMENT);

  // Reserve the pins from the shared pool. The reserver releases them
  // again if we leave the primitive without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  reserver.decode_and_take(tx_encoded, &reserve_ok);
  reserver.decode_and_take(rx_encoded, &reserve_ok);
  reserver.decode_and_take(rts_encoded, &reserve_ok);
  reserver.decode_and_take(cts_encoded, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  uint8 full_interrupt_threshold;
  uint16 rx_buffer_size, tx_buffer_size;
  int interrupt_flags = ESP_INTR_FLAG_SHARED;
#ifdef CONFIG_IDF_TARGET_ESP32C3
  // Level 3 interrupts hang the C3 for some reason.
  static const int HI  = ESP_INTR_FLAG_LEVEL2;
  static const int MED = ESP_INTR_FLAG_LEVEL2;
  static const int LO  = ESP_INTR_FLAG_LEVEL2 | ESP_INTR_FLAG_LEVEL1;
#else
  static const int HI  = ESP_INTR_FLAG_LEVEL3;
  static const int MED = ESP_INTR_FLAG_LEVEL3 | ESP_INTR_FLAG_LEVEL2;
  static const int LO  = ESP_INTR_FLAG_LEVEL3 | ESP_INTR_FLAG_LEVEL2 | ESP_INTR_FLAG_LEVEL1;
#endif
  if ((options & 8) != 0) {
    // High speed setting.
    interrupt_flags |= HI;
    full_interrupt_threshold = kHighSpeedRxFullThreshold;
    tx_buffer_size = 2048;
    rx_buffer_size = 2048;
  } else if ((options & 4) != 0) {
    // Medium speed setting.
    interrupt_flags |= MED;
    full_interrupt_threshold = 92;
    tx_buffer_size = 512;
    rx_buffer_size = 1536;
  } else {
    // Low speed setting.
    interrupt_flags |= LO;
    full_interrupt_threshold = kLowSpeedRxFullThreshold;
    tx_buffer_size = 256;
    rx_buffer_size = 768;
  }
  if ((options & 16) != 0) {
    tx_buffer_size *= 2;
    rx_buffer_size *= 2;
  }

  // Whether the resource object has been created and is thus responsible
  // for returning resources.
  bool handed_to_resource = false;

  uart_port_t port = determine_preferred_port(tx, rx, rts, cts);
  port = uart_ports.preferred(port);
  if (port == kInvalidUartPort) FAIL(ALREADY_IN_USE);
  Defer return_port { [&] { if (!handed_to_resource) uart_ports.put(port); } };

  if (tx == -1) {
    tx_buffer_size = 0;
  }
  if (rx == -1) {
    // The driver still wants the rx-buffer size to be > the HW FIFO size.
    rx_buffer_size = UART_HW_FIFO_LEN(port) + 1;
  }

  esp_err_t err;
  QueueHandle_t queue;
  DriverArgs args = {
    .port = port,
    .rx_buffer_size = rx_buffer_size,
    .tx_buffer_size = tx_buffer_size,
    .interrupt_flags = interrupt_flags,
    .queue = &queue,
    .queue_size = UART_QUEUE_SIZE,
  };
  // Install the ISR on the SystemEventSource's main thread that runs on core 0,
  // to allocate the interrupts on core 0.
  SystemEventSource::instance()->run([&]() -> void {
    err = install_driver(args.port,
                         args.rx_buffer_size,
                         args.tx_buffer_size,
                         args.queue_size,
                         args.queue,
                         args.interrupt_flags);
  });
  if (err != ESP_OK) return Primitive::os_error(err, process);
  Defer uninstall_driver { [&] { if (!handed_to_resource) uart_driver_delete(port); } };

  err = uart_set_rx_full_threshold(port, full_interrupt_threshold);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  err = uart_set_mode(port, int_to_uart_mode(mode));
  if (err != ESP_OK) return Primitive::os_error(err, process);

  uart_hw_flowcontrol_t hw_flowcontrol = UART_HW_FLOWCTRL_DISABLE;
  if (mode != UART_MODE_RS485_HALF_DUPLEX && (rts != -1 || cts != -1)) {
    if (rts != -1 && cts != -1) {
      hw_flowcontrol = UART_HW_FLOWCTRL_CTS_RTS;
    } else if (rts != -1) {
      hw_flowcontrol = UART_HW_FLOWCTRL_RTS;
    } else {
      ASSERT(cts != -1);
      hw_flowcontrol = UART_HW_FLOWCTRL_CTS;
    }
  }
  uart_config_t uart_config = {
    .baud_rate = baud_rate,
    .data_bits = data_bits_to_uart_word_length(data_bits),
    .parity = int_to_uart_parity(parity),
    .stop_bits = int_to_uart_stop_bits(stop_bits),
    .flow_ctrl = hw_flowcontrol,
    // Unused if flow_ctrl is disabled, but 122 seems to be a common default, otherwise.
    .rx_flow_ctrl_thresh = 122,
    .rx_glitch_filt_thresh = 0,
    .source_clk = UART_SCLK_DEFAULT,
    .flags = {
      .allow_pd = 0,
      .backup_before_sleep = 0,
    },
  };

  err = uart_param_config(port, &uart_config);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  // Make sure the RX line idles high *before* it is connected to the UART. The
  // driver has already been installed (the receiver is running), and `uart_set_pin`
  // no longer enables an RX pull-up, so connecting a floating-low RX pin makes the
  // receiver see a start bit; once the pull-up below raises the line the receiver
  // decodes a spurious 0xFF byte (which arrives after the flush below). Enabling the
  // pull-up first keeps the hand-off glitch-free.
  if (rx != -1) {
    gpio_set_pull_mode(static_cast<gpio_num_t>(rx), GPIO_PULLUP_ONLY);
  }

  err = uart_set_pin(port, tx, rx, rts, cts);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  uint32_t inverse_mask = 0;
  if ((options & 1) != 0) inverse_mask |= UART_SIGNAL_TXD_INV;
  if ((options & 2) != 0) inverse_mask |= UART_SIGNAL_RXD_INV;
  err = uart_set_line_inverse(port, inverse_mask);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  // Newer ESP-IDF's `uart_set_pin` no longer enables an internal pull-up on the
  // RX pin (older versions did `GPIO_PULLUP_ONLY`). Without it the RX line
  // floats while the peer isn't driving and dips below the logic threshold,
  // which the receiver reads as a spurious 0x00 start bit, corrupting the first
  // byte of every transfer. Keep the idle line high by restoring the pull-up.
  if (rx != -1) {
    gpio_set_pull_mode(static_cast<gpio_num_t>(rx), GPIO_PULLUP_ONLY);
  }

  // Clear the input buffer. Just in case older data was buffered.
  err = uart_flush_input(port);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  auto resource = _new UartResource(group, port, tx_buffer_size, queue);
  if (!resource) FAIL(MALLOC_FAILED);
  handed_to_resource = true;

  // The reservation now belongs to the resource and is released on close.
  resource->owned_pins().adopt(reserver);
  reserver.keep();

  group->register_resource(resource);
  proxy->set_external_address(resource);
  return proxy;
}

PRIMITIVE(create_path) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(create_console) {
#ifndef CONFIG_ESP_CONSOLE_UART
  FAIL(UNSUPPORTED);
#else
  ARGS(UartResourceGroup, group, int, rx_buffer_size, int, tx_buffer_size)

  uart_port_t port = static_cast<uart_port_t>(CONFIG_ESP_CONSOLE_UART_NUM);

  // The driver requires the RX buffer to be bigger than the hardware FIFO.
  if (rx_buffer_size <= UART_HW_FIFO_LEN(port) || rx_buffer_size > 32 * 1024) FAIL(INVALID_ARGUMENT);
  if (tx_buffer_size < 0 || tx_buffer_size > 32 * 1024) FAIL(INVALID_ARGUMENT);

  if (!console_uart_port.take(port)) FAIL(ALREADY_IN_USE);
  // Whether the resource object has been created and is thus responsible
  // for returning resources.
  bool handed_to_resource = false;
  Defer return_port { [&] { if (!handed_to_resource) console_uart_port.put(port); } };

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  // The console UART keeps the configuration (baud rate, pins, ...) it was
  // given during boot; only the driver is installed, which makes RX
  // interrupt driven. System output (logging, `print`) keeps going through
  // whichever UART VFS mode is active.

  esp_err_t err;
  QueueHandle_t queue;
  err = console_uart_acquire(rx_buffer_size, tx_buffer_size, &queue);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  Defer uninstall_driver { [&] { if (!handed_to_resource) console_uart_release(); } };

  // Discard anything that was received before the port was opened.
  err = uart_flush_input(port);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  auto resource = _new UartResource(group, port, tx_buffer_size, queue, true);
  if (!resource) FAIL(MALLOC_FAILED);
  handed_to_resource = true;

  group->register_resource(resource);
  proxy->set_external_address(resource);
  return proxy;
#endif
}

PRIMITIVE(close) {
  ARGS(UartResourceGroup, uart, UartResource, res)
  uart->unregister_resource(res);
  res_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(get_baud_rate) {
  ARGS(UartResource, uart)
  uint32_t result;
  esp_err_t err = uart_get_baudrate(uart->port(), &result);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return Primitive::integer(result, process);
}

PRIMITIVE(set_baud_rate) {
  ARGS(UartResource, uart, uint32, baud_rate)
#ifdef CONFIG_ESP_CONSOLE_UART
  if (uart->port() == CONFIG_ESP_CONSOLE_UART_NUM) {
    // The console has no speed option. Leave enough room in the hardware FIFO
    // for interrupt latency when flash operations temporarily stall the CPU.
    uint8 threshold = baud_rate >= kHighSpeedBaudRate
        ? kHighSpeedRxFullThreshold
        : kLowSpeedRxFullThreshold;
    esp_err_t err = uart_set_rx_full_threshold(uart->port(), threshold);
    if (err != ESP_OK) return Primitive::os_error(err, process);
  }
#endif
  esp_err_t err = uart_set_baudrate(uart->port(), baud_rate);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return process->null_object();
}

PRIMITIVE(write) {
  ARGS(UartResource, uart, Blob, data, int, from, int, to, int, break_length)

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  if (break_length < 0 || break_length >= 256) FAIL(OUT_OF_RANGE);
  // Without a tx pin there is no buffer. The caller would wait forever for room.
  if (uart->tx_buffer_size() == 0) FAIL(UNSUPPORTED);

  size_t to_write = to - from;
  size_t MAX_CHUNK_SIZE = uart->tx_buffer_size() / 4;
  size_t written = 0;

  while (to_write > written) {
    size_t available;
    esp_err_t err = uart_get_tx_buffer_free_size(uart->port(), &available);
    if (err != ESP_OK) return Primitive::os_error(err, process);

    size_t chunk_size = to_write - written;
    // We write at most MAX_CHUNK_SIZE entries. Whenever an entry is retired, we
    // get an event, which means that we can continue filling up the buffers.
    // If we wrote everything in one go, we wouldn't be able to keep the buffers
    // filled.
    if (chunk_size > MAX_CHUNK_SIZE) chunk_size = MAX_CHUNK_SIZE;
    if (chunk_size > available) chunk_size = available;
    if (chunk_size == 0) break;

    const char* src = reinterpret_cast<const char*>(data.address() + from + written);
    bool is_last_chunk = (to_write == written + chunk_size);
    if (break_length == 0 || !is_last_chunk) {
      err = uart_write_bytes(uart->port(), src, chunk_size);
    } else {
      err = uart_write_bytes_with_break(uart->port(), src, chunk_size, break_length);
    }
    if (err < 0) return Primitive::os_error(err, process);
    written += chunk_size;
  }
  return Smi::from(written);
}

PRIMITIVE(wait_tx) {
  ARGS(UartResource, uart)

  esp_err_t err = uart_wait_tx_done(uart->port(), 0);
  if (err == ESP_ERR_TIMEOUT) return BOOL(false);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return BOOL(true);
}

PRIMITIVE(read) {
  ARGS(UartResource, uart)

#ifdef CONFIG_TOIT_REPORT_UART_DATA_LOSS
  if (uart->has_dropped_data() && !uart->has_reported_dropped_data()) {
    uart->set_has_reported_dropped_data();
    ESP_LOGE("uart", "dropped data; no further warnings will be issued");
  }
#endif

  auto port = uart->port();

  size_t available;
  esp_err_t err = uart_get_buffered_data_len(port, &available);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  if (available == 0) return process->null_object();

  ByteArray* data = process->allocate_byte_array(available);
  if (data == null) FAIL(ALLOCATION_FAILED);

  ByteArray::Bytes rx(data);
  int read = uart_read_bytes(port, rx.address(), static_cast<uint32_t>(available), 0);
  if (read != available) FAIL(INVALID_STATE);
  return data;
}

PRIMITIVE(set_control_flags) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(get_control_flags) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(errors) {
  ARGS(UartResource, uart)
  return Primitive::integer(uart->errors(), process);
}

} // namespace toit

#endif // TOIT_ESP32
