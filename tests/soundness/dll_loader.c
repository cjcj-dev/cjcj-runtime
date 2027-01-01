#include <Cangjie.h>
#include <stdio.h>

int main(void) {
    const char *name = "fixture.dll";
    struct RuntimeParam params = {0};
    params.logParam.logLevel = RTLOG_ERROR;
    if (InitCJRuntime(&params) != E_OK) return 1;
    if (LoadCJLibrary(name) != E_OK) return 2;
    int (*count)(void) = (int (*)(void))FindCJSymbol(name, "count");
    if (!count || count() != 0) return 3;
    if (LoadCJLibraryWithInit(name) != E_OK || count() != 1) return 4;
    if (LoadCJLibraryWithInit(name) != E_OK || count() != 1) return 5;
    puts("PASS Windows DLL initializer ran once");
    return 0;
}
