#ifndef HEATWATCH_HARDWARE_H
#define HEATWATCH_HARDWARE_H
#include <stdint.h>
#include <stddef.h>

typedef struct HWConnection HWConnection;
HWConnection *hw_open(void);
void hw_close(HWConnection *connection);
/* NAN means unavailable. These calls never change hardware settings. */
double hw_sensor(HWConnection *connection, const char *key);
/* Pure SMC decoder exposed for deterministic tests. */
double hw_decode_smc(uint32_t type, const uint8_t *bytes, uint32_t size);
/* Reads charging (-1/0/1) and system power in Watts (NAN if unavailable) using cached handles. */
void hw_power_info(HWConnection *connection, int *charging_out, double *power_watts_out);
double hw_gpu_usage(void); /* NAN when the driver exposes no counter */
/* 1 = normal, 2 = warning, 4 = critical, -1 = unavailable. */
int hw_memory_pressure(void);

typedef struct {
    int32_t logical;
    int32_t performance;
    int32_t efficiency;
} HWTopology;
HWTopology hw_cpu_topology(void);

typedef struct {
    int32_t pid;
    int32_t ppid;
    uint64_t birth;
    uint64_t bsd_birth;
    uint64_t cpu_ns;
    uint64_t memory_bytes;
    uint64_t disk_bytes;
    uint8_t is_own_user;
    uint8_t is_stopped;
} HWProcess;
typedef struct {
    int32_t pid;
    int32_t ppid;
    int32_t pgid;
    uint64_t birth;
} HWProcessNode;
/* Counters only. Caller frees the returned array with hw_free_processes. */
int hw_processes(HWProcess **output);
/* Current user's live non-zombie processes. Caller frees with hw_free_tree. */
int hw_user_process_tree(HWProcessNode **output);
/* 1 if pid is live, non-zombie, owned by getuid(), with matching birth; else 0. */
int hw_process_alive(int32_t pid, uint64_t birth);
/* Sends sig if hw_process_alive(pid, birth) holds. 1 sent, 0 gone, -1 error. */
int hw_signal_verified(int32_t pid, uint64_t birth, int sig);
/* Writes the executable path. Returns 0 and an empty string on failure. */
int hw_process_path(int32_t pid, char *buffer, uint32_t size);
void hw_free_processes(HWProcess *processes);
void hw_free_tree(HWProcessNode *nodes);
#endif
