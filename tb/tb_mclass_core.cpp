// Single-hart testbench: the same harness as tb_quad_cluster.cpp, built with
// the cluster's NUM_CORES parameter set to 1 (verilator -GNUM_CORES=1).
#define BRV_NUM_CORES 1
#include "tb_quad_cluster.cpp"
