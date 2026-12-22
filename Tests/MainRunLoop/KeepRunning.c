#include <CoreFoundation/CoreFoundation.h>

// Keeps the test process alive when something stops the main run loop.
//
// Swift's async `main` runs the main run loop and calls exit(0) when it
// returns. On macOS 26, -[NSButtonCell performClick:] waits for an event in a
// nested loop and wakes it with a queued block that calls CFRunLoopStop. When
// the block runs after the click has returned, it stops the outer loop, and
// the process ended with status 0 and the remaining tests never ran.
//
// The first thing the outer loop does here is enter this one, which starts
// again when it is stopped. The process still ends when the test library,
// having run every test, calls exit.
__attribute__((constructor)) static void keepRunning(void) {
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, ^{
    for (;;) CFRunLoopRun();
  });
}
