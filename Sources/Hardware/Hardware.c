#include "Hardware.h"
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <libproc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#ifndef SSTOP
#define SSTOP 4
#endif
#ifndef SZOMB
#define SZOMB 5
#endif

/* AppleSMC read-only protocol. No write command exists in this module. */
typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } Version;
typedef struct { uint16_t version, length; uint32_t cpu, gpu, memory; } Limits;
typedef struct { uint32_t size, type; uint8_t attributes; } KeyInfo;
typedef struct {
    uint32_t key; Version version; Limits limits; KeyInfo info;
    uint8_t result, status, command; uint32_t index; uint8_t bytes[32];
} Message;
_Static_assert(sizeof(Message) == 80, "Invalid SMC protocol layout");

/* Key types never change; cache both valid and missing keys per connection. */
enum { InfoCacheSize = 128 };
struct HWConnection {
    io_connect_t port;
    io_service_t battery_service;
    int battery_checked;
    int cached;
    uint32_t keys[InfoCacheSize];
    KeyInfo infos[InfoCacheSize];
    uint8_t valid[InfoCacheSize];
};

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16)
        | ((uint32_t)(uint8_t)s[2] << 8) | (uint8_t)s[3];
}
/* Returns 1 on SMC success, 0 when SMC replied with an error (check out->result), -1 on IPC error. */
static int call_smc(HWConnection *c, const Message *in, Message *out) {
    size_t size = sizeof(*out);
    memset(out, 0, size);
    if (IOConnectCallStructMethod(c->port, 2, in, sizeof(*in), out, &size) != KERN_SUCCESS
        || size != sizeof(*out)) {
        return -1;
    }
    return out->result == 0 ? 1 : 0;
}

double hw_decode_smc(uint32_t type, const uint8_t *bytes, uint32_t size) {
    if (!bytes || size == 0 || size > 32) return NAN;
    if (type == fourcc("flt ") && size == 4) {
        float value;
        memcpy(&value, bytes, sizeof(value));
        return isfinite(value) ? (double)value : NAN;
    }
    if (type == fourcc("sp78") && size == 2) {
        uint16_t raw = ((uint16_t)bytes[0] << 8) | (uint16_t)bytes[1];
        int16_t signed_raw;
        memcpy(&signed_raw, &raw, sizeof(signed_raw));
        return signed_raw / 256.0;
    }
    if (type == fourcc("fp88") && size == 2) {
        uint16_t raw = ((uint16_t)bytes[0] << 8) | (uint16_t)bytes[1];
        return raw / 256.0;
    }
    if (type == fourcc("fpe2") && size == 2) {
        return (((uint16_t)bytes[0] << 8) | (uint16_t)bytes[1]) / 4.0;
    }
    if (type == fourcc("ui8 ") && size == 1) {
        return (double)bytes[0];
    }
    if (type == fourcc("ui16") && size == 2) {
        return (double)(((uint16_t)bytes[0] << 8) | (uint16_t)bytes[1]);
    }
    if (type == fourcc("si16") && size == 2) {
        uint16_t raw = ((uint16_t)bytes[0] << 8) | (uint16_t)bytes[1];
        int16_t signed_raw;
        memcpy(&signed_raw, &raw, sizeof(signed_raw));
        return (double)signed_raw;
    }
    if (type == fourcc("ui32") && size == 4) {
        uint32_t raw = ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16)
            | ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
        return (double)raw;
    }
    return NAN;
}

HWConnection *hw_open(void) {
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSMC"), &iterator) != KERN_SUCCESS)
        return NULL;
    io_service_t service;
    io_connect_t port = 0;
    while ((service = IOIteratorNext(iterator))) {
        io_name_t name = {0};
        if (IORegistryEntryGetName(service, name) == KERN_SUCCESS
            && (strcmp(name, "AppleSMCKeysEndpoint") == 0 || strcmp(name, "AppleSMC") == 0)) {
            if (IOServiceOpen(service, mach_task_self(), 0, &port) != KERN_SUCCESS)
                port = 0;
        }
        IOObjectRelease(service);
        if (port) break;
    }
    IOObjectRelease(iterator);
    if (!port) return NULL;
    HWConnection *c = calloc(1, sizeof(*c));
    if (!c) { IOServiceClose(port); return NULL; }
    c->port = port;
    return c;
}

void hw_close(HWConnection *c) {
    if (!c) return;
    if (c->battery_service) IOObjectRelease(c->battery_service);
    IOServiceClose(c->port);
    free(c);
}

double hw_sensor(HWConnection *c, const char *key) {
    if (!c || !key || strlen(key) != 4) return NAN;
    Message in = {.key = fourcc(key), .command = 9}, out;
    KeyInfo info = {0};
    int found = 0;
    int is_valid = 0;
    for (int i = 0; i < c->cached; i++) {
        if (c->keys[i] == in.key) {
            info = c->infos[i];
            is_valid = c->valid[i];
            found = 1;
            break;
        }
    }
    if (found && !is_valid) return NAN;
    if (!found) {
        int status = call_smc(c, &in, &out);
        if (status <= 0 || out.info.size > 32 || out.info.size == 0) {
            /* Only cache negative result when SMC explicitly answered (e.g. 0x84 KeyNotFound),
               never on transient kernel IPC failure. */
            if (status >= 0 && (out.result == 0x84 || out.info.size == 0 || out.info.size > 32)) {
                if (c->cached < InfoCacheSize) {
                    c->keys[c->cached] = in.key;
                    c->valid[c->cached++] = 0;
                }
            }
            return NAN;
        }
        info = out.info;
        if (c->cached < InfoCacheSize) {
            c->keys[c->cached] = in.key;
            c->infos[c->cached] = info;
            c->valid[c->cached++] = 1;
        }
    }
    in.info = info;
    in.command = 5;
    if (call_smc(c, &in, &out) != 1) return NAN;
    return hw_decode_smc(info.type, out.bytes, info.size);
}

static int cf_to_double(CFTypeRef value, double *out) {
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return 0;
    double result = NAN;
    if (!CFNumberGetValue(value, kCFNumberDoubleType, &result) || !isfinite(result)) return 0;
    *out = result;
    return 1;
}

static int read_battery_service(io_service_t service, int *charging_out, double *power_out) {
    int charging = -1;
    double watts = NAN;
    CFMutableDictionaryRef props = NULL;
    if (IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) != KERN_SUCCESS || !props) {
        if (charging_out) *charging_out = -1;
        if (power_out) *power_out = NAN;
        return 0;
    }
    CFTypeRef is_charging = CFDictionaryGetValue(props, CFSTR("IsCharging"));
    if (is_charging) {
        if (CFGetTypeID(is_charging) == CFBooleanGetTypeID())
            charging = CFBooleanGetValue(is_charging) ? 1 : 0;
        else if (CFGetTypeID(is_charging) == CFNumberGetTypeID())
            CFNumberGetValue(is_charging, kCFNumberIntType, &charging);
    }
    CFTypeRef telemetry = CFDictionaryGetValue(props, CFSTR("PowerTelemetryData"));
    if (telemetry && CFGetTypeID(telemetry) == CFDictionaryGetTypeID()) {
        double mw = NAN;
        CFTypeRef load = CFDictionaryGetValue(telemetry, CFSTR("SystemLoad"));
        if (!load) load = CFDictionaryGetValue(telemetry, CFSTR("SystemPowerIn"));
        if (cf_to_double(load, &mw) && mw >= 100.0 && mw < 500000.0) {
            watts = mw / 1000.0;
        }
    }
    if (isnan(watts)) {
        double mv = NAN, ma = NAN;
        CFTypeRef volt = CFDictionaryGetValue(props, CFSTR("Voltage"));
        CFTypeRef amp = CFDictionaryGetValue(props, CFSTR("InstantAmperage"));
        if (!amp) amp = CFDictionaryGetValue(props, CFSTR("Amperage"));
        if (cf_to_double(volt, &mv) && cf_to_double(amp, &ma) && mv > 0 && ma != 0) {
            double computed = fabs(mv * ma) / 1000000.0;
            if (computed >= 0.1 && computed < 500.0) watts = computed;
        }
    }
    CFRelease(props);
    if (charging_out) *charging_out = charging;
    if (power_out) *power_out = watts;
    return 1;
}

void hw_power_info(HWConnection *c, int *charging_out, double *power_watts_out) {
    int charging = -1;
    double watts = NAN;
    if (c) {
        double smc_power = hw_sensor(c, "PSTR");
        if (isfinite(smc_power) && smc_power >= 0.1 && smc_power < 500.0) {
            watts = smc_power;
        }
        if (!c->battery_service && !c->battery_checked) {
            c->battery_service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
            c->battery_checked = 1;
        }
        if (c->battery_service) {
            double batt_watts = NAN;
            if (!read_battery_service(c->battery_service, &charging, &batt_watts)) {
                IOObjectRelease(c->battery_service);
                c->battery_service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
                if (c->battery_service) {
                    read_battery_service(c->battery_service, &charging, &batt_watts);
                }
            }
            if (isnan(watts) && isfinite(batt_watts)) {
                watts = batt_watts;
            }
        }
    } else {
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
        if (service) {
            read_battery_service(service, &charging, &watts);
            IOObjectRelease(service);
        }
    }
    if (charging_out) *charging_out = charging;
    if (power_watts_out) *power_watts_out = watts;
}

double hw_gpu_usage(void) {
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) != KERN_SUCCESS)
        return NAN;
    double best = NAN;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        CFTypeRef stats = IORegistryEntryCreateCFProperty(service, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        IOObjectRelease(service);
        if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
            CFTypeRef value = CFDictionaryGetValue(stats, CFSTR("Device Utilization %"));
            if (!value) value = CFDictionaryGetValue(stats, CFSTR("GPU Activity(%)"));
            double usage = NAN;
            if (cf_to_double(value, &usage) && usage >= 0 && usage <= 100) {
                if (isnan(best) || usage > best) best = usage;
            }
        }
        if (stats) CFRelease(stats);
    }
    IOObjectRelease(iterator);
    return best;
}

int hw_memory_pressure(void) {
    int level = -1;
    size_t size = sizeof(level);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, NULL, 0) != 0)
        return -1;
    if (level == 1 || level == 2 || level == 4) return level;
    return -1;
}

static int32_t read_sysctl_i32(const char *name) {
    int32_t val = 0;
    size_t size = sizeof(val);
    if (sysctlbyname(name, &val, &size, NULL, 0) != 0 || val < 0) return 0;
    return val;
}

HWTopology hw_cpu_topology(void) {
    HWTopology topo;
    topo.logical = read_sysctl_i32("hw.logicalcpu");
    if (topo.logical <= 0) topo.logical = read_sysctl_i32("hw.ncpu");
    topo.performance = read_sysctl_i32("hw.perflevel0.physicalcpu");
    topo.efficiency = read_sysctl_i32("hw.perflevel1.physicalcpu");
    return topo;
}

static int list_all_pids(pid_t **out_pids) {
    *out_pids = NULL;
    int estimate = proc_listallpids(NULL, 0);
    if (estimate <= 0) return -1;
    pid_t *pids = NULL;
    int count = 0;
    int capacity = estimate + 256;
    for (int attempt = 0; attempt < 4; attempt++) {
        pid_t *next = realloc(pids, (size_t)capacity * sizeof(pid_t));
        if (!next) { free(pids); return -1; }
        pids = next;
        memset(pids, 0, (size_t)capacity * sizeof(pid_t));
        count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
        if (count <= 0) { free(pids); return -1; }
        if (count < capacity) break;
        if (attempt == 3 || capacity > 1048576) { free(pids); return -1; }
        capacity *= 2;
    }
    *out_pids = pids;
    return count;
}

static uint64_t bsd_birth(const struct proc_bsdinfo *bsd) {
    return bsd->pbi_start_tvsec * 1000000ULL + (bsd->pbi_start_tvusec & 0xFFFFFFFFULL);
}

int hw_processes(HWProcess **output) {
    *output = NULL;
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) return -1;
    pid_t *pids = NULL;
    int count = list_all_pids(&pids);
    if (count <= 0) return -1;
    HWProcess *items = calloc((size_t)count, sizeof(*items));
    if (!items) { free(pids); return -1; }
    uid_t uid = getuid();
    int used = 0;
    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        struct rusage_info_v4 usage = {0};
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) continue;
        HWProcess *item = &items[used++];
        item->pid = pid;
        item->birth = (uint64_t)((__uint128_t)usage.ri_proc_start_abstime * timebase.numer / timebase.denom);
        /* rusage CPU counters use Mach ticks, not nanoseconds, on Apple Silicon. */
        item->cpu_ns = (uint64_t)(((__uint128_t)usage.ri_user_time + usage.ri_system_time)
                                 * timebase.numer / timebase.denom);
        item->memory_bytes = usage.ri_phys_footprint;
        item->disk_bytes = usage.ri_diskio_bytesread + usage.ri_diskio_byteswritten;
        struct proc_bsdinfo bsd = {0};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd)) == (int)sizeof(bsd)) {
            item->ppid = (int32_t)bsd.pbi_ppid;
            item->bsd_birth = bsd_birth(&bsd);
            item->is_own_user = (bsd.pbi_uid == uid) ? 1 : 0;
            item->is_stopped = (bsd.pbi_status == SSTOP) ? 1 : 0;
        } else {
            item->ppid = -1;
        }
    }
    free(pids);
    *output = items;
    return used;
}

int hw_user_process_tree(HWProcessNode **output) {
    *output = NULL;
    pid_t *pids = NULL;
    int count = list_all_pids(&pids);
    if (count <= 0) return -1;
    HWProcessNode *nodes = calloc((size_t)count, sizeof(*nodes));
    if (!nodes) { free(pids); return -1; }
    uid_t uid = getuid();
    pid_t self_pid = getpid();
    int used = 0;
    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 1 || pid == self_pid) continue;
        struct proc_bsdinfo bsd = {0};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd)) != (int)sizeof(bsd)) continue;
        if (bsd.pbi_status == SZOMB || bsd.pbi_uid != uid) continue;
        HWProcessNode *node = &nodes[used++];
        node->pid = (int32_t)pid;
        node->ppid = (int32_t)bsd.pbi_ppid;
        node->pgid = (int32_t)bsd.pbi_pgid;
        node->birth = bsd_birth(&bsd);
    }
    free(pids);
    *output = nodes;
    return used;
}

int hw_process_alive(int32_t pid, uint64_t birth) {
    if (pid <= 1 || pid == getpid()) return 0;
    struct proc_bsdinfo bsd = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd)) != (int)sizeof(bsd)) return 0;
    if (bsd.pbi_status == SZOMB || bsd.pbi_uid != getuid()) return 0;
    return bsd_birth(&bsd) == birth ? 1 : 0;
}

int hw_signal_verified(int32_t pid, uint64_t birth, int sig) {
    if (!hw_process_alive(pid, birth)) return 0;
    if (kill(pid, sig) == 0) return 1;
    return errno == ESRCH ? 0 : -1;
}

int hw_process_path(int32_t pid, char *buffer, uint32_t size) {
    if (!buffer || size == 0) return 0;
    int length = proc_pidpath(pid, buffer, size);
    if (length <= 0 || (uint32_t)length >= size) { buffer[0] = 0; return 0; }
    buffer[length] = 0;
    return length;
}

void hw_free_processes(HWProcess *items) { free(items); }
void hw_free_tree(HWProcessNode *nodes) { free(nodes); }
