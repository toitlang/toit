// Copyright (C) 2026 Toit contributors.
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

#include "top.h"

#include "objects.h"
#include "objects_inline.h"
#include "primitive.h"
#include "process.h"

#include <string.h>

#if defined(TOIT_ESP32) && defined(__XTENSA__)
#include <xtensa/config/core-isa.h>
#if XCHAL_HAVE_MAC16 && XCHAL_HAVE_LOOPS
#define TOIT_TENSOR_MAC16 1
#endif
#endif

#if defined(CONFIG_TOIT_TENSOR_ESP_NN) && CONFIG_TOIT_TENSOR_ESP_NN
#include <esp_nn.h>
#include <esp_nn_multicore.h>
#define TOIT_TENSOR_ESP_NN 1
#endif

#if defined(CONFIG_TOIT_TENSOR_TWO_CORES) && CONFIG_TOIT_TENSOR_TWO_CORES
#define TOIT_TENSOR_TWO_CORES 1
#endif

// The firmware is built for size, but these loops are the whole point of this
// file.
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC optimize("O3")
#endif

namespace toit {

MODULE_IMPLEMENTATION(tensor, MODULE_TENSOR)

#if defined(CONFIG_TOIT_TENSOR) && CONFIG_TOIT_TENSOR

// Every output channel has a bias, a multiplier and a shift, each as int32.
static const int CHANNEL_ENTRY_SIZE = 12;

// Large enough for real use, and small enough that products of two
// values, plus some offsets, can't overflow an int.
static const int MAX_DIMENSION = 4096;
static const int MAX_KERNEL = 256;

// The little-endian int32 values in the 'layout' argument.
enum LayoutField {
  LAYOUT_WIDTH,
  LAYOUT_HEIGHT,
  LAYOUT_OUT_WIDTH,
  LAYOUT_OUT_HEIGHT,
  LAYOUT_KERNEL_WIDTH,
  LAYOUT_KERNEL_HEIGHT,
  LAYOUT_STRIDE_X,
  LAYOUT_STRIDE_Y,
  LAYOUT_PADDING_LEFT,
  LAYOUT_PADDING_TOP,
  LAYOUT_DILATION_X,
  LAYOUT_DILATION_Y,
  LAYOUT_DEPTHWISE,
  LAYOUT_INPUT_ZERO_POINT,
  LAYOUT_OUTPUT_ZERO_POINT,
  LAYOUT_MIN,
  LAYOUT_MAX,
  LAYOUT_FIELD_COUNT,
};

static inline __attribute__((always_inline)) int32 read_int32(const uint8* address) {
  return static_cast<int32>(
      static_cast<uint32>(address[0]) |
      (static_cast<uint32>(address[1]) << 8) |
      (static_cast<uint32>(address[2]) << 16) |
      (static_cast<uint32>(address[3]) << 24));
}

// Scales the sum of an output value in the same way as TensorFlow Lite, so
// that a model has the same results: it first multiplies and keeps the upper
// 32 bits of the doubled product, and then shifts. Both steps round.
struct Requantizer {
  int32 bias;
  int32 multiplier;
  int32 shift;  // To the left, if it is positive.

  Requantizer() : bias(0), multiplier(0), shift(0) {}

  // The entries are all biases, then all multipliers, and then all shifts.
  Requantizer(const uint8* entries, int channels, int channel)
      : bias(read_int32(entries + 4 * channel))
      , multiplier(read_int32(entries + 4 * (channels + channel)))
      , shift(read_int32(entries + 4 * (2 * channels + channel))) {}

  bool is_valid() const { return multiplier >= 0 && -31 <= shift && shift <= 30; }

  // The 'accumulator' already includes the bias.
  inline __attribute__((always_inline)) int8 apply(int32 accumulator, int zero_point, int min, int max) const {
    int right = 0;
    if (shift > 0) {
      accumulator = static_cast<int32>(static_cast<uint32>(accumulator) << shift);
    } else {
      right = -shift;
    }
    int64 product = static_cast<int64>(accumulator) * multiplier;
    int32 high = static_cast<int32>((product + (1 << 30)) >> 31);
    // Rounds to the nearest value, and away from 0 if there are two.
    int32 mask = static_cast<int32>((1u << right) - 1);
    int32 value = high >> right;
    if ((high & mask) > (mask >> 1) + (high < 0 ? 1 : 0)) value++;
    // The zero point is only added if the result is small, so it can't overflow.
    if (value <= min - zero_point) return min;
    if (value >= max - zero_point) return max;
    return static_cast<int8>(value + zero_point);
  }
};

#ifdef TOIT_TENSOR_MAC16

// Returns 'bias' plus the sum of the products of 4 * quads values. Both
// addresses must be aligned to 4 bytes, and 'quads' must not be 0.
// The MAC16 unit multiplies and loads the next values in one instruction. See
// dsps_dotprod_s16_m_ae32.S in Espressif's esp-dsp for the schedule.
// This isn't inlined: the compiler must not put it into a loop that uses the
// loop registers.
static __attribute__((noinline)) uint32 dot_product_16(const int16* a, const int16* b, int quads, uint32 bias) {
  uint32 result;
  int count = quads - 1;
  __asm__ volatile(
      "wsr    %[bias], acclo\n"
      "addi   %[a], %[a], -4\n"
      "addi   %[b], %[b], -4\n"
      "ldinc  m0, %[a]\n"
      "ldinc  m2, %[b]\n"
      "ldinc  m1, %[a]\n"
      "mula.dd.ll.ldinc m3, %[b], m0, m2\n"
      "loopnez %[count], 1f\n"
      "mula.dd.hh.ldinc m0, %[a], m0, m2\n"
      "mula.dd.ll.ldinc m2, %[b], m1, m3\n"
      "mula.dd.hh.ldinc m1, %[a], m1, m3\n"
      "mula.dd.ll.ldinc m3, %[b], m0, m2\n"
      "1:\n"
      "mula.dd.hh m0, m2\n"
      "mula.dd.ll m1, m3\n"
      "mula.dd.hh m1, m3\n"
      "rsr    %[result], acclo\n"
      : [result] "=&a"(result), [a] "+&a"(a), [b] "+&a"(b)
      : [count] "a"(count), [bias] "a"(bias)
      : "memory");
  return result;
}

// What 'dot_product_3x3' needs for one channel.
struct DepthwiseChannel {
  int16 weights[10];  // The last one is padding.
  Requantizer requantizer;
};

// Returns 'bias' plus the sum of the products of 9 values with the weights
// at 'weights'. The values are 'step' bytes apart in three lines. The last
// value of the first line is 'second_line' bytes before the first one of the
// second line, and so on. There is no instruction that loads signed bytes.
// The registers m0 and m1 can only be the first operand of a multiplication,
// and m2 and m3 only the second one.
static inline __attribute__((always_inline)) uint32 dot_product_3x3(
    const int8* value, const int16* weights, int step, int second_line, int third_line, uint32 bias) {
  uint32 t;
  weights -= 2;  // The load instructions increment first.
  __asm__ volatile(
      "wsr    %[bias], acclo\n"
      "ldinc  m0, %[w]\n"
      "ldinc  m1, %[w]\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[step]\n"
      "mula.da.ll.ldinc m2, %[w], m0, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[step]\n"
      "mula.da.hl.ldinc m3, %[w], m0, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[second]\n"
      "mula.da.ll.ldinc m0, %[w], m1, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[step]\n"
      "mula.da.hl m1, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[step]\n"
      "mula.ad.ll %[t], m2\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[third]\n"
      "mula.ad.lh %[t], m2\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[step]\n"
      "mula.ad.ll %[t], m3\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "add    %[p], %[p], %[step]\n"
      "mula.ad.lh %[t], m3\n"
      "l8ui   %[t], %[p], 0\n"
      "sext   %[t], %[t], 7\n"
      "mula.da.ll m0, %[t]\n"
      "rsr    %[t], acclo\n"
      : [t] "=&a"(t), [p] "+&a"(value), [w] "+&a"(weights)
      : [step] "a"(step), [second] "a"(second_line), [third] "a"(third_line), [bias] "a"(bias)
      : "memory");
  return t;
}

#endif  // TOIT_TENSOR_MAC16

// The accumulators wrap around, instead of having undefined behavior, if a
// model has a bias or a kernel that is too large.
static inline uint32 dot_product(const int8* source, const int8* weights, int length, int source_zero_point) {
  int32 sum = 0;
  int i = 0;
  for (; i + 4 <= length; i += 4) {
    sum += (source[i] - source_zero_point) * weights[i];
    sum += (source[i + 1] - source_zero_point) * weights[i + 1];
    sum += (source[i + 2] - source_zero_point) * weights[i + 2];
    sum += (source[i + 3] - source_zero_point) * weights[i + 3];
  }
  for (; i < length; i++) sum += (source[i] - source_zero_point) * weights[i];
  return static_cast<uint32>(sum);
}

#ifdef TOIT_TENSOR_ESP_NN
// ESP-NN has global variables with the address of the scratch memory, so only
// one process can use it at a time. No other lock is taken while it is held.
static Mutex* esp_nn_mutex = OS::allocate_mutex(100, "ESP-NN");

#ifdef TOIT_TENSOR_TWO_CORES
// Starts the worker of ESP-NN. Must be called with the mutex.
static void start_esp_nn_worker() {
  static bool is_started = false;
  if (is_started) return;
  is_started = true;
  // If there isn't enough memory, then ESP-NN continues to use one core.
  esp_nn_dual_core_enable();
}
#else
static void start_esp_nn_worker() {}
#endif
#endif

struct Conv2d {
  // The source and the destination are ring buffers of lines: the line y is
  // at the index y % lines.
  const int8* source;
  int source_lines;
  int8* destination;
  int destination_lines;
  int width;
  int height;
  int channels;
  const int8* weights;
  const uint8* channel_entries;
  int out_width;
  int out_height;
  int out_channels;
  int kernel_width;
  int kernel_height;
  int stride_x;
  int stride_y;
  int padding_left;
  int padding_top;
  int dilation_x;
  int dilation_y;
  int source_zero_point;
  int zero_point;
  int min;
  int max;

  const int8* line(int y) const { return source + (y % source_lines) * width * channels; }

  int8* out_row(int y) const { return destination + (y % destination_lines) * out_width * out_channels; }

  Requantizer requantizer(int channel) const { return Requantizer(channel_entries, out_channels, channel); }

  // Computes which positions of the kernel are inside of the source, if its
  // first one is at 'start'. The others stand for 0.0, and don't change the sum.
  static void clip_kernel(int start, int kernel, int dilation, int size, int* from, int* to) {
    *from = start >= 0 ? 0 : (-start + dilation - 1) / dilation;
    int inside = size - start;  // The number of positions from 'start' to the end of the source.
    int limit = inside <= 0 ? 0 : (inside + dilation - 1) / dilation;
    *to = Utils::min(kernel, limit);
  }

  void row(int y) const {
    int8* destination = out_row(y);
    int top = y * stride_y - padding_top;
    int ky_from, ky_to;
    clip_kernel(top, kernel_height, dilation_y, height, &ky_from, &ky_to);
    int weights_per_channel = kernel_height * kernel_width * channels;
    for (int o = 0; o < out_channels; o++) {
      const int8* channel_weights = weights + o * weights_per_channel;
      Requantizer requantizer = this->requantizer(o);
      int8* out = destination + o;
      for (int x = 0; x < out_width; x++, out += out_channels) {
        int left = x * stride_x - padding_left;
        int kx_from, kx_to;
        clip_kernel(left, kernel_width, dilation_x, width, &kx_from, &kx_to);
        uint32 sum = static_cast<uint32>(requantizer.bias);
        // Without dilation, the pixels below a line of the kernel are next to each other.
        int runs = dilation_x == 1 ? Utils::min(1, kx_to - kx_from) : kx_to - kx_from;
        int length = dilation_x == 1 ? (kx_to - kx_from) * channels : channels;
        for (int ky = ky_from; ky < ky_to; ky++) {
          const int8* pixels = line(top + ky * dilation_y) + (left + kx_from * dilation_x) * channels;
          const int8* w = channel_weights + (ky * kernel_width + kx_from) * channels;
          for (int run = 0; run < runs; run++, pixels += dilation_x * channels, w += channels) {
            sum += dot_product(pixels, w, length, source_zero_point);
          }
        }
        *out = requantizer.apply(static_cast<int32>(sum), zero_point, min, max);
      }
    }
  }

  void depthwise_row(int y) const {
    int8* destination = out_row(y);
    int top = y * stride_y - padding_top;
    int ky_from, ky_to;
    clip_kernel(top, kernel_height, dilation_y, height, &ky_from, &ky_to);
    for (int o = 0; o < out_channels; o++) {
      Requantizer requantizer = this->requantizer(o);
      int8* out = destination + o;
      for (int x = 0; x < out_width; x++, out += out_channels) {
        int left = x * stride_x - padding_left;
        int kx_from, kx_to;
        clip_kernel(left, kernel_width, dilation_x, width, &kx_from, &kx_to);
        int32 sum = 0;
        for (int ky = ky_from; ky < ky_to; ky++) {
          const int8* pixel = line(top + ky * dilation_y) + (left + kx_from * dilation_x) * channels + o;
          const int8* w = weights + (ky * kernel_width + kx_from) * channels + o;
          for (int kx = kx_from; kx < kx_to; kx++, pixel += dilation_x * channels, w += channels) {
            sum += (*pixel - source_zero_point) * *w;
          }
        }
        uint32 total = static_cast<uint32>(sum) + static_cast<uint32>(requantizer.bias);
        *out = requantizer.apply(static_cast<int32>(total), zero_point, min, max);
      }
    }
  }

#ifdef TOIT_TENSOR_MAC16
  // The fast versions need scratch memory.

  // The number of values below one position of the kernel, with padding.
  int window_size() const { return Utils::round_up(kernel_height * kernel_width * channels, 4); }

  // The size of the scratch memory in bytes that 'fast_rows' needs.
  int64 fast_rows_scratch(int rows) const {
    int64 inputs = (static_cast<int64>(rows) * out_width + 1) * window_size() * sizeof(int16);
    return inputs + out_channels * sizeof(Requantizer);
  }

  // Copies the pixels below every position of the kernel, in the format that
  // the MAC16 unit needs, and without the zero point.
  int16* widen_row(int y, int16* to) const {
    int window = window_size();
    int top = y * stride_y - padding_top;
    int zero = source_zero_point;
    int run = dilation_x == 1 ? kernel_width * channels : channels;
    int runs = dilation_x == 1 ? 1 : kernel_width;
    int span = (kernel_width - 1) * dilation_x + 1;
    for (int x = 0; x < out_width; x++, to += window) {
      int left = x * stride_x - padding_left;
      bool inside = 0 <= left && left + span <= width;
      int16* value = to;
      for (int ky = 0; ky < kernel_height; ky++) {
        int source_y = top + ky * dilation_y;
        if (source_y < 0 || source_y >= height) {
          for (int i = 0; i < kernel_width * channels; i++) *value++ = 0;
          continue;
        }
        const int8* pixel = line(source_y) + left * channels;
        if (inside) {
          for (int r = 0; r < runs; r++, pixel += dilation_x * channels) {
            for (int i = 0; i < run; i++) *value++ = pixel[i] - zero;
          }
          continue;
        }
        for (int kx = 0; kx < kernel_width; kx++, pixel += dilation_x * channels) {
          int source_x = left + kx * dilation_x;
          bool valid = 0 <= source_x && source_x < width;
          for (int c = 0; c < channels; c++) *value++ = valid ? pixel[c] - zero : 0;
        }
      }
      while (value < to + window) *value++ = 0;
    }
    return to;
  }

  // Same result as calling 'row' for every row. With several rows at once, the
  // weights don't have to be read from the flash again for every row.
  void fast_rows(int from, int rows, uint8* scratch) const {
    int window = window_size();
    Requantizer* requantizers = reinterpret_cast<Requantizer*>(scratch);
    int16* wide_weights = reinterpret_cast<int16*>(requantizers + out_channels);
    int16* inputs = wide_weights + window;
    int16* to = inputs;
    for (int y = 0; y < rows; y++) to = widen_row(from + y, to);
    for (int o = 0; o < out_channels; o++) requantizers[o] = requantizer(o);

    int weights_per_channel = kernel_height * kernel_width * channels;
    const int8* weight = weights;
    int quads = window >> 2;
    for (int o = 0; o < out_channels; o++, weight += weights_per_channel) {
      int i = 0;
      for (; i < weights_per_channel; i++) wide_weights[i] = weight[i];
      for (; i < window; i++) wide_weights[i] = 0;
      Requantizer requantizer = requantizers[o];
      const int16* input = inputs;
      for (int y = from; y < from + rows; y++) {
        int8* out = out_row(y) + o;
        for (int x = 0; x < out_width; x++, input += window, out += out_channels) {
          uint32 sum = dot_product_16(input, wide_weights, quads, static_cast<uint32>(requantizer.bias));
          *out = requantizer.apply(static_cast<int32>(sum), zero_point, min, max);
        }
      }
    }
  }

  bool has_fast_depthwise() const {
    return kernel_width == 3 && kernel_height == 3 && dilation_x == 1 && dilation_y == 1;
  }

  // The size of the scratch memory in bytes that 'fast_depthwise_rows' needs.
  int depthwise_scratch() const {
    return channels * (static_cast<int>(sizeof(DepthwiseChannel)) + 9);
  }

  // Same result as calling 'depthwise_row' for every row, for a kernel of 3x3.
  void fast_depthwise_rows(int from, int rows, uint8* scratch) const {
    DepthwiseChannel* prepared = reinterpret_cast<DepthwiseChannel*>(scratch);
    // Where the kernel isn't completely inside of the source, it gets a copy
    // of the pixels below it.
    int8* patch = reinterpret_cast<int8*>(prepared + channels);
    for (int o = 0; o < channels; o++) {
      int weight_sum = 0;
      for (int i = 0; i < 9; i++) {
        int weight = weights[i * channels + o];
        prepared[o].weights[i] = weight;
        weight_sum += weight;
      }
      prepared[o].weights[9] = 0;
      Requantizer requantizer = this->requantizer(o);
      // Subtracting the zero point from the pixels is the same as changing the bias.
      requantizer.bias = static_cast<int32>(static_cast<uint32>(requantizer.bias) -
                                            static_cast<uint32>(source_zero_point * weight_sum));
      prepared[o].requantizer = requantizer;
    }
    for (int y = from; y < from + rows; y++) {
      int8* out = out_row(y);
      int top = y * stride_y - padding_top;
      bool lines_inside = 0 <= top && top + 3 <= height;
      // In a ring buffer the lines don't have to be next to each other.
      const int8* lines[3] = { null, null, null };
      for (int ky = 0; ky < 3; ky++) {
        if (0 <= top + ky && top + ky < height) lines[ky] = line(top + ky);
      }
      for (int x = 0; x < out_width; x++) {
        int left = x * stride_x - padding_left;
        const int8* values;
        int second_line;
        int third_line;
        if (lines_inside && 0 <= left && left + 3 <= width) {
          values = lines[0] + left * channels;
          second_line = lines[1] - lines[0] - 2 * channels;
          third_line = lines[2] - lines[1] - 2 * channels;
        } else {
          int8* to = patch;
          for (int ky = 0; ky < 3; ky++) {
            for (int kx = 0; kx < 3; kx++, to += channels) {
              bool valid = lines[ky] != null && 0 <= left + kx && left + kx < width;
              if (valid) {
                memcpy(to, lines[ky] + (left + kx) * channels, channels);
              } else {
                memset(to, source_zero_point, channels);
              }
            }
          }
          values = patch;
          second_line = channels;
          third_line = channels;
        }
        const DepthwiseChannel* channel = prepared;
        for (int o = 0; o < channels; o++, channel++) {
          uint32 sum = dot_product_3x3(values + o, channel->weights, channels, second_line, third_line,
                                       static_cast<uint32>(channel->requantizer.bias));
          *out++ = channel->requantizer.apply(static_cast<int32>(sum), zero_point, min, max);
        }
      }
    }
  }
#endif  // TOIT_TENSOR_MAC16

#ifdef TOIT_TENSOR_ESP_NN
  // The vector instructions work with 16 bytes.
  static const int ESP_NN_ALIGNMENT = 16;

  // Computes as many rows as possible with ESP-NN, and returns their number.
  //
  // It is 0 if ESP-NN doesn't support the convolution, or needs more memory.
  int esp_nn_rows(int from, int to, bool depthwise, uint8* scratch, int scratch_size) const {
    if (dilation_x != 1 || dilation_y != 1) return 0;
    uint8* aligned = unvoid_cast<uint8*>(Utils::round_up(static_cast<void*>(scratch), ESP_NN_ALIGNMENT));
    scratch_size -= aligned - scratch;

    const uint8* entries = channel_entries;
    if ((reinterpret_cast<uword>(entries) & 3) != 0) {
      int size = Utils::round_up(out_channels * CHANNEL_ENTRY_SIZE, ESP_NN_ALIGNMENT);
      if (size > scratch_size) return 0;
      memcpy(aligned, entries, out_channels * CHANNEL_ENTRY_SIZE);
      entries = aligned;
      aligned += size;
      scratch_size -= size;
    }

    // ESP-NN doesn't know ring buffers. So the lines of the source must be next
    // to each other, and the ones of the destination too.
    int rows = Utils::min(to - from, destination_lines - from % destination_lines);
    int top = from * stride_y - padding_top;
    int first = Utils::max(0, top);
    if (first >= height || last_line(top, 1) < first) return 0;  // Only padding.
    int contiguous = source_lines - first % source_lines;
    while (rows > 1 && last_line(top, rows) - first >= contiguous) rows--;
    const int8* input = line(first);
    int lines = last_line(top, rows) - first + 1;
    if (lines > contiguous) {
      // Not even the lines for a single row are next to each other.
      int line_size = width * channels;
      int size = Utils::round_up(lines * line_size, ESP_NN_ALIGNMENT);
      if (size > scratch_size) return 0;
      memcpy(aligned, input, contiguous * line_size);
      memcpy(aligned + contiguous * line_size, source, (lines - contiguous) * line_size);
      input = reinterpret_cast<const int8*>(aligned);
      aligned += size;
      scratch_size -= size;
    }

    // With fewer rows ESP-NN can need less memory.
    for (; rows > 0; rows >>= 1) {
      lines = last_line(top, rows) - first + 1;
      if (run_esp_nn(input, lines, first - top, out_row(from), rows, entries, depthwise, aligned, scratch_size)) {
        return rows;
      }
    }
    return 0;
  }

  // The last line of the source that the rows need, if the kernel of the first
  // one starts at the line 'top'.
  int last_line(int top, int rows) const {
    return Utils::min(height - 1, top + (rows - 1) * stride_y + kernel_height - 1);
  }

  // Returns false, without having done anything, if the scratch memory is too small.
  bool run_esp_nn(const int8* input, int lines, int padding_top, int8* output, int rows,
                  const uint8* entries, bool depthwise, uint8* scratch, int scratch_size) const {
    int32_t* values = reinterpret_cast<int32_t*>(const_cast<uint8*>(entries));
    const int32_t* biases = values;
    quant_data_t quantization = { .shift = values + 2 * out_channels, .mult = values + out_channels };
    data_dims_t input_size = { .width = width, .height = lines, .channels = channels, .extra = 1 };
    data_dims_t kernel = { .width = kernel_width, .height = kernel_height, .channels = channels, .extra = 1 };
    data_dims_t output_size = { .width = out_width, .height = rows, .channels = out_channels, .extra = 1 };
    data_2d_t stride = { .width = stride_x, .height = stride_y };
    data_2d_t padding = { .width = padding_left, .height = padding_top };
    data_2d_t dilation = { .width = 1, .height = 1 };
    act_params_t activation = { .min = min, .max = max };

    if (depthwise) {
      dw_conv_params_t parameters = {
        .in_offset = -source_zero_point,
        .out_offset = zero_point,
        .ch_mult = 1,
        .stride = stride,
        .padding = padding,
        .dilation = dilation,
        .activation = activation,
      };
      int size = esp_nn_get_depthwise_conv_scratch_size(&input_size, &kernel, &output_size, &parameters);
      if (size > scratch_size) return false;
      Locker locker(esp_nn_mutex);
      start_esp_nn_worker();
      esp_nn_set_depthwise_conv_scratch_buf(scratch);
      esp_nn_depthwise_conv_s8(&input_size, input, &kernel, weights, biases,
                               &output_size, output, &parameters, &quantization);
    } else {
      conv_params_t parameters = {
        .in_offset = -source_zero_point,
        .out_offset = zero_point,
        .stride = stride,
        .padding = padding,
        .dilation = dilation,
        .activation = activation,
      };
      int size = esp_nn_get_conv_scratch_size(&input_size, &kernel, &output_size, &parameters);
      if (size > scratch_size) return false;
      Locker locker(esp_nn_mutex);
      start_esp_nn_worker();
      esp_nn_set_conv_scratch_buf(scratch);
      esp_nn_conv_s8(&input_size, input, &kernel, weights, biases,
                     &output_size, output, &parameters, &quantization);
    }
    return true;
  }
#endif  // TOIT_TENSOR_ESP_NN

  // Whether 'rows' can use a fast version with that much scratch memory.
  bool is_fast(bool depthwise, int scratch_size) const {
#ifdef TOIT_TENSOR_MAC16
    scratch_size -= 3;  // For the alignment.
    if (depthwise) return has_fast_depthwise() && depthwise_scratch() <= scratch_size;
    return fast_rows_scratch(1) <= scratch_size;
#else
    return false;
#endif
  }

  // Computes the rows with the fastest version that the scratch memory allows.
  void rows(int from, int to, bool depthwise, uint8* scratch, int scratch_size) const {
    int y = from;
#ifdef TOIT_TENSOR_ESP_NN
    while (y < to) {
      int done = esp_nn_rows(y, to, depthwise, scratch, scratch_size);
      if (done == 0) break;
      y += done;
    }
#endif
#ifdef TOIT_TENSOR_MAC16
    uint8* aligned = unvoid_cast<uint8*>(Utils::round_up(static_cast<void*>(scratch), 4));
    scratch_size -= aligned - scratch;
    if (!depthwise) {
      while (y < to) {
        int batch = 0;
        while (batch < to - y && fast_rows_scratch(batch + 1) <= scratch_size) batch++;
        if (batch == 0) break;
        fast_rows(y, batch, aligned);
        y += batch;
      }
    } else if (has_fast_depthwise() && depthwise_scratch() <= scratch_size) {
      fast_depthwise_rows(y, to - y, aligned);
      y = to;
    }
#endif
    for (; y < to; y++) {
      if (depthwise) {
        depthwise_row(y);
      } else {
        row(y);
      }
    }
  }
};

#if defined(TOIT_TENSOR_TWO_CORES) && !defined(TOIT_TENSOR_ESP_NN)
#define TOIT_TENSOR_HELPER 1

// Rows of a convolution, and the memory for computing them.
struct Rows {
  const Conv2d* convolution;
  int from;
  int to;
  bool depthwise;
  uint8* scratch;
  int scratch_size;

  void compute() const { convolution->rows(from, to, depthwise, scratch, scratch_size); }
};

static Mutex* helper_mutex = OS::allocate_mutex(100, "Tensor helper");
static ConditionVariable* helper_changed = OS::allocate_condition_variable(helper_mutex);

// A thread that computes some of the rows, while the thread of the process
// computes the others. FreeRTOS runs it on the core that has nothing to do.
class Helper : public Thread {
 public:
  Helper() : Thread("Tensor helper") {}

  // Computes the 'rows' with the help of the other core.
  //
  // Returns false, without having done anything, if that isn't possible or
  // wouldn't be faster. The helper only works for one process at a time.
  static bool compute(const Rows& rows) {
    static Helper* helper = null;
    static bool is_broken = false;

    Rows first = rows;
    Rows second = rows;
    first.to = second.from = rows.from + (rows.to - rows.from) / 2;
    int half = Utils::round_down(rows.scratch_size / 2, 4);
    first.scratch_size = second.scratch_size = half;
    second.scratch += half;
    // One core with a fast version is better than two cores without it.
    bool is_fast = rows.convolution->is_fast(rows.depthwise, rows.scratch_size);
    if (is_fast && !rows.convolution->is_fast(rows.depthwise, half)) return false;

    {
      Locker locker(helper_mutex);
      if (is_broken || job_ != null) return false;
      if (helper == null) {
        helper = _new Helper();
        if (helper == null || !helper->spawn(STACK_SIZE)) {
          delete helper;
          helper = null;
          is_broken = true;
          return false;
        }
      }
      job_ = &first;
      is_done_ = false;
      OS::signal_all(helper_changed);
    }
    second.compute();
    Locker locker(helper_mutex);
    while (!is_done_) OS::wait(helper_changed);
    job_ = null;
    return true;
  }

 protected:
  void entry() override {
    Locker locker(helper_mutex);
    while (true) {
      while (job_ == null || is_done_) OS::wait(helper_changed);
      const Rows* job = job_;
      {
        Unlocker unlocker(locker);
        job->compute();
      }
      is_done_ = true;
      OS::signal_all(helper_changed);
    }
  }

 private:
  static const int STACK_SIZE = 4 * KB;

  // Both belong to the mutex.
  static const Rows* job_;
  static bool is_done_;
};

const Rows* Helper::job_ = null;
bool Helper::is_done_ = false;

// Waiting for the helper costs about 0.15 ms. The time of a convolution is
// about proportional to the number of multiplications, if every output value
// counts as some more of them. This many of them take at least 0.4 ms.
static const int OPERATIONS_PER_OUTPUT = 14;
static const int MIN_OPERATIONS_FOR_HELP = 30000;
#endif

static bool is_in_range(int value, int min, int max) {
  return min <= value && value <= max;
}

// Computes the rows 'from' to 'to' of a quantized 2D convolution.
//
// The formats are the ones of TensorFlow Lite, and so are the results: they
// are the same byte for byte.
//
// All tensors have the channels of a pixel next to each other, and one signed
// byte per value. Pixels outside of the input stand for 0.0, which is the
// 'input zero point'.
//
// The input has 'height' lines of 'width' pixels. The 'source' is either all
// of it, or a ring buffer with some of its lines: the line y is at the index
// y modulo the number of lines of the 'source'. The same holds for the
// 'destination' and the rows of the output. That way a network can pass on a
// few rows at a time, and never needs a whole tensor in memory. On an ESP32
// that is the difference between internal memory and PSRAM, which is many
// times slower. A network for audio only computes the newest row, and its ring
// buffers are the memory of what it has heard.
//
// The 'weights' are signed bytes in the order output channel, y, x, input
// channel. If the convolution is depthwise, every channel is only combined
// with itself, and the order is y, x, channel.
//
// The 'channel_entries' are little-endian int32 values: the biases of all
// output channels, then their multipliers, and then their shifts. A positive
// shift is to the left. An output value is
//   (sum of (input - input zero point) * weight + bias) * multiplier / 2^31 * 2^shift
//     + output zero point,
// limited to 'min' and 'max'.
//
// The 'layout' has the numbers that don't change from call to call. See
// 'LayoutField'.
//
// The 'scratch' is working memory for the fast versions. Its content doesn't
// matter, and it can be empty.
PRIMITIVE(conv2d) {
  ARGS(MutableBlob, destination, Blob, source, MutableBlob, scratch, Blob, weights,
       Blob, channel_entries, Blob, layout, int, from, int, to);
  if (layout.length() != LAYOUT_FIELD_COUNT * 4) FAIL(INVALID_ARGUMENT);
  int fields[LAYOUT_FIELD_COUNT];
  for (int i = 0; i < LAYOUT_FIELD_COUNT; i++) fields[i] = read_int32(layout.address() + i * 4);
  int width = fields[LAYOUT_WIDTH];
  int height = fields[LAYOUT_HEIGHT];
  int out_width = fields[LAYOUT_OUT_WIDTH];
  int out_height = fields[LAYOUT_OUT_HEIGHT];
  int kernel_width = fields[LAYOUT_KERNEL_WIDTH];
  int kernel_height = fields[LAYOUT_KERNEL_HEIGHT];
  int stride_x = fields[LAYOUT_STRIDE_X];
  int stride_y = fields[LAYOUT_STRIDE_Y];
  int padding_left = fields[LAYOUT_PADDING_LEFT];
  int padding_top = fields[LAYOUT_PADDING_TOP];
  int dilation_x = fields[LAYOUT_DILATION_X];
  int dilation_y = fields[LAYOUT_DILATION_Y];
  int depthwise_field = fields[LAYOUT_DEPTHWISE];
  int source_zero_point = fields[LAYOUT_INPUT_ZERO_POINT];
  int zero_point = fields[LAYOUT_OUTPUT_ZERO_POINT];
  int min = fields[LAYOUT_MIN];
  int max = fields[LAYOUT_MAX];

  if (!is_in_range(width, 1, MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(height, 1, MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(out_width, 1, MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(out_height, 1, MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(kernel_width, 1, MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(kernel_height, 1, MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(stride_x, 1, MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(stride_y, 1, MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(dilation_x, 1, MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(dilation_y, 1, MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  // The first and the last position of the kernel must touch the input.
  if (!is_in_range(padding_left, 0, (kernel_width - 1) * dilation_x)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(padding_top, 0, (kernel_height - 1) * dilation_y)) FAIL(INVALID_ARGUMENT);
  if ((out_width - 1) * stride_x - padding_left >= width) FAIL(INVALID_ARGUMENT);
  if ((out_height - 1) * stride_y - padding_top >= height) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(depthwise_field, 0, 1)) FAIL(INVALID_ARGUMENT);
  bool depthwise = depthwise_field == 1;
  if (!is_in_range(source_zero_point, -128, 127)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(zero_point, -128, 127)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(min, -128, 127)) FAIL(INVALID_ARGUMENT);
  if (!is_in_range(max, min, 127)) FAIL(INVALID_ARGUMENT);

  if (channel_entries.length() % CHANNEL_ENTRY_SIZE != 0) FAIL(INVALID_ARGUMENT);
  int out_channels = channel_entries.length() / CHANNEL_ENTRY_SIZE;
  if (!is_in_range(out_channels, 1, MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  // The weights tell how many channels the source has.
  int weights_per_input_channel = kernel_height * kernel_width * out_channels;
  int channels = out_channels;
  if (depthwise) {
    if (weights.length() != weights_per_input_channel) FAIL(INVALID_ARGUMENT);
  } else {
    if (weights.length() == 0 || weights.length() % weights_per_input_channel != 0) FAIL(INVALID_ARGUMENT);
    channels = weights.length() / weights_per_input_channel;
    if (channels > MAX_DIMENSION) FAIL(INVALID_ARGUMENT);
  }

  int source_line = width * channels;
  if (source.length() % source_line != 0) FAIL(INVALID_ARGUMENT);
  int source_lines = source.length() / source_line;
  if (source_lines > height) FAIL(INVALID_ARGUMENT);
  int out_line = out_width * out_channels;
  if (destination.length() % out_line != 0) FAIL(INVALID_ARGUMENT);
  int destination_lines = destination.length() / out_line;
  if (destination_lines > out_height) FAIL(INVALID_ARGUMENT);

  if (!(0 <= from && from <= to && to <= out_height)) FAIL(OUT_OF_BOUNDS);
  if (from == to) return process->null_object();
  if (to - from > destination_lines) FAIL(OUT_OF_BOUNDS);
  // All lines that the rows need, and that aren't padding, must fit.
  int first = Utils::max(0, from * stride_y - padding_top);
  int last = Utils::min(height - 1, (to - 1) * stride_y - padding_top + (kernel_height - 1) * dilation_y);
  if (last - first + 1 > source_lines) FAIL(OUT_OF_BOUNDS);
  // Rows that only consist of padding don't read a line.
  if (source_lines == 0) source_lines = 1;

  for (int i = 0; i < out_channels; i++) {
    if (!Requantizer(channel_entries.address(), out_channels, i).is_valid()) FAIL(INVALID_ARGUMENT);
  }

  Conv2d convolution = {
    .source = reinterpret_cast<const int8*>(source.address()),
    .source_lines = source_lines,
    .destination = reinterpret_cast<int8*>(destination.address()),
    .destination_lines = destination_lines,
    .width = width,
    .height = height,
    .channels = channels,
    .weights = reinterpret_cast<const int8*>(weights.address()),
    .channel_entries = channel_entries.address(),
    .out_width = out_width,
    .out_height = out_height,
    .out_channels = out_channels,
    .kernel_width = kernel_width,
    .kernel_height = kernel_height,
    .stride_x = stride_x,
    .stride_y = stride_y,
    .padding_left = padding_left,
    .padding_top = padding_top,
    .dilation_x = dilation_x,
    .dilation_y = dilation_y,
    .source_zero_point = source_zero_point,
    .zero_point = zero_point,
    .min = min,
    .max = max,
  };
#ifdef TOIT_TENSOR_HELPER
  int64 operations = static_cast<int64>(weights.length() + OPERATIONS_PER_OUTPUT * out_channels) *
      out_width * (to - from);
  if (to - from >= 2 && operations >= MIN_OPERATIONS_FOR_HELP) {
    Rows rows = {
      .convolution = &convolution,
      .from = from,
      .to = to,
      .depthwise = depthwise,
      .scratch = scratch.address(),
      .scratch_size = static_cast<int>(scratch.length()),
    };
    if (Helper::compute(rows)) return process->null_object();
  }
#endif
  convolution.rows(from, to, depthwise, scratch.address(), scratch.length());
  return process->null_object();
}

#else  // CONFIG_TOIT_TENSOR

PRIMITIVE(conv2d) {
  FAIL(UNIMPLEMENTED);
}

#endif  // CONFIG_TOIT_TENSOR

}  // namespace toit
