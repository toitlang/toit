// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Included only by the standalone test peer; tests the same production oracle
// classes through a fake frame transport, without using the SUT's codecs.
#include <sstream>

template <typename Function>
void fails(Function action, const std::string& message = "") {
  bool failed = false;
  try { action(); }
  catch (const std::exception& error) {
    failed = true;
    require(std::string(error.what()).find(message) != std::string::npos,
            "wrong failure: " + std::string(error.what()));
  }
  require(failed, "expected failure did not occur");
}

void mutate(Json& document, const Json& mutation) {
  keys(mutation, {"op", "path"}, {"value"});
  const auto& path = mutation.at("path");
  require(path.is_array() && !path.empty(), "empty mutation path");
  Json* target = &document;
  for (size_t i = 0; i + 1 < path.size(); ++i) {
    target = path[i].is_string() ? &target->at(string(path[i]))
                                : &target->at(integer(path[i], 0));
  }
  const auto& key = path.back();
  if (mutation.at("op") == "set") {
    if (key.is_string()) (*target)[string(key)] = mutation.at("value");
    else target->at(integer(key, 0)) = mutation.at("value");
  } else if (mutation.at("op") == "delete") {
    if (key.is_string()) require(target->erase(string(key)) == 1, "missing mutation key");
    else target->erase(target->begin() + integer(key, 0));
  } else throw std::runtime_error("unknown mutation operation");
}

class FakeIO : public FrameIO {
 public:
  std::deque<Bytes> incoming;
  std::deque<bool> outgoing;
  std::vector<Bytes> sent;
  int receive_count = 0;
  void send(const Bytes& frame) override { sent.push_back(frame); }
  ReceivedFrame receive(int64_t) override {
    ++receive_count;
    if (incoming.empty()) throw Timeout();
    auto result = incoming.front();
    incoming.pop_front();
    bool result_outgoing = false;
    if (!outgoing.empty()) {
      result_outgoing = outgoing.front();
      outgoing.pop_front();
    }
    return {std::move(result), result_outgoing};
  }
};

class TemporaryDirectory {
 public:
  TemporaryDirectory() {
    char name[] = "/tmp/toit-tcp-peer-XXXXXX";
    auto created = mkdtemp(name);
    require(created, "cannot create test directory");
    path = created;
  }
  ~TemporaryDirectory() {
    // Only these two test-owned files can have been created here.
    unlink((path + "/trace.pcap").c_str());
    unlink((path + "/failure.pcap").c_str());
    rmdir(path.c_str());
  }
  std::string path;
};

Bytes read_bytes(const std::string& path) {
  std::ifstream input(path, std::ios::binary);
  require(input.good(), "cannot read capture");
  return Bytes(std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>());
}

void self_test(const Json& document, const Json& invalid_cases) {
  validate_document(document);
  keys(invalid_cases, {"version", "cases"});
  require(integer(invalid_cases.at("version")) == 1 && invalid_cases.at("cases").is_array(), "invalid mutation corpus");
  for (const auto& test : invalid_cases.at("cases")) {
    keys(test, {"name", "mutations"});
    auto invalid = document;
    for (const auto& mutation : test.at("mutations")) mutate(invalid, mutation);
    fails([&] { validate_document(invalid); });
  }
  std::cout << "TCPIP_CONFORMANCE_SCHEMA_PASS\n";
  const auto& fixture = document.at("fixture");

  // Golden control bytes and exact acknowledgments. Outgoing observations
  // are captured but never mistaken for the SUT's acknowledgment.
  {
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    auto request = control_frame(peer.sut_mac, peer.peer_mac, 7, 6);
    require(request == unhex("02000000000202000000000988b5544f495454455354000000070000000601"
                             "0000000000000000000000000000000000000000000000000000000000"), "control golden mismatch");
    auto reply = control_frame(peer.peer_mac, peer.sut_mac, 7, 6, true);
    auto completion = completion_frame(peer.peer_mac, peer.sut_mac);
    require(completion == unhex("02000000000902000000000288b5544f495454455354ffffffffffffffff03"
                                "0000000000000000000000000000000000000000000000000000000000"),
            "completion golden mismatch");
    io.incoming = {request, reply};
    io.outgoing = {true, false};
    peer.command(7, 6);
    require(io.sent == std::vector<Bytes>{request} && io.receive_count == 2 && trace.frames.back().frame == reply,
            "control reply was not matched/captured");
  }

  // Direction metadata, rather than mutable Ethernet fields, determines
  // whether a frame came from the peer or the TAP. Every TAP-originated
  // frame must have a valid SUT Ethernet envelope and EtherType.
  {
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    auto wrong_destination = completion_frame(peer.peer_mac, peer.sut_mac);
    wrong_destination[0] ^= 1;
    io.incoming = {wrong_destination};
    fails([&] { peer.expect_quiet({{"tap_ms", 1}}); }, "invalid Ethernet envelope");

    auto wrong_source = completion_frame(peer.peer_mac, peer.sut_mac);
    wrong_source[6] ^= 1;
    io.incoming = {wrong_source};
    fails([&] { peer.expect_quiet({{"tap_ms", 1}}); }, "invalid Ethernet envelope");

    auto arp = completion_frame(peer.peer_mac, peer.sut_mac);
    arp[12] = 8;
    arp[13] = 6;
    io.incoming = {arp};
    fails([&] { peer.expect_quiet({{"tap_ms", 1}}); }, "unexpected EtherType");

    // An outgoing observation with the same malformed bytes is our own
    // traffic and is ignored solely because the packet metadata says so.
    io.incoming = {wrong_source};
    io.outgoing = {true};
    peer.expect_quiet({{"tap_ms", 1}});
  }

  // Success is ordered after all SUT effects. A surplus candidate frame must
  // fail before the final server completion marker can be consumed.
  {
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    auto completion = completion_frame(peer.peer_mac, peer.sut_mac);
    auto surplus = completion;
    surplus[12] = 8;
    surplus[13] = 0;
    io.incoming = {surplus, completion};
    fails([&] { peer.expect_completion(); }, "before conformance completion");
    peer.expect_completion();
  }

  // A control wait must not hide malformed replies or TCP output.
  {
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    auto reply = control_frame(peer.peer_mac, peer.sut_mac, 7, 6, true);
    auto wrong_index = reply;
    put32(wrong_index, 26, 10);
    auto extra = reply;
    extra.push_back(0);
    auto ip = peer.peer_mac;
    append(ip, peer.sut_mac);
    append(ip, {8, 0});
    ip.resize(54);
    for (const auto& frame : {wrong_index, slice(reply, 0, 59), extra, ip}) {
      io.incoming = {frame};
      fails([&] { peer.command(7, 6); }, "before command acknowledgment");
      require(trace.frames.back().frame == frame, "failure frame not captured");
    }
    io.incoming = {reply};
    fails([&] { peer.receive_tcp(1000000); }, "unexpected control reply");
    fails([&] { peer.command(7, 6); }, "missing SUT transmission");
  }

  // Truncated SUT envelopes fail, rather than being silently filtered.
  {
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    auto truncated = peer.peer_mac;
    append(truncated, peer.sut_mac);
    io.incoming = {truncated};
    fails([&] { peer.receive_tcp(1000000); }, "truncated Ethernet");
    append(truncated, {8, 0});
    truncated.resize(24);
    io.incoming = {truncated};
    fails([&] { peer.receive_tcp(1000000); }, "truncated IPv4");
    require(trace.frames.back().frame == truncated, "truncated frame not captured");
  }

  // Unrelated traffic cannot extend the original control deadline.
  {
    FakeIO io;
    Trace trace;
    std::deque<int64_t> clock = {100000000, 100200000, 100600000, 101200000};
    Peer peer(io, fixture, trace, [&] {
      require(!clock.empty(), "unexpected clock read");
      auto now = clock.front(); clock.pop_front(); return now;
    });
    io.incoming = {Bytes(60), Bytes(60), Bytes(60)};
    io.outgoing = {true, true, true};
    fails([&] { peer.command(7, 6); }, "missing SUT transmission");
    require(io.receive_count == 2 && trace.frames.size() == 3, "deadline extended by unrelated traffic");
  }

  TemporaryDirectory temporary;
  {
    Trace trace(1024, 2 * 1024 * 1024, 4);
    auto original = unhex("010203040506");
    trace.record(original, 2123456789);
    original[0] = 99;
    auto golden = unhex("d4c3b2a10200040000000000000000000400000001000000"
                        "0200000040e20100040000000600000001020304");
    require(trace.encode() == golden, "PCAP golden mismatch or mutable capture");
    auto path = temporary.path + "/trace.pcap";
    trace.write(path);
    require(read_bytes(path) == golden, "PCAP serialization mismatch");
    fails([&] { trace.write(path); });
    require(read_bytes(path) == golden, "exclusive write corrupted old capture");
  }
  {
    Trace trace(3, 5, 4);
    for (const auto& frame : {Bytes(4, '1'), Bytes(2, '2'), Bytes(3, '3'), Bytes(), Bytes()}) {
      trace.record(frame);
      require(trace.retained_bytes <= 5 && trace.frames.size() <= 3, "capture bound exceeded");
    }
    require(trace.retained_bytes == 3 && trace.evicted_frames == 2 && trace.frames.front().frame == Bytes(3, '3'),
            "incorrect capture eviction");
  }
  {
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    peer.inject(document.at("scenarios")[0].at("steps")[0], {});
    require(trace.frames.front().frame == io.sent.front(), "injected frame not captured");
    Bytes malformed = peer.peer_mac;
    append(malformed, peer.sut_mac);
    append(malformed, {8, 0});
    malformed.resize(54);
    io.incoming = {malformed};
    fails([&] { peer.receive_tcp(1000000); }, "invalid IP version");
    require(trace.frames.back().frame == malformed, "malformed frame not captured");
  }
  {
    // The ICMP builder quotes the exact independently validated SUT bytes.
    // This fixed golden covers both checksums, addresses, lengths, and the
    // one-shot ownership rule for the retained 28-byte prefix.
    FakeIO io;
    Trace trace;
    Peer peer(io, fixture, trace);
    auto transmission = unhex(
        "02000000000902000000000208004500002a123440004006a48ec0000202c0000209"
        "1e61c00d11223344556677885018000891370000aabb");
    // Reject missing DF, reserved/MF flags and a nonzero fragment offset,
    // even when the independent IPv4 header checksum is correct.
    for (uint16_t fragmentation : {0x0000, 0xc000, 0x6000, 0x4001}) {
      auto invalid = transmission;
      put16(invalid, 20, fragmentation);
      put16(invalid, 24, 0);
      put16(invalid, 24, checksum(slice(invalid, 14, 34)));
      io.incoming = {invalid};
      fails([&] { peer.receive_tcp(1000000); }, "exact IPv4 DF flags");
    }
    io.incoming = {transmission};
    Json expected = {
      {"source_port", 7777}, {"destination_port", 49165},
      {"sequence", 0x11223344}, {"acknowledgment", 0x55667788},
      {"window", 8}, {"payload", "aabb"}, {"admission", "accept"},
    };
    expected["flags"] = Json::array({"psh", "ack"});
    Captures captures;
    peer.expect_transmission(expected, captures);
    peer.inject_icmp_error({{"icmp_type", 3}, {"icmp_code", 0}});
    auto golden = unhex(
        "020000000002020000000009080045000038000100004001f6b8c0000209c0000202"
        "0300da2a000000004500002a123440004006a48ec0000202c00002091e61c00d11223344");
    require(io.sent == std::vector<Bytes>{golden}, "ICMP error golden mismatch");
    auto outer_ip = slice(io.sent.front(), 14, 34);
    auto icmp = slice(io.sent.front(), 34, io.sent.front().size());
    require(checksum(outer_ip) == 0 && checksum(icmp) == 0,
            "invalid independent ICMP frame checksum");
    fails([&] { peer.inject_icmp_error({{"icmp_type", 3}, {"icmp_code", 0}}); },
          "missing validated TCP quote");
  }
  {
    // PacketIO's member descriptor also closes if interface lookup/bind fails
    // during construction. Compare the next available descriptor before/after.
    int before = open("/dev/null", O_RDONLY | O_CLOEXEC);
    require(before >= 0, "cannot open descriptor probe");
    close(before);
    fails([] { PacketIO io("toit-no-such-interface"); });
    Descriptor after(open("/dev/null", O_RDONLY | O_CLOEXEC));
    require(after.get() == before, "constructor failure leaked descriptor");
  }
  {
    auto path = temporary.path + "/failure.pcap";
    Bytes original;
    for (int attempt = 0; attempt < 2; ++attempt) {
      FakeIO io;
      Trace trace;
      Peer peer(io, fixture, trace);
      std::ostringstream diagnostics;
      fails([&] { run_scenarios(peer, document, trace, path, diagnostics); }, "missing SUT transmission");
      require(diagnostics.str().find("passive-handshake-and-mss step 2 (expect_tx)") != std::string::npos,
              "missing failing scenario/step diagnostics");
      auto capture = read_bytes(path);
      require(capture.size() > 40, "missing failure capture");
      if (!attempt) original = capture;
      else {
        require(diagnostics.str().find("Could not save PCAP") != std::string::npos, "missing secondary failure diagnostics");
        require(capture == original, "secondary failure overwrote original capture");
      }
    }
  }
  std::cout << "TCPIP_CONFORMANCE_CAPTURE_PASS (12 checks)\n";
}
