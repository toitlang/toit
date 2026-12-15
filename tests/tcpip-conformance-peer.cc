// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Independent Linux Ethernet/IPv4/TCP oracle. No production wire codec is used.
// Built by tcpip-tap-integration.sh with the repository's bundled JSON header.
#include <arpa/inet.h>
#include <net/if.h>
#include <netpacket/packet.h>
#include <poll.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <exception>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "../src/compiler/third_party/nlohmann/json.hpp"

using Json = nlohmann::json;
using Bytes = std::vector<uint8_t>;
using Captures = std::map<std::string, uint32_t>;
constexpr uint16_t IPV4 = 0x0800;
constexpr uint16_t CONTROL = 0x88b5;

void require(bool condition, const std::string& message) {
  if (!condition) throw std::runtime_error(message);
}

struct Timeout : std::runtime_error {
  Timeout() : std::runtime_error("missing SUT transmission") {}
};

void keys(const Json& value, std::set<std::string> required,
          std::set<std::string> optional = {}) {
  require(value.is_object(), "expected object");
  for (const auto& key : required) require(value.contains(key), "missing key: " + key);
  for (auto it = value.begin(); it != value.end(); ++it) {
    require(required.count(it.key()) || optional.count(it.key()), "unknown key: " + it.key());
  }
}

int64_t integer(const Json& value, int64_t minimum = INT64_MIN, int64_t maximum = INT64_MAX) {
  require(value.is_number_integer(), "expected integer");
  if (value.is_number_unsigned()) {
    require(value.get<uint64_t>() <= static_cast<uint64_t>(INT64_MAX), "integer overflow");
  }
  auto result = value.get<int64_t>();
  require(minimum <= result && result <= maximum, "integer out of range");
  return result;
}

std::string string(const Json& value, bool allow_empty = false) {
  require(value.is_string(), "expected string");
  auto result = value.get<std::string>();
  require(allow_empty || !result.empty(), "empty string");
  return result;
}

Bytes unhex(const Json& value) {
  auto input = string(value, true);
  require(input.size() % 2 == 0, "odd hexadecimal length");
  Bytes result;
  auto digit = [](char c) -> unsigned {
    if ('0' <= c && c <= '9') return c - '0';
    if ('a' <= c && c <= 'f') return c - 'a' + 10;
    if ('A' <= c && c <= 'F') return c - 'A' + 10;
    throw std::runtime_error("invalid hexadecimal digit");
  };
  for (size_t i = 0; i < input.size(); i += 2) {
    result.push_back((digit(input[i]) << 4) | digit(input[i + 1]));
  }
  return result;
}

Bytes ip_address(const Json& value) {
  Bytes result(4);
  require(inet_pton(AF_INET, string(value).c_str(), result.data()) == 1, "invalid IPv4 address");
  return result;
}

uint8_t flags(const Json& names) {
  static const std::map<std::string, uint8_t> values = {
    {"fin", 1}, {"syn", 2}, {"rst", 4}, {"psh", 8}, {"ack", 16}, {"urg", 32},
  };
  require(names.is_array(), "flags must be an array");
  uint8_t result = 0;
  for (const auto& name : names) {
    auto found = values.find(string(name));
    require(found != values.end(), "unknown TCP flag");
    require(!(result & found->second), "duplicate TCP flag");
    result |= found->second;
  }
  return result;
}

void integer_spec(const Json& value, uint32_t maximum, bool can_capture,
                  std::set<std::string>& captures) {
  if (value.is_number_integer()) {
    integer(value, 0, maximum);
  } else if (value.is_object() && value.contains("capture")) {
    require(can_capture, "capture not permitted");
    keys(value, {"capture"});
    require(captures.insert(string(value.at("capture"))).second, "duplicate capture");
  } else {
    keys(value, {"ref"}, {"add"});
    require(captures.count(string(value.at("ref"))), "undefined capture");
    if (value.contains("add")) integer(value.at("add"));
  }
}

void validate_step(const Json& step, std::set<std::string>& captures) {
  require(step.is_object() && step.contains("op"), "missing operation");
  auto op = string(step.at("op"));
  if (op == "inject" || op == "expect_tx") {
    bool expect = op == "expect_tx";
    std::set<std::string> required = {"op", "source_port", "sequence", "acknowledgment", "flags", "window"};
    std::set<std::string> optional = {"mss", "urgent_pointer", "payload"};
    if (expect) {
      required.insert("destination_port");
      optional.insert("admission");
      optional.insert("tap_timeout_ms");
    } else {
      optional.insert("destination_port");
    }
    keys(step, required, optional);
    for (const auto* key : {"source_port", "destination_port"}) {
      if (!step.contains(key)) continue;
      if (expect) integer_spec(step.at(key), 0xffff, true, captures);
      else integer(step.at(key), 1, 0xffff);
      if (step.at(key).is_number_integer()) integer(step.at(key), 1, 0xffff);
    }
    integer_spec(step.at("sequence"), UINT32_MAX, expect, captures);
    integer_spec(step.at("acknowledgment"), UINT32_MAX, expect, captures);
    flags(step.at("flags"));
    integer(step.at("window"), 0, 0xffff);
    if (step.contains("mss")) integer(step.at("mss"), 1, 0xffff);
    if (step.contains("urgent_pointer")) integer(step.at("urgent_pointer"), 0, 0xffff);
    if (step.contains("payload")) unhex(step.at("payload"));
    if (expect) {
      auto admission = string(step.value("admission", Json("none")));
      require(admission == "none" || admission == "accept" || admission == "accept_drop", "invalid admission");
      if (step.contains("tap_timeout_ms")) integer(step.at("tap_timeout_ms"), 1, 60000);
    }
  } else if (op == "inject_icmp_error") {
    keys(step, {"op", "icmp_type", "icmp_code"}, {"next_hop_mtu"});
    auto type = integer(step.at("icmp_type"), 0, 0xff);
    auto code = integer(step.at("icmp_code"), 0, 0xff);
    require(type == 3 || type == 11 || type == 12, "unsupported ICMP type");
    require((type == 3 && code <= 15) || (type == 11 && code <= 1) ||
            (type == 12 && code <= 2), "unsupported ICMP code");
    if (step.contains("next_hop_mtu")) {
      require(type == 3 && code == 4, "unexpected next-hop MTU");
      integer(step.at("next_hop_mtu"), 68, 0xffff);
    }
  } else if (op == "expect_event") {
    auto kind = string(step.at("kind"));
    if (kind == "network_error") {
      keys(step, {"op", "kind", "source_port", "icmp_type", "icmp_code", "quoted_sequence"},
           {"next_hop_mtu"});
      integer(step.at("source_port"), 1, 0xffff);
      auto type = integer(step.at("icmp_type"), 0, 0xff);
      auto code = integer(step.at("icmp_code"), 0, 0xff);
      require(type == 3 || type == 11 || type == 12, "unsupported ICMP type");
      require((type == 3 && code <= 15) || (type == 11 && code <= 1) ||
              (type == 12 && code <= 2), "unsupported ICMP code");
      const auto& quoted_sequence = step.at("quoted_sequence");
      integer_spec(quoted_sequence, UINT32_MAX, false, captures);
      require(!quoted_sequence.is_object() || quoted_sequence.at("ref") == "server_isn",
              "unsupported network-error sequence reference");
      if (step.contains("next_hop_mtu")) {
        require(type == 3 && code == 4, "unexpected next-hop MTU");
        integer(step.at("next_hop_mtu"), 68, 0xffff);
      }
    } else if (kind == "closed") {
      keys(step, {"op", "kind", "reason"});
      string(step.at("reason"));
    }
    else {
      keys(step, {"op", "kind"}, {"reason"});
      require(kind == "acceptable" || kind == "readable" || kind == "writable" || kind == "eof", "unknown event");
      require(!step.contains("reason"), "reason only permitted for closure");
    }
  } else if (op == "accept") {
    keys(step, {"op", "as"}, {"source_port"});
    require(step.at("as") == "connection", "unknown accepted handle");
    if (step.contains("source_port")) integer(step.at("source_port"), 1, 0xffff);
  } else if (op == "write" || op == "read") {
    keys(step, {"op", "source_port", "payload"});
    integer(step.at("source_port"), 1, 0xffff);
    auto payload = unhex(step.at("payload"));
    require(!payload.empty() && payload.size() <= 4096, "invalid write length");
  } else if (op == "close_write" || op == "abort") {
    keys(step, {"op", "source_port"});
    integer(step.at("source_port"), 1, 0xffff);
  } else if (op == "advance") {
    keys(step, {"op", "to_us"});
    integer(step.at("to_us"), 0);
  } else if (op == "expect_quiet") {
    keys(step, {"op"}, {"until_us", "tap_ms"});
    if (step.contains("until_us")) integer(step.at("until_us"), 0);
    if (step.contains("tap_ms")) integer(step.at("tap_ms"), 0, 60000);
  } else if (op == "assert") {
    keys(step, {"op", "target", "equals"});
    auto target = string(step.at("target"));
    if (target == "connection.state") string(step.at("equals"));
    else {
      require(target == "stack.tcp_connection_count" || target == "connection.receive_window" ||
              target == "connection.send_mss", "unknown assertion target");
      integer(step.at("equals"), 0);
    }
  } else throw std::runtime_error("unknown scenario operation");
}

void validate_document(const Json& document) {
  keys(document, {"version", "fixture", "scenarios"});
  require(integer(document.at("version")) == 1, "unsupported version");
  const auto& fixture = document.at("fixture");
  keys(fixture, {"sut_mac", "sut_ip", "peer_mac", "peer_ip", "prefix_length", "mtu",
                 "listen_port", "server_isn", "server_isn_step", "receive_capacity",
                 "delayed_ack_us", "challenge_ack_burst", "challenge_ack_refill_us", "expected_server"});
  for (const auto* key : {"sut_mac", "peer_mac"}) require(unhex(fixture.at(key)).size() == 6, "invalid MAC");
  ip_address(fixture.at("sut_ip"));
  ip_address(fixture.at("peer_ip"));
  integer(fixture.at("prefix_length"), 0, 32);
  integer(fixture.at("mtu"), 68, 0xffff);
  integer(fixture.at("listen_port"), 1, 0xffff);
  integer(fixture.at("server_isn"), 0, UINT32_MAX);
  integer(fixture.at("server_isn_step"), 1, UINT32_MAX);
  integer(fixture.at("receive_capacity"), 1, 0xffff);
  integer(fixture.at("delayed_ack_us"), 0, 499999);
  integer(fixture.at("challenge_ack_burst"), 1, 64);
  integer(fixture.at("challenge_ack_refill_us"), 1000, UINT32_MAX);
  const auto& expected = fixture.at("expected_server");
  require(expected.is_array() && !expected.empty(), "empty expected server");
  std::set<int64_t> ports;
  bool has_close = false;
  for (const auto& entry : expected) {
    keys(entry, {"source_port", "accepted", "readable", "reset_closed"}, {"writable", "eof", "graceful_closed", "aborted"});
    require(ports.insert(integer(entry.at("source_port"), 1, 0xffff)).second, "duplicate port");
    auto accepted = integer(entry.at("accepted"), 0);
    integer(entry.at("readable"), 0);
    integer(entry.value("writable", Json(0)), 0);
    integer(entry.value("eof", Json(0)), 0);
    auto resets = integer(entry.at("reset_closed"), 0);
    auto graceful = integer(entry.value("graceful_closed", Json(0)), 0);
    auto aborted = integer(entry.value("aborted", Json(0)), 0);
    require(graceful <= accepted && aborted <= accepted - graceful &&
            resets == accepted - graceful - aborted, "unbalanced acceptance/close totals");
    has_close |= accepted != 0;
  }
  require(has_close, "missing terminal close");
  const auto& scenarios = document.at("scenarios");
  require(scenarios.is_array() && !scenarios.empty(), "empty scenarios");
  std::set<std::string> names;
  for (const auto& scenario : scenarios) {
    keys(scenario, {"name", "steps"});
    require(names.insert(string(scenario.at("name"))).second, "duplicate scenario");
    const auto& steps = scenario.at("steps");
    require(steps.is_array() && !steps.empty(), "empty steps");
    std::set<std::string> captures;
    Json accepted_port;
    bool preceding_admitted_transmission = false;
    for (const auto& step : steps) {
      validate_step(step, captures);
      auto op = string(step.at("op"));
      if (op == "inject_icmp_error")
        require(preceding_admitted_transmission,
                "ICMP error requires preceding admitted transmission");
      if (step.at("op") == "accept") accepted_port = step.value("source_port", Json());
      else if (step.at("op") == "expect_event" && step.at("kind") == "closed") accepted_port = Json();
      else if (step.at("op") == "expect_event" && step.at("kind") == "network_error")
        require(step.at("source_port") == accepted_port, "network error without matching handle");
      else if (step.at("op") == "write" || step.at("op") == "read" ||
               step.at("op") == "close_write" || step.at("op") == "abort")
        require(step.at("source_port") == accepted_port, "command without matching handle");
      if (step.at("op") == "abort") accepted_port = Json();
      preceding_admitted_transmission = op == "expect_tx" &&
          string(step.value("admission", Json("none"))) == "accept";
    }
  }
}

uint32_t resolve(const Json& value, const Captures& captures) {
  if (value.is_number_integer()) return integer(value, 0, UINT32_MAX);
  keys(value, {"ref"}, {"add"});
  auto found = captures.find(string(value.at("ref")));
  require(found != captures.end(), "missing capture");
  return found->second + static_cast<uint32_t>(integer(value.value("add", Json(0))));
}

void expect_capture(const Json& value, uint32_t actual, Captures& captures, const std::string& label) {
  if (value.is_object() && value.contains("capture")) {
    require(captures.emplace(string(value.at("capture")), actual).second, "duplicate capture");
  } else require(resolve(value, captures) == actual, "unexpected " + label);
}

Bytes slice(const Bytes& bytes, size_t start, size_t end) {
  require(start <= end && end <= bytes.size(), "byte range out of bounds");
  return Bytes(bytes.begin() + start, bytes.begin() + end);
}

void append(Bytes& target, const Bytes& source) { target.insert(target.end(), source.begin(), source.end()); }
void put16(Bytes& bytes, size_t offset, uint16_t value) {
  bytes.at(offset) = value >> 8;
  bytes.at(offset + 1) = value;
}
void put32(Bytes& bytes, size_t offset, uint32_t value) {
  put16(bytes, offset, value >> 16);
  put16(bytes, offset + 2, value);
}
uint16_t get16(const Bytes& bytes, size_t offset) { return (bytes.at(offset) << 8) | bytes.at(offset + 1); }
uint32_t get32(const Bytes& bytes, size_t offset) { return (uint32_t(get16(bytes, offset)) << 16) | get16(bytes, offset + 2); }
void little(Bytes& bytes, uint32_t value, size_t count = 4) {
  while (count--) { bytes.push_back(value & 0xff); value >>= 8; }
}

uint16_t checksum(const Bytes& bytes) {
  uint32_t sum = 0;
  for (size_t i = 0; i < bytes.size(); i += 2) {
    sum += (bytes[i] << 8) | (i + 1 < bytes.size() ? bytes[i + 1] : 0);
  }
  while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
  return ~sum;
}

Bytes control_frame(const Bytes& destination, const Bytes& source, uint32_t scenario,
                    uint32_t step, bool reply = false) {
  Bytes result = destination;
  append(result, source);
  append(result, {0x88, 0xb5, 'T', 'O', 'I', 'T', 'T', 'E', 'S', 'T'});
  result.resize(60);
  put32(result, 22, scenario);
  put32(result, 26, step);
  result[30] = reply ? 2 : 1;
  return result;
}

Bytes completion_frame(const Bytes& destination, const Bytes& source) {
  auto result = control_frame(destination, source, UINT32_MAX, UINT32_MAX);
  result[30] = 3;
  return result;
}

int64_t monotonic_us() {
  return std::chrono::duration_cast<std::chrono::microseconds>(
      std::chrono::steady_clock::now().time_since_epoch()).count();
}

class Descriptor {
 public:
  explicit Descriptor(int fd) : fd_(fd) { require(fd >= 0, std::strerror(errno)); }
  ~Descriptor() { close(fd_); }
  Descriptor(const Descriptor&) = delete;
  Descriptor& operator=(const Descriptor&) = delete;
  int get() const { return fd_; }
 private:
  int fd_;
};

class Trace {
 public:
  struct Record { int64_t nanoseconds; size_t original_length; Bytes frame; };
  std::deque<Record> frames;
  size_t retained_bytes = 0;
  size_t evicted_frames = 0;
  explicit Trace(size_t maximum_frames = 1024, size_t maximum_bytes = 2 * 1024 * 1024,
                 size_t snaplen = 65535)
      : maximum_frames_(maximum_frames), maximum_bytes_(maximum_bytes), snaplen_(snaplen) {
    require(maximum_frames && snaplen && snaplen <= maximum_bytes && snaplen <= UINT32_MAX, "invalid capture limits");
  }
  void record(const Bytes& frame, int64_t ns = -1) {
    if (ns < 0) ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    auto captured = slice(frame, 0, std::min(frame.size(), snaplen_));
    while (!frames.empty() && (frames.size() >= maximum_frames_ || retained_bytes + captured.size() > maximum_bytes_)) {
      retained_bytes -= frames.front().frame.size();
      frames.pop_front();
      ++evicted_frames;
    }
    retained_bytes += captured.size();
    frames.push_back({ns, frame.size(), std::move(captured)});
  }
  Bytes encode() const {
    Bytes result;
    little(result, 0xa1b2c3d4);
    little(result, 2, 2);
    little(result, 4, 2);
    little(result, 0);
    little(result, 0);
    little(result, snaplen_);
    little(result, 1);
    for (const auto& record : frames) {
      little(result, record.nanoseconds / 1000000000);
      little(result, (record.nanoseconds % 1000000000) / 1000);
      little(result, record.frame.size());
      little(result, record.original_length);
      append(result, record.frame);
    }
    return result;
  }
  void write(const std::string& path) const {
    Descriptor output(open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600));
    auto bytes = encode();
    size_t offset = 0;
    while (offset < bytes.size()) {
      auto count = ::write(output.get(), bytes.data() + offset, bytes.size() - offset);
      if (count < 0 && errno == EINTR) continue;
      require(count > 0, "PCAP write failed");
      offset += count;
    }
  }
 private:
  size_t maximum_frames_, maximum_bytes_, snaplen_;
};

struct ReceivedFrame {
  Bytes frame;
  bool outgoing;
};

class FrameIO {
 public:
  virtual ~FrameIO() = default;
  virtual void send(const Bytes& frame) = 0;
  virtual ReceivedFrame receive(int64_t deadline) = 0;
};

class PacketIO : public FrameIO {
 public:
  explicit PacketIO(const std::string& interface)
      : socket_(socket(AF_PACKET, SOCK_RAW | SOCK_CLOEXEC, htons(3))) {
    sockaddr_ll address{};
    address.sll_family = AF_PACKET;
    address.sll_protocol = htons(3);
    address.sll_ifindex = if_nametoindex(interface.c_str());
    require(address.sll_ifindex != 0, "unknown interface");
    require(bind(socket_.get(), reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0, "packet socket bind failed");
  }
  void send(const Bytes& frame) override {
    ssize_t count;
    do { count = ::send(socket_.get(), frame.data(), frame.size(), 0); } while (count < 0 && errno == EINTR);
    require(count == static_cast<ssize_t>(frame.size()), "packet send failed");
  }
  ReceivedFrame receive(int64_t deadline) override {
    while (true) {
      auto remaining = deadline - monotonic_us();
      if (remaining <= 0) throw Timeout();
      pollfd descriptor{socket_.get(), POLLIN, 0};
      int ready = poll(&descriptor, 1, (remaining + 999) / 1000);
      if (ready < 0 && errno == EINTR) continue;
      require(ready >= 0, "packet poll failed");
      if (!ready) throw Timeout();
      require(!(descriptor.revents & (POLLERR | POLLHUP | POLLNVAL)), "packet socket closed");
      Bytes result(65535);
      sockaddr_ll address{};
      socklen_t address_size = sizeof(address);
      auto count = recvfrom(socket_.get(), result.data(), result.size(), MSG_DONTWAIT,
                            reinterpret_cast<sockaddr*>(&address), &address_size);
      if (count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
      require(count >= 0, "packet receive failed");
      result.resize(count);
      return {std::move(result), address.sll_pkttype == PACKET_OUTGOING};
    }
  }
 private:
  Descriptor socket_;
};

class Peer {
 public:
  Bytes sut_mac, peer_mac, sut_ip, peer_ip;
  Peer(FrameIO& io, const Json& fixture, Trace& trace,
       std::function<int64_t()> now = monotonic_us)
      : sut_mac(unhex(fixture.at("sut_mac"))), peer_mac(unhex(fixture.at("peer_mac"))),
        sut_ip(ip_address(fixture.at("sut_ip"))), peer_ip(ip_address(fixture.at("peer_ip"))),
        io_(io), trace_(trace), now_(std::move(now)), listen_port_(fixture.at("listen_port")) {}
  // Prime the passive neighbor cache before checking TCP transmissions.
  void announce_neighbor() {
    Bytes frame = sut_mac;
    append(frame, peer_mac);
    append(frame, {8, 6, 0, 1, 8, 0, 6, 4, 0, 2});
    append(frame, peer_mac);
    append(frame, peer_ip);
    append(frame, sut_mac);
    append(frame, sut_ip);
    frame.resize(60);
    send(frame);
  }
  void command(size_t scenario, size_t step) {
    auto frame = control_frame(sut_mac, peer_mac, scenario, step);
    auto expected = control_frame(peer_mac, sut_mac, scenario, step, true);
    send(frame);
    require(receive_frame(now_() + 1000000) == expected, "unexpected frame before command acknowledgment");
  }
  Bytes receive_frame(int64_t deadline) {
    while (true) {
      if (now_() >= deadline) throw Timeout();
      auto received = io_.receive(deadline);
      auto& frame = received.frame;
      trace_.record(frame);
      // Packet sockets observe our own injections too. Direction metadata is
      // authoritative; every TAP-originated frame must be validated even if
      // its mutable Ethernet source/destination fields are malformed.
      if (!received.outgoing) return frame;
    }
  }
  void inject(const Json& step, const Captures& captures) {
    Bytes tcp(step.contains("mss") ? 24 : 20);
    put16(tcp, 0, step.at("source_port"));
    put16(tcp, 2, step.value("destination_port", listen_port_));
    put32(tcp, 4, resolve(step.at("sequence"), captures));
    put32(tcp, 8, resolve(step.at("acknowledgment"), captures));
    tcp[12] = (tcp.size() / 4) << 4;
    tcp[13] = flags(step.at("flags"));
    put16(tcp, 14, step.at("window"));
    put16(tcp, 18, step.value("urgent_pointer", 0));
    if (step.contains("mss")) { tcp[20] = 2; tcp[21] = 4; put16(tcp, 22, step.at("mss")); }
    append(tcp, unhex(step.value("payload", Json(""))));
    require(tcp.size() <= 65515, "TCP segment too large");
    put16(tcp, 16, checksum(pseudo(peer_ip, sut_ip, tcp)));
    Bytes ip(20);
    ip[0] = 0x45;
    put16(ip, 2, 20 + tcp.size());
    put16(ip, 4, identification_++);
    ip[8] = 64;
    ip[9] = 6;
    std::copy(peer_ip.begin(), peer_ip.end(), ip.begin() + 12);
    std::copy(sut_ip.begin(), sut_ip.end(), ip.begin() + 16);
    put16(ip, 10, checksum(ip));
    Bytes frame = sut_mac;
    append(frame, peer_mac);
    append(frame, {8, 0});
    append(frame, ip);
    append(frame, tcp);
    send(frame);
  }
  void inject_icmp_error(const Json& step) {
    require(last_tcp_quote_.size() == 28, "missing validated TCP quote");
    Bytes icmp(8);
    icmp[0] = integer(step.at("icmp_type"), 0, 0xff);
    icmp[1] = integer(step.at("icmp_code"), 0, 0xff);
    if (step.contains("next_hop_mtu")) put16(icmp, 6, step.at("next_hop_mtu"));
    append(icmp, last_tcp_quote_);
    last_tcp_quote_.clear();
    put16(icmp, 2, checksum(icmp));
    Bytes ip(20);
    ip[0] = 0x45;
    put16(ip, 2, 20 + icmp.size());
    put16(ip, 4, identification_++);
    ip[8] = 64;
    ip[9] = 1;
    std::copy(peer_ip.begin(), peer_ip.end(), ip.begin() + 12);
    std::copy(sut_ip.begin(), sut_ip.end(), ip.begin() + 16);
    put16(ip, 10, checksum(ip));
    Bytes frame = sut_mac;
    append(frame, peer_mac);
    append(frame, {8, 0});
    append(frame, ip);
    append(frame, icmp);
    send(frame);
  }
  Json receive_tcp(int64_t duration_us) {
    auto deadline = now_() + duration_us;
    while (true) {
      auto frame = receive_frame(deadline);
      require(frame.size() >= 14, "truncated Ethernet transmission from SUT");
      require(slice(frame, 0, 6) == peer_mac && slice(frame, 6, 12) == sut_mac,
              "invalid Ethernet envelope from SUT");
      auto type = get16(frame, 12);
      require(type != CONTROL, "unexpected control reply while expecting TCP");
      require(type == IPV4, "unexpected EtherType from SUT");
      auto ip = slice(frame, 14, frame.size());
      require(ip.size() >= 20, "truncated IPv4 transmission from SUT");
      require(ip[0] >> 4 == 4, "invalid IP version from SUT");
      size_t header_length = (ip[0] & 15) * 4;
      size_t total_length = get16(ip, 2);
      require(ip.size() >= total_length && header_length == 20 && total_length >= header_length + 20 &&
              ip[9] == 6 && slice(ip, 12, 16) == sut_ip && slice(ip, 16, 20) == peer_ip,
              "invalid IPv4 envelope from SUT");
      require(get16(ip, 6) == 0x4000,
              "TCP transmission from SUT does not have exact IPv4 DF flags");
      require(checksum(slice(ip, 0, header_length)) == 0, "invalid IPv4 checksum from SUT");
      auto tcp = slice(ip, header_length, total_length);
      require(checksum(pseudo(sut_ip, peer_ip, tcp)) == 0, "invalid TCP checksum from SUT");
      size_t tcp_header = (tcp[12] >> 4) * 4;
      require(!(tcp[12] & 15), "reserved TCP bits set by SUT");
      require(tcp_header >= 20 && tcp_header <= tcp.size(), "invalid TCP data offset from SUT");
      Json options = Json::array();
      bool mss_seen = false;
      for (size_t cursor = 20; cursor < tcp_header;) {
        uint8_t kind = tcp[cursor];
        if (kind == 0) {
          require(std::all_of(tcp.begin() + cursor + 1, tcp.begin() + tcp_header,
                              [](uint8_t b) { return b == 0; }), "nonzero TCP option padding");
          break;
        }
        if (kind == 1) { options.push_back({"nop"}); ++cursor; continue; }
        require(cursor + 2 <= tcp_header, "truncated TCP option");
        size_t length = tcp[cursor + 1];
        require(length >= 2 && cursor + length <= tcp_header, "invalid TCP option length");
        if (kind == 2) {
          require(length == 4 && !mss_seen, "invalid or duplicate MSS option");
          mss_seen = true;
          options.push_back({"mss", get16(tcp, cursor + 2)});
        } else options.push_back({"unknown", kind, slice(tcp, cursor + 2, cursor + length)});
        cursor += length;
      }
      return {{"source_port", get16(tcp, 0)}, {"destination_port", get16(tcp, 2)},
              {"sequence", get32(tcp, 4)}, {"acknowledgment", get32(tcp, 8)},
              {"flags", tcp[13]}, {"window", get16(tcp, 14)}, {"urgent_pointer", get16(tcp, 18)},
              {"header_length", tcp_header}, {"options", options}, {"payload", slice(tcp, tcp_header, tcp.size())},
              {"quote", slice(ip, 0, 28)}};
    }
  }
  void expect_transmission(const Json& step, Captures& captures) {
    auto packet = receive_tcp(step.value("tap_timeout_ms", 1000) * int64_t(1000));
    for (const auto* key : {"source_port", "destination_port", "sequence", "acknowledgment"}) {
      expect_capture(step.at(key), packet.at(key), captures, key);
    }
    require(packet.at("window") == step.at("window"), "unexpected TCP window");
    require(packet.at("flags") == flags(step.at("flags")), "unexpected TCP flags");
    require(packet.at("urgent_pointer") == step.value("urgent_pointer", 0), "unexpected urgent pointer");
    Json options = Json::array();
    if (step.contains("mss")) options.push_back({"mss", step.at("mss")});
    require(packet.at("header_length") == (step.contains("mss") ? 24 : 20), "unexpected TCP header length");
    require(packet.at("options") == options, "unexpected TCP options");
    require(packet.at("payload") == Json(unhex(step.value("payload", Json("")))), "unexpected TCP payload");
    last_tcp_quote_.clear();
    if (string(step.value("admission", Json("none"))) == "accept")
      last_tcp_quote_ = packet.at("quote").get<Bytes>();
  }
  void expect_quiet(const Json& step) {
    int64_t duration = step.value("tap_ms", 0) * int64_t(1000);
    if (!duration) return;
    try { receive_tcp(duration); } catch (const Timeout&) { return; }
    throw std::runtime_error("unexpected TCP transmission while quiet");
  }
  void expect_completion() {
    auto expected = completion_frame(peer_mac, sut_mac);
    require(receive_frame(now_() + 1000000) == expected,
            "unexpected frame before conformance completion");
  }
 private:
  void send(const Bytes& frame) { io_.send(frame); trace_.record(frame); }
  static Bytes pseudo(const Bytes& source, const Bytes& destination, const Bytes& tcp) {
    Bytes result = source;
    append(result, destination);
    append(result, {0, 6, uint8_t(tcp.size() >> 8), uint8_t(tcp.size())});
    append(result, tcp);
    return result;
  }
  FrameIO& io_;
  Trace& trace_;
  std::function<int64_t()> now_;
  uint16_t listen_port_;
  uint16_t identification_ = 1;
  Bytes last_tcp_quote_;
};

Json read_json(const std::string& path) {
  std::ifstream input(path);
  require(input.good(), "cannot open " + path);
  Json result;
  input >> result;
  return result;
}

void run_scenarios(Peer& peer, const Json& document, Trace& trace, const std::string& pcap,
                   std::ostream& diagnostics = std::cerr) {
  std::string location = "before first scenario";
  std::exception_ptr failure;
  try {
    const auto& scenarios = document.at("scenarios");
    for (size_t i = 0; i < scenarios.size(); ++i) {
      Captures captures;
      const auto& scenario = scenarios[i];
      const auto& steps = scenario.at("steps");
      for (size_t j = 0; j < steps.size(); ++j) {
        const auto& step = steps[j];
        auto op = string(step.at("op"));
        location = string(scenario.at("name")) + " step " + std::to_string(j + 1) + " (" + op + ")";
        if (op == "inject") peer.inject(step, captures);
        else if (op == "inject_icmp_error") peer.inject_icmp_error(step);
        else if (op == "write" || op == "read" || op == "close_write" || op == "abort") peer.command(i, j);
        else if (op == "expect_tx") peer.expect_transmission(step, captures);
        else if (op == "expect_quiet") peer.expect_quiet(step);
      }
    }
    location = "final conformance completion barrier";
    peer.expect_completion();
  } catch (...) {
    failure = std::current_exception();
    diagnostics << "TCP conformance failure at " << location << '\n';
  }
  if (!pcap.empty()) {
    try {
      trace.write(pcap);
      diagnostics << "PCAP: " << pcap << " (" << trace.frames.size() << " frames, "
                  << trace.evicted_frames << " earlier frames evicted)\n";
    } catch (const std::exception& error) {
      if (!failure) throw;
      diagnostics << "Could not save PCAP: " << error.what() << '\n';
    }
  }
  if (failure) std::rethrow_exception(failure);
}

#include "tcpip-conformance-peer-checks.h"

int main(int argc, char** argv) {
  try {
    if (argc == 4 && std::string(argv[1]) == "--self-test") {
      self_test(read_json(argv[2]), read_json(argv[3]));
      return 0;
    }
    require(argc == 3 || (argc == 5 && std::string(argv[3]) == "--pcap"),
            "usage: tcpip-conformance-peer INTERFACE SCENARIOS [--pcap FILE]\n"
            "       tcpip-conformance-peer --self-test SCENARIOS INVALID");
    auto document = read_json(argv[2]);
    validate_document(document);
    Trace trace;
    PacketIO io(argv[1]);
    Peer peer(io, document.at("fixture"), trace);
    peer.announce_neighbor();
    run_scenarios(peer, document, trace, argc == 5 ? argv[4] : "");
    std::cout << "TCPIP_CONFORMANCE_PEER_PASS\n";
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
