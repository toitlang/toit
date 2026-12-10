// Copyright (C) 2022 Toitware ApS.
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

#include "linked.h"
#include "objects.h"

namespace toit {

class FinalizerNode;
class Heap;
class LivenessOracle;
class ObjectNotifier;
class ToitFinalizerNode;
class VmFinalizerNode;

typedef LinkedFifo<FinalizerNode> FinalizerNodeFifo;

class FinalizerNode : public FinalizerNodeFifo::Element {
 public:
  FinalizerNode(HeapObject* key, ObjectHeap* heap) : key_(key), heap_(heap) {}
  virtual ~FinalizerNode();

  HeapObject* key() const { return key_; }
  // The proved collector of sandboxed heaps writes the moved key back
  // (ObjectHeap::rust_gc_apply_verdicts).
  void set_key(HeapObject* key) { key_ = key; }

  // Called at the end of compaction and at other times where all pointers
  // should be visited with no weakness/finalization processing.
  virtual void roots_do(RootCallback* cb) = 0;
  // Cleanup when a heap is deleted.
  virtual void heap_dying() {}
  // Should return true if the node should be unlinked.
  virtual bool weak_processing(bool in_closure_queue, RootCallback* visitor, LivenessOracle* oracle) = 0;

 protected:
  HeapObject* key_;
  ObjectHeap* heap_;
};

// A callable node is charged to its heap's external memory while it exists
// (CALLABLE_FINALIZER_NODE_BYTES below): its constructor charges it, its
// destructor refunds it, and ObjectHeap::prepend_callable_finalizer admits
// it first (the heap quota and the sandbox floor). Before, the nodes were
// outside the quota: a program that registered finalizers on objects it
// dropped held one node per call, without bound.
class CallableFinalizerNode : public FinalizerNode {
 public:
  CallableFinalizerNode(HeapObject* key, Object* lambda, ObjectHeap* heap)
    : FinalizerNode(key, heap), lambda_(lambda) { charge(heap); }
  virtual ~CallableFinalizerNode();

  Object* lambda() const { return lambda_; }
  void set_lambda(Object* lambda) { lambda_ = lambda; }

  virtual bool keep_after_callback() const = 0;

 protected:
  Object* lambda_;

 private:
  static void charge(ObjectHeap* heap);
};

typedef LinkedFifo<CallableFinalizerNode> CallableFinalizerNodeFifo;

class WeakMapFinalizerNode: public CallableFinalizerNode {
 public:
  WeakMapFinalizerNode(Instance* map, Object* lambda, ObjectHeap* heap)
    : CallableFinalizerNode(map, lambda, heap) {}

  virtual void roots_do(RootCallback* cb);
  virtual bool weak_processing(bool in_closure_queue, RootCallback* visitor, LivenessOracle* oracle);
  virtual bool keep_after_callback() const { return true; }

 private:
  Instance* map() { return Instance::cast(key_); }
};

class ToitFinalizerNode : public CallableFinalizerNode {
 public:
  ToitFinalizerNode(Instance* map, Object* lambda, ObjectHeap* heap)
    : CallableFinalizerNode(map, lambda, heap) {}

  virtual void roots_do(RootCallback* cb);
  virtual bool weak_processing(bool in_closure_queue, RootCallback* visitor, LivenessOracle* oracle);
  virtual bool keep_after_callback() const { return false; }
};

// The bytes of system heap a callable finalizer node takes: the node, in
// blocks of two words, and a header of two words (the devices' allocator,
// cmpctmalloc: 32 bytes on 32-bit targets). An enumerator, not a `static
// const word` (or constexpr): the model checker (ESBMC) initializes such a
// variable at run time, with overflow checks of its arithmetic, in every
// verification job that includes this header, which changes the jobs'
// formulas (verified/cxx/annotated/README.md, "Load and the CPU-time cap").
enum : word {
  CALLABLE_FINALIZER_NODE_BYTES =
      ((static_cast<word>(sizeof(ToitFinalizerNode)) + 2 * WORD_SIZE - 1) & ~(2 * WORD_SIZE - 1)) + 2 * WORD_SIZE
};
static_assert(sizeof(WeakMapFinalizerNode) == sizeof(ToitFinalizerNode), "one size for the callable nodes");

class VmFinalizerNode : public FinalizerNode {
 public:
  VmFinalizerNode(HeapObject* key, ObjectHeap* heap)
    : FinalizerNode(key, heap) {}

  virtual void roots_do(RootCallback* cb);
  // As in weak_processing: a cleared finalizer bit means the object gave
  // its memory away (a message decoder that failed gave it back to the
  // message, which frees it; a transferred byte array was neutered), and
  // the node is only waiting for the next GC to unlink it.
  virtual void heap_dying() {
    if (key_->has_active_finalizer()) free_external_memory();
  }
  virtual bool weak_processing(bool in_closure_queue, RootCallback* visitor, LivenessOracle* oracle);

#ifdef TOIT_SANDBOX_RUST_GC
  // The external memory a key owns (null if none or a mapped file) and its
  // accounted size; and freeing it. The proved collector of sandboxed heaps
  // reads them before the collection overwrites dead keys
  // (ObjectHeap::rust_gc_fill_nodes).
  static void external_memory(HeapObject* key, uint8** memory, word* accounting_size);
  void free_external_memory(uint8* memory, word accounting_size);
#endif

 private:
  void free_external_memory();
};

typedef DoubleLinkedList<ObjectNotifier> ObjectNotifierList;

class ObjectNotifier : public ObjectNotifierList::Element {
 public:
  ObjectNotifier(Process* process, Object* object);
  ~ObjectNotifier();

  Process* process() const { return process_; }
  ObjectNotifyMessage* message() const { return message_; }
  Object* object() const { return object_; }

  void set_message(ObjectNotifyMessage* message) {
    message_ = message;
  }

  void update_object(Object* object) {
    object_ = object;
  }

 private:
  Process* process_;

  // Object to notify.
  Object* object_;

  ObjectNotifyMessage* message_;

  // Garbage collection support.
  void roots_do(RootCallback* cb);

  friend class ObjectHeap;
};

class HeapRoot;
typedef DoubleLinkedList<HeapRoot> HeapRootList;
class HeapRoot : public HeapRootList::Element {
 public:
  explicit HeapRoot(Object* obj) : obj_(obj) {}

  Object* operator*() const { return obj_; }
  Object* operator->() const { return obj_; }
  void operator=(Object* obj) { obj_ = obj; }

  Object** slot() { return &obj_; }
  void unlink() { HeapRootList::Element::unlink(); }

 private:
  Object* obj_;
};

}  // namespace.
