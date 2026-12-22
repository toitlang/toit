// Copyright (C) 2018 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import system.api.print show PrintService PrintServiceClient
import system.services show ServiceClient

/**
Prints the $message.

The resulting message is stringified using $Object.stringify.
*/
print message/any:
  print-line_ message.stringify

/**
Prints an empty line.

This function is generally used to improve the output of the console output, but may
  have no effect on other receivers of the print message.
*/
print:
  print-line_ ""

print-line_ line/string -> none:
  // The provider of the print service can stop at any time. That must not
  // take down the processes that print, so look for another one.
  2.repeat:
    service := service_
    catch --unwind=(: not ServiceClient.is-provider-gone_ it):
      service.print line
      return
    // Another task may already have replaced the service.
    if identical service service_: service_ = open-service_
  (StandardPrintService_).print line

/**
Prints the given $object for debugging.

Does not yield the currently running task.
*/
debug object:
  print_ object

/**
Prints an empty line for debugging.

Does not yield the currently running task.
*/
debug:
  print_

/**
Dumps the an empty new line on stdout and flushes it.

Does not yield the currently running task.
*/
print_:
  print_ ""

/**
Dumps the string of $object and a newline on stdout and flushes it.

Does not yield the currently running task.
*/
print_ object:
  write-on-stdout_ object.stringify true

/**
Dumps the string $message on stdout and flushes it.
If $add-newline is true adds a "\n" to the output.

Does not yield the currently running task.
*/
write-on-stdout_ message/string add-newline/bool -> none:
  #primitive.core.write-on-stdout

/**
Dumps the string of $object and a newline on stderr and flushes it.

Does not yield the currently running task.
*/
print-on-stderr_ object:
  write-on-stderr_ object.stringify true

/**
Dumps the string $message on stderr and flushes it.
If $add-newline is true adds a "\n" to the output.

Does not yield the currently running task.
*/
write-on-stderr_ message/string add-newline/bool -> none:
  #primitive.core.write-on-stderr

/**
Print service used by $print.

Replaced when its provider is gone.
*/
service_/PrintService := open-service_

open-service_ -> PrintService:
  catch --unwind=(: not ServiceClient.is-provider-gone_ it):
    return (PrintServiceClient).open --if-absent=: StandardPrintService_
  // The provider went away while we were opening its service.
  return StandardPrintService_

/**
Standard print service used when the system print service cannot
  be resolved.
*/
class StandardPrintService_ implements PrintService:
  print message/string -> none:
    write-on-stdout_ message true
