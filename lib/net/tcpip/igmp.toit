// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .deadline-queue show DeadlineEntry
import .effects show Effects
import .stack show Stack
import .wire.igmp as wire

UNSOLICITED-REPORT-INTERVAL-US_ ::= 1_000_000
V1-ROUTER-PRESENT-TIMEOUT-US_ ::= 400_000_000
V1-MAX-RESPONSE-TIME-US_ ::= 10_000_000

class IgmpMembership_:
  group/int
  references/int := 1
  report-deadline-us/int? := null
  last-reporter/bool := true
  constructor .group:

/**
An IGMPv2 host (RFC 2236) with IGMPv1 router compatibility.

Owned and driven by a $Stack. Memberships are reference counted so several
  sockets can join the same group.
*/
class IgmpHost:
  static MAX-GROUPS_ ::= 16

  stack_/Stack
  groups_/Map := {:}
  v1-router-until-us_/int? := null
  deadline/DeadlineEntry := DeadlineEntry null

  constructor .stack_:
    deadline.owner = this

  group-count -> int: return groups_.size
  contains group/int -> bool: return group == wire.ALL-SYSTEMS or groups_.contains group
  groups -> List: return groups_.keys

  /** Adds a reference to $group, reporting it when newly joined. */
  join group/int now-us/int effects/Effects -> none:
    if not wire.is-group group: throw "INVALID_ARGUMENT"
    if group == wire.ALL-SYSTEMS: return
    membership/IgmpMembership_? := groups_.get group
    if membership:
      membership.references++
      return
    if groups_.size >= MAX-GROUPS_: throw "QUOTA_EXCEEDED"
    membership = IgmpMembership_ group
    groups_[group] = membership
    report_ membership now-us effects
    membership.report-deadline-us = now-us + (random 1 UNSOLICITED-REPORT-INTERVAL-US_)
    arm_

  /** Drops a reference to $group, leaving it when the last one goes. */
  leave group/int now-us/int effects/Effects -> none:
    membership/IgmpMembership_? := groups_.get group
    if not membership: return
    membership.references--
    if membership.references > 0: return
    groups_.remove group
    if membership.last-reporter and not v1-router-present_ now-us:
      stack_.igmp-transmit_ wire.TYPE-LEAVE group effects
    arm_

  /** Re-reports every group, for example after the link or address changed. */
  report-all now-us/int effects/Effects -> none:
    groups_.do --values: | membership/IgmpMembership_ |
      report_ membership now-us effects
      membership.report-deadline-us = now-us + (random 1 UNSOLICITED-REPORT-INTERVAL-US_)
    arm_

  /** Processes a validated IGMP message from the link. */
  handle message/wire.Packet now-us/int effects/Effects -> none:
    type := message.type
    if type == wire.TYPE-QUERY:
      max-response-us := message.max-response-time * 100_000
      if max-response-us == 0:
        // IGMPv1 querier: RFC 2236 section 4.
        v1-router-until-us_ = now-us + V1-ROUTER-PRESENT-TIMEOUT-US_
        max-response-us = V1-MAX-RESPONSE-TIME-US_
      group := message.group
      groups_.do --values: | membership/IgmpMembership_ |
        if group != 0 and membership.group != group: continue.do
        delay := now-us + (random 1 max-response-us)
        if not membership.report-deadline-us or delay < membership.report-deadline-us:
          membership.report-deadline-us = delay
      arm_
    else if type == wire.TYPE-REPORT-V1 or type == wire.TYPE-REPORT-V2:
      membership/IgmpMembership_? := groups_.get message.group
      if membership and membership.report-deadline-us:
        membership.report-deadline-us = null
        membership.last-reporter = false
        arm_

  handle-timeout now-us/int effects/Effects -> none:
    groups_.do --values: | membership/IgmpMembership_ |
      if membership.report-deadline-us and membership.report-deadline-us <= now-us:
        membership.report-deadline-us = null
        report_ membership now-us effects
    arm_

  clear -> none:
    groups_ = {:}
    stack_.deadlines_.cancel deadline

  v1-router-present_ now-us/int -> bool:
    return v1-router-until-us_ != null and now-us < v1-router-until-us_

  report_ membership/IgmpMembership_ now-us/int effects/Effects -> none:
    type := v1-router-present_ now-us ? wire.TYPE-REPORT-V1 : wire.TYPE-REPORT-V2
    membership.last-reporter = true
    stack_.igmp-transmit_ type membership.group effects

  arm_ -> none:
    earliest/int? := null
    groups_.do --values: | membership/IgmpMembership_ |
      due := membership.report-deadline-us
      if due and (not earliest or due < earliest): earliest = due
    if earliest: stack_.deadlines_.arm deadline earliest 0
    else: stack_.deadlines_.cancel deadline
