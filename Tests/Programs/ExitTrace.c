// Logs who stops the main run loop or exits the test process. Used by `just app-exit-trace`.
#include <CoreFoundation/CoreFoundation.h>
#include <execinfo.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <pthread.h>
static void bt(const char*w){void*b[40];int n=backtrace(b,40);dprintf(2,"TRACE %s mainthread=%d\n",w,pthread_main_np());backtrace_symbols_fd(b,n,2);}
static void my_stop(CFRunLoopRef l){bt(l==CFRunLoopGetMain()?"CFRunLoopStop(main)":"CFRunLoopStop(other)");CFRunLoopStop(l);}
static void my_exit(int c){bt("exit");exit(c);}
__attribute__((constructor)) static void hi(void){dprintf(2,"TRACE loaded\n");}
__attribute__((used)) static struct{const void*a,*b;} i[] __attribute__((section("__DATA,__interpose")))={{(void*)my_stop,(void*)CFRunLoopStop},{(void*)my_exit,(void*)exit}};
