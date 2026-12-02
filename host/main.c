#include "roc_abi.h"

int main(int argc, char **argv) {
    RocList args = roc_list_str_from_argv(argc, argv);
    int32_t exit_code = 1;
    roc__main_for_host_1_exposed_generic(&exit_code, &args);
    return (int)exit_code;
}
