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

// The node array of the proved minor collection (CMake
// TOIT_SANDBOX_RUST_GC_GEN, hosts only; verified/gc/GENERATIONAL.md sections
// 15.3 and 16.2; T1's E4 as amended, PROPOSED): ObjectHeap::
// rust_gen_node_count, rust_gen_fill_nodes and rust_gen_apply_verdicts
// (src/heap.cc, the VM's code). Over every list of up to two registered
// callback finalizer, one queued one and two VM finalizers, each key old
// or young (the predicate gives the same answer for a key in all three
// calls, as collect_minor's sorted old pages do), and every verdict the
// collector may give each node in the array:
//   the count is the callback nodes plus the VM nodes with a young key, the
//   callback count all callback nodes; the array holds them in list order,
//   a callback node with an old key with the queued Toit kind (2: KEEP
//   whatever its key, gfin::theorem_queued_keep), a VM node with an old
//   key left out (gfin::theorem_old_key_delete);
//   acting on the verdicts consumes exactly those nodes: a VM node with an
//   old key stays registered with its key, every other node is kept,
//   queued or deleted as its own verdict says.
// Stubs, outside the properties: the virtual functions of the node classes
// that these functions do not call, VmFinalizerNode::external_memory and
// free_external_memory, toit::fail (unreachable); the heap object holds only
// its three lists.

#include "prelude.h"
#define private public
#define protected public
#include "heap.cc"
#undef protected
#undef private

using namespace toit;
void toit::fail(const char*, ...) {
  CXXV_ASSERT(false, "nodes: no fatal error for the collector's verdicts");
  abort();
}

// The node classes' functions that src/heap_roots.cc defines, as stubs:
// the three functions under test call only the constructors, the key and
// lambda accessors, keep_after_callback, the destructor (delete) and, on a
// FREE verdict, free_external_memory.
namespace toit {
FinalizerNode::~FinalizerNode() {}
void ToitFinalizerNode::roots_do(RootCallback*) {}
bool ToitFinalizerNode::weak_processing(bool, RootCallback*, LivenessOracle*) { return false; }
void WeakMapFinalizerNode::roots_do(RootCallback*) {}
bool WeakMapFinalizerNode::weak_processing(bool, RootCallback*, LivenessOracle*) { return false; }
void VmFinalizerNode::roots_do(RootCallback*) {}
bool VmFinalizerNode::weak_processing(bool, RootCallback*, LivenessOracle*) { return false; }
void VmFinalizerNode::free_external_memory() {}
void VmFinalizerNode::external_memory(HeapObject*, uint8** memory, word* size) { *memory = nullptr; *size = 0; }
void VmFinalizerNode::free_external_memory(uint8*, word) {}
}  // namespace toit

static HeapObject* keys[5];
static bool old_key[5];
static bool is_old(void*, HeapObject* key) {
  for (int k = 0; k < 5; k++) {
    if (key == keys[k]) return old_key[k];
  }
  CXXV_ASSERT(false, "nodes: only the registered keys are asked about");
  return false;
}


int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  // The heap's three lists (the static functions under test take them; the
  // ObjectHeap members only pass its lists).
  FinalizerNodeFifo registered_callbacks, runnable, registered_vms;
  ObjectHeap* heap = nullptr;
  static uword words[16] = {};
  for (int k = 0; k < 5; k++) {
    auto key = Instance::cast(HeapObject::from_address(reinterpret_cast<uword>(&words[2 * k])));
    key->_set_header(Smi::from(3), INSTANCE_TAG);
    keys[k] = key;
    old_key[k] = nondet_bool();
  }
  Object* lambda = reinterpret_cast<Object*>(Smi::from(7));
  // Lists: callback nodes on keys 0 and 1 (kept after the callback or not),
  // a queued node on key 2, VM nodes on keys 3 and 4.
#if CXXV_GEN_JOB == 10
  // Job 10 (acting on the verdicts): the VM nodes, the one queued node (the
  // registered callback nodes take the same path as the queued one, job 3
  // checks their array entries).
  int ncallbacks = 0;
#else
  int ncallbacks = nondet_bool() ? 1 : 0;
#endif
  CallableFinalizerNode* callbacks[2] = { nullptr, nullptr };
  for (int k = 0; k < ncallbacks; k++) {
    CallableFinalizerNode* node;
    if (nondet_bool()) {
      node = new ToitFinalizerNode(Instance::cast(keys[k]), lambda, heap);
    } else {
      node = new WeakMapFinalizerNode(Instance::cast(keys[k]), lambda, heap);
    }
    callbacks[k] = node;
    registered_callbacks.append(node);
  }
  bool have_queued = nondet_bool();
  CallableFinalizerNode* queued = nullptr;
  if (have_queued) {
    queued = new ToitFinalizerNode(Instance::cast(keys[2]), lambda, heap);
    runnable.append(queued);
  }
  int nvm = nondet_bool() ? 2 : (nondet_bool() ? 1 : 0);
  VmFinalizerNode* vms[2] = { nullptr, nullptr };
  for (int k = 0; k < nvm; k++) {
    vms[k] = new VmFinalizerNode(keys[3 + k], heap);
    registered_vms.append(vms[k]);
  }

  word ncb = -1;
  word nn = rust_gen_node_count_of(registered_callbacks, runnable, registered_vms, &ncb, is_old, nullptr);
  int young_vm = 0;
  for (int k = 0; k < nvm; k++) young_vm += old_key[3 + k] ? 0 : 1;
  int ncallback_nodes = ncallbacks + (have_queued ? 1 : 0);
  CXXV_ASSERT(ncb == ncallback_nodes && nn == ncallback_nodes + young_vm,
              "nodes: the count is the callback nodes and the VM nodes with a young key");

  uword nodes[6 * 5];
  uword external[2 * 2];
  nodes[0] = nodes[6] = nodes[12] = nodes[18] = nodes[24] = 0x5a;  // The kind words: written or not.
  rust_gen_fill_nodes_of(registered_callbacks, runnable, registered_vms, nodes, external, is_old, nullptr);
#if CXXV_GEN_JOB == 3
  int index = 0;
  for (int k = 0; k < ncallbacks; k++, index++) {
    uword kind = old_key[k] ? 2 : (callbacks[k]->keep_after_callback() ? 1 : 0);
    CXXV_ASSERT(nodes[6 * index] == kind && nodes[6 * index + 1] == reinterpret_cast<uword>(keys[k]),
                "nodes: a callback node in list order, the queued kind for an old key");
  }
  if (have_queued) {
    CXXV_ASSERT(nodes[6 * index] == 2 && nodes[6 * index + 1] == reinterpret_cast<uword>(keys[2]),
                "nodes: a callback node in list order, the queued kind for an old key");
    index++;
  }
  for (int k = 0; k < nvm; k++) {
    if (old_key[3 + k]) continue;
    CXXV_ASSERT(nodes[6 * index] == 4 && nodes[6 * index + 1] == reinterpret_cast<uword>(keys[3 + k]),
                "nodes: a VM node with a young key in list order, one with an old key left out");
    index++;
  }
  CXXV_ASSERT(index == nn && nodes[6 * nn] == 0x5a, "nodes: exactly the counted nodes are written");

  return 0;  // Job 3: the count and the array; job 10: acting on the verdicts.
#endif
  // The collector's verdicts: any for a callback node (KEEP, QUEUE, DELETE),
  // any for a VM node (KEEP, DELETE, FREE).
  uword verdict[5];
  for (int i = 0; i < nn; i++) {
    bool vm = i >= ncb;
    uword v = nondet_ulong();
    CXXV_ASSUME(vm ? (v == 0 || v == 2 || v == 3) : v <= 2);
    nodes[6 * i + 3] = verdict[i] = v;
  }
  rust_gen_apply_verdicts_of(registered_callbacks, runnable, registered_vms, nodes, external, is_old, nullptr);
  int vm_index = ncb;
  for (int k = 0; k < nvm; k++) {
    bool registered = false;
    for (auto node : registered_vms) registered = registered || node == vms[k];
    if (old_key[3 + k]) {
      CXXV_ASSERT(registered && vms[k]->key() == keys[3 + k], "nodes: (apply) a VM node with an old key stays with its key");
    } else {
      CXXV_ASSERT(registered == (verdict[vm_index] == 0), "nodes: (apply) a VM node with a young key acts on its own verdict");
      vm_index++;
    }
  }
  for (int k = 0; k < ncallbacks; k++) {
    bool registered = false;
    for (auto node : registered_callbacks) registered = registered || node == callbacks[k];
    CXXV_ASSERT(registered == (verdict[k] == 0), "nodes: (apply) a callback node acts on its own verdict");
  }
}
