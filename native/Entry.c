#include "pocket.h"
#include <stdio.h>
#include <stdlib.h>

int main(void) {
    int status = pocket_main();
    if (!blood_last_trap_code()) return status;
    fprintf(stderr, "Pocket: %s\n", blood_last_trap_msg());
    return EXIT_FAILURE;
}
