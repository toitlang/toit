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

// The finalizer nodes around a collection by the proved collector
// (src/heap.cc, the VM's code; the assumption sandbox_gc_verdicts of
// verified/CONTRACTS.toml, H-GC-R of docs/sandbox-guarantee.md):
//   CXXV_NODES_MINOR=0 (CMake TOIT_SANDBOX_RUST_GC): the whole-heap
//     collection's rust_gc_node_count_of, rust_gc_fill_nodes_of and
//     rust_gc_apply_verdicts_of (ObjectHeap::rust_gc_* pass the heap's lists);
//   CXXV_NODES_MINOR=1 (TOIT_SANDBOX_RUST_GC_GEN, hosts):
//     the minor collection's rust_gen_*_of, over keys that are old or young
//     (the predicate gives the same answer for a key in all three calls, as
//     collect_minor's sorted old pages do: rust_gen_is_old reads only them,
//     mc-mutants/gen.sh job gen-glue-is-old; GENERATIONAL.md 15.3, 17.7).
// CXXV_NODES_PART=0: the count and the array (groups count, fill);
// CXXV_NODES_PART=1: acting on the verdicts (the other groups), from the array
// as the fill pass lays it out (part 0 checks that it does).
// Bounds: lists of any subset of CXXV_NC registered callback nodes, CXXV_NQ
// queued ones and CXXV_NV VM nodes (the jobs: model-check-jobs.sh, area
// files gc-nodes.sh and gen.sh), each callback node a Toit or a weak-map
// node, each key with its finalizer bit set or not, old or young (minor);
// then any words the collector may write over the array's counted entries
// (kind, verdict, its two own words: anything, every verdict value included;
// the key and lambda words: tagged addresses of a pool of MAXN objects), the
// external words a block or null and any size. Words that stand for
// addresses are addresses of objects because ESBMC does not model the round
// trip of other integers through a pointer exactly. Properties:
//   count, fill: the count, and the array in list order (registered, queue,
//     VM nodes), each node's kind, key, lambda (0 for a VM node), a clear
//     verdict and own words, a VM node's external memory and size read
//     before the collection (none unless the key's finalizer bit is set);
//     exactly the counted entries written. Minor: a callback node with an
//     old key with the queued Toit kind (2), a VM node with an old key left
//     out;
//   left (minor): a VM node left out of the array stays registered with its
//     key, is neither freed nor deleted;
//   verdict: a verdict a node's kind cannot get is fatal (toit::fail), and
//     only such a verdict is;
//   free: a VM node with FREE has its external memory freed once, with the
//     words the fill pass read; no other free;
//   delete: a node with DELETE or FREE is deleted exactly once, no other
//     node is deleted;
//   lists: each list ends (no cycle within the bound), holds only live
//     nodes of the array, its tail is its last node; no node is in two
//     lists, or twice in one;
//   keep: a node with KEEP is in its own list with the collector's key and
//     lambda words;
//   queue: a node with QUEUE is in the queue with the collector's key and
//     lambda words;
//   order: each list is exactly its kept nodes in their order; the queue
//     its own kept nodes, then the registered nodes with QUEUE in order.
// Stubs, outside the properties: the virtual functions of the node classes
// that these functions do not call; FinalizerNode's destructor, VmFinalizer-
// Node::free_external_memory and external_memory record their calls (the
// external memory of key k is a distinct address and size); toit::fail
// records that it was reached and ends the run.

#include "prelude.h"
#define private public
#define protected public
#include "heap.cc"
#undef protected
#undef private

#ifndef CXXV_NODES_MINOR
#define CXXV_NODES_MINOR 0
#endif
#ifndef CXXV_NODES_PART
#define CXXV_NODES_PART 1
#endif
#ifndef CXXV_NC
#define CXXV_NC 2
#endif
#ifndef CXXV_NQ
#define CXXV_NQ 2
#endif
#ifndef CXXV_NV
#define CXXV_NV 2
#endif

using namespace toit;

static const int MAXN = CXXV_NC + CXXV_NQ + CXXV_NV;
static const int SPARE = 1;  // An array entry past the last node (the fill pass must not write it).

// Node i (made whether it is on a list or not, so that every index is a
// constant): the first CXXV_NC may be registered, the next CXXV_NQ queued,
// the last CXXV_NV VM nodes; present[i]: it is on its list.
static FinalizerNode* all[MAXN];
static bool present[MAXN];
static int deleted[MAXN];
static int freed[MAXN];
static uword freed_memory[MAXN];
static uword freed_size[MAXN];
static bool invalid_verdict;

static int index_of(const FinalizerNode* node) {
  for (int i = 0; i < MAXN; i++) {
    if (all[i] == node) return i;
  }
  return -1;
}

void toit::fail(const char*, ...) {
  CXXV_ASSERT(invalid_verdict, "verdict: only a verdict the node's kind cannot get is fatal");
  CXXV_ASSUME(false);
  abort();
}

static HeapObject* keys[MAXN];
static bool old_key[MAXN];
// Words that stand for addresses are addresses of these objects: ESBMC does
// not model the round trip of other integers through a pointer exactly (an
// integer outside every object becomes the invalid object, whose address is
// not the integer).
static uword external_blocks[MAXN];  // Key k's external memory: block k.
static uword pool[MAXN];             // The collector's key and lambda words: pool entries, tagged.
static uword external_of(int k) { return reinterpret_cast<uword>(&external_blocks[k]); }
static uword size_of(int k) { return 100 + static_cast<uword>(k); }

namespace toit {
FinalizerNode::~FinalizerNode() {
  int i = index_of(this);
  CXXV_ASSERT(i >= 0, "delete: only the array's nodes are deleted");
  if (i >= 0) deleted[i]++;
}
// The callable nodes' charge and refund (heap_roots.cc; the external
// counter, which this job does not look at: heap-quota-node).
void CallableFinalizerNode::charge(ObjectHeap*) {}
CallableFinalizerNode::~CallableFinalizerNode() {}
void ToitFinalizerNode::roots_do(RootCallback*) {}
bool ToitFinalizerNode::weak_processing(bool, RootCallback*, LivenessOracle*) { return false; }
void WeakMapFinalizerNode::roots_do(RootCallback*) {}
bool WeakMapFinalizerNode::weak_processing(bool, RootCallback*, LivenessOracle*) { return false; }
void VmFinalizerNode::roots_do(RootCallback*) {}
bool VmFinalizerNode::weak_processing(bool, RootCallback*, LivenessOracle*) { return false; }
void VmFinalizerNode::free_external_memory() {}
void VmFinalizerNode::external_memory(HeapObject* key, uint8** memory, word* size) {
  for (int k = 0; k < MAXN; k++) {
    if (key == keys[k]) {
      *memory = reinterpret_cast<uint8*>(external_of(k));
      *size = static_cast<word>(size_of(k));
      return;
    }
  }
  *memory = nullptr;
  *size = 0;
}
void VmFinalizerNode::free_external_memory(uint8* memory, word size) {
  int i = index_of(this);
  CXXV_ASSERT(i >= 0, "free: only the array's nodes free memory");
  if (i >= 0) {
    freed[i]++;
    freed_memory[i] = reinterpret_cast<uword>(memory);
    freed_size[i] = static_cast<uword>(size);
  }
}
}  // namespace toit

#if CXXV_NODES_MINOR
static bool is_old(void*, HeapObject* key) {
  for (int k = 0; k < MAXN; k++) {
    if (key == keys[k]) return old_key[k];
  }
  CXXV_ASSERT(false, "count: only the registered keys are asked about");
  return false;
}
#endif

// A list's nodes, walked from its anchor (at most MAXN + 1 steps).
struct Walk {
  int count;
  int index[MAXN + 1];
};

// Where each node is after the walks: its list (0 registered, 1 queue, 2 VM;
// -1 none) and how many times it was met.
static int where[MAXN];
static int met[MAXN];

static void walk(FinalizerNodeFifo& list, int id, Walk* w) {
  w->count = 0;
  FinalizerNodeFifo::Element* last = &list.anchor_;
  FinalizerNodeFifo::Element* e = list.anchor_.next_;
  for (int step = 0; step <= MAXN && e != nullptr; step++) {
    int i = index_of(e->container());
    CXXV_ASSERT(i >= 0 && deleted[i] == 0, "lists: a list holds only live nodes of the array");
    CXXV_ASSUME(i >= 0);
    w->index[w->count++] = i;
    where[i] = id;
    met[i]++;
    last = e;
    e = e->next_;
  }
  CXXV_ASSERT(e == nullptr, "lists: a list ends");
  CXXV_ASSERT(list.tail_ == last, "lists: a list's tail is its last node");
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  FinalizerNodeFifo registered, runnable, vms;
  // The keys: instances with a header (the fill pass reads the finalizer
  // bit); for the verdicts' part only distinct addresses (nothing reads a
  // key's words, a key is compared and stored only).
  static uword words[2 * MAXN] = {};
  bool finalizer_bit[MAXN];
  for (int k = 0; k < MAXN; k++) {
#if CXXV_NODES_PART == 0
    auto key = Instance::cast(HeapObject::from_address(reinterpret_cast<uword>(&words[2 * k])));
    key->_set_header(Smi::from(3), INSTANCE_TAG);
    finalizer_bit[k] = nondet_bool();
    if (finalizer_bit[k]) key->set_has_active_finalizer();
#else
    auto key = reinterpret_cast<Instance*>(&words[2 * k]);
    finalizer_bit[k] = false;
#endif
    keys[k] = key;
    old_key[k] = CXXV_NODES_MINOR ? nondet_bool() : false;
  }
  // The lists, each its present nodes in index order (any subset); node i
  // has key i and lambda i (a tagged address). kind_of: 0 registered, 1
  // queued, 2 VM.
  static uword lambda_words[MAXN];
  static Object* lambdas[MAXN];
  for (int i = 0; i < MAXN; i++) lambdas[i] = reinterpret_cast<Object*>(reinterpret_cast<char*>(&lambda_words[i]) + 1);
  int kind_of[MAXN];
  bool keep_after[MAXN];
  for (int i = 0; i < MAXN; i++) {
    present[i] = nondet_bool();
    kind_of[i] = i < CXXV_NC ? 0 : (i < CXXV_NC + CXXV_NQ ? 1 : 2);
    keep_after[i] = kind_of[i] != 2 && nondet_bool();
    if (kind_of[i] == 2) {
      all[i] = new VmFinalizerNode(keys[i], nullptr);
    } else if (keep_after[i]) {
      all[i] = new WeakMapFinalizerNode(static_cast<Instance*>(keys[i]), lambdas[i], nullptr);
    } else {
      all[i] = new ToitFinalizerNode(static_cast<Instance*>(keys[i]), lambdas[i], nullptr);
    }
    // (Not one call on a conditional of the three lists: ESBMC 8.6 appends
    // to a copy then.)
    if (present[i] && kind_of[i] == 0) registered.append(all[i]);
    if (present[i] && kind_of[i] == 1) runnable.append(all[i]);
    if (present[i] && kind_of[i] == 2) vms.append(all[i]);
  }
  // In the array: entry slot[i] of node i, or -1 (minor: a VM node with an
  // old key); VM entry vm_slot[i] in the external words.
  int slot[MAXN], vm_slot[MAXN];
  int expected_n = 0, expected_cb = 0, expected_vm = 0;
  for (int i = 0; i < MAXN; i++) {
    if (!present[i]) continue;
    bool left_out = kind_of[i] == 2 && old_key[i];
    slot[i] = left_out ? -1 : expected_n++;
    if (kind_of[i] != 2) expected_cb++;
    if (kind_of[i] == 2 && !left_out) vm_slot[i] = expected_vm++;
  }
  uword nodes[6 * (MAXN + SPARE)];
  uword external[2 * (CXXV_NV + SPARE)];

#if CXXV_NODES_PART == 0
  // COUNT AND FILL.
  word ncb = -1;
#if CXXV_NODES_MINOR
  word nn = rust_gen_node_count_of(registered, runnable, vms, &ncb, is_old, nullptr);
#else
  word nn = rust_gc_node_count_of(registered, runnable, vms, &ncb);
#endif
  CXXV_ASSERT(ncb == expected_cb && nn == expected_n, "count: the callback nodes, and every node in the array");
  CXXV_ASSUME(ncb == expected_cb && nn == expected_n);
  for (int s = 0; s < MAXN + SPARE; s++) nodes[6 * s] = 0x5a;  // The kind words: written or not.
  for (int s = 0; s < CXXV_NV + SPARE; s++) external[2 * s] = 0x5b;
#if CXXV_NODES_MINOR
  rust_gen_fill_nodes_of(registered, runnable, vms, nodes, external, is_old, nullptr);
#else
  rust_gc_fill_nodes_of(registered, runnable, vms, nodes, external);
#endif
  for (int i = 0; i < MAXN; i++) {
    if (!present[i] || slot[i] < 0) continue;
    int s = slot[i];
    uword kind;
    if (kind_of[i] == 2) {
      kind = RUST_GC_KIND_VM;
    } else if (CXXV_NODES_MINOR && old_key[i]) {
      kind = 2;  // The queued Toit kind: KEEP whatever its key (gfin.rs).
    } else {
      kind = (kind_of[i] == 1 ? 2 : 0) + (keep_after[i] ? 1 : 0);
    }
    uword lambda = kind_of[i] == 2 ? 0 : reinterpret_cast<uword>(lambdas[i]);
    CXXV_ASSERT(nodes[6 * s] == kind && nodes[6 * s + 1] == reinterpret_cast<uword>(keys[i]) &&
                nodes[6 * s + 2] == lambda && nodes[6 * s + 3] == RUST_GC_KEEP && nodes[6 * s + 4] == 0 &&
                nodes[6 * s + 5] == 0,
                "fill: each node's kind, key and lambda in list order");
    if (kind_of[i] == 2) {
      int e = vm_slot[i];
      uword memory = finalizer_bit[i] ? external_of(i) : 0;
      uword size = finalizer_bit[i] ? size_of(i) : 0;
      CXXV_ASSERT(external[2 * e] == memory && external[2 * e + 1] == size,
                  "fill: each VM node's external memory, read before the collection");
    }
  }
  CXXV_ASSERT(nodes[6 * nn] == 0x5a && external[2 * expected_vm] == 0x5b, "fill: exactly the counted entries are written");
  return 0;
#else
  // ACTING ON THE VERDICTS: the array as the fill pass lays it out (part 0
  // checks that it does), every word of its counted entries then written by
  // the collector: anything (every verdict value included), the key and
  // lambda words tagged addresses (of pool entries); the external words (the
  // glue's own: the collector does not see them) a block or null and any size.
  uword verdict[MAXN], new_key[MAXN], new_lambda[MAXN];
  invalid_verdict = false;
  for (int s = 0; s < MAXN + SPARE; s++) {
    if (s < expected_n) {
      nodes[6 * s] = nondet_ulong();
      nodes[6 * s + 3] = nondet_ulong();
      nodes[6 * s + 4] = nondet_ulong();
      nodes[6 * s + 5] = nondet_ulong();
      int k = nondet_int(), l = nondet_int();
      CXXV_ASSUME(0 <= k && k < MAXN && 0 <= l && l < MAXN);
      nodes[6 * s + 1] = reinterpret_cast<uword>(&pool[k]) + 1;
      nodes[6 * s + 2] = reinterpret_cast<uword>(&pool[l]) + 1;
    } else {
      // Past the counted entries: a KEEP verdict and a key no node has (an
      // entry read out of step shows in the properties).
      nodes[6 * s + 1] = 0;
      nodes[6 * s + 3] = RUST_GC_KEEP;
    }
  }
  for (int e = 0; e < CXXV_NV + SPARE; e++) {
    int k = nondet_int();
    CXXV_ASSUME(-1 <= k && k < MAXN);
    external[2 * e] = k < 0 ? 0 : reinterpret_cast<uword>(&external_blocks[k]);
    external[2 * e + 1] = nondet_ulong();
  }
  for (int i = 0; i < MAXN; i++) {
    if (!present[i] || slot[i] < 0) continue;
    int s = slot[i];
    verdict[i] = nodes[6 * s + 3];
    new_key[i] = nodes[6 * s + 1];
    new_lambda[i] = nodes[6 * s + 2];
    bool valid = kind_of[i] == 2
        ? (verdict[i] == RUST_GC_KEEP || verdict[i] == RUST_GC_DELETE || verdict[i] == RUST_GC_FREE)
        : verdict[i] <= RUST_GC_DELETE;
    if (!valid) invalid_verdict = true;
  }

#if CXXV_NODES_MINOR
  rust_gen_apply_verdicts_of(registered, runnable, vms, nodes, external, is_old, nullptr);
#else
  rust_gc_apply_verdicts_of(registered, runnable, vms, nodes, external);
#endif

  // Left out (minor): untouched. Checked first: a node that took another's
  // entry would put the rest out of step.
  bool left_in_vms[MAXN];
  for (int i = 0; i < MAXN; i++) {
    if (!present[i] || slot[i] >= 0) continue;
    bool in_list = false;
    for (auto node : vms) in_list = in_list || node == all[i];
    CXXV_ASSERT(in_list && deleted[i] == 0 && freed[i] == 0 && all[i]->key() == keys[i],
                "left: a VM node left out of the array stays registered with its key, neither freed nor deleted");
    left_in_vms[i] = in_list;
  }
  USE(left_in_vms);
  CXXV_ASSERT(!invalid_verdict, "verdict: a verdict the node's kind cannot get is fatal");
  CXXV_ASSUME(!invalid_verdict);

  for (int i = 0; i < MAXN; i++) {
    bool frees = present[i] && slot[i] >= 0 && kind_of[i] == 2 && verdict[i] == RUST_GC_FREE;
    CXXV_ASSERT(freed[i] == (frees ? 1 : 0) &&
                (!frees || (freed_memory[i] == external[2 * vm_slot[i]] && freed_size[i] == external[2 * vm_slot[i] + 1])),
                "free: a FREEd node's external memory freed once, with the words read before the collection; no other");
  }
  for (int i = 0; i < MAXN; i++) {
    bool dies = present[i] && slot[i] >= 0 && (verdict[i] == RUST_GC_DELETE || verdict[i] == RUST_GC_FREE);
    CXXV_ASSERT(deleted[i] == (dies ? 1 : 0), "delete: a node with DELETE or FREE is deleted exactly once, no other node");
  }

  Walk wr, wq, wv;
  for (int i = 0; i < MAXN; i++) { where[i] = -1; met[i] = 0; }
  walk(registered, 0, &wr);
  walk(runnable, 1, &wq);
  walk(vms, 2, &wv);
  for (int i = 0; i < MAXN; i++) {
    CXXV_ASSERT(met[i] <= (present[i] ? 1 : 0), "lists: no node is in two lists, or twice in one");
  }

  for (int i = 0; i < MAXN; i++) {
    if (!present[i] || slot[i] < 0 || verdict[i] != RUST_GC_KEEP) continue;
    bool words_back = reinterpret_cast<uword>(all[i]->key()) == new_key[i] &&
        (kind_of[i] == 2 || reinterpret_cast<uword>(static_cast<CallableFinalizerNode*>(all[i])->lambda()) == new_lambda[i]);
    CXXV_ASSERT(where[i] == kind_of[i] && words_back, "keep: a node with KEEP stays in its list with the collector's key and lambda");
  }
  for (int i = 0; i < MAXN; i++) {
    if (!present[i] || slot[i] < 0 || verdict[i] != RUST_GC_QUEUE) continue;
    bool words_back = reinterpret_cast<uword>(all[i]->key()) == new_key[i] &&
        reinterpret_cast<uword>(static_cast<CallableFinalizerNode*>(all[i])->lambda()) == new_lambda[i];
    CXXV_ASSERT(where[i] == 1 && words_back, "queue: a node with QUEUE is in the queue with the collector's key and lambda");
  }

  // The expected lists.
  Walk er, eq, ev;
  er.count = eq.count = ev.count = 0;
  for (int i = 0; i < MAXN; i++) {
    if (!present[i]) continue;
    bool kept = slot[i] < 0 || verdict[i] == RUST_GC_KEEP || (kind_of[i] == 1 && verdict[i] == RUST_GC_QUEUE);
    if (!kept) continue;
    Walk* e = kind_of[i] == 0 ? &er : (kind_of[i] == 1 ? &eq : &ev);
    e->index[e->count++] = i;
  }
  for (int i = 0; i < MAXN; i++) {
    if (present[i] && kind_of[i] == 0 && verdict[i] == RUST_GC_QUEUE) eq.index[eq.count++] = i;
  }
  bool same = wr.count == er.count && wq.count == eq.count && wv.count == ev.count;
  for (int p = 0; p <= MAXN; p++) {
    if (p < wr.count && p < er.count && wr.index[p] != er.index[p]) same = false;
    if (p < wq.count && p < eq.count && wq.index[p] != eq.index[p]) same = false;
    if (p < wv.count && p < ev.count && wv.index[p] != ev.index[p]) same = false;
  }
  CXXV_ASSERT(same, "order: each list is exactly its kept nodes in order, the queue then the newly queued nodes in order");
  return 0;
#endif
}
