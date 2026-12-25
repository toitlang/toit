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

// The firmware is built for size, but these loops are the whole point of this
// file.
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC optimize("O3")
#endif

namespace toit {

MODULE_IMPLEMENTATION(tensor, MODULE_TENSOR)

#if defined(CONFIG_TOIT_TENSOR) && CONFIG_TOIT_TENSOR

// Bytes per output channel in the 'channel_entries' argument: the bias, the
// multiplier and the shift, each as little-endian int32.
static const int CHANNEL_ENTRY_SIZE = 12;

// Large enough for real use, and small enough that products of two
// values, plus some offsets, can't overflow an int.
static const int MAX_DIMENSION = 4096;
static const int MAX_KERNEL = 16;

static inline __attribute__((always_inline)) int32 read_int32(const uint8* address) {
  return static_cast<int32>(
      static_cast<uint32>(address[0]) |
      (static_cast<uint32>(address[1]) << 8) |
      (static_cast<uint32>(address[2]) << 16) |
      (static_cast<uint32>(address[3]) << 24));
}

struct Requantizer {
  int32 bias;
  int32 multiplier;
  int shift;

  explicit Requantizer(const uint8* entry)
      : bias(read_int32(entry))
      , multiplier(read_int32(entry + 4))
      , shift(read_int32(entry + 8)) {}

  bool is_valid() const { return multiplier >= 0 && 1 <= shift && shift <= 62; }

  // The 'accumulator' already includes the bias.
  inline uint8 apply(int32 accumulator, int zero_point) const {
    int64 scaled = static_cast<int64>(accumulator) * multiplier;
    int64 value = ((scaled + (static_cast<int64>(1) << (shift - 1))) >> shift) + zero_point;
    if (value < 0) return 0;
    if (value > 255) return 255;
    return static_cast<uint8>(value);
  }
};

#ifdef TOIT_TENSOR_MAC16

// Models have shifts of more than 32. Then the rounding only affects the upper
// half of the product, and 32-bit operations are enough. That matters: this
// runs for every output value.
struct FastRequantizer {
  int32 bias;
  int32 multiplier;
  int32 rounding;
  int32 shift;  // Of the upper half. Not positive if that isn't enough.

  void set(const Requantizer& requantizer) {
    bias = requantizer.bias;
    multiplier = requantizer.multiplier;
    shift = requantizer.shift - 32;
    rounding = shift > 0 ? 1 << (shift - 1) : 0;
  }

  // The 'accumulator' already includes the bias.
  inline __attribute__((always_inline)) uint8 apply(int32 accumulator, int zero_point) const {
    int64 scaled = static_cast<int64>(accumulator) * multiplier;
    int32 value;
    if (shift > 0) {
      value = ((static_cast<int32>(scaled >> 32) + rounding) >> shift) + zero_point;
    } else {
      int full = shift + 32;
      int64 wide = ((scaled + (static_cast<int64>(1) << (full - 1))) >> full) + zero_point;
      if (wide < 0) return 0;
      if (wide > 255) return 255;
      return static_cast<uint8>(wide);
    }
    if (static_cast<uint32>(value) <= 255) return static_cast<uint8>(value);
    return value < 0 ? 0 : 255;
  }
};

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
  FastRequantizer requantizer;
};

// Returns 'bias' plus the sum of the products of 9 values with the weights
// at 'weights'. The values are 'step' bytes apart in three lines. The last
// value of the first line is 'second_line' bytes before the first one of the
// second line, and so on.
// The registers m0 and m1 can only be the first operand of a multiplication,
// and m2 and m3 only the second one.
static inline __attribute__((always_inline)) uint32 dot_product_3x3(
    const uint8* value, const int16* weights, int step, int second_line, int third_line, uint32 bias) {
  uint32 t;
  weights -= 2;  // The load instructions increment first.
  __asm__ volatile(
      "wsr    %[bias], acclo\n"
      "ldinc  m0, %[w]\n"
      "ldinc  m1, %[w]\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[step]\n"
      "mula.da.ll.ldinc m2, %[w], m0, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[step]\n"
      "mula.da.hl.ldinc m3, %[w], m0, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[second]\n"
      "mula.da.ll.ldinc m0, %[w], m1, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[step]\n"
      "mula.da.hl m1, %[t]\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[step]\n"
      "mula.ad.ll %[t], m2\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[third]\n"
      "mula.ad.lh %[t], m2\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[step]\n"
      "mula.ad.ll %[t], m3\n"
      "l8ui   %[t], %[p], 0\n"
      "add    %[p], %[p], %[step]\n"
      "mula.ad.lh %[t], m3\n"
      "l8ui   %[t], %[p], 0\n"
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
static inline uint32 dot_product(const uint8* source, const int8* weights, int length) {
  int32 sum = 0;
  int i = 0;
  for (; i + 4 <= length; i += 4) {
    sum += source[i] * weights[i];
    sum += source[i + 1] * weights[i + 1];
    sum += source[i + 2] * weights[i + 2];
    sum += source[i + 3] * weights[i + 3];
  }
  for (; i < length; i++) sum += source[i] * weights[i];
  return static_cast<uint32>(sum);
}

struct Conv2d {
  // The source and the destination are ring buffers of lines: the line y is
  // at the index y % lines.
  const uint8* source;
  int source_lines;
  uint8* destination;
  int destination_lines;
  int width;
  int height;
  int channels;
  const int8* weights;
  const uint8* channel_entries;
  int out_width;
  int out_channels;
  int kernel;
  int stride;
  int padding;
  int zero_point;

  const uint8* line(int y) const { return source + (y % source_lines) * width * channels; }

  uint8* out_row(int y) const { return destination + (y % destination_lines) * out_width * out_channels; }

  // Pixels outside of the source are 0.
  void row(int y) const {
    uint8* destination = out_row(y);
    int top = y * stride - padding;
    int ky_from = Utils::max(0, -top);
    int ky_to = Utils::min(kernel, height - top);
    int weights_per_channel = kernel * kernel * channels;
    for (int o = 0; o < out_channels; o++) {
      const int8* channel_weights = weights + o * weights_per_channel;
      Requantizer requantizer(channel_entries + o * CHANNEL_ENTRY_SIZE);
      uint8* out = destination + o;
      for (int x = 0; x < out_width; x++, out += out_channels) {
        int left = x * stride - padding;
        int kx_from = Utils::max(0, -left);
        int kx_to = Utils::min(kernel, width - left);
        uint32 sum = static_cast<uint32>(requantizer.bias);
        int length = (kx_to - kx_from) * channels;
        for (int ky = ky_from; ky < ky_to; ky++) {
          const uint8* pixels = line(top + ky) + (left + kx_from) * channels;
          sum += dot_product(pixels, channel_weights + (ky * kernel + kx_from) * channels, length);
        }
        *out = requantizer.apply(static_cast<int32>(sum), zero_point);
      }
    }
  }

  void depthwise_row(int y) const {
    uint8* destination = out_row(y);
    int top = y * stride - padding;
    int ky_from = Utils::max(0, -top);
    int ky_to = Utils::min(kernel, height - top);
    for (int o = 0; o < out_channels; o++) {
      const int8* w = weights + o * kernel * kernel;
      Requantizer requantizer(channel_entries + o * CHANNEL_ENTRY_SIZE);
      uint8* out = destination + o;
      for (int x = 0; x < out_width; x++, out += out_channels) {
        int left = x * stride - padding;
        int kx_from = Utils::max(0, -left);
        int kx_to = Utils::min(kernel, width - left);
        int32 sum = 0;
        for (int ky = ky_from; ky < ky_to; ky++) {
          const uint8* pixel = line(top + ky) + (left + kx_from) * channels + o;
          const int8* weight_line = w + ky * kernel;
          for (int kx = kx_from; kx < kx_to; kx++, pixel += channels) {
            sum += *pixel * weight_line[kx];
          }
        }
        uint32 total = static_cast<uint32>(sum) + static_cast<uint32>(requantizer.bias);
        *out = requantizer.apply(static_cast<int32>(total), zero_point);
      }
    }
  }

#ifdef TOIT_TENSOR_MAC16
  // The fast versions need scratch memory.

  // The number of values below one position of the kernel, with padding.
  int window_size() const { return Utils::round_up(kernel * kernel * channels, 4); }

  // The size of the scratch memory in bytes that 'fast_rows' needs.
  int fast_rows_scratch(int rows) const {
    int inputs = (rows * out_width + 1) * window_size() * static_cast<int>(sizeof(int16));
    return inputs + out_channels * static_cast<int>(sizeof(FastRequantizer));
  }

  // Copies the pixels below every position of the kernel, in the format that
  // the MAC16 unit needs.
  int16* widen_row(int y, int16* to) const {
    int window = window_size();
    int top = y * stride - padding;
    if (kernel == 1) {
      const uint8* pixel = line(top);
      for (int x = 0; x < out_width; x++, pixel += stride * channels, to += window) {
        int i = 0;
        for (; i < channels; i++) to[i] = pixel[i];
        for (; i < window; i++) to[i] = 0;
      }
      return to;
    }
    int line_size = kernel * channels;
    for (int x = 0; x < out_width; x++, to += window) {
      int left = x * stride - padding;
      bool inside = 0 <= left && left + kernel <= width;
      int16* value = to;
      for (int ky = 0; ky < kernel; ky++) {
        int source_y = top + ky;
        if (source_y < 0 || source_y >= height) {
          for (int i = 0; i < line_size; i++) *value++ = 0;
          continue;
        }
        const uint8* pixel = line(source_y) + left * channels;
        if (inside) {
          for (int i = 0; i < line_size; i++) *value++ = pixel[i];
          continue;
        }
        for (int kx = 0; kx < kernel; kx++, pixel += channels) {
          bool valid = 0 <= left + kx && left + kx < width;
          for (int c = 0; c < channels; c++) *value++ = valid ? pixel[c] : 0;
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
    FastRequantizer* requantizers = reinterpret_cast<FastRequantizer*>(scratch);
    int16* wide_weights = reinterpret_cast<int16*>(requantizers + out_channels);
    int16* inputs = wide_weights + window;
    int16* to = inputs;
    for (int y = 0; y < rows; y++) to = widen_row(from + y, to);
    for (int o = 0; o < out_channels; o++) {
      requantizers[o].set(Requantizer(channel_entries + o * CHANNEL_ENTRY_SIZE));
    }

    int weights_per_channel = kernel * kernel * channels;
    const int8* weight = weights;
    int quads = window >> 2;
    for (int o = 0; o < out_channels; o++, weight += weights_per_channel) {
      int i = 0;
      for (; i < weights_per_channel; i++) wide_weights[i] = weight[i];
      for (; i < window; i++) wide_weights[i] = 0;
      FastRequantizer requantizer = requantizers[o];
      const int16* input = inputs;
      for (int y = from; y < from + rows; y++) {
        uint8* out = out_row(y) + o;
        for (int x = 0; x < out_width; x++, input += window, out += out_channels) {
          uint32 sum = dot_product_16(input, wide_weights, quads, static_cast<uint32>(requantizer.bias));
          *out = requantizer.apply(static_cast<int32>(sum), zero_point);
        }
      }
    }
  }

  // The size of the scratch memory in bytes that 'fast_depthwise_rows' needs.
  int depthwise_scratch() const {
    return channels * (static_cast<int>(sizeof(DepthwiseChannel)) + 9);
  }

  // Same result as calling 'depthwise_row' for every row, for a kernel of 3.
  void fast_depthwise_rows(int from, int rows, uint8* scratch) const {
    DepthwiseChannel* prepared = reinterpret_cast<DepthwiseChannel*>(scratch);
    // Where the kernel isn't completely inside of the source, it gets a copy
    // of the pixels below it.
    uint8* patch = reinterpret_cast<uint8*>(prepared + channels);
    for (int o = 0; o < channels; o++) {
      for (int i = 0; i < 9; i++) prepared[o].weights[i] = weights[o * 9 + i];
      prepared[o].weights[9] = 0;
      prepared[o].requantizer.set(Requantizer(channel_entries + o * CHANNEL_ENTRY_SIZE));
    }
    int line_size = width * channels;
    for (int y = from; y < from + rows; y++) {
      uint8* out = out_row(y);
      int top = y * stride - padding;
      bool lines_inside = 0 <= top && top + 3 <= height;
      // In a ring buffer the lines don't have to be next to each other.
      const uint8* lines[3] = { null, null, null };
      for (int ky = 0; ky < 3; ky++) {
        if (0 <= top + ky && top + ky < height) lines[ky] = line(top + ky);
      }
      for (int x = 0; x < out_width; x++) {
        int left = x * stride - padding;
        const uint8* values;
        int second_line;
        int third_line;
        if (lines_inside && 0 <= left && left + 3 <= width) {
          values = lines[0] + left * channels;
          second_line = lines[1] - lines[0] - 2 * channels;
          third_line = lines[2] - lines[1] - 2 * channels;
        } else {
          uint8* to = patch;
          for (int ky = 0; ky < 3; ky++) {
            for (int kx = 0; kx < 3; kx++, to += channels) {
              if (lines[ky] != null && 0 <= left + kx && left + kx < width) {
                memcpy(to, lines[ky] + (left + kx) * channels, channels);
              } else {
                memset(to, 0, channels);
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
          *out++ = channel->requantizer.apply(static_cast<int32>(sum), zero_point);
        }
      }
    }
  }
#endif  // TOIT_TENSOR_MAC16
};

// Computes the rows 'from' to 'to' of a quantized 2D convolution.
//
// All tensors have the channels of a pixel next to each other, and one
// unsigned byte per value. In the input, and for pixels outside of it, 0
// stands for 0.0.
//
// The input has 'height' lines of 'width' pixels. The 'source' is either all
// of it, or a ring buffer with some of its lines: the line y is at the index
// y modulo the number of lines of the 'source'. The same holds for the
// 'destination' and the rows of the output. That way a network can pass on a
// few rows at a time, and never needs a whole tensor in memory. On an ESP32
// that is the difference between internal memory and PSRAM, which is many
// times slower.
//
// The 'weights' are signed bytes in the order output channel, y, x, input
// channel. If 'depthwise' is true, every channel is only combined with
// itself, and the weights don't have input channels.
// The 'channel_entries' contain, for every output channel, three little-endian
// 32-bit integers: a bias, a multiplier and a shift. An output value is
// ((sum + bias) * multiplier >> shift) + zero_point, rounded and clamped to
// a byte.
//
// The 'scratch' is working memory for the fast versions. Its content doesn't
// matter, and it can be empty.
PRIMITIVE(conv2d) {
  ARGS(MutableBlob, destination, Blob, source, MutableBlob, scratch, int, width, int, height,
       Blob, weights, Blob, channel_entries, int, kernel, int, stride, int, padding,
       bool, depthwise, int, zero_point, int, from, int, to);
  if (!(1 <= width && width <= MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  if (!(1 <= height && height <= MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  if (!(1 <= kernel && kernel <= MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!(1 <= stride && stride <= MAX_KERNEL)) FAIL(INVALID_ARGUMENT);
  if (!(0 <= padding && padding < kernel)) FAIL(INVALID_ARGUMENT);
  if (!(0 <= zero_point && zero_point <= 255)) FAIL(INVALID_ARGUMENT);
  if (width + 2 * padding < kernel || height + 2 * padding < kernel) FAIL(INVALID_ARGUMENT);
  int out_width = (width + 2 * padding - kernel) / stride + 1;
  int out_height = (height + 2 * padding - kernel) / stride + 1;

  if (channel_entries.length() % CHANNEL_ENTRY_SIZE != 0) FAIL(INVALID_ARGUMENT);
  int out_channels = channel_entries.length() / CHANNEL_ENTRY_SIZE;
  if (!(1 <= out_channels && out_channels <= MAX_DIMENSION)) FAIL(INVALID_ARGUMENT);
  // The weights tell how many channels the source has.
  int weights_per_input_channel = kernel * kernel * out_channels;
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
  int first = Utils::max(0, from * stride - padding);
  int last = Utils::min(height - 1, (to - 1) * stride - padding + kernel - 1);
  if (last - first + 1 > source_lines) FAIL(OUT_OF_BOUNDS);
  // Rows that only consist of padding don't read a line.
  if (source_lines == 0) source_lines = 1;

  for (int i = 0; i < out_channels; i++) {
    Requantizer requantizer(channel_entries.address() + i * CHANNEL_ENTRY_SIZE);
    if (!requantizer.is_valid()) FAIL(INVALID_ARGUMENT);
  }

  Conv2d convolution = {
    .source = source.address(),
    .source_lines = source_lines,
    .destination = destination.address(),
    .destination_lines = destination_lines,
    .width = width,
    .height = height,
    .channels = channels,
    .weights = reinterpret_cast<const int8*>(weights.address()),
    .channel_entries = channel_entries.address(),
    .out_width = out_width,
    .out_channels = out_channels,
    .kernel = kernel,
    .stride = stride,
    .padding = padding,
    .zero_point = zero_point,
  };

  int y = from;

#ifdef TOIT_TENSOR_MAC16
  // Without enough scratch memory the loop below, which is slower, does the work.
  uint8* aligned = unvoid_cast<uint8*>(Utils::round_up(static_cast<void*>(scratch.address()), 4));
  int scratch_size = scratch.length() - (aligned - scratch.address());
  if (!depthwise) {
    while (y < to) {
      int batch = 0;
      while (batch < to - y && convolution.fast_rows_scratch(batch + 1) <= scratch_size) batch++;
      if (batch == 0) break;
      convolution.fast_rows(y, batch, aligned);
      y += batch;
    }
  } else if (kernel == 3 && convolution.depthwise_scratch() <= scratch_size) {
    convolution.fast_depthwise_rows(y, to - y, aligned);
    y = to;
  }
#else
  USE(scratch);
#endif

  for (; y < to; y++) {
    if (depthwise) {
      convolution.depthwise_row(y);
    } else {
      convolution.row(y);
    }
  }
  return process->null_object();
}

#else  // CONFIG_TOIT_TENSOR

PRIMITIVE(conv2d) {
  FAIL(UNIMPLEMENTED);
}

#endif  // CONFIG_TOIT_TENSOR

}  // namespace toit
