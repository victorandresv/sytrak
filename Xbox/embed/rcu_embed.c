// QEMU's util/rcu.c, built here so that one more initializer can follow its own.
// rcu.c registers whichever thread loads the library and never removes it. In the app that is a worker thread
// which ends later, and the memory reclaimer would go on reading what that thread left behind: a crash.
#include "../xemu/util/rcu.c"

// Initializers of one file run in the order they are written, so this one comes after rcu_init().
static void __attribute__((__constructor__)) rcu_forget_loader(void)
{
    rcu_unregister_thread();
}
