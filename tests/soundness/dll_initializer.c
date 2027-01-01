static int calls;
static void init(void) { ++calls; }
__attribute__((section(".cjinitF$m"), used)) void (*initializer)(void) = init;
__declspec(dllexport) int count(void) { return calls; }
