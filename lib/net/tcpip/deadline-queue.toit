// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
An intrusive entry in a $DeadlineQueue.

Each protocol object owns one or more entries and re-arms them as its state
  changes. An entry can be in at most one queue position at a time; arming an
  armed entry moves it.
*/
class DeadlineEntry:
  owner/any := null
  kind/int := 0
  deadline-us/int := 0
  index_/int := -1

  constructor .owner:

  /** Whether this entry is currently scheduled. */
  is-armed -> bool: return index_ >= 0

/**
An indexed binary min-heap of absolute deadlines in microseconds.

Entries are compared by deadline only; ties are popped in unspecified order.
*/
class DeadlineQueue:
  heap_/List := []

  /** The number of armed entries. */
  size -> int: return heap_.size

  is-empty -> bool: return heap_.is-empty

  /** The earliest armed deadline, or null when the queue is empty. */
  next-deadline -> int?:
    if heap_.is-empty: return null
    return heap_[0].deadline-us

  /** Schedules $entry at $deadline-us with $kind, moving it if already armed. */
  arm entry/DeadlineEntry deadline-us/int kind/int -> none:
    entry.kind = kind
    if entry.index_ >= 0:
      old := entry.deadline-us
      if deadline-us == old: return
      entry.deadline-us = deadline-us
      if deadline-us < old: sift-up_ entry.index_
      else: sift-down_ entry.index_
      return
    entry.deadline-us = deadline-us
    entry.index_ = heap_.size
    heap_.add entry
    sift-up_ entry.index_

  /** Removes $entry. Returns whether it was armed. */
  cancel entry/DeadlineEntry -> bool:
    index := entry.index_
    if index < 0: return false
    last := heap_.remove-last
    entry.index_ = -1
    if index == heap_.size: return true
    heap_[index] = last
    last.index_ = index
    if index > 0 and last.deadline-us < heap_[(index - 1) / 2].deadline-us:
      sift-up_ index
    else:
      sift-down_ index
    return true

  /** Returns the earliest entry if it is due at $now-us, without removing it. */
  peek-due now-us/int -> DeadlineEntry?:
    if heap_.is-empty: return null
    first := heap_[0]
    return first.deadline-us <= now-us ? first : null

  /** Removes and returns the earliest entry if it is due at $now-us. */
  pop-due now-us/int -> DeadlineEntry?:
    entry := peek-due now-us
    if entry: cancel entry
    return entry

  /** Cancels all entries. */
  clear -> none:
    heap_.do: it.index_ = -1
    heap_ = []

  sift-up_ index/int -> none:
    entry := heap_[index]
    while index > 0:
      parent := (index - 1) / 2
      candidate := heap_[parent]
      if candidate.deadline-us <= entry.deadline-us: break
      heap_[index] = candidate
      candidate.index_ = index
      index = parent
    heap_[index] = entry
    entry.index_ = index

  sift-down_ index/int -> none:
    size := heap_.size
    entry := heap_[index]
    while true:
      child := 2 * index + 1
      if child >= size: break
      right := child + 1
      if right < size and heap_[right].deadline-us < heap_[child].deadline-us:
        child = right
      candidate := heap_[child]
      if entry.deadline-us <= candidate.deadline-us: break
      heap_[index] = candidate
      candidate.index_ = index
      index = child
    heap_[index] = entry
    entry.index_ = index
